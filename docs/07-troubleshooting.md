# 07 — Troubleshooting (Small-Cluster / Old-Hardware Edition)

The likely failures on a 3-node cluster of old hardware.

## First commands, always

```bash
bash /root/servarr/scripts/99-health-check.sh   # all of the below in one go
ceph -s                      # ceph health summary
pvecm status                 # cluster quorum
ceph health detail           # what exactly is unhappy
journalctl -b -u 'ceph-*' -u corosync -u pve-cluster --since -1h
```

## "clock skew detected on mon.X"

Usually a dead CMOS battery: the node boots with a wrong clock before chrony
corrects it.

```bash
chronyc tracking             # offset should be milliseconds
chronyc makestep             # force immediate correction
```

Persistent offender → replace its CR2032. Monitors tolerate 50 ms by
default; don't raise the tolerance, fix the clock.

## An OSD is `down` or flapping (down/up/down)

```bash
ceph osd tree                            # which one, which host
journalctl -u ceph-osd@<id> --since -1h  # why
```

Common causes, in order:

1. **Dying disk** — check `smartctl -a /dev/sdX`; pending/reallocated
   sectors → replace it (see below).
2. **Out of memory** — `dmesg | grep -i oom`. The node has too many guests
   (docs/06, capacity): move one away. Or lower `osd_memory_target` (docs/05).
3. **Mesh problem** — a flaky cable or port, see the next section.
4. **SMR drive** choking under recovery load — no fix, replace with CMR.

One node down is not an emergency: `HEALTH_WARN` with `degraded` PGs is
Ceph operating as designed. It heals itself when the node returns.

## Guests freeze, but all nodes and OSDs are up

Look at the mesh first. With the simple routed mesh (docs/02), one dead cable
does exactly this: writes hang, `ceph -s` shows *slow ops* or flapping
monitors, and no OSD is marked down.

```bash
ping -c2 10.10.10.11; ping -c2 10.10.10.12; ping -c2 10.10.10.13   # on EACH node
bash /root/servarr/scripts/00-ceph-mesh-network.sh ports           # LINK no = dead
```

- Two nodes cannot reach each other: replace the cable or swap the port. Until
  then, `poweroff` **one** of those two nodes; I/O resumes and HA restarts its
  guests. The fabric of docs/02 step 3 avoids this problem.
- With the fabric, one dead cable is only slower:
  `vtysh -c "show openfabric neighbor"` shows which neighbour is missing.
- `ping -M do -s 8972 <peer>` fails while a normal ping works: the MTU is not 9000
  on both ends.

## Replacing a dead disk

Run this on the node with the dead disk. Get its serial number first, so you pull
the right one: `lsblk -o NAME,SIZE,MODEL,SERIAL`.

```bash
ceph osd out <id>                     # if Ceph has not done it already
systemctl stop ceph-osd@<id>
pveceph osd destroy <id> --cleanup    # removes the OSD and frees its database on the SSD
# swap the physical disk, then, with the same SSD partition as the other disks (a new
# SSD needs none: leave the second device away)
# (ceph-volume lvm list | grep nvme):
bash /root/servarr/scripts/04-create-osds.sh /dev/sdX /dev/nvme0n1pN
ceph config-key dump | grep dm-crypt  # the new disk has a NEW key: save this again
```

Do not leave out the second device for a hard disk: the database would go on the hard disk, and that disk
then slows down all others. Use the script, not the GUI: without `--encrypted 1` a new disk silently holds your data in plain text.

A dead data disk can go to warranty or the bin, its contents are encrypted. That
is **not** true for an OS disk (docs/05).

Ceph rebuilds the data on its own, which takes hours. The guests keep running.
If it stops with *backfillfull*, the cluster was above the 55% limit: free space
or add the replacement disk.

## The SSD with the Ceph databases died

All data disks of that node are lost with it. The other two nodes still have everything,
but nothing more may fail now.

**It was an SSD of its own**: for *every* OSD of the node run the first three commands above
(`out`, `stop`, `destroy --cleanup`). Then swap the SSD and create the OSDs again.

**It was the system NVMe**: the whole node has to be installed again. These steps are worked
out from the documentation and the source code and **have not been tried**. Example for node2:

1. Take its power away. Wait until HA has moved its guests; move the others by hand (docs/06).
   Copy what you want to keep from `/etc/pve/nodes/node2/`.
2. On a surviving node, take it out of Ceph and of the cluster:
   ```bash
   ceph osd tree                                        # the OSD numbers below node2
   ceph osd purge <id> --yes-i-really-mean-it           # each of them
   ceph osd crush remove node2
   ceph mon remove node2
   ceph auth del mgr.node2; ceph auth del mds.node2
   nano /etc/pve/ceph.conf    # remove [mon.node2], [mds.node2] and 10.10.10.12 in mon_host
   pvecm delnode node2
   rm -r /etc/pve/nodes/node2                           # only when no guest is left in it
   ```
3. New SSD, then for this node only: RUNBOOK Phases 1 to 6, **without** `create` and `init`.
   Same name, same addresses. Then `05-create-pools.sh` once more, for its MDS.
   With the fabric (docs/02) the other nodes do not answer on the mesh yet and `join` refuses.
   Join by hand, then do steps 1, 3 and 4 of the fabric again:
   `pvecm add 10.0.0.11 --link0 10.0.0.12 --link1 10.10.10.12`
4. Save the new disk keys (RUNBOOK Phase 6).

## Everything is slow during a rebuild

Ceph divides each disk's time between guests and recovery. Give guests priority:

```bash
ceph config set osd osd_mclock_profile high_client_ops
```

Or finish the rebuild sooner, for example overnight:

```bash
ceph config set osd osd_mclock_profile high_recovery_ops
```

Back to the default (`balanced`) afterwards:

```bash
ceph config rm osd osd_mclock_profile
```

Older guides tell you to set `osd_max_backfills` and `osd_recovery_max_active`.
Current Ceph resets those unless `osd_mclock_override_recovery_settings` is `true`,
so they have no effect here.

## Cluster lost quorum (`pvecm status`: Quorate: No)

Two nodes are down, or the nodes cannot reach each other on LAN *and* mesh.
Commands such as `ceph -s` then hang for minutes instead of answering.
Everything stops: guest disks freeze because Ceph also needs two of three nodes,
and with HA active a node without quorum resets itself after about 60 seconds.
A node that keeps rebooting may just be alone.

1. **Get a second node back.** Nothing else brings the guests back.
2. `pvecm expected 1` only makes `/etc/pve` writable on a lone node, for example
   to repair a config. It does **not** bring back the storage, and it is dangerous
   if the other nodes are still running somewhere. It resets on reboot.
3. If two nodes are lost for good, install new ones and restore the guests from the
   off-cluster backup (RUNBOOK Phase 11).

## `ceph -s` shows PGs `inactive` / I/O frozen

Means fewer than `min_size=2` copies are available — i.e. **two** OSDs
holding the same data are down. Get one of them back and I/O resumes.
Never set `min_size=1` to get around it: that can lose data that was already
written. And never take two nodes down at once.

## Pool/cluster near-full

The limit is 55% raw used (docs/05 explains why).

```bash
ceph df && rados df
```

- Delete old snapshots, backups on `cephfs` and unused disks first (*Datacenter →
  Storage*; orphaned disks show under VM → Hardware).
- Data deleted inside a guest is only given back after `fstrim`. The scripts turn on
  *Discard* and Linux guests run `fstrim.timer` weekly; `fstrim -av` does it now.
- The real fix: add a disk to **each** node with `04-create-osds.sh`, then save the
  encryption keys again. A disk in only one node does not help, because every node
  must hold a full copy.
- At 95% Ceph stops all writes and the guests hang. To get out:
  `ceph osd set-full-ratio 0.97`, delete things, then set it back with
  `ceph osd set-full-ratio 0.95`.

## A node won't rejoin after reboot

```bash
systemctl status corosync pve-cluster
journalctl -u corosync -b
```

- Check `/etc/hosts` still lists all nodes and the LAN cable/IP is right.
- Time sync again (`chronyc tracking`).
- `pvecm status` on a healthy node to see whether the cluster sees it.

## Web UI dead on one node, VMs fine

```bash
systemctl restart pveproxy pvedaemon
```

Happens after failed upgrades or with a full root disk (`df -h /`; old logs:
`journalctl --vacuum-size=500M`).

## You cannot log in to a node

- **Banned by fail2ban** after wrong passwords: wait an hour, use another PC, or on
  the node's own screen run `fail2ban-client unban --all`.
- **Locked out by the firewall**: on the node's own screen run `pve-firewall stop`,
  then set `enable: 0` in `/etc/pve/firewall/cluster.fw` and check the rules.
- **SSH refuses your key** after `21-harden-nodes.sh --keys-only`: use *Shell* in the
  web UI and check `/root/.ssh/authorized_keys`.

## A Docker service (guest app) won't come up

Inside the relevant VM (servarr, cloud-data, photos, ai, wazuh):

```bash
cd ~/<stack>                       # ~/servarr, ~/cloud-data, ~/cloud-app, ~/photos, ...
docker compose ps                  # which container is unhealthy/restarting
docker compose logs -f <service>   # why — read the last lines
docker compose up -d <service>     # recreate just that one
```

Common causes on this stack:

- **First-boot contention** — cloud-data brings up ~27 containers at
  once; databases and indexers thrash briefly. Wait a few minutes; if a
  container is crash-looping on "connection refused", bring up the
  backing services first: `docker compose up -d db redis`, then the rest.
- **Nextcloud cannot reach its database** — cloud1/cloud2 take their passwords from
  cloud-data. Copy them again from a node:
  `bash /root/servarr/scripts/deploy-guest.sh cloud1`, then `cloud2`.
- **Disk full inside the VM** — `df -h` in the guest. First look for what can go:
  `docker image prune -af`, finished downloads. To enlarge a disk, check that it
  still fits (`bash scripts/validate-repo.sh`), then on the VM's node:
  - system disk (`/`, holds the Docker images):
    `qm disk resize <id> scsi0 +20G`, then in the guest
    `sudo apt install cloud-guest-utils && sudo growpart /dev/sda 1 && sudo resize2fs /dev/sda1`
  - data disk (`/mnt/...`, holds the apps' data):
    `qm disk resize <id> scsi1 +100G`, then in the guest `sudo xfs_growfs <mount point>`

  Raise the matching `*_GB` value in `cluster.env` too, so the capacity sum stays
  true.
- **`*arr` says "connection refused" to the download client** — use the
  container name (`qbittorrent`, or `gluetun` with the VPN overlay), not
  `localhost` (docs/08).

## A guest won't start / migrate (HA or manual)

```bash
ha-manager status                  # what HA thinks is happening
qm start <vmid>  ;  pct start <ctid>   # try by hand, read the error
```

- **"Configuration file … does not exist"** — the guest belongs to another node. If
  that node is dead: docs/06, *Starting a guest by hand*.
- **HA state `error`** — HA gave up after failed starts. Read the reason in the
  guest's task log, fix it, then `ha-manager set vm:<id> --state disabled` and
  `ha-manager set vm:<id> --state started`.
- **"no space left" on a Ceph pool** — see *near-full* above.
- **A guest with a GPU won't migrate** — by design (docs/18), it is tied to its node.
- **Processes get killed on a surviving node** — it holds too many guests. Shut down
  the AI server (`qm shutdown 207`) and Wazuh (`206`) first (docs/06, capacity).

## When you're stuck

`ceph health detail` output + the relevant `journalctl` lines are what
you paste into a search or an issue. In the Proxmox forum, include your
`pveversion -v` and `ceph versions` output.

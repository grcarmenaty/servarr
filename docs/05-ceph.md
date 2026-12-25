# 05 — Ceph Setup

Proxmox ships its own Ceph tooling (`pveceph`), so you never touch
`cephadm`. `pveceph` installs the Ceph release that your Proxmox version
defaults to, and on later nodes the release the cluster already runs. Keep
all nodes on the same release.

Ceph roles in this cluster:

| Role | Count | Where | Purpose |
|------|-------|-------|---------|
| MON (monitor) | 3 | one per node | cluster map + quorum; 3 is the correct number, never 2 |
| MGR (manager) | 3 (1 active) | one per node | metrics, dashboard, balancing |
| OSD | 1 per data disk | every node | actually stores data |
| MDS | 3 (1 active) | one per node | only needed for CephFS |

Before you start: the mesh works between all three nodes (docs/02), ideally
the version that survives a dead cable.

All commands below run from `/root/servarr/scripts` on the node named.

## 1. Install Ceph packages (every node)

```bash
bash 03-setup-ceph.sh install
```

This is `pveceph install --repository no-subscription`, with its question
answered. If you run that command yourself, note that it asks
`continue (y/N)?` and Enter means **no**.
GUI: *node → Ceph → Install Ceph → No-Subscription*.

A working `ceph` command does not mean Ceph is installed: every Proxmox node
has the client. The script checks for the daemons.

## 2. Initialize (node1 only)

```bash
bash 03-setup-ceph.sh init       # pveceph init --network 10.10.10.0/24
```

`--network` is the Ceph **public network**: the 10 GbE mesh. Client I/O and
replication both use it. With 3 nodes there is nothing to gain from a
separate `--cluster-network`.

## 3. Monitors and managers (one node at a time)

```bash
bash 03-setup-ceph.sh mon        # on node1, then node2, then node3
```

Verify: `ceph -s` shows `mon: 3 daemons`, a manager with 2 standbys, and
`HEALTH_OK` or a warning about missing OSDs, which is fine for now.

## 4. OSDs — one per data disk (every node)

**The disk is wiped.** Check the name with
`lsblk -o NAME,SIZE,MODEL,SERIAL`; names like `sdb` can change after a reboot
or a disk swap.

```bash
bash 04-create-osds.sh /dev/sdb      # once per data disk
```

The script shows the disk and asks first. It refuses the OS disk, mounted
disks, and disks that already are an OSD. By hand it would be:

```bash
ceph-volume lvm zap /dev/sdb --destroy
pveceph osd create /dev/sdb --encrypted 1     # with an SSD also: --db_dev, --db_dev_size
```

**Always give `--encrypted 1`**, also when you add or replace a disk years
from now. Without it Proxmox creates an unencrypted OSD and says nothing.
`99-health-check.sh` reports unencrypted OSDs of the node it runs on.

Options:

- **Hard disk with its database on an SSD**: much faster, see the next section.
- Ceph detects HDD or SSD and records it as the OSD's *device class*
  (used in §5).

Verify: `ceph osd tree` shows all OSDs `up`, spread across the three hosts.

### The databases on an SSD

Ceph keeps a small database for each disk. On a hard disk that database causes most of the
slow head movements, so put it on an SSD. Give the same device for every hard disk of the
node; they share it:

```bash
bash 04-create-osds.sh /dev/sdb /dev/nvme0n1p4
bash 04-create-osds.sh /dev/sdc /dev/nvme0n1p4      # and so on
```

Each disk gets 2% of its size, at least 30 GB (`OSD_DB_GB` in `cluster.env` overrides it).
For four 1 TB disks that is 120 GB per node. The script checks
the space before it wipes anything. The database is encrypted together with its disk.

Which device:

- **A part of the system NVMe.** Leave that space free when you install (docs/03,
  `hdsize`), then make one partition of it. This only uses free space:
  ```bash
  sgdisk -n 0:0:0 -t 0:8e00 -c 0:ceph-db /dev/nvme0n1 && partx -u /dev/nvme0n1
  lsblk /dev/nvme0n1                 # the new partition is the last one
  ```
- **An SSD of its own**: give the whole empty device, e.g. `/dev/nvme1n1`.

**If that SSD dies, every disk that uses it is lost**, as if the whole node had died. The
other two nodes still hold everything, but all of this node has to be rebuilt. That is
why the system NVMe is a reasonable place: without it the node is down anyway. Watch its
wear: `smartctl -a /dev/nvme0n1 | grep -i 'percentage used'`. Consumer SSDs without
power-loss protection are also noticeably slower at the small writes Ceph makes.

What to do then: docs/07.

Do it from the start. Adding a database later means recreating each disk (docs/07).

### From hard disks to SSDs

For the day you have three SSDs for a node (docs/20). Nothing has to stop, and the data keeps its
three copies: the SSDs go in first, the hard disks leave afterwards. SSDs need no separate
database, so give the script only the disk. (Worked out from Ceph's documented steps, not tried on
real disks. Have a working backup.)

One node at a time, and `HEALTH_OK` before you start:

1. *Any node*: `ceph osd set noout`. Shut the node down, put in as many SSDs as there are free SATA
   ports (two, with four hard disks on six ports), start it, `ceph osd unset noout`.
2. *This node*, for each SSD. Look at the name with `lsblk -o NAME,SIZE,MODEL,SERIAL` first:
   ```bash
   bash test-disks.sh                              # used SSDs: health and wear
   bash 04-create-osds.sh /dev/sdX
   ```
3. Hard disks out, **one at a time**. `ceph osd tree` shows the numbers; hard disks have class `hdd`:
   ```bash
   ceph osd out <id>
   ceph -s                                         # wait for HEALTH_OK, hours
   ceph osd safe-to-destroy osd.<id>               # must say it is safe
   systemctl stop ceph-osd@<id> && pveceph osd destroy <id> --cleanup
   ```
4. With two hard disks gone, shut down again as in step 1, take them out and put in the third SSD.
   Then remove the last two.
5. After the third node: set `OSD_DISKS_TB` and `OSD_MEMORY_TARGET` in `cluster.env`,
   `ceph config set osd osd_memory_target 4294967296`, copy the repo to the nodes, and **save the
   disk keys again** (below): the new disks have new ones.

### Encryption at rest

`OSD_ENCRYPT="yes"` in `cluster.env` makes every OSD a LUKS volume. All data
in Ceph — VM disks, CephFS — is encrypted on the data disks. Each OSD's key
is stored in the **Ceph monitor database** and fetched when the OSD starts,
so reboots need no passphrase.

| Someone gets hold of | Can they read your data? |
|---|---|
| one or more **data disks** | no |
| an **OS disk** | not the data itself, but it holds the keys of **all** OSDs, root's SSH keys and the Ceph admin key |
| **one whole node** | **yes, everything**: its OS disk has the keys and its data disks are a complete copy |

**The OS disk is not encrypted.** Never send one in for warranty or throw it
away unless it has been wiped or destroyed. If one is lost, treat the
cluster's keys as known: change root's password and SSH keys, and recreate the
OSDs one at a time (docs/07, replacing a disk), which gives each a new key.
To protect a node against theft you would need an encrypted OS disk that someone
unlocks at each boot; this guide does not set that up.

**Save the keys outside the cluster — after the first build and again after
every new or replaced OSD.** Each OSD has its own new key:

```bash
ceph config-key dump | grep dm-crypt
```

Put the output in a password manager that does not run on this cluster. If all
three OS disks are lost, these keys are the only way to read the data disks.

The cost is one AES pass per write, which any CPU with AES instructions does
faster than these disks write.

In transit: mesh and LAN traffic is not encrypted by Ceph; access from outside
comes through WireGuard (docs/09). Encrypt backups that leave the house too.

### OSD memory

`OSD_MEMORY_TARGET` in `cluster.env` is 2.5 GiB per OSD instead of Ceph's
default 4 GiB; `04-create-osds.sh` applies it. With six OSDs per node that leaves
9 GiB more for guests (docs/06), and with the databases on an SSD the disks need less. On
nodes with 16 GB or less, use 2 GiB (`2147483648`). To change it later:

```bash
ceph config set osd osd_memory_target 2684354560
```

It is a target, not a hard limit: during recovery an OSD can use more.

## 5. Pools and CephFS (once, any node)

```bash
bash 05-create-pools.sh
```

It creates:

- **`vm-pool`** for VM and container disks, registered as Proxmox storage.
  By hand: `pveceph pool create vm-pool --pg_autoscale_mode on
  --target_size_ratio 0.8 --add_storages`.
- **`cephfs`**, a shared filesystem that all *nodes* mount, for ISO images,
  container templates and small backups. It needs an MDS on each node (one
  active, two standby), which the script also creates.

Two settings matter:

- `size=3, min_size=2` (the default): 3 copies, and I/O continues with 2.
  **Do not lower these.** `size=2` risks data loss on the first bad disk;
  `min_size=1` can lose writes that were already confirmed.
- `pg_autoscale_mode on`: Ceph chooses the number of placement groups. A
  Proxmox pool defaults to `warn` instead, which never acts and can leave the
  cluster in `HEALTH_WARN`.

**Guests cannot mount CephFS.** Ceph listens only on the mesh, which guests
cannot reach, and that is good: a guest with Ceph's admin key could delete
every pool. Share files between guests over SMB or NFS from one of them, as
the servarr and cloud-data VMs do. The media library is on servarr's own disk
in `vm-pool` (docs/08).

### Optional: SSDs for guests, HDDs for media

Only worth it if **every** node has at least one SSD data disk. Do it right
after `05-create-pools.sh` and **before creating guests**:

```bash
ceph osd crush rule create-replicated fast default host ssd
ceph osd crush rule create-replicated bulk default host hdd
pveceph pool set vm-pool --crush_rule fast
pveceph pool create media-pool --crush_rule bulk --pg_autoscale_mode on --add_storages
# every pool needs one of the two rules, or the autoscaler ignores them all
ceph osd pool set .mgr crush_rule fast
ceph osd pool set cephfs_metadata crush_rule fast
ceph osd pool set cephfs_data crush_rule bulk
```

Then set `MEDIA_POOL="media-pool"` in `cluster.env` and copy it to every node.
The create scripts then put the large data disks there. If you skip this step,
the media disk goes to the small SSD pool and fills it.

The 55% limit below then applies to each disk class separately
(`ceph df` lists both, and `99-health-check.sh` then checks both). A side benefit: a full media pool no longer stops the
guests on `vm-pool`.

## 6. Final health check

```bash
ceph -s          # HEALTH_OK, 3 mons, 18 osds up and in
ceph df          # 30 TB raw shows as about 27.3 TiB
bash 99-health-check.sh
```

## Capacity: never go above 55% raw

`ceph df` → `%RAW USED` must stay **below 55%**. With this hardware that is
about **2.2 TB** of data (each byte is stored three times) on four 1 TB disks per node, and
3.2 TB on three SSDs of 1.92 TB. With
fewer or uneven disks the limit is lower: `99-health-check.sh` works it out from
`OSD_DISKS_TB` in `cluster.env` and fails above it.

Why so low? There are three hosts and three copies, so every host holds one
complete copy. When a disk dies, its data can only be rebuilt on the *other
disks of the same host*.

```
Each node:                      4 disks of 1 TB
One dies:                       3 TB left on that node
Ceph stops rebuilding at 90%:   2.7 TB must hold the node's full copy
2.7 of 4 TB                     67%, minus some margin because disks
                                never fill evenly → 55%
```

What happens above it: at 85% per OSD Ceph warns, at 90% rebuilding stops, and
at **95% all writes stop — for every guest, not only the one that filled the
disk**. At 75% a single dead disk is enough to get there.

- `MAX AVAIL` in `ceph df` already accounts for the three copies, but it goes
  up to the full mark. It does not know the 55% rule.
- The guests' disks are thin: they take space as they fill, and together they
  could ask for more than there is. `bash scripts/validate-repo.sh` adds up all
  disk sizes in `cluster.env` and fails if they exceed the safe capacity. Run it
  before you enlarge a disk or add a guest. Backups on CephFS and disks you make
  by hand are not in that sum.
- More room: add disks to **all three** nodes (docs/07).

Next: `docs/06-ha-and-vms.md`.

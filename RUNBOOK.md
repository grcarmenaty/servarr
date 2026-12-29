# Build runbook

The whole build in order, from empty machines to a finished platform. Each phase
ends with a checkpoint: **do not continue past one that fails.** The reasons are
in `docs/`; this page is only what to do.

> The scripts are tested against a simulated Proxmox (`tests/`), and many of the
> services were started for real in containers. None of it has run on real
> hardware yet. Expect surprises, mainly around disks, network ports and the GPU.

Least proven, so go slowly and check the result before you repeat the step:

| Phase | What | Check |
|---|---|---|
| 6 | the first encrypted Ceph disk | `ceph osd tree` shows it `up`; reboot that node once and look again |
| 9 | the shared Nextcloud folder | in cloud1: `mount \| grep nextcloud`; then reboot cloud1 once and log in |
| 10 | failover | the drill there |
| 14 | the Tesla P40 cards | the tests in docs/18 |

**Where commands run**

| Marker | Meaning |
|--------|---------|
| *your PC* | your computer, in a copy of this repo. Linux, macOS, or Windows with WSL (Phase 0) |
| *each node* | repeat on node1, node2 and node3 |
| *any node* | once, on whichever you are logged in to |

On the nodes the repo lives in `/root/servarr`. Start each session there with
`cd /root/servarr/scripts`; the commands below assume it.

| | node1 | node2 | node3 |
|---|---|---|---|
| LAN | 10.0.0.11 | 10.0.0.12 | 10.0.0.13 |
| Ceph mesh | 10.10.10.11 | 10.10.10.12 | 10.10.10.13 |

Gateway and DNS: 10.0.0.254. Domain: `home.lan`.

---

## Phase 0: Prepare

1. **Router**: keep 10.0.0.5–10.0.0.30 out of the DHCP pool. Turn UPnP off.
2. **Settings**, on your PC. On Windows, install WSL first (`wsl --install`) and clone
   the repo *inside* it: Git for Windows changes the line ends, and then no script
   runs on the nodes.
   - read through `scripts/cluster.env` and change what differs in your home;
   - copy `scripts/cluster.local.env.example` to `scripts/cluster.local.env` and fill
     in your SSH public key and your DDNS name (docs/09, WireGuard). This file is
     private and ignored by git. No key yet? `ssh-keygen -t ed25519` makes one; the
     public half is `~/.ssh/id_ed25519.pub`;
   - run `bash scripts/validate-repo.sh`. The bash of macOS is too old for it: on a Mac
     run it on node1, right after Phase 3.
3. **USB stick** with the [Proxmox VE installer](https://www.proxmox.com/en/downloads)
   (docs/03).
4. **Label** in each machine: the system disk, the 1 GbE port, the two 10 GbE ports.
   The system disk is the NVMe SSD. Decide where the Ceph databases go: on a free part of
   it, or on an SSD of their own (docs/05).
5. **A monitor and keyboard** for the installation. Most Ryzen 7 have no graphics of their own (only
   those with a *G* in the name, and the 7000 series and later). Such a machine shows a picture only with
   a graphics card, so you may have to move one from node to node.
6. **The NAS** (docs/19), a fourth machine for the six 3 TB disks. What to buy, and in which order:
   docs/20. You need it before Phase 9: it holds the media and later the backups.

**Checkpoint 0**: `validate-repo.sh` says ALL CHECKS PASSED.

## Phase 1: BIOS (each node)

| Setting | Value |
|---------|-------|
| SVM (virtualisation; on Intel: VT-x) | on |
| IOMMU (on Intel: VT-d) | on, not *Auto* |
| Above 4G Decoding | on (needed later for a Tesla P40). **Not there? Then this board cannot take one** |
| Power Supply Idle Control | *Typical Current Idle*, if the setting is there. Ryzen of the first generation can freeze when idle without it |
| CSM (legacy boot) | off, so that Proxmox installs in UEFI mode |
| Secure Boot | off |
| SATA mode | AHCI |
| Restore after power loss | on |

**Checkpoint 1**: each machine starts the installer from USB.

## Phase 2: Install Proxmox (each node)

Plug in **only the 1 GbE cable**, so the installer picks the right port. All
options are explained in docs/03.

| Screen | Value |
|--------|-------|
| Target disk | the labelled system disk. **It is erased.** Options: `ext4`, `swapsize` 8, and `hdsize` = its size − 250 if the Ceph databases go on it too (docs/03) |
| Location | your country, time zone, keyboard |
| Password, e-mail | the same root password on all three |
| Hostname | `node1.home.lan` / `node2.home.lan` / `node3.home.lan` |
| IP address | `10.0.0.11/24` / `10.0.0.12/24` / `10.0.0.13/24` |
| Gateway, DNS | `10.0.0.254` |

**Checkpoint 2**: `https://10.0.0.11:8006`, `.12` and `.13` accept `root` (realm
*Linux PAM*).

## Phase 3: Copy the repo and update

*Your PC*, in the repo. It asks for each node's root password. Repeat this whenever
you change something in the repo:

```bash
export COPYFILE_DISABLE=1            # a Mac otherwise adds "._" files that break the checks
for ip in 10.0.0.11 10.0.0.12 10.0.0.13; do
  tar -cf - --exclude=.git . | ssh root@$ip 'mkdir -p /root/servarr && tar -xf - -C /root/servarr'
done
```

*Each node*:

```bash
cd /root/servarr/scripts && bash 01-post-install.sh
```

Reboot each node afterwards: the update usually brings a new kernel.

**Checkpoint 3**, *each node*: `apt update` shows no 401 error,
`getent hosts node1 node2 node3` finds all three, `chronyc tracking` says *Normal*, and
`ls /sys/firmware/efi` shows files. If it does not exist, the node starts in legacy mode:
switch CSM off and install it again now, or it can never hold a Tesla P40.

### Test the old disks

*Each node*, all three at the same time. It only reads, and takes a night:

```bash
bash test-disks.sh --long
bash test-disks.sh                   # 8 hours later: the verdicts
```

Leave out what is `BAD`. The good 3 TB disks go into the NAS. Move the others so that all nodes
have about the same, write
the result into `OSD_DISKS_TB` in `cluster.env` on your PC, run `validate-repo.sh` (docs/00) and
copy the repo to the nodes again. You can
do Phases 4 and 5 while the disks are being tested.

## Phase 4: 10 GbE mesh

1. Cable the triangle: node1 X → node2 Y, node2 X → node3 Y, node3 X → node1 Y.
2. *Each node*, then a second time on each, because both ends must be up:
   ```bash
   bash 00-ceph-mesh-network.sh ports
   ```
   Unplug one cable and run it again to see which port is which.
3. *Each node*, set up the plain mesh. Phase 5 needs it, whatever you choose there:
   ```bash
   bash 00-ceph-mesh-network.sh <port X> <port Y>
   ```

**Checkpoint 4**, *each node*, all pings answer:

```bash
for i in 11 12 13; do ping -c2 -M do -s 8972 10.10.10.$i; done
```

## Phase 5: Cluster

```bash
bash 02-create-cluster.sh create     # node1
bash 02-create-cluster.sh join       # node2, and when that is done, node3
```

`join` asks you to confirm a fingerprint and for node1's root password. If it says
*hostname verification failed*, the repair is in docs/04; then run `join` again.

**Recommended, and only now, before Ceph**: turn the plain mesh into the fabric
(docs/02, step 3). With the plain mesh one dead cable can freeze all storage; the
fabric survives it.

**Checkpoint 5**: `pvecm status` shows 3 nodes and `Quorate: Yes`. The pings of
checkpoint 4 still answer.

## Phase 6: Ceph

```bash
bash 03-setup-ceph.sh install        # each node
bash 03-setup-ceph.sh init           # node1 only
bash 03-setup-ceph.sh mon            # each node, one after the other
```

Then the data disks of each node, one at a time, each with its database on the SSD. If the
databases go on the system NVMe, first make the partition for them, once per node:

```bash
sgdisk -n 0:0:0 -t 0:8e00 -c 0:ceph-db /dev/nvme0n1 && partx -u /dev/nvme0n1
lsblk -o NAME,SIZE,ROTA,MODEL,SERIAL                # find the names
bash 04-create-osds.sh /dev/sdX /dev/nvme0n1pN      # each data disk, always the same nvme part
```

The script refuses the system disk and disks that already belong to Ceph, but **read the
model and serial number before you say yes**.

After the last one, save the encryption keys **outside the cluster**, in a
password manager. Repeat this after every disk you add or replace:

```bash
ceph config-key dump | grep dm-crypt
```

**Checkpoint 6**: `ceph osd tree` shows one OSD per data disk (18 if all
work), all `up`; `ceph -s` says
`HEALTH_OK`.

## Phase 7: Storage pools (any node)

```bash
bash 05-create-pools.sh
```

**Checkpoint 7**: `ceph -s` is `HEALTH_OK` after a few minutes, and `ceph df` shows
about 27.3 TiB raw (30 TB), if all disks work.

## Phase 8: Try a failure while nothing is at stake

1. `bash 99-health-check.sh` passes on all nodes.
2. Reboot node3. `ceph -s` on node1 shows a warning, `pvecm status` stays quorate.
3. node3 comes back, and Ceph returns to `HEALTH_OK` by itself.
4. If you built the fabric: unplug one mesh cable. After about 15 seconds all pings of
   checkpoint 4 answer again. Plug it back in.

**Checkpoint 8**: all of that happened.

## The NAS

Do steps 1 to 7 of docs/19, *Set it up*. You can do steps 1 to 6 any time before, for example while
the disks are being tested.

**Checkpoint NAS**: `zpool status` on the NAS says ONLINE for all disks, `pvesm status` on a node shows
`pbs` as active, and **both keys** are in your password manager.

## Phase 9: Create the guests

*Each node* (each creates only the guests planned for it in `cluster.env`):

```bash
bash 11-create-core-lxcs.sh all
bash 10-create-servarr-vm.sh
bash 12-create-haos-vm.sh            # optional: Home Assistant
bash 13-create-cloud-vms.sh
bash 14-create-photos-vm.sh
bash 15-create-wazuh-vm.sh
bash 16-create-ai-vm.sh
```

All of them can be run again safely. If one stops half-way, it says what to remove.

*Any node*, in this order. Wait for each to finish:

```bash
bash deploy-guest.sh cloud-data
bash deploy-guest.sh cloud1
bash deploy-guest.sh cloud2
bash deploy-guest.sh servarr
bash deploy-guest.sh photos
bash deploy-guest.sh wazuh
bash deploy-guest.sh ai
```

The AI server runs on the CPU for now. The GTX 960 is not used for it (docs/16).

### First-run steps

Several apps start with a public default password or hand the admin role to the
first visitor. Do these the same day.

| Order | What | Where |
|---|---|---|
| 1 | AdGuard: setup wizard on **both** instances, DNS names; then set the router's DHCP DNS to 10.0.0.5 and 10.0.0.9 | docs/09 |
| 2 | Install the home certificate from `http://home.lan` on your devices | docs/09 |
| 3 | WireGuard: forward UDP 51820 to 10.0.0.7, add your phone | docs/09 |
| 4 | ntfy login, Uptime Kuma account and monitors | docs/09 |
| 5 | AI chat: first account becomes admin | docs/16 |
| 6 | Nextcloud, Firefly, Paperless and the household apps; **change the default logins** | docs/10 |
| 7 | Media apps, in the order given. Torrents stay off until you add your Proton key | docs/08 |
| 8 | Immich: first account becomes admin | docs/11 |
| 9 | Wazuh: log in with the generated password, install the agents | docs/14 |
| 10 | Home Assistant: reserve 10.0.0.21 for it in the router, restart it, create your account, trust the proxy | docs/09 |
| 11 | Remote desktops, Forgejo account, Taiga: optional | docs/15, 09, 10 |

**Checkpoint 9**: `http://home.lan` opens on a phone in your Wi-Fi, and again over
mobile data through WireGuard. Every tile you deployed works. (The *traffic* tile
comes in Phase 12.)

## Phase 10: High availability

*Any node*:

```bash
bash 20-enable-ha.sh
```

Check in *Datacenter → HA* that cloud1 and cloud2 are on different nodes, and
adguard and adguard2 too.

**Drill**: pull the power of a node that runs cloud1 but neither Caddy (102) nor
cloud-data (202). With the default plan that is node1.

| After | Expect |
|---|---|
| ½ min | after a pause of at most about this long, DNS and Nextcloud work again |
| 1–2 min | the node is declared dead |
| 3–5 min | its guests run on the other two nodes |
| power back | Ceph heals. Guests stay where they are; `20-enable-ha.sh` prints the commands to move them back |

**Checkpoint 10**: it went like that, without your help.

## Phase 11: Backups

Copies on `cephfs` are convenient but die with the cluster, so they do not count.

1. The NAS already has the nightly job (docs/19). Start it once now: *Datacenter → Backup → Run now*.
2. No NAS? Then set up another target outside the cluster (docs/09, Backups), put its storage name in
   `BACKUP_STORAGE` in `cluster.env` and copy the repo to the nodes again (Phase 3).
3. **Restore one guest** from it under a new ID, look inside, and delete it. *Any
   node*, with `pbs` as the name of your storage:
   ```bash
   pvesm list pbs --vmid 107                      # copy the name of the newest backup
   pct restore 999 <that name> --storage vm-pool --unique 1
   pct set 999 --delete net0 --onboot 0           # no network: 107 still uses the address
   pct start 999 && sleep 30
   pct exec 999 -- curl -fsS http://127.0.0.1:3000/api/healthz    # must say "pass"
   pct stop 999 && pct destroy 999
   ```
4. Store outside the cluster, in a password manager that does *not* run on it:
   - the root password and the disk keys from Phase 6;
   - the encryption key of the backups and the root password of the NAS (docs/19).
     Without that key every backup is lost together with the cluster;
   - the key of the media, `/etc/zfs/media.key` on the NAS;
   - the `.env` files of the VMs. *Any node* prints them:
     ```bash
     for g in media@10.0.0.20 cloud@10.0.0.{22..27}; do
       echo "### $g"
       ssh -o UserKnownHostsFile=/root/.ssh/known_hosts_guests "$g" 'tail -n +1 ~/*/.env'
     done
     ```
   - `/etc/wireguard/` from LXC 103;
   - all passwords you set in Phase 9.

**When you need a backup for real**: `pct restore <id> <name> --storage vm-pool` for a
container, `qmrestore <name> <id> --storage vm-pool` for a VM, with the guest's own ID.
If the old one still exists, take it out of HA first (`ha-manager remove ct:<id> --purge 0`, or
`vm:<id>`), stop it and delete it. Without `--purge 0` the rule that keeps cloud1 and cloud2, or
the two AdGuards, on different nodes loses one of the pair for good. Run `20-enable-ha.sh` after
the restore. If the whole cluster is lost, repeat Phases 1–7, add the
backup storage with your saved encryption key, restore each guest on its planned node,
then do Phases 10, 12 and 13.
The restored VMs do not know the SSH keys of the new nodes: log in from your PC and add
the lines of a node's `/root/.ssh/authorized_keys` to theirs, or `deploy-guest.sh` cannot
get in.
VMs 200, 206 and 207 come back *without* their data disk, which is not in the backup.
Make 206 new instead (Phase 9). Give 200 and 207 a new empty disk before you start them, then
let the deploy format it. Settings, passwords and AI chats are back, the media is still on the
NAS, and the AI model is downloaded again. (This order is worked out from the scripts and has not
been tried on a real VM.)

```bash
qm set 200 --scsi1 vm-pool:100,discard=on,iothread=1,backup=0
qm start 200
bash deploy-guest.sh servarr

qm set 207 --scsi1 vm-pool:50,discard=on,iothread=1,backup=0
qm start 207
bash deploy-guest.sh ai
```

The GPU workers (211–213) hold nothing: run `27-add-p40.sh` on their nodes (docs/18).

**Checkpoint 11**: a restored guest booted, and its backup came from outside the
cluster.

## Phase 12: Hardening and monitoring

```bash
bash 21-harden-nodes.sh              # each node
bash 21-harden-nodes.sh --keys-only  # each node; needs your key in cluster.local.env
bash 23-install-ntopng.sh            # each node; note the password it prints
bash 22-enable-firewall.sh           # any node, once. It asks twice
```

Switch on two-factor login for `root@pam` (docs/13).

**Checkpoint 12**: you can still log in to every node by SSH key and web page.

## Phase 13: The maintenance agent

*Each node*:

```bash
bash 18-create-aiops-lxc.sh
```

It watches the cluster, alerts your phone, and has the local AI write a daily
report. It also decides what it *would* do about each problem, and only records it.
What it may do alone, and when, is up to you (docs/17).

The models have to pass an exam once, one to two hours without a graphics card. The agent takes it by itself the next
night. Look at the result the day after, on the node that runs LXC 109: `pct exec 109 -- aiops status`

Then answer *Right* or *Wrong* when it asks on your phone. After a month, read *The stages* in docs/17.

It did not exist in Phase 10, so put it under HA now. *Any node*:

```bash
bash 20-enable-ha.sh
```

**Checkpoint 13**: every line of the self-test at the end says `ok`, your phone got the test message, and
`pct exec 109 -- aiops status` shows stage 0. The line *second level* may say `--` while its model is still loading,
up to 10 minutes. The day after, the exam has a result. If it failed, go on: docs/17 says what that means.

**With Wazuh**, switch on the security guard now: docs/21, *Set it up*.

## Phase 14: When a Tesla P40 arrives

Up to three, one per node, in any order. **Now**, on *each node*, see whether it is ready
(this changes nothing and needs no card):

```bash
bash 27-add-p40.sh --check
```

Then buy power supplies, cables and fans with the table in docs/18.

**On the day**: follow *A card arrives* in docs/18. The core of it, on the node that
holds the card:

```bash
bash 27-add-p40.sh                   # reserves the card, asks for a reboot
bash 27-add-p40.sh                   # after the reboot: creates and starts the worker
```

**Checkpoint 14**: the worker is green on `http://10.0.0.27:8404`, and
`measure.py 30` in its VM ends with `ok`.

---

## Final check

- [ ] `99-health-check.sh` passes on all nodes; Ceph has one OSD per data disk and is `HEALTH_OK`
- [ ] Every tile works at home and over WireGuard
- [ ] No default password is left (table in Phase 9)
- [ ] A test download is hard-linked into the library and plays in Jellyfin
- [ ] The torrent client's public address is Proton's, not yours (docs/08)
- [ ] A photo uploads from the phone
- [ ] An alert reached your phone: stop a container and wait
- [ ] The power-pull drill passed
- [ ] A backup from outside the cluster was restored
- [ ] The router forwards only UDP 51820
- [ ] Keys and passwords are stored outside the cluster

## Repairs

### One guest, made new

This **deletes everything in it**, also its data disk. For cloud-data and photos restore a backup
instead (Phase 11). Example: cloud1. On the node where it runs now:

```bash
ha-manager remove vm:203 --purge 0   # keeps the rule for the pair
qm stop 203 && qm destroy 203
```

Then its create script on its planned node, and `deploy-guest.sh cloud1` and `20-enable-ha.sh` on any
node. If the deploy complains about the SSH host key, run the command it prints.

### A node whose system disk died

Its Ceph databases are gone too, so all its data disks have to be filled again. The other two nodes
hold everything: **do not restart either of them until this is done.** Example: node3. (The cluster
steps were tried with real Proxmox packages, the Ceph steps were not.)

1. *node1* (or node2, if node1 died). Move Wazuh first if it was on the dead node (docs/06, *Starting
   a guest by hand*). A GPU worker is lost: delete its file in `/etc/pve/nodes/node3/qemu-server/`.
   ```bash
   pvecm delnode node3                              # "Could not kill node" is normal
   ceph osd tree                                    # note the numbers under node3
   ceph osd purge <number> --yes-i-really-mean-it   # once for each of them
   ceph osd crush remove node3
   ceph mon remove node3
   pveceph mds destroy node3
   nano /etc/pve/ceph.conf                          # remove [mon.node3], and its address after mon_host
   ```
2. *Your PC*: `ssh-keygen -R 10.0.0.13`. Then Phases 2, 3 and 4 for the new node, with the same name
   and address as before.
3. *The new node* joins through one that lives. Not with `02-create-cluster.sh`: on node1 that would
   start a second cluster, and with the fabric its ping test cannot work yet.
   ```bash
   pvecm add 10.0.0.11 --link0 10.0.0.13 --link1 10.10.10.13     # living node, own LAN, own mesh
   ```
   If the others use the fabric, do docs/02, step 3 on this node now.
4. *The new node*: Phase 6 without `init`. The script says how to clear the old data disks. Then
   `05-create-pools.sh` (it adds what is missing), and save the disk keys again.
5. Wait for `HEALTH_OK`, which takes hours. Then run `20-enable-ha.sh`, and Phase 12 without the
   firewall on this node.
6. The guests do not know the new node's SSH key. *node1*:
   ```bash
   for g in media@10.0.0.20 cloud@10.0.0.{22..27}; do
     grep root@node3 /etc/pve/priv/authorized_keys |
       ssh -o UserKnownHostsFile=/root/.ssh/known_hosts_guests "$g" 'cat >> .ssh/authorized_keys'
   done
   ```

**In your calendar**: the Proton key expires after a year (docs/08). Updates for
nodes and apps, monthly (docs/09). A test restore, twice a year.

# 19: The NAS: media and backups on the old hard disks

A fourth machine, **not part of the cluster**. It runs Proxmox Backup Server and does two jobs:

- it stores films, series, music and downloads. Jellyfin and the other apps stay in the
  cluster and read them over the network;
- it takes an encrypted backup of every guest, every night.

```
 cluster (3 nodes, Ceph, three copies)              NAS (6 × 3 TB, any two may die)
 apps, databases, photos, documents   ──backup──▶   tank/backup
 Jellyfin, Sonarr, qBittorrent ...    ──NFS─────▶   tank/media
```

**What this means:**

| | |
|---|---|
| The NAS is off or broken | no media and no media apps until it is back; everything else keeps running |
| A node dies | the media apps start on another node after a few minutes, as before |
| Two NAS disks die | nothing is lost |
| The NAS burns or is stolen | the media is gone. It can be downloaded again, and is in no backup |
| Power | the NAS has to be on whenever you watch or download, so in practice always |

Photos and documents are **not** here. They are in the cluster, and their backup is here: two
places. To keep the media in the cluster instead, set `MEDIA_ON="ceph"` (docs/00 says how much
space that needs).

> Tried with the real Proxmox VE 9.3 and Proxmox Backup Server 4.2 in containers: the backup
> user, the encryption, the nightly job, one backup and restore. **Not tried**: ZFS on real disks,
> and the NFS share under load.

## The machine

| Part | Needs |
|---|---|
| Disks | the six 3 TB disks of the nodes, if they pass the test (docs/00). At least four |
| Places | six 3.5 inch bays, six SATA ports, six power plugs |
| System | a small SSD of its own |
| Memory | 16 GB at least. Ours has 32 GB: ZFS uses the rest to keep often-read data in memory |
| Network | 1 GbE is enough: about 110 MB/s, several films at once. A first backup of 1 TB takes about 3 hours |

### Where the disks come from

From the nodes: two 3 TB disks each. Test them there first (`test-disks.sh --long`, docs/00), and move
only those that are `GOOD` or `WATCH`. Write the serial number of each on a piece of tape.

- **Ceph is not installed yet**: just move them. This is the best moment.
- **Ceph already runs on them**: get them out one at a time, as in docs/05, *From hard disks to SSDs*,
  step 3. The four 1 TB disks that stay in each node must then hold everything, so first check that
  `ceph df` shows less than 2 TB *STORED*, and move the media elsewhere if it is more.

Make the pool when all disks are there: that is simpler than adding some later.

With fewer than six good disks, lower the two limits in `cluster.env` first:

| Good 3 TB disks | Space | `NAS_MEDIA_GB` | `NAS_BACKUP_GB` |
|---|---|---|---|
| 6 | 10.9 TiB | 5000 | 4000 |
| 5 | 8.2 TiB | 3500 | 3000 |
| 4 | 5.4 TiB | 2500 | 2000 |

## Set it up

Do this **before** Phase 9 of the RUNBOOK. The media VM needs the share when it is deployed.

1. **Install** [Proxmox Backup Server](https://www.proxmox.com/en/downloads) on the system SSD.
   In the installer: name `nas.home.lan`, address 10.0.0.30/24, gateway and DNS 10.0.0.254, and
   a root password of its own. **Choose the right target disk.**
2. **Copy the repo** to it, from your PC: the command of RUNBOOK Phase 3 with 10.0.0.30.
3. *NAS*: find the names of the disks and test them, if you have not yet:

   ```bash
   cd /root/servarr/scripts
   ls -l /dev/disk/by-id | grep -v part          # use the ata-... names
   ```
4. *NAS*: **this erases the disks.** The script lists them and asks first.

   ```bash
   bash 40-setup-nas.sh /dev/disk/by-id/ata-A /dev/disk/by-id/ata-B ...   # all six
   ```
   At the end it prints a password, a fingerprint, and where the key of the media is.
5. **Save** `/etc/zfs/media.key` in your password manager. Without it the media is lost if the
   system SSD dies.
6. *NAS web page*, `https://10.0.0.30:8007`: *Configuration → Notifications*, add your mail server
   and press *Test*. Otherwise nobody tells you about a dead disk.
7. *Any node*, once the storage pools exist (RUNBOOK Phase 7):

   ```bash
   bash 41-connect-backups.sh
   ```
   It asks for the password and the fingerprint, makes the encryption key, shows it, and sets up
   the nightly job at 03:30. **Save that key outside the cluster and the NAS.** Without it, no
   backup can be read once the cluster is lost.
8. Uptime Kuma: add a *Ping* monitor for 10.0.0.30.

Both scripts can be run again: they add only what is missing. On the NAS, leave the disks away then.

## What the scripts set up

- **ZFS, RAIDZ2**: any two disks may die. A damaged block is noticed and repaired by itself;
  Debian checks all disks once a month.
- **The media is encrypted** on the disks, so a dead disk can go in the bin. The key is on the
  system SSD and loads by itself. Wipe that SSD before you give it away.
- **The share is open to one address only**, the media VM (10.0.0.20). To copy files from your PC,
  use the SMB share of that VM (docs/08).
- **The cluster may write and read backups but not delete them.** Someone who takes over a node
  cannot destroy your old backups. The NAS deletes them itself: it keeps 7 daily, 4 weekly and
  6 monthly ones, checks them on Sundays and frees the space on Saturdays.

## When something breaks

**A disk dies.** The mail names it; `zpool status` shows it too. Put a new one of at least the same
size in its place:

```bash
zpool replace tank <old name from zpool status> /dev/disk/by-id/ata-NEW
zpool status                                      # until "resilvered"
```

**The system SSD dies.** Install again, copy the repo, then:

```bash
mkdir -p /etc/zfs && nano /etc/zfs/media.key      # the key you saved, one line
chmod 600 /etc/zfs/media.key
zpool import -f tank && zfs load-key -a && zfs mount -a
proxmox-backup-manager datastore create backup /tank/backup --reuse-datastore true
bash 40-setup-nas.sh                              # without disks
```

The password and the fingerprint are new. *Any node*, with those that the script printed:

```bash
pvesm set pbs --password 'NEW' --fingerprint 'NEW'
```

**The cluster is lost.** In the new one, *before* you run `41-connect-backups.sh`: *Datacenter → Storage
→ Add → Proxmox Backup Server*, ID `pbs`, server 10.0.0.30, datastore `backup`, user `pve@pbs`, and on the
tab *Encryption* **Upload an existing client encryption key**. Then continue in the RUNBOOK, Phase 11.

**The media apps do not start.** The VM waits for the share, for up to a day after a boot. Is the NAS
on? In the VM: `systemctl status mnt-data.mount`, on the NAS: `exportfs -v`.

## A second copy elsewhere

The NAS is in the same house, so fire and theft can take both. Make a spare disk a *removable
datastore* in the web page of the NAS, sync to it once a month and keep it at a friend's. The backups
on it stay encrypted.

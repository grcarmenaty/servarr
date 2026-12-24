#!/usr/bin/env bash
# Wipe a disk and turn it into a Ceph OSD. Run on the node that owns the disk,
# once per data disk.
#
#   bash 04-create-osds.sh /dev/sdb
#   bash 04-create-osds.sh /dev/sdb /dev/sda4   # optional 2nd arg: SSD DB/WAL device
#
# THE TARGET DISK IS WIPED IRREVERSIBLY. The script shows the disk and asks
# for confirmation first.

source "$(dirname "$0")/lib.sh"
require_root
require_pve

DISK="${1:-}"
DB_DEV="${2:-}"

[[ -n "$DISK" ]] || die "usage: $0 /dev/sdX [db_device]"
[[ -b "$DISK" ]] || die "$DISK is not a block device"
[[ -z "$DB_DEV" || -b "$DB_DEV" ]] || die "$DB_DEV is not a block device"
[[ -f /etc/pve/ceph.conf ]] || die "Ceph not initialized — run 03-setup-ceph.sh first"

DISK="$(readlink -f "$DISK")"        # accept /dev/disk/by-id/... too

# refuse the OS disk (root is an LVM volume: follow it down to the disks)
ROOT_DISKS="$(lsblk -nrspo NAME,TYPE "$(findmnt -no SOURCE /)" | awk '$2 == "disk" {print $1}')" || true
[[ -n "$ROOT_DISKS" ]] || die "cannot tell which disk holds the root filesystem — refusing to wipe anything"
if grep -qxF "$DISK" <<<"$ROOT_DISKS"; then
    die "$DISK holds the root filesystem — refusing"
fi

# refuse OSDs: they are never mounted, so the mount check below misses them
if lsblk -nro NAME "$DISK" | grep '^ceph--' >/dev/null || ceph-volume lvm list "$DISK" >/dev/null 2>&1; then
    lsblk -o NAME,SIZE,TYPE,MODEL,SERIAL "$DISK"
    ceph-volume lvm list "$DISK" || true
    die "$DISK is already a Ceph OSD (id above). To replace it: docs/07-troubleshooting.md. If it is a leftover of an OLD cluster: ceph-volume lvm zap $DISK --destroy"
fi

# refuse mounted disks
if [[ -n "$(lsblk -no MOUNTPOINT "$DISK" | tr -d '[:space:]')" ]]; then
    lsblk "$DISK"
    die "$DISK has mounted partitions — unmount first if you really mean it"
fi

echo
lsblk -o NAME,SIZE,TYPE,FSTYPE,MODEL,SERIAL "$DISK"
echo
confirm "WIPE ${DISK} and create a Ceph OSD on it?" || die "aborted"

log "Zapping ${DISK}"
ceph-volume lvm zap "$DISK" --destroy

OSD_OPTS=()
if [[ "${OSD_ENCRYPT:-no}" == "yes" ]]; then
    OSD_OPTS+=(--encrypted 1)
    log "Creating LUKS-encrypted OSD on ${DISK}"
else
    log "Creating OSD on ${DISK}"
fi
if [[ -n "$DB_DEV" ]]; then OSD_OPTS+=(--db_dev "$DB_DEV"); fi
pveceph osd create "$DISK" "${OSD_OPTS[@]}"

if [[ -n "${OSD_MEMORY_TARGET}" ]]; then
    log "Setting osd_memory_target=${OSD_MEMORY_TARGET} (cluster-wide)"
    ceph config set osd osd_memory_target "${OSD_MEMORY_TARGET}"
fi

echo
ceph osd tree
if [[ "${OSD_ENCRYPT:-no}" == "yes" ]]; then
    echo
    log "This OSD has a NEW encryption key. After the last disk, save all keys"
    log "outside the cluster:  ceph config-key dump | grep dm-crypt   (docs/05-ceph.md)"
fi

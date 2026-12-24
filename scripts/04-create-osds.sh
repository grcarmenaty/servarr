#!/usr/bin/env bash
# Wipe a disk and turn it into a Ceph OSD. Run on the node that owns the disk,
# once per data disk.
#
#   bash 04-create-osds.sh /dev/sdb
#   bash 04-create-osds.sh /dev/sdb /dev/nvme0n1p4   # hard disk, database on an SSD
#
# The database device is an empty SSD, or an empty partition of one. Give the same
# one for every hard disk of the node: they share it, 2% of each disk's size
# (OSD_DB_GB overrides that). If it dies, all OSDs that use it are lost, like a
# whole node (docs/05).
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

# Database volumes without tags belong to no OSD: ceph-volume tags them before it writes
# anything. An interrupted or failed run leaves them behind, and they fill the SSD.
drop_unused_dbs() {
    local lv
    for lv in $(lvs --noheadings --separator '|' -o lv_name,lv_tags -S "vg_name=$1" | awk -F'|' '{gsub(/ /, "", $1)} $1 ~ /^osd-db-/ && $2 == "" {print $1}'); do
        log "Removing ${lv}, an empty database left by a run that failed"
        lvremove -y "$1/$lv"
    done
}

# ── the database device: every check before anything is wiped ─────────────
rotating() { grep -q 1 <<<"$(lsblk -dno ROTA "$1")"; }
if [[ -n "$DB_DEV" ]]; then
    DB_DEV="$(readlink -f "$DB_DEV")"
    [[ "$DB_DEV" != "$DISK" ]] || die "the disk and its database device are the same"
    if grep -qxF "$DB_DEV" <<<"$ROOT_DISKS"; then
        die "$DB_DEV is the whole system disk. Make one empty partition on it for the databases and give that (docs/05)"
    fi
    if rotating "$DB_DEV"; then die "$DB_DEV is a hard disk: a database there only slows things down"; fi
    db_gb="${OSD_DB_GB:-}"
    if [[ -z "$db_gb" ]]; then
        db_gb=$(( $(blockdev --getsize64 "$DISK") / 50 / 1024**3 ))
        if (( db_gb < 30 )); then db_gb=30; fi
    fi
    vg="$(pvs --noheadings -o vg_name "$DB_DEV" 2>/dev/null | tr -d ' ' || true)"
    if [[ "$vg" == ceph-* ]]; then                  # already serves other disks
        drop_unused_dbs "$vg"
        free_gb="$(vgs --noheadings --units g --nosuffix -o vg_free "$vg" | awk '{print int($1)}')"
    elif [[ -n "$vg" || -n "$(wipefs "$DB_DEV" 2>&1)" || "$(lsblk -nro NAME "$DB_DEV" | wc -l)" -ne 1 ]]; then
        lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT "$DB_DEV"
        die "$DB_DEV is not empty and holds no Ceph databases — refusing to use it. If nothing on it matters: wipefs -a $DB_DEV"
    else
        free_gb=$(( $(blockdev --getsize64 "$DB_DEV") / 1024**3 - 1 ))
    fi
    (( free_gb >= db_gb )) || die "$DB_DEV has ${free_gb} GB free, this disk's database needs ${db_gb} (or set OSD_DB_GB in cluster.env)"
elif rotating "$DISK"; then
    warn "$DISK is a hard disk and you gave no SSD for its database. That is much slower,"
    warn "and hard to change later: usage: $0 $DISK <empty SSD or SSD partition>"
    confirm "Continue without a database on an SSD?" || die "aborted, nothing changed"
fi

echo
lsblk -o NAME,SIZE,TYPE,FSTYPE,MODEL,SERIAL "$DISK"
if [[ -n "$DB_DEV" ]]; then echo; echo "Database: ${db_gb} GB on ${DB_DEV} (${free_gb} GB free there)"; fi
echo
confirm "WIPE ${DISK} and create a Ceph OSD on it?" || die "aborted"

# pveceph takes a partition of type "Linux LVM" for one that already has a volume
# group, and then fails after the disk is wiped. So make the group here.
if [[ -n "$DB_DEV" && -z "$vg" ]]; then
    vg="ceph-$(cat /proc/sys/kernel/random/uuid)"
    vgcreate "$vg" "$DB_DEV"
fi

log "Zapping ${DISK}"
ceph-volume lvm zap "$DISK" --destroy

OSD_OPTS=()
if [[ "${OSD_ENCRYPT:-no}" == "yes" ]]; then
    OSD_OPTS+=(--encrypted 1)
    log "Creating LUKS-encrypted OSD on ${DISK}"
else
    log "Creating OSD on ${DISK}"
fi
if [[ -n "$DB_DEV" ]]; then OSD_OPTS+=(--db_dev "$DB_DEV" --db_dev_size "$db_gb"); fi
if ! pveceph osd create "$DISK" "${OSD_OPTS[@]}"; then
    if [[ -n "$DB_DEV" ]]; then drop_unused_dbs "$vg" || true; fi
    die "the OSD was not created — see the messages above. You can run this again"
fi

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

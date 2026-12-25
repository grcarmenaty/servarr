#!/usr/bin/env bash
# Turn a fresh Proxmox Backup Server into the NAS (docs/19): one ZFS pool on the old
# hard disks, a share for the media VM, and a place for the cluster's backups. Run it
# ON THE NAS, as root. Safe to re-run without disks: it then only repairs settings.
#
#   bash 40-setup-nas.sh /dev/disk/by-id/ata-A /dev/disk/by-id/ata-B ...   # first time
#   bash 40-setup-nas.sh                                                   # again
#
# THE DISKS ARE ERASED. RAIDZ2: any two of them may die. At least four; six are better.

source "$(dirname "$0")/lib.sh"
require_root
command -v proxmox-backup-manager >/dev/null || die "this is not a Proxmox Backup Server (docs/19)"
command -v pveversion >/dev/null && die "this is a Proxmox VE node. The NAS must be a machine of its own"
servarr_data_gb >/dev/null       # checks MEDIA_ON
DISKS=("$@")
KEY=/etc/zfs/media.key
export DEBIAN_FRONTEND=noninteractive

log "1/5 Packages"
for f in /etc/apt/sources.list.d/pbs-enterprise.sources /etc/apt/sources.list.d/pbs-enterprise.list; do
    if [[ -f "$f" ]]; then mv "$f" "$f.disabled"; fi        # needs a paid subscription
done
cat > /etc/apt/sources.list.d/pbs-no-subscription.sources <<EOF
Types: deb
URIs: http://download.proxmox.com/debian/pbs
Suites: $(. /etc/os-release && echo "$VERSION_CODENAME")
Components: pbs-no-subscription
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
EOF
apt-get update -q
apt-get install -y -q nfs-kernel-server smartmontools zfs-zed unattended-upgrades

log "2/5 The pool"
if zpool list "$NAS_POOL" >/dev/null 2>&1; then
    [[ ${#DISKS[@]} -eq 0 ]] || die "the pool ${NAS_POOL} exists already. Run this without disks"
elif [[ -n "$(zpool import 2>/dev/null | awk -v p="$NAS_POOL" '$1 == "pool:" && $2 == p')" ]]; then
    die "there is a pool ${NAS_POOL} on these disks already. To use it again: zpool import -f ${NAS_POOL}, then run this without disks"
else
    [[ ${#DISKS[@]} -ge 4 ]] || die "give at least four disks, as /dev/disk/by-id/ata-... (ls -l /dev/disk/by-id)"
    root_disks="$(lsblk -nrspo NAME,TYPE "$(findmnt -no SOURCE /)" 2>/dev/null | awk '$2 == "disk" {print $1}')" || true
    declare -A seen=()
    for d in "${DISKS[@]}"; do
        [[ "$d" == /dev/disk/by-id/* ]] || die "${d}: use the name under /dev/disk/by-id, it does not change when a cable moves"
        [[ -b "$d" ]] || die "${d} does not exist"
        real="$(readlink -f "$d")"
        [[ "$(lsblk -dno TYPE "$real")" == disk ]] || die "${d} is a partition, not a disk"
        [[ -z "${seen[$real]:-}" ]] || die "${d} is the same disk as ${seen[$real]}"
        seen[$real]="$d"
        if grep -qxF "$real" <<<"$root_disks"; then die "${d} holds this system"; fi
        if [[ -n "$(lsblk -nro MOUNTPOINT "$real" | tr -d '[:space:]')" ]]; then die "${d} is in use (mounted)"; fi
    done
    echo; lsblk -dno NAME,SIZE,MODEL,SERIAL "${!seen[@]}"; echo
    confirm "ERASE these ${#DISKS[@]} disks and make the pool ${NAS_POOL} of them?" || die "aborted, nothing changed"
    for d in "${!seen[@]}"; do wipefs -aq "$d"; done
    zpool create -o ashift=12 -O compression=lz4 -O xattr=sa -O acltype=posixacl -O relatime=on \
        -O canmount=off -O mountpoint="/${NAS_POOL}" "$NAS_POOL" raidz2 "${DISKS[@]}"
fi

# The media is encrypted on the disks, so a dead or sold disk tells nothing. The key is on
# this machine's system disk and loads by itself. Backups are encrypted by the cluster.
if ! zfs list "${NAS_POOL}/media" >/dev/null 2>&1; then
    [[ ! -e "$KEY" ]] || die "${KEY} exists, but the media dataset does not. Is this the right pool? Move the key away if you really want to start again"
    mkdir -p /etc/zfs; (umask 077; openssl rand -hex 32 > "$KEY")
    zfs create -o encryption=aes-256-gcm -o keyformat=hex -o keylocation="file://${KEY}" \
        -o recordsize=1M -o setuid=off -o devices=off "${NAS_POOL}/media"
fi
zfs list "${NAS_POOL}/backup" >/dev/null 2>&1 || zfs create -o recordsize=1M "${NAS_POOL}/backup"
zfs set quota="${NAS_MEDIA_GB}G" "${NAS_POOL}/media"
zfs set quota="${NAS_BACKUP_GB}G" "${NAS_POOL}/backup"
size="$(( $(zfs list -Hpo available "$NAS_POOL" || echo 0) + $(zfs list -Hpo used "$NAS_POOL" || echo 0) ))"
if [[ $size -gt 0 && $(( (NAS_MEDIA_GB + NAS_BACKUP_GB) * 1024**3 )) -gt $(( size / 100 * 90 )) ]]; then
    warn "NAS_MEDIA_GB and NAS_BACKUP_GB together leave less than 10% of the pool free: make them smaller in cluster.env (docs/19) and run this again"
fi
mkdir -p /etc/systemd/system/zfs-mount.service.d /etc/systemd/system/nfs-server.service.d
printf '[Service]\nExecStartPre=-/usr/sbin/zfs load-key -a\n' > /etc/systemd/system/zfs-mount.service.d/load-key.conf
printf '[Unit]\nWants=zfs-mount.service\nAfter=zfs-mount.service\n' > /etc/systemd/system/nfs-server.service.d/after-zfs.conf
systemctl daemon-reload

log "3/5 The share for the media VM (${SERVARR_IP} only)"
# "mountpoint": export nothing while the pool is not there. no_root_squash: the media VM
# sets the owners of its folders; only that one address may connect.
mkdir -p /etc/exports.d
echo "/${NAS_POOL}/media ${SERVARR_IP}(rw,sync,no_subtree_check,no_root_squash,mountpoint)" > /etc/exports.d/media.exports
systemctl enable nfs-server
systemctl restart nfs-server
exportfs -ra

log "4/5 The backups"
pbm() { proxmox-backup-manager "$@"; }
has() { # has <kind> <name>. A failing query must not look like "does not exist".
    local out; out="$(pbm "$1" list --output-format json)" || die "the backup server does not answer: systemctl status proxmox-backup"
    python3 -c 'import json,sys; sys.exit(not any(sys.argv[1] in x.values() for x in json.loads(sys.argv[2])))' "$2" "$out"
}
has datastore backup || pbm datastore create backup "/${NAS_POOL}/backup" --gc-schedule 'sat 06:00'
if ! has user pve@pbs; then
    (umask 077; openssl rand -hex 20 > /root/pve-password)
    pbm user create pve@pbs --password "$(cat /root/pve-password)" --comment 'The cluster: may write and read backups, not delete them'
fi
pbm acl update /datastore/backup DatastoreBackup --auth-id pve@pbs
has prune-job keep || pbm prune-job create keep --store backup --schedule daily --keep-daily 7 --keep-weekly 4 --keep-monthly 6
has verify-job check || pbm verify-job create check --store backup --schedule 'sun 08:00'

log "5/5 Done"
zpool status -x "$NAS_POOL"; zfs list -o name,quota,used,avail "${NAS_POOL}/media" "${NAS_POOL}/backup"
cat <<EOF

  1. Save this key outside the house's machines, with your other passwords. Without it the
     media is lost if this system disk dies:      cat ${KEY}
  2. In the web page https://${NAS_IP}:8007: Configuration → Notifications, add your mail server.
  3. On any node of the cluster:                  bash 41-connect-backups.sh
     It asks for this password and fingerprint:
       password     $(cat /root/pve-password 2>/dev/null || echo "(the one you set)")
       $(pbm cert info | grep -i 'fingerprint' | sed 's/^ *//')
EOF

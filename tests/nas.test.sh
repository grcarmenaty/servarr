#!/usr/bin/env bash
# 40-setup-nas.sh (on the NAS) and 41-connect-backups.sh (on a node), with fake disks.
source /repo/tests/lib.sh
fake_cluster
sed -i 's#/tank#/tmp/tank#g; s#"/${NAS_POOL}#"/tmp/${NAS_POOL}#g; s#/etc/zfs/media.key#/tmp/media.key#' 40-setup-nas.sh
stub() { rm -f "/tmp/stubs/$1"; { echo '#!/bin/bash'; echo "echo \"$1 \$*\" >> \$CALLS"; cat; } > "/tmp/stubs/$1"; chmod +x "/tmp/stubs/$1"; }
stub zpool <<<'case "$1" in list) [ -e /tmp/pool ] ;; create) touch /tmp/pool ;; import) [ -z "$OLD_POOL" ] || printf "   pool: tank\n     id: 1\n"; [ -n "$OLD_POOL" ] ;; esac'
stub zfs <<<'n="${@: -1}"; f="/tmp/ds-${n//\//_}"; case "$1" in list) [[ $2 == -Hpo ]] && { [ "$3" = used ] && echo 0 || echo "${FREE:-11987456360448}"; exit; }; [[ $2 == -o ]] || [ -e "$f" ] ;; create) touch "$f" ;; esac'
stub lsblk <<<'case "$*" in "-dno TYPE "*p1) echo part ;; "-dno TYPE"*) echo disk ;; -nrspo*) echo "/dev/d9 disk" ;; "-nro MOUNTPOINT /dev/d8") echo /mnt/x ;; esac'
stub findmnt <<<'echo /dev/d9p1'
for c in wipefs exportfs; do stub $c </dev/null; done
# state of the backup server in /tmp/pbs-<kind>
stub proxmox-backup-manager <<'S'
[ -z "$PBS_DOWN" ] || exit 1
case "$1 $2" in
    *" list") echo -n '['; paste -sd, /tmp/pbs-$1 2>/dev/null | tr -d '\n'; echo ']' ;;
    *" create") echo "{\"id\":\"$3\"}" >> /tmp/pbs-$1 ;;
    "cert info") echo "Fingerprint (sha256): aa:bb" ;;
esac
S
B=/dev/disk/by-id; mkdir -p $B /etc/systemd/system /usr/share/keyrings
for i in 1 2 3 4 5 6 8 9 1p1; do mknod /dev/d$i b 7 $((200 + ${i%p1})); ln -s /dev/d$i $B/ata-D$i; done; ln -s /dev/d1 $B/wwn-1
nas() { echo "${ANSWER:-y}" | bash 40-setup-nas.sh "$@"; }

echo "- the NAS"
refute "refuses on a node of the cluster" nas $B/ata-D{1..6}
mv /tmp/stubs/pveversion /tmp/pveversion
refute "needs four disks" nas $B/ata-D{1..3}
refute "a name that can change is refused" nas /dev/d1 /dev/d2 /dev/d3 /dev/d4
refute "the same disk twice" nas $B/ata-D1 $B/wwn-1 $B/ata-D3 $B/ata-D4
refute "the system disk" nas $B/ata-D{1,2,3,9}
refute "a disk in use" nas $B/ata-D{1,2,3,8}
refute "a partition" nas $B/ata-D{1p1,2,3,4}
refute "an old pool on the disks is not overwritten" env OLD_POOL=1 bash -c "echo y | bash 40-setup-nas.sh $B/ata-D1 $B/ata-D2 $B/ata-D3 $B/ata-D4"
ANSWER=n refute "no means no" nas $B/ata-D{1..6}
refute "nothing was erased so far" called 'wipefs|zpool create'
check "yes: sets it up" nas $B/ata-D{1..6}
check "any two disks may die" called 'zpool create .* tank raidz2 /dev/disk/by-id/ata-D1 .*ata-D6$'
check "media encrypted, key private" test "$(stat -c %a /tmp/media.key)" = 600 -a "$(wc -c < /tmp/media.key)" -eq 65
check "... with that key" called 'zfs create -o encryption=aes-256-gcm .*tank/media$'
check "share only for the media VM" grep -qx '/tmp/tank/media 10.0.0.20(rw,.*mountpoint)' /etc/exports.d/media.exports
check "the cluster may not delete backups" called 'acl update /datastore/backup DatastoreBackup --auth-id pve@pbs'
check "old backups are cleaned up and checked" bash -c "grep -q 'gc-schedule' $CALLS && grep -q 'prune-job create' $CALLS && grep -q 'verify-job create' $CALLS"
refute "six disks: room enough" said "less than 10%"
check "limits" called 'zfs set quota=5000G tank/media'
key="$(cat /tmp/media.key)"; : > "$CALLS"
check "again, without disks" nas
refute "creates nothing" called '(zpool|zfs|datastore|user|prune-job|verify-job) create'
check "same key" test "$(cat /tmp/media.key)" = "$key"
check "four disks" env FREE=5937362789990 bash 40-setup-nas.sh
check "... says that the limits are too high" said "less than 10%"
refute "again with disks: refused" nas $B/ata-D{1..6}
refute "backup server down: stops" env PBS_DOWN=1 bash 40-setup-nas.sh
refute "... instead of creating things" called ' create'
rm /tmp/ds-tank_media; refute "media gone but its key there: asks questions first" nas

echo "- the cluster"
mv /tmp/pveversion /tmp/stubs/pveversion
fp="$(printf 'ab:%.0s' {1..31})cd"
stub pvesm <<'S'
case "$1" in status) [ -e /tmp/st ] ;; add) touch /tmp/st; mkdir -p /etc/pve/priv/storage; echo '{"kdf":null}' > /etc/pve/priv/storage/pbs.enc ;; esac
S
stub pvesh <<<'case "$1" in get) cat /tmp/jobs 2>/dev/null || echo "[]" ;; create) echo "[{\"storage\":\"pbs\"}]" > /tmp/jobs ;; esac'
con() { printf '%s\n' "$@" | bash 41-connect-backups.sh; }
refute "a wrong fingerprint is refused" con secret aa:bb y
refute "nothing was added" called 'pvesm add'
refute "key not saved: not finished" con secret "$fp" n
check "storage with an encryption key" called "pvesm add pbs pbs --server 10.0.0.30 --datastore backup --username pve@pbs .*--encryption-key autogen"
check "every night, all guests, with fleecing" called 'pvesh create /cluster/backup --all 1 --storage pbs --schedule 03:30 .*fleecing enabled=1,storage=vm-pool'
: > "$CALLS"; check "again: only the question" con y
refute "nothing twice" called 'pvesm add|pvesh create'
: > /etc/pve/priv/storage/pbs.enc; refute "a storage without encryption is refused" con y

echo "- where the media goes"
check "on the NAS the VM needs little" bash -c '. ./lib.sh; [[ $(servarr_data_gb) == 100 ]]'
echo 'MEDIA_ON=ceph' > cluster.local.env; check "on Ceph a lot" bash -c '. ./lib.sh; [[ $(servarr_data_gb) == 2500 ]]'
echo 'MEDIA_ON=nsa' > cluster.local.env; refute "a typing mistake stops" bash -c '. ./lib.sh; servarr_data_gb'
finish

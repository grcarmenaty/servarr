#!/usr/bin/env bash
# shellcheck shell=bash
# Ceph install, OSDs, pools, health check.
source /repo/tests/lib.sh
fake_cluster
answer() { printf "$1" | bash "${@:2}"; }
# stub <name> < body. The shared stubs are links to one file: remove first.
stub() { rm -f "/tmp/stubs/$1"; printf '#!/bin/bash\necho "$FAKE_NODE %s $*" >> "$CALLS"\n' "$1" > "/tmp/stubs/$1"; cat >> "/tmp/stubs/$1"; chmod +x "/tmp/stubs/$1"; }
printf '#!/bin/bash\n' > /tmp/stubs/sleep; chmod +x /tmp/stubs/sleep

# ── 03: /usr/bin/ceph is on every node, the daemons are not ──
stub pveceph <<'S'
case "$1 $2" in
    install*) read -r a; [ "$a" = y ] || { echo Aborting >&2; exit 1; } ;;
    "mon create") mkdir -p /var/lib/ceph/mon/ceph-$FAKE_NODE; [ $FAKE_NODE = node1 ] && mkdir -p /var/lib/ceph/mgr/ceph-node1; exit 0 ;;
    "mgr create") mkdir /var/lib/ceph/mgr/ceph-$FAKE_NODE || exit 1 ;;
esac
S
check "ceph: install" bash 03-setup-ceph.sh install
check "ceph: the 'ceph' client alone does not count as installed" called 'pveceph install --repository no-subscription'
: > "$CALLS"; touch /usr/bin/ceph-{mon,osd,mds} /usr/sbin/ceph-volume; chmod +x /usr/bin/ceph-{mon,osd,mds} /usr/sbin/ceph-volume
check "ceph: install again" bash 03-setup-ceph.sh install
refute "ceph: ... does nothing" called 'pveceph install'
check "ceph: first monitor (creates its own manager)" bash 03-setup-ceph.sh mon
refute "ceph: ... no second manager" called 'pveceph mgr create'
check "ceph: monitor on node2" env FAKE_NODE=node2 bash 03-setup-ceph.sh mon
check "ceph: ... with a manager" called 'node2 pveceph mgr create'
check "ceph: monitor re-run" env FAKE_NODE=node2 bash 03-setup-ceph.sh mon
check "ceph: ... creates nothing" test "$(grep -c 'node2 pveceph' "$CALLS")" -eq 2

# ── 04: sda = OS disk (LVM), sdb = live OSD, sdc = empty ──
for d in a b c; do mknod /dev/sd$d b 8 $((16 * $(printf '%d' "'$d") )) 2>/dev/null; done
stub findmnt <<<'echo /dev/mapper/pve-root'
stub lsblk <<'S'
case "$*" in
    "-nrspo NAME,TYPE /dev/mapper/pve-root") printf '/dev/mapper/pve-root lvm\n/dev/sda3 part\n/dev/sda disk\n' ;;
    "-nro NAME /dev/sdb") printf 'sdb\nceph--0a1b-osd--block--2c3d\nxyz\n' ;;
    "-nro NAME "*) echo "${3#/dev/}" ;;
    *PKNAME*) echo sda3 ;;
esac
S
stub ceph-volume <<<'[[ "$*" == "lvm list "* ]] && exit 1; exit 0'
refute "osd: refuses the OS disk" answer 'y\n' 04-create-osds.sh /dev/sda
check "osd: ... for that reason" said 'root filesystem'
refute "osd: refuses a live OSD" answer 'y\n' 04-create-osds.sh /dev/sdb
check "osd: ... for that reason" said 'already a Ceph OSD'
refute "osd: nothing was wiped" called 'zap'
check "osd: accepts an empty disk" answer 'y\n' 04-create-osds.sh /dev/sdc
check "osd: reminds of the new key" said 'NEW encryption key'
check "osd: encrypted" called 'pveceph osd create /dev/sdc --encrypted 1$'
stub findmnt <<<'echo rpool/ROOT'
refute "osd: stops when the root disk cannot be determined" answer 'y\n' 04-create-osds.sh /dev/sdc

# ── 05 ──
stub ceph <<'S'
case "$*" in
    "osd stat -f json") echo '{"epoch":1,"num_osds":15,"num_up_osds":15}' ;;
    "osd pool ls") cat /tmp/pools 2>/dev/null ;;
    "mds metadata "*) [ -e /tmp/mds-$3 ] ;;
    "mds stat") echo "cephfs:1 {0=node1=up:active} 2 up:standby" ;;
    "fs ls") [ -e /tmp/fs ] && echo "name: cephfs, metadata pool: cephfs_metadata, data pools: [cephfs_data ]" ;;
esac
S
stub pveceph <<'S'
case "$1 $2" in
    "pool create") [ -n "$POOL_FAILS" ] || { echo $3 >> /tmp/pools; touch /tmp/st-$3; } ;;
    "mds create") touch /tmp/mds-$FAKE_NODE ;;
    "fs create") [ -n "$FS_FAILS" ] || touch /tmp/fs ;;
esac
exit 0
S
stub pvesm <<'S'
case "$1" in status) [ -e /tmp/st-$3 ] ;; add) touch /tmp/st-$3 ;; esac
S
stub ssh <<'S'
for a in "$@"; do case "$a" in root@*) n=${a#root@} ;; esac; done
[[ "$*" == *"/etc/pve/nodes/$n/ssh_known_hosts"* ]] || { echo "Host key verification failed." >&2; exit 255; }
FAKE_NODE=$n pveceph mds create
S
refute "pools: a pool that pveceph failed to create is noticed" env POOL_FAILS=1 bash 05-create-pools.sh
refute "pools: a CephFS that pveceph failed to create is noticed" env FS_FAILS=1 bash 05-create-pools.sh
check "pools: run again" bash 05-create-pools.sh
check "pools: autoscaler on, not Proxmox's default 'warn'" called 'pveceph pool create vm-pool --pg_autoscale_mode on .*--add_storages'
check "pools: MDS on all three nodes" bash -c 'for n in 1 2 3; do grep -q "node$n pveceph mds create" $CALLS || exit 1; done'
check "pools: CephFS is registered as storage" called 'pvesm add cephfs cephfs'
: > "$CALLS"; check "pools: third run" bash 05-create-pools.sh
refute "pools: ... creates nothing" called 'pveceph|pvesm add'
rm /tmp/st-vm-pool; check "pools: a pool without storage (half-finished or hand-made)" bash 05-create-pools.sh
check "pools: ... gets registered" called 'pvesm add rbd vm-pool --pool vm-pool --content images,rootdir'

# ── 99 ──
stub ping <<<''
stub chronyc <<<'echo "Leap status     : ${LEAP:-Normal}"'
stub pvecm <<<'echo "Quorate:          ${Q:-Yes}"; for i in $(seq 9000); do echo "filler line $i"; done'
stub ceph <<'S'
case "$*" in
    -s) [ -z "$DOWN" ] || { sleep 1; exit 1; } ;;
    health) echo HEALTH_OK ;;
    "df -f json") echo "{\"stats\":{\"total_bytes\":1000,\"total_used_raw_bytes\":${RAW:-400}},\"stats_by_class\":{\"ssd\":{\"total_bytes\":100,\"total_used_raw_bytes\":70}}}" ;;
    *) [ -z "$DOWN" ] || exit 1 ;;
esac
S
stub ceph-volume <<<'[[ "$*" == *json* ]] && echo "{\"7\":[{\"type\":\"block\",\"tags\":{\"ceph.encrypted\":\"${ENC:-1}\"}}]}"'
for t in "all good:0:" "55% raw is allowed:0:RAW=550" "56% raw fails:1:RAW=560" "no quorum fails:1:Q=No" \
         "unsynchronised clock fails:1:LEAP=Not synchronised" "an unencrypted OSD fails:1:ENC=0"; do
    IFS=: read -r what rc var <<<"$t"
    if [[ $rc == 0 ]]; then check "health: $what" env "${var:-A=}" bash 99-health-check.sh
    else refute "health: $what" env "$var" bash 99-health-check.sh; fi
done
refute "health: Ceph without monitors fails" env DOWN=1 bash 99-health-check.sh
check "health: ... says so" said 'Ceph does not answer'
check "health: ... and still does the other checks" said 'Local resources'
echo 'MEDIA_POOL=media-pool' > cluster.local.env
refute "health: with split pools a full SSD class fails" bash 99-health-check.sh
finish

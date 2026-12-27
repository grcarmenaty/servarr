#!/usr/bin/env bash
# validate-repo.sh: finds plans that do not work out, with P40 cards in any node.
source /repo/tests/lib.sh
cd /root/servarr || exit 1; rm -f scripts/cluster.local.env
plan() { echo "$1" > scripts/cluster.local.env; bash scripts/validate-repo.sh; }

check "the default plan fits" plan ''
check "with three cards" said '3 x P40.*fits'
check "SSDs, with more memory for Ceph" plan 'OSD_DISKS_TB=("1.92 1.92 1.92" "1.92 1.92 1.92" "1.92 1.92 1.92") OSD_MEMORY_TARGET=4294967296'
refute "all media on four 1 TB disks per node" plan 'MEDIA_ON=ceph'
check "and it says what to do" said 'put the media on the NAS'
six='OSD_DISKS_TB=("3 3 1 1 1 1" "3 3 1 1 1 1" "3 3 1 1 1 1")'
refute "all media on the cluster, with six disks and a P40" plan "MEDIA_ON=ceph $six"
check "but without a card it fits" said '0 x P40.*fits'
check "and with cards when Ceph gets less memory, as docs/00 says" plan "MEDIA_ON=ceph $six OSD_MEMORY_TARGET=2147483648"
# cloud2 may not join cloud1, so it follows cloud-data to node3.
refute "servarr on node1, six disks per node: the guests of node2 do not fit next to a P40 in node3" plan 'OSD_DISKS_TB=("3 3 1 1 1 1" "3 3 1 1 1 1" "3 3 1 1 1 1") GUEST_NODE[200]=node1'
check "and it says which case" said 'P40 in node[0-9+]*node3, node2 lost'
check "but without a card they do" said '0 x P40.*fits'
refute "workers with too much memory" plan 'GPU_MEMORY_MB=16384'
refute "a worker planned for the wrong node" plan 'GUEST_NODE[211]=node2 GUEST_NODE[212]=node1'
check "and names it" said 'worker 211 belongs to node1'
refute "a model that does not exist" plan 'GPU_MODELS=(local-man local-main local-main)'
refute "a missing entry" plan 'GPU_IPS=(10.0.0.16 10.0.0.17)'
refute "an address used twice" plan 'GPU_IPS=(10.0.0.11 10.0.0.17 10.0.0.18)'
finish

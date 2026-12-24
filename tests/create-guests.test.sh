#!/usr/bin/env bash
# Creating the VMs: placement, re-runs, interrupted runs.
source /repo/tests/lib.sh
fake_cluster
everywhere() { local n; for n in node1 node2 node3; do FAKE_NODE=$n bash "$1" || return 1; done; }

for s in 10-create-servarr-vm.sh 13-create-cloud-vms.sh 14-create-photos-vm.sh 15-create-wazuh-vm.sh; do
    check "$s runs on every node" everywhere "$s"
done
for want in node1/200 node1/203 node1/205 node2/202 node2/204 node3/206; do
    check "guest ${want#*/} was created on its planned ${want%/*}" test -f "/etc/pve/nodes/${want%/*}/qemu-server/${want#*/}.conf"
done
check "each VM is created exactly once" test "$(grep -c 'qm create' "$CALLS")" -eq 6
check "every VM starts with its node" test "$(grep -c 'qm create.*--onboot 1' "$CALLS")" -eq 6
check "no unfinished marker is left" bash -c '! grep -l provisioning /etc/pve/nodes/*/*/*.conf'
check "media disk is not backed up" called 'qm set 200 --scsi1 vm-pool:[0-9]+,backup=0'
check "personal data disk IS backed up" bash -c "grep 'qm set 202 --scsi1' $CALLS | grep -vq backup=0"

: > "$CALLS"
check "re-run succeeds" everywhere 13-create-cloud-vms.sh
refute "re-run creates nothing" called 'qm create'
mv /etc/pve/nodes/node1/qemu-server/203.conf /etc/pve/nodes/node3/qemu-server/
check "a guest that HA moved is recognised" everywhere 13-create-cloud-vms.sh
refute "and not created twice" called 'qm create'

rm /etc/pve/nodes/node1/qemu-server/205.conf
refute "a failing step is reported" env FAIL_ON='qm disk resize' bash 14-create-photos-vm.sh
refute "a half-created VM is not taken for done" bash 14-create-photos-vm.sh
check "the message says how to recover" said 'half-created'

rm -f /etc/pve/nodes/node1/qemu-server/205.conf /var/lib/vz/template/cloud/*; : > "$CALLS"
refute "a failed download is reported" env FAIL_ON=wget bash 14-create-photos-vm.sh
check "with the address that failed" said 'download failed: https://cloud.debian.org'
refute "no VM is made from it" called 'qm create'
check "the next run downloads again" bash 14-create-photos-vm.sh
refute "unknown arguments are refused" bash 10-create-servarr-vm.sh --ha
finish

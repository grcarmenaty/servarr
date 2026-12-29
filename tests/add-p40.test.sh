#!/usr/bin/env bash
# 27-add-p40.sh: a card arrives, in any node, in any order.
source /repo/tests/lib.sh
fake_cluster
sed -i 's#/sys/#/tmp/sys/#g; s#/proc/meminfo#/tmp/meminfo#' 27-add-p40.sh 26-prepare-gpu-passthrough.sh
echo 'MemAvailable: 30000000 kB' > /tmp/meminfo
D=/tmp/sys/bus/pci/devices/0000:0a:00.0; G=/tmp/sys/kernel/iommu_groups/14
mkdir -p $D $G/devices /tmp/sys/class/net/nic0/device /etc/modules-load.d /etc/modprobe.d; ln -s $G $D/iommu_group; touch $G/devices/0000:0a:00.0
echo 0x10de > $D/vendor; echo 0x1b38 > $D/device; echo 0x10de > $D/subsystem_vendor; echo 0x11d9 > $D/subsystem_device
unset_bar() { printf '0x00000000f6000000 0x00000000f6ffffff 0x0\n0x0000000000000000 0x00000007ffffffff 0x000000002014220c\n' > $D/resource; }
small() { printf '0x00000000f6000000 0x00000000f6ffffff 0x0\n0x0 0x0 0x0\n' > $D/resource; }
big()   { printf '0x00000000f6000000 0x00000000f6ffffff 0x0\n0x0000007800000000 0x0000007fffffffff 0x0\n' > $D/resource; }
big
printf 'lvmthin: local-lvm\n\tthinpool data\n\tvgname pve\n\nrbd: vm-pool\n\tpool vm-pool\n' > /etc/pve/storage.cfg
printf '#!/bin/bash\necho "$FAKE_NODE pvesm $*" >> $CALLS; [[ "$*" == *nope* ]] && exit 1; echo "Name Type Status Total Used Available"; echo "x lvmthin ${STATUS:-active} 0 0 ${FREE_GB:-700}000000 1"\n' > /tmp/stubs/pvesm.new
printf '#!/bin/bash\necho "$FAKE_NODE pvesh $*" >> $CALLS; [[ $1 == create ]] || exit 0; [[ -d /etc/pve/mapping ]] || exit 2; printf "%%s\\n\\tmap x\\n\\n" "$4" >> /etc/pve/mapping/pci.cfg; exit 0\n' > /tmp/stubs/pvesh.new
printf '#!/bin/bash\necho /dev/sda3\n' > /tmp/stubs/pvs.new
printf '#!/bin/bash\necho ${ROTA:-0}\n' > /tmp/stubs/lsblk.new
printf '#!/bin/bash\necho ID_NET_LINK_FILE=${LINK:-/tmp/pinned.link}\n' > /tmp/stubs/udevadm.new; echo Name=nic0 > /tmp/pinned.link
# the AI front answers with its keys, once it is deployed
printf '#!/bin/bash\n[[ "$*" == *10.0.0.27* && -z "$NO_AI" ]] && echo LLAMA_KEY_ROUTER=abc\nexit 0\n' > /tmp/stubs/ssh.new
for f in /tmp/stubs/*.new; do chmod +x "$f"; mv -f "$f" "${f%.new}"; done
mv deploy-guest.sh deploy-real.sh; printf 'echo "$FAKE_NODE deploy $*" >> $CALLS\n' > deploy-guest.sh
add() { echo "${ANSWER:-y}" | bash 27-add-p40.sh; }
conf() { echo /etc/pve/nodes/$1/qemu-server/$2.conf; }

echo "- before the card"
check "a node without a card: nothing to do" add
check "a GTX 960 is not taken for a P40" env FAKE_GPU=gtx960 bash 27-add-p40.sh
refute "nothing was created" called 'qm create|pvesh'
mkdir -p /tmp/sys/firmware/efi
check "--check: ready" bash 27-add-p40.sh --check
refute "--check: hard disk under the models" env ROTA=1 bash 27-add-p40.sh --check
refute "--check: storage limited to other nodes" env STATUS=disabled bash 27-add-p40.sh --check
check "and says so" said 'does not exist here'
refute "--check: too little room for the models" env FREE_GB=60 bash 27-add-p40.sh --check
sed -i 's/^\tvgname pve/\tpath x/' /etc/pve/storage.cfg
refute "--check: a storage of unknown kind is not called an SSD" bash 27-add-p40.sh --check
check "and says that it cannot tell" said 'cannot tell which disk'; sed -i 's/^\tpath x/\tvgname pve/' /etc/pve/storage.cfg
refute "--check: port names not pinned" env LINK=/usr/lib/systemd/network/99-default.link bash 27-add-p40.sh --check
check "and names the port" said 'nic0'
refute "--check: AI server missing" env NO_AI=1 bash 27-add-p40.sh --check
mv /tmp/sys/firmware/efi /tmp/sys/firmware/x; refute "--check: legacy BIOS" bash 27-add-p40.sh --check
refute "none of that changed anything" called 'qm create|pvesh|update-initramfs'
# From here on with a card; before that, the AI server has to give back memory.
touch /etc/pve/nodes/node3/qemu-server/207.conf
refute "a card, but the big model still runs on the processor" env FAKE_GPU=p40 bash 27-add-p40.sh
check "says where and how to make room" said 'node3\): qm set 207 --memory 14336'
refute "and has changed nothing" called 'qm create|pvesh|update-initramfs'
sed -i 's/^AI_CPU_MODEL=.*/AI_CPU_MODEL="small"/' cluster.env
echo 'memory: 23552' > /etc/pve/nodes/node3/qemu-server/207.conf
refute "the setting is changed, but the memory was not given back" env FAKE_GPU=p40 bash 27-add-p40.sh
echo 'memory: 14336' > /etc/pve/nodes/node3/qemu-server/207.conf

echo "- the first card arrives, in node2"
export FAKE_NODE=node2 FAKE_GPU=p40
refute "AI server not deployed: stops" env NO_AI=1 bash 27-add-p40.sh
unset_bar; refute "a memory window without an address: stops" add
small; refute "no memory window from the BIOS: stops" add
check "and names the setting" said 'Above 4G'; big
check "first run reserves the card" add
check "and asks for a reboot" said 'After the reboot'
refute "no VM yet" called 'qm create'
export FAKE_DRIVER=vfio-pci
refute "not enough memory free: stops" bash -c "echo 'MemAvailable: 9000000 kB' > /tmp/meminfo; bash 27-add-p40.sh"
echo 'MemAvailable: 30000000 kB' > /tmp/meminfo
refute "storage too full: stops" env FREE_GB=20 bash 27-add-p40.sh
refute "storage limited to other nodes: stops" env STATUS=disabled bash 27-add-p40.sh
check "and names the setting" said 'GPU_STORAGE'
refute "hard disk, and you say no: stops" env ROTA=1 bash -c 'echo n | bash 27-add-p40.sh'
refute "still no VM" called 'qm create'
check "second run creates the worker" add
check "with the card's checked identity" called 'pvesh .*gpu2 --map node=node2,path=0000:0a:00,id=10de:1b38,iommugroup=14,subsystem-id=10de:11d9'
check "VM 212, host CPU, fixed memory, card by name" called 'node2 qm create 212 .*--memory 8192 .*--cpu host .*--balloon 0 --hostpci0 mapping=gpu2,pcie=1'
check "its own address" called 'qm set 212 .*ip=10.0.0.17/24'
check "models on the node's own disk, not on Ceph" called 'qm set 212 --scsi1 local-lvm:80,backup=0'
check "and deploys it" called 'node2 deploy gpu2'
: > "$CALLS"
check "re-run is fine" add
refute "and creates nothing twice" called 'qm create|pvesh create'
check "but refreshes the card's address" called 'pvesh set /cluster/mapping/pci/gpu2'

echo "- the others follow, in any order"
for n in 1 3; do export FAKE_NODE=node$n; check "node$n" add; check "gets VM 21$n" test -e "$(conf node$n 21$n)"; done
sed -i 's/^GPU_MODELS=.*/GPU_MODELS=(local-dense local-main local-main)/' cluster.env
export FAKE_NODE=node1; mv "$(conf node1 211)" /tmp/old.conf
check "local-dense may use a hard disk without a question" env ROTA=1 bash 27-add-p40.sh
check "all three are still where they belong" test -e "$(conf node1 211)" -a -e "$(conf node2 212)" -a -e "$(conf node3 213)"
FAKE_NODE=node9 refute "an unknown node name stops" bash 27-add-p40.sh

echo "- deploying a worker"
mv deploy-real.sh deploy-guest.sh
refute "without the front's keys it stops" env NO_AI=1 bash deploy-guest.sh gpu2
check "and says what to do" said 'deploy-guest.sh ai'
refute "gpu4 does not exist" bash deploy-guest.sh gpu4
finish

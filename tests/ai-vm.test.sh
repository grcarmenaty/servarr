#!/usr/bin/env bash
# AI server: CPU VM, switching to a GPU later, wrong node, LXC variant.
source /repo/tests/lib.sh
fake_cluster
profile() { sed -i "s/^AI_PROFILE=.*/AI_PROFILE=\"$1\"/" cluster.env; }
V=/etc/pve/nodes/node3/qemu-server/207.conf
on3() { FAKE_NODE=node3 "$@"; }

check "node1 leaves the AI VM to node3" bash 16-create-ai-vm.sh
refute "and creates nothing" called 'qm create'
check "node3 creates it" on3 bash 16-create-ai-vm.sh
check "it uses the Ubuntu image, UEFI and the host CPU" called 'qm create 207.*--cpu host.*--machine q35 --bios ovmf'
check "models are not backed up" called 'qm set 207 --scsi1 vm-pool:[0-9]+,backup=0'
refute "no card in the cpu profile" called hostpci
# what a real "qm config" would list
printf 'memory: 10240\ncores: 12\n' >> $V
check "re-run changes nothing" on3 bash 16-create-ai-vm.sh
check "and says so" said 'already matches'
refute "the LXC variant refuses next to the VM" on3 bash 17-create-ai-lxc.sh

profile p40
refute "no card in node3: stops" on3 bash 16-create-ai-vm.sh
check "and names the setting" said 'P40_NODE'
export FAKE_GPU=p40
refute "a card the host still uses: stops" on3 bash 16-create-ai-vm.sh
check "and names the script to run" said '26-prepare-gpu-passthrough'
export FAKE_DRIVER=vfio-pci; : > "$CALLS"
refute "asks before restarting the VM" on3 bash -c 'echo n | bash 16-create-ai-vm.sh'
refute "nothing was stopped" called 'qm (shutdown|stop)'
check "yes: resizes, attaches the card, restarts" on3 bash -c 'echo y | bash 16-create-ai-vm.sh'
check "card attached" grep -q 'hostpci0: 0000:0a:00,pcie=1' $V
check "memory follows the profile" called 'qm set 207 --memory 20480 --cores 8'
check "started again" called 'qm start 207'

profile gtx960
FAKE_GPU=gtx960 refute "VM on the wrong node: stops" env FAKE_NODE=node2 bash 16-create-ai-vm.sh
check "and explains the move" said 'qm migrate 207 node2'

rm $V; profile p40; : > "$CALLS"
check "a fresh P40 VM gets the card at creation" on3 bash 16-create-ai-vm.sh
check "in the create call" called 'qm create 207.*--hostpci0 0000:0a:00,pcie=1'
rm $V
export FAKE_GPU=two
refute "two cards: refuses to guess" on3 bash 16-create-ai-vm.sh
check "and asks for the address" said AI_GPU_PCI
refute "the LXC variant refuses GPU profiles" on3 bash 17-create-ai-lxc.sh
finish

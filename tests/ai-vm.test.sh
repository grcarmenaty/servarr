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

sed -i 's/^memory: .*/memory: 8192/' $V; : > "$CALLS"
check "resizing under HA" on3 env OUT_ha_manager=vm:207 bash -c 'echo y | bash 16-create-ai-vm.sh'
check "takes the VM out of HA first, or the restart fails" bash -c "grep -A9 'ha-manager remove vm:207' $CALLS | grep -q 'qm shutdown 207'"
: > "$CALLS"; on3 bash -c 'echo y | bash 16-create-ai-vm.sh' >/dev/null 2>&1
refute "a VM outside HA is not removed from it" called 'ha-manager remove'

echo 'AI_PROFILE=gtx960; AI_CORES=5' > cluster.local.env
check "a profile set in cluster.local.env also moves the VM" bash -c '. ./lib.sh; [[ "$AI_NODE ${GUEST_NODE[207]} $AI_MEMORY_MB" == "node2 node2 8192" ]]'
check "and other values there still win" bash -c '. ./lib.sh; [[ $AI_CORES == 5 ]]'
rm cluster.local.env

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

profile cpu; cp -L /tmp/stubs/pct /tmp/pct.real; rm /tmp/stubs/pct
printf '#!/bin/bash\nif [[ $1 == push ]]; then cp "$3" /tmp/pushed-"${4##*/}"; fi\nexec -a pct bash /tmp/stubs/pct.real "$@"\n' > /tmp/stubs/pct
sed 's/^me=.*/me=pct; echo "$FAKE_NODE pct $*" >> "$CALLS"/' /tmp/pct.real > /tmp/stubs/pct.real; chmod +x /tmp/stubs/pct*
check "the LXC variant runs" on3 env OUT_pveam='x debian-13-standard_13.1-2_amd64.tar.zst' bash 17-create-ai-lxc.sh
refute "no @TOKEN@ is left in what it installs" grep -E '@[A-Z_]+@' /tmp/pushed-provision.sh
check "only the chat page itself may read chats" grep -q '^CORS_ALLOW_ORIGIN=http://chat.home.lan;http://10.0.0.27:3000$' /tmp/pushed-provision.sh
check "the container exists" grep -q 'name: ai' /etc/pve/nodes/node3/lxc/108.conf
refute "no unfinished marker is left" grep -q provisioning /etc/pve/nodes/node3/lxc/108.conf

# continuing after a failed installation
echo 'tags: provisioning' >> /etc/pve/nodes/node3/lxc/108.conf; : > "$CALLS"
refute "a failed LXC installation is an error" on3 env FAIL_ON='pct exec 108 -- bash' bash 17-create-ai-lxc.sh
check "the next run continues it" on3 bash 17-create-ai-lxc.sh
refute "without creating a second container" called 'pct create'
refute "and then it counts as finished" grep -q provisioning /etc/pve/nodes/node3/lxc/108.conf
finish

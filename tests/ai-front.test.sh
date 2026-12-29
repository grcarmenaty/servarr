#!/usr/bin/env bash
# The front of the AI server: VM or LXC, on its planned node.
source /repo/tests/lib.sh
fake_cluster
V=/etc/pve/nodes/node3/qemu-server/207.conf
on3() { FAKE_NODE=node3 "$@"; }

check "node1 leaves the AI VM to node3" bash 16-create-ai-vm.sh
refute "and creates nothing" called 'qm create'
check "node3 creates it" on3 bash 16-create-ai-vm.sh
refute "without a card: it must be able to move" called hostpci
check "with the memory for the big model" called "qm create 207 .*--memory 23552"
check "models are not backed up" called 'qm set 207 --scsi1 vm-pool:[0-9]+,backup=0'
: > "$CALLS"
check "re-run changes nothing" on3 bash 16-create-ai-vm.sh
refute "really nothing" called 'qm (create|set|start)'
refute "the LXC variant refuses next to the VM" on3 bash 17-create-ai-lxc.sh
rm $V

cp -L /tmp/stubs/pct /tmp/pct.real; rm /tmp/stubs/pct
printf '#!/bin/bash\nif [[ $1 == push ]]; then cp "$3" /tmp/pushed-"${4##*/}"; fi\nexec -a pct bash /tmp/stubs/pct.real "$@"\n' > /tmp/stubs/pct
sed 's/^me=.*/me=pct; echo "$FAKE_NODE pct $*" >> "$CALLS"/' /tmp/pct.real > /tmp/stubs/pct.real; chmod +x /tmp/stubs/pct*
refute "a wrong model name stops it before anything is created" bash -c 'sed "s/^AI_CPU_MODEL=.*/AI_CPU_MODEL=Big/" -i.ok cluster.env; : > "$CALLS"; FAKE_NODE=node3 bash 16-create-ai-vm.sh; rc=$?; mv cluster.env.ok cluster.env; grep -q "qm create" "$CALLS" && rc=0; exit $rc'
check "the LXC variant runs" on3 env OUT_pveam='x debian-13-standard_13.1-2_amd64.tar.zst' bash 17-create-ai-lxc.sh
refute "no @TOKEN@ is left in what it installs" grep -E '@[A-Z_]+@' /tmp/pushed-provision.sh
check "only the chat page itself may read chats" grep -q '^CORS_ALLOW_ORIGIN=http://chat.home.lan;http://10.0.0.27:3000$' /tmp/pushed-provision.sh
check "the LXC knows the GPU workers' addresses" grep -q '^GPU3_IP=10.0.0.18$' /tmp/pushed-provision.sh
for f in /repo/ai/docker-compose.yml /tmp/pushed-provision.sh; do
    check "files and web search reach the model without the built-in tools (${f##*/})" grep -qE "DEFAULT_MODEL_PARAMS[:=] ?'\{\"function_calling\": \"legacy\"\}'" "$f"
done
check "every file the set-up reads comes along" bash -c 'for f in $(grep -oE "models/[a-z]+\.env" /tmp/pushed-provision.sh | sort -u); do tar -tf /tmp/pushed-ai.tar | grep -qx "$f" || { echo "missing: $f"; exit 1; }; done; [[ -n "$f" ]]'
check "the key script comes along" bash -c 'tar -tf /tmp/pushed-ai.tar | grep -qx webui-key.py'
check "the container exists" grep -q 'name: ai' /etc/pve/nodes/node3/lxc/108.conf
refute "no unfinished marker is left" grep -q provisioning /etc/pve/nodes/node3/lxc/108.conf

# continuing after a failed installation
echo 'tags: provisioning' >> /etc/pve/nodes/node3/lxc/108.conf; : > "$CALLS"
refute "a failed LXC installation is an error" on3 env FAIL_ON='pct exec 108 -- bash' bash 17-create-ai-lxc.sh
check "the next run continues it" on3 bash 17-create-ai-lxc.sh
refute "without creating a second container" called 'pct create'
refute "and then it counts as finished" grep -q provisioning /etc/pve/nodes/node3/lxc/108.conf
refute "and the VM refuses next to the LXC" on3 bash 16-create-ai-vm.sh
finish

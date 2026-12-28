#!/usr/bin/env bash
# 28-enroll-wazuh.sh: every machine that exists gets the agent, one failure stops nothing.
source /repo/tests/lib.sh
fake_cluster
cat > /tmp/stubs/ssh <<'S'
#!/usr/bin/env bash
echo "$FAKE_NODE ssh $*" >> "$CALLS"
if [[ -n "${FAIL_HOST:-}" && "$*" == *"$FAIL_HOST"* ]]; then echo "no route"; exit 255; fi
bash -n -c "${@: -1}" || exit 9          # is what arrives there valid shell?
grep -q 'Install + enroll the Wazuh agent' || exit 8
S
sed -i 's|^case "$verb" in$|&\n    exec) echo "pct-exec $2" >> "$CALLS"; grep -q "enroll the Wazuh" \|\| exit 8; exit 0 ;;|' /tmp/stubs/qm; ln -sf qm /tmp/stubs/pct
printf '#!/bin/bash\nexit "${NO_MANAGER:-0}"\n' > /tmp/stubs/timeout; chmod +x /tmp/stubs/*
cp 25-install-wazuh-agent.sh /tmp/agent.real
sed -i '2a [[ $1 == 10.0.0.26 \&\& $2 == 4.* ]] || exit 7; echo "local $*" >> "$CALLS"; exit 0' 25-install-wazuh-agent.sh

refute "without a Wazuh server it does nothing" bash 28-enroll-wazuh.sh
check "and says where to start" said 'docs/14'
touch /etc/pve/nodes/node3/qemu-server/{206,200,207}.conf /etc/pve/nodes/node1/lxc/{101,109}.conf /etc/pve/nodes/node2/lxc/105.conf
refute "nor while the server does not answer" env NO_MANAGER=1 bash 28-enroll-wazuh.sh
check "all machines" bash 28-enroll-wazuh.sh
check "tells what is watched" said 'Watched by Wazuh: node1 node2 node3 aiops adguard adguard2 servarr ai'
check "this node" called '^local 10.0.0.26 4'
check "the other nodes" called 'root@node3 cat > /tmp/agent.sh'
check "a container here" called 'pct-exec 101'
check "a container on another node, there" called 'root@node2 pct exec 105 -- bash -c'
check "the media VM with its own user" called 'media@10.0.0.20 sudo bash -c'
check "the AI server" called 'cloud@10.0.0.27 sudo'
refute "nothing that does not exist" called '10.0.0.25'
: > "$CALLS"
refute "one that fails is an error" env FAIL_HOST=media@ bash 28-enroll-wazuh.sh
check "that is named" said 'not enrolled: servarr'
check "but the others go on" called 'cloud@10.0.0.27 sudo'
: > "$CALLS"
check "only one, by number" bash 28-enroll-wazuh.sh 105
refute "and no other" called 'node3|101|media@'
refute "a name that does not exist is an error" bash 28-enroll-wazuh.sh nonsense
finish

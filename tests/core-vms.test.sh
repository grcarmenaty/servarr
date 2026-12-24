#!/usr/bin/env bash
# 12 (Home Assistant), 25 (Wazuh agent), 30 (desktops)
source /repo/tests/lib.sh
fake_cluster
everywhere() { local n; for n in node1 node2 node3; do FAKE_NODE=$n bash "$1" || return 1; done; }

echo "== Home Assistant"
rm /tmp/stubs/wget; cat > /tmp/stubs/wget <<'EOF'
#!/bin/bash
p=""; for a in "$@"; do [[ "$p" == -O ]] && echo image | xz > "$a"; p="$a"; done
EOF
chmod +x /tmp/stubs/wget
echo 'HAOS_MEMORY_MB=5000; VM_CPU_TYPE=x86-64-v3' > cluster.local.env
check "runs on every node" everywhere 12-create-haos-vm.sh
check "is created once, on its planned node" bash -c "[[ \$(grep -c 'qm create 201' $CALLS) -eq 1 && -f /etc/pve/nodes/node1/qemu-server/201.conf ]]"
check "memory and CPU type come from cluster.env" called 'qm create 201 .*--memory 5000 .*--cpu x86-64-v3'
check "the reader learns about the trusted proxy" bash -c "$(declare -f said); FAKE_NODE=node1; rm /etc/pve/nodes/node1/qemu-server/201.conf; bash 12-create-haos-vm.sh | grep -q '10.0.0.6.*Trusted proxies'"
refute "no unfinished marker is left" grep -q provisioning /etc/pve/nodes/node1/qemu-server/201.conf
rm /etc/pve/nodes/node1/qemu-server/201.conf
refute "a failing import is reported" env FAIL_ON='qm set 201 --scsi0' bash 12-create-haos-vm.sh
refute "a half-created VM is not taken for done" bash 12-create-haos-vm.sh
rm cluster.local.env
check "Caddy finds it on port 80, its default since 2026.8" grep -q '@HAOS_IP@:80$' core/Caddyfile

echo "== desktops"
export OUT_pvesh='{"content":"iso,vztmpl,backup","path":"/var/lib/vz"}'
cp /tmp/stubs/wget /tmp/wget.ok; printf '#!/bin/bash\nexit 4\n' > /tmp/stubs/wget      # leaves an empty file, like wget -O
sed -i '2i for a in "$@"; do [[ "$p" == -O ]] \&\& : > "$a"; p="$a"; done' /tmp/stubs/wget
echo 'ADMIN_SSH_PUBKEY="ssh-ed25519 AAAApc me@pc"' > cluster.local.env
refute "a failing image download is an error" bash 30-create-desktop-vm.sh testbox
refute "and no VM is made from half an image" called 'qm create 300'
refute "nor is the half image kept as a good one" test -e /var/lib/vz/template/cloud/debian-13-genericcloud-amd64.qcow2
mkdir -p /var/lib/vz/template/cloud; touch /var/lib/vz/template/cloud/debian-13-genericcloud-amd64.qcow2
echo 'ADMIN_SSH_PUBKEY="ssh-ed25519 AAAApc me@pc"' > cluster.local.env
check "a desktop is created" bash 30-create-desktop-vm.sh testbox
check "with an ID outside the reserved range" called 'qm create 300 '
SN=/var/lib/vz/snippets/desktop-300.yaml
check "the file with the password is private" test "$(stat -c %a $SN)" = 600
check "it is valid cloud-init with every key" python3 -c "
import yaml; d=yaml.safe_load(open('$SN'))
assert len(d['users'][0]['ssh_authorized_keys'])==4, d
assert d['chpasswd']['users'][0]['name']=='desk' and d['timezone']=='Europe/Madrid'"
printf '#!/bin/bash\necho 012345670123\n' > /tmp/stubs/openssl; chmod +x /tmp/stubs/openssl
cp $SN /tmp/sn; rm /etc/pve/nodes/node1/qemu-server/300.conf
check "a password of digits only" bash 30-create-desktop-vm.sh digits
check "stays text, not an octal number" python3 -c "
import yaml; assert yaml.safe_load(open('$SN'))['chpasswd']['users'][0]['password']=='012345670123'"
rm /tmp/stubs/openssl
check "the next one gets the next ID, from any node" env FAKE_NODE=node2 bash 30-create-desktop-vm.sh second
check "that is 301" called 'node2 qm create 301 '
refute "a VM that cannot be created is an error" env FAIL_ON='qm create' bash 30-create-desktop-vm.sh third
refute "and leaves no password file" test -e /var/lib/vz/snippets/desktop-302.yaml
refute "a failing step is reported" env FAIL_ON='qm disk resize' bash 30-create-desktop-vm.sh third
check "the unfinished VM is removed" called 'qm destroy 302 --purge'
refute "and so is its password file" test -e /var/lib/vz/snippets/desktop-302.yaml

echo "== Wazuh agent"
for c in curl gpg apt-mark dpkg-query; do ln -sf _record /tmp/stubs/$c; done
mkdir -p /etc/apt/keyrings; touch /etc/apt/keyrings/wazuh.gpg      # as an interrupted run leaves it
check "on a node, manager and version come from cluster.env" bash 25-install-wazuh-agent.sh
check "the agent is pinned to the manager's version" called "apt-get install .*wazuh-agent=$(. ./cluster.env; echo "$WAZUH_VERSION")-1"
check "the key file may already exist" called 'gpg .*--yes'
echo 'WAZUH_VERSION=4.14.99' > cluster.local.env
check "a value in cluster.local.env" bash 25-install-wazuh-agent.sh
check "wins" called 'wazuh-agent=4\.14\.99-1'
cp 25-install-wazuh-agent.sh /tmp/agent.sh; : > "$CALLS"
refute "copied elsewhere it needs its arguments" bash /tmp/agent.sh
check "copied elsewhere it works with them" bash /tmp/agent.sh 10.9.9.9 4.14.9
check "and installs that version" called 'wazuh-agent=4\.14\.9-1'
: > "$CALLS"
check "nothing happens when that version runs already" env OUT_dpkg_query='installed 4.14.9-1' bash /tmp/agent.sh 10.9.9.9 4.14.9
refute "nothing is installed" called 'apt-get install'

echo "== backup chapter (docs/09)"
D=/repo/docs/09-core-services.md
check "the sizes match cluster.env" bash -c ". ./cluster.env; grep -q \"^| photos (205).* \$((PHOTOS_ROOT_GB + PHOTOS_DATA_GB)) GiB\" $D && grep -q \"^| cloud-data (202).* \$((CLOUDDATA_ROOT_GB + CLOUDDATA_DATA_GB)) GiB\" $D"
check "the cluster's user cannot delete backups" grep -q 'DatastoreBackup --auth-id pve@pbs' $D
check "the space of deleted backups is really freed" grep -q -- '--gc-schedule' $D
finish

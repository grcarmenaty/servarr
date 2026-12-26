#!/usr/bin/env bash
# shellcheck shell=bash
# Mesh script, post-install, cluster creation.
source /repo/tests/lib.sh
fake_cluster
answer() { printf "$1" | bash "${@:2}"; }

# ── 00: the interfaces file as the Proxmox installer leaves it ──
IF=/etc/network/interfaces; mkdir -p /etc/network
stock() { printf 'auto lo\niface lo inet loopback\n\niface nic0 inet manual\n\nauto vmbr0\niface vmbr0 inet static\n\taddress 10.0.0.11/24\n\tbridge-ports nic0\n\niface nic1 inet manual\n\niface nic2 inet manual\n\tmtu 1500\n\nsource /etc/network/interfaces.d/*\n' > $IF; }
rm -f /tmp/stubs/{pvecm,pvesh}     # links to a shared file
cat > /tmp/stubs/ip <<'S'
#!/bin/bash
echo "$FAKE_NODE ip $*" >> "$CALLS"
S
chmod +x /tmp/stubs/ip
stock
check "mesh: works on a stock install" answer 'y\n' 00-ceph-mesh-network.sh nic1 nic2
check "mesh: ports get the node's address" test "$(grep -c 'address 10.10.10.11/24' $IF)" -eq 2
check "mesh: route to node2 over the first port" grep -q 'replace 10.10.10.12/32 dev nic1' $IF
check "mesh: route to node3 over the second port" grep -q 'replace 10.10.10.13/32 dev nic2' $IF
check "mesh: the installer's 'manual' entries are gone" bash -c "! grep -qE 'iface nic[12] inet manual|mtu 1500' $IF"
check "mesh: the LAN bridge is untouched" grep -q 'bridge-ports nic0' $IF
check "mesh: applied" called 'ifreload -a'
check "mesh: a second run can swap the ports" answer 'y\n' 00-ceph-mesh-network.sh nic2 nic1
check "mesh: swapped, one block" bash -c "grep -q 'replace 10.10.10.12/32 dev nic2' $IF && [ \$(grep -c '^iface nic1' $IF) = 1 ]"
refute "mesh: refuses the LAN port" answer 'y\n' 00-ceph-mesh-network.sh nic0 nic2
check "mesh: fabric mode leaves the ports without address" answer 'y\n' 00-ceph-mesh-network.sh nic1 nic2 --fabric
check "mesh: ... but keeps the MTU" bash -c "! grep -q 10.10.10 $IF && [ \$(grep -c 'mtu 9000' $IF) = 2 ]"
refute "mesh: a failed ifreload is reported" env FAIL_ON=ifreload bash 00-ceph-mesh-network.sh nic1 nic2 <<<y
check "mesh: ... with the way back" said "cp $IF\.bak\.[0-9]+ $IF && ifreload -a"
stock; cp $IF /tmp/before
refute "mesh: 'no' aborts" answer 'n\n' 00-ceph-mesh-network.sh nic1 nic2
check "mesh: ... and changes nothing" cmp $IF /tmp/before
refute "mesh: unknown hostname fails" env FAKE_NODE=oops bash 00-ceph-mesh-network.sh nic1 nic2
check "mesh: ... with an explanation" said 'not in NODE_NAMES'

# ── 01 ──
S=/etc/apt/sources.list.d; JS=/usr/share/javascript/proxmox-widget-toolkit/proxmoxlib.js
mkdir -p "$(dirname $JS)" $S
printf 'Types: deb\nURIs: https://enterprise.proxmox.com/debian/pve\nSuites: trixie\nComponents: pve-enterprise\n' > $S/pve-enterprise.sources
printf 'Types: deb\nURIs: https://enterprise.proxmox.com/debian/ceph-squid\nSuites: trixie\n' > $S/ceph.sources
# as in proxmox-widget-toolkit 5.2.24
cat > $JS <<'J'
                    if (
                        res === null ||
                        res === undefined ||
                        !res ||
                        res.data.status.toLowerCase() !== 'active'
                    ) {
J
printf '#!/bin/bash\n' > /tmp/stubs/chronyc; chmod +x /tmp/stubs/chronyc
cp /etc/hosts /tmp/hosts; umount /etc/hosts 2>/dev/null
sed 's#/etc/hosts#/tmp/hosts#g' 01-post-install.sh > 01-test.sh     # docker mounts /etc/hosts, sed -i cannot replace it
check "post-install runs" bash 01-test.sh
check "post-install: corrections for the processor" called 'apt-get -y install (intel|amd64)-microcode'
check "post-install: enterprise repos disabled" test "$(grep -l '^Enabled: false' $S/pve-enterprise.sources $S/ceph.sources | wc -l)" -eq 2
check "post-install: popup removed" bash -c "! grep -q 'res === null' $JS"
check "post-install: result is one valid condition" bash -c "tr -d '\n ' < $JS | grep -qF 'if(false/*no-nag*/){'"
check "post-install: apt hook calls the same script" grep -q '/usr/local/sbin/pve-no-nag' /etc/apt/apt.conf.d/no-nag-script
printf 'Types: deb\nURIs: http://download.proxmox.com/debian/ceph-tentacle\nSuites: trixie\nComponents: no-subscription\n' > $S/ceph.sources
check "post-install re-run" bash 01-test.sh
refute "post-install: re-run keeps the working Ceph repo" grep -q Enabled $S/ceph.sources
echo 'something else' > $JS
/usr/local/sbin/pve-no-nag >/tmp/nag.out 2>&1
check "post-install: warns when the popup code has changed" grep -q 'has changed' /tmp/nag.out

# ── 02 ──
cat > /tmp/stubs/ping <<'S'
#!/bin/bash
S
cat > /tmp/stubs/getent <<'S'
#!/bin/bash
S
# quorum arrives at the third 'status' after create
cat > /tmp/stubs/pvecm <<'S'
#!/bin/bash
echo "$FAKE_NODE pvecm $*" >> "$CALLS"
case "$1" in
    create|add) [ -n "$JOIN_FAILS" ] && { echo "hostname verification failed"; exit 0; }
            touch /tmp/clustered /etc/pve/corosync.conf; echo 0 > /tmp/n ;;
    status) [ -e /tmp/clustered ] || exit 2
            n=$(( $(cat /tmp/n) + 1 )); echo $n > /tmp/n
            [ $n -ge 3 ] && echo "Quorate:          Yes" || echo "Quorate:          No" ;;
esac
S
cat > /tmp/stubs/pvesh <<'S'
#!/bin/bash
echo "$FAKE_NODE pvesh $*" >> "$CALLS"
[ "$(cat /tmp/n)" -ge 3 ] || { echo "read-only: no quorum" >&2; exit 1; }
[[ "$*" == *migration* ]] && echo "migration: x" >> /etc/pve/datacenter.cfg; exit 0
S
printf '#!/bin/bash\n' > /tmp/stubs/sleep
chmod +x /tmp/stubs/*
refute "cluster: node1 made new does not start a second cluster" bash -c "echo n | bash 02-create-cluster.sh create"
check "cluster: create" bash -c "echo y | bash 02-create-cluster.sh create"
check "cluster: link0 and link1 are node1's own addresses" called 'node1 pvecm create homelab --link0 10.0.0.11 --link1 10.10.10.11$'
check "cluster: migration pinned to the mesh once quorate" called 'pvesh set /cluster/options --migration type=secure,network=10.10.10.0/24'
: > /etc/pve/datacenter.cfg; : > "$CALLS"
check "cluster: re-run" bash -c "echo y | bash 02-create-cluster.sh create"
check "cluster: re-run repairs a missing migration network" called 'pvesh set .*--migration'
: > "$CALLS"; check "cluster: third run" bash -c "echo y | bash 02-create-cluster.sh create"
refute "cluster: ... leaves an existing setting alone" called pvesh
rm /tmp/clustered
rm -f /etc/pve/corosync.conf
refute "cluster: a failed join is noticed, although pvecm ends with 0" env JOIN_FAILS=1 FAKE_NODE=node3 bash 02-create-cluster.sh join
check "cluster: ... at once, with a hint" said "docs/04"
check "cluster: join" env FAKE_NODE=node3 bash 02-create-cluster.sh join
check "cluster: node3 joins with its own addresses" called 'node3 pvecm add 10.0.0.11 --link0 10.0.0.13 --link1 10.10.10.13$'
rm /tmp/clustered; : > /etc/pve/datacenter.cfg; : > "$CALLS"
echo 'CEPH_IPS=()' > cluster.local.env
check "cluster: works without a mesh" bash -c "echo y | bash 02-create-cluster.sh create"
refute "cluster: ... and then sets no migration network" called migration
finish

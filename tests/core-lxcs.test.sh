#!/usr/bin/env bash
# 11-create-core-lxcs.sh: placement, one failing service, resuming, re-provisioning.
source /repo/tests/lib.sh
fake_cluster
cat > /tmp/stubs/pveam <<'EOF'
#!/bin/bash
echo "$FAKE_NODE pveam $*" >> "$CALLS"; t=debian-13-standard_13.6-1
[[ -n "${FAIL_ON:-}" && "pveam $*" =~ $FAIL_ON ]] && exit 1
case "$1" in available) printf "system          ${t}_%s.tar.zst   %s\n" amd64 amd64 arm64 arm64 ;;
  download) touch "/tmp/tmpl.$3" ;; list) for f in /tmp/tmpl.*; do [[ -e "$f" ]] && echo "local:vztmpl/${f#/tmp/tmpl.}   123MB"; done; exit 0 ;; esac
EOF
everywhere() { local n rc=0; for n in node1 node2 node3; do FAKE_NODE=$n bash "$@" || rc=1; done; return $rc; }
S=11-create-core-lxcs.sh
conf() { echo "/etc/pve/nodes/$1/lxc/$2.conf"; }

refute "a failing template download is an error" env FAIL_ON='pveam download' bash $S adguard
refute "and no container is created from it" called 'pct create'
: > "$CALLS"
refute "a failing service makes the run fail" env FAIL_ON='pct exec 101 -- bash /root/provision' bash $S all
check "the summary names it" said 'failed on node1: adguard'
check "the template is the amd64 one, not arm64" called 'pct create 101 local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst'
check "the failed container is marked unfinished" grep -q provisioning "$(conf node1 101)"
check "the services after it are still set up" called 'node1 pct exec 104 -- bash /root/provision.sh'
refute "their marker is gone" grep -q provisioning "$(conf node1 104)"

: > "$CALLS"
check "the next run succeeds" everywhere $S all
check "it finishes the failed container" called 'node1 pct exec 101 -- bash /root/provision.sh'
refute "without creating it again" called 'pct create 101'
refute "and leaves finished ones alone" called 'pct exec 104'
for want in node1/101 node1/104 node2/102 node2/103 node2/105 node2/106 node2/107; do
    check "container ${want#*/} is on its planned ${want%/*}" test -f "$(conf "${want%/*}" "${want#*/}")"
done
check "no unfinished marker is left" bash -c '! grep -l provisioning /etc/pve/nodes/*/lxc/*.conf'
check "containers start with their node" test "$(grep -c 'pct create.*--onboot 1' "$CALLS")" -eq 5
check "adguard2 uses the adguard provisioner" called 'pct push 105 .*/provision.sh'
check "caddy gets its Caddyfile" called 'pct push 102 .*/Caddyfile /root/Caddyfile'

: > "$CALLS"
check "a finished container can be provisioned again by name" env FAKE_NODE=node2 bash $S caddy
check "it is" called 'pct exec 102 -- bash /root/provision.sh'
refute "but not created again" called 'pct create'
refute "from another node it is refused" env FAKE_NODE=node3 bash $S caddy
check "the message says where to go" said 'node2'
refute "unknown services are refused" bash $S caddyy
refute "the old --ha flag is refused" bash $S all --ha

# keys: all nodes + the PC, not only the node that ran the script
rm "$(conf node1 104)"; cat > /tmp/stubs/pct.keys <<'EOF'
#!/bin/bash
p=""; for a in "$@"; do [[ "$p" == --ssh-public-keys ]] && cp "$a" /tmp/keys; p="$a"; done; exec bash /tmp/stubs/pct.real "$@"
EOF
sed 's/me="$(basename "$0")"/me=pct/' /tmp/stubs/qm > /tmp/stubs/pct.real; rm /tmp/stubs/pct; mv /tmp/stubs/pct.keys /tmp/stubs/pct; chmod +x /tmp/stubs/pct
echo 'ADMIN_SSH_PUBKEY="ssh-ed25519 AAAApc me@pc"' > cluster.local.env
check "create works with a PC key set" bash $S kuma
check "every node's key and the PC's key can log in" test "$(wc -l < /tmp/keys)" -eq 4
finish

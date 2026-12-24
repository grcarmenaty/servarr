#!/usr/bin/env bash
# Enable the Proxmox cluster firewall (host-level, defense in depth).
# Run ONCE, on any node — /etc/pve is cluster-wide.
#
#   bash 22-enable-firewall.sh
#
# Default-DROP inbound ON THE NODES, except the mesh, the other nodes, and
# management from the LAN. Guest traffic is NOT filtered — per-guest firewalls
# stay off unless you enable them on a NIC yourself.
#
# The rules are written disabled, shown, enabled when you say yes, and switched
# off again unless you confirm that you can still log in.
# LOCKOUT RECOVERY from any node's physical console:  pve-firewall stop

source "$(dirname "$0")/lib.sh"
require_root
require_pve

FW=/etc/pve/firewall/cluster.fw

grep -q '^Quorate:.*Yes' <<<"$(pvecm status 2>/dev/null)" || die "the cluster has no quorum (or does not exist)"

if grep -q '^enable: *1' "$FW" 2>/dev/null; then
    log "The firewall is already on. Edit it in the GUI: Datacenter → Firewall"
    exit 0
elif [[ -f "$FW" ]]; then
    log "${FW} exists and is disabled — using it as it is (delete it to start over)"
else
    # Proxmox itself always allows 8006, 22, VNC, SPICE and migration from the
    # node's own LAN subnet, and corosync on link0 only. The rest is up to us.
    mkdir -p "$(dirname "$FW")"
    {
        printf '[OPTIONS]\nenable: 0\npolicy_in: DROP\npolicy_out: ACCEPT\n\n[RULES]\n'
        if [[ "${#CEPH_IPS[@]}" -gt 0 ]]; then
            echo "IN ACCEPT -source ${CEPH_NETWORK} # mesh: Ceph, corosync link1, migration"
        fi
        for i in "${!NODE_IPS[@]}"; do echo "IN ACCEPT -source ${NODE_IPS[$i]} # ${NODE_NAMES[$i]}"; done
        cat <<EOF
IN ACCEPT -source ${LAN_CIDR} -p tcp -dport 8006 # web UI and API
IN ACCEPT -source ${LAN_CIDR} -p tcp -dport 22 # SSH
IN ACCEPT -source ${LAN_CIDR} -p tcp -dport 3000 # ntopng (docs/13)
IN ACCEPT -source ${AIOPS_IP} -p tcp -dport 8006 # maintenance agent (docs/17)
IN ACCEPT -p icmp # ping
EOF
    } > "$FW"
    log "Wrote ${FW}, disabled"
fi

sed 's/^/  /' "$FW"
echo
confirm "Enable the firewall on all nodes now?" || die "left disabled — run this again when ready"

# Also when this session is cut off or you press Ctrl-C.
trap 'pvesh set /cluster/firewall/options --enable 0' EXIT
pvesh set /cluster/firewall/options --enable 1
echo
log "Enabled; the nodes pick it up within 10 seconds. Now open a NEW SSH session"
log "and a NEW browser window to https://${NODE_IPS[0]}:8006 and check that both work."
reply=""
read -r -t 120 -p "Do both work? It is switched off again in 2 minutes without a yes [y/N] " reply || true
if [[ ! "$reply" =~ ^[Yy]$ ]]; then
    echo
    die "switching it off again. Check the rules above, then run this again"
fi
trap - EXIT
log "Firewall active on all nodes."

#!/usr/bin/env bash
# Form the Proxmox cluster.
#
#   On the FIRST node:   bash 02-create-cluster.sh create
#   On the OTHER nodes:  bash 02-create-cluster.sh join
#
# Join nodes one at a time; each join prompts for the first node's
# root password and TLS fingerprint confirmation.

source "$(dirname "$0")/lib.sh"
require_root
require_pve

MODE="${1:-}"
FIRST_IP="${NODE_IPS[0]}"

preflight() {
    # all nodes must resolve and answer, on the LAN and (if configured) the mesh
    for i in "${!NODE_NAMES[@]}"; do
        getent hosts "${NODE_NAMES[$i]}" >/dev/null \
            || die "${NODE_NAMES[$i]} not in /etc/hosts — run 01-post-install.sh first"
        ping -c1 -W2 "${NODE_IPS[$i]}" >/dev/null \
            || die "cannot ping ${NODE_NAMES[$i]} (${NODE_IPS[$i]}) on the LAN"
        if [[ "${#CEPH_IPS[@]}" -gt 0 ]]; then
            ping -c1 -W2 "${CEPH_IPS[$i]}" >/dev/null \
                || die "cannot ping ${NODE_NAMES[$i]} (${CEPH_IPS[$i]}) on the Ceph mesh — run 00-ceph-mesh-network.sh everywhere first"
        fi
    done
    log "preflight OK — all nodes reachable on all networks"
}

# corosync link args for the node at index $1: link0 = LAN, link1 = mesh
link_args() {
    local i="$1" args
    args=(--link0 "${NODE_IPS[$i]}")
    if [[ "${#CEPH_IPS[@]}" -gt 0 ]]; then args+=(--link1 "${CEPH_IPS[$i]}"); fi
    echo "${args[@]}"
}

# /etc/pve is read-only until corosync has quorum, a few seconds after create.
wait_quorum() {
    for _ in $(seq 60); do
        if grep -q '^Quorate:.*Yes' <<<"$(pvecm status 2>/dev/null)"; then return; fi
        sleep 1
    done
    die "no quorum after 60 s — see: journalctl -u corosync -u pve-cluster"
}

# Live migration over the 10 GbE mesh. Needs a mesh: without one Proxmox
# already uses the LAN, and naming a missing network breaks every migration.
pin_migration() {
    if [[ "${#CEPH_IPS[@]}" -eq 0 ]] || grep -q '^migration:' /etc/pve/datacenter.cfg 2>/dev/null; then return; fi
    pvesh set /cluster/options --migration "type=secure,network=${CEPH_NETWORK}"
    log "live migration pinned to ${CEPH_NETWORK} (datacenter.cfg)"
}

case "$MODE" in
create)
    [[ "$(hostname)" == "${NODE_NAMES[0]}" ]] \
        || die "'create' should run on ${NODE_NAMES[0]} (this is $(hostname))"
    if pvecm status >/dev/null 2>&1; then
        log "cluster already exists:"; pvecm status; wait_quorum; pin_migration; exit 0
    fi
    preflight
    confirm "Is this the first build? If other nodes already form a cluster, this would start a second one: answer no and see RUNBOOK, Repairs." \
        || die "nothing changed"
    log "Creating cluster '${CLUSTER_NAME}' (corosync links: $(link_args 0))"
    # shellcheck disable=SC2046
    pvecm create "${CLUSTER_NAME}" $(link_args 0)
    wait_quorum
    pin_migration
    pvecm status
    echo
    log "Now run 'bash 02-create-cluster.sh join' on the other nodes, one at a time."
    ;;
join)
    [[ "$(hostname)" != "${NODE_NAMES[0]}" ]] \
        || die "'join' runs on the other nodes, not ${NODE_NAMES[0]}"
    if pvecm status >/dev/null 2>&1; then
        log "this node is already in a cluster:"; pvecm status; exit 0
    fi
    preflight
    if [[ -n "$(ls -A /etc/pve/qemu-server 2>/dev/null)" || -n "$(ls -A /etc/pve/lxc 2>/dev/null)" ]]; then
        die "this node has guests — a joining node must be empty (docs/04-cluster.md)"
    fi
    IDX="$(this_node_index)"
    [[ -n "$IDX" ]] || die "hostname $(hostname) not in NODE_NAMES (cluster.env)"
    log "Joining cluster via ${FIRST_IP} (you'll be asked for its root password)"
    # shellcheck disable=SC2046
    pvecm add "${FIRST_IP}" $(link_args "$IDX") || true       # it can fail with exit code 0, so look
    [[ -f /etc/pve/corosync.conf ]] || die "the join failed, see the message above. 'hostname verification failed': docs/04"
    wait_quorum
    pvecm status
    ;;
*)
    die "usage: $0 create|join"
    ;;
esac

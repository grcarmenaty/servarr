#!/usr/bin/env bash
# Create the VM pool (and optional CephFS) and register them as Proxmox
# storage. Run ONCE, on any node, after all OSDs exist.
#
#   bash 05-create-pools.sh

source "$(dirname "$0")/lib.sh"
require_root
require_pve
[[ -f /etc/pve/ceph.conf ]] || die "Ceph not initialized"

OSD_COUNT="$(ceph osd stat -f json 2>/dev/null | sed -n 's/.*"num_up_osds":\([0-9]*\).*/\1/p')"
[[ -n "$OSD_COUNT" && "$OSD_COUNT" -ge 3 ]] \
    || die "need at least 3 OSDs up (found: ${OSD_COUNT:-0}) — create OSDs on every node first"

# --- RBD pool for VM disks ---------------------------------------------------
if grep -qx "${VM_POOL}" <<<"$(ceph osd pool ls)"; then
    log "pool '${VM_POOL}' already exists"
else
    log "Creating RBD pool '${VM_POOL}' (size=3, min_size=2) + Proxmox storage"
    # Proxmox's default autoscale mode is "warn": it never acts, and it keeps
    # the cluster in HEALTH_WARN. The ratio is a hint that this pool will hold
    # most of the data.
    pveceph pool create "${VM_POOL}" --pg_autoscale_mode on --target_size_ratio 0.8 --add_storages
fi
# pveceph exits 0 even when creating a pool or CephFS fails, so check.
grep -qx "${VM_POOL}" <<<"$(ceph osd pool ls)" || die "pool '${VM_POOL}' was not created — see the messages above"
if ! pvesm status --storage "${VM_POOL}" >/dev/null 2>&1; then
    log "Registering '${VM_POOL}' as Proxmox storage"
    pvesm add rbd "${VM_POOL}" --pool "${VM_POOL}" --content images,rootdir
fi
ceph osd pool set "${VM_POOL}" pg_autoscale_mode on

# --- optional CephFS ---------------------------------------------------------
if [[ "${CREATE_CEPHFS}" == "yes" ]]; then
    for node in "${NODE_NAMES[@]}"; do
        if ceph mds metadata "$node" >/dev/null 2>&1; then
            log "MDS already exists on ${node}"
        else
            log "Creating MDS on ${node}"
            node_ssh "$node" pveceph mds create \
                || die "could not create the MDS on ${node} — run 'pveceph mds create' there, then run this script again"
        fi
    done

    fs_exists() { grep -q "name: ${CEPHFS_NAME}," <<<"$(ceph fs ls 2>/dev/null)"; }
    if fs_exists; then
        log "CephFS '${CEPHFS_NAME}' already exists"
    else
        log "Waiting for the MDS daemons to report in"
        for _ in $(seq 30); do
            if grep -q standby <<<"$(ceph mds stat 2>/dev/null)"; then break; fi
            sleep 2
        done
        log "Creating CephFS '${CEPHFS_NAME}'"
        pveceph fs create --name "${CEPHFS_NAME}"
        fs_exists || die "CephFS '${CEPHFS_NAME}' was not created — see the messages above"
    fi
    if ! pvesm status --storage "${CEPHFS_NAME}" >/dev/null 2>&1; then
        log "Registering '${CEPHFS_NAME}' as Proxmox storage"
        for _ in $(seq 30); do
            if grep -q active <<<"$(ceph mds stat 2>/dev/null)"; then break; fi
            sleep 2
        done
        pvesm add cephfs "${CEPHFS_NAME}" --fs-name "${CEPHFS_NAME}" --content backup,iso,vztmpl
    fi
else
    log "CephFS creation skipped (CREATE_CEPHFS=no)"
fi

echo
ceph -s
echo
log "Storage registered. Check Datacenter → Storage in the web UI."
log "Next: docs/06-ha-and-vms.md — create the guests on '${VM_POOL}'."

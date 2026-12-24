#!/usr/bin/env bash
# Create the Wazuh SIEM VM (docs/14). Run on every node: it only acts on the
# node planned in GUEST_NODE (cluster.env). Safe to re-run.
#
#   bash 15-create-wazuh-vm.sh
#   bash deploy-guest.sh wazuh

source "$(dirname "$0")/lib.sh"
require_root
require_pve
[[ $# -eq 0 ]] || die "this script takes no arguments (HA is set up later by 20-enable-ha.sh)"

# Event history only: large, fast-changing, and not worth restoring.
create_vm "$WAZUH_VMID" "$WAZUH_NAME" "$WAZUH_IP" "$WAZUH_CORES" "$WAZUH_MEMORY_MB" \
    "$WAZUH_ROOT_GB" "$CLOUD_USER" "$DEBIAN_IMG" "${VM_POOL}:${WAZUH_DATA_GB},backup=0"
log "Next, from any node: bash deploy-guest.sh wazuh"

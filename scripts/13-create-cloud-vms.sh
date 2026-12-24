#!/usr/bin/env bash
# Create the cloud tier (docs/10): cloud-data (databases, NFS, Firefly and the
# household apps) and two Nextcloud servers, cloud1 and cloud2, that Caddy
# load-balances. Run on every node: each creates only the VMs planned for it
# in GUEST_NODE (cluster.env). Safe to re-run.
#
#   bash 13-create-cloud-vms.sh
#   bash deploy-guest.sh cloud-data   # then cloud1, then cloud2, in this order

source "$(dirname "$0")/lib.sh"
require_root
require_pve
[[ $# -eq 0 ]] || die "this script takes no arguments (HA is set up later by 20-enable-ha.sh)"

# This data disk IS backed up: personal files and every database.
create_vm "$CLOUDDATA_VMID" "$CLOUDDATA_NAME" "$CLOUDDATA_IP" "$CLOUDDATA_CORES" "$CLOUDDATA_MEMORY_MB" \
    "$CLOUDDATA_ROOT_GB" "$CLOUD_USER" "$DEBIAN_IMG" "${VM_POOL}:${CLOUDDATA_DATA_GB}"
for i in "${!CLOUD_APP_VMIDS[@]}"; do
    create_vm "${CLOUD_APP_VMIDS[$i]}" "${CLOUD_APP_NAMES[$i]}" "${CLOUD_APP_IPS[$i]}" "$CLOUD_APP_CORES" \
        "$CLOUD_APP_MEMORY_MB" "$CLOUD_APP_ROOT_GB" "$CLOUD_USER" "$DEBIAN_IMG"
done
log "Next, from any node: bash deploy-guest.sh cloud-data, then cloud1, then cloud2"

#!/usr/bin/env bash
# Create the photos VM (Immich, docs/11). Run on every node: it only acts on
# the node planned in GUEST_NODE (cluster.env). Safe to re-run.
#
#   bash 14-create-photos-vm.sh
#   bash deploy-guest.sh photos

source "$(dirname "$0")/lib.sh"
require_root
require_pve
[[ $# -eq 0 ]] || die "this script takes no arguments (HA is set up later by 20-enable-ha.sh)"

# Photos cannot be downloaded again, so this disk IS backed up.
create_vm "$PHOTOS_VMID" "$PHOTOS_NAME" "$PHOTOS_IP" "$PHOTOS_CORES" "$PHOTOS_MEMORY_MB" \
    "$PHOTOS_ROOT_GB" "$CLOUD_USER" "$DEBIAN_IMG" "${MEDIA_POOL}:${PHOTOS_DATA_GB}"
log "Next, from any node: bash deploy-guest.sh photos"

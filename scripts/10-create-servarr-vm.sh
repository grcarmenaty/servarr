#!/usr/bin/env bash
# Create the servarr media VM (docs/08). Run on every node: it only acts on the
# node planned in GUEST_NODE (cluster.env). Safe to re-run.
#
#   bash 10-create-servarr-vm.sh
#   bash deploy-guest.sh servarr      # then: install and start the stack

source "$(dirname "$0")/lib.sh"
require_root
require_pve
[[ $# -eq 0 ]] || die "this script takes no arguments (HA is set up later by 20-enable-ha.sh)"

# The data disk is not backed up: caches, or media that can be downloaded again.
create_vm "$SERVARR_VMID" "$SERVARR_NAME" "$SERVARR_IP" "$SERVARR_CORES" "$SERVARR_MEMORY_MB" \
    "$SERVARR_ROOT_GB" "$SERVARR_USER" "$DEBIAN_IMG" "${MEDIA_POOL}:$(servarr_data_gb),backup=0"
log "Next, from any node: bash deploy-guest.sh servarr"

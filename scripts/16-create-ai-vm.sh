#!/usr/bin/env bash
# Create the front of the AI server (docs/16): chat page, voice, the address all
# programs use, and a small model on the CPU. Run on every node: it only acts
# on the planned one. Safe to re-run. Graphics cards: 27-add-p40.sh.
#
#   bash 16-create-ai-vm.sh

source "$(dirname "$0")/lib.sh"
require_root
require_pve
[[ $# -eq 0 ]] || die "this script takes no arguments"
[[ -z "$(guest_conf "$AI_LXC_ID")" ]] || die "the AI LXC (${AI_LXC_ID}) exists and uses the same IP. Remove it first, or keep using it"

memory="$(ai_memory_mb)"         # on its own line, so a wrong AI_CPU_MODEL stops here
create_vm "$AI_VMID" "$AI_NAME" "$AI_IP" "$AI_CORES" "$memory" \
    "$AI_ROOT_GB" "$CLOUD_USER" "$DEBIAN_IMG" "${MEDIA_POOL}:${AI_DATA_GB},backup=0"
log "Next, from any node: bash deploy-guest.sh ai"

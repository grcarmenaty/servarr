#!/usr/bin/env bash
# Create the AI VM (docs/16), or bring the existing one in line with
# AI_PROFILE in cluster.env: size, and GPU attached or not. Run on every node:
# it only acts on AI_NODE. Safe to re-run.
#
#   bash 16-create-ai-vm.sh
#   bash deploy-guest.sh ai
#
# For a GPU profile, run 26-prepare-gpu-passthrough.sh on that node first.

source "$(dirname "$0")/lib.sh"
require_root
require_pve
[[ $# -eq 0 ]] || die "this script takes no arguments: set AI_PROFILE in cluster.env"

if [[ -n "$(guest_conf "$AI_LXC_ID")" ]]; then
    die "the AI LXC (${AI_LXC_ID}) exists and uses the same IP. Remove it first, or keep using it"
fi
where="$(guest_node "$AI_VMID")"
if [[ -n "$where" && "$where" != "$AI_NODE" ]]; then
    die "the AI VM is on ${where}, but AI_PROFILE=${AI_PROFILE} needs it on ${AI_NODE}. On ${where}:
       ha-manager remove vm:${AI_VMID}      (only if HA manages it)
       qm set ${AI_VMID} --delete hostpci0  (only if a card is attached; shut the VM down first)
       qm migrate ${AI_VMID} ${AI_NODE} --online
       then run this script on ${AI_NODE}"
fi

GPU=""
if [[ "$(hostname)" == "$AI_NODE" && "$AI_PROFILE" != cpu ]]; then
    GPU="$(find_gpu)"
    for fn in $(lspci -ns "$GPU" | awk '{print $1}'); do
        lspci -nnks "$fn" | grep -q 'Kernel driver in use: vfio-pci' \
            || die "${fn} is not reserved for VMs: run 26-prepare-gpu-passthrough.sh here and reboot this node"
    done
fi

if [[ -z "$where" ]]; then
    EXTRA=(--machine q35 --bios ovmf --efidisk0 "${VM_POOL}:1,efitype=4m,pre-enrolled-keys=0" --balloon 0)
    if [[ -n "$GPU" ]]; then EXTRA+=(--hostpci0 "0000:${GPU},pcie=1"); fi
    # host CPU type: inference needs AVX2, and a 24 GB card needs the host's
    # address width. Ubuntu: it packages the 580 driver, Debian 13 does not.
    VM_CPU_TYPE=host create_vm "$AI_VMID" "$AI_NAME" "$AI_IP" "$AI_CORES" "$AI_MEMORY_MB" \
        "$AI_ROOT_GB" "$CLOUD_USER" "$UBUNTU_IMG" "${MEDIA_POOL}:${AI_DATA_GB},backup=0" "${EXTRA[@]}"
    log "Next, from any node: bash deploy-guest.sh ai"
    exit 0
fi
should_create "$AI_VMID" "$AI_NAME" || true      # stops here if it is half-created
[[ "$(hostname)" == "$AI_NODE" ]] || exit 0

# ── converge an existing VM ──────────────────────────────────────────────
conf="$(qm config "$AI_VMID")"
has() { grep -qx -- "$1" <<<"$conf"; }
want_gpu=""; if [[ -n "$GPU" ]]; then want_gpu="hostpci0: 0000:${GPU},pcie=1"; fi
have_gpu="$(grep '^hostpci0:' <<<"$conf" || true)"
if has "memory: ${AI_MEMORY_MB}" && has "cores: ${AI_CORES}" && [[ "$have_gpu" == "$want_gpu" ]]; then
    log "The AI VM already matches AI_PROFILE=${AI_PROFILE}"
    if grep -q stopped <<<"$(qm status "$AI_VMID")"; then log "It is off: starting it"; qm start "$AI_VMID"; fi
    exit 0
fi
confirm "Restart the AI VM to apply AI_PROFILE=${AI_PROFILE} (${AI_CORES} cores, ${AI_MEMORY_MB} MB${GPU:+, GPU ${GPU}})?" \
    || die "nothing changed"
# Under HA, "qm shutdown" returns before the VM is off and the restart fails.
# And a VM with a card cannot move anyway.
if grep -qx "vm:${AI_VMID}" <<<"$(ha-manager config 2>/dev/null)"; then
    ha-manager remove "vm:${AI_VMID}"
    if [[ -z "$GPU" ]]; then warn "the AI VM was taken out of HA for this. Afterwards run 20-enable-ha.sh again"; fi
fi
qm shutdown "$AI_VMID" --timeout 180 --forceStop 1
qm set "$AI_VMID" --memory "$AI_MEMORY_MB" --cores "$AI_CORES"
if [[ -n "$GPU" ]]; then qm set "$AI_VMID" --hostpci0 "0000:${GPU},pcie=1"
elif [[ -n "$have_gpu" ]]; then qm set "$AI_VMID" --delete hostpci0; fi
qm start "$AI_VMID"
log "Done. Now run: bash deploy-guest.sh ai   (driver, model and presets for this profile)"

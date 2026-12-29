#!/usr/bin/env bash
# A Tesla P40 has arrived (docs/18): run this on the node that now holds it. It
# reserves the card, creates this node's GPU worker VM and starts the model. The
# AI server finds the worker by itself; no other machine needs a change.
#
#   bash 27-add-p40.sh --check   # before you buy or build in: is this node ready?
#   bash 27-add-p40.sh           # card installed. Says when to reboot the node;
#                                # then run it once more
#
# On a node without the card it does nothing. Safe to re-run: also use it when
# the card moved to another slot, or to repair a half-finished worker.

source "$(dirname "$0")/lib.sh"
require_root
require_pve
[[ $# -eq 0 || ( $# -eq 1 && "$1" == --check ) ]] || die "usage: $0 [--check]"

I="$(this_node_index)"
[[ -n "$I" ]] || die "$(hostname) is not in NODE_NAMES (cluster.env)"
ID="${GPU_VMIDS[$I]}"; NAME="${GPU_NAMES[$I]}"

# ── --check: works without a card, changes nothing ───────────────────────
if [[ "${1:-}" == --check ]]; then
    todo=0
    good()  { echo -e "  \e[1;32mok\e[0m    $*"; }
    fixme() { echo -e "  \e[1;33mTODO\e[0m  $*"; todo=1; }
    log "Is $(hostname) ready for a Tesla P40?"
    if [[ -d /sys/firmware/efi ]]; then good "starts in UEFI mode"
    else fixme "starts in legacy BIOS mode; 'Above 4G Decoding' needs UEFI with CSM off, so this node must be reinstalled (docs/18)"; fi
    if compgen -G '/sys/kernel/iommu_groups/*' >/dev/null; then good "IOMMU is on"
    else fixme "the IOMMU is off: switch on SVM and IOMMU (AMD) or VT-d (Intel) in the BIOS"; fi
    # A new card can renumber the slots, and unpinned port names follow the slot.
    loose=""
    for dev in /sys/class/net/*/device; do
        [[ -e "$dev" ]] || continue
        nic="$(basename "$(dirname "$dev")")"
        link="$(udevadm info -q property "/sys/class/net/${nic}" | sed -n 's/^ID_NET_LINK_FILE=//p')"
        if [[ -z "$link" ]] || ! grep -q '^Name=' "$link" 2>/dev/null; then loose+=" $nic"; fi
    done
    if [[ -z "$loose" ]]; then good "network port names are pinned"
    else fixme "port names can change when a card is added:${loose}. Run 'pve-network-interface-pinning generate', reboot, check the network"; fi
    free_gb="$(storage_free_gb "$GPU_STORAGE")"
    if [[ -z "$free_gb" ]]; then fixme "storage '${GPU_STORAGE}' does not exist here: create it, or set GPU_STORAGE (docs/18)"
    else
        if (( free_gb >= GPU_MODELS_GB )); then good "'${GPU_STORAGE}' has ${free_gb} GB free"
        elif [[ -z "$(guest_conf "$ID")" ]]; then fixme "'${GPU_STORAGE}' has ${free_gb} GB free, but the models need ${GPU_MODELS_GB} (GPU_MODELS_GB)"; fi
        if [[ -z "$(storage_vg "$GPU_STORAGE")" ]]; then fixme "cannot tell which disk '${GPU_STORAGE}' is on: make sure that it is an SSD (docs/18)"
        elif storage_is_rotating "$GPU_STORAGE"; then fixme "'${GPU_STORAGE}' is on a hard disk: plan a small SSD, or local-dense for this node (docs/18)"
        else good "'${GPU_STORAGE}' is not on a hard disk"; fi
    fi
    if [[ "$AI_CPU_MODEL" == big ]]; then echo "  When the card is here: AI_CPU_MODEL=\"small\" first. This script then says how."; fi
    if [[ -n "$(ai_env '^LLAMA_KEY_ROUTER=')" ]]; then good "the AI server is deployed"
    else fixme "the AI server is not deployed yet: 16-create-ai-vm.sh, then deploy-guest.sh ai"; fi
    slots="$(dmidecode -t slot 2>/dev/null | awk -F': ' '/Designation/ {d=$2} /^\tType:/ {t=$2} /Current Usage/ {printf "        %-24s %-28s %s\n", d, t, $2}' || true)"
    echo "  Slots of the board (you need a free x16 one, wired to the CPU):"
    echo "${slots:-        unknown, see the manual}"
    echo "  Check by hand (docs/18): power supply, EPS cable, fan and duct, length, and"
    echo "  that the machine starts without a graphics card or screen."
    exit "$todo"
fi

CARD="$(find_gpu_id "$GPU_PCI_ID")"
if [[ -z "$CARD" ]]; then
    log "No card ${GPU_PCI_ID} in $(hostname): nothing to do here."
    echo "    If you just installed it: is its power cable in? Does 'lspci -nn' show NVIDIA?"
    exit 0
fi
log "Found the card at ${CARD}: $(lspci -s "$CARD" | head -1 | cut -d: -f3-)"

# ── everything that can be checked before anything changes ───────────────
[[ -n "$(ai_env '^LLAMA_KEY_ROUTER=')" ]] \
    || die "the AI server does not run yet, or predates GPU workers: 16-create-ai-vm.sh, then deploy-guest.sh ai"
# Its VM needs the memory that the big model on the processor takes now.
ai="$AI_VMID"; tool=qm; again="deploy-guest.sh ai"
if [[ -n "$(guest_conf "$AI_LXC_ID")" ]]; then ai="$AI_LXC_ID"; tool=pct; again="17-create-ai-lxc.sh on the node of the AI server"; fi
has="$(sed -n '/^\[/q; s/^memory: *\([0-9]*\).*/\1/p' "$(guest_conf "$ai")" 2>/dev/null || true)"
if [[ "$AI_CPU_MODEL" != small ]] || (( ${has:-0} > $(ai_memory_mb small) )); then
    die "first make room, the card takes over the work of the big model (docs/18):
       1. set AI_CPU_MODEL=\"small\" in scripts/cluster.env and copy the repo to all nodes
       2. ${again}
       3. on the node of the AI server ($(guest_node "$ai")): ${tool} set ${ai} --memory $(ai_memory_mb small), then shut ${ai} down and start it
       4. run this script again"
fi
# The card shows its 24 GB through one large window. An older BIOS setting
# leaves no room for it, and then the driver fails inside the VM. A window that
# got no address still shows its size, but starts at 0.
largest=0
while read -r from to _; do
    size=$(( to - from + 1 )); if (( from > 0 && size > largest )); then largest=$size; fi
done < "/sys/bus/pci/devices/0000:${CARD}.0/resource"
(( largest >= 8 * 1024 ** 3 )) || die "the BIOS gave the card no memory window: switch on 'Above 4G Decoding' and switch off CSM (RUNBOOK Phase 1)"

if [[ "$(card_driver "$CARD")" != vfio-pci ]]; then
    bash "${SCRIPT_DIR}/26-prepare-gpu-passthrough.sh" "$CARD"
    log "After the reboot, run this script here again: bash ${SCRIPT_DIR}/27-add-p40.sh"
    exit 0
fi

# ── the worker VM ────────────────────────────────────────────────────────
# Not the bare slot address: slots can be renumbered when hardware changes, and
# the VM would then grab whatever sits there. Proxmox checks this entry against
# the real device at every start, and refuses if it is not this card.
sys="/sys/bus/pci/devices/0000:${CARD}.0"
hex() { sed 's/^0x//' "${sys}/$1"; }
map="node=$(hostname),path=0000:${CARD},id=$(hex vendor):$(hex device),iommugroup=$(basename "$(readlink -f "${sys}/iommu_group")"),subsystem-id=$(hex subsystem_vendor):$(hex subsystem_device)"
mkdir -p /etc/pve/mapping          # Proxmox 9.3 does not create it, and then fails to save
if grep -qx "$NAME" /etc/pve/mapping/pci.cfg 2>/dev/null; then
    pvesh set "/cluster/mapping/pci/${NAME}" --map "$map"
else
    pvesh create /cluster/mapping/pci --id "$NAME" --map "$map" --description "Tesla P40 in $(hostname) (docs/18)"
fi

if [[ -z "$(guest_conf "$ID")" ]]; then
    free_gb="$(storage_free_gb "$GPU_STORAGE")"
    [[ -n "$free_gb" ]] || die "storage '${GPU_STORAGE}' does not exist on $(hostname): create it, or set GPU_STORAGE in cluster.env (docs/18)"
    (( free_gb >= GPU_MODELS_GB )) || die "'${GPU_STORAGE}' has ${free_gb} GB free, the models need up to ${GPU_MODELS_GB} (GPU_MODELS_GB)"
    # A VM with a card gets all its memory at once, and can never lend it out.
    free_mb="$(awk '/^MemAvailable/ {print int($2 / 1024)}' /proc/meminfo)"
    (( free_mb >= GPU_MEMORY_MB + 2048 )) || die "$(hostname) has only ${free_mb} MB of memory free, the worker needs ${GPU_MEMORY_MB} and some reserve: move a guest away first (docs/06)"
    if [[ "${GPU_MODELS[$I]}" != local-dense ]] && storage_is_rotating "$GPU_STORAGE"; then
        warn "'${GPU_STORAGE}' is on a hard disk. ${GPU_MODELS[$I]} would be very slow on it (docs/18, 'The disk under the lookup table')."
        warn "Better: add a small SSD and set GPU_STORAGE, or set this card to local-dense in GPU_MODELS."
        confirm "Continue on the hard disk anyway?" || die "nothing changed"
    fi
    # Ubuntu: it packages the 580 driver, Debian 13 does not. No ballooning:
    # memory of a VM with a card is fixed.
    VM_CPU_TYPE=host MOVES_NEVER=1 create_vm "$ID" "$NAME" "${GPU_IPS[$I]}" "$GPU_CORES" "$GPU_MEMORY_MB" \
        "$GPU_ROOT_GB" "$CLOUD_USER" "$UBUNTU_IMG" "${GPU_STORAGE}:${GPU_MODELS_GB},backup=0" \
        --machine q35 --bios ovmf --efidisk0 "${VM_POOL}:1,efitype=4m,pre-enrolled-keys=0" --balloon 0 \
        --hostpci0 "mapping=${NAME},pcie=1"
else
    should_create "$ID" "$NAME" || true          # stops here if it is half-created
    [[ "$(guest_node "$ID")" == "$(hostname)" ]] || die "VM ${ID} is on $(guest_node "$ID"), but belongs to $(hostname)"
    if grep -q stopped <<<"$(qm status "$ID")"; then qm start "$ID"; fi
fi

# ── driver, model, start ─────────────────────────────────────────────────
bash "${SCRIPT_DIR}/deploy-guest.sh" "$NAME"
log "${NAME} is set up with ${GPU_MODELS[$I]}. Loading the model takes a few minutes; then it turns green at"
echo "    http://${AI_IP}:8404        (a program sees nothing but faster answers)"
echo "  Next: measure speed and temperature (docs/18), and run 18-create-aiops-lxc.sh"
echo "  on every node, so that the maintenance agent watches this worker too."

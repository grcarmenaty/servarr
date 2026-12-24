#!/usr/bin/env bash
# Reserve this node's NVIDIA card for a VM (docs/16): at the next boot the
# card is claimed by vfio-pci, and no host driver touches it. Run on the node
# that holds the card, then reboot that node. Safe to re-run.
#
#   bash 26-prepare-gpu-passthrough.sh            # the only NVIDIA card
#   bash 26-prepare-gpu-passthrough.sh 01:00      # when there are several
#
# Undo: rm /etc/modprobe.d/gpu-passthrough.conf /etc/modules-load.d/vfio.conf
#       update-initramfs -u -k all, reboot.

source "$(dirname "$0")/lib.sh"
require_root
require_pve

ADDR="$(find_gpu "${1:-}")"
log "Card and its companion functions:"
lspci -nns "$ADDR"
IDS="$(lspci -ns "$ADDR" | awk '{print $3}' | sort -u | paste -sd, -)"

compgen -G '/sys/kernel/iommu_groups/*' >/dev/null \
    || die "the IOMMU is off: enable SVM and IOMMU in the BIOS (RUNBOOK Phase 1), then retry"

# Everything in the card's IOMMU group moves to the VM together with it.
others=""
for dev in "/sys/bus/pci/devices/0000:${ADDR}.0/iommu_group/devices/"*; do
    slot="${dev##*/}"
    if [[ "$slot" == "0000:${ADDR}."* ]]; then continue; fi
    # Bridges have no driver to lose: PCI bridges (0604), and the dummy host
    # bridges (0600) that Ryzen CPUs often put into the same group.
    if lspci -ns "$slot" | grep -qE ' 060[04]: '; then continue; fi
    others+="$(lspci -s "$slot")"$'\n'
done
if [[ -n "$others" ]]; then
    warn "these devices share the card's IOMMU group and would be lost to the host:"
    printf '%s' "$others" >&2
    die "move the card to another slot (usually the one wired to the CPU) and retry"
fi

if [[ "$(lspci -n | grep -cE ' 03(00|02): ')" -eq 1 ]]; then
    warn "this is the node's only graphics device: its own screen goes dark after the reboot."
    warn "Make sure SSH works, and that the machine boots without a monitor."
fi
confirm "Reserve ${ADDR} (${IDS}) for VMs on $(hostname)?" || die "aborted, nothing changed"

printf '%s\n' vfio vfio_iommu_type1 vfio_pci > /etc/modules-load.d/vfio.conf
cat > /etc/modprobe.d/gpu-passthrough.conf <<EOF
# Written by 26-prepare-gpu-passthrough.sh
options vfio-pci ids=${IDS}
softdep nouveau pre: vfio-pci
softdep snd_hda_intel pre: vfio-pci
blacklist nouveau
blacklist nova_core
blacklist nvidiafb
EOF
update-initramfs -u -k all

log "Done. Now move the guests off this node (docs/06), reboot it, and check:"
echo "  lspci -nnks ${ADDR}      # every function: 'Kernel driver in use: vfio-pci'"
echo "Then set AI_PROFILE in cluster.env, copy the repo to all nodes, and run"
echo "  bash ${SCRIPT_DIR}/16-create-ai-vm.sh"

#!/usr/bin/env bash
# Reserve this node's NVIDIA card for a VM (docs/18; for a P40 start with
# 27-add-p40.sh, which calls this): at the next boot the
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
CONF=/etc/modprobe.d/gpu-passthrough.conf
# A card reserved earlier stays reserved (a GTX 960 next to a P40).
ALL_IDS="$({ tr , '\n' <<<"$IDS"; sed -n 's/^options vfio-pci ids=//p' "$CONF" 2>/dev/null | tr , '\n' || true; } | sort -u | paste -sd, -)"

compgen -G '/sys/kernel/iommu_groups/*' >/dev/null \
    || die "the IOMMU is off: switch on SVM and IOMMU (AMD) or VT-d (Intel) in the BIOS (RUNBOOK Phase 1), then retry"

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
    die "move the card to another slot (usually the top one, wired to the CPU) and retry"
fi

# 0300 is a card with a screen output. A Tesla (0302) has none.
if [[ "$(lspci -n | awk '$2 == "0300:" {print $1}')" == "${ADDR}".[0-7] ]]; then
    warn "this is the node's only graphics card with a screen output: its own screen goes dark after the reboot."
    warn "Make sure SSH works, and that the machine boots without a monitor."
fi
confirm "Reserve ${ADDR} (${IDS}) for VMs on $(hostname)?" || die "aborted, nothing changed"

printf '%s\n' vfio vfio_iommu_type1 vfio_pci > /etc/modules-load.d/vfio.conf
cat > "$CONF" <<EOF
# Written by 26-prepare-gpu-passthrough.sh
options vfio-pci ids=${ALL_IDS}
softdep nouveau pre: vfio-pci
softdep snd_hda_intel pre: vfio-pci
blacklist nouveau
blacklist nova_core
blacklist nvidiafb
EOF
update-initramfs -u -k all

log "Done. Now move the guests off this node (docs/06), reboot it, and check:"
echo "  lspci -nnks ${ADDR}      # every function: 'Kernel driver in use: vfio-pci'"

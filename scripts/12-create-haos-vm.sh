#!/usr/bin/env bash
# Create the Home Assistant OS VM (optional — smart home hub, docs/09). Run on
# every node: it only acts on the node planned in GUEST_NODE (cluster.env).
# Safe to re-run.
#
#   bash 12-create-haos-vm.sh
#
# HAOS ships as a ready-made disk image (no installer, no cloud-init). It
# takes its IP via DHCP — reserve HAOS_IP for its MAC in the router.

source "$(dirname "$0")/lib.sh"
require_root
require_pve
[[ $# -eq 0 ]] || die "this script takes no arguments (HA is set up later by 20-enable-ha.sh)"

should_create "$HAOS_VMID" haos || exit 0
require_ceph_pool "$VM_POOL"

URL="https://github.com/home-assistant/operating-system/releases/download/${HAOS_VERSION}/haos_ova-${HAOS_VERSION}.qcow2.xz"
check_cpu_type
IMG="/var/lib/vz/template/cloud/haos_ova-${HAOS_VERSION}.qcow2"
if [[ ! -f "$IMG" ]]; then
    log "Downloading Home Assistant OS ${HAOS_VERSION}"
    mkdir -p "$(dirname "$IMG")"
    wget -q --show-progress -O "${IMG}.xz" "$URL" \
        || die "download failed — check HAOS_VERSION in cluster.env against https://github.com/home-assistant/operating-system/releases"
    xz -dc "${IMG}.xz" > "${IMG}.part"
    mv "${IMG}.part" "$IMG"
    rm "${IMG}.xz"
fi

log "Creating VM ${HAOS_VMID} (haos): 2 cores, ${HAOS_MEMORY_MB} MB RAM, UEFI"
# The tag marks the VM as unfinished until the last step has worked.
qm create "$HAOS_VMID" \
    --name haos \
    --memory "$HAOS_MEMORY_MB" \
    --cores 2 \
    --cpu "$VM_CPU_TYPE" \
    --net0 "virtio,bridge=vmbr0" \
    --bios ovmf \
    --machine q35 \
    --efidisk0 "${VM_POOL}:1,efitype=4m,pre-enrolled-keys=0" \
    --scsihw virtio-scsi-single \
    --agent enabled=1 \
    --ostype l26 \
    --onboot 1 \
    --tags provisioning
qm set "$HAOS_VMID" --scsi0 "${VM_POOL}:0,import-from=${IMG},discard=on,iothread=1"
qm set "$HAOS_VMID" --boot order=scsi0
qm start "$HAOS_VMID"
qm set "$HAOS_VMID" --delete tags

log "HAOS is booting (the first boot takes a few minutes)."
echo "  1. Reserve ${HAOS_IP} for this VM's MAC in the router's DHCP, then: qm reboot ${HAOS_VMID}"
echo "     (MAC: $(qm config "$HAOS_VMID" | sed -n 's/^net0.*virtio=\([^,]*\).*/\1/p'))"
echo "  2. Onboarding: http://${HAOS_IP}"
echo "  3. Let Home Assistant accept requests from Caddy, or http://hass.${DOMAIN} answers"
echo "     '400: Bad Request'. Settings → System → Network → HTTP server: turn on"
echo "     'Trust X-Forwarded-For', add ${CORE_LXC_IPS[1]} to 'Trusted proxies', save, and"
echo "     confirm the new settings within 5 minutes."

#!/usr/bin/env bash
# Desktop VM factory (docs/15): stamp out a Debian 13 + XFCE + xrdp desktop
# VM in one command. The VM is created on the node where you run this.
#
#   bash 30-create-desktop-vm.sh <name> [memory_mb] [cores] [disk_gb]
#   bash 30-create-desktop-vm.sh testbox
#   bash 30-create-desktop-vm.sh workbench 8192 4 60
#
# The VM gets a DHCP address, installs the desktop on first boot (~10 minutes),
# and is then reachable with any RDP client or through Guacamole.

source "$(dirname "$0")/lib.sh"
shopt -s inherit_errexit      # stop inside $( ) too: a failed image download
require_root
require_pve

NAME="${1:-}"
MEM="${2:-4096}"
CORES="${3:-2}"
DISK_GB="${4:-40}"
[[ "$NAME" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "usage: $0 <name> [memory_mb] [cores] [disk_gb]   (name: lowercase letters, digits, hyphens)"
[[ "${MEM}${CORES}${DISK_GB}" =~ ^[0-9]+$ ]] || die "memory, cores and disk must be numbers"
require_ceph_pool "$VM_POOL"

DESKTOP_USER="desk"
PASSWORD="$(openssl rand -hex 6)"
IMG="$(fetch_image "$DEBIAN_IMG")"
KEYS="$(guest_keyfile)"

# 300 and up: the lower IDs are reserved for the guests in cluster.env.
VMID=300
while [[ -n "$(guest_conf "$VMID")" ]]; do VMID=$((VMID + 1)); done

# The cloud-init file needs a storage that accepts "snippets".
CONTENT="$(pvesh get /storage/local --output-format json | sed -n 's/.*"content":"\([^"]*\)".*/\1/p')"
[[ -n "$CONTENT" ]] || die "cannot read the settings of storage 'local'"
if [[ "$CONTENT" != *snippets* ]]; then
    log "Enabling snippets on storage 'local'"
    pvesm set local --content "${CONTENT},snippets"
fi

SNIPPET="/var/lib/vz/snippets/desktop-${VMID}.yaml"
log "Writing cloud-init user-data (${SNIPPET})"
mkdir -p /var/lib/vz/snippets
rm -f "$SNIPPET"
trap 'rm -f "$SNIPPET"' ERR
# umask: the file holds the login password.
( umask 077; cat > "$SNIPPET" ) <<EOF
#cloud-config
hostname: ${NAME}
manage_etc_hosts: true
timezone: ${TIMEZONE}
users:
  - name: ${DESKTOP_USER}
    groups: sudo
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    lock_passwd: false
    ssh_authorized_keys:
$(sed 's/^/      - /' "$KEYS")
chpasswd:
  expire: false
  users:
    - {name: ${DESKTOP_USER}, password: "${PASSWORD}", type: text}
package_update: true
packages:
  - task-xfce-desktop
  - xrdp
  - dbus-x11
  - qemu-guest-agent
runcmd:
  - systemctl start qemu-guest-agent
  - adduser xrdp ssl-cert
  - bash -c 'echo xfce4-session > /home/${DESKTOP_USER}/.xsession && chown ${DESKTOP_USER}:${DESKTOP_USER} /home/${DESKTOP_USER}/.xsession'
  - systemctl enable xrdp
  - systemctl restart xrdp
  # everything is set up: ignore this file from now on, so it can be deleted
  - touch /etc/cloud/cloud-init.disabled
EOF
rm -f "$KEYS"

check_cpu_type
log "Creating desktop VM ${VMID} (${NAME}): ${CORES} cores, ${MEM} MB RAM, ${DISK_GB} GB disk"
qm create "$VMID" \
    --name "$NAME" \
    --memory "$MEM" \
    --cores "$CORES" \
    --cpu "$VM_CPU_TYPE" \
    --net0 "virtio,bridge=vmbr0" \
    --scsihw virtio-scsi-single \
    --agent enabled=1 \
    --ostype l26 \
    --tags desktop
# This VM is new and empty: if a step below fails, remove it again.
trap 'warn "failed — removing the unfinished VM ${VMID}"; qm destroy "$VMID" --purge || true; rm -f "$SNIPPET"' ERR
qm set "$VMID" --scsi0 "${VM_POOL}:0,import-from=${IMG},discard=on,iothread=1"
qm disk resize "$VMID" scsi0 "${DISK_GB}G"
qm set "$VMID" \
    --ide2 "${VM_POOL}:cloudinit" \
    --boot order=scsi0 \
    --ipconfig0 "ip=dhcp" \
    --nameserver "${LAN_DNS}" \
    --cicustom "user=local:snippets/desktop-${VMID}.yaml"
qm start "$VMID"
trap - ERR

echo
log "Desktop '${NAME}' (VM ${VMID}) is installing XFCE — the first boot takes about 10 minutes."
echo "  Login:      ${DESKTOP_USER} / ${PASSWORD}"
echo "  Its IP:     qm guest cmd ${VMID} network-get-interfaces | grep -oE '\"ip-address\" *: *\"[0-9.]+\"'"
echo "              (fails until the installation is almost done)"
echo "  Connect:    any RDP client → <ip>:3389, or add it in Guacamole"
echo "              (http://desktop.${DOMAIN}) — docs/15-remote-desktops.md"
echo "  Afterwards: once you have logged in, delete the setup file. It holds the password, and"
echo "              until then the VM only starts on this node:"
echo "              qm shutdown ${VMID} && qm set ${VMID} --delete cicustom,ide2 && rm ${SNIPPET} && qm start ${VMID}"
echo "  Destroy:    qm stop ${VMID} && qm destroy ${VMID} --purge && rm -f ${SNIPPET}"

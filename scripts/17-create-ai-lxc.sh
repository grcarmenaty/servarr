#!/usr/bin/env bash
# The front of the AI server as a native LXC instead of a VM (docs/16): less
# overhead. Same services, IP and names as the VM - run one or the other. It uses
# the GPU workers (27-add-p40.sh) just the same. Run on every node: it only acts
# on the planned one. Safe to re-run: it then updates the software.
#
#   bash 17-create-ai-lxc.sh
#
# No card in the container itself, on purpose. It would share the host's NVIDIA driver, and
# the last driver for these cards (580) has already failed to build on newer
# Proxmox kernels. In a VM that old driver stays away from the hypervisor.

source "$(dirname "$0")/lib.sh"
require_root
require_pve
[[ $# -eq 0 ]] || die "this script takes no arguments"
[[ -z "$(guest_conf "$AI_VMID")" ]] || die "the AI VM (${AI_VMID}) exists and uses the same IP. Remove it first, or keep using it"

memory="$(ai_memory_mb)"
# A container whose installation failed can simply continue.
if [[ "$(guest_node "$AI_LXC_ID")" == "$(hostname)" ]]; then
    has="$(sed -n '/^\[/q; s/^memory: *\([0-9]*\).*/\1/p' "$(guest_conf "$AI_LXC_ID")")"
    # Too little memory does not fail, it crawls.
    [[ -z "$has" ]] || (( has >= memory )) || die "the container has ${has} MB, but AI_CPU_MODEL=\"${AI_CPU_MODEL}\" needs ${memory}: pct set ${AI_LXC_ID} --memory ${memory}"
    log "The container exists: installing or updating its software"
elif should_create "$AI_LXC_ID" "$AI_NAME"; then
    require_ceph_pool "$VM_POOL"
    tmpl="$(lxc_template)"
    keys="$(guest_keyfile)"
    pct create "$AI_LXC_ID" "$tmpl" --hostname "$AI_NAME" --unprivileged 1 --features nesting=1 \
        --ostype debian --cores "$AI_CORES" --memory "$memory" --swap 0 \
        --rootfs "${VM_POOL}:${AI_ROOT_GB}" \
        --mp0 "${MEDIA_POOL}:${AI_DATA_GB},mp=/mnt/models,backup=0" \
        --net0 "name=eth0,bridge=vmbr0,ip=${AI_LXC_IP}/${LAN_CIDR#*/},gw=${LAN_GATEWAY}" \
        --nameserver "$LAN_DNS" --searchdomain "$DOMAIN" --ssh-public-keys "$keys" \
        --timezone "$TIMEZONE" --onboot 1 --tags provisioning
    rm -f "$keys"
else
    exit 0
fi

lxc_start_wait "$AI_LXC_ID"
log "Installing the software (Open WebUI is large, allow several minutes)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
sed -e "s|@DOMAIN@|${DOMAIN}|g" -e "s|@AI_IP@|${AI_LXC_IP}|g" \
    -e "s|@CPU_MODEL@|cpu-${AI_CPU_MODEL}|g" -e "s|@GPU1_IP@|${GPU_IPS[0]}|" -e "s|@GPU2_IP@|${GPU_IPS[1]}|" -e "s|@GPU3_IP@|${GPU_IPS[2]}|" \
    "${SCRIPT_DIR}/core/provision-ai-lxc.sh" > "$work/provision.sh"
tar -C "${REPO_DIR}/ai" -cf "$work/ai.tar" models.tsv fetch-models.sh haproxy.cfg webui-key.py models/cpu-big.env models/cpu-small.env models/decider.env
pct push "$AI_LXC_ID" "$work/provision.sh" /root/provision.sh
pct push "$AI_LXC_ID" "$work/ai.tar" /root/ai.tar
pct exec "$AI_LXC_ID" -- bash /root/provision.sh
if grep -q '^tags:.*provisioning' <<<"$(pct config "$AI_LXC_ID")"; then pct set "$AI_LXC_ID" --delete tags; fi
log "AI server ready: http://chat.${DOMAIN} - create your account first, it becomes the admin (docs/16)"

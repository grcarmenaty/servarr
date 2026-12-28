#!/usr/bin/env bash
# Install the Wazuh agent on every node, container and VM that exists, from one node
# (docs/14, docs/21). Safe to re-run: what is enrolled already is skipped, and after a
# new WAZUH_VERSION it upgrades. A machine that fails does not stop the others.
#
#   bash 28-enroll-wazuh.sh              # all
#   bash 28-enroll-wazuh.sh servarr 105  # only these, by name or guest ID

source "$(dirname "$0")/lib.sh"
require_root
require_pve
AGENT="${SCRIPT_DIR}/25-install-wazuh-agent.sh"
[[ -n "$(guest_conf "$WAZUH_VMID")" ]] || die "there is no Wazuh server yet: docs/14"
timeout 5 bash -c "</dev/tcp/${WAZUH_IP}/1515" 2>/dev/null || die "the Wazuh server ${WAZUH_IP} does not accept agents (port 1515). Is it running?"

RUN="cat > /tmp/agent.sh && bash /tmp/agent.sh ${WAZUH_IP} ${WAZUH_VERSION}; rc=\$?; rm -f /tmp/agent.sh; exit \$rc"
good=() bad=() wanted=("$@")
want() { # want <name> <id>
    local w
    [[ ${#wanted[@]} -gt 0 ]] || return 0
    for w in "${wanted[@]}"; do if [[ "$w" == "$1" || "$w" == "$2" ]]; then return 0; fi; done
    return 1
}
enroll() { # enroll <name> <command...>: the agent script comes on stdin
    local name="$1"; shift
    log "${name}"
    if "$@" < "$AGENT" 2>&1 | tail -3 | sed 's/^/    /'; then good+=("$name"); else bad+=("$name"); warn "${name}: failed, see above"; fi
}
vm() { ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR \
    -o UserKnownHostsFile=/root/.ssh/known_hosts_guests "$1" "sudo bash -c '${RUN}'"; }

for n in "${NODE_NAMES[@]}"; do if want "$n" -; then enroll "$n" node_ssh "$n" "$RUN"; fi; done

lxc=("$AIOPS_LXC_ID:aiops" "$AI_LXC_ID:ai")
for i in "${!CORE_LXC_IDS[@]}"; do lxc+=("${CORE_LXC_IDS[$i]}:${CORE_LXC_NAMES[$i]}"); done
for entry in "${lxc[@]}"; do
    id="${entry%%:*}" name="${entry#*:}"; node="$(guest_node "$id")"
    if [[ -n "$node" ]] && want "$name" "$id"; then
        enroll "$name" node_ssh "$node" "pct exec $id -- bash -c '${RUN}'"
    fi
done

vms=("$SERVARR_VMID:$SERVARR_NAME:$SERVARR_USER@$SERVARR_IP" "$CLOUDDATA_VMID:$CLOUDDATA_NAME:$CLOUD_USER@$CLOUDDATA_IP"
    "$PHOTOS_VMID:$PHOTOS_NAME:$CLOUD_USER@$PHOTOS_IP" "$AI_VMID:$AI_NAME:$CLOUD_USER@$AI_IP")
for i in "${!CLOUD_APP_VMIDS[@]}"; do vms+=("${CLOUD_APP_VMIDS[$i]}:${CLOUD_APP_NAMES[$i]}:$CLOUD_USER@${CLOUD_APP_IPS[$i]}"); done
for i in "${!GPU_VMIDS[@]}"; do vms+=("${GPU_VMIDS[$i]}:${GPU_NAMES[$i]}:$CLOUD_USER@${GPU_IPS[$i]}"); done
for entry in "${vms[@]}"; do
    IFS=: read -r id name host <<<"$entry"
    if [[ -n "$(guest_conf "$id")" ]] && want "$name" "$id"; then enroll "$name" vm "$host"; fi
done

echo
log "Watched by Wazuh: ${good[*]:-none}"
[[ ${#bad[@]} -eq 0 ]] || die "not enrolled: ${bad[*]}. Are they running? Run: bash $0 ${bad[*]}"
[[ ${#good[@]} -gt 0 ]] || die "nothing matched '$*'"
log "Home Assistant (${HAOS_VMID}) and the Wazuh VM itself cannot run an agent this way"

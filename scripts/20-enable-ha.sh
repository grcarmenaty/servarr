#!/usr/bin/env bash
# Put the guests of cluster.env under Proxmox HA, keep the redundant pairs
# (cloud1/cloud2, adguard/adguard2) on different nodes, and make the HA
# scheduler look at memory. Guests with HA_ENROLL_*=no, or tied to one node by
# a GPU, are taken OUT of HA. Idempotent — run any time, from any node.
#
#   bash 20-enable-ha.sh

source "$(dirname "$0")/lib.sh"
require_root
require_pve

grep -q '^Quorate:.*Yes' <<<"$(pvecm status 2>/dev/null)" || die "the cluster has no quorum (or does not exist)"

# By default the scheduler counts guests. "static" weighs their configured
# memory, HA and non-HA alike.
if ! grep -q '^crs:.*ha=' /etc/pve/datacenter.cfg 2>/dev/null; then
    pvesh set /cluster/options --crs ha=static
    log "HA scheduler: static (by configured memory)"
fi

sid() { # sid <id> → vm:<id> or ct:<id>, or nothing when the guest does not exist
    case "$(guest_conf "$1")" in
        */qemu-server/*) echo "vm:$1" ;;
        */lxc/*)         echo "ct:$1" ;;
    esac
}
in_ha() { grep -qx "$1" <<<"$(ha-manager config)"; }

ha_guest() { # ha_guest <id> <label> [yes|no]
    local id="$1" label="$2" want="${3:-yes}" s
    s="$(sid "$id")"
    if [[ -z "$s" ]]; then log "${label} (${id}): does not exist yet — skipped"; return; fi
    if grep -q '^tags:.*provisioning' "$(guest_conf "$id")"; then
        warn "${label} (${id}): half-created — skipped, see its create script"; return
    fi
    if grep -q '^hostpci' "$(guest_conf "$id")"; then want="no"; label+=" [GPU]"; fi
    if [[ "$want" == yes ]]; then
        if in_ha "$s"; then log "${label} (${s}): already in HA"
        else ha-manager add "$s" --state started; log "${label} (${s}): added to HA"; fi
    elif in_ha "$s"; then ha-manager remove "$s"; log "${label} (${s}): REMOVED from HA"
    else log "${label} (${s}): not in HA, as configured"; fi
}

for i in "${!CORE_LXC_IDS[@]}"; do ha_guest "${CORE_LXC_IDS[$i]}" "${CORE_LXC_NAMES[$i]}"; done
ha_guest "$AIOPS_LXC_ID"   "aiops"
ha_guest "$SERVARR_VMID"   "$SERVARR_NAME"
ha_guest "$HAOS_VMID"      "haos"
ha_guest "$CLOUDDATA_VMID" "$CLOUDDATA_NAME"
for i in "${!CLOUD_APP_VMIDS[@]}"; do ha_guest "${CLOUD_APP_VMIDS[$i]}" "${CLOUD_APP_NAMES[$i]}"; done
ha_guest "$PHOTOS_VMID"    "$PHOTOS_NAME"
ha_guest "$WAZUH_VMID"     "$WAZUH_NAME"    "$HA_ENROLL_WAZUH"
ha_guest "$AI_VMID"        "$AI_NAME (VM)"  "$HA_ENROLL_AI"
ha_guest "$AI_LXC_ID"      "$AI_NAME (LXC)" "$HA_ENROLL_AI"
# Never in HA: desktops from script 30 (docs/15).

# ── redundant pairs must not share a node ─────────────────────────────────
keep_apart() { # keep_apart <rule> <id> <id>
    local rule="$1" a b out
    a="$(sid "$2")"; b="$(sid "$3")"
    if [[ -z "$a" || -z "$b" ]] || ! in_ha "$a" || ! in_ha "$b"; then
        warn "rule ${rule}: needs both $2 and $3 in HA — run this again later"; return
    fi
    # Taking a guest out of HA also takes it out of its rule, which then does nothing.
    if grep -q "^resource-affinity: ${rule}\$" /etc/pve/ha/rules.cfg 2>/dev/null; then
        ha-manager rules set resource-affinity "$rule" --resources "$a,$b"
        log "rule ${rule}: present"; return
    fi
    # Right after the first guest enters HA the manager does not know the nodes
    # yet and refuses the rule ("more resources than available nodes").
    for _ in $(seq 30); do
        if out="$(ha-manager rules add resource-affinity "$rule" --affinity negative --resources "$a,$b" 2>&1)"; then
            log "rule ${rule}: ${a} and ${b} stay on different nodes"; return
        fi
        [[ "$out" == *"available nodes"* ]] || break
        sleep 5
    done
    die "could not add the rule ${rule}: ${out}"
}
keep_apart nextcloud-apart "${CLOUD_APP_VMIDS[0]}" "${CLOUD_APP_VMIDS[1]}"
keep_apart dns-apart       "${CORE_LXC_IDS[0]}"    "${CORE_LXC_IDS[4]}"

echo
ha-manager status
echo
# After a failure guests stay where they were recovered. Show the way back.
away=0
for id in $(printf '%s\n' "${!GUEST_NODE[@]}" | sort -n); do
    s="$(sid "$id")"; where="$(guest_node "$id")"
    [[ -n "$s" && "$where" != "${GUEST_NODE[$id]}" ]] || continue
    if [[ $away -eq 0 ]]; then log "Not on their planned node (GUEST_NODE). To move them back:"; away=1; fi
    if in_ha "$s"; then echo "  ha-manager migrate ${s} ${GUEST_NODE[$id]}"
    elif [[ "$s" == vm:* ]]; then echo "  ssh root@${where} qm migrate ${id} ${GUEST_NODE[$id]} --online"
    else echo "  ssh root@${where} pct migrate ${id} ${GUEST_NODE[$id]} --restart"; fi
done
log "Done. Failover drill: RUNBOOK Phase 10."

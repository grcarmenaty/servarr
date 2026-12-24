#!/usr/bin/env bash
# One-shot cluster health overview. Run on any node, any time.
#
#   bash 99-health-check.sh

source "$(dirname "$0")/lib.sh"
require_root
require_pve

section() { echo; echo -e "\e[1;36m── $* ──────────────────────────────\e[0m"; }

FAIL=0

section "Node: $(hostname) — $(pveversion)"

section "Time sync"
TRACK="$(chronyc tracking 2>/dev/null || true)"
grep -E 'System time|Leap status' <<<"$TRACK" || true
if ! grep -q 'Leap status.*Normal' <<<"$TRACK"; then warn "clock not synchronised"; FAIL=1; fi

section "Proxmox cluster quorum"
PVECM="$(pvecm status 2>/dev/null || true)"
grep -E '^(Nodes|Quorate):' <<<"$PVECM" || true
if ! grep -q '^Quorate:.*Yes' <<<"$PVECM"; then warn "cluster NOT quorate (or not created)"; FAIL=1; fi

section "Node reachability"
for i in "${!NODE_NAMES[@]}"; do
    if ping -c1 -W2 "${NODE_IPS[$i]}" >/dev/null 2>&1; then
        echo "  ${NODE_NAMES[$i]} LAN  (${NODE_IPS[$i]})  OK"
    else
        echo "  ${NODE_NAMES[$i]} LAN  (${NODE_IPS[$i]})  UNREACHABLE"; FAIL=1
    fi
    if [[ "${#CEPH_IPS[@]}" -gt "$i" ]]; then
        if ping -c1 -W2 "${CEPH_IPS[$i]}" >/dev/null 2>&1; then
            echo "  ${NODE_NAMES[$i]} mesh (${CEPH_IPS[$i]})  OK"
        else
            echo "  ${NODE_NAMES[$i]} mesh (${CEPH_IPS[$i]})  UNREACHABLE"; FAIL=1
        fi
    fi
done

# Without enough monitors every ceph command hangs for five minutes.
if [[ -f /etc/pve/ceph.conf ]] && ! timeout -k 5 20 ceph -s >/dev/null 2>&1; then
    section "Ceph status"
    warn "Ceph does not answer: no monitor quorum, or this node cannot reach the mesh (docs/07)"; FAIL=1
elif [[ -f /etc/pve/ceph.conf ]]; then
    section "Ceph status"
    ceph -s || FAIL=1
    grep -q HEALTH_OK <<<"$(ceph health 2>/dev/null)" || { warn "Ceph not HEALTH_OK — see 'ceph health detail'"; FAIL=1; }

    section "Ceph capacity"
    ceph df | sed -n '1,8p' || FAIL=1
    # Above this, one dead disk no longer fits on the others of its host (docs/05).
    read -r _ LIMIT < <(ceph_capacity)
    # With separate SSD and HDD pools the fuller of the two counts.
    SPLIT=""; if [[ "$MEDIA_POOL" != "$VM_POOL" ]]; then SPLIT=1; fi
    USED="$(ceph df -f json 2>/dev/null | python3 -c '
import json, sys
d = json.load(sys.stdin)
all = [d["stats"]] + (list(d.get("stats_by_class", {}).values()) if sys.argv[1] else [])
print(max(round(100 * s["total_used_raw_bytes"] / (s["total_bytes"] or 1)) for s in all))' "$SPLIT" 2>/dev/null || true)"
    echo "  raw used: ${USED:-?}% (limit ${LIMIT}%)"
    if [[ -z "$USED" ]]; then warn "cannot read the Ceph usage"; FAIL=1
    elif (( USED > LIMIT )); then warn "over ${LIMIT}% raw: free space or add disks before one fails (docs/05)"; FAIL=1; fi

    section "OSD tree"
    ceph osd tree || FAIL=1
    if [[ "${OSD_ENCRYPT:-no}" == yes ]]; then
        PLAIN="$(ceph-volume lvm list --format json 2>/dev/null | python3 -c '
import json, sys
print(" ".join(i for i, lvs in json.load(sys.stdin).items()
               if any(l["type"] == "block" and l["tags"].get("ceph.encrypted") != "1" for l in lvs)))' 2>/dev/null || true)"
        if [[ -n "$PLAIN" ]]; then warn "OSD ${PLAIN} on this node is NOT encrypted (docs/07, replacing a disk)"; FAIL=1; fi
    fi
else
    section "Ceph"
    echo "  not configured on this node yet"
fi

section "Local resources"
free -h | sed -n '1,2p'
df -h / | sed -n '1,2p'
ROOT_USED="$(df --output=pcent / | tail -n1 | tr -dc 0-9)"
if (( ROOT_USED >= 90 )); then warn "root disk ${ROOT_USED}% full"; FAIL=1; fi

echo
if [[ $FAIL -eq 0 ]]; then
    log "All checks passed."
else
    warn "One or more checks failed — see above."
    exit 1
fi

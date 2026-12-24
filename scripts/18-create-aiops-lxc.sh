#!/usr/bin/env bash
# The maintenance agent (docs/17): a small LXC that watches the cluster, sends
# alerts, and asks the local AI for a daily report. Run on every node: it only
# acts on the planned one. Re-run it there to update the program or its config.
#
#   bash 18-create-aiops-lxc.sh                     # phase 1: read-only
#   bash 18-create-aiops-lxc.sh --enable-actions    # phase 2: lets YOU run an
#                                                   # approved action through it
#   bash 18-create-aiops-lxc.sh --disable-actions   # back to phase 1
#
# Needs the core LXCs (11). Without the AI server it still alerts and reports.

source "$(dirname "$0")/lib.sh"
require_root
require_pve
MODE="${1:-}"
[[ $# -le 1 && "$MODE" =~ ^(|--enable-actions|--disable-actions)$ ]] || die "usage: $0 [--enable-actions|--disable-actions]"

ID="$AIOPS_LXC_ID"
# A container whose set-up failed can simply continue.
if [[ "$(guest_node "$ID")" == "$(hostname)" ]]; then
    log "The container exists: updating its program and settings"
elif should_create "$ID" aiops; then
    require_ceph_pool "$VM_POOL"
    tmpl="$(lxc_template)"; keys="$(guest_keyfile)"
    pct create "$ID" "$tmpl" --hostname aiops --unprivileged 1 --features nesting=1 --ostype debian \
        --cores 1 --memory "$AIOPS_MEM" --swap 0 --rootfs "${VM_POOL}:8" \
        --net0 "name=eth0,bridge=vmbr0,ip=${AIOPS_IP}/${LAN_CIDR#*/},gw=${LAN_GATEWAY}" \
        --nameserver "$LAN_DNS" --searchdomain "$DOMAIN" --ssh-public-keys "$keys" \
        --timezone "$TIMEZONE" --onboot 1 --tags provisioning
    rm -f "$keys"
else
    exit 0
fi
lxc_start_wait "$ID"

work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
umask 077
in_ct() { pct exec "$ID" -- "$@"; }
put() { pct push "$ID" "$1" "$2" --perms "${3:-600}"; }

# ── program and config ───────────────────────────────────────────────────
b="$BACKUP_STORAGE"
services="adguard = ${CORE_LXC_IDS[0]} http://${CORE_LXC_IPS[0]}/
caddy = ${CORE_LXC_IDS[1]} http://${CORE_LXC_IPS[1]}/
kuma = ${CORE_LXC_IDS[3]} http://${CORE_LXC_IPS[3]}:3001/
adguard2 = ${CORE_LXC_IDS[4]} http://${CORE_LXC_IPS[4]}/
ntfy = ${CORE_LXC_IDS[5]} http://${CORE_LXC_IPS[5]}/v1/health
forgejo = ${CORE_LXC_IDS[6]} http://${CORE_LXC_IPS[6]}:3000/
nextcloud1 = ${CLOUD_APP_VMIDS[0]} http://${CLOUD_APP_IPS[0]}:8080/status.php
nextcloud2 = ${CLOUD_APP_VMIDS[1]} http://${CLOUD_APP_IPS[1]}:8080/status.php
jellyfin = ${SERVARR_VMID} http://${SERVARR_IP}:8096/health"
for id in "$AI_VMID" "$AI_LXC_ID"; do    # through the router, so a card or the CPU model must answer
    if [[ -n "$(guest_conf "$id")" ]]; then services+=$'\n'"ai = ${id} http://${AI_IP}:8080/health"; fi
done
for i in "${!GPU_VMIDS[@]}"; do          # only the workers that exist by now
    if [[ -n "$(guest_conf "${GPU_VMIDS[$i]}")" ]]; then
        services+=$'\n'"${GPU_NAMES[$i]} = ${GPU_VMIDS[$i]} http://${GPU_IPS[$i]}:8080/health"
    fi
done
python3 - "$work/aiops.conf" "${REPO_DIR}/aiops/aiops.conf.example" \
    "@NODE_IPS@=${NODE_IPS[*]}" "@AI_IP@=${AI_IP}" "@NTFY_IP@=${CORE_LXC_IPS[5]}" "@BACKUP_STORAGE@=${b}" \
    "@SERVICES@=${services}" "@ALLOWED_GUESTS@=${AIOPS_ALLOWED_GUESTS}" \
    "@AIOPS_IGNORE_GUESTS@=${AIOPS_IGNORE_GUESTS}" "@AIOPS_HEARTBEAT_URL@=${AIOPS_HEARTBEAT_URL}" <<'PY'
import sys
out, template, *pairs = sys.argv[1:]
text = open(template).read()
for pair in pairs:
    key, value = pair.split("=", 1)
    text = text.replace(key, value)
open(out, "w").write(text)
PY
put "${REPO_DIR}/aiops/aiops.py" /root/aiops.py 755
put "$work/aiops.conf" /root/aiops.conf 644
put /etc/pve/pve-root-ca.pem /root/pve-root-ca.pem 644
put "${SCRIPT_DIR}/core/provision-aiops.sh" /root/provision.sh 755
in_ct bash /root/provision.sh

# ── accounts: read-only for the daily job ────────────────────────────────
pve_user() { # pve_user <user> <comment>
    if ! pveum user list --output-format json | grep -q "\"$1\""; then pveum user add "$1" --comment "$2"; fi
}
new_token() { # new_token <user> <name> <file>: a fresh secret, the old one stops working
    pveum user token remove "$1" "$2" >/dev/null 2>&1 || true
    pveum user token add "$1" "$2" --privsep 1 --output-format json \
        | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["full-tokenid"] + "=" + d["value"])' > "$3"
    [[ -s "$3" ]] || die "could not create the API token $1!$2"
}
pve_user aiops@pve "Maintenance agent, read-only (docs/17)"
# A container restored into a new cluster has a token file that Proxmox does not know.
if ! in_ct test -s /etc/aiops/collector.token \
    || ! grep -q '"collector"' <<<"$(pveum user token list aiops@pve --output-format json)"; then
    new_token aiops@pve collector "$work/collector"
    put "$work/collector" /etc/aiops/collector.token
fi
in_ct chown aiops:aiops /etc/aiops/collector.token
# A token with privilege separation gets the overlap of both, so both need it.
pveum acl modify / --users aiops@pve --roles PVEAuditor
pveum acl modify / --tokens 'aiops@pve!collector' --roles PVEAuditor

# ── credentials of the other services, fetched where they were created ───
ntfy_id="${CORE_LXC_IDS[5]}"; ntfy_node="$(guest_node "$ntfy_id")"
if [[ -n "$ntfy_node" ]] && node_ssh "$ntfy_node" "pct exec $ntfy_id -- cat /root/aiops.token" > "$work/ntfy" 2>/dev/null && [[ -s "$work/ntfy" ]]; then
    put "$work/ntfy" /etc/aiops/ntfy.token; in_ct chown aiops:aiops /etc/aiops/ntfy.token
else
    warn "no ntfy token: run 11-create-core-lxcs.sh for ntfy, then this script again. Until then nothing reaches your phone"
fi
ai_env '^LLAMA_KEY_AIOPS=' | cut -d= -f2 > "$work/model"
if [[ -s "$work/model" ]]; then
    put "$work/model" /etc/aiops/model.key; in_ct chown aiops:aiops /etc/aiops/model.key
else
    warn "no key from the AI server: reports go out without analysis. Deploy the AI server, then run this script again"
fi

# ── phase 2: a second account that only root in the container can use ────
if [[ "$MODE" == --enable-actions ]]; then
    warn "This lets a person start, restart or back up guests ${AIOPS_ALLOWED_GUESTS} with 'aiops approve'."
    warn "The key it stores in LXC ${ID} could also delete or restore the backups of those guests (docs/17)."
    confirm "Enable approved actions?" || die "not enabled"
    # Deleting the user also drops its token and all its rights, so a guest taken
    # off the list really loses them.
    pveum user delete aiops-exec@pve 2>/dev/null || true
    pve_user aiops-exec@pve "Maintenance agent, approved actions only (docs/17)"
    role() { pveum role add "$1" --privs "$2" 2>/dev/null || pveum role modify "$1" --privs "$2"; }
    role AiopsGuest "VM.Audit VM.PowerMgmt VM.Backup"
    # Proxmox has no "may only create": these two together also allow deleting
    # and restoring the backups of the listed guests (docs/17).
    role AiopsBackup "Datastore.AllocateSpace"
    new_token aiops-exec@pve approve "$work/exec"
    paths=(); for g in $AIOPS_ALLOWED_GUESTS; do paths+=("/vms/$g AiopsGuest"); done
    if [[ -n "$BACKUP_STORAGE" ]]; then paths+=("/storage/$BACKUP_STORAGE AiopsBackup"); fi
    for p in "${paths[@]}"; do
        pveum acl modify "${p% *}" --users aiops-exec@pve --roles "${p#* }"
        pveum acl modify "${p% *}" --tokens 'aiops-exec@pve!approve' --roles "${p#* }"
    done
    put "$work/exec" /etc/aiops/executor.token      # stays root:root 600
elif [[ "$MODE" == --disable-actions ]]; then
    in_ct rm -f /etc/aiops/executor.token
    pveum user delete aiops-exec@pve 2>/dev/null || true      # also deletes its token and ACLs
    log "Approved actions are off"
fi

in_ct systemctl enable --now aiops-alerts.timer aiops-report.timer
if grep -q '^tags:.*provisioning' <<<"$(pct config "$ID")"; then pct set "$ID" --delete tags; fi
log "Self-test (each line should say ok):"
in_ct runuser -u aiops -- aiops check || warn "something above is not ready yet; the read-only alerts run anyway"
log "First report now:  pct exec $ID -- systemctl start aiops-report"

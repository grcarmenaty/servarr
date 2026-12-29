#!/usr/bin/env bash
# The maintenance agent (docs/17): a small LXC that watches the cluster, sends
# alerts, and asks the local AI for a daily report. Run on every node: it only
# acts on the planned one. Re-run it there to update the program or its config.
#
#   bash 18-create-aiops-lxc.sh                     # watches and records only
#   bash 18-create-aiops-lxc.sh --enable-actions    # YOU can run an action
#                                                   # with "aiops approve"
#   bash 18-create-aiops-lxc.sh --stage 1           # rules may act by themselves
#   bash 18-create-aiops-lxc.sh --stage 2           # and proven model decisions
#   bash 18-create-aiops-lxc.sh --stage 0           # back to recording
#   bash 18-create-aiops-lxc.sh --disable-actions   # stage 0, and nobody can act
#
# Needs the core LXCs (11). Without the AI server it still alerts and reports.

source "$(dirname "$0")/lib.sh"
require_root
require_pve
MODE="$*"
[[ "$MODE" =~ ^(|--enable-actions|--disable-actions|--stage\ [012])$ ]] \
    || die "usage: $0 [--enable-actions | --disable-actions | --stage 0|1|2]"

ID="$AIOPS_LXC_ID"
in_ct() { pct exec "$ID" -- "$@"; }
if [[ -n "$MODE" ]]; then
    where="$(guest_node "$ID")"
    [[ -n "$where" ]] || die "LXC ${ID} does not exist yet: run this script without an option first"
    [[ "$where" == "$(hostname)" ]] || die "nothing was changed: LXC ${ID} runs on ${where} now. Run this there: ssh ${where} bash ${SCRIPT_DIR}/18-create-aiops-lxc.sh ${MODE}"
fi
# Taking rights away comes first and needs nothing: no internet, no update, no questions.
if [[ "$MODE" == --disable-actions ]]; then
    if grep -q '"aiops-exec@pve"' <<<"$(pveum user list --output-format json)"; then
        pveum user delete aiops-exec@pve || die "could not delete the account aiops-exec@pve. Stop the agent instead: pct stop ${ID}"
    fi      # its token and its rights go with it
    in_ct rm -f /etc/aiops/executor.token /etc/aiops/stage /etc/aiops/granted || warn "LXC ${ID} is not running, so its files stay. Its key no longer works"
    log "Actions are off: the account that could act is deleted"; exit 0
elif [[ "$MODE" == "--stage 0" ]]; then
    in_ct rm -f /etc/aiops/stage || die "LXC ${ID} does not answer. Use --disable-actions, or: pct stop ${ID}"
    if in_ct test -s /etc/aiops/executor.token; then in_ct chown root:root /etc/aiops/executor.token; in_ct chmod 600 /etc/aiops/executor.token; fi
    log "Stage 0: it only records. 'aiops approve' still works for you"; exit 0
fi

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
# Who is who, for the security guard (docs/21).
machines=""
who() { machines+="$1 = $2 $3 $4"$'\n'; }
for i in "${!NODE_NAMES[@]}"; do who "${NODE_NAMES[$i]}" 0 "${NODE_IPS[$i]}${CEPH_IPS[$i]:+,${CEPH_IPS[$i]}}" "Proxmox node, runs the guests and Ceph"; done
declare -A does=([adguard]="DNS server for the house" [adguard2]="second DNS server" [caddy]="reverse proxy for all web pages"
    [wireguard]="VPN, the only thing reachable from the internet" [kuma]="monitoring" [ntfy]="push messages" [forgejo]="git server")
for i in "${!CORE_LXC_NAMES[@]}"; do who "${CORE_LXC_NAMES[$i]}" "${CORE_LXC_IDS[$i]}" "${CORE_LXC_IPS[$i]}" "${does[${CORE_LXC_NAMES[$i]}]:-core service}"; done
for i in "${!CLOUD_APP_VMIDS[@]}"; do who "${CLOUD_APP_NAMES[$i]}" "${CLOUD_APP_VMIDS[$i]}" "${CLOUD_APP_IPS[$i]}" "Nextcloud server"; done
who aiops "$ID" "$AIOPS_IP" "this maintenance agent"
who "$SERVARR_NAME" "$SERVARR_VMID" "$SERVARR_IP" "media apps and torrent client in Docker"
who "$CLOUDDATA_NAME" "$CLOUDDATA_VMID" "$CLOUDDATA_IP" "databases and office apps in Docker"
who "$PHOTOS_NAME" "$PHOTOS_VMID" "$PHOTOS_IP" "photo library"
who "$WAZUH_NAME" "$WAZUH_VMID" "$WAZUH_IP" "security monitoring"
ai_id="$AI_VMID"; if [[ -n "$(guest_conf "$AI_LXC_ID")" ]]; then ai_id="$AI_LXC_ID"; fi     # VM or container
who "$AI_NAME" "$ai_id" "$AI_IP" "AI models and chat page"
for i in "${!GPU_VMIDS[@]}"; do who "${GPU_NAMES[$i]}" "${GPU_VMIDS[$i]}" "${GPU_IPS[$i]}" "AI model on a graphics card"; done
who nas -1 "$NAS_IP" "NAS with media and backups"
# The AI server is one entry in the list, whichever kind it is.
unplug=" ${AIOPS_ISOLATE_GUESTS:-} "; unplug="$(xargs <<<"${unplug/ $AI_VMID / $ai_id }")"
feed=""; if [[ -n "$(guest_conf "$WAZUH_VMID")" ]]; then feed="http://${WAZUH_IP}:8083/alerts"; fi
reminders=""
while IFS='=' read -r what day; do
    what="$(xargs <<<"$what")"; day="$(xargs <<<"${day:-}")"
    [[ -n "$what" ]] || continue
    [[ "$day" =~ ^20[0-9]{2}-[0-9]{2}-[0-9]{2}$ && "$what" =~ ^[A-Za-z0-9\ ._-]+$ ]] \
        || die "AIOPS_REMINDERS: '$what = $day' is not like 'Proton VPN key = 2027-11-30'"
    reminders+="${what} = ${day}"$'\n'
done < <(tr ';' '\n' <<<"${AIOPS_REMINDERS:-}")
python3 - "$work/aiops.conf" "${REPO_DIR}/aiops/aiops.conf.example" \
    "@NODE_IPS@=${NODE_IPS[*]}" "@AI_IP@=${AI_IP}" "@NTFY_IP@=${CORE_LXC_IPS[5]}" "@BACKUP_STORAGE@=${b}" \
    "@SERVICES@=${services}" "@ALLOWED_GUESTS@=${AIOPS_ALLOWED_GUESTS}" \
    "@AIOPS_IGNORE_GUESTS@=${AIOPS_IGNORE_GUESTS}" "@AIOPS_HEARTBEAT_URL@=${AIOPS_HEARTBEAT_URL}" \
    "@REMINDERS@=${reminders}" "@DOMAIN@=${DOMAIN}" \
    "@FEED_URL@=${feed}" "@LAN_CIDR@=${LAN_CIDR}" "@VPN_IP@=${CORE_LXC_IPS[2]}" "@ADMIN_IPS@=${AIOPS_ADMIN_IPS:-}" \
    "@ISOLATE_GUESTS@=${unplug}" "@MACHINES@=${machines}" <<'PY'
import sys
out, template, *pairs = sys.argv[1:]
text = open(template).read()
for pair in pairs:
    key, value = pair.split("=", 1)
    text = text.replace(key, value)
open(out, "w").write(text)
PY
for f in aiops.py decide.py guard.py senior.py cases.json; do put "${REPO_DIR}/aiops/$f" "/root/$f"; done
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
share() { in_ct chown root:aiops-read "$1"; in_ct chmod 640 "$1"; }    # both users of the agent
share /etc/aiops/collector.token
# A token with privilege separation gets the overlap of both, so both need it.
pveum acl modify / --users aiops@pve --roles PVEAuditor
pveum acl modify / --tokens 'aiops@pve!collector' --roles PVEAuditor

# ── credentials of the other services, fetched where they were created ───
ntfy_id="${CORE_LXC_IDS[5]}"; ntfy_node="$(guest_node "$ntfy_id")"
if [[ -n "$ntfy_node" ]] && node_ssh "$ntfy_node" "pct exec $ntfy_id -- cat /root/aiops.token" > "$work/ntfy" 2>/dev/null && [[ -s "$work/ntfy" ]]; then
    put "$work/ntfy" /etc/aiops/ntfy.token; in_ct chown aiops:aiops /etc/aiops/ntfy.token
else
    warn "no ntfy token: run '11-create-core-lxcs.sh ntfy' on its node, then this script again. Until then nothing reaches your phone"
fi
for name in aiops-exec button; do       # messages with buttons, and the answers to them
    file="/etc/aiops/ntfy-${name#aiops-}.token"
    if [[ -n "$ntfy_node" ]] && node_ssh "$ntfy_node" "pct exec $ntfy_id -- cat /root/$name.token" > "$work/$name" 2>/dev/null && [[ -s "$work/$name" ]]; then
        put "$work/$name" "$file"; in_ct chown aiops-exec:aiops-exec "$file"
    else
        warn "no ntfy token for '$name', so no buttons and NO SECURITY ALARMS on the phone. Run '11-create-core-lxcs.sh ntfy' on ${ntfy_node:-its node}, then this script again"
    fi
done
ai_env '^LLAMA_KEY_AIOPS=' | cut -d= -f2 > "$work/model"
if [[ -s "$work/model" ]]; then
    put "$work/model" /etc/aiops/model.key; share /etc/aiops/model.key     # the report and the second level
    ai_env '^DECIDER_KEY=' | cut -d= -f2 > "$work/decider"
    if [[ -s "$work/decider" ]]; then put "$work/decider" /etc/aiops/decider.key; share /etc/aiops/decider.key
    else warn "the AI server has no decision model yet: deploy it again (deploy-guest.sh ai), then run this script again"; fi
else
    warn "no key from the AI server: reports go out without analysis. Deploy the AI server, then run this script again"
fi

if [[ -n "$feed" ]]; then
    if ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR \
        -o UserKnownHostsFile=/root/.ssh/known_hosts_guests "$CLOUD_USER@$WAZUH_IP" "sudo cat wazuh/feed.key" > "$work/feed" && [[ -s "$work/feed" ]]; then
        put "$work/feed" /etc/aiops/feed.key; in_ct chown aiops-exec:aiops-exec /etc/aiops/feed.key
    else
        warn "no key for the security alerts: run 'deploy-guest.sh wazuh', then this script again (docs/21)"
    fi
fi

# Before the questions below: whatever you answer, watching goes on.
in_ct systemctl enable --now aiops-alerts.timer aiops-report.timer aiops-decide.timer aiops-guard.timer aiops-exam.timer
in_ct systemctl enable aiops-listen.service aiops-senior.service
in_ct systemctl restart aiops-listen.service aiops-senior.service
if grep -q '^tags:.*provisioning' <<<"$(pct config "$ID")"; then pct set "$ID" --delete tags; fi

# ── acting: a second account with rights on the listed guests only ───────
ask_actions() {
    warn "This lets 'aiops approve' start, restart or back up guests ${AIOPS_ALLOWED_GUESTS},"
    warn "and 'aiops isolate' unplug the network of guests ${unplug:-(none)} (docs/21)."
    warn "The key it stores in LXC ${ID} could also delete or restore the backups of those guests (docs/17)."
    confirm "Enable approved actions?"
}
grant() {
    # Deleting the user also drops its token and all its rights, so a guest taken
    # off the list really loses them.
    pveum user delete aiops-exec@pve 2>/dev/null || true
    pve_user aiops-exec@pve "Maintenance agent, actions (docs/17)"
    role() { pveum role add "$1" --privs "$2" 2>/dev/null || pveum role modify "$1" --privs "$2"; }
    role AiopsGuest "VM.Audit VM.PowerMgmt VM.Backup"
    role AiopsNetwork "VM.Audit VM.Config.Network"
    role AiopsBridge "SDN.Use"
    # Proxmox has no "may only create": these two together also allow deleting
    # and restoring the backups of the listed guests (docs/17).
    role AiopsBackup "Datastore.AllocateSpace"
    new_token aiops-exec@pve approve "$work/exec"
    local paths=() g p
    for g in $AIOPS_ALLOWED_GUESTS; do paths+=("/vms/$g AiopsGuest"); done
    for g in $unplug; do paths+=("/vms/$g AiopsNetwork"); done
    # Proxmox asks for this too when a network device changes, on the bridge it is plugged into.
    if [[ -n "$unplug" ]]; then paths+=("/sdn/zones/localnetwork/vmbr0 AiopsBridge"); fi
    if [[ -n "$BACKUP_STORAGE" ]]; then paths+=("/storage/$BACKUP_STORAGE AiopsBackup"); fi
    for p in "${paths[@]}"; do
        pveum acl modify "${p% *}" --users aiops-exec@pve --roles "${p#* }"
        pveum acl modify "${p% *}" --tokens 'aiops-exec@pve!approve' --roles "${p#* }"
    done
    put "$work/exec" /etc/aiops/executor.token
    echo "$granted" > "$work/granted"; put "$work/granted" /etc/aiops/granted
}
granted="$AIOPS_ALLOWED_GUESTS | $BACKUP_STORAGE | ${unplug:+vmbr0 }${unplug}"
STAGE="$(in_ct cat /etc/aiops/stage 2>/dev/null || true)"; [[ "$STAGE" =~ ^[12]$ ]] || STAGE=0
case "$MODE" in
    --enable-actions) ask_actions || die "not enabled"; grant ;;
    "--stage "[12])
        want="${MODE#* }"
        if (( want > STAGE )); then
            # Counts the days, the tries by hand and your verdicts. It has no override here.
            in_ct aiops ready "$want" || die "stage ${want} stays off until the points above are done (docs/17)"
            if [[ "$want" == 1 ]]; then warn "From now on it starts and restarts guests ${AIOPS_ALLOWED_GUESTS} without asking, at most once a day each."
            else warn "From now on it also repeats failed backups and raises alarms when the decision model says so."; fi
            confirm "Switch to stage ${want}?" || die "still at stage ${STAGE}"
        fi
        in_ct test -s /etc/aiops/executor.token || { ask_actions || die "still at stage ${STAGE}"; grant; }
        STAGE="$want"; echo "$want" > "$work/stage"; put "$work/stage" /etc/aiops/stage 644 ;;
esac
# The rights in Proxmox have to follow the list in cluster.env, and a container that was
# restored into a new cluster has a key that Proxmox does not know.
if [[ "$MODE" != --enable-actions ]] && in_ct test -s /etc/aiops/executor.token; then
    if [[ "$(in_ct cat /etc/aiops/granted 2>/dev/null || true)" != "$granted" ]] \
        || ! grep -q '"approve"' <<<"$(pveum user token list aiops-exec@pve --output-format json 2>/dev/null || true)"; then
        warn "The rights in Proxmox do not match the lists of guests or BACKUP_STORAGE in cluster.env, or the key is from an earlier installation"
        if ask_actions; then grant; else warn "Rights not renewed: Proxmox may refuse what the agent tries"; fi
    fi
fi
# Only at stage 1 and 2 can a program read the key by itself. Before, only root.
if in_ct test -s /etc/aiops/executor.token; then
    if (( STAGE > 0 )); then in_ct chown root:aiops-exec /etc/aiops/executor.token; in_ct chmod 640 /etc/aiops/executor.token
    else in_ct chown root:root /etc/aiops/executor.token; in_ct chmod 600 /etc/aiops/executor.token; fi
fi

log "Self-test (each line should say ok):"
in_ct runuser -u aiops -- aiops check || warn "something above is not ready yet; the read-only alerts run anyway"
in_ct runuser -u aiops-exec -- aiops check || warn "decisions and buttons are not ready yet; alerts and reports do not need them"
log "Stage ${STAGE}. What it decided, and what is missing for the next stage:  pct exec $ID -- aiops status"
log "First report now:  pct exec $ID -- systemctl start aiops-report"

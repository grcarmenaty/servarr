#!/usr/bin/env bash
# Copy a stack into its VM, run its bootstrap and start it. Run on any node
# after the matching create script. Safe to re-run: that is also how you push
# a changed compose file or cluster.env value.
#
#   bash deploy-guest.sh servarr | cloud-data | cloud1 | cloud2 | photos | wazuh | ai
#                        gpu1 | gpu2 | gpu3   (27-add-p40.sh does this for you)
#
# Order: cloud-data → cloud1 → cloud2, and ai → gpu1..3. The rest are independent.

source "$(dirname "$0")/lib.sh"
require_root
require_pve

TARGET="${1:-}"
case "$TARGET" in
    servarr)    SRC=servarr;    DEST=servarr;    HOST="$SERVARR_USER@$SERVARR_IP" ;;
    cloud-data) SRC=cloud/data; DEST=cloud-data; HOST="$CLOUD_USER@$CLOUDDATA_IP" ;;
    cloud1)     SRC=cloud/app;  DEST=cloud-app;  HOST="$CLOUD_USER@${CLOUD_APP_IPS[0]}" ;;
    cloud2)     SRC=cloud/app;  DEST=cloud-app;  HOST="$CLOUD_USER@${CLOUD_APP_IPS[1]}" ;;
    photos)     SRC=photos;     DEST=photos;     HOST="$CLOUD_USER@$PHOTOS_IP" ;;
    wazuh)      SRC=wazuh;      DEST=wazuh;      HOST="$CLOUD_USER@$WAZUH_IP" ;;
    ai)         SRC=ai;         DEST=ai;         HOST="$CLOUD_USER@$AI_IP" ;;
    *)  # a GPU worker?
        for i in "${!GPU_NAMES[@]}"; do
            if [[ "$TARGET" == "${GPU_NAMES[$i]}" ]]; then
                SRC=ai; DEST=ai; HOST="$CLOUD_USER@${GPU_IPS[$i]}"; GPU_MODEL="${GPU_MODELS[$i]}"
            fi
        done
        [[ -n "${GPU_MODEL:-}" ]] || die "usage: $0 servarr|cloud-data|cloud1|cloud2|photos|wazuh|ai|${GPU_NAMES[*]}" ;;
esac
[[ -d "${REPO_DIR}/${SRC}" ]] || die "${REPO_DIR}/${SRC} not found — copy the whole repo to this node, not only scripts/"

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new
          -o UserKnownHostsFile=/root/.ssh/known_hosts_guests)
guest() { ssh "${SSH_OPTS[@]}" "$HOST" "$@"; }

wait_ssh() {
    local err=""
    log "Waiting for ${HOST}"
    for _ in $(seq 60); do
        if err="$(guest true 2>&1)"; then return; fi
        # This one never passes by itself. Each node remembers the key of the VM it saw first.
        if [[ "$err" == *"IDENTIFICATION HAS CHANGED"* ]]; then
            die "${HOST#*@} has another SSH host key than before. If you made this VM new, forget the old one and try again: ssh-keygen -R ${HOST#*@} -f /root/.ssh/known_hosts_guests"
        fi
        sleep 5
    done
    die "cannot log in to ${HOST}: ${err}. With 'Permission denied', the VM does not know the key of this node: try another node, or add it (RUNBOOK Phase 11)"
}

# Values from cluster.env that the stacks need. KEY=VALUE, no spaces in values.
site_env() {
    cat <<EOF
DOMAIN=${DOMAIN}
TIMEZONE=${TIMEZONE}
LAN_CIDR=${LAN_CIDR}
CADDY_IP=${CORE_LXC_IPS[1]}
SERVARR_IP=${SERVARR_IP}
MEDIA_ON=${MEDIA_ON}
NAS_MEDIA=${NAS_IP}:/${NAS_POOL}/media
CLOUDDATA_IP=${CLOUDDATA_IP}
CLOUD1_IP=${CLOUD_APP_IPS[0]}
CLOUD2_IP=${CLOUD_APP_IPS[1]}
AI_IP=${AI_IP}
GPU1_IP=${GPU_IPS[0]}
GPU2_IP=${GPU_IPS[1]}
GPU3_IP=${GPU_IPS[2]}
GPU_MODEL=${GPU_MODEL:-}
AI_CPU_MODEL=${AI_CPU_MODEL}
AIOPS_IP=${AIOPS_IP}
WAZUH_VERSION=${WAZUH_VERSION}
GUEST_NAME=${TARGET}
EOF
}

# The Nextcloud servers share credentials: take them from where they were made.
shared_secrets() {
    local from="$CLOUD_USER@$CLOUDDATA_IP" out
    out="$(ssh "${SSH_OPTS[@]}" "$from" "grep -E '^(POSTGRES|REDIS|NEXTCLOUD_ADMIN)_PASSWORD=' cloud-data/.env")" \
        || die "cannot read the shared passwords from cloud-data — deploy cloud-data first"
    [[ "$(wc -l <<<"$out")" -eq 3 ]] || die "cloud-data/.env lacks a shared password — re-run: $0 cloud-data"
    echo "$out"
}

SHARED=""
case "$TARGET" in cloud1|cloud2) SHARED="$(shared_secrets)" ;; esac
if [[ -n "${GPU_MODEL:-}" ]]; then      # a worker accepts the same API keys as the front
    SHARED="$(ai_env '^LLAMA_KEY_[A-Z]+=')"
    [[ "$SHARED" == *LLAMA_KEY_ROUTER=* ]] || die "cannot read the API keys from the AI server — run: $0 ai"
fi
if [[ "$TARGET" == cloud2 ]]; then
    curl -fsS -m 10 "http://${CLOUD_APP_IPS[0]}:8080/status.php" | grep -q '"installed":true' \
        || die "cloud1 has not finished installing Nextcloud yet (http://${CLOUD_APP_IPS[0]}:8080) — wait, then retry"
fi

wait_ssh
log "Copying ${SRC}/ to ${HOST}:${DEST}/ (an existing .env there is kept)"
guest "mkdir -p '${DEST}'"
tar -C "${REPO_DIR}/${SRC}" --exclude=.env --exclude=site.env -cf - . | guest "tar -C '${DEST}' -xf -"
guest "cat > '${DEST}/guest-lib.sh'" < "${SCRIPT_DIR}/guest-lib.sh"
{ site_env; if [[ -n "$SHARED" ]]; then echo "$SHARED"; fi; } | guest "umask 077; cat > '${DEST}/site.env'"

for attempt in 1 2 3; do
    log "Running bootstrap.sh in ${TARGET} (pass ${attempt})"
    rc=0; guest "cd '${DEST}' && sudo bash bootstrap.sh" || rc=$?
    [[ $rc -eq 75 ]] || break          # 75 = "reboot me and run me again"
    log "Rebooting ${TARGET}"
    guest "sudo systemctl reboot" || true
    sleep 20
    wait_ssh
done
[[ $rc -eq 0 ]] || die "bootstrap.sh failed in ${TARGET} (exit ${rc}) — fix the message above and re-run this script"

if guest "test -f '${DEST}/docker-compose.yml'"; then
    # A new login, so membership of the docker group applies.
    log "Starting the stack"
    guest "cd '${DEST}' && docker compose up -d --build --remove-orphans"
    guest "cd '${DEST}' && docker compose ps"
fi
log "${TARGET} deployed. First-run steps: see its page in docs/"

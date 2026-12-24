#!/usr/bin/env bash
# Install or update Taiga (project boards) on cloud-data, from its official
# taiga-docker files. Run it on cloud-data after the VM is deployed:
#
#   cd ~/cloud-data && sudo bash setup-taiga.sh
#
# Safe to re-run, for example after changing DOMAIN or a version below.

cd "$(dirname "$0")" || exit 1
source ./guest-lib.sh
[[ $EUID -eq 0 ]] || die "run with sudo"
[[ -f .env ]] && command -v docker >/dev/null || die "deploy cloud-data first (deploy-guest.sh cloud-data)"
DOMAIN="$(env_get DOMAIN)"

DIR=/opt/taiga-docker
DATA=/mnt/clouddata/taiga
FILES_VERSION=6.9.0      # tag of github.com/taigaio/taiga-docker, used on the first run
BACK=6.10.2 FRONT=6.10.3 EVENTS=6.10.0 PROTECTED=6.10.1   # hub.docker.com/u/taigaio

command -v git >/dev/null || apt-get install -y -q git
[[ -d "$DIR/.git" ]] || git clone -q --depth 1 --branch "$FILES_VERSION" https://github.com/taigaio/taiga-docker.git "$DIR"
cd "$DIR" || exit 1

# Upstream's .env, with our values in place of its defaults. SECRET_KEY goes
# last: it marks the secrets as generated.
if [[ "$(env_get SECRET_KEY)" == *taiga-secret-key* ]]; then
    log "Generating secrets"
    chmod 600 .env
    for key in POSTGRES_PASSWORD RABBITMQ_PASS RABBITMQ_ERLANG_COOKIE; do env_set "$key" "$(rand 32)"; done
    env_set EMAIL_USE_TLS False           # no mail server: mails go to the log of taiga-back
    env_set EMAIL_DEFAULT_FROM "taiga@${DOMAIN}"
    env_set ENABLE_TELEMETRY False
    env_set SECRET_KEY "$(rand 48)"
fi
env_set TAIGA_DOMAIN "taiga.${DOMAIN}"

# Upstream uses "latest" images, no restart policy, and volumes on the root disk.
# Its login cookies only work over https: over http the admin page, the only
# place to add users, would answer every login with "403 CSRF".
mkdir -p "$DATA/db" "$DATA/media"
cat > docker-compose.override.yml <<YML
services:
  taiga-back:
    image: "taigaio/taiga-back:${BACK}"
    restart: unless-stopped
    environment: { SESSION_COOKIE_SECURE: "False", CSRF_COOKIE_SECURE: "False" }
  taiga-async: { image: "taigaio/taiga-back:${BACK}", restart: unless-stopped }
  taiga-front: { image: "taigaio/taiga-front:${FRONT}", restart: unless-stopped }
  taiga-events: { image: "taigaio/taiga-events:${EVENTS}", restart: unless-stopped }
  taiga-protected: { image: "taigaio/taiga-protected:${PROTECTED}", restart: unless-stopped }
  taiga-db: { restart: unless-stopped }
  taiga-async-rabbitmq: { restart: unless-stopped }
  taiga-events-rabbitmq: { restart: unless-stopped }
  taiga-gateway: { restart: unless-stopped }
volumes:
  taiga-db-data: { driver_opts: { type: none, o: bind, device: "${DATA}/db" } }
  taiga-media-data: { driver_opts: { type: none, o: bind, device: "${DATA}/media" } }
YML

log "Starting Taiga (the first start takes a few minutes)"
docker compose up -d
# Its nginx keeps the old addresses of containers that were just replaced.
docker compose restart taiga-gateway
log "Taiga: http://taiga.${DOMAIN}"
echo "  First time: create your admin account, about a minute from now:"
echo "    cd ${DIR} && sudo docker compose exec taiga-back python manage.py createsuperuser"

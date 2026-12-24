#!/usr/bin/env bash
# Setup inside the photos VM: Docker, photo-library disk, and Immich's OFFICIAL
# release compose (fetched, not vendored: it pins the exact Postgres and
# machine-learning images that belong to a release). Run by deploy-guest.sh,
# which then starts the stack. Safe to re-run: existing files are kept.
cd "$(dirname "$0")" || exit 1
source ./guest-lib.sh
guest_init
install_docker
setup_data_disk /mnt/photos
mkdir -p /mnt/photos/library

RELEASE=https://github.com/immich-app/immich/releases/latest/download
tmp="$(mktemp -d)"
if [[ ! -f docker-compose.yml ]]; then
    log "Fetching Immich's docker-compose.yml"
    curl -fsSL -o "$tmp/docker-compose.yml" "$RELEASE/docker-compose.yml"
    install -m 644 -o "$LOGIN_USER" -g "$LOGIN_USER" "$tmp/docker-compose.yml" docker-compose.yml
fi
if [[ ! -f .env ]]; then
    # Prepared elsewhere and moved into place last: a .env here is complete.
    curl -fsSL -o "$tmp/.env" "$RELEASE/example.env"
    ( cd "$tmp" || exit 1
      env_set UPLOAD_LOCATION /mnt/photos/library
      env_set DB_PASSWORD "$(rand 32)" )
    install -m 600 -o "$LOGIN_USER" -g "$LOGIN_USER" "$tmp/.env" .env
fi
rm -rf "$tmp"
env_set TZ "$TIMEZONE"
log "Immich is ready to start → http://photos.${DOMAIN} (docs/11-photos.md)"

#!/usr/bin/env bash
# Set up the cloud-data VM (docs/10): data disk, NFS export for the two
# Nextcloud servers, secrets, databases, the daily bank import. Run through
# scripts/deploy-guest.sh cloud-data. Safe to re-run.

cd "$(dirname "$0")" || exit 1
source ./guest-lib.sh
guest_init

DATA=/mnt/clouddata
setup_data_disk "$DATA"

# Without a limit one crash-looping container fills the root disk with logs.
mkdir -p /etc/docker
[[ -f /etc/docker/daemon.json ]] \
    || echo '{ "log-driver": "json-file", "log-opts": { "max-size": "10m", "max-file": "3" } }' > /etc/docker/daemon.json
install_docker

# ── .env ─────────────────────────────────────────────────────────────────
env_init
for key in POSTGRES_SUPERUSER_PASSWORD POSTGRES_PASSWORD REDIS_PASSWORD FIREFLY_DB_PASSWORD \
           PAPERLESS_DB_PASSWORD GUACAMOLE_DB_PASSWORD BOOKSTACK_DB_PASSWORD FIREFLY_APP_KEY \
           AUTO_IMPORT_SECRET MEILI_MASTER_KEY; do
    env_secret "$key" 32
done
for key in PAPERLESS_SECRET_KEY SEARXNG_SECRET KARAKEEP_NEXTAUTH_SECRET HOMEBOX_API_KEY_PEPPER; do
    env_secret "$key" 48
done
for key in NEXTCLOUD_ADMIN_PASSWORD PAPERLESS_ADMIN_PASSWORD ARCHIVEBOX_ADMIN_PASSWORD MATRIX_REGISTRATION_TOKEN; do
    env_secret "$key" 24
done
if [[ "$(env_get BOOKSTACK_APP_KEY)" != base64:* ]]; then
    env_set BOOKSTACK_APP_KEY "base64:$(openssl rand -base64 32)"
fi
CONFIG="$(env_get CONFIG_ROOT)"

# ── Directories ──────────────────────────────────────────────────────────
# Docker creates a missing bind-mount source as root, and an app that does not
# run as root then cannot write to it. The images that are not listed here
# start as root and set the owner themselves.
log "Creating the data directories"
own() { local id="$1"; shift; install -d -o "$id" -g "$id" "$@"; }
own 0 "$CONFIG" "$CONFIG/element"
own 977 "$CONFIG/searxng"
own 33 "$DATA/nextcloud" "$DATA/nextcloud/html" \
    "$CONFIG/firefly" "$CONFIG/firefly/upload" \
    "$CONFIG/firefly-importer" "$CONFIG/firefly-importer/keys" "$CONFIG/firefly-importer/import"
own 33 -m 770 "$DATA/nextcloud/data"    # the mode Nextcloud wants; 755 is the default here
own 1000 "$DATA/paperless" "$DATA/paperless/media" "$DATA/paperless/export" "$DATA/paperless/consume" \
    "$CONFIG/paperless" "$CONFIG/paperless/data"

# ── Config files ─────────────────────────────────────────────────────────
# Yours to edit afterwards, so only created once:
[[ -f "$CONFIG/searxng/settings.yml" ]] || cp searxng-settings.yml "$CONFIG/searxng/settings.yml"
# Follows DOMAIN, so rewritten every time. https, because Element refuses to
# run on a plain http page and an https page cannot call an http server.
cat > "$CONFIG/element/config.json" <<EOF
{
    "default_server_config": {
        "m.homeserver": { "base_url": "https://matrix.${DOMAIN}", "server_name": "matrix.${DOMAIN}" }
    },
    "brand": "Home chat",
    "disable_guests": true,
    "disable_3pid_login": true
}
EOF

# ── NFS export of the Nextcloud directories, to the two servers only ─────
log "Exporting ${DATA}/nextcloud to ${CLOUD1_IP} and ${CLOUD2_IP}"
apt-get install -y -q nfs-kernel-server
mkdir -p /etc/exports.d
# no_root_squash: the Nextcloud image sets file owners as root.
opts="rw,sync,no_subtree_check,no_root_squash"
echo "${DATA}/nextcloud ${CLOUD1_IP}(${opts}) ${CLOUD2_IP}(${opts})" > /etc/exports.d/nextcloud.exports
systemctl enable --now nfs-kernel-server
exportfs -ra

# ── Services of this VM itself ───────────────────────────────────────────
cat > /etc/systemd/system/cloud-db-firewall.service <<EOF
[Unit]
Description=Let only the Nextcloud servers reach Postgres and Valkey
Before=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/bash "${PWD}/db-firewall.sh"

[Install]
WantedBy=docker.service
EOF
cat > /etc/systemd/system/bank-import.service <<EOF
[Unit]
Description=Firefly III bank import (docs/10)
After=docker.service

[Service]
Type=oneshot
User=${LOGIN_USER}
ExecStart=/bin/bash "${PWD}/bank-import.sh"
EOF
cat > /etc/systemd/system/bank-import.timer <<EOF
[Unit]
Description=Daily Firefly III bank import

[Timer]
OnCalendar=*-*-* 06:30:00

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable cloud-db-firewall.service
systemctl restart cloud-db-firewall.service    # restart: the addresses may have changed
systemctl enable --now bank-import.timer

# ── Databases ────────────────────────────────────────────────────────────
# Started here, before the apps: Nextcloud needs only these two, so an app
# image that cannot be downloaded does not take Nextcloud with it.
log "Starting Postgres and Valkey"
docker compose up -d --wait db redis
bash init-dbs.sh
log "cloud-data is ready"

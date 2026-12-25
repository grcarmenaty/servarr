#!/usr/bin/env bash
# Set up a Nextcloud server, cloud1 or cloud2 (docs/10): NFS mount of the
# shared directories, .env. Run through scripts/deploy-guest.sh cloud1 (then
# cloud2), which also brings the passwords from cloud-data. Safe to re-run.

cd "$(dirname "$0")" || exit 1
source ./guest-lib.sh
guest_init

install_docker

# ── NFS mount of the shared Nextcloud directories ────────────────────────
MOUNT=/mnt/nextcloud
# Started without the share, it would install a second, empty Nextcloud.
mount_nfs "${CLOUDDATA_IP}:/mnt/clouddata/nextcloud" "$MOUNT" "cloud-data deployed and running"
[[ -d "$MOUNT/html" && -d "$MOUNT/data" ]] || die "html/ or data/ is missing on the share — deploy cloud-data again"

# ── .env ─────────────────────────────────────────────────────────────────
env_init
# Background jobs run on one server only.
if [[ "$GUEST_NAME" == cloud1 ]]; then env_set COMPOSE_PROFILES cron; else env_set COMPOSE_PROFILES ""; fi
for key in POSTGRES_PASSWORD REDIS_PASSWORD NEXTCLOUD_ADMIN_PASSWORD; do
    [[ -n "$(env_get "$key")" ]] || die "$key did not arrive from cloud-data — deploy cloud-data again"
done
log "${GUEST_NAME} is ready"

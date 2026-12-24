#!/usr/bin/env bash
# Set up a Nextcloud server, cloud1 or cloud2 (docs/10): NFS mount of the
# shared directories, .env. Run through scripts/deploy-guest.sh cloud1 (then
# cloud2), which also brings the passwords from cloud-data. Safe to re-run.

cd "$(dirname "$0")" || exit 1
source ./guest-lib.sh
guest_init

# Without a limit one crash-looping container fills the root disk with logs.
mkdir -p /etc/docker
[[ -f /etc/docker/daemon.json ]] \
    || echo '{ "log-driver": "json-file", "log-opts": { "max-size": "10m", "max-file": "3" } }' > /etc/docker/daemon.json
install_docker

# ── NFS mount of the shared Nextcloud directories ────────────────────────
MOUNT=/mnt/nextcloud
apt-get install -y -q nfs-common
mkdir -p "$MOUNT"
remount=no
# After a power cut this VM boots faster than cloud-data. The mount keeps
# trying for a day, and Docker waits for it: started without the share, it
# would install a second, empty Nextcloud on the root disk.
line="${CLOUDDATA_IP}:/mnt/clouddata/nextcloud ${MOUNT} nfs4 _netdev,noatime,retry=1440,x-systemd.automount,x-systemd.mount-timeout=infinity 0 0"
if ! grep -qxF "$line" /etc/fstab; then
    sed -i "\|[[:space:]]${MOUNT}[[:space:]]|d" /etc/fstab
    echo "$line" >> /etc/fstab
    # Mounted from another address: Docker is using it, so only a reboot helps.
    if grep -q " ${MOUNT} nfs" /proc/mounts; then remount=yes; fi
fi
mkdir -p /etc/systemd/system/docker.service.d
printf '[Unit]\nRequiresMountsFor=%s\n' "$MOUNT" > /etc/systemd/system/docker.service.d/nextcloud-share.conf
systemctl daemon-reload
if [[ $remount == yes ]]; then log "The address of cloud-data changed: reboot"; exit "$REBOOT_NEEDED"; fi
log "Mounting ${CLOUDDATA_IP}:/mnt/clouddata/nextcloud"
# Here a wrong address should fail within a minute, not in a day.
mountpoint -q "$MOUNT" || timeout 60 mount "$MOUNT" \
    || die "cannot mount the NFS share — is cloud-data deployed and running?"
[[ -d "$MOUNT/html" && -d "$MOUNT/data" ]] || die "html/ or data/ is missing on the share — deploy cloud-data again"

# ── .env ─────────────────────────────────────────────────────────────────
env_init
# Background jobs run on one server only.
if [[ "$GUEST_NAME" == cloud1 ]]; then env_set COMPOSE_PROFILES cron; else env_set COMPOSE_PROFILES ""; fi
for key in POSTGRES_PASSWORD REDIS_PASSWORD NEXTCLOUD_ADMIN_PASSWORD; do
    [[ -n "$(env_get "$key")" ]] || die "$key did not arrive from cloud-data — deploy cloud-data again"
done
log "${GUEST_NAME} is ready"

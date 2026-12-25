# shellcheck shell=bash
# Shared helpers for the bootstrap.sh scripts that run INSIDE a guest VM.
# deploy-guest.sh copies this file next to bootstrap.sh, together with
# site.env (the values from cluster.env). Every helper is safe to re-run.

set -euo pipefail
shopt -s inherit_errexit      # without it, set -e is off inside $( )
export DEBIAN_FRONTEND=noninteractive

log()  { echo -e "\e[1;32m==>\e[0m $*"; }
warn() { echo -e "\e[1;33mWARN:\e[0m $*" >&2; }
die()  { echo -e "\e[1;31mERROR:\e[0m $*" >&2; exit 1; }

# bootstrap.sh exits with this when the VM must reboot and bootstrap run again.
readonly REBOOT_NEEDED=75

guest_init() {
    [[ $EUID -eq 0 ]] || die "run with sudo"
    [[ -f site.env ]] || die "site.env is missing — deploy from a node: scripts/deploy-guest.sh"
    # Read as text, not as shell code: a password may contain $, & or spaces.
    local line
    while IFS= read -r line; do
        if [[ "$line" =~ ^[A-Z][A-Z0-9_]*= ]]; then printf -v "${line%%=*}" '%s' "${line#*=}"; fi
    done < site.env
    LOGIN_USER="${SUDO_USER:-}"
    [[ -n "$LOGIN_USER" && "$LOGIN_USER" != root ]] || die "run through sudo from the login user, not as root"
    # First boot runs a package upgrade that holds the apt lock.
    if command -v cloud-init >/dev/null; then cloud-init status --wait >/dev/null || true; fi
    timedatectl set-timezone "$TIMEZONE"
    # The daily updates start soon after a boot and hold the same locks: wait for them.
    echo 'DPkg::Lock::Timeout "900";' > /etc/apt/apt.conf.d/90-wait-for-lock
    systemctl stop apt-daily.service 2>/dev/null || true      # only downloads; apt would not wait for this one
    # Left by a power cut in the middle of an installation. apt refuses to work until it is done.
    if [[ -n "$(ls -A /var/lib/dpkg/updates 2>/dev/null)" ]]; then dpkg --force-confold --configure -a || true; fi
    apt-get update -q
    apt-get install -y -q ca-certificates curl openssl xfsprogs qemu-guest-agent unattended-upgrades
    systemctl start qemu-guest-agent || true
}

install_docker() {
    # Without a limit, one crash-looping container fills the root disk with logs.
    if [[ ! -f /etc/docker/daemon.json ]]; then
        mkdir -p /etc/docker
        echo '{ "log-driver": "json-file", "log-opts": { "max-size": "10m", "max-file": "3" } }' > /etc/docker/daemon.json
    fi
    if ! command -v docker >/dev/null || ! docker compose version >/dev/null 2>&1; then
        log "Installing Docker"
        local os codename
        os="$(. /etc/os-release && echo "$ID")"
        codename="$(. /etc/os-release && echo "$VERSION_CODENAME")"
        install -m 0755 -d /etc/apt/keyrings
        curl -fsSL "https://download.docker.com/linux/${os}/gpg" -o /etc/apt/keyrings/docker.asc
        chmod a+r /etc/apt/keyrings/docker.asc
        echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${os} ${codename} stable" \
            > /etc/apt/sources.list.d/docker.list
        apt-get update -q
        apt-get install -y -q docker-ce docker-ce-cli containerd.io docker-compose-plugin
    fi
    usermod -aG docker "$LOGIN_USER"
}

# setup_data_disk <mountpoint>: format (only if blank) and mount the second disk.
setup_data_disk() {
    local mount="$1" disk="${DATA_DISK:-/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi1}" uuid
    [[ -b "$disk" ]] || die "data disk ${disk} not found (check with lsblk; set DATA_DISK= to override)"
    if ! blkid "$disk" >/dev/null 2>&1; then
        # A partitioned disk has no filesystem of its own but is not blank.
        [[ "$(lsblk -nro NAME "$disk" | wc -l)" -eq 1 ]] || die "${disk} has partitions — refusing to format it"
        log "Formatting the blank disk ${disk} as XFS"
        mkfs.xfs "$disk"
    fi
    uuid="$(blkid -s UUID -o value "$disk")"
    mkdir -p "$mount"
    # nofail: some data disks are not in the backup. A restored VM must boot
    # without its disk, so that you can log in and give it a new one. Docker
    # then waits, instead of filling the system disk.
    local line="UUID=${uuid} ${mount} xfs defaults,noatime,nofail 0 2"
    if ! grep -qxF "$line" /etc/fstab; then
        sed -i "\\|[[:space:]]${mount}[[:space:]]|d" /etc/fstab
        echo "$line" >> /etc/fstab
    fi
    mkdir -p /etc/systemd/system/docker.service.d
    printf '[Unit]\nRequiresMountsFor=%s\n' "$mount" > /etc/systemd/system/docker.service.d/data-disk.conf
    systemctl daemon-reload
    mountpoint -q "$mount" || mount "$mount"
}

# mount_nfs <server:/path> <mountpoint> <what must be running there>: a share that Docker
# waits for. After a power cut this VM boots faster than the server, so the mount keeps
# trying for a day. Started without it, the apps would fill the system disk instead.
mount_nfs() {
    local from="$1" mount="$2" what="$3" remount=no line
    apt-get install -y -q nfs-common
    mkdir -p "$mount"
    line="${from} ${mount} nfs4 _netdev,noatime,retry=1440,x-systemd.automount,x-systemd.mount-timeout=infinity 0 0"
    if ! grep -qxF "$line" /etc/fstab; then
        sed -i "\\|[[:space:]]${mount}[[:space:]]|d" /etc/fstab
        echo "$line" >> /etc/fstab
        # Mounted from another address: Docker is using it, so only a reboot helps.
        if grep -q " ${mount} nfs" "${PROC_MOUNTS:-/proc/mounts}"; then remount=yes; fi
    fi
    mkdir -p /etc/systemd/system/docker.service.d
    printf '[Unit]\nRequiresMountsFor=%s\n' "$mount" > /etc/systemd/system/docker.service.d/nfs-share.conf
    systemctl daemon-reload
    if [[ $remount == yes ]]; then log "The address of the share changed: reboot"; exit "$REBOOT_NEEDED"; fi
    log "Mounting ${from}"
    # Here a wrong address should fail within a minute, not in a day.
    mountpoint -q "$mount" || timeout 60 mount "$mount" || die "cannot mount ${from} — is ${what}?"
}

# ── .env handling ────────────────────────────────────────────────────────
rand() { openssl rand -hex "$(( ($1 + 1) / 2 ))" | head -c "$1"; }

env_get() { # env_get KEY → value in .env, or nothing
    sed -n "s/^$1=//p" .env | tail -1
}
env_set() { # env_set KEY VALUE: replace or append, any characters allowed
    local tmp; tmp="$(mktemp)"
    K="$1" V="$2" awk 'BEGIN{k=ENVIRON["K"]; v=ENVIRON["V"]}
        index($0, k "=")==1 {if (!done) print k "=" v; done=1; next} {print}
        END{if (!done) print k "=" v}' .env > "$tmp"
    cat "$tmp" > .env   # keeps owner and mode
    rm -f "$tmp"
}
env_secret() { # env_secret KEY LENGTH: generate only while empty or CHANGE-ME
    local cur; cur="$(env_get "$1")"
    if [[ -z "$cur" || "$cur" == CHANGE-ME* ]]; then env_set "$1" "$(rand "$2")"; fi
}
# Create .env from the example on the first run, add keys that newer versions
# of the example introduced, and refresh everything that comes from cluster.env.
env_init() {
    local line key
    if [[ ! -f .env ]]; then install -m 600 -o "$LOGIN_USER" -g "$LOGIN_USER" .env.example .env; fi
    while IFS= read -r line; do
        key="${line%%=*}"
        if [[ "$line" =~ ^[A-Z][A-Z0-9_]*= ]] && ! grep -q "^${key}=" .env; then echo "$line" >> .env; fi
    done < .env.example
    while IFS= read -r line; do
        [[ "$line" =~ ^[A-Z][A-Z0-9_]*= ]] || continue
        env_set "${line%%=*}" "${line#*=}"
    done < site.env
    env_set TZ "$TIMEZONE"
}

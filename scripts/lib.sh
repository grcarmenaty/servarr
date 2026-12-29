# shellcheck shell=bash
# Shared helpers for the scripts that run ON A PROXMOX NODE. Sourced, not run.
# (Helpers for the inside of the guests are in guest-lib.sh.)

set -euo pipefail
shopt -s inherit_errexit      # without it, set -e is off inside $( ) and failures go unseen

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"

if [[ ! -f "${SCRIPT_DIR}/cluster.env" ]]; then
    echo "ERROR: ${SCRIPT_DIR}/cluster.env not found. Copy the whole repo to the node." >&2
    exit 1
fi
# shellcheck source=cluster.env
source "${SCRIPT_DIR}/cluster.env"
if [[ -f "${SCRIPT_DIR}/cluster.local.env" ]]; then
    # shellcheck source=/dev/null
    source "${SCRIPT_DIR}/cluster.local.env"
fi

log()  { echo -e "\e[1;32m==>\e[0m $*"; }
warn() { echo -e "\e[1;33mWARN:\e[0m $*" >&2; }
die()  { echo -e "\e[1;31mERROR:\e[0m $*" >&2; exit 1; }

require_root() { [[ $EUID -eq 0 ]] || die "run as root"; }
require_pve()  { command -v pveversion >/dev/null 2>&1 || die "this doesn't look like a Proxmox VE node"; }
require_ceph_pool() {
    [[ -f /etc/pve/ceph.conf ]] || die "Ceph is not set up yet (RUNBOOK Phase 6)"
    pvesm status --storage "$1" >/dev/null 2>&1 || die "storage '$1' not found (RUNBOOK Phase 7)"
}

confirm() {
    local reply
    read -r -p "$1 [y/N] " reply
    [[ "$reply" =~ ^[Yy]$ ]]
}

# Index of this host in NODE_NAMES, or empty.
this_node_index() {
    local host i
    host="$(hostname)"
    for i in "${!NODE_NAMES[@]}"; do
        if [[ "${NODE_NAMES[$i]}" == "$host" ]]; then echo "$i"; fi
    done
}

# SSH to another cluster node. Proxmox keeps one known_hosts file per node.
node_ssh() { # node_ssh <node> <command...>
    local node="$1"; shift
    if [[ "$node" == "$(hostname)" ]]; then bash -c "$*"; return; fi
    ssh -o BatchMode=yes -o HostKeyAlias="$node" \
        -o UserKnownHostsFile="/etc/pve/nodes/${node}/ssh_known_hosts" \
        -o GlobalKnownHostsFile=none "root@${node}" "$@"
}

# ── guests, cluster-wide ─────────────────────────────────────────────────
# qm/pct only see guests on the local node; /etc/pve shows the whole cluster.
guest_conf() { # guest_conf <id> → path of its config, or nothing
    compgen -G "/etc/pve/nodes/*/qemu-server/$1.conf" || compgen -G "/etc/pve/nodes/*/lxc/$1.conf" || true
}
guest_node() { # guest_node <id> → node it lives on, or nothing
    local conf; conf="$(guest_conf "$1")"
    if [[ -n "$conf" ]]; then conf="${conf#/etc/pve/nodes/}"; echo "${conf%%/*}"; fi
}

# should_create <id> <name>: true only when the guest is missing and planned
# for this node. A half-created guest stops the script instead of passing as done.
should_create() {
    local id="$1" name="$2" conf where planned
    conf="$(guest_conf "$id")"
    if [[ -n "$conf" ]]; then
        where="$(guest_node "$id")"
        if grep -q '^tags:.*provisioning' "$conf"; then
            die "${name} (${id}) on ${where} is half-created: an earlier run failed. Remove it there ('qm destroy ${id} --purge' or 'pct destroy ${id} --purge') and run this again"
        fi
        log "${name} (${id}) already exists on ${where} — nothing to create"
        return 1
    fi
    planned="${GUEST_NODE[$id]:-}"
    [[ -n "$planned" ]] || die "${name} (${id}) has no node in GUEST_NODE (cluster.env)"
    if [[ "$planned" != "$(hostname)" ]]; then
        log "${name} (${id}) is planned for ${planned} — run this script there too"
        return 1
    fi
}

# Public keys every guest accepts: all cluster nodes' root keys + your PC's.
guest_keyfile() {
    local f; f="$(mktemp)"
    grep -E '^(ssh-|ecdsa-|sk-)' /etc/pve/priv/authorized_keys 2>/dev/null | sort -u > "$f" || true
    if [[ -n "${ADMIN_SSH_PUBKEY:-}" ]]; then echo "$ADMIN_SSH_PUBKEY" >> "$f"; fi
    [[ -s "$f" ]] || die "no SSH keys to put into the guest: form the cluster first, or set ADMIN_SSH_PUBKEY"
    echo "$f"
}

DEBIAN_IMG="https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2"
UBUNTU_IMG="https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"

fetch_image() { # fetch_image <url> → local path
    local img; img="/var/lib/vz/template/cloud/$(basename "$1")"
    if [[ ! -f "$img" ]]; then
        log "Downloading $(basename "$1")" >&2
        mkdir -p "$(dirname "$img")"
        wget -q --show-progress -O "${img}.part" "$1" || die "download failed: $1"     # -q hides the reason
        mv "${img}.part" "$img"
    fi
    echo "$img"
}

# create_vm <id> <name> <ip> <cores> <mem_mb> <root_gb> <user> <image-url> [data-disk] [extra qm create args...]
#   data-disk: "<pool>:<GiB>[,option...]" or "" for none
create_vm() {
    local id="$1" name="$2" ip="$3" cores="$4" mem="$5" root_gb="$6" user="$7" url="$8" data="${9:-}"
    shift 8; if [[ $# -gt 0 ]]; then shift; fi
    should_create "$id" "$name" || return 0
    require_ceph_pool "$VM_POOL"
    check_cpu_type
    local img keys
    img="$(fetch_image "$url")"
    keys="$(guest_keyfile)"

    log "${name}: creating VM ${id} (${cores} cores, ${mem} MB RAM, ${ip})"
    # The tag marks a guest as unfinished until the last step has worked.
    qm create "$id" --name "$name" --memory "$mem" --cores "$cores" \
        --cpu "$VM_CPU_TYPE" --net0 virtio,bridge=vmbr0 --scsihw virtio-scsi-single \
        --agent enabled=1,fstrim_cloned_disks=1 --ostype l26 --onboot 1 \
        --serial0 socket --vga serial0 --tags provisioning "$@"
    qm set "$id" --scsi0 "${VM_POOL}:0,import-from=${img},discard=on,iothread=1"
    qm disk resize "$id" scsi0 "${root_gb}G"
    if [[ -n "$data" ]]; then
        qm set "$id" --scsi1 "${data},discard=on,iothread=1"
    fi
    qm set "$id" --ide2 "${VM_POOL}:cloudinit" --boot order=scsi0 --ciuser "$user" \
        --sshkeys "$keys" --ipconfig0 "ip=${ip}/${LAN_CIDR#*/},gw=${LAN_GATEWAY}" \
        --nameserver "$LAN_DNS" --searchdomain "$DOMAIN" --ciupgrade 1
    qm start "$id"
    qm set "$id" --delete tags
    # A new VM has a new host key. An old one from its predecessor would lock us out.
    ssh-keygen -R "$ip" -f /root/.ssh/known_hosts_guests >/dev/null 2>&1 || true
    rm -f "$keys"
    log "${name}: created and booting"
}

# find_gpu [address]: PCI address of the NVIDIA card in this node, like 01:00.
find_gpu() {
    local addr="${1:-}" cards
    if [[ -n "$addr" ]]; then
        [[ "$addr" =~ ^[0-9a-f]{2}:[0-9a-f]{2}$ ]] || die "'${addr}' is not a PCI address like 01:00"
        [[ -n "$(lspci -ns "$addr" -d 10de:)" ]] || die "no NVIDIA device at ${addr} on $(hostname)"
        echo "$addr"; return
    fi
    # Display controllers only: 0300 (GTX 960) and 0302 (Tesla cards)
    cards="$(lspci -nd 10de: | awk '$2 ~ /^030[02]:/ {sub(/\.[0-9]+$/, "", $1); print $1}')"
    case "$(grep -c . <<<"$cards" || true)" in
        0) die "no NVIDIA card in $(hostname) — is this the right node?" ;;
        1) echo "$cards" ;;
        *) die "several NVIDIA cards ($(tr '\n' ' ' <<<"$cards")): give the address, e.g. $0 ${cards%%$'\n'*}" ;;
    esac
}

# find_gpu_id <vendor:device>: address of the card of exactly this type, or nothing.
find_gpu_id() {
    local cards
    cards="$(lspci -nd "$1" | awk '{sub(/\.[0-9]+$/, "", $1); print $1}' | sort -u)"
    [[ "$(grep -c . <<<"$cards" || true)" -le 1 ]] || die "two cards of type $1 in $(hostname): the scripts plan one per node (docs/18)"
    echo "$cards"
}

card_driver() { lspci -ks "$1.0" | sed -n 's/.*Kernel driver in use: //p'; }

# storage_free_gb <storage>: free GiB, or nothing when this node cannot use it.
# "pvesm status" also succeeds for a storage that is limited to other nodes.
storage_free_gb() {
    { pvesm status --storage "$1" 2>/dev/null || true; } | awk 'NR==2 && $3 == "active" {print int($6 / 1048576)}'
}

# storage_vg <storage>: volume group of an LVM storage, nothing for other kinds.
storage_vg() { awk -v s="$1" '/^[a-z]+: / {on = ($2 == s)} on && $1 == "vgname" {print $2}' /etc/pve/storage.cfg; }

# storage_is_rotating <storage>: true if an LVM storage lies on a hard disk.
# Other kinds count as fine here; the speed test inside the VM has the last word.
storage_is_rotating() {
    local vg pv
    vg="$(storage_vg "$1")"
    [[ -n "$vg" ]] || return 1
    for pv in $(pvs --noheadings -o pv_name -S "vg_name=${vg}"); do
        if grep -q 1 <<<"$(lsblk -nso ROTA "$pv")"; then return 0; fi
    done
    return 1
}

# ai_memory_mb [big|small]: memory of the AI front with this model on the processor.
ai_memory_mb() {
    case "${1:-$AI_CPU_MODEL}" in
        big) echo $(( AI_MEMORY_MB + AI_BIG_EXTRA_MB )) ;;
        small) echo "$AI_MEMORY_MB" ;;
        *) die "AI_CPU_MODEL must be big or small, not '${1:-$AI_CPU_MODEL}'" ;;
    esac
}

# ai_env <regex>: matching lines from the .env of the AI front (VM or LXC), or nothing.
# Errors stay visible: a rebuilt VM with a new host key looks like "not deployed" otherwise.
ai_env() {
    local node
    node="$(guest_node "$AI_LXC_ID")"
    if [[ -n "$node" ]]; then
        node_ssh "$node" "pct exec $AI_LXC_ID -- grep -E '$1' /opt/ai/.env" || true
    else
        ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR \
            -o UserKnownHostsFile=/root/.ssh/known_hosts_guests "$CLOUD_USER@$AI_IP" "grep -E '$1' ai/.env" || true
    fi
}

# ── LXC helpers ──────────────────────────────────────────────────────────
lxc_template() { # → volume ID of the newest Debian 13 template, downloaded if needed
    local t
    pveam update >/dev/null || warn "could not refresh the template list"
    t="$(pveam available --section system | awk '/debian-13-standard.*_amd64/ {print $2}' | sort -V | tail -1)"
    [[ -n "$t" ]] || die "no Debian 13 template in 'pveam available'"
    if ! pveam list local | grep "$t" >/dev/null; then pveam download local "$t" >&2; fi
    echo "local:vztmpl/${t}"
}
lxc_start_wait() { # lxc_start_wait <id>: running, with working DNS
    if ! pct status "$1" | grep running >/dev/null; then pct start "$1"; fi
    pct exec "$1" -- bash -c 'for i in $(seq 1 30); do getent hosts deb.debian.org >/dev/null && exit 0; sleep 2; done; exit 1' \
        || die "container $1 has no network or DNS"
}

# ceph_capacity: "<TB safe to fill> <percent raw used at that point>" for OSD_DISKS_TB.
# The data of a dead disk must fit on the other disks of its own node, below Ceph's
# 90% mark, less 5% because disks never fill evenly; and never more than 55%.
ceph_capacity() {
    printf '%s\n' "${OSD_DISKS_TB[@]}" | awk '
        { t = big = 0; for (i = 1; i <= NF; i++) { t += $i; if ($i > big) big = $i }
          s = 0.9 * (t - big) - 0.05 * t; if (s > 0.55 * t) s = 0.55 * t; if (s < 0) s = 0
          sum += t; if (NR == 1 || s < safe) safe = s }
        END { if (sum == 0) print "0 0"; else printf "%.2f %d\n", safe, 100 * NR * safe / sum }'
}

# servarr_data_gb: size of the media VM's data disk on the cluster.
servarr_data_gb() {
    case "$MEDIA_ON" in
        nas)  echo "${SERVARR_DATA_GB:-100}" ;;
        ceph) echo "${SERVARR_DATA_GB:-2500}" ;;
        *)    die "MEDIA_ON in cluster.env must be nas or ceph" ;;
    esac
}

# check_cpu_type: VMs with the CPU type "host" can crash when they move to a node with another
# processor. Stop before any is created that way. Nodes that do not answer are left out.
check_cpu_type() {
    [[ "$VM_CPU_TYPE" == host && -z "${MOVES_NEVER:-}" ]] || return 0
    local n models
    models="$(for n in "${NODE_NAMES[@]}"; do
        pvesh get "/nodes/${n}/status" --output-format json 2>/dev/null \
            | python3 -c 'import json,sys; print(json.load(sys.stdin)["cpuinfo"]["model"])' 2>/dev/null || true
    done | sort -u)"
    [[ "$(grep -c . <<<"$models")" -le 1 ]] || die "the nodes have different processors:
${models}
Set VM_CPU_TYPE=\"x86-64-v3\" in cluster.env and copy it to all nodes, or VMs can crash when they move (docs/06)"
}

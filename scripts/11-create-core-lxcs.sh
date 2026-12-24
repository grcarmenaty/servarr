#!/usr/bin/env bash
# Create + provision the core service LXCs (docs/09-core-services.md):
#   adguard    DNS + ad blocking            wireguard  remote-access VPN
#   adguard2   second, independent DNS      ntfy       push alerts
#   caddy      reverse proxy + portal       forgejo    git hosting
#   kuma       Uptime Kuma monitoring
#
# Run it on every node, after Ceph storage exists. It only creates the
# containers planned for that node in GUEST_NODE (cluster.env):
#   bash 11-create-core-lxcs.sh all        # everything planned for this node
#   bash 11-create-core-lxcs.sh caddy      # just one; if it exists on this
#                                          # node it is provisioned again
#
# Containers are unprivileged Debian 13, rootfs on Ceph, provisioned by the
# matching scripts/core/provision-<name>.sh pushed into the container. The tag
# "provisioning" stays on a container until that has worked.

source "$(dirname "$0")/lib.sh"
shopt -s inherit_errexit      # stop on errors inside $( ) too
require_root
require_pve

TARGET="${1:-}"
[[ $# -eq 1 && " all ${CORE_LXC_NAMES[*]} " == *" ${TARGET} "* ]] \
    || die "usage: $0 all|$(IFS='|'; echo "${CORE_LXC_NAMES[*]}")"

debian_template() { # → volume ID of the newest Debian 13 container template
    local vol name          # the list also has arm64 ones, which sort last
    vol="$(pveam list local | awk '/debian-13-standard.*_amd64/{print $1}' | sort -V | tail -1)"
    if [[ -z "$vol" ]]; then
        log "Downloading the Debian 13 container template" >&2
        pveam update >&2 || warn "could not refresh the template list"
        name="$(pveam available --section system | awk '/debian-13-standard.*_amd64/{print $2}' | sort -V | tail -1)"
        [[ -n "$name" ]] || die "no amd64 debian-13-standard template found in 'pveam available'"
        pveam download local "$name" >&2
        vol="local:vztmpl/${name}"
    fi
    echo "$vol"
}

# Fill in the @TOKENS@ of a provision asset from cluster.env.
render() { # render <src> <dst> <this-guest's-id> <this-guest's-ip>
    sed -e "s|@DOMAIN@|${DOMAIN}|g" \
        -e "s|@THIS_ID@|$3|g" \
        -e "s|@THIS_IP@|$4|g" \
        -e "s|@SERVARR_IP@|${SERVARR_IP}|g" \
        -e "s|@CLOUDDATA_IP@|${CLOUDDATA_IP}|g" \
        -e "s|@CLOUD1_IP@|${CLOUD_APP_IPS[0]}|g" \
        -e "s|@CLOUD2_IP@|${CLOUD_APP_IPS[1]}|g" \
        -e "s|@HAOS_IP@|${HAOS_IP}|g" \
        -e "s|@ADGUARD_IP@|${CORE_LXC_IPS[0]}|g" \
        -e "s|@ADGUARD2_IP@|${CORE_LXC_IPS[4]}|g" \
        -e "s|@CADDY_IP@|${CORE_LXC_IPS[1]}|g" \
        -e "s|@WIREGUARD_IP@|${CORE_LXC_IPS[2]}|g" \
        -e "s|@KUMA_IP@|${CORE_LXC_IPS[3]}|g" \
        -e "s|@NTFY_IP@|${CORE_LXC_IPS[5]}|g" \
        -e "s|@FORGEJO_IP@|${CORE_LXC_IPS[6]}|g" \
        -e "s|@PHOTOS_IP@|${PHOTOS_IP}|g" \
        -e "s|@WAZUH_IP@|${WAZUH_IP}|g" \
        -e "s|@AI_IP@|${AI_IP}|g" \
        -e "s|@NODE1_IP@|${NODE_IPS[0]}|g" \
        -e "s|@LAN_CIDR@|${LAN_CIDR}|g" \
        -e "s|@WG_ENDPOINT@|${WG_ENDPOINT}|g" \
        -e "s|@WG_SUBNET@|${WG_SUBNET}|g" \
        "$1" > "$2"
}

create() { # create <name> <id> <ip> <cores> <mem_mb>
    local name="$1" id="$2" ip="$3" cores="$4" mem="$5" tmpl keys
    require_ceph_pool "$VM_POOL"
    tmpl="$(debian_template)"
    keys="$(guest_keyfile)"
    log "$name: creating LXC $id (${cores} cores, ${mem} MB, ${ip})"
    pct create "$id" "$tmpl" \
        --hostname "$name" \
        --unprivileged 1 \
        --features nesting=1 \
        --ostype debian \
        --cores "$cores" \
        --memory "$mem" \
        --swap 0 \
        --rootfs "${VM_POOL}:${CORE_LXC_DISK_GB}" \
        --net0 "name=eth0,bridge=vmbr0,ip=${ip}/${LAN_CIDR#*/},gw=${LAN_GATEWAY}" \
        --nameserver "${LAN_DNS}" \
        --searchdomain "${DOMAIN}" \
        --timezone "${TIMEZONE}" \
        --ssh-public-keys "$keys" \
        --onboot 1 \
        --tags provisioning
    rm -f "$keys"
}

provision() { # provision <name> <id> <ip>
    local name="$1" id="$2" ip="$3" tmp asset
    if ! pct status "$id" | grep running >/dev/null; then pct start "$id"; fi

    log "$name: waiting for network inside the container"
    # shellcheck disable=SC2016  # expanded in the container
    pct exec "$id" -- bash -c \
        'for i in $(seq 30); do getent hosts deb.debian.org >/dev/null 2>&1 && exit 0; sleep 2; done; exit 1' \
        || die "$name: no network/DNS inside container $id"

    log "$name: provisioning (this can take a few minutes)"
    tmp="$(mktemp -d)"
    # adguard2 → provision-adguard.sh
    render "${SCRIPT_DIR}/core/provision-${name%%[0-9]*}.sh" "${tmp}/provision.sh" "$id" "$ip"
    case "$name" in
        caddy)     render "${SCRIPT_DIR}/core/Caddyfile"   "${tmp}/Caddyfile"   "$id" "$ip"
                   render "${SCRIPT_DIR}/core/index.html"  "${tmp}/index.html"  "$id" "$ip" ;;
        wireguard) render "${SCRIPT_DIR}/core/wg-add-peer" "${tmp}/wg-add-peer" "$id" "$ip" ;;
    esac
    for asset in "$tmp"/*; do
        pct push "$id" "$asset" "/root/${asset##*/}"
    done
    rm -rf "$tmp"
    pct exec "$id" -- bash /root/provision.sh
    if grep -q '^tags:.*provisioning' "$(guest_conf "$id")"; then pct set "$id" --delete tags; fi
    log "$name: done → ${ip}"
}

handle() { # handle <index>
    local i="$1" name id ip where
    name="${CORE_LXC_NAMES[$i]}" id="${CORE_LXC_IDS[$i]}" ip="${CORE_LXC_IPS[$i]}"
    where="$(guest_node "$id")"
    if [[ -z "$where" ]]; then
        should_create "$id" "$name" || return 0
        create "$name" "$id" "$ip" "${CORE_LXC_CORES[$i]}" "${CORE_LXC_MEM[$i]}"
    elif [[ "$where" != "$(hostname)" ]]; then
        [[ "$TARGET" == all ]] || die "${name} (${id}) runs on ${where} — run this there"
        log "${name} (${id}) already exists on ${where}"
        return 0
    elif [[ "$TARGET" == all ]] && ! grep -q '^tags:.*provisioning' "$(guest_conf "$id")"; then
        log "${name} (${id}) already exists here — to provision it again: $0 ${name}"
        return 0
    fi
    provision "$name" "$id" "$ip"
}

failed=()
for i in "${!CORE_LXC_NAMES[@]}"; do
    [[ "$TARGET" == all || "$TARGET" == "${CORE_LXC_NAMES[$i]}" ]] || continue
    # One failing service must not stop the others. Not "( ... ) || ...":
    # that would switch off "set -e" inside.
    set +e
    ( set -e; handle "$i" )
    [[ $? -eq 0 ]] || failed+=("${CORE_LXC_NAMES[$i]}")
    set -e
done

echo
if [[ ${#failed[@]} -gt 0 ]]; then
    die "failed on $(hostname): ${failed[*]}. Fix the message above and run '$0 <name>' again; it continues where it stopped"
fi
log "Done on $(hostname). First-run steps for each service: docs/09-core-services.md"

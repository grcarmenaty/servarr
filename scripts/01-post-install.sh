#!/usr/bin/env bash
# Post-install setup. Run once on EVERY node after installing Proxmox VE.
# Idempotent — safe to re-run.
#
#   bash 01-post-install.sh

source "$(dirname "$0")/lib.sh"
require_root
require_pve

CODENAME="$(. /etc/os-release && echo "${VERSION_CODENAME}")"

# ---------------------------------------------------------------------------
log "1/5 Switching to no-subscription apt repositories (codename: ${CODENAME})"

# Disable enterprise repos in both formats (PVE 8 .list, PVE 9 .sources). Look
# at the content: pveceph writes the working Ceph repo to ceph.sources too.
for f in /etc/apt/sources.list.d/pve-enterprise.list /etc/apt/sources.list.d/ceph.list; do
    if [[ -f "$f" ]] && grep -q '^deb.*enterprise\.proxmox\.com' "$f"; then
        sed -i 's/^deb/# deb/' "$f"
        log "  disabled $(basename "$f")"
    fi
done
for f in /etc/apt/sources.list.d/pve-enterprise.sources /etc/apt/sources.list.d/ceph.sources; do
    if [[ -f "$f" ]] && grep -q 'enterprise\.proxmox\.com' "$f" && ! grep -qiE '^Enabled: *(false|no)' "$f"; then
        if grep -qi '^Enabled:' "$f"; then
            sed -i 's/^Enabled:.*/Enabled: false/I' "$f"
        else
            echo "Enabled: false" >> "$f"
        fi
        log "  disabled $(basename "$f")"
    fi
done

# Add pve-no-subscription repo, matching the repo format this install uses
if [[ -f /etc/apt/sources.list.d/pve-enterprise.sources ]]; then
    cat > /etc/apt/sources.list.d/pve-no-subscription.sources <<EOF
Types: deb
URIs: http://download.proxmox.com/debian/pve
Suites: ${CODENAME}
Components: pve-no-subscription
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
EOF
else
    echo "deb http://download.proxmox.com/debian/pve ${CODENAME} pve-no-subscription" \
        > /etc/apt/sources.list.d/pve-no-subscription.list
fi
log "  no-subscription repo configured"

# ---------------------------------------------------------------------------
log "2/5 Updating system packages"
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get -y dist-upgrade
apt-get -y install chrony lsscsi smartmontools
# Corrections for the processor itself. Old boards no longer get them as BIOS updates.
case "$(sed -n 's/^vendor_id.*: //p' /proc/cpuinfo | head -1)" in
    GenuineIntel) ucode=intel-microcode ;;
    AuthenticAMD) ucode=amd64-microcode ;;
    *) ucode="" ;;
esac
if [[ -n "$ucode" ]]; then
    apt-get -y install "$ucode" || warn "no ${ucode}: add non-free-firmware to Components in /etc/apt/sources.list.d/debian.sources and run this again"
fi

# ---------------------------------------------------------------------------
log "3/5 Writing cluster nodes to /etc/hosts"
for i in "${!NODE_NAMES[@]}"; do
    name="${NODE_NAMES[$i]}" ip="${NODE_IPS[$i]}"
    entry="${ip} ${name}.${DOMAIN} ${name}"
    if grep -qE "^[0-9a-fA-F:.]+[[:space:]].*\b${name}\b" /etc/hosts; then
        sed -i -E "s|^[0-9a-fA-F:.]+[[:space:]].*\b${name}\b.*|${entry}|" /etc/hosts
    else
        echo "${entry}" >> /etc/hosts
    fi
done
log "  $(grep -c "${DOMAIN}" /etc/hosts) node entries present"

# ---------------------------------------------------------------------------
log "4/5 Checking time synchronization (up to 3 minutes)"
systemctl enable --now chrony >/dev/null 2>&1 || true
if chronyc waitsync 20 0.1 >/dev/null 2>&1; then
    log "  chrony synchronized"
else
    warn "chrony not synchronized yet — check 'chronyc tracking' before creating the cluster"
fi

# ---------------------------------------------------------------------------
log "5/5 Subscription nag"
NAG=/usr/local/sbin/pve-no-nag
if [[ "${REMOVE_SUBSCRIPTION_NAG}" == "yes" ]]; then
    cat > "$NAG" <<'EOF'
#!/bin/sh
# Disable the "No valid subscription" popup. Installed by 01-post-install.sh;
# apt runs it again after every package change (the file is replaced on upgrades).
JS="${1:-/usr/share/javascript/proxmox-widget-toolkit/proxmoxlib.js}"
[ -f "$JS" ] || exit 0
grep -q "/\* no-nag \*/" "$JS" && exit 0
perl -0pi -e "s{res === null \|\|\s*res === undefined \|\|\s*!res \|\|\s*res\.data\.status\.toLowerCase\(\) !== 'active'}{false /* no-nag */}" "$JS"
if grep -q "/\* no-nag \*/" "$JS"; then
    systemctl try-restart pveproxy
else
    echo "pve-no-nag: proxmoxlib.js has changed, the subscription popup stays" >&2
fi
exit 0
EOF
    chmod 755 "$NAG"
    echo "DPkg::Post-Invoke { \"[ ! -x ${NAG} ] || ${NAG}\"; };" > /etc/apt/apt.conf.d/no-nag-script
    "$NAG"
    log "  handled by ${NAG}, now and after upgrades (reload the web UI with Ctrl+Shift+R)"
else
    rm -f "$NAG" /etc/apt/apt.conf.d/no-nag-script
    log "  skipped (REMOVE_SUBSCRIPTION_NAG=no)"
fi

# After a power cut Ceph needs a while. Proxmox tries each guest outside HA only
# once, so give Ceph a head start.
pvenode config set --startall-onboot-delay 120

echo
log "Post-install complete on $(hostname)."
echo "Next: configure the mesh ports with 00-ceph-mesh-network.sh (docs/02-network.md),"
echo "then form the cluster with 02-create-cluster.sh (docs/04-cluster.md)."

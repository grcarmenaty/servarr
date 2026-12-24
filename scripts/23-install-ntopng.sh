#!/usr/bin/env bash
# Install ntopng (network traffic monitoring, GPL community edition) on a
# node, watching the VM bridge — i.e. every packet every guest on this node
# sends or receives. Run on EVERY node. Idempotent.
#
#   bash 23-install-ntopng.sh
#
# Debian 13 has no ntopng package: it comes from ntop.org's own repository.
# That adds redis-server (local only) and the PF_RING library to the node. The
# PF_RING kernel module is NOT installed; ntopng captures without it.

source "$(dirname "$0")/lib.sh"
require_root
require_pve

IP=""; IDX="$(this_node_index)"
if [[ -n "$IDX" ]]; then IP="${NODE_IPS[$IDX]}"; else die "hostname $(hostname) not in NODE_NAMES (cluster.env)"; fi

log "Adding the ntop.org repository"
CODENAME="$(. /etc/os-release && echo "$VERSION_CODENAME")"
KEY=/etc/apt/keyrings/ntop.asc
mkdir -p /etc/apt/keyrings
wget -q -O "${KEY}.part" https://packages.ntop.org/apt-stable/ntop.key || die "cannot download the key of packages.ntop.org"
mv "${KEY}.part" "$KEY"
for part in x64 all; do
    echo "deb [signed-by=${KEY}] https://packages.ntop.org/apt-stable/${CODENAME}/ ${part}/"
done > /etc/apt/sources.list.d/ntop.list

# Our settings go in a drop-in that the service reads after the packaged file.
# Written first, so ntopng never starts with the packaged defaults.
mkdir -p /etc/ntopng/ntopng.conf.d
cat > /etc/ntopng/ntopng.conf.d/homelab.conf <<EOF
# Watch the guest bridge: all VM/LXC traffic on this node passes here
-i=vmbr0
-m=${LAN_CIDR},${CEPH_NETWORK}
# Web UI on the LAN address only. HTTPS stays off: the packaged certificate has
# a public private key. Login is required (never add -l/--disable-login).
-w=${IP}:3000
-W=0
EOF

log "Installing ntopng"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends ntopng redis-server

# Replace the well-known admin/admin before anyone else can use it.
systemctl enable --now redis-server
if [[ "$(redis-cli get ntopng.prefs.admin_password_changed)" != 1 ]]; then
    systemctl stop ntopng
    PW="$(head -c 100 /dev/urandom | base64 | tr -dc 'a-zA-Z0-9' | cut -c1-16)"
    redis-cli set ntopng.user.admin.password "$(printf %s "$PW" | md5sum | cut -d' ' -f1)" >/dev/null
    redis-cli set ntopng.prefs.admin_password_changed 1 >/dev/null
    redis-cli save >/dev/null      # to disk now, not within the hour
    log "Login: admin / ${PW}   (store it; this node only, shown once)"
fi
systemctl enable ntopng
systemctl restart ntopng
sleep 5
systemctl is-active --quiet ntopng || die "ntopng does not run: journalctl -u ntopng"

echo
log "ntopng on $(hostname): http://${IP}:3000"

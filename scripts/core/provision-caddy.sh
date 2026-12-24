#!/usr/bin/env bash
# Provision Caddy (reverse proxy + landing portal) inside the caddy LXC.
# Pushed + run by 11-create-core-lxcs.sh; expects /root/Caddyfile and
# /root/index.html pushed alongside. Re-run it to apply a changed Caddyfile.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

echo "==> base packages + unattended security updates"
apt-get update
apt-get install -y curl ca-certificates gnupg unattended-upgrades
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF

if ! command -v caddy >/dev/null 2>&1; then
    echo "==> installing Caddy (official repo)"
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' \
        | gpg --batch --yes --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' \
        > /etc/apt/sources.list.d/caddy-stable.list
    chmod a+r /usr/share/keyrings/caddy-stable-archive-keyring.gpg
    apt-get update
    apt-get install -y caddy
fi

# Login for the bank importer (see the Caddyfile). Kept on a re-run.
if [[ ! -s /root/importer.password ]]; then
    (umask 077; head -c 12 /dev/urandom | base64 | tr '+/' 'xy' > /root/importer.password)
fi
mkdir -p /etc/caddy
(umask 077; hash="$(caddy hash-password < /root/importer.password)"; echo "bank ${hash}" > /etc/caddy/importer-login)
chown caddy:caddy /etc/caddy/importer-login

echo "==> installing Caddyfile + portal page"
caddy validate --adapter caddyfile --config /root/Caddyfile     # before replacing the working one
install -D -m 644 /root/index.html /var/www/home/index.html
install -m 644 /root/Caddyfile /etc/caddy/Caddyfile
systemctl enable --now caddy
systemctl reload caddy

# The https:// names use Caddy's own certificate authority. Offer its public
# root certificate for download, so every device can be told to trust it.
ca=/var/lib/caddy/.local/share/caddy/pki/authorities/local/root.crt
for _ in {1..15}; do [[ -s "$ca" ]] && break; sleep 1; done
[[ -s "$ca" ]] || { echo "ERROR: Caddy did not create ${ca}"; exit 1; }
install -m 644 "$ca" /var/www/home/root.crt

echo "==> done. Portal: http://@THIS_IP@  (nice names work once AdGuard rewrites are set)"
echo "    Certificate to install on your devices (docs/09): http://@THIS_IP@/root.crt"
openssl x509 -in "$ca" -noout -fingerprint -sha256

#!/usr/bin/env bash
# Provision Uptime Kuma (monitoring + alerting) inside the kuma LXC.
# Native install (no Docker): Node.js from the Debian repos + systemd unit.
# Safe to re-run. To update Kuma: raise the version here and re-run.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

KUMA_VERSION=2.5.13         # https://github.com/louislam/uptime-kuma/releases
KUMA_DIR=/opt/uptime-kuma
DATA_DIR=/var/lib/uptime-kuma

echo "==> base packages + unattended security updates"
apt-get update
apt-get install -y git curl ca-certificates iputils-ping unattended-upgrades
apt-get install -y --no-install-recommends nodejs npm
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF

id -u kuma >/dev/null 2>&1 || useradd -r -m -d "$DATA_DIR" -s /usr/sbin/nologin kuma

if [[ "$(cat "$KUMA_DIR/.installed" 2>/dev/null)" != "$KUMA_VERSION" ]]; then
    echo "==> installing Uptime Kuma ${KUMA_VERSION} (takes a few minutes)"
    systemctl stop uptime-kuma 2>/dev/null || true
    rm -rf "$KUMA_DIR"       # the program only; the data is in $DATA_DIR
    git clone -q --depth 1 -b "$KUMA_VERSION" -c advice.detachedHead=false \
        https://github.com/louislam/uptime-kuma.git "$KUMA_DIR"
    cd "$KUMA_DIR"
    npm ci --omit dev --no-audit
    npm run download-dist
    [[ -f dist/index.html ]] || { echo "ERROR: the web interface was not downloaded"; exit 1; }
    chown -R root:root "$KUMA_DIR"
    echo "$KUMA_VERSION" > .installed
fi

# Let a normal user send pings. Debian's own default for this fails in an
# unprivileged container, because it names group IDs that do not exist there.
echo 'net.ipv4.ping_group_range = 0 65535' > /etc/sysctl.d/99-ping.conf
sysctl -p /etc/sysctl.d/99-ping.conf

cat > /etc/systemd/system/uptime-kuma.service <<EOF
[Unit]
Description=Uptime Kuma
After=network.target

[Service]
Type=simple
User=kuma
WorkingDirectory=${KUMA_DIR}
Environment=UPTIME_KUMA_DB_TYPE=sqlite
ExecStart=/usr/bin/node server/server.js --data-dir=${DATA_DIR}/
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable uptime-kuma
systemctl restart uptime-kuma
for _ in {1..30}; do curl -fsSL http://127.0.0.1:3001 >/dev/null 2>&1 && break; sleep 2; done
curl -fsSL http://127.0.0.1:3001 >/dev/null \
    || { journalctl -u uptime-kuma -n 20 --no-pager; echo "ERROR: Uptime Kuma does not answer"; exit 1; }

echo "==> done. First run: http://@THIS_IP@:3001 — create the admin account,"
echo "    then add monitors per docs/09-core-services.md"

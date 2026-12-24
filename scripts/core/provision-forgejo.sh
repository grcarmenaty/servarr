#!/usr/bin/env bash
# Provision Forgejo (self-hosted git) inside the forgejo LXC.
# Pushed + run by 11-create-core-lxcs.sh; @TOKENS@ substituted before push.
# Safe to re-run. To update Forgejo: raise the version here and re-run.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
export PATH=/usr/local/bin:$PATH      # "pct exec" leaves it out

# The LTS line: 15.0 gets fixes until July 2027, an ordinary release for 3 months.
FORGEJO_VERSION=15.0.15     # https://forgejo.org/releases

echo "==> base packages + unattended security updates"
apt-get update
apt-get install -y git curl ca-certificates unattended-upgrades
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF

if [[ "$(forgejo --version 2>/dev/null)" != "forgejo version ${FORGEJO_VERSION}+"* ]]; then
    echo "==> downloading Forgejo ${FORGEJO_VERSION}"
    file="forgejo-${FORGEJO_VERSION}-linux-amd64"
    cd "$(mktemp -d)"
    for f in "$file" "$file.sha256"; do
        curl -fsSLO "https://code.forgejo.org/forgejo/forgejo/releases/download/v${FORGEJO_VERSION}/${f}"
    done
    sha256sum -c "$file.sha256"
    systemctl stop forgejo 2>/dev/null || true
    install -m 755 "$file" /usr/local/bin/forgejo
    cd / && rm -rf "$OLDPWD"
fi
forgejo --version

id -u git >/dev/null 2>&1 || adduser --system --group --disabled-password \
    --shell /bin/bash --home /home/git git
mkdir -p /var/lib/forgejo /etc/forgejo
chown git:git /var/lib/forgejo
chmod 750 /var/lib/forgejo

# Forgejo writes missing secrets back into app.ini, which user git may not do:
# all of them must be in the file before the first start.
if ! grep -q '^JWT_SECRET' /etc/forgejo/app.ini 2>/dev/null; then
    echo "==> writing app.ini (sqlite, registration disabled)"
    secret() { forgejo generate secret "$1"; }
    SECRET_KEY="$(secret SECRET_KEY)" INTERNAL_TOKEN="$(secret INTERNAL_TOKEN)" JWT_SECRET="$(secret JWT_SECRET)"
    install -m 640 -o root -g git /dev/null /etc/forgejo/app.ini
    cat > /etc/forgejo/app.ini <<EOF
APP_NAME = home git
RUN_USER = git
WORK_PATH = /var/lib/forgejo

[server]
DOMAIN = git.@DOMAIN@
ROOT_URL = http://git.@DOMAIN@/
HTTP_PORT = 3000
DISABLE_SSH = true

[database]
DB_TYPE = sqlite3
PATH = /var/lib/forgejo/data/forgejo.db

[service]
DISABLE_REGISTRATION = true

[security]
INSTALL_LOCK = true
SECRET_KEY = ${SECRET_KEY}
INTERNAL_TOKEN = ${INTERNAL_TOKEN}

[oauth2]
JWT_SECRET = ${JWT_SECRET}
EOF
fi

cat > /etc/systemd/system/forgejo.service <<'EOF'
[Unit]
Description=Forgejo
After=network.target

[Service]
Type=simple
User=git
Group=git
WorkingDirectory=/var/lib/forgejo
ExecStart=/usr/local/bin/forgejo web --config /etc/forgejo/app.ini
Restart=always
Environment=USER=git HOME=/home/git

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable forgejo
systemctl restart forgejo
for _ in {1..30}; do curl -fsS http://127.0.0.1:3000/api/healthz >/dev/null 2>&1 && break; sleep 2; done
curl -fsS http://127.0.0.1:3000/api/healthz >/dev/null \
    || { journalctl -u forgejo -n 20 --no-pager; echo "ERROR: Forgejo does not answer"; exit 1; }

echo "==> done. Create your admin account (registration is disabled), from a node:"
echo "    pct exec @THIS_ID@ -- runuser -u git -- /usr/local/bin/forgejo --config /etc/forgejo/app.ini \\"
echo "      admin user create --admin --username YOU --random-password --email you@@DOMAIN@"
echo "    then log in at http://git.@DOMAIN@ and change the printed password."

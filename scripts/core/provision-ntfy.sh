#!/usr/bin/env bash
# Provision ntfy (self-hosted push notifications) inside the ntfy LXC.
# Pushed + run by 11-create-core-lxcs.sh; @TOKENS@ substituted before push.
# Safe to re-run: passwords and tokens are kept.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

echo "==> base packages + unattended security updates"
apt-get update
apt-get install -y curl ca-certificates openssl unattended-upgrades
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF

if ! command -v ntfy >/dev/null 2>&1; then
    echo "==> installing ntfy (official repo)"
    mkdir -p /etc/apt/keyrings
    curl -fsSL -o /etc/apt/keyrings/ntfy.gpg https://archive.ntfy.sh/apt/keyring.gpg
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/ntfy.gpg] https://archive.ntfy.sh/apt stable main" \
        > /etc/apt/sources.list.d/ntfy.list
    apt-get update
    apt-get install -y ntfy
fi

echo "==> credentials"
# Kept in /root (mode 600). Delete a file and re-run to replace that secret.
umask 077
NEW_PASSWORD=""
if [[ ! -s /root/owner.password ]]; then
    openssl rand -hex 10 > /root/owner.password
    NEW_PASSWORD="$(cat /root/owner.password)"
fi
for user in kuma aiops aiops-exec button; do
    [[ -s "/root/${user}.token" ]] || ntfy token generate > "/root/${user}.token"
done
hash_of() { # "ntfy user hash" asks for the password twice on stdin
    printf '%s\n%s\n' "$1" "$1" | ntfy user hash 2>&1 | grep -oE '\$2a\$.{56}$'
}
OWNER_HASH="$(hash_of "$(cat /root/owner.password)")"
# These only ever use their token, so nobody needs their password.
KUMA_HASH="$(hash_of "$(openssl rand -hex 16)")"
AIOPS_HASH="$(hash_of "$(openssl rand -hex 16)")"
EXEC_HASH="$(hash_of "$(openssl rand -hex 16)")"
BUTTON_HASH="$(hash_of "$(openssl rand -hex 16)")"

echo "==> configuring"
# ntfy creates and updates these users, rules and tokens at every start.
cat > /etc/ntfy/server.yml <<EOF
base-url: "http://ntfy.@DOMAIN@"
listen-http: ":80"
behind-proxy: true
cache-file: /var/cache/ntfy/cache.db
attachment-cache-dir: /var/cache/ntfy/attachments

# Instant delivery on iPhones: ntfy.sh gets a hash of the topic URL and the
# message ID, never the text. The phone then fetches the message from here.
upstream-base-url: "https://ntfy.sh"

auth-file: /var/lib/ntfy/user.db
auth-default-access: deny-all
auth-users:
  - "owner:${OWNER_HASH}:admin"
  - "kuma:${KUMA_HASH}:user"
  - "aiops:${AIOPS_HASH}:user"
  - "aiops-exec:${EXEC_HASH}:user"
  - "button:${BUTTON_HASH}:user"
auth-access:
  - "kuma:alerts:write-only"
  - "aiops:cluster:write-only"
  # Buttons (docs/17): the phone can only drop an answer into the reply topic,
  # and only the program that acts can read it.
  - "aiops-exec:cluster:write-only"
  - "aiops-exec:cluster-reply:read-only"
  - "button:cluster-reply:write-only"
auth-tokens:
  - "kuma:$(cat /root/kuma.token)"
  - "aiops:$(cat /root/aiops.token)"
  - "aiops-exec:$(cat /root/aiops-exec.token)"
  - "button:$(cat /root/button.token)"
EOF
chown root:ntfy /etc/ntfy/server.yml
chmod 640 /etc/ntfy/server.yml

systemctl enable ntfy
systemctl restart ntfy
for _ in {1..15}; do curl -fsS http://127.0.0.1/v1/health >/dev/null 2>&1 && break; sleep 1; done
curl -fsS http://127.0.0.1/v1/health >/dev/null \
    || { journalctl -u ntfy -n 20 --no-pager; echo "ERROR: ntfy does not answer"; exit 1; }

echo "==> done. Server: http://@THIS_IP@ / http://ntfy.@DOMAIN@"
if [[ -n "$NEW_PASSWORD" ]]; then
    echo "    Login for the phone app and the web page (shown only now):"
    echo "      owner / ${NEW_PASSWORD}"
fi
echo "    Uptime Kuma's access token: pct exec @THIS_ID@ -- cat /root/kuma.token"

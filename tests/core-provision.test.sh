#!/usr/bin/env bash
# The scripts that run inside the guests: interrupted runs, re-runs, secrets.
source /repo/tests/lib.sh
for c in sleep curl git npm sysctl adduser timedatectl docker chown; do ln -sf _record /tmp/stubs/$c; done
SITE='-e s|@DOMAIN@|home.lan|g -e s|@THIS_IP@|10.0.0.9|g -e s|@THIS_ID@|106|g'
prov() { sed $SITE "core/provision-$1.sh" > /tmp/p.sh; bash /tmp/p.sh; }

echo "== Forgejo"
useradd git
cat > /tmp/stubs/forgejo <<'EOF'
#!/bin/bash
if [[ "$1" == --version ]]; then echo "forgejo version $(sed -n 's/^FORGEJO_VERSION=\([0-9.]*\).*/\1/p' /root/servarr/scripts/core/provision-forgejo.sh)+gitea-1.22.0"; else echo "$3-$RANDOM$RANDOM"; fi
EOF
chmod +x /tmp/stubs/forgejo; mv /tmp/stubs/forgejo /usr/local/bin/      # where the script installs it
sed $SITE core/provision-forgejo.sh > /tmp/p.sh
check "provisioning works with the PATH of 'pct exec'" env PATH=/tmp/stubs:/sbin:/bin:/usr/sbin:/usr/bin bash /tmp/p.sh
refute "no command for 'pct exec' relies on /usr/local/bin being in PATH" \
    grep -rnE 'pct exec.* (wg-add-peer|-- forgejo)' core /repo/docs/09-core-services.md
# Forgejo may not write to app.ini, so every secret must be there already
for k in SECRET_KEY INTERNAL_TOKEN JWT_SECRET; do check "app.ini has $k" grep -qE "^$k = $k-[0-9]+" /etc/forgejo/app.ini; done
check "app.ini is not world-readable" test "$(stat -c %a /etc/forgejo/app.ini)" = 640
cp /etc/forgejo/app.ini /tmp/app.ini
check "a re-run works" prov forgejo
check "and keeps the secrets" cmp /tmp/app.ini /etc/forgejo/app.ini
refute "a server that does not come up is an error" env FAIL_ON='curl .*:3000' bash /tmp/p.sh

echo "== WireGuard clients"
mkdir -p /etc/wireguard; for c in wg wg-quick qrencode; do cp /tmp/stubs/_record /tmp/stubs/$c; done
printf '[Interface]\nAddress = 10.8.0.1/24\n' > /etc/wireguard/wg0.conf; echo KEY > /etc/wireguard/server.pub
params() { printf 'WG_NET="10.8.0.0/24"\nWG_ENDPOINT="%s"\nCLIENT_DNS="10.0.0.5"\nLAN_NET="10.0.0.0/24"\n' "$1" > /etc/wireguard/params; }
params ""; refute "without an endpoint no client is made" bash core/wg-add-peer phone
params h.example:51820
refute "nor while the VPN is down" env FAIL_ON='wg show' bash core/wg-add-peer phone
refute "and nothing is left behind" grep -q Peer /etc/wireguard/wg0.conf
check "then it works" bash core/wg-add-peer phone
check "a second client gets its own address" bash core/wg-add-peer laptop
check "namely the next one" grep -q '10.8.0.3/32' /root/wg-clients/laptop.conf

echo "== Uptime Kuma"
rm /tmp/stubs/git /tmp/stubs/npm
cat > /tmp/stubs/git <<'EOF'
#!/bin/bash
echo "git $*" >> "$CALLS"; mkdir -p "${@: -1}/dist"; touch "${@: -1}/dist/index.html"
EOF
cp /tmp/stubs/_record /tmp/stubs/npm; chmod +x /tmp/stubs/git
sed $SITE core/provision-kuma.sh > /tmp/k.sh
refute "an interrupted installation is an error" env FAIL_ON='npm (ci|run setup)' bash /tmp/k.sh
: > "$CALLS"; mkdir -p /var/lib/uptime-kuma; echo data > /var/lib/uptime-kuma/kuma.db
check "the next run succeeds" bash /tmp/k.sh
check "because it installs again" called 'npm ci'
check "a fixed version is checked out" called 'git clone .*-b [0-9]+\.[0-9]+\.[0-9]+ '
check "monitors and history are kept" grep -q data /var/lib/uptime-kuma/kuma.db
check "user kuma may send pings" grep -q '0 65535' /etc/sysctl.d/99-ping.conf
: > "$CALLS"; check "a re-run succeeds" bash /tmp/k.sh; refute "and does not install again" called 'npm ci'

echo "== ntfy"
mkdir -p /etc/ntfy; groupadd ntfy
cat > /tmp/stubs/ntfy <<'EOF'
#!/bin/bash
case "$1 $2" in "token generate") echo "tk_$RANDOM$RANDOM" ;;
  "user hash") read -r a; read -r b; [[ -n "$a" && "$a" == "$b" ]] || exit 1; printf 'password: \nconfirm: \n$2a$10$%053d\n' "$RANDOM" ;; esac
EOF
chmod +x /tmp/stubs/ntfy
check "provisioning works" prov ntfy
check "the owner's password is shown" said "owner / $(cat /root/owner.password)"
Y=/etc/ntfy/server.yml
check "nobody gets in without a login" grep -q '^auth-default-access: deny-all' $Y
check "aiops can only write, only to its topic" grep -q '"aiops:cluster:write-only"' $Y
check "its token is where script 18 looks" grep -q "\"aiops:$(cat /root/aiops.token)\"" $Y
check "the configuration is valid YAML" python3 -c "
import yaml; d=yaml.safe_load(open('$Y'))
assert [u.split(':')[0] for u in d['auth-users']]==['owner','kuma','aiops','aiops-exec','button'] and all('\$2a\$' in u for u in d['auth-users'])
assert [a for a in d['auth-access'] if 'reply' in a]==['aiops-exec:cluster-reply:read-only','button:cluster-reply:write-only'], d['auth-access']"
check "secrets are private" test "$(stat -c %a /root/aiops.token /root/kuma.token /root/owner.password $Y | tr '\n' ' ')" = "600 600 600 640 "
cat /root/*.token /root/owner.password > /tmp/before
check "a re-run works" prov ntfy
refute "the password is not shown again" said 'owner /'
check "and nothing changes for the clients" bash -c 'cat /root/*.token /root/owner.password | cmp - /tmp/before'

echo "== AdGuard"
mkdir -p /opt/AdGuardHome; echo settings > /opt/AdGuardHome/AdGuardHome.yaml
check "a re-run works" prov adguard
check "and keeps the settings" grep -q settings /opt/AdGuardHome/AdGuardHome.yaml

echo "== VM bootstraps"
useradd cloud 2>/dev/null; export SUDO_USER=cloud
vm() { # a VM directory as deploy-guest.sh leaves it, without real disks and apt
    cp -r /repo/$1 /tmp/$1 && cd /tmp/$1 || return 1
    { cat /repo/scripts/guest-lib.sh; echo 'guest_init() { source ./site.env; LOGIN_USER=cloud; }
install_docker() { echo install_docker >> "$CALLS"; }; setup_data_disk() { echo "data_disk $1" >> "$CALLS"; }'; } > guest-lib.sh
    printf 'TIMEZONE=Europe/Madrid\nDOMAIN=home.lan\nAIOPS_IP=10.0.0.15\nWAZUH_VERSION=%s\n' 4.14.6 > site.env
}
rm /tmp/stubs/curl; cat > /tmp/stubs/curl <<'EOF'
#!/bin/bash
[[ -n "${FAIL_ON:-}" && "curl $*" =~ $FAIL_ON ]] && exit 22
o="${3}"; case "$*" in *example.env*) printf 'UPLOAD_LOCATION=./library\n# TZ=Etc/UTC\nDB_PASSWORD=postgres\n' > "$o" ;; *) echo "services: {}" > "$o" ;; esac
EOF
chmod +x /tmp/stubs/curl
vm photos
refute "a failing download is an error" env FAIL_ON=example.env bash bootstrap.sh
refute "and leaves no half .env" test -e .env
check "the next run completes" bash bootstrap.sh
check "photos go to the data disk" grep -qx 'UPLOAD_LOCATION=/mnt/photos/library' .env
refute "the default database password is gone" grep -qx 'DB_PASSWORD=postgres' .env
check "time zone is set" grep -qx 'TZ=Europe/Madrid' .env
cp .env /tmp/env1; check "a re-run works" bash bootstrap.sh; check "and keeps .env" cmp .env /tmp/env1

: > "$CALLS"; vm wazuh
cat > /tmp/stubs/git <<'EOF'
#!/bin/bash
echo "git $*" >> "$CALLS"; mkdir -p "${@: -1}/single-node"; cp -r /tmp/wz/. "${@: -1}/single-node/"
EOF
# The parts of wazuh-docker 4.14 that hold passwords, as upstream ships them.
mkdir -p /tmp/wz/config/{wazuh_indexer,wazuh_dashboard}
cat > /tmp/wz/docker-compose.yml <<'EOF'
    image: wazuh/wazuh-manager:4.14.6
      - "55000:55000"
      - INDEXER_PASSWORD=SecretPassword
      - API_PASSWORD=MyS3cr37P450r.*-
      - "9200:9200"
      - INDEXER_PASSWORD=SecretPassword
      - DASHBOARD_PASSWORD=kibanaserver
      - API_PASSWORD=MyS3cr37P450r.*-
EOF
echo '      password: "MyS3cr37P450r.*-"' > /tmp/wz/config/wazuh_dashboard/wazuh.yml
{ printf '%s\n' --- _meta: '  type: "internalusers"' ''; for u in admin kibanaserver kibanaro logstash readall snapshotrestore; do printf '%s:\n  hash: "$2y$12$public"\n  backend_roles:\n  - "%s"\n\n' $u $u; done; } > /tmp/wz/config/wazuh_indexer/internal_users.yml
printf '#!/bin/sh\nread p; echo "x:\\$2y\\$12\\$hash-of-$p"\n' > /tmp/stubs/htpasswd; chmod +x /tmp/stubs/htpasswd
refute "a failing certificate generator is an error" env FAIL_ON='docker compose -f generate' bash bootstrap.sh
refute "Wazuh is not started without certificates" called 'docker compose up'
check "the next run completes" bash bootstrap.sh
W=wazuh-docker/single-node
refute "no public password is left" grep -rE 'SecretPassword|MyS3cr37|PASSWORD=kibanaserver|12.public' $W
refute "the unused accounts are gone" grep -rE '^(kibanaro|logstash|readall|snapshotrestore):' $W
check "the admin's hash belongs to the password in .env" grep -qF "hash-of-$(sed -n 's/^WAZUH_ADMIN_PASSWORD=//p' .env)\"" $W/config/wazuh_indexer/internal_users.yml
check "internal ports stay inside" test "$(grep -c '"127.0.0.1:' $W/docker-compose.yml)" -eq 2
check "passwords are private" test "$(stat -c %a .env wazuh-docker | tr '\n' ' ')" = "600 700 "
pw="$(cat .env)"; fk="$(cat feed.key)"
check "and starts the stack" called 'docker compose up -d'
check "with the alert feed: valid, read-only, without rights, at Wazuh's own version" python3 -c "
import yaml; d=yaml.safe_load(open('$W/docker-compose.override.yml'))['services']; f=d['alert-feed']
assert f['image']=='wazuh/wazuh-manager:4.14.6' and f['read_only'] and f['cap_drop']==['ALL'] and f['user']=='999:999' and f['environment']['ALLOW']=='10.0.0.15', f
assert f['volumes'][0]=='wazuh_logs:/logs:ro' and all(v.endswith(':ro') for v in f['volumes']+d['wazuh.manager']['volumes']), f"
check "the files it mounts exist" bash -c "cd $W; grep -oE '\.\./\.\./[a-z_.-]+' docker-compose.override.yml | sort -u | xargs ls"
check "its key is long, and private" bash -c '[[ "$(stat -c %a feed.key)" == 400 && "$(wc -c < feed.key)" == 49 ]]'
check "the data disk is mounted before Docker is installed" test "$(grep -m1 -E 'data_disk|install_docker' "$CALLS")" = "data_disk /var/lib/docker"
mkdir -p wazuh-docker/single-node/config/wazuh_indexer_ssl_certs; touch wazuh-docker/single-node/config/wazuh_indexer_ssl_certs/root-ca-manager.key
: > "$CALLS"; sed -i s/4.14.6/4.14.12/ site.env
check "a re-run works" bash bootstrap.sh
check "a version change is pointed out, not half applied" said 'Upgrade it by hand'
check "and the passwords are kept" test "$(cat .env)" = "$pw"
check "the feed keeps its key, and the version that runs" test "$(cat feed.key)" = "$fk" -a "$(grep -c manager:4.14.6 $W/docker-compose.override.yml)" -eq 1
refute "the certificates are kept" called generate-indexer-certs
finish

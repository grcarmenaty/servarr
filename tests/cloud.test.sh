#!/usr/bin/env bash
# shellcheck shell=bash
# cloud/data and cloud/app: what the bootstraps write, on another subnet and
# domain than the defaults, first run and re-run; the bank import script.
source /repo/tests/lib.sh
for c in timedatectl exportfs blkid mount mountpoint iptables iptables-restore; do cp /tmp/stubs/_record "/tmp/stubs/$c"; done
export OUT_blkid=1234-abcd
# Records like the others, keeps the SQL it is given, plays initdb.sh.
cat > /tmp/stubs/docker <<'STUB'
#!/usr/bin/env bash
echo "$FAKE_NODE docker $*" >> "$CALLS"
if [[ -n "${FAIL_ON:-}" && "docker $*" =~ $FAIL_ON ]]; then exit 1; fi
case "$*" in
    *"exec -T db psql"*to_regclass*) cat /tmp/has-guac 2>/dev/null ;;
    *"exec -T db psql"*) cat >> /tmp/sql ;;
    logs*) cat /tmp/importer.log ;;
    *initdb.sh*) echo "CREATE TABLE guacamole_user ();"; echo x > /tmp/has-guac ;;
esac
exit 0
STUB
chmod +x /tmp/stubs/*
groupadd docker; useradd -m -u 1000 cloud
export SUDO_USER=cloud DATA_DISK=/tmp/disk
mknod "$DATA_DISK" b 7 99

put() { # put <source> <name in the VM> <guest name>: what deploy-guest.sh does
    mkdir -p "/home/cloud/$2" && cp -r "/repo/cloud/$1/." /repo/scripts/guest-lib.sh "/home/cloud/$2/" && cd "/home/cloud/$2" || exit 1
    printf '%s\n' DOMAIN=example.net TIMEZONE=Europe/Madrid LAN_CIDR=192.168.7.0/24 CADDY_IP=192.168.7.6 \
        CLOUDDATA_IP=192.168.7.22 CLOUD1_IP=192.168.7.23 CLOUD2_IP=192.168.7.24 AI_IP=192.168.7.27 "GUEST_NAME=$3" > site.env
}
val() { sed -n "s/^$1=//p" .env; }
owner() { [[ "$(stat -c %u "$1")" == "$2" ]]; }

echo "- static"
refute "no address or domain is hard-coded" grep -rnE '10\.0\.0\.[0-9]|home\.lan' /repo/cloud
refute "no script sources .env" grep -rnE '(source|\.) +(\./)?\.env' /repo/cloud
refute "images whose data an upgrade changes are pinned" bash -c \
    "grep -hE '^ *image:' /repo/cloud/*/docker-compose.yml | grep -E ':(latest|release|main)( |\$)' | grep -vE 'searxng|karakeep-chrome'"
check "every variable in the compose files is one that bootstrap or cluster.env provides" bash -c '
    for d in data app; do
        for v in $(grep -oE "\\$\{[A-Z0-9_]+" /repo/cloud/$d/docker-compose.yml | tr -d "\${" | sort -u); do
            grep -q "^$v=" /repo/cloud/$d/.env.example || grep -qE "^$v=|_PASSWORD" <<<"$v=" && continue
            grep -q "^$v=" /repo/scripts/deploy-guest.sh || [[ $v == TZ ]] || { echo "$d: $v"; exit 1; }
        done
    done'

check "the ports that db-firewall.sh guards are IPv4 only" bash -c '
    for p in 5432 6379 8081; do grep -qE "^ +- \"0\.0\.0\.0:$p:" /repo/cloud/data/docker-compose.yml || { echo "$p"; exit 1; }; done'
check "ArchiveBox does not send addresses to archive.org" grep -q 'SAVE_ARCHIVE_DOT_ORG: "False"' /repo/cloud/data/docker-compose.yml
check "SearXNG has the contact that Wikipedia requires" grep -q 'SEARXNG_CONTACT_URL: http' /repo/cloud/data/docker-compose.yml
# status.php after an upgrade that was cut off, and of a good server
cat > /tmp/health.py <<'PY'
import yaml, subprocess
test = yaml.safe_load(open("/repo/cloud/app/docker-compose.yml"))["services"]["nextcloud"]["healthcheck"]["test"][1]
def ok(m, u): return subprocess.run(["sh", "-c", test.replace("curl -fsS http://localhost/status.php",
    'echo \'{"installed":true,"maintenance":%s,"needsDbUpgrade":%s,"version":"35.0.4.3"}\'' % (m, u))]).returncode == 0
assert ok("false", "false") and not ok("true", "true") and not ok("false", "true")
PY
check "a half-finished Nextcloud upgrade is not healthy" python3 /tmp/health.py

echo "- cloud-data"
put data cloud-data cloud-data
check "bootstrap runs" bash bootstrap.sh
refute "no placeholder is left in .env" grep -n '=CHANGE-ME' .env
check "deploy-guest.sh finds the three shared passwords" test "$(grep -cE '^(POSTGRES|REDIS|NEXTCLOUD_ADMIN)_PASSWORD=.{20,}' .env)" -eq 3
check "the superuser has its own password" test "$(val POSTGRES_SUPERUSER_PASSWORD)" != "$(val POSTGRES_PASSWORD)"
check "Firefly's key is exactly 32 characters" test "$(val FIREFLY_APP_KEY | tr -d '\n' | wc -c)" -eq 32
check "Homebox's pepper is at least 32" test "$(val HOMEBOX_API_KEY_PEPPER | wc -c)" -gt 32
check ".env is private" test "$(stat -c '%U %a' .env)" = "cloud 600"
check "app data is on the data disk" test "$(val CONFIG_ROOT)" = /mnt/clouddata/config
C=/mnt/clouddata/config
check "Firefly can store uploads" owner $C/firefly/upload 33
check "Paperless can write" owner /mnt/clouddata/paperless/media 1000
check "Nextcloud can write" owner /mnt/clouddata/nextcloud/data 33
check "other users of the VM cannot read Nextcloud's files" test "$(stat -c %a /mnt/clouddata/nextcloud/data)" = 770
check "SearXNG keeps html and adds json" bash -c "grep -A3 formats: $C/searxng/settings.yml | grep -q html && grep -q json $C/searxng/settings.yml"
check "Element uses https" grep -q '"https://matrix.example.net"' $C/element/config.json
check "NFS goes to the two servers of this network" grep -qE '192\.168\.7\.23\(.*192\.168\.7\.24\(' /etc/exports.d/nextcloud.exports
for db in nextcloud firefly paperless guacamole; do check "database $db is created" grep -q "CREATE DATABASE $db OWNER $db" /tmp/sql; done
check "Nextcloud's role gets the password the servers use" grep -qF "ALTER ROLE nextcloud LOGIN PASSWORD '$(val POSTGRES_PASSWORD)'" /tmp/sql
refute "no role is a superuser" grep -qi SUPERUSER /tmp/sql
check "Guacamole's tables are loaded" grep -q "CREATE TABLE guacamole_user" /tmp/sql
check "logs are rotated" grep -q max-size /etc/docker/daemon.json
check "the firewall rules start with Docker" called 'systemctl enable cloud-db-firewall'
check "Firefly's own daily job runs" grep -q "firefly-iii:cron" /etc/systemd/system/bank-import.service
check "the bank import has a timer" called 'systemctl enable --now bank-import.timer'

echo "- cloud-data again, after edits"
sed -i 's/^KARAKEEP_DISABLE_SIGNUPS=.*/KARAKEEP_DISABLE_SIGNUPS=true/; /^HOMEBOX_API_KEY_PEPPER=/d; s/^PAPERLESS_OCR_LANGUAGES=.*/PAPERLESS_OCR_LANGUAGES=por cat/' .env
before="$(val POSTGRES_PASSWORD) $(val FIREFLY_APP_KEY) $(val BOOKSTACK_APP_KEY)"; echo "# mine" >> $C/searxng/settings.yml
: > /tmp/sql; sed -i 's/CLOUD2_IP=.*/CLOUD2_IP=192.168.7.99/' site.env
check "re-run succeeds" bash bootstrap.sh
check "secrets are kept" test "$before" = "$(val POSTGRES_PASSWORD) $(val FIREFLY_APP_KEY) $(val BOOKSTACK_APP_KEY)"
check "own settings are kept" test "$(val KARAKEEP_DISABLE_SIGNUPS)" = true
check "a secret that a newer version adds is generated" test "$(val HOMEBOX_API_KEY_PEPPER | wc -c)" -gt 32
check "own SearXNG settings are kept" grep -q '# mine' $C/searxng/settings.yml
check "databases are ensured on every run" grep -q "CREATE DATABASE paperless" /tmp/sql
refute "Guacamole's tables are loaded only once" grep -q "CREATE TABLE" /tmp/sql
check "a changed address replaces the old one" bash -c 'grep -q 7.99 /etc/exports.d/nextcloud.exports && ! grep -q 7.24 /etc/exports.d/nextcloud.exports'

echo "- database firewall"
printf '#!/bin/sh\necho "iptables-restore $*" >> $CALLS; cat > /tmp/rules\n' > /tmp/stubs/iptables-restore
check "it runs with a value with spaces in .env" bash db-firewall.sh
check "both servers are let in, the rest is dropped" test "$(grep -c 'CLOUD-DB.*RETURN' /tmp/rules)$(grep -c 'CLOUD-DB.*DROP' /tmp/rules)" = 21
check "only Caddy reaches the bank importer" test "$(grep -c 'CLOUD-IMPORTER -s 192.168.7.6 -j RETURN' /tmp/rules)$(grep -c 'CLOUD-IMPORTER -j DROP' /tmp/rules)" = 11
check "Caddy asks for a password there" bash -c "sed -n '/money-import/,/^}/p' /repo/scripts/core/Caddyfile | grep -q basic_auth"

echo "- bank import"
cat > /tmp/importer.py <<'PY'
import http.server, os
class H(http.server.BaseHTTPRequestHandler):
    def reply(s, code, body): s.send_response(code); s.end_headers(); s.wfile.write(body.encode())
    def do_GET(s): s.reply(405, "Method Not Allowed")
    def do_POST(s):
        body = s.rfile.read(int(s.headers["Content-Length"])).decode()
        open("/tmp/post", "w").write(s.path + "\n" + body)
        s.reply(*eval(open("/tmp/answer").read()))
    def log_message(s, *a): pass
http.server.HTTPServer(("127.0.0.1", 8081), H).serve_forever()
PY
echo '200, "{\"message\":\"ok\"}"' > /tmp/answer
: > /tmp/importer.log; python3 /tmp/importer.py & sleep 1
check "without saved configurations it does nothing" bash bank-import.sh
refute "and calls nobody" test -e /tmp/post
echo '{}' > $C/firefly-importer/import/bank.json
check "it runs although .env has values with spaces" bash bank-import.sh
check "it posts the secret in the body" grep -qx "directory=%2Fimport&secret=$(val AUTO_IMPORT_SECRET)" /tmp/post
check "and not in the address" bash -c '! head -1 /tmp/post | grep -q secret'
echo 'x production.ERROR: Duplicate of transaction #2.' > /tmp/importer.log
check "duplicates are not an error" bash bank-import.sh
printf 'x production.ERROR: %s\n' '[a] Zero transactions!' 'No transactions in array, there is nothing to import.' > /tmp/importer.log
check "an account without new transactions is not an error" bash bank-import.sh
echo 'x production.ERROR: consent expired' >> /tmp/importer.log
refute "a bank that refuses makes it fail, although the answer is 200" bash bank-import.sh
check "and the reason is shown" said 'consent expired'
: > /tmp/importer.log
echo '500, "<p class=\"text-danger\">\n  Cannot connect to Firefly\n</p>"' > /tmp/answer
refute "a server error makes it fail" bash bank-import.sh
check "and the reason is shown" said 'Cannot connect to Firefly'
echo '200, "{\"error\":\"No files found.\"}"' > /tmp/answer
refute "an error with status 200 makes it fail too" bash bank-import.sh

echo "- Taiga"
mkdir -p /opt/taiga-docker/.git    # as if cloned
printf '%s\n' 'TAIGA_DOMAIN=localhost:9000' 'SECRET_KEY="taiga-secret-key"  # change it' 'POSTGRES_PASSWORD=taiga' 'EMAIL_DEFAULT_FROM=changeme@example.com' > /opt/taiga-docker/.env
tval() { sed -n "s/^$1=//p" /opt/taiga-docker/.env; }
check "setup-taiga.sh runs" bash setup-taiga.sh
refute "no default secret is left" grep -qE 'taiga-secret-key|PASSWORD=taiga$' /opt/taiga-docker/.env
O=/opt/taiga-docker/docker-compose.override.yml
check "the admin login works over http" bash -c "grep -A4 'taiga-back:' $O | grep -q 'SESSION_COOKIE_SECURE: \"False\", CSRF_COOKIE_SECURE: \"False\"'"
key="$(tval SECRET_KEY)"; sed -i 's/^EMAIL_DEFAULT_FROM=.*/EMAIL_DEFAULT_FROM=me@mail.example/' /opt/taiga-docker/.env
sed -i 's/^DOMAIN=.*/DOMAIN=other.net/' .env
check "it runs again after a change of DOMAIN" bash setup-taiga.sh
check "the domain changes, secrets and mail settings stay" test "$(tval TAIGA_DOMAIN) $(tval SECRET_KEY) $(tval EMAIL_DEFAULT_FROM)" = "taiga.other.net $key me@mail.example"

echo "- cloud1 and cloud2"
mkdir -p /mnt/nextcloud/html /mnt/nextcloud/data
shared=(POSTGRES_PASSWORD=aaa REDIS_PASSWORD=bbb NEXTCLOUD_ADMIN_PASSWORD=ccc)
put app cloud-app cloud1; printf '%s\n' "${shared[@]}" >> site.env
check "cloud1: bootstrap runs" env FAIL_ON=mountpoint bash bootstrap.sh
check "the share is mounted" called 'mount /mnt/nextcloud'
check "Docker waits for the share at boot" grep -q 'RequiresMountsFor=/mnt/nextcloud' /etc/systemd/system/docker.service.d/nextcloud-share.conf
check "the passwords arrive by themselves" test "$(val POSTGRES_PASSWORD)$(val REDIS_PASSWORD)$(val NEXTCLOUD_ADMIN_PASSWORD)" = aaabbbccc
check "the address comes from cluster.env" grep -q '^192.168.7.22:/mnt/clouddata/nextcloud /mnt/nextcloud nfs4 ' /etc/fstab
check "cloud1 runs the background jobs" test "$(val COMPOSE_PROFILES)" = cron
sed -i 's/CLOUDDATA_IP=.*/CLOUDDATA_IP=192.168.7.50/; s/=aaa/=new/' site.env
check "re-run succeeds" bash bootstrap.sh
check "a changed address replaces the mount" test "$(grep -c /mnt/nextcloud /etc/fstab) $(grep -c 7.50 /etc/fstab)" = "1 1"
check "a changed password is taken over" test "$(val POSTGRES_PASSWORD)" = new
check "Nextcloud reads address and password from there, not from its config.php" \
    bash -c "grep -q \"'dbhost' => 'POSTGRES_HOST', 'dbpassword' => 'POSTGRES_PASSWORD'\" nextcloud/site.config.php"
# /proc/mounts cannot be faked in a container, so let the script read a file.
sed -i 's|/proc/mounts|/tmp/mounts|' bootstrap.sh; echo "192.168.7.50:/mnt/clouddata/nextcloud /mnt/nextcloud nfs4 rw 0 0" > /tmp/mounts
check "with an unchanged address a mounted share needs no reboot" bash bootstrap.sh
sed -i 's/CLOUDDATA_IP=.*/CLOUDDATA_IP=192.168.7.51/' site.env
check "with a changed one it asks for a reboot" bash -c 'bash bootstrap.sh; [[ $? -eq 75 ]]'
check "and then succeeds" bash bootstrap.sh
rm -rf /home/cloud/cloud-app; put app cloud-app cloud2; printf '%s\n' "${shared[@]}" >> site.env
check "cloud2: bootstrap runs" bash bootstrap.sh
check "cloud2 does not run the background jobs" test -z "$(val COMPOSE_PROFILES)"
rm -rf /home/cloud/cloud-app; put app cloud-app cloud2
refute "missing passwords stop the deploy" bash bootstrap.sh
refute "a failing mount stops the deploy" env FAIL_ON='mount' bash bootstrap.sh
finish

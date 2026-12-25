#!/usr/bin/env bash
# shellcheck shell=bash
# servarr/: which compose files bootstrap.sh selects (never torrents without a
# VPN by accident), folder owners, first configs, re-runs; setup-samba.sh.
source /repo/tests/lib.sh
for c in timedatectl blkid mount mountpoint testparm; do cp /tmp/stubs/_record "/tmp/stubs/$c"; done
export OUT_blkid=1234-abcd
cat > /tmp/stubs/docker <<'STUB'
#!/usr/bin/env bash
echo "$FAKE_NODE docker $*" >> "$CALLS"
[[ "$*" == *nzbget.conf ]] && printf 'MainDir=/config\nDestDir=/downloads/completed\nInterDir=/downloads/intermediate\nControlPassword=tegbzn6789\nCategory1.Name=Movies\nCategory2.Name=Series\nCategory10.Name=x\nUMask=1000\n'
exit 0
STUB
cat > /tmp/stubs/pdbedit <<'STUB'
#!/usr/bin/env bash
cat /tmp/smbusers 2>/dev/null; true
STUB
cat > /tmp/stubs/smbpasswd <<'STUB'
#!/usr/bin/env bash
echo "$FAKE_NODE smbpasswd $*" >> "$CALLS"; echo "$2:1000:" >> /tmp/smbusers
STUB
chmod +x /tmp/stubs/*
groupadd docker; useradd -m -u 1000 other; useradd -m -u 1001 media   # not uid 1000, to see who gets it
export SUDO_USER=media DATA_DISK=/tmp/disk
mknod "$DATA_DISK" b 7 99
V=/home/media/servarr; C=/opt/servarr/config; D=/mnt/data
mkdir -p "$V" && cp -r /repo/servarr/. /repo/scripts/guest-lib.sh "$V/" && cd "$V" || exit 1
printf '%s\n' DOMAIN=example.net TIMEZONE=Europe/Madrid LAN_CIDR=192.168.7.0/24 GUEST_NAME=servarr MEDIA_ON=ceph NAS_MEDIA=192.168.7.30:/tank/media > site.env
val() { sed -n "s/^$1=//p" .env; }
owner() { [[ "$(stat -c %U "$1")" == "$2" ]]; }
setting() { sed -i "s|^$1=.*|$1=$2|" .env; }
files() { [[ "$(val COMPOSE_FILE)" == "$1" ]]; }

echo "- static"
refute "no address or domain is hard-coded" grep -rnE '10\.0\.0\.[0-9]|home\.lan' /repo/servarr
refute "no script sources .env" grep -rnE '(source|\.) +(\./)?\.env' /repo/servarr
check "every compose variable has a value in .env or site.env" bash -c '
    for v in $(grep -vhE "^ *#" /repo/servarr/docker-compose*.yml | grep -oE "\\$\{[A-Z0-9_]+" | tr -d "\${" | sort -u); do
        grep -qE "^$v=" /repo/servarr/.env.example site.env || [[ $v == TZ ]] || { echo "missing: $v"; exit 1; }
    done'
check "compose files: qBittorrent only with a VPN or in the no-vpn file" python3 - <<'PY'
import yaml
S = {n: yaml.safe_load(open(f"/repo/servarr/docker-compose{n}.yml"))["services"] for n in ("", ".vpn", ".no-vpn", ".extras")}
assert "qbittorrent" not in S[""] and "qbittorrent" not in S[".extras"]
q, g = S[".vpn"]["qbittorrent"], S[".vpn"]["gluetun"]
assert q["network_mode"] == "service:gluetun" and "ports" not in q
# required: False: a dead VPN must not make compose skip RomM and other waiting apps
assert q["depends_on"]["gluetun"] == {"condition": "service_healthy", "restart": True, "required": False}
assert g["environment"]["PORT_FORWARD_ONLY"] == "on"    # P2P servers, also without port forwarding
n = S[".no-vpn"]["qbittorrent"]                   # listens on the port that is published
assert f'{n["environment"]["TORRENTING_PORT"]}:6881' in n["ports"] and n["environment"]["TORRENTING_PORT"] == "6881"
assert "ports" not in S[""]["flaresolverr"]       # has no login
assert "healthcheck" not in g                     # the image has the right one
assert "qbittorrent" in g["networks"]["default"]["aliases"]
assert S[""]["romm"]["volumes"][-1].split()[0].endswith("media/roms:/romm/library/roms")
for n in S:                                       # apps that convert their data
    for name, s in S[n].items():
        if name in "gluetun jellyfin audiobookshelf kavita seerr ersatztv romm romm-db vaultwarden recyclarr".split():
            assert not s["image"].endswith(":latest"), name
for name, dirs in {"audiobookshelf": 2, "recyclarr": 1, "romm": 4}.items():
    assert S[""][name]["user"]
PY

echo "- first run"
check "bootstrap" bash bootstrap.sh
check "says that torrents are off" said 'qBittorrent stays off'
check "no key: no torrent client" files docker-compose.yml
check "log rotation" grep -q max-size /etc/docker/daemon.json
check "values from cluster.env" test "$(val DOMAIN) $(val LAN_CIDR) $(val TZ)" = "example.net 192.168.7.0/24 Europe/Madrid"
check "PUID is the login user" test "$(val PUID)" = 1001
refute "no placeholder is left" grep -n CHANGE-ME .env
check ".env is private" test "$(stat -c '%a %U' .env)" = "600 media"
for d in $C/audiobookshelf $C/audiobookshelf-metadata $C/recyclarr $C/kapowarr $C/romm/config $C/romm/assets $C/qbittorrent/qBittorrent $D/sync $D/media/roms $D/cache/jellyfin; do
    check "$d belongs to media" owner "$d" media
done
check "Seerr's folder belongs to uid 1000" owner $C/seerr other
check "qBittorrent saves to the data disk" grep -qxF 'Session\DefaultSavePath=/data/torrents' $C/qbittorrent/qBittorrent/qBittorrent.conf
check "gluetun may set its port" grep -qxF 'WebUI\LocalHostAuth=false' $C/qbittorrent/qBittorrent/qBittorrent.conf
check "categories are valid JSON" python3 -c "import json; assert json.load(open('$C/qbittorrent/qBittorrent/categories.json'))['tv']['save_path']=='/data/torrents/tv'"
N=$C/nzbget/nzbget.conf
check "NZBGet saves to the data disk" bash -c "grep -qx DestDir=/data/usenet/completed $N && grep -qx InterDir=/data/usenet/intermediate $N"
check "NZBGet has our categories" bash -c "grep -qx Category1.Name=movies $N && grep -qx Category2.Name=tv $N && grep -qx Category10.Name=x $N"
check "NZBGet has a generated password" grep -qx "ControlPassword=$(val NZBGET_INITIAL_PASSWORD)" $N
check "NZBGet's config is private" test "$(stat -c '%a %U' $N)" = "600 media"

echo "- re-run"
mkdir -p $C/romm-db; touch $C/romm-db/ibdata1 $D/media/movies/film.mkv; chown -R 999 $C/romm-db; chown 0 $D/media/movies/film.mkv
echo changed >> $N; before="$(val ROMM_DB_PASSWORD)"; setting PROTON_COUNTRIES "Netherlands,United Kingdom"
check "bootstrap again" bash bootstrap.sh
check "the running database keeps its owner" bash -c "[[ \$(stat -c %u $C/romm-db $C/romm-db/ibdata1 | sort -u) == 999 ]]"
check "media files are not chowned" owner $D/media/movies/film.mkv root
check "passwords stay" test "$(val ROMM_DB_PASSWORD)" = "$before"
check "a value with a space survives" test "$(val PROTON_COUNTRIES)" = "Netherlands,United Kingdom"
check "app settings stay" grep -qx changed $N

echo "- which compose files"
K="$(head -c 32 /dev/zero | base64)"
setting ALLOW_TORRENTS_WITHOUT_VPN yes; check "allowed without VPN" bash bootstrap.sh
check "uses the no-vpn file" files docker-compose.yml:docker-compose.no-vpn.yml
setting PROTON_WG_PRIVATE_KEY "$K"; setting ENABLE_EXTRAS yes; check "key and extras" bash bootstrap.sh
check "the key wins over the permission" files docker-compose.yml:docker-compose.vpn.yml:docker-compose.extras.yml
touch docker-compose.override.yml; bash bootstrap.sh >/dev/null 2>&1
check "an override file comes last" files docker-compose.yml:docker-compose.vpn.yml:docker-compose.extras.yml:docker-compose.override.yml
rm docker-compose.override.yml
setting PROTON_WG_PRIVATE_KEY "'$K'"; refute "a mangled key is refused" bash bootstrap.sh
check "and the message says so" said 'not a WireGuard key'
setting PROTON_WG_PRIVATE_KEY ""; setting ALLOW_TORRENTS_WITHOUT_VPN no; setting ENABLE_EXTRAS no
bash bootstrap.sh >/dev/null 2>&1; check "removing the key stops torrents" files docker-compose.yml

echo "- media on the NAS"
sed -i 's/^MEDIA_ON=.*/MEDIA_ON=nas/' site.env
check "bootstrap with the NAS" env OUT_mountpoint= bash bootstrap.sh
check "the share is mounted where the media was" grep -q '^192.168.7.30:/tank/media /mnt/data nfs4 ' /etc/fstab
check "Docker waits for it" grep -qx 'RequiresMountsFor=/mnt/data' /etc/systemd/system/docker.service.d/nfs-share.conf
check "caches stay on the cluster's own disk" test "$(val CACHE_ROOT) $(val DATA_ROOT)" = "/mnt/cache /mnt/data"
check "and their folders exist" owner /mnt/cache/jellyfin media
refute "NAS off: no apps on the system disk" env FAIL_ON='mount' bash bootstrap.sh

echo "- samba"
mkdir -p /etc/samba; printf '[homes]\n   browseable = no\n' > /etc/samba/smb.conf; : > "$CALLS"
check "setup-samba" bash setup-samba.sh
check "asks for the password" called 'smbpasswd -a media'
check "shares the media folder" bash -c "grep -qx '   path = $D/media' /etc/samba/smb.conf && grep -qx '   force user = media' /etc/samba/smb.conf"
refute "home directories (with .env) are not shared" grep -q '^\[homes\]' /etc/samba/smb.conf
cp /etc/samba/smb.conf /tmp/smb1; : > "$CALLS"
check "setup-samba again" bash setup-samba.sh
refute "does not ask again" called smbpasswd
check "same config" cmp /tmp/smb1 /etc/samba/smb.conf
refute "not as plain root" env SUDO_USER= bash setup-samba.sh
finish

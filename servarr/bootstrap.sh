#!/usr/bin/env bash
# Set up the servarr VM (docs/08): media disk, folders, .env, first configs of
# the download clients. Run through scripts/deploy-guest.sh servarr. Safe to
# re-run, and needed after a change of the VPN or extras settings in .env.

cd "$(dirname "$0")" || exit 1
source ./guest-lib.sh
guest_init
if [[ "$MEDIA_ON" == nas ]]; then
    setup_data_disk /mnt/cache
    mount_nfs "$NAS_MEDIA" /mnt/data "the NAS on and set up (40-setup-nas.sh)"
    cache=/mnt/cache
else
    setup_data_disk /mnt/data
    cache=/mnt/data/cache
fi

install_docker

# ── .env ─────────────────────────────────────────────────────────────────
env_init
env_set PUID "$(id -u "$LOGIN_USER")"
env_set PGID "$(id -g "$LOGIN_USER")"
env_secret ROMM_DB_PASSWORD 32
env_secret ROMM_AUTH_SECRET_KEY 64
env_secret RECYCLARR_API_KEY 64
env_secret NZBGET_INITIAL_PASSWORD 24
CONFIG="$(env_get CONFIG_ROOT)"
DATA="$(env_get DATA_ROOT)"
env_set CACHE_ROOT "$cache"

# Which compose files apply. In .env, so that every later "docker compose"
# command includes the VPN without anyone having to think of it.
files=docker-compose.yml
key="$(env_get PROTON_WG_PRIVATE_KEY)"
if [[ -n "$key" ]]; then
    [[ "$key" =~ ^[A-Za-z0-9+/]{43}=$ ]] \
        || die "PROTON_WG_PRIVATE_KEY in .env is not a WireGuard key (44 characters ending in =, no quotes)"
    files+=:docker-compose.vpn.yml
elif [[ "$(env_get ALLOW_TORRENTS_WITHOUT_VPN)" == yes ]]; then
    warn "qBittorrent will run WITHOUT a VPN (ALLOW_TORRENTS_WITHOUT_VPN=yes)"
    files+=:docker-compose.no-vpn.yml
else
    warn "no PROTON_WG_PRIVATE_KEY in .env, so qBittorrent stays off (docs/08 § Torrent VPN)"
fi
if [[ "$(env_get ENABLE_EXTRAS)" == yes ]]; then files+=:docker-compose.extras.yml; fi
if [[ -f docker-compose.override.yml ]]; then files+=:docker-compose.override.yml; fi
env_set COMPOSE_FILE "$files"

# ── Folders ──────────────────────────────────────────────────────────────
# Docker creates a missing bind-mount source as root, and then an app that
# does not run as root cannot write to it. Only the folders themselves get an
# owner, never their contents: a recursive chown would take the running
# database away from MariaDB. Images not listed start as root and fix their own.
log "Creating the folders"
own() { install -d -m 775 -o "$LOGIN_USER" -g "$LOGIN_USER" "$@"; }
own "$CONFIG" "$DATA" "$DATA"/{media,torrents,usenet,sync} "$cache" \
    "$DATA"/media/{movies,tv,music,audiobooks,podcasts,books,comics,roms} \
    "$DATA"/torrents/{movies,tv,music,audiobooks,books,comics} \
    "$DATA"/usenet/{intermediate,completed} \
    "$cache"/{jellyfin,ersatztv,romm} \
    "$CONFIG"/{audiobookshelf,audiobookshelf-metadata,kapowarr,recyclarr,qbittorrent,nzbget,romm} \
    "$CONFIG"/qbittorrent/qBittorrent "$CONFIG"/romm/{config,assets}
install -d -o 1000 -g 1000 "$CONFIG/seerr"      # Seerr always runs as uid 1000

# ── First configs of the download clients ────────────────────────────────
# Both images save to /downloads by default, which is not on the data disk.
# Written once; afterwards the apps own these files.
put() { install -m 600 -o "$LOGIN_USER" -g "$LOGIN_USER" /dev/stdin "$1"; }

qbt="$CONFIG/qbittorrent/qBittorrent"
if [[ ! -f "$qbt/qBittorrent.conf" ]]; then
    # LocalHostAuth=false lets gluetun set the forwarded port without a password.
    put "$qbt/qBittorrent.conf" <<'EOF'
[BitTorrent]
Session\DefaultSavePath=/data/torrents
Session\DisableAutoTMMByDefault=false

[LegalNotice]
Accepted=true

[Preferences]
Connection\UPnP=false
WebUI\Address=*
WebUI\LocalHostAuth=false
WebUI\ServerDomains=*
EOF
    put "$qbt/categories.json" <<'EOF'
{
    "audiobooks": { "save_path": "/data/torrents/audiobooks" },
    "books": { "save_path": "/data/torrents/books" },
    "movies": { "save_path": "/data/torrents/movies" },
    "music": { "save_path": "/data/torrents/music" },
    "tv": { "save_path": "/data/torrents/tv" }
}
EOF
fi

if [[ ! -f "$CONFIG/nzbget/nzbget.conf" ]]; then
    log "Preparing NZBGet"
    # Its config has to be complete, so start from the one in the image.
    template="$(docker run --rm --entrypoint cat lscr.io/linuxserver/nzbget:latest /app/nzbget/share/nzbget/nzbget.conf)"
    [[ "$template" == *ControlPassword=* ]] || die "the NZBGet image has no config template where it used to be"
    sed -e "s|^ControlPassword=.*|ControlPassword=$(env_get NZBGET_INITIAL_PASSWORD)|" \
        -e "s|^DestDir=.*|DestDir=/data/usenet/completed|" \
        -e "s|^InterDir=.*|InterDir=/data/usenet/intermediate|" \
        -e "s|^Category1.Name=.*|Category1.Name=movies|" \
        -e "s|^Category2.Name=.*|Category2.Name=tv|" \
        -e "s|^Category3.Name=.*|Category3.Name=music|" \
        -e "s|^Category4.Name=.*|Category4.Name=books|" <<<"$template" | put "$CONFIG/nzbget/nzbget.conf"
fi

log "Bootstrap done. First-run steps: docs/08-servarr-stack.md"

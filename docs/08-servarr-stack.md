# 08 — The Servarr Media Stack

One Debian VM runs the whole media stack in Docker Compose. Its disks live on
Ceph, so it live-migrates and can be under HA like any other guest.

`home.lan`, the IP addresses and the sizes on this page are the defaults of
`scripts/cluster.env`. The stack takes them from there.

## What runs where

| Service | Port | Job |
|---------|------|-----|
| Jellyfin | 8096 | media server (the thing you watch) |
| Audiobookshelf | 13378 | audiobook + podcast server |
| Kavita | 5000 | ebooks, comics & manga reader |
| ErsatzTV | 8409 | builds live "TV channels" from your library (`tv.home.lan`) |
| RomM | 8095 | retro-game ROM library manager (`games.home.lan`) |
| Seerr | 5055 | request portal (the thing family asks for movies with) |
| Sonarr | 8989 | TV — monitors, grabs, renames, imports |
| Radarr | 7878 | movies — same |
| Lidarr | 8686 | music — same |
| Prowlarr | 9696 | indexer manager, syncs indexers into the other *arrs |
| Bazarr | 6767 | subtitles for what Sonarr/Radarr import |
| LazyLibrarian | 5299 | books/audiobooks/magazines automation — the Readarr substitute |
| Kapowarr | 5656 | comics automation — monitors series, fetches issues for Kavita |
| qBittorrent | 8080 | torrent client, headless. **Off until you set up the VPN** (§ Torrent VPN) |
| NZBGet | 6789 | Usenet download client (NZB) |
| FlareSolverr | — | solves Cloudflare challenges for Prowlarr; not reachable from the LAN |
| gluetun | — | Proton VPN tunnel + kill switch, runs together with qBittorrent |
| Vaultwarden, Syncthing | 8222, 8384 | optional (§ Extras) |

## Storage design

Two virtual disks on Ceph:

- **scsi0, 64 GB** — OS, Docker images and all app configs and databases
  (`/opt/servarr/config`). Included in vzdump backups.
- **scsi1, 2500 GB (thin)** — one big XFS filesystem at `/mnt/data`,
  **excluded** from vzdump (`backup=0`): the media can be downloaded again, and
  replication already covers a dead disk. It does not cover a file you delete.

```
/mnt/data
├── torrents/{movies,tv,music,audiobooks,books,comics}   ← qBittorrent, Kapowarr
├── usenet/{intermediate,completed}                      ← NZBGet
├── media/{movies,tv,music,audiobooks,podcasts,books,comics,roms}   ← libraries
├── cache/{jellyfin,ersatztv,romm}   ← transcodes and box art, safe to lose
└── sync/                            ← Syncthing (extras). NOT backed up!
```

This is the TRaSH-guides layout. Downloads and libraries share one filesystem,
so a finished torrent is **hardlinked** into the library: no copy, no double
disk use, and seeding continues. A Usenet download does not seed, so it is
simply moved, which is instant too.

Why a block disk instead of CephFS? The VM sits on the LAN and cannot reach the
Ceph mesh (10.10.10.x), so it cannot mount CephFS. If something else needs the
files, use the SMB share (§ Sharing the library).

## 1. Create and deploy

The VM's settings (ID 200, cores, RAM, sizes, IP, node) are in
`scripts/cluster.env`. Run the create script on every node; only the planned
node creates the VM. Then deploy from any one node:

```bash
bash /root/servarr/scripts/10-create-servarr-vm.sh   # on every node
bash /root/servarr/scripts/deploy-guest.sh servarr   # on one node
```

`deploy-guest.sh` copies `servarr/` to `~/servarr` in the VM and runs
`bootstrap.sh` there. That installs Docker, formats and mounts the media disk,
creates the folders, writes `.env` with generated passwords, and gives
qBittorrent and NZBGet a first configuration with the right paths. Then it
starts the stack. The first run downloads about 20 images.

Run it again whenever you change a file in `servarr/` or a value in
`cluster.env`. It keeps `.env`, your app settings and your data.

**Your own changes.** Settings go in `~/servarr/.env` in the VM. Do not edit the
compose files there, the next deploy overwrites them: edit them in the repo, or
put additions in `~/servarr/docker-compose.override.yml` in the VM, which the
deploy leaves alone and includes.

## 2. Turn on torrents (VPN)

Do § Torrent VPN now if you want torrents. Without a VPN key qBittorrent does
not exist, so nothing can torrent from your home IP by accident. If you only use
Usenet, skip it.

## 3. First-run checklist (order matters)

Work through `http://10.0.0.20:<port>`, soon after the deploy: until you set a
login, anyone on your LAN can open these apps. ErsatzTV has no login of its own.

Between themselves the containers use service names (`sonarr`, `qbittorrent`,
`nzbget`…), never `localhost`.

1. **qBittorrent** (8080) — user `admin`, temporary password in
   `docker logs qbittorrent`. Set your own under *Tools → Options → WebUI*;
   until you do, a new temporary one is made at every start. The save path
   `/data/torrents` and the categories `movies`, `tv`, `music`, `audiobooks` and
   `books` are already there. Leave *Bypass authentication for clients on
   localhost* ticked, the VPN container needs it.
2. **NZBGet** (6789) — *only if you use Usenet* (§ Usenet vs torrents). User
   `nzbget`, password: `grep NZBGET ~/servarr/.env` in the VM. (Guides mention
   `tegbzn6789`; this stack replaces that public default.) Change it later under
   *Settings → Security*. The paths and the categories `movies`, `tv`, `music`
   and `books` are already set. Add your **provider** under *Settings →
   News-Servers*.
3. **Prowlarr** (9696) — set a login. If an indexer needs FlareSolverr, add it
   under *Settings → Indexers* with host `http://flaresolverr:8191` and a tag,
   and give the indexer the same tag. Then add your indexers, torrent and/or
   Usenet.
4. **Sonarr** (8989) — set a login. *Settings → Media Management*: add the root
   folder `/data/media/tv`. *Settings → Download Clients*: add qBittorrent (host
   `qbittorrent`, port 8080, your login, category `tv`) and/or NZBGet (host
   `nzbget`, port 6789, category `tv`). *Use Hardlinks instead of Copy* under
   *Media Management* is on by default; leave it on.
5. **Radarr** (7878) — same, root folder `/data/media/movies`, category
   `movies`.
6. **Lidarr** (8686) — same, root folder `/data/media/music`, category `music`.
7. Back in **Prowlarr** — *Settings → Apps*: add Sonarr
   (`http://sonarr:8989`), Radarr (`http://radarr:7878`) and Lidarr
   (`http://lidarr:8686`), each with its API key from *Settings → General*. The
   Prowlarr address is `http://prowlarr:9696`. Prowlarr now pushes its indexers
   to all three.
8. **Bazarr** (6767) — set a login, connect Sonarr and Radarr (host `sonarr` /
   `radarr`, same ports and API keys), choose subtitle providers and languages.
9. **Jellyfin** (8096) — run the wizard; add libraries: *Movies* →
   `/data/media/movies`, *Shows* → `/data/media/tv`, *Music* →
   `/data/media/music`.
10. **Seerr** (5055) — sign in with Jellyfin (`http://jellyfin:8096`), connect
    Sonarr and Radarr (host names as above, API keys, default profile and root
    folder). A family request now downloads by itself and appears in Jellyfin.
    Music is added directly in Lidarr.
11. **Audiobookshelf** (13378) — create the admin account; add libraries
    `/audiobooks` and `/podcasts`.
12. **Kavita** (5000) — create the admin account; add libraries `/books` (type
    *Book*) and `/comics` (type *Comic*).
13. **LazyLibrarian** (5299) — set a login under *Config → Interface*. *Config →
    Downloaders*: qBittorrent (host `qbittorrent`, port 8080, category `books`)
    or NZBGet. *Providers*: add your Prowlarr indexers (each has a Torznab or
    Newznab URL; the API key is Prowlarr's). *Processing → Folders*: download
    directories `/data/torrents/books,/data/usenet/completed/books`, ebook
    library `/data/media/books`, audiobook library `/data/media/audiobooks`. Then
    add the authors and books to follow.
14. **Kapowarr** (5656) — *Settings → General*: set a password and a free
    [ComicVine API key](https://comicvine.gamespot.com/api/). The root folder is
    `/comics-1`, which is the folder Kavita shows as `/comics`. It mainly uses
    direct-download sites and does not need the torrent client.
15. **RomM** (8095) and **ErsatzTV** (8409) — see § Fun extras. RomM asks you to
    create the admin on the first visit.

Audiobooks that LazyLibrarian cannot find: search in Prowlarr, send the result to
qBittorrent with category `audiobooks`, then move it into
`/data/media/audiobooks`. Audiobookshelf's *Match* tool fixes the metadata.

## The *arr family — complete inventory

| *arr | Status here | Reason |
|------|-------------|--------|
| Sonarr (TV) | running | |
| Radarr (movies) | running | |
| Lidarr (music) | running | |
| Prowlarr (indexers) | running | feeds all of the above |
| Bazarr (subtitles) | running | companion to Sonarr and Radarr |
| **Overseerr / Jellyseerr** | **Seerr instead** | both projects merged into Seerr; the old Jellyseerr image gets no more fixes |
| **Readarr** (books) | retired upstream in 2025 → **LazyLibrarian** (step 13) | LazyLibrarian is maintained and covers magazines too |
| Kapowarr (comics) | running | the "Radarr for comics" (step 14) |
| **Whisparr** (adult) | optional | see below |

Three optional companions are in the compose file but switched off. Name the ones
you want in `~/servarr/.env`, then deploy again:

```
COMPOSE_PROFILES=unpackerr,recyclarr,whisparr
```

- **unpackerr** extracts rar'd torrents, so imports never stall on an archive.
  Copy the API keys of Sonarr, Radarr and Lidarr into `.env` first.
- **recyclarr** syncs [TRaSH-guides](https://trash-guides.info) quality profiles
  into Sonarr and Radarr. Create a config with
  `docker exec recyclarr recyclarr config create -t hd-bluray-web`, put the URL
  (`http://radarr:7878` for this one) and API key in the file it names (`/config`
  is `/opt/servarr/config/recyclarr` in the VM). Run `docker restart recyclarr`,
  because it reads its config only at start, and try it with
  `docker exec recyclarr recyclarr sync --preview`. It then syncs once a day.
- **whisparr** listens on port 6969. The tag `v3` is the current generation;
  `v2` is a different app with its own database, so choose before you start.

To switch one off again, take its name out and remove the container yourself, for
example `docker rm -f whisparr`; a deploy leaves it running.

## Torrent VPN — Proton VPN

With a key in `.env`, **all** qBittorrent traffic goes through a
[gluetun](https://github.com/passteque/gluetun) container. qBittorrent has no network
of its own, and gluetun's firewall is the kill switch: when the tunnel is down,
nothing gets out.

**Setup:**

1. In the [Proton dashboard](https://account.protonvpn.com) → *Downloads →
   WireGuard configuration* (you need a **paid plan**, the free one blocks
   torrents): tick **NAT-PMP (Port Forwarding)**, leave **Moderate NAT** off (the two exclude each other), pick a **P2P**
   server and create it. Copy the `PrivateKey` line's value: it is shown **only
   once**.
2. In the VM (`ssh media@10.0.0.20`, then `nano ~/servarr/.env`):
   ```
   PROTON_WG_PRIVATE_KEY=<the key, no quotes>
   PROTON_COUNTRIES=Netherlands
   ```
   Any country with P2P servers works, by its English name. If you did not tick
   NAT-PMP, also set `PROTON_PORT_FORWARDING=off`.
3. From a node: `bash /root/servarr/scripts/deploy-guest.sh servarr`.

The bootstrap sees the key and adds `docker-compose.vpn.yml` to `COMPOSE_FILE` in
`.env`. From then on every plain `docker compose` command in `~/servarr` includes
the VPN. Editing `.env` alone is not enough: deploy again, or run
`sudo bash bootstrap.sh && docker compose up -d --remove-orphans` in the VM.

| `.env` | qBittorrent |
|--------|-------------|
| no key (default) | does not run |
| key set | runs behind the VPN |
| no key, `ALLOW_TORRENTS_WITHOUT_VPN=yes` | runs on **your own IP address**, which every peer sees; port 6881 |
| key and `ALLOW_TORRENTS_WITHOUT_VPN=yes` | runs behind the VPN; the key wins |

**Verify** (must show a Proton address, not yours):

```bash
docker exec qbittorrent curl -s https://ipinfo.io/ip
docker inspect qbittorrent -f '{{.HostConfig.NetworkMode}}'   # container:<id>
```

**The key expires after one year.** Then gluetun keeps reconnecting and torrents
stop. Renew it in the Proton dashboard, or create a new one and repeat steps 2
and 3. Set a calendar reminder now.

**Port forwarding** gives better connections to peers. Proton hands out a port
that can change at every reconnect; gluetun passes it to qBittorrent by itself.
Check: `docker logs gluetun | grep 'port forward'` and qBittorrent's *Options →
Connection* show the same port.

**If torrents stall:** `optional dependency "gluetun" failed to start` during a
deploy, or `unhealthy` in `docker compose ps`, means that there is no working
tunnel. qBittorrent and its web page still run, but the firewall lets none of its
traffic out. Look in `docker logs gluetun`; the usual causes are a wrong or
expired key and a country without P2P servers. After a change in `.env` deploy
again; otherwise it recovers by itself when the tunnel does.

If gluetun crashes or restarts, qBittorrent follows within about a minute.

### What this VPN does, and does not do

It hides the torrent traffic from your ISP and your address from the peers.
Nothing else. It does not protect the services you run at home: that is the job of
the firewall and WireGuard (docs/09, docs/13). Do not route the whole server
through it; that breaks incoming WireGuard and slows everything down.

gluetun supports many other providers. To switch, change the provider settings in
`servarr/docker-compose.vpn.yml` according to its
[wiki](https://github.com/qdm12/gluetun-wiki/tree/main/setup/providers).

## Usenet vs torrents — do you need NZBGet?

| | qBittorrent (torrents) | NZBGet (Usenet) |
|--|------------------------|-----------------|
| Cost | free, plus the VPN | **paid** — a provider and usually an indexer |
| Speed | depends on seeders | usually as fast as your line |
| Availability | as long as someone seeds | as long as the provider keeps it (years) |
| Privacy | P2P — behind the VPN | encrypted download from your provider, no VPN needed |
| Setup | VPN key + trackers in Prowlarr | provider in NZBGet + Usenet indexers in Prowlarr |

Use either or both; with both, the *arrs prefer Usenet by default. Without a
Usenet subscription ignore NZBGet: it sits idle and nothing depends on it.

## Fun extras (ErsatzTV, RomM)

- **ErsatzTV** (`tv.home.lan`) turns your movies and shows into scheduled
  channels with a programme guide. Add them to Jellyfin as a Live TV source. It
  reads the media library and cannot change it.
- **RomM** (`games.home.lan`) catalogs ROMs. Put them in
  `/mnt/data/media/roms/<platform>/`, for example `roms/snes/game.sfc`, with the
  [platform names RomM knows](https://docs.romm.app/latest/), then run *Scan*.
  Some box-art sources need an API key: add those variables to the `romm`
  service in `docker-compose.override.yml`. Supply your own ROMs. For heavier
  emulators see docs/15.

## Extras (Vaultwarden, Syncthing)

Set `ENABLE_EXTRAS=yes` in `~/servarr/.env` and deploy again.

- **Vaultwarden** (`https://vault.home.lan`) is a Bitwarden-compatible password
  manager. It needs https, so install Caddy's certificate on each device first
  (docs/09). Create your accounts, then set `VAULTWARDEN_SIGNUPS=false` and
  deploy again. Its data is in the VM backup, but do not keep the recovery
  keys of this cluster only in an app that runs on this cluster.
- **Syncthing** (`http://sync.home.lan`) syncs folders between devices. Set a
  login first, then add folders under `/data/sync`. ⚠ That is on the media disk,
  which is **not backed up**. Use Nextcloud (docs/10) for files you cannot lose.

## Sharing the library (SMB)

Once, in the VM:

```bash
cd ~/servarr && sudo bash setup-samba.sh
```

It asks you to choose a password and shares `/mnt/data/media` read-write as
`smb://10.0.0.20/media`, user `media`. Nextcloud's `Media` folder uses it
(docs/10), and any laptop or TV on the LAN can too. New files belong to the user
the *arrs run as, so both sides can move and delete them.

Running it again is safe and keeps the password. Change the password with
`sudo smbpasswd media`. The script owns `/etc/samba/smb.conf`.

A movie that is still seeding is the same file as its torrent. Deleting or
renaming it here is fine; editing it in place also changes what you seed.

## Transcoding note

The VM has no GPU, so Jellyfin transcodes on the CPU. Prefer **direct play**
(clients that support the format) and it rarely matters. If it does, pass a cheap
Intel or NVIDIA card through to the VM, but that ties the VM to one node: no live
migration and no HA.

## Updates

In the VM:

```bash
cd ~/servarr
docker compose pull && docker compose up -d
docker image prune -af
docker inspect qbittorrent -f '{{.HostConfig.NetworkMode}}'
```

With the VPN the last command must print `container:…`. The prune deletes the old
images; without it the 64 GB root disk fills up in a few months.

This updates the apps with a moving tag (`:latest`, `:1`, `:9`, `:8-alpine`).
These are **pinned**, because their upgrade converts the database and cannot be
undone, or because a change can break the VPN:

| Image | Releases |
|-------|----------|
| gluetun | [passteque/gluetun](https://github.com/passteque/gluetun/releases) |
| Jellyfin (tag `version-…`) | [linuxserver/jellyfin tags](https://hub.docker.com/r/linuxserver/jellyfin/tags) |
| Seerr | [seerr-team/seerr](https://github.com/seerr-team/seerr/releases) |
| Audiobookshelf | [advplyr/audiobookshelf](https://github.com/advplyr/audiobookshelf/releases) |
| Kavita | [Kareadita/Kavita](https://github.com/Kareadita/Kavita/releases) |
| ErsatzTV | [ErsatzTV/legacy](https://github.com/ErsatzTV/legacy/releases) (upstream's name for it) |
| RomM | [rommapp/romm](https://github.com/rommapp/romm/releases) |
| MariaDB (RomM's database) | leave at 11.8 (long-term support) until RomM asks for more |
| Vaultwarden | [dani-garcia/vaultwarden](https://github.com/dani-garcia/vaultwarden/releases) |

To raise one: read its release notes, back up VM 200, change the tag in
`servarr/docker-compose*.yml` in the repo, copy the repo to the nodes and run
`deploy-guest.sh servarr`. Look at Vaultwarden and gluetun every few months: one
holds your passwords, the other carries the list of VPN servers.

## Day-2 operations

- **Backups**: the backup job (docs/09) covers VM 200 without the media disk.
  Sonarr, Radarr, Lidarr and Prowlarr also keep their own under
  `/opt/servarr/config/<app>/Backups`.
- **Disk usage**: `df -h / /mnt/data` in the VM, `ceph df` on a node. The media
  disk is thin: deleted files give their space back to Ceph at the weekly
  `fstrim`.
- **Grow the media disk**: check first that it fits, `bash
  scripts/validate-repo.sh` does the sum after you raise `SERVARR_DATA_GB` in
  `cluster.env`. Then `qm disk resize 200 scsi1 +500G` on the node that runs the
  VM, and `sudo xfs_growfs /mnt/data` in the VM. No downtime.
- **HA**: `scripts/20-enable-ha.sh` enrolls this VM with the others (docs/06). If
  its node dies, it starts again on another one within a few minutes.

# 11 — Photos: Immich

[Immich](https://immich.app) ([AGPL-3.0, github](https://github.com/immich-app/immich))
replaces Google Photos: automatic phone backup, timeline, face and object
recognition, shared albums. The recognition runs on your own CPU. It has its own
VM because importing photos can keep several cores busy for hours.

| Item | Value |
|------|-------|
| VM | `photos` (205), 10.0.0.25, 4 cores / 6 GB |
| URL | `http://photos.home.lan` (Caddy) or `http://10.0.0.25:2283` |
| Library disk | 500 GB at `/mnt/photos`, thin, **included in backups** |
| Mobile apps | "Immich" for iOS and Android |

Sizes are set in `scripts/cluster.env` (`PHOTOS_*`).

## Deploy

```bash
# on every node (only the planned one creates it):
bash /root/servarr/scripts/14-create-photos-vm.sh

# then once, on any node:
bash /root/servarr/scripts/deploy-guest.sh photos
```

`deploy-guest.sh` copies `photos/` into the VM as `~/photos`, runs
`bootstrap.sh` there (Docker, library disk) and starts the stack.

The bootstrap downloads Immich's own `docker-compose.yml` and `example.env` from
its latest release instead of keeping a copy in this repo, because each release
pins the Postgres and machine-learning images it needs. It then sets the library
path, a random database password and the time zone in `.env`. If the files exist,
a second run keeps them.

## First run

1. Open `http://10.0.0.25:2283` and create the admin account. Do this right after
   deploying: until then, anyone on your network can.
2. In the mobile app, enter the server URL `http://photos.home.lan`. It works at
   home and over WireGuard. Then turn on backup.
3. Recognition jobs use the CPU for a while after large imports. Progress is under
   *Administration → Job Queues*.

## Family

- Add each person under *Administration → Users*. Everyone has a private library;
  shared albums do not store photos twice.
- *Account Settings → Partner Sharing* shows one person's photos in the other's
  timeline.
- Links to albums only work for people who can reach your network, that is, at
  home or over WireGuard.

## Importing an existing collection

- **Upload**: the [Immich CLI](https://docs.immich.app/features/command-line-interface),
  `immich upload --recursive /path`, copies files into the library. It skips files
  the server already has, so you can run it again.
- **External library**: mount the old collection into the VM and register it as an
  external library. Immich indexes the files where they are, and you keep managing
  them. They are only in the backups if they are on a disk that is.

## Backups

The photo library cannot be downloaded again, so its disk **is** part of the VM's
backup (docs/09). With up to 500 GB it is one of the two large ones: send it to
storage outside the cluster, not to CephFS.

Immich also writes a dump of its database to `/mnt/photos/library/backups` every
night and keeps the last 14
([settings](https://docs.immich.app/administration/backup-and-restore)). The
database holds albums, people and all metadata; without it, the library is only a
folder of files. Because the dumps are on the same disk, a backup of VM 205
contains both. Try a restore before you delete photos from your phones.

## Day to day

- **Update**, in `~/photos` in the VM (`ssh cloud@10.0.0.25`):
  `docker compose pull && docker compose up -d`. This stays within the major
  version in `.env` (`IMMICH_VERSION`).
- **New major version**: first update the app on all phones; an old app
  may not work with a newer server. Then read the
  [release notes](https://github.com/immich-app/immich/releases) and make a backup.
  In `~/photos`, rename `docker-compose.yml` and set the new `IMMICH_VERSION` in
  `.env`. Then run `deploy-guest.sh photos` again: it fetches the current compose
  file and starts it. A new Postgres image can need extra steps; the release notes
  say so.
- **More space**: check the room left on Ceph first (`ceph df`, docs/05) and that
  the backup target is large enough. Then `qm disk resize 205 scsi1 +200G` on the
  VM's node and `sudo xfs_growfs /mnt/photos` in the VM. Raise `PHOTOS_DATA_GB` in
  `cluster.env` too, so that `bash scripts/validate-repo.sh` counts it.
- **Monitor**: add an HTTP check on `http://10.0.0.25:2283` in Uptime Kuma, so you
  notice when the phones can no longer back up.

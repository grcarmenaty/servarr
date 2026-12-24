# 09 — Core Services: Everything Else a Home Server Should Have

The media stack (docs/08) is one part. This page is the platform around it:
DNS, readable URLs, remote access, monitoring, alerts, git, smart home, backups
and power. Seven LXCs without Docker, one optional VM, and some policy.

## Service map

| Service | Guest | ID | IP | Entry point |
|---------|-------|----|----|-------------|
| AdGuard Home — DNS + ad blocking | LXC | 101 | 10.0.0.5 | `http://dns.home.lan` |
| AdGuard Home #2 — second DNS server | LXC | 105 | 10.0.0.9 | `http://10.0.0.9` |
| Caddy — reverse proxy + portal | LXC | 102 | 10.0.0.6 | `http://home.lan` |
| WireGuard — remote access VPN | LXC | 103 | 10.0.0.7 | (UDP 51820) |
| Uptime Kuma — monitoring | LXC | 104 | 10.0.0.8 | `http://status.home.lan` |
| ntfy — push notifications | LXC | 106 | 10.0.0.10 | `http://ntfy.home.lan` |
| Forgejo — git hosting | LXC | 107 | 10.0.0.14 | `http://git.home.lan` |
| aiops — maintenance agent (docs/17) | LXC | 109 | 10.0.0.15 | alerts through ntfy |
| Servarr — media stack (docs/08) | VM | 200 | 10.0.0.20 | `http://jellyfin.home.lan` |
| Home Assistant OS — smart home | VM | 201 | 10.0.0.21 | `http://hass.home.lan` |
| cloud-data — databases, NFS, household apps (docs/10) | VM | 202 | 10.0.0.22 | `http://money.home.lan` and more |
| cloud1 + cloud2 — Nextcloud pair (docs/10) | VM ×2 | 203/204 | 10.0.0.23/.24 | `http://cloud.home.lan` |
| photos — Immich (docs/11) | VM | 205 | 10.0.0.25 | `http://photos.home.lan` |
| wazuh — SIEM (docs/14) | VM | 206 | 10.0.0.26 | `http://siem.home.lan` |
| ai — local AI server (docs/16) | VM (or LXC 108) | 207 | 10.0.0.27 | `http://chat.home.lan` |
| desktop VMs — on demand (docs/15) | VM | 300+ | DHCP | `http://desktop.home.lan` (Guacamole) |

IDs, IPs, the domain and the node of each guest are set in `scripts/cluster.env`.

## Create them

Before the first run, copy `scripts/cluster.local.env.example` to
`scripts/cluster.local.env` and set `WG_ENDPOINT` there (see WireGuard below).
That file is ignored by git, so your home address does not end up in a public
repo. Copy the whole repo to `/root/servarr` on every node again.

Then on **every node**, after Ceph is up. Each run creates only the guests
planned for that node:

```bash
bash /root/servarr/scripts/11-create-core-lxcs.sh all
bash /root/servarr/scripts/12-create-haos-vm.sh      # optional: smart home
```

- If one service fails, the others are still set up. The script names the failed
  ones at the end and exits with an error. Such a container keeps the tag
  `provisioning` in the web UI. Fix the cause and run the script again.
- `bash 11-create-core-lxcs.sh caddy`, on the node where that container runs,
  provisions an existing container again. This is how you apply a changed
  setting or a new version. Data, passwords and keys are kept.
- `pct enter <id>` on its node gives you a shell in a container.

When all guests exist, `scripts/20-enable-ha.sh` enrolls them in HA and keeps
the redundant pairs apart (docs/06).

The containers are unprivileged Debian 13 with their disk on Ceph.

## AdGuard Home (DNS) — finish by hand, 5 minutes

Two independent instances, 10.0.0.5 and 10.0.0.9, on different nodes. If one is
down, devices ask the other.

1. Open `http://10.0.0.5:3000` → wizard: web interface on port **80**, DNS on
   **53**, both on *All interfaces*; set a login. **Repeat on
   `http://10.0.0.9:3000`.** The two do not synchronise: make every change
   below on both.
2. *Filters → DNS rewrites*. These make the hostnames work:

   | Domain | Answer |
   |--------|--------|
   | `*.home.lan` | 10.0.0.6 (Caddy) |
   | `home.lan` | 10.0.0.6 |
   | `node1.home.lan` | 10.0.0.11 |
   | `node2.home.lan` | 10.0.0.12 |
   | `node3.home.lan` | 10.0.0.13 |

   The node entries are more specific than the wildcard, so they win.
3. *Settings → DNS*: set **Rate limit** to **0**. The default, 20 requests per
   second, counts your whole network (10.0.0.x) as *one* client. A few busy devices
   reach it, and then names fail at random for everybody.
4. On the same page, choose the upstream servers, for example
   `https://dns.quad9.net/dns-query`. The default is Cloudflare.
5. **Router**: set the DNS servers that DHCP hands out to **10.0.0.5 and
   10.0.0.9**, and nothing else. A third public server would sometimes be asked
   instead, and it knows neither your names nor your block lists.

The guests themselves use the router as their DNS server (`LAN_DNS`), so the
cluster does not depend on AdGuard.

## Caddy (reverse proxy)

`http://home.lan` shows a portal page with a tile for every service. All
hostnames are in `scripts/core/Caddyfile`. To add one, edit that file in the
repo (and `scripts/core/index.html` for a tile), copy the repo to the nodes and
run `bash 11-create-core-lxcs.sh caddy` on Caddy's node. An invalid Caddyfile is
rejected and the old one stays in use.

The tile for Proxmox opens `https://10.0.0.11:8006` directly, and
`http://proxmox.home.lan` redirects there: the Proxmox login only works over
https. Its certificate warning is expected.

### https and the certificate you install once per device

Traffic on the LAN is plain http, with four exceptions that do not work without
https: `https://element.home.lan`, `https://matrix.home.lan`,
`https://vault.home.lan` and `https://money-import.home.lan`. Public certificate
authorities do not issue certificates for `.lan` names, so Caddy signs these
with an authority of its own. Your devices show a warning, and the apps refuse
to connect, until you install its root certificate.

Download it from **`http://home.lan/root.crt`** (tile *Certificate*). To be sure
it is yours, compare its SHA-256 fingerprint with the one the provisioning
printed, or on Caddy's node with:

```bash
pct exec 102 -- openssl x509 -in /var/www/home/root.crt -noout -fingerprint -sha256
```

| Device | How |
|--------|-----|
| Windows | open the file → *Install Certificate* → *Local Machine* → place it in *Trusted Root Certification Authorities* |
| macOS | open it in Keychain Access (*System* keychain) → double-click → *Trust* → *Always Trust* |
| iPhone, iPad | download it with Safari → *Settings* → *Profile Downloaded* → install. Then *Settings → General → About → Certificate Trust Settings* → switch it on |
| Android | *Settings* → search "CA certificate" → install the file. Browsers accept it; some apps ignore certificates you add yourself |
| Debian, Ubuntu | `sudo cp root.crt /usr/local/share/ca-certificates/home.crt && sudo update-ca-certificates` |
| Firefox, if it still warns | *Settings* → search "certificates" → *View Certificates* → *Authorities* → *Import* |

The private key of this authority is inside container 102. Whoever has it can
imitate any website to the devices that trust it, so keep that container and its
backups to yourself. If you delete the container and create a new one, it makes
a new authority and every device needs the new certificate. Restoring it from
backup avoids that.

With a domain of your own you can use public certificates instead, through
Caddy's DNS challenge. That needs a Caddy build with your DNS provider's plugin.

## WireGuard (remote access)

1. **Your address**: unless your ISP gives you a fixed IP, set up dynamic DNS (in
   the router, DuckDNS, Cloudflare) and set
   `WG_ENDPOINT="yourname.duckdns.org:51820"` in `scripts/cluster.local.env`.
   If you do this after the container was created, run
   `bash 11-create-core-lxcs.sh wireguard` again on its node.
2. **Router**: forward **UDP 51820** → 10.0.0.7. This is the only port your home
   opens to the internet.
3. **Per device**, on the node where container 103 runs:
   `pct exec 103 -- /usr/local/bin/wg-add-peer phone`. It prints the configuration
   and a QR code for the WireGuard app. Clients reach the LAN and use AdGuard, so ad
   blocking and the `*.home.lan` names work from anywhere. Their other traffic
   does not go through your home.

To remove a device, delete its `[Peer]` block from `/etc/wireguard/wg0.conf` in
the container, delete `/root/wg-clients/<name>.conf`, and run
`systemctl restart wg-quick@wg0`.

**If your ISP uses CGNAT**, port forwarding does not work. Tailscale is an
alternative in the same container. It needs access to the TUN device, and it
must announce the LAN:

```bash
pct set 103 --dev0 /dev/net/tun && pct reboot 103      # on its node
pct enter 103
wget -qO- https://tailscale.com/install.sh | sh       # there is no curl in here
tailscale up --advertise-routes=10.0.0.0/24
```

Then approve the route in the Tailscale admin console (*Machines → … → Edit
route settings*).

## ntfy (push notifications)

ntfy delivers the alerts of Uptime Kuma and of the maintenance agent (docs/17) to
your phone. Nobody can read or send anything without a login. Provisioning
creates three users:

| User | May | Credential, inside container 106 |
|------|-----|------------|
| `owner` (you) | everything | password in `/root/owner.password`; printed once at the first run |
| `kuma` | send to topic `alerts` | token in `/root/kuma.token` |
| `aiops` | send to topic `cluster` | token in `/root/aiops.token`; `18-create-aiops-lxc.sh` fetches it |

On the phone, install the [ntfy app](https://ntfy.sh), then:

1. *Settings → Default server*: exactly `http://ntfy.home.lan`.
2. *Settings → Users*: add that server with user `owner` and the password
   (`pct exec 106 -- cat /root/owner.password` on its node).
3. Subscribe to the topics `alerts` and `cluster`.

The phone receives messages while it can reach your home: on the LAN or with
WireGuard on.

**iPhone.** Apple only wakes an app through Apple's own push service, which your
server cannot use directly. So for each message your ntfy tells the public
server ntfy.sh that there is something new (`upstream-base-url`). It sends the
message's ID and a hash of the topic's address, not the title or the text;
ntfy.sh also sees your home's public IP address. The iPhone is woken and fetches
the message from your own server. If it cannot reach that, it only shows "New
message". Without this setting, delivery could take hours. If you have no iPhone,
delete the `upstream-base-url` line from `scripts/core/provision-ntfy.sh` and
provision again; then nothing leaves the house.

To replace a password or token, delete its file in the container and provision
ntfy again. If it was `aiops.token`, run script 18 again too.

## Uptime Kuma (monitoring)

Open `http://10.0.0.8:3001` and create the admin account, then add monitors. A
good first set:

- **Ping**: 10.0.0.11, .12, .13 (the nodes) and the router
- **HTTP(s)**: `http://10.0.0.20:8096` (Jellyfin), `http://10.0.0.20:5055`
  (requests), `http://10.0.0.5` and `http://10.0.0.9` (AdGuard),
  `https://10.0.0.11:8006` (Proxmox, with *Ignore TLS/SSL errors*)
- **DNS**: `google.com`, record A, once against 10.0.0.5 and once against
  10.0.0.9

Then *Settings → Notifications → Setup Notification* → type **ntfy**:

| Field | Value |
|-------|-------|
| Server URL | `http://10.0.0.10` (the IP, so alerts do not depend on DNS or Caddy) |
| Topic | `alerts` |
| Authentication method | *Access token*: the output of `pct exec 106 -- cat /root/kuma.token` |

Tick *Default enabled*, press *Test*, and check that it reaches your phone.

Add a second notification that does not use ntfy, for example *Email (SMTP)*. Use it for a
monitor on `http://10.0.0.10/v1/health` and for the maintenance agent's push monitor
(docs/17). Otherwise nobody tells you when ntfy itself is down.

Kuma runs in the house it watches: it cannot report a power cut or a dead
internet connection.

## Forgejo (git hosting)

`http://git.home.lan` is a small GitHub-like server on SQLite. Registration is
closed. Create your account on the node where container 107 runs:

```bash
pct exec 107 -- runuser -u git -- /usr/local/bin/forgejo --config /etc/forgejo/app.ini \
  admin user create --admin --username YOU --random-password --email you@home.lan
```

Log in with the printed password and change it. Clone and push over http. You can
keep a private copy of this repo here, but not the only one: if the cluster is
down, you need the repo to rebuild it.

## Home Assistant (optional)

`scripts/12-create-haos-vm.sh` imports the official image as VM 201.

1. It uses DHCP: reserve `10.0.0.21` in the router for the MAC address the script
   prints, then `qm reboot 201` on its node.
2. Create your account at `http://10.0.0.21`.
3. **Allow Caddy**, or `http://hass.home.lan` answers `400: Bad Request`. Still at
   `http://10.0.0.21`: *Settings → System → Network → HTTP server*, switch on
   *Trust X-Forwarded-For*, add `10.0.0.6` to *Trusted proxies*, save. Home
   Assistant restarts and asks you to confirm; if you do not confirm within 5
   minutes, it goes back to the old settings.

A new installation listens on port 80. One that you restore from a backup made
before version 2026.8 keeps port 8123: set the port to 80 on that same page, or
change it in `scripts/core/Caddyfile`.

A USB Zigbee or Z-Wave stick passed through to the VM ties it to one node, so it
cannot fail over. A network coordinator avoids that.

## Backups

Ceph keeps three copies of every block. That helps when a disk or a node dies. It
does not help against a deleted file, a bad upgrade, ransomware, a broken Ceph
cluster or a theft: all three copies are affected at once. **A backup on CephFS
is on the same disks and is lost together with the originals. The build is not
finished until a backup exists outside the cluster.**

### What there is to back up

| Guests | Largest possible size |
|--------|-----|
| photos (205): library, database, system | 532 GiB |
| cloud-data (202): Nextcloud files, all databases, system | 564 GiB |
| system disks of all others together | about 320 GiB |

About 1.4 TiB per complete copy once the disks are full; at first much less,
because only used blocks are saved. Photos hardly compress. If you enlarge a disk
in `cluster.env`, this grows too.

Excluded with `backup=0`, because the content can be downloaded again or is not
worth restoring: the data disks of servarr (media), wazuh (event history) and ai
(models).

Not in any backup, so keep them elsewhere (RUNBOOK, Phase 11): the nodes themselves,
which you install again; the disk keys of Ceph; `cluster.local.env`; the key of the
backups (below).

**Are the databases safe to copy while they run?** The job takes all disks of a guest at
the same moment, and in a VM the guest agent first flushes the file systems. A restored
database starts as after a power cut, which Postgres, MariaDB and SQLite are made for.
Files and database belong together: always restore the whole guest, not only one of its
disks.

### Where to

1. **Proxmox Backup Server** (recommended) on a machine that is *not* part of the
   cluster. It stores what changed, so many versions fit, checks its backups and
   restores single files. The next section sets it up, also on old hard disks.
2. **A ready-made NAS**: add its NFS or SMB share under *Datacenter → Storage*, content
   *Backup*. Every run writes a complete copy, and **they are not encrypted**: whoever has
   a disk of the NAS has your files and passwords, unless the NAS encrypts. Set
   *Backup Retention* of the storage to 2, or it fills up: the default keeps
   everything. Plan for 3 times the size above.
3. **A USB disk on one node** is only a stopgap. It protects the guests that run
   on *that node* and no others; with the default placement, photos is on node1
   and cloud-data on node2.

   ```bash
   # on node1; the disk is already formatted as ext4. UUID: blkid /dev/sdX1
   mkdir -p /mnt/usb-backup
   echo 'UUID=<uuid> /mnt/usb-backup ext4 defaults,nofail 0 2' >> /etc/fstab
   systemctl daemon-reload && mount /mnt/usb-backup
   pvesm add dir usb-backup --path /mnt/usb-backup --content backup \
     --nodes node1 --is_mountpoint yes --prune-backups keep-last=2
   ```

   `is_mountpoint` matters: without it, an unplugged disk means that the backups
   fill node1's system disk. In the backup job, set *Node* to node1.

**CephFS as an extra** is fine for the small guests, to undo a mistake quickly:
storage `cephfs`, keep-last 1, and leave out 202 and 205. They do not fit next to
the media (docs/05).

### A backup server from the old hard disks

If SSDs replace the hard disks in the nodes, the old ones can hold the backups.

> The user rights, the encryption, and opening an existing datastore again were tried with
> Proxmox Backup Server 4.2 in a container. The disks and a job from a cluster were not.

**The machine**

| Part | Needs |
|---|---|
| Memory | 4 GB, plus 1 GB for each TB of backup space: 16 GB for the example below |
| System | a small SSD of its own |
| Data | **four 3 TB disks as RAIDZ2: about 5.4 TiB, and any two may die.** More 3 TB disks if you have them; the 1 TB ones are not worth their ports and power |
| Network | 1 GbE: a first copy of 1 TB takes about 3 hours, and so does getting it back |

- Use only disks that `test-disks.sh` calls `GOOD` or `WATCH`; it runs on any Debian. They
  are old, so keep a spare.
- **Take a disk out of Ceph first** (docs/07, *Replacing a dead disk*; `--cleanup` also
  wipes it), one at a time, and wait for `HEALTH_OK` after each. Until Ceph has
  rebuilt, the disk in your hand is one of your three copies.
- If the SSDs are there before you build the cluster, put them in right away and make this
  server first. Otherwise you need another target until the disks are free, such as the
  USB disk above: **moving to SSDs is not the moment to have no backup.**
- Hard disks are slow at the many small files of a backup server. Cleaning up and
  verifying can take many hours. If that bothers you, add a *mirror* of two SSDs as ZFS
  *special device* when you create the pool. Never a single one: if it dies, the pool is lost.

**On the backup server**, installed from the [ISO](https://www.proxmox.com/en/downloads).
Give it an address outside the DHCP pool and use a root password of its own.

1. *Administration → Storage / Disks → ZFS → Create*: name `backup`, the four disks,
   RAIDZ2. It makes the datastore too if you leave *Add as Datastore* on.
2. In its shell, with your own password. The cluster gets a user that can write and read
   its backups but **not delete them**. If someone takes over a node, the old backups stay:

   ```bash
   proxmox-backup-manager user create pve@pbs --password 'CHOOSE-ONE'
   proxmox-backup-manager acl update /datastore/backup DatastoreBackup --auth-id pve@pbs
   # what to keep; then really free the space; then check for damage
   proxmox-backup-manager prune-job create keep --store backup --schedule daily \
     --keep-daily 7 --keep-weekly 4 --keep-monthly 6
   proxmox-backup-manager datastore update backup --gc-schedule 'sat 06:00'
   proxmox-backup-manager verify-job create verify --store backup --schedule 'sun 08:00'
   proxmox-backup-manager cert info | grep Fingerprint
   ```
3. *Configuration → Notifications*: add your mail server and press *Test*. Otherwise
   nobody tells you about a failed disk or a damaged backup.

**In the cluster**

1. *Datacenter → Storage → Add → Proxmox Backup Server*: ID `pbs`, user `pve@pbs`, the
   datastore, the fingerprint. Tab *Encryption* → **Auto-generate a client encryption
   key**. Without it the backups are readable on the old disks, although Ceph encrypts the
   originals.
2. **Save the key it shows in a password manager outside the cluster.** The cluster keeps
   its copy in `/etc/pve/priv/storage/pbs.enc`. If you lose the cluster and have no other
   copy, *all backups are worthless*.
3. *Datacenter → Backup → Add*: storage `pbs`, *All*, daily at 03:30 (Immich writes its
   dump at 02:00), mode *Snapshot*. In *Advanced*, switch on **Fleecing** with storage
   `vm-pool`. Without it, a guest that writes during its backup waits for these slow disks.

After a restart of a VM the next run reads its whole disk again. It takes longer, but only
changes are sent.

**A second copy in another building** covers fire and theft. Either a second backup
server at a relative's with a *sync job*, or a spare 3 TB disk: make it a *removable
datastore* on the backup server, sync to it once a month, unmount it and take it away. The
copies stay encrypted.

**If the backup server's system disk dies**: install it again, `zpool import -f backup`, then
create the datastore on the same path with *Reuse existing datastore*, repeat step 2 and
enter the new fingerprint in the cluster's storage.
**If the cluster dies**: add the storage in the new cluster with your saved key (*Upload an
existing client encryption key*), then continue as in the RUNBOOK, Phase 11.

### After it runs

- Set `BACKUP_STORAGE="pbs"` (the ID of your storage) in `scripts/cluster.env`,
  copy the repo to the nodes and run `18-create-aiops-lxc.sh` again. The
  maintenance agent then warns when a backup is missing or too old (docs/17).
- **Restore something now**, and again every few months; the commands are in the
  RUNBOOK, Phase 11.
  With Proxmox Backup Server, also use *File Restore* to take one photo out of a
  backup of 205.
- Home Assistant and the *arr apps also write their own configuration backups.
  They are handy for undoing a change, but they are inside the same guests.

## Power — use a UPS

If all three nodes lose power at once, Ceph has to recover, and writes in progress
are lost. A UPS buys time for a clean shutdown:

- Connect its USB cable to one node and run the NUT server (`apt install nut`)
  there. The other nodes run NUT as clients of it.
- **Stop the guests first, then the nodes.** If all nodes just shut down at the same
  time, the first two take Ceph with them, and the guests that are still stopping on the
  third hang on their disks. HA also tries to move guests to nodes that are going down too.
  On any node:

  ```bash
  ceph osd set noout
  for s in $(ha-manager config | grep -E '^(vm|ct):'); do ha-manager set "$s" --state stopped; done
  watch ha-manager status              # wait until all say "stopped"
  ```

  Stop what is not in HA (Wazuh, GPU workers, desktops) with *Bulk Shutdown* on its
  node. Then `shutdown -h now` on each node. When all are back and `ceph -s` shows all
  disks up, run the loop again with `--state started`, and `ceph osd unset noout`.
- For a real power cut, NUT has to run the same steps by itself when the battery is low.
  This repo has no script for that yet, and none of this was tried on a real cluster. Put
  the router and the network switch on the UPS too, or the other nodes never hear the message.
- Set the BIOS to power on when the mains return (docs/01). After a sudden power cut the
  cluster comes back by itself and starts the guests. After the shutdown above, the HA
  guests wait for `--state started`.

Test it once by pulling the plug.

## Updates

| What | How |
|------|-----|
| Debian packages in the LXCs and VMs | security fixes install themselves |
| Caddy, ntfy | from their own repositories, so by hand: `pct exec 102 -- sh -c 'apt-get update && apt-get -y -o Dpkg::Options::=--force-confold upgrade'`, the same for 106 |
| Uptime Kuma, Forgejo | read the release notes, raise the version at the top of `scripts/core/provision-kuma.sh` or `provision-forgejo.sh`, copy the repo to the nodes, back up the container, run `bash 11-create-core-lxcs.sh kuma` (or `forgejo`) on its node |
| AdGuard, Home Assistant | in their own web interface |
| The Docker stacks | see the page of each VM |
| Proxmox nodes | by hand, **one node at a time**: move the guests away, `apt update && apt dist-upgrade`, reboot, wait until `ceph -s` says HEALTH_OK, then the next one |

## Security posture (summary)

- One port is reachable from the internet: WireGuard's UDP 51820. Do not forward
  others; use the VPN.
- LXCs are unprivileged. Anything with Docker runs in a VM.
- Use different passwords for Proxmox, AdGuard, Kuma, qBittorrent and each *arr
  (*Settings → General → Authentication*).
- Torrent traffic can go through a VPN with a kill switch (docs/08).

Threat model, firewall, network monitoring and checklist:
`docs/13-security-and-network-monitoring.md`.

## Extras, and where new services go

`servarr/docker-compose.extras.yml` holds two more apps for the servarr VM
(docs/08):

- **Vaultwarden**, a Bitwarden server, at `https://vault.home.lan`. Install the
  certificate from above first.
- **Syncthing**, file sync between devices, at `http://sync.home.lan`.

Their hostnames are already in the Caddyfile and answer `502` until you start
them.

For anything else: Docker apps go into a VM, a single program without Docker can
have its own LXC, and anything with a USB stick is tied to one node. Ideas with
licenses and links are in `docs/12-software-catalog.md`.

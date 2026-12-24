# 10 — Cloud Tier: Nextcloud ×2, Firefly III and the Household Apps

Three VMs. Two run Nextcloud, on different nodes, and Caddy spreads the requests
over them. The third, cloud-data, holds everything they share, plus Firefly III,
Paperless, Guacamole and a set of smaller apps.

```
                      http://cloud.home.lan
                            │  Caddy: least connections,
                            │  checks the health of both
              ┌─────────────┴─────────────┐
              ▼                           ▼
     ┌────────────────┐          ┌────────────────┐
     │  cloud1 (203)  │          │  cloud2 (204)  │   store nothing;
     │  10.0.0.23     │          │  10.0.0.24     │   an HA rule keeps them
     │ nextcloud+cron │          │ nextcloud      │   on different nodes
     └───────┬────────┘          └───────┬────────┘
             │   NFS (code, config, files)
             │   Postgres, Valkey (sessions and locks)
             └───────────┬───────────────┘
                         ▼
                ┌──────────────────┐
                │ cloud-data (202) │  the databases, the files
                │ 10.0.0.22        │  and all other apps
                └──────────────────┘  500 GB data disk, backed up
```

| Service | Where | URL |
|---------|-------|-----|
| Nextcloud | cloud1, cloud2 :8080 | `http://cloud.home.lan` |
| Firefly III | cloud-data :8082 | `http://money.home.lan` |
| Bank importer (password: see *Connecting your banks*) | cloud-data :8081, Caddy only | `https://money-import.home.lan` |
| Paperless-ngx | cloud-data :8000 | `http://paperless.home.lan` |
| SearXNG | cloud-data :8083 | `http://search.home.lan` |
| Guacamole (docs/15) | cloud-data :8085 | `http://desktop.home.lan` |
| Taiga (optional) | cloud-data :9000 | `http://taiga.home.lan` |
| Household apps | cloud-data | [table below](#household-apps) |

The addresses and the domain on this page are the defaults of
`scripts/cluster.env`. Change them there: the VMs get them on every deploy.

## What survives which failure

| What fails | Nextcloud |
|------------|-----------|
| cloud1 or cloud2, or a node that runs only one of those | keeps working; Caddy stops using the dead server within seconds |
| the node with cloud-data or Caddy | down for a few minutes, until HA has restarted that guest elsewhere |
| an upgrade of Nextcloud | down for a few minutes, see [below](#upgrading-nextcloud) |

So the pair protects against losing an app server. It does not make Nextcloud
free of downtime, because cloud-data and Caddy exist once. Background jobs run on
cloud1 only. While cloud1 is down they wait, and nothing is lost.

The two servers are the same Nextcloud: both use the code, `config.php` and files
on the NFS share, one database, and sessions in Valkey (the BSD-licensed fork of
Redis, docs/12). Any request can go to either one.

## Deploy

On **every node**. Each creates only the VMs planned for it:

```bash
bash /root/servarr/scripts/13-create-cloud-vms.sh
```

Then on any one node, in this order:

```bash
cd /root/servarr/scripts
bash deploy-guest.sh cloud-data
bash deploy-guest.sh cloud1
bash deploy-guest.sh cloud2
bash 20-enable-ha.sh           # HA, and the rule that keeps the pair apart
```

There are no passwords to copy. cloud-data generates them, and the script passes
them on to cloud1 and cloud2. cloud1 installs Nextcloud on its first start, which
takes some minutes; the script waits for it.

Log in at `http://cloud.home.lan` as `admin`. The password:

```bash
ssh cloud@10.0.0.22 grep NEXTCLOUD_ADMIN_PASSWORD cloud-data/.env
```

To check the pair, log in, then run `docker compose stop` in `~/cloud-app` on
cloud1. Reload the page: you are still logged in. Start it again with
`docker compose up -d`.

If cloud-data's first start fails on one app, Nextcloud is not affected. Its two
databases start before all other apps, so you can deploy cloud1 and cloud2 and
look at the failing app later. A long first start is normal: about 20 images are
downloaded and every app prepares its database.

### Settings

Settings are in `.env`, in `~/cloud-data` and `~/cloud-app`. After a change run
`docker compose up -d` there. Do not edit `docker-compose.yml` in the VM: the next
deploy overwrites it. Do not change these after the first start:

- `DOMAIN`, if you use the family chat. A Matrix server cannot change its name.
- `BOOKSTACK_DB_PASSWORD` and `POSTGRES_SUPERUSER_PASSWORD`: the databases keep the
  first one.
- the keys (`*_KEY`, `*_SECRET`, `*_PEPPER`) that bootstrap generated. Some apps
  encrypt data with them.

The other database passwords can be changed: edit `~/cloud-data/.env`, then deploy
cloud-data, cloud1 and cloud2 again.

### If the first install of Nextcloud was interrupted

A power cut or a database failure in those first minutes leaves half an
installation, which Nextcloud does not repair:
`http://10.0.0.23:8080/status.php` keeps saying `"installed":false`, and the deploy
of cloud1 ends with "nextcloud is unhealthy" after about 20 minutes. Start over.
**Only do this when Nextcloud has never worked: it deletes its database.**

```bash
# on cloud1
cd ~/cloud-app && docker compose down
# on cloud-data
cd ~/cloud-data
sudo rm -f /mnt/clouddata/nextcloud/html/{version.php,config/config.php}
docker compose exec db dropdb -U postgres --force nextcloud
bash init-dbs.sh
# on a node
bash deploy-guest.sh cloud1
```

## Storage, backup, access

- Everything is under `/mnt/clouddata` on the 500 GB data disk: Nextcloud's files
  (`nextcloud/`), documents (`paperless/`), and the databases and data of all apps
  (`config/`). That disk is part of the backups (docs/09). Only the Docker images
  are on the root disk.
- The disks are encrypted by Ceph (docs/05). Leave Nextcloud's own server-side
  encryption off; it causes trouble with external storage and previews.
- Postgres and Valkey accept connections from cloud1 and cloud2 only, the bank
  importer only from Caddy. `db-firewall.sh` sets this up before Docker starts. Each app has its own
  database user, which cannot open the databases of the others.
- The NFS share is exported to those two addresses only.
- After a power cut, cloud1 and cloud2 wait until cloud-data is up before they
  start Docker.

## The media library in Nextcloud

Once, in the servarr VM: `cd ~/servarr && sudo bash setup-samba.sh` (docs/08).
Then as Nextcloud admin enable the app *External storage support* and open
*Administration settings → External storage*:

| Field | Value |
|-------|-------|
| Folder name | `Media` |
| External storage | SMB/CIFS |
| Host, share | `10.0.0.20`, `media` |
| Username, password | `media` and the password you gave `setup-samba.sh` |

These are the same files that Jellyfin and the *arrs use, readable and writable.

## Firefly III

Open `http://money.home.lan` and register. The first account is the owner. Create
your asset accounts, then connect your banks.

### Connecting your banks

| Provider | Covers | Use it when |
|----------|--------|-------------|
| **Enable Banking** | banks in the EEA, Revolut included | the normal choice. Free for your own accounts ("restricted mode") |
| GoCardless Bank Account Data | banks in the EEA | you already have an account there |
| CSV or camt.053 file | any bank that can export one | your bank is not covered |

The importer has no login of its own, so Caddy asks for one: name `bank`, password
from the node that runs container 102:

```bash
pct exec 102 -- cat /root/importer.password
```

Port 8081 itself answers only to Caddy.

**Set up Enable Banking**, once:

1. Install Caddy's certificate on the computer you use for this (docs/09). Enable
   Banking insists on https for real accounts.
2. Sign up at [enablebanking.com](https://enablebanking.com) and register an
   application. Environment: *Production*. Redirect URL, exactly:
   `https://money-import.home.lan/eb-callback`. You get an application ID and a
   private key file (`.pem`).
3. In their control panel choose *Activate by linking accounts* and link each of
   your bank accounts. Accounts that are not linked there are never sent to you.
4. Copy the key file to the VM and give it to the importer:

   ```bash
   scp KEY.pem cloud@10.0.0.22:eb.pem
   ssh cloud@10.0.0.22
   sudo install -o 33 -g 33 -m 400 eb.pem /mnt/clouddata/config/firefly-importer/keys/enablebanking.pem
   rm eb.pem
   ```

5. In Firefly open `http://money.home.lan/profile/oauth` and create a
   **Personal Access Token**.
6. In `~/cloud-data/.env` set `ENABLE_BANKING_APP_ID` and `FIREFLY_ACCESS_TOKEN`,
   then run `docker compose up -d`.

**For each bank**: open the importer, choose *Enable Banking*, pick the bank,
approve in the bank's app or site, assign the accounts, import. At the end
download the import configuration, a `.json` file. Copy it to the VM and put it
in the import directory:

```bash
sudo install -o 33 -g 33 -m 600 mybank.json /mnt/clouddata/config/firefly-importer/import/
```

**Every day at 06:30** a timer runs all saved configurations again. Transactions
that Firefly already has are skipped.

```bash
sudo systemctl start bank-import       # run it now
journalctl -u bank-import -n 20        # result of the last runs, with the reason of a failure
systemctl list-timers bank-import      # next run
```

Your consent at the bank expires, usually after 90 to 180 days. The run then fails
with an error in that journal until you approve again in the importer and replace
the saved configuration. Set a
reminder in your calendar. Banks also limit how often you may ask per day; once is
fine.

**CSV files**: importer → *File import*. The first time you say what each column
means. Save the configuration for the next time.

(Not tested here: the Enable Banking steps need a real bank account. The daily
run was tested with a CSV file.)

## Paperless-ngx (documents)

`http://paperless.home.lan`, user `admin`, password: `grep PAPERLESS_ADMIN
~/cloud-data/.env`. It only answers under that name, not under the IP address.

It reads the text in a scan or photo, tags the document and makes it searchable.
Three ways in:

- upload in the browser or with one of the
  [phone apps](https://github.com/paperless-ngx/paperless-ngx/wiki/Related-Projects)
- put files into `/mnt/clouddata/paperless/consume` on cloud-data, for example
  from a network scanner
- by mail: *Mail* in the menu on the left

English, German, French, Italian and Spanish are built in. Set the one to use in
`PAPERLESS_OCR_LANGUAGE`; two at once is `spa+eng`. Install others with
`PAPERLESS_OCR_LANGUAGES`.

For a copy that does not depend on Paperless:
`docker exec paperless document_exporter ../export` writes all documents to
`/mnt/clouddata/paperless/export`.

## SearXNG (private web search)

`http://search.home.lan` asks other search engines for you and combines the
results, without accounts or tracking.

- As the browser's search engine: `http://search.home.lan/search?q=%s`
- Settings for yourself: *Preferences* on the page. For everyone:
  `/mnt/clouddata/config/searxng/settings.yml`, then
  `docker compose restart searxng`.
- The JSON output that the AI assistant uses (docs/16) is already on.

## Household apps

| App | URL | What | First steps |
|-----|-----|------|-------------|
| Karakeep | `bookmarks.home.lan` | bookmarks, read-it-later | sign up, then set `KARAKEEP_DISABLE_SIGNUPS=true` |
| Mealie | `recipes.home.lan` | recipes, meal planning | ⚠ log in as `changeme@example.com` / `MyPassword`, change both at once |
| Grocy | `grocy.home.lan` | groceries, chores, expiry dates | ⚠ log in as `admin` / `admin`, change the password at once |
| BookStack | `wiki.home.lan` | household wiki | ⚠ log in as `admin@admin.com` / `password`, change both at once |
| Homebox | `inventory.home.lan` | home inventory | register, then set `HOMEBOX_ALLOW_REGISTRATION=false` |
| FreshRSS | `rss.home.lan` | news reader | go through the setup page at once: whoever opens it first becomes admin |
| ArchiveBox | `archive.home.lan` | local copies of web pages; nothing is sent to archive.org | user `admin`, password `ARCHIVEBOX_ADMIN_PASSWORD` in `.env` |
| Element | `https://element.home.lan` | family chat (Matrix) | see below |

⚠ Four apps start with a published default password: **Mealie, Grocy, BookStack
and Guacamole** (docs/15). Until you change it, anyone on your LAN or VPN can log
in as admin. All other passwords and keys are random, in `~/cloud-data/.env`.

### Family chat

Install Caddy's certificate on each device first (docs/09): Element does not run
on a page without https. Then open `https://element.home.lan`, choose *Create
account* and enter `MATRIX_REGISTRATION_TOKEN` from `.env` when asked. For the
phone app the server is `https://matrix.home.lan`; an app that ignores
certificates you installed yourself cannot connect, the browser can.

The chat server does not talk to other Matrix servers.

### Karakeep with your own AI

Off by default. Create an API key in Open WebUI (docs/16), set it as
`KARAKEEP_AI_KEY` in `~/cloud-data/.env` and run `docker compose up -d`. New text
bookmarks and web pages then get tags from your own model. On a CPU this takes a
while per bookmark; it runs in the background.

## Taiga (project boards)

Optional, about nine more containers. In cloud-data:

```bash
cd ~/cloud-data && sudo bash setup-taiga.sh
# a minute later, create your admin account:
cd /opt/taiga-docker && sudo docker compose exec taiga-back python manage.py createsuperuser
```

Then log in at `http://taiga.home.lan`. Nobody can register by themselves: add
users at `http://taiga.home.lan/admin/`. There is no mail server, so invitations
end up in `docker logs` of the `taiga-back` container. Real mail settings go into
`/opt/taiga-docker/.env`. Run the script again after a change of `DOMAIN`.

## Updates

Versions are pinned, because a new version of most of these apps converts its data
and there is no way back except a backup. To raise one:

1. Read the release notes of the app.
2. Back up VM 202 (docs/09).
3. Change the version in `cloud/data/docker-compose.yml` in the repo (Taiga: at the
   top of `cloud/data/setup-taiga.sh`) and copy the repo to a node.
4. Run `bash deploy-guest.sh cloud-data` there. For Taiga also run
   `setup-taiga.sh` in the VM again.
5. In the VM remove the old images: `docker image prune -af`.

| Image | Pay attention to |
|-------|------------------|
| `postgres:17`, `mariadb:11.8`, `valkey:8-alpine` | small updates arrive with the command below. A new **major** version of Postgres does not read the old files: dump and restore |
| `karakeep` + `meilisearch` | raise both together, to the pair in Karakeep's own `docker-compose.yml` for that release |
| `guacamole` + `guacd` | same version for both; new versions can need a schema upgrade script |
| `archivebox` | 0.7.4 is the last stable release. `latest` is a pre-release |
| `paperless-ngx`, `firefly`, `mealie`, `bookstack` and the rest | do not skip major versions |

Small updates, for the images without an exact version:

```bash
cd ~/cloud-data && docker compose pull && docker compose up -d && docker image prune -f
```

A new app that needs Postgres gets a line in `cloud/data/init-dbs.sh`. The next
deploy creates its database.

### Upgrading Nextcloud

Plan a few minutes without Nextcloud. Two rules: **one major version at a time**
(35 → 36, never 35 → 37), and never two different versions running on the shared
files.

1. In Nextcloud check that your apps support the new version. Back up VM 202.
2. Change the version in `cloud/app/nextcloud/Dockerfile` and copy the repo to a
   node.
3. Stop cloud2:

   ```bash
   ssh cloud@10.0.0.24 'cd cloud-app && docker compose down'
   ```

4. On the node, upgrade cloud1. This converts the shared files and the database.
   When the command returns, Nextcloud is back:

   ```bash
   bash deploy-guest.sh cloud1
   ```

5. Then start cloud2 with the same version: `bash deploy-guest.sh cloud2`.

If an upgrade is interrupted, by a power cut for example, Nextcloud stays in
maintenance mode and does not continue by itself. The deploy of cloud1 then ends
with "nextcloud is unhealthy" after about 20 minutes. Leave cloud2 off and finish
the upgrade on cloud1:

```bash
docker exec -u www-data nextcloud php occ upgrade
docker exec -u www-data nextcloud php occ maintenance:mode --off
```

Then deploy cloud1 again, which also starts the background jobs, and go on with
step 5. If `occ upgrade` fails, read `docker logs nextcloud`. There is no downgrade: the way
back is the backup of VM 202 and the old version number.

## If you ever need more

- **A third Nextcloud server** needs changes in several places: another VM in
  `cluster.env`, `deploy-guest.sh` and `scripts/13`, its address in the NFS export
  and `db-firewall.sh` of cloud-data, and in the Caddyfile.
- **No single cloud-data** would take replicated Postgres, a Valkey failover and
  files on CephFS. That is a different project, and hard to justify at home.

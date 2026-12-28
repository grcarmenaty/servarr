# Servarr: a three-node home server

Documentation and scripts to build a home server cluster from second-hand
hardware: **Proxmox VE** on three machines, **Ceph** as shared storage, about
forty services on top, and a **NAS** for media and backups on the old hard disks.

- **To build it, follow [`RUNBOOK.md`](RUNBOOK.md)** from top to bottom.
- To understand it first, read [`docs/00-this-cluster.md`](docs/00-this-cluster.md).

> **Status: not yet built on real hardware.** The scripts are tested against a
> simulated Proxmox, and many of the services were started in containers.

## What you get

| | |
|---|---|
| Media | Jellyfin, requests, automated downloads through a VPN, audiobooks, books, games |
| Personal cloud | Nextcloud on two servers, photos, documents, finances, recipes, wiki, chat |
| Home | Home Assistant, ad blocking, VPN access from outside, one start page |
| AI | a private assistant and voice on your own hardware, ready for up to three Tesla P40 cards |
| Upkeep | alerts, a daily report by the local AI with fixes you approve, monitoring, backups |

If one node fails, its services start again on the other two. Films and music are on the NAS and
need it to be on. Only Wazuh
waits for its machine to return, unless you add memory (docs/06).

```
                  router 10.0.0.254
       ┌───────────────┼───────────────┐  1 GbE: home network
   ┌───┴───┐       ┌───┴───┐       ┌───┴───┐
   │ node1 │       │ node2 │       │ node3 │
   │ 4 disks       │ 4 disks       │ 4 disks + AI
   └─┬───┬─┘       └─┬───┬─┘       └─┬───┬─┘
     │   └───────────┘   └───────────┘   │  10 GbE: Ceph, direct cables
     └───────────────────────────────────┘

   and on the home network: the NAS, 6 disks of 3 TB, for media and backups
```

## Where things are

| Path | Contents |
|------|----------|
| `RUNBOOK.md` | the build, step by step |
| `docs/00`–`07` | the cluster: plan, hardware, network, installation, Ceph, availability, troubleshooting |
| `docs/08`–`11` | the services: media, core services and backups, personal cloud, photos |
| `docs/12` | every program used, with licence and links |
| `docs/13`–`14` | security, monitoring, Wazuh |
| `docs/15` | desktops on demand |
| `docs/16`–`18` | the AI server; AI-led maintenance; adding Tesla P40 cards |
| `docs/19`–`20` | the NAS for media and backups; what to buy, and when |
| `docs/21` | the security guard: alarms from Wazuh on your phone, judged by the local model |
| `scripts/cluster.env` | **all settings.** Private ones go in `cluster.local.env` |
| `scripts/` | run on the nodes, numbered in order; `deploy-guest.sh` installs a stack in its VM |
| `servarr/ cloud/ photos/ wazuh/ ai/` | what runs inside each VM |
| `aiops/` | the maintenance agent: alerts, reports, decisions and their guardrails |
| `prices/` | the weekly price check: current table, history, your limits (docs/20) |
| `tests/` | runs the scripts against a simulated Proxmox |

## Rules worth remembering

- Never set a Ceph pool to `size=2` or `min_size=1` to save space.
- Never restart two nodes at once. Wait for `HEALTH_OK` in between.
- Keep Ceph below 55% full.
- Copies inside the cluster are not a backup.
- System disks are not encrypted and hold the keys of all the others. Wipe them
  before you give one away.

## Before you change something

```bash
bash scripts/validate-repo.sh    # seconds: syntax, ports, addresses, memory, disk space.
                                 # Needs git, python3-yaml and bash 4 or newer (not macOS's)
bash tests/run.sh                # a minute or two, needs Docker: runs the scripts
```

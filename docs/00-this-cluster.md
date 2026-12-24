# 00 — This cluster: the plan

What is built from what, and why it is divided this way. The steps are in
[`RUNBOOK.md`](../RUNBOOK.md); the numbers live in `scripts/cluster.env`.

## Hardware (three nodes)

| Part | Per node | Use |
|------|----------|-----|
| CPU | Ryzen 7 class | set `VM_CPU_TYPE` if the three are not the same model |
| Memory | 64 GB | see *Memory* |
| Network | 1× 1 GbE | home network, guests, Proxmox web page |
| | 2× 10 GbE | direct cables between the nodes for Ceph (docs/02) |
| Disks | one NVMe SSD | Proxmox itself, and later the models of a P40 (docs/18) |
| | part of that NVMe, or an SSD of its own | the databases of the Ceph disks (docs/05) |
| | two 3 TB + four 1 TB | Ceph, encrypted, **as far as they still work** (below) |
| Graphics | GTX 960 in one node | optional: a desktop VM (docs/15) |
| | Tesla P40, **planned: one per node** | the AI server (docs/18) |

## Disk space

```
raw            3 nodes × 10 TB         = 30 TB
three copies   30 / 3                  = 10 TB
safe to fill   55 % of that            =  5.5 TB
```

Why not all 10: with three nodes, the data of a failed disk can only be rebuilt on the
other disks *of the same node*. A 3 TB disk is a third of its node. Fuller than
that, one dead disk can bring all storage to a stop.

### The disks are old: test first, then plan

*Each node*, any time, also before Proxmox from a live USB stick. It only reads:

```bash
bash test-disks.sh --long        # starts the full test in all disks, 6-8 hours
bash test-disks.sh               # afterwards: a verdict for each disk
```

Leave out what is `BAD`. Then **spread the good disks evenly**: every node holds one complete
copy, so the node with the least space decides for all three. Disks can move between
machines freely at this point. Write the result into `OSD_DISKS_TB` in `cluster.env` and run
`validate-repo.sh`:

| The weakest node has | Safe to fill | The planned guests (4.5 TB) |
|---|---|---|
| 3 3 1 1 1 1 | 5.5 TB | fit |
| 3 3 1 1 1 | 4.95 TB | fit |
| 3 3 1 1 | 4.1 TB | media disk 450 GB smaller |
| 3 1 1 1 1 | 3.25 TB | media disk 1.2 TB smaller |
| 3 3 | 2.4 TB | media disk 2.1 TB smaller |

The media disk is `SERVARR_DATA_GB`, 2500 now. It is easy to enlarge later, when you
add disks.

Guest disks are created large but only take the space they use. Their sizes add up
to less than the safe amount, so no single guest can fill the cluster. Before
you enlarge one, or keep backups on `cephfs`, change the size in `cluster.env` and
run `bash scripts/validate-repo.sh`.

Proxmox counts in GiB and Ceph in TiB: 30 TB is shown as about 27.3 TiB.

## Memory

A 64 GB node has roughly 43 GB for guests: Ceph takes 2.5 GB for each of its six
disks, and Proxmox and the Ceph services a few more. When a node fails, the other
two have to carry its guests as well. `validate-repo.sh` checks both cases for no, one,
two and three P40 cards in any combination of nodes, and prints what is left. With cards
it is 2.5 GB in the worst case, so **the cluster is full**: something has to go
before anything big is added.

| Node | Guests by default |
|------|-------------------|
| node1 | Home Assistant, cloud1, photos, adguard, kuma, aiops. Later gpu1 |
| node2 | cloud-data, cloud2, caddy, wireguard, adguard2, ntfy, forgejo. Later gpu2 |
| node3 | servarr, AI server, Wazuh. Later gpu3 |

Change it in `GUEST_NODE`. Keep cloud1/cloud2 and adguard/adguard2 apart.

## What survives what

| Failure | Result |
|---------|--------|
| one disk | nothing noticeable; Ceph rebuilds |
| one node | its guests restart elsewhere in a few minutes; DNS and one Nextcloud server keep running (docs/06) |
| node3 | as above, but Wazuh is gone until it returns: it is not in HA (`HA_ENROLL_WAZUH`) |
| a node with a P40 | the other cards answer, or the slow CPU model if there is none. Chats and accounts stay |
| two nodes | everything stops until one is back |
| fire, theft, a wrong command | only a backup outside the cluster helps (docs/09) |

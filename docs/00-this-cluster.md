# 00 — This cluster: the plan

What is built from what, and why it is divided this way. The steps are in
[`RUNBOOK.md`](../RUNBOOK.md); the numbers live in `scripts/cluster.env`.

## Hardware (three nodes)

| Part | Per node | Use |
|------|----------|-----|
| CPU | Ryzen 7 class, **different models** | the VMs use only what all of them have (`VM_CPU_TYPE`), so they can move freely |
| Memory | 64 GB | see *Memory* |
| Network | 1× 1 GbE | home network, guests, Proxmox web page |
| | 2× 10 GbE | direct cables between the nodes for Ceph (docs/02) |
| Disks | one NVMe SSD | Proxmox itself, and later the models of a P40 (docs/18) |
| | part of that NVMe, or an SSD of its own | the databases of the Ceph disks (docs/05) |
| | four 1 TB hard disks | Ceph, encrypted, **as far as they still work**. Later three 1.92 TB SSDs (docs/20) |
| | two 3 TB hard disks | go to the NAS |
| Graphics | GTX 960 in one node | optional: a desktop VM (docs/15) |
| | Tesla P40, **planned: one per node** | the AI server (docs/18) |

And a fourth machine, the **NAS** (docs/19): the six 3 TB disks, for media and backups, with 32 GB of memory.

## Disk space

Films, music and downloads live on the NAS. The cluster holds the rest: apps, databases, photos,
documents. The disks of all planned guests add up to 1.9 TB.

```
                    now: 4 × 1 TB per node      later: 3 × 1.92 TB SSD per node
raw                 12 TB                       17.3 TB
three copies         4 TB                        5.8 TB
safe to fill         2.2 TB                      3.2 TB
```

Why not all of it: with three nodes, the data of a failed disk can only be rebuilt on the
other disks *of the same node*. Fuller than that, one dead disk can bring all storage to a stop.

### Every machine is a little different: list them

*Each machine*, also from a live USB stick. It reads only, and leaves out serial numbers:

```bash
bash show-hardware.sh
```

It shows processor, memory, slots, network ports (SFP+ or RJ45), graphics and disks, and what will be
a problem. Fast or slow processors matter little here, with one exception: put the AI server
(`GUEST_NODE[207]`) on the fastest one as long as no node has a P40.

### The disks are old: test first, then plan

*Each node*, any time, also before Proxmox from a live USB stick. It only reads:

```bash
bash test-disks.sh --long        # starts the full test in all disks, 6-8 hours
bash test-disks.sh               # afterwards: a verdict for each disk
```

Leave out what is `BAD`. The good 3 TB disks go to the NAS: four at least, six are better. Then
**spread the rest evenly**: every node holds one complete copy, so the node with the least space
decides for all three. Disks can move between machines freely at this point. Write the result into
`OSD_DISKS_TB` in `cluster.env` and run `validate-repo.sh`:

| The weakest node has | Safe to fill | The planned guests (1.9 TB) |
|---|---|---|
| 1.92 1.92 1.92 (SSDs) | 3.2 TB | fit |
| 1 1 1 1 | 2.2 TB | fit |
| 3 1 1 | 1.55 TB | does not fit: one big disk among small ones helps little |
| 1 1 1 | 1.65 TB | make `PHOTOS_DATA_GB` or `CLOUDDATA_DATA_GB` 150 GB smaller each |
| 1 1 | 0.8 TB | not enough: buy the SSDs first |

**All media in the cluster instead** (`MEDIA_ON="ceph"`) adds 2.5 TB: that needs two 3 TB and four 1 TB
disks per node, or three SSDs of 3.84 TB, and a backup target elsewhere. With six disks and a P40, also
set `OSD_MEMORY_TARGET` to `2147483648`, or the guests of a failed node no longer fit.

Guest disks are created large but only take the space they use. Their sizes add up
to less than the safe amount, so no single guest can fill the cluster. Before
you enlarge one, or keep backups on `cephfs`, change the size in `cluster.env` and
run `bash scripts/validate-repo.sh`.

Proxmox counts in GiB and Ceph in TiB: 30 TB is shown as about 27.3 TiB.

## Memory

A 64 GB node has roughly 48 GB for guests: Ceph takes 2.5 GB for each of its four
disks (4 GB for each of three SSDs), and Proxmox and the Ceph services a few more. When a node fails, the other
two have to carry its guests as well. `validate-repo.sh` checks both cases for no, one,
two and three P40 cards in any combination of nodes, and prints what is left. With cards
it is 3.5 GB in the worst case (1.5 GB with SSDs), so **the cluster is full**: something has to go before
anything is added. Without a card it is 2.5 GB (0.5 GB with SSDs), because the AI server then runs the big model on the
processor (docs/16): `AI_CPU_MODEL="small"` gives 9 GB back.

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

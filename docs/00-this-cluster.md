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
| Disks | one 1 TB | Proxmox itself; the SSD, if there is one |
| | three 1 TB + two 3 TB | Ceph, encrypted |
| Graphics | GTX 960 in one node | optional: a desktop VM (docs/15) |
| | Tesla P40, **planned: one per node** | the AI server (docs/18) |

If some 1 TB data disks are SSDs, you can put them in a pool of their own: docs/05,
and set `MEDIA_POOL` before creating guests.

## Disk space

```
raw            3 nodes × 9 TB          = 27 TB
three copies   27 / 3                  =  9 TB
safe to fill   55 % of that            =  4.95 TB
```

Why only 55%: with three nodes, the data of a failed disk can only be rebuilt on the
other disks *of the same node*. A 3 TB disk is a third of its node. Fuller than
that, one dead disk can bring all storage to a stop.

Guest disks are created large but only take the space they use. Their sizes add up
to less than the safe amount, so no single guest can fill the cluster. Before
you enlarge one, or keep backups on `cephfs`, change the size in `cluster.env` and
run `bash scripts/validate-repo.sh`.

Proxmox counts in GiB and Ceph in TiB: 27 TB is shown as about 24.6 TiB.

## Memory

A 64 GB node has roughly 43 GB for guests: Ceph takes 3 GB for each of its five
disks, and Proxmox and the Ceph services a few more. When a node fails, the other
two have to carry its guests as well. `validate-repo.sh` checks both cases for no, one,
two and three P40 cards in any combination of nodes, and prints what is left. With two or
three cards it is 2.5 GB in the worst case, so **the cluster is full**: something has to go
before anything big is added.

| Node | Guests by default |
|------|-------------------|
| node1 | servarr, Home Assistant, cloud1, photos, adguard, kuma, aiops. Later gpu1 |
| node2 | cloud-data, cloud2, caddy, wireguard, adguard2, ntfy, forgejo. Later gpu2 |
| node3 | AI server, Wazuh. Later gpu3 |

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

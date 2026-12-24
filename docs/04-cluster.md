# 04 — Forming the Proxmox Cluster

Three standalone Proxmox installs become one cluster with a shared web
UI, shared configuration, and quorum-based membership (corosync).

## Before you start

- All three nodes installed, updated, `01-post-install.sh` run, mesh cabled and
  configured (docs/02). The script checks that every node answers on both networks.
- All nodes can resolve and ping each other by name (`/etc/hosts`).
- Node clocks in sync (`chronyc tracking` → small offset).
- **No VMs exist yet** on node2/node3 — joining a cluster requires the
  joining node to have no guests. Do this before creating anything.

## Create the cluster (on node1 only)

```bash
bash /root/servarr/scripts/02-create-cluster.sh create
# equivalent to: pvecm create homelab --link0 10.0.0.11 --link1 10.10.10.11
```

Corosync gets **two** heartbeat links: link0 on the LAN, link1 on the
10 GbE mesh. If either network fails or floods, quorum survives on the
other. The script then waits for quorum and pins live migration to the mesh
(`migration: secure,network=10.10.10.0/24` in `/etc/pve/datacenter.cfg`).
Running it again is safe and repairs that setting if it is missing.

(GUI alternative: *Datacenter → Cluster → Create Cluster*, add the mesh
IP as a second link.)

## Join node2 and node3

On **node2** (then repeat on node3):

```bash
bash /root/servarr/scripts/02-create-cluster.sh join
# equivalent to: pvecm add 10.0.0.11 --link0 <this-LAN-ip> --link1 <this-mesh-ip>
```

- Confirm the fingerprint, enter node1's root password.
- Or GUI: on node1 *Datacenter → Cluster → Join Information → Copy*, then
  on node2 *Datacenter → Cluster → Join Cluster → paste*.

Join nodes **one at a time** — wait for the first join to finish before
starting the second.

If a join fails with *hostname verification failed*, node1's certificate does
not contain its LAN address. On node1: `pvecm updatecerts --force`, then
`systemctl restart pveproxy`, then join again.

## Verify

```bash
pvecm status
```

Expected: `Nodes: 3`, `Quorate: Yes`, all three IPs in the membership
list. `corosync-cfgtool -s` shows both links as `connected`. The web UI on any node now shows all three under *Datacenter*.

```
Votequorum information
~~~~~~~~~~~~~~~~~~~~~~
Expected votes:   3
Total votes:      3
Quorum:           2
```

## Understanding quorum (read this once, it explains later surprises)

- 2 of 3 votes are required for the cluster to be *quorate*.
- **One node down:** the other two keep working. HA restarts the dead node's
  guests on them (docs/06).
- **Two nodes down: everything stops.** Ceph also needs two of three nodes, so
  all guest disks freeze. With HA active, the surviving node resets itself after
  about 60 seconds without quorum; that is how HA makes sure a guest never runs
  twice. This is by design.
- `pvecm expected 1` does **not** get you out of this. It only makes `/etc/pve`
  writable again. It does not bring the storage back, so no guest starts. The fix
  is to get a second node running. If two nodes are lost for good, restore from
  the off-cluster backup (docs/09).
- So never power off two nodes at the same time, also not for maintenance.

## Useful cluster facts

- `/etc/pve` is now a cluster filesystem — files written there (storage
  config, VM configs) appear on all nodes at once.
- Any node's web UI manages the whole cluster.
- Root on one node can log in to the others with a key. Proxmox keeps the host
  keys per node, so a plain `ssh node2` may ask you to confirm the host key the
  first time, and fails in a script. The repo's scripts use the right key file
  (`node_ssh` in `scripts/lib.sh`).

Next: the cable-loss-proof mesh (docs/02, step 3), then `docs/05-ceph.md`.

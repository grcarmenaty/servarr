# 02 — Network Plan

Two networks:

| Network | Interface | Carries |
|---------|-----------|---------|
| LAN 10.0.0.0/24 | 1 GbE → `vmbr0` | web UI, SSH, VM/container traffic, internet, corosync link0 |
| Ceph mesh 10.10.10.0/24 | 2× 10 GbE, direct cables | all Ceph traffic, live migration, corosync link1 |

Decide all addresses **before** installing anything; changing them after
the cluster and Ceph exist is painful. Put your real values in
`scripts/cluster.env` (`NODE_IPS`, `LAN_CIDR`, `LAN_GATEWAY`, `CEPH_IPS`,
`CEPH_NETWORK`). The scripts read everything from there.

## Address plan

| Node | Hostname | LAN (vmbr0) | Ceph mesh |
|------|----------|-------------|-----------|
| node1 | node1.home.lan | 10.0.0.11 | 10.10.10.11 |
| node2 | node2.home.lan | 10.0.0.12 | 10.10.10.12 |
| node3 | node3.home.lan | 10.0.0.13 | 10.10.10.13 |

- LAN IPs must be **static** (set in the installer).
- The mesh subnet has no gateway, no DHCP, no switch — it exists only on
  the three cables.
- Pick final hostnames now; renaming a clustered node is miserable.

## The 10 GbE full mesh (no switch required)

With 3 nodes × 2 ports, each node connects directly to both others —
a triangle of three cables (DAC/SFP+ or Cat6a depending on your NICs).
Every node reaches every other node over a dedicated point-to-point
10 Gb link. This is the standard Proxmox "full mesh Ceph" topology and
it saves you a 10G switch entirely.

Pick a convention and physically label the ports: on every node, **port X
goes to the next node, port Y to the previous one** (wrap around):

```
        node1
       X ↓  ↑ Y
node2 Y ←──┘└──→ node3 X   …i.e.:  node1:X→node2:Y,  node2:X→node3:Y,  node3:X→node1:Y
```

### Step 1: find the port names

The installer leaves unused ports switched off, and a port that is off
reports no link and no speed, cable or not. This command switches every
port on and lists them. Run it on all three nodes, then once more on each
(a link needs both ends up):

```bash
bash /root/servarr/scripts/00-ceph-mesh-network.sh ports
```

Ports with `10000` Mb/s are the mesh ports. To tell X from Y, unplug one
cable and run it again.

### Step 2: the routed mesh

```bash
bash /root/servarr/scripts/00-ceph-mesh-network.sh <port X> <port Y>
```

Run it on every node. It shows the change to `/etc/network/interfaces`,
asks, keeps a backup of the old file, and applies the change. If you mixed
up X and Y, run it again with the ports the other way round.

Both ports get the node's *same* mesh address, plus a host route per peer
out of the right port. The result on **node1**, with X = `nic1` and
Y = `nic2`:

```
auto nic1
iface nic1 inet static
    address 10.10.10.11/24
    mtu 9000
    up ip route replace 10.10.10.12/32 dev nic1
    down ip route del 10.10.10.12/32 dev nic1 || true

auto nic2
iface nic2 inet static
    address 10.10.10.11/24
    mtu 9000
    up ip route replace 10.10.10.13/32 dev nic2
    down ip route del 10.10.10.13/32 dev nic2 || true
```

MTU 9000 (jumbo frames) is safe here: each link is a direct cable and the
script sets both ends the same.

### What a dead cable does

With this simple routed mesh, **one dead cable freezes the guests**.
Suppose the cable between node1 and node2 fails. Traffic does not go around
through node3. Every piece of data has a copy on both node1 and node2, so
their disks can no longer confirm writes to each other. But both still talk
to node3, and Ceph only declares a disk down when two *other* hosts report
it, so nothing is marked down. Writes simply hang. The Proxmox cluster
itself stays up, because corosync falls back to the LAN.

Until the cable is replaced: **shut down one of the two nodes at its ends**
(`poweroff`, not reboot). Ceph then has a clear situation, two complete
nodes, and I/O resumes. HA restarts that node's guests on the others.

### Step 3 (recommended): a mesh that survives a dead cable

Proxmox VE 9 can run a routing protocol (OpenFabric) over the same three
cables. A dead cable is then detected and its traffic goes through the third
node. The addresses stay the same, so nothing else in these docs changes.

**When:** after the cluster is formed (docs/04) and **before Ceph**
(docs/05). The mesh is down for about a minute while you switch. If Ceph is
already running, shut down all guests and run `ceph osd set noout` first,
and `ceph osd unset noout` afterwards.

```bash
# 1. On every node: the routing software (often already there)
apt update && apt install -y frr frr-pythontools

# 2. On node1: describe the fabric. Nothing changes yet.
#    Use each node's own port names, in any order.
pvesh create /cluster/sdn/fabrics/fabric --id ceph --protocol openfabric \
  --ip_prefix 10.10.10.0/24 --hello_interval 1 --csnp_interval 2
pvesh create /cluster/sdn/fabrics/node/ceph --node_id node1 --protocol openfabric \
  --ip 10.10.10.11 --interfaces name=nic1 --interfaces name=nic2
pvesh create /cluster/sdn/fabrics/node/ceph --node_id node2 --protocol openfabric \
  --ip 10.10.10.12 --interfaces name=nic1 --interfaces name=nic2
pvesh create /cluster/sdn/fabrics/node/ceph --node_id node3 --protocol openfabric \
  --ip 10.10.10.13 --interfaces name=nic1 --interfaces name=nic2

# 3. On every node: take the fixed addresses off the ports
bash /root/servarr/scripts/00-ceph-mesh-network.sh <port X> <port Y> --fabric

# 4. On node1: apply. Routes appear within about a minute.
pvesh set /cluster/sdn
```

Check on each node:

```bash
vtysh -c "show openfabric neighbor"     # both other nodes, state Up
ip route | grep openfabric              # one route per peer
```

Then test it: unplug one mesh cable. Both peers must still answer a ping
within about 15 seconds, and the route to one of them now uses the other
port. The same steps exist in the GUI: *Datacenter → SDN → Fabrics*
([Proxmox wiki](https://pve.proxmox.com/wiki/Full_Mesh_Network_for_Ceph_Server)).

How far this was tested: all commands above, and a cable loss with both
variants, on three containers running the PVE 9.3 packages with virtual
cables and a small Ceph cluster. The simple mesh hung as described; the
fabric recovered after about 9 seconds. It was not tested on real 10 GbE
cards.

### Alternative: you own a 10G switch

Skip the mesh: connect one 10G port per node to the switch, give it the
10.10.10.x/24 address directly, done (optionally LACP-bond both ports).
Everything else is identical — same subnet, same scripts except
`00-ceph-mesh-network.sh` (write one plain static stanza instead).

## vmbr0 — the 1 GbE LAN bridge

The installer creates this from the NIC you select during install (pick
the **1 GbE**, not a 10G port). Port names differ per machine:

```
iface nic0 inet manual

auto vmbr0
iface vmbr0 inet static
    address 10.0.0.11/24
    gateway 10.0.0.254
    bridge-ports nic0
    bridge-stp off
    bridge-fd 0
```

All VMs/containers attach to `vmbr0`. (VM-to-VM traffic between nodes
crosses the 1 GbE LAN; if some day two VMs need 10G between them, a
second bridge on the mesh ports is possible — not worth the complexity
now.)

## What rides on which link

- **Corosync**: link0 = LAN, link1 = mesh (configured by
  `scripts/02-create-cluster.sh`). Two independent heartbeat paths means
  one flooded or failed network does not cost you quorum.
- **Ceph public network** = 10.10.10.0/24 (set at `pveceph init`). With
  only 3 nodes there's no benefit splitting a separate cluster network.
- **Live migration** over the mesh: `02-create-cluster.sh` sets
  `migration: secure,network=10.10.10.0/24` in
  `/etc/pve/datacenter.cfg`, so VM moves do not fill the LAN.

## /etc/hosts — on every node

The nodes must find each other without DNS (the DNS servers are guests of
this cluster). `01-post-install.sh` writes this from `cluster.env`:

```
127.0.0.1 localhost
10.0.0.11 node1.home.lan node1
10.0.0.12 node2.home.lan node2
10.0.0.13 node3.home.lan node3
```

## Verification checklist

From **each** node, after cabling and running the mesh script:

```bash
# LAN
ping -c2 10.0.0.11 && ping -c2 10.0.0.12 && ping -c2 10.0.0.13
# mesh — both peers, each via its own cable
ping -c2 10.10.10.11 && ping -c2 10.10.10.12 && ping -c2 10.10.10.13
# jumbo frames actually pass (8972 = 9000 - 28 header)
ping -c2 -M do -s 8972 10.10.10.12 && ping -c2 -M do -s 8972 10.10.10.13
# names resolve locally
getent hosts node1 node2 node3
# raw 10G throughput (optional; apt install iperf3): iperf3 -s on one node, then
iperf3 -c 10.10.10.12    # over 9 Gbit/s
```

Pinging a node's own address always works; what counts are the other two.
All good on all three nodes → `docs/04-cluster.md`.

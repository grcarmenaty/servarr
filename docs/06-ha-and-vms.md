# 06 — VMs, Live Migration, and High Availability

Guest disks live on Ceph, so every node can run every guest. This page covers
where guests go, what happens when a node dies, and how much fits.

## Creating the guests

The scripts `10`–`18` create them on `vm-pool`. Run each one **on every
node**: `GUEST_NODE` in `cluster.env` says which guest belongs where, and each
script only creates the ones planned for its node.

| Node | Guests |
|------|--------|
| node1 | Home Assistant, cloud1, photos, adguard, kuma, aiops. Later gpu1 |
| node2 | cloud-data, cloud2, caddy, wireguard, adguard2, ntfy, forgejo. Later gpu2 |
| node3 | servarr, wazuh, AI server. Later gpu3 (the P40 cards, docs/18) |

For VMs you make yourself:

- **Storage: `vm-pool`**, with *Discard* on, so deleted data is given back.
- **CPU type**: `host` is only safe for live migration when all three CPUs are
  the same model (`lscpu | grep 'Model name'` on each). Otherwise use `x86-64-v3`, which every
  Ryzen has. That is what the scripts use (`VM_CPU_TYPE` in `cluster.env`). If you change it to
  `host`, they compare the nodes and stop before they create a VM that could crash when it moves.
- Install `qemu-guest-agent` in the VM and enable it under *Options*: clean
  shutdowns, and the IP address shows in the GUI.
- Keep ISO images on `cephfs`, so every node sees them.

## Moving guests

Only memory is copied, over the 10 GbE mesh:

```bash
ha-manager migrate vm:200 node2               # a guest that HA manages
qm migrate 206 node2 --online                 # a VM without HA, on its own node
pct migrate 109 node2 --restart               # a container without HA
```

Containers cannot move while running: they restart on the other node, which
takes a few seconds. Or right-click the guest → *Migrate*.

**Before you work on a node** (updates, hardware):

```bash
ha-manager crm-command node-maintenance enable node3    # HA guests move away
# move or shut down the guests without HA, wait until all are gone, then reboot or repair node3
ha-manager crm-command node-maintenance disable node3   # they move back
```

Moving a guest by hand does not check whether it fits. Once there are P40 cards, shut
Wazuh down (`qm shutdown 206`) instead of moving it.

One node at a time, and wait for `HEALTH_OK` in `ceph -s` before the next. If
you just reboot a node without this, its guests stop and start again with it.

## High availability

HA means: if the node that runs a guest dies, another node starts it. It is a
restart, not a seamless takeover.

```bash
bash /root/servarr/scripts/20-enable-ha.sh      # any node, any time
```

The script

- puts all guests of `cluster.env` under HA, wherever they run, **except** those
  with `HA_ENROLL_WAZUH=no` / `HA_ENROLL_AI=no` and guests with a passed-through
  card. If one of those is under HA, it is taken out;
- adds two rules: cloud1 and cloud2, and adguard and adguard2, never share a node.
  In a fresh cluster this can take a minute or two, until the HA manager is up;
- sets the HA scheduler to `static`, so it compares the guests' configured memory
  when it picks a node. Proxmox's default only counts guests;
- lists guests that are not on their planned node, with the command to move them.

To take a guest out of HA by hand use `ha-manager remove <id> --purge 0`: without
`--purge 0` it also leaves its rule. Running the script again repairs that.

Run it again after creating guests or changing the `HA_ENROLL_*` values.

When a node dies:

1. Its guests are gone with it.
2. After about a minute without contact the node counts as lost. If it is still
   half alive, its watchdog resets it, so a guest never runs twice.
3. The other nodes start its HA guests. Expect 2–3 minutes in total, plus the
   time each service needs to boot. Measure it in the drill (RUNBOOK Phase 10).
4. **When the node returns, the guests stay where they are.** Move them back with
   the commands that `20-enable-ha.sh` prints. Otherwise the next failure starts
   from two full nodes and an empty one.

Do not put VMs with PCI passthrough or local disks under HA: they cannot start
anywhere else.

### What each service loses when a node dies

| Service | Redundancy | Outage |
|---------|-----------|--------|
| Ceph storage, Proxmox cluster | 3 copies, 3 votes | all disks pause for up to about half a minute, then normal; degraded until the node is back |
| DNS (adguard, adguard2) | 2, on different nodes, both handed out by DHCP | none, some lookups take a few seconds longer |
| Nextcloud (cloud1, cloud2) | 2, on different nodes | that pause plus seconds, **if** the node ran only the app server. 2–3 min or more if it also ran Caddy or cloud-data |
| cloud-data (databases, files, household apps) | HA restart | 2–3 min + startup of ~27 containers |
| servarr, Home Assistant, photos | HA restart | 2–3 min + startup |
| Caddy — **every `*.home.lan` address** — WireGuard, Kuma, ntfy, Forgejo, aiops | HA restart | about 2 min |
| AI server: chats, accounts, address | HA restart | 2–3 min + startup |
| AI server: answers | the other P40 cards, else a small model on the CPU | about 20 s |
| Wazuh | none by default | until the node returns, or you start it by hand (below) |
| a GPU worker, a desktop with a card | none | until its node returns |

With the planned placement, losing node1 leaves Nextcloud running; losing node2
takes it down for a few minutes, because Caddy and cloud-data are there.

## Starting a guest by hand after its node died

For guests without HA (Wazuh). `qm start` on another node fails with
*Configuration file … does not exist*, because the guest still belongs to the
dead node.

1. **Make sure the dead node is really off.** Pull its power cord. If it is only
   cut off from the network, the guest may still be running there, and two copies
   writing to one disk destroy it.
2. Check that a surviving node has room: `free -g`.
3. On that node:

   ```bash
   ID=206; DEAD=node3
   mv /etc/pve/nodes/$DEAD/qemu-server/$ID.conf /etc/pve/nodes/$(hostname)/qemu-server/
   qm start $ID
   # a container: use lxc/ instead of qemu-server/, and pct start $ID
   ```

4. When the node is back, the guest stays where it is now. Move it back with
   `qm migrate $ID $DEAD --online`.

Never do this with an HA guest: HA does it itself. It does not work for a guest
with a GPU (a `hostpci` line in its config), because the card is in the dead node.

If you did nothing, Wazuh starts again together with its node.

## Capacity

**The rule: any two nodes must be able to run everything that has to survive.**
Per node:

```
RAM a 64 GB node really has                     ~62   GB
− 6 OSDs × 2.5 GiB (OSD_MEMORY_TARGET)           15   GB
− Proxmox, Ceph MON/MGR/MDS, file cache           3.5 GB
= for guests                                    ~43.5 GB
```

`bash scripts/validate-repo.sh` does the sum from `cluster.env`, for zero to three
P40 cards in every combination of nodes: whether every node can hold its planned guests, whether the HA
guests of any one lost node fit on the other two, and whether all disks together
stay below the 55% limit (docs/05). **Run it before you change memory, disks or
placement, or add a guest.** It is the only place where the totals are kept; it
does not know guests that are not in `cluster.env`, such as desktop VMs.

Three things to know about the result:

- **Leaving a guest out of HA does not free memory by itself.** On a surviving
  node it keeps running and keeps its memory. The opt-out only means that Wazuh
  is not *added* to the survivors when its own node dies. A GPU worker never is.
- **The HA scheduler weighs memory, but does not refuse.** If the guests do not
  fit, it overcommits a node, and Linux then kills processes there, possibly a VM
  or an OSD. Small enough guests are the only real protection.
- **When memory gets tight, stop the optional ones first**: `qm shutdown 207` (AI)
  and the GPU workers 211–213,
  then `qm shutdown 206` (Wazuh).

To put Wazuh under HA as well, add memory, set `HA_ENROLL_WAZUH` to
`yes`, check with `validate-repo.sh`, and run `20-enable-ha.sh` again.

## Backups

Three copies protect against dead hardware, not against `rm -rf`, ransomware or
a mistaken `ceph` command. Backups must go to storage **outside this Ceph
cluster**: see docs/09.

## What loads the cluster

Useful when something is slow:

- **CPU**: the AI server uses all its cores while it answers. Immich is busy after
  photo imports, Jellyfin when it transcodes, Paperless during text recognition.
- **Disks**: a Ceph rebuild after a failure is the heaviest load by far and takes
  hours (docs/07 shows how to slow it down). After that: Wazuh's constant writes and
  downloads.
- **Network**: Ceph replication stays on the mesh. Streaming, downloads and backups
  share the 1 GbE LAN.
- **Memory**: `cloud-data` runs about 27 containers and really uses what it has. If
  you need memory back, look at the guest's own usage (*Summary* in the GUI) before
  you cut it.

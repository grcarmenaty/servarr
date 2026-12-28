# 13 — Security & Network Monitoring

What protects this platform, what watches it, and what neither can do. Scripts:
`21-harden-nodes.sh` (every node), `22-enable-firewall.sh` (once),
`23-install-ntopng.sh` (every node).

## Threats considered

In order of likelihood: **(1)** internet-wide scanning by bots, **(2)** a
compromised app *inside* a guest (a bad container image, a torrent client
exploit), **(3)** disk theft or disposal, **(4)** a compromised device on the LAN
(a laptop, a cheap IoT gadget).

## What is already in place

| Layer | Mechanism | Covers threat |
|-------|-----------|---------------|
| Attack surface | **one** inbound port (WireGuard UDP 51820); no service is port-forwarded | 1 |
| Remote access | WireGuard, one key per device | 1 |
| At rest | LUKS-encrypted **data disks**. The OS disks are not encrypted and hold all keys: wipe or destroy them, never return them for warranty (docs/05) | 3, except theft of a whole node |
| Guest isolation | VMs for Docker and internet-facing stacks; unprivileged containers for infrastructure | 2 |
| Torrent path | gluetun kill switch → Proton VPN, once set up (docs/08) | 2 |
| Patching | automatic security updates in the guests; nodes by hand (docs/09) | 1, 2 |
| Blast radius | separate guests: a Jellyfin exploit does not reach Nextcloud's files | 2 |

Every guest shares one LAN, though. A compromised guest can still try to log in to
the others and to the nodes. That is what the next section is for.

## Logins on the nodes: the control that counts

Whoever is root on a node owns every guest and every disk. Two steps make password
guessing pointless. Do both, after all three nodes have joined the cluster.

**1. SSH with keys only.** Put your PC's public key in `scripts/cluster.local.env`
as `ADMIN_SSH_PUBKEY`, copy it to every node, then on every node:

```bash
bash /root/servarr/scripts/21-harden-nodes.sh --keys-only
```

It adds your key, switches off password logins over SSH and keeps the current
session open. **Test a new login from your PC before you close it.** The cluster's
own SSH between nodes uses keys and is not affected.

**2. A second factor for the web UI.** *Datacenter → Permissions → Two Factor →
Add → TOTP*, user `root@pam`, scan the code with an authenticator app. Then add
*Recovery Keys* in the same place and store them outside the cluster. API tokens,
such as the maintenance agent's, do not need the second factor.

## fail2ban (`21-harden-nodes.sh`, per node)

Bans an address for an hour after 5 failed logins, for SSH and for the web UI. This
slows guessing down; it does not replace the two steps above.

Only loopback, the nodes and the mesh are exempt. **Your own PC is not**: the LAN is
exactly where an attacker would be. If you lock yourself out, wait an hour, or run
`fail2ban-client unban --all` on the node's own screen. All WireGuard clients share
one address (10.0.0.7), so a ban there hits all of them.

```bash
fail2ban-client status proxmox      # or sshd
```

## Proxmox firewall (`22-enable-firewall.sh`, once)

Closes everything on the **nodes** except the mesh, the other nodes, ping, and from
the LAN the ports 8006 (web UI), 22 (SSH) and 3000 (ntopng). Guest traffic is not
filtered.

```bash
bash /root/servarr/scripts/22-enable-firewall.sh
```

The script writes the rules **switched off**, shows them, and asks. After it switches
them on it asks again whether you can still log in. Without a yes within two
minutes, or if your connection drops, it switches the firewall off. If you are locked out anyway:
`pve-firewall stop` on a node's own screen.

What it does and does not do:

- It closes services you did not mean to offer, such as `rpcbind`.
- **It does not keep LAN devices away from 8006 and 22.** Proxmox itself always allows
  a node's own subnet to reach these ports and the consoles, whatever your rules
  say. Hence keys and TOTP.
- Per-guest firewalls stay off. A good first candidate is the servarr VM, which does
  not need to reach the nodes at all.
- Separating IoT or guest devices (VLANs) is a job for the router and switch.

## Network monitoring

### 1. ntopng — who talks to whom (per node)

[ntopng](https://www.ntop.org/products/traffic-analysis/ntopng/) (GPL-3.0 community
edition) shows live traffic per host, connection and protocol.

```bash
bash /root/servarr/scripts/23-install-ntopng.sh      # every node
```

- Debian 13 has no ntopng package, so the script adds ntop.org's own repository. It
  also installs a local Redis server and the PF_RING library on the node, but no kernel
  module. If you do not want extra software on your hypervisors, skip this script;
  nothing else depends on it except the `traffic` tile.
- The script sets a random password and prints it **once per node**. Login:
  `admin` + that password at `http://10.0.0.11:3000`, or
  `http://traffic.home.lan` for node1. To set a new one, on that node:
  `redis-cli del ntopng.prefs.admin_password_changed`, then run the script again.
- Memory: allow about 0.5–1 GB per node. It comes out of the 3.5 GB that docs/06
  sets aside for Proxmox and Ceph services. If a node is tight, stop it with
  `systemctl disable --now ntopng redis-server`.

**What it sees:** traffic of the guests on *that node*, and the node's own. It does
**not** see a TV or phone talking to the internet; that goes through your router. For
that you need ntopng on the router (OpenWrt), a switch with a mirror port, or a
firewall VM as router (docs/12).

### 2. AdGuard Home — DNS, for the whole LAN (already deployed)

The query log at `http://dns.home.lan` lists every name that each device looks up:
the chatty TV, the app that phones home. There are two AdGuard servers with separate
logs; the second is at `http://10.0.0.9`. Devices with their own encrypted DNS do not
show up.

### 3. Uptime Kuma + ntfy — is it up? (already deployed)

Kuma checks that services answer and sends alerts to your phone through ntfy
(docs/09). The maintenance agent (docs/17) adds the cluster's own health: disks, Ceph,
backups, updates.

### 4. Wazuh and the security guard — is someone in?

Wazuh (docs/14) collects what happens on every machine. The guard (docs/21) reads it every 5 minutes and sends
an alarm to your phone for what matters: a new SSH key, a login from a strange address, one guest logging in to
another machine, a log that was emptied. With a tap you can unplug a guest from the network.

## Worth adding later (docs/12)

- **CrowdSec** (MIT) — like fail2ban with shared ban lists. Useful once you publish a
  service to the internet; not before.
- **OPNsense as the LAN router** — whole-LAN visibility, VLANs and intrusion
  detection. A change to your whole network, so a project of its own.
- **LibreNMS** (GPL-3.0) — monitoring for routers and managed switches.

## Checklist

1. One exposed port (WireGuard). Check the router's port-forward list, again after
   every router firmware update.
2. Router: **UPnP off**, a real Wi-Fi password, admin page not reachable from the
   internet, guest Wi-Fi for visitors and IoT.
3. SSH keys only and TOTP on `root@pam`, on every node.
4. No default passwords left (docs/10 lists the apps that ship with one). Keep them in a
   password manager that does **not** run on this cluster, together with the OSD keys
   (docs/05).
5. Backups outside the cluster that you have **test-restored** (docs/09).
6. Updates: guests are automatic, nodes monthly, one at a time (docs/06).
7. Every few months, look through AdGuard's top domains and ntopng's top talkers for
   anything you do not recognise.

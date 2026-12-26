# 03 — Installing Proxmox VE (full parameter reference)

Do this on each of the three nodes. You need **Proxmox VE 9**
(Debian 13 based): the mesh fabric (docs/02) and the HA rules of
`20-enable-ha.sh` do not exist in version 8. The terse
copy-paste track lives in `RUNBOOK.md` Phase 2 — this page explains
every parameter and the non-default paths.

## Prepare the installer

1. Download the latest Proxmox VE ISO from
   <https://www.proxmox.com/en/downloads>.
2. Write it to a USB stick (⚠ `of=` must be the stick, check `lsblk`):
   ```bash
   dd if=proxmox-ve_*.iso of=/dev/sdX bs=4M status=progress oflag=sync
   ```
   Windows/macOS: Rufus (**DD mode** when asked) or balenaEtcher.

## BIOS checklist (per node, before installing)

Enter setup (usually `Del`/`F2` at power-on):

- **SVM** (virtualization): *Enabled* — mandatory, VMs
  won't start without it. (On Intel: *VT-x*.)
- **IOMMU**: *Enabled*, not *Auto* (needed later for a Tesla P40). Often under *AMD CBS → NBIO*.
  (On Intel: *VT-d*.)
- **Power Supply Idle Control**: *Typical Current Idle*, if the board has it (*AMD CBS*). Ryzen of the
  first generation can freeze when idle without it.
- **Above 4G Decoding**: *Enabled* (the same).
- **CSM** (legacy boot): *Disabled*, so that Proxmox installs in UEFI mode. Changing this
  later means installing the node again.
- **Secure Boot**: *Disabled*.
- **Restore on AC Power Loss**: *Power On* — the cluster must come
  back by itself after an outage.
- **SATA mode**: AHCI (never "RAID").
- Boot the USB via the one-time boot menu (`F8`/`F11`/`F12` on most
  boards) rather than permanently reordering.

## Identifying the right disk and NIC (before you're in the installer)

- **OS disk**: the NVMe SSD (`docs/00`). The installer's disk dropdown shows
  *model + size*; note the model string of your chosen disk beforehand
  (`lsblk -o NAME,SIZE,MODEL,SERIAL` from any live USB, or the sticker).
- **Management NIC**: the 1 GbE port. Easiest trick: **plug in only
  the LAN cable** during installation — the installer preselects the
  interface that gets an address from the router. The 10 GbE ports stay empty until Phase 4.

## Installer, screen by screen

Boot → *Install Proxmox VE (Graphical)*.

### 1. EULA
*I agree*.

### 2. Target Harddisk

**Target disk**: the designated OS disk — verify model + size in the
dropdown. Everything on it is destroyed.

**Options → Filesystem**: choose **`ext4`**.

Why not the others, since you'll be asked: `zfs (RAIDx)` is for
multi-disk OS arrays and reserves RAM for its cache (ARC) that this
design gives to Ceph; `xfs` is fine but has no advantage here; `btrfs`
is still marked technology preview. Single OS disk + guests on Ceph =
plain ext4 on LVM.

The size fields in the same *Options* window, and our values:

| Parameter | Meaning | Our value |
|-----------|---------|-----------|
| `hdsize` | how much of the disk Proxmox uses at all | **NVMe size − 250** if the Ceph databases go on it too, and at least 200. Otherwise default (whole disk) |
| `swapsize` | swap LV size (GiB) | **8** — explicit, predictable |
| `maxroot` | max size of the root (`/`) LV | default (installer picks sanely) |
| `minfree` | space left unallocated in the VG (snapshots/growth) | default |
| `maxvz` | max size of the `data` LV → the `local-lvm` storage | default |

Note on `maxvz`/`local-lvm`: guests live on Ceph, so `local-lvm` stays
empty at first. **Keep it**: the models of a Tesla P40 go there later
(docs/18), 80 GB for the card of this node.

Note on `hdsize`: it cannot be made smaller later without installing again, so decide
now where the databases go (docs/05, *The databases on an SSD*). A 500 GB NVMe
is enough for everything. The installer shows it as about 465 (GiB): 215 for Proxmox and the
models, 250 for the databases.

### 3. Localization

| Parameter | Value |
|-----------|-------|
| Country | yours — narrows down the time zones |
| Time zone | **your real zone** (`Europe/Madrid`), the same on all nodes, so that logs and backup times read right |
| Keyboard | yours |

### 4. Administration Password + Email

- **Password**: root password, at least 8 characters, same on all three nodes (cluster join
  asks for it; also your web UI login). Store it in your password
  manager *now*.
- **Email**: target for local alerts (SMART, backups). `root@home.lan`
  works; a real address only becomes useful after you configure an
  SMTP relay (*Datacenter → Notifications*) — optional, later.

### 5. Management Network Configuration

The only screen that differs between nodes:

| Parameter | node1 | node2 | node3 |
|-----------|-------|-------|-------|
| Management interface | the 1 GbE NIC (a green dot marks a port with a cable) | 〃 | 〃 |
| Hostname (FQDN) | `node1.home.lan` | `node2.home.lan` | `node3.home.lan` |
| IP Address (CIDR) | `10.0.0.11/24` | `10.0.0.12/24` | `10.0.0.13/24` |
| Gateway | `10.0.0.254` | `10.0.0.254` | `10.0.0.254` |
| DNS Server | `10.0.0.254` | `10.0.0.254` | `10.0.0.254` |

- *Advanced Options* can stay as it is. It names the ports `nic0`, `nic1`, …
  and ties each name to its card, so names do not change when you add a card
  later.
- The part before the first dot of the FQDN becomes the **node name**
  — permanent for practical purposes, so get it right here.
- DNS points at the **router** during the build; AdGuard (10.0.0.5/.9)
  doesn't exist yet, and the nodes deliberately keep router DNS even
  after it does (docs/09).

### 6. Summary

Compare every line against the tables above. Tick *Automatically
reboot after successful installation* → **Install** (~5 min). Remove
the USB at reboot.

## First boot & login

- Console shows the URL when ready: `https://10.0.0.1x:8006`.
- Web UI: user `root`, your password, realm **Linux PAM** (not PVE).
- SSH: `ssh root@10.0.0.1x`.
- The "No valid subscription" popup is normal — the free repos are
  configured next by `01-post-install.sh`.

Quick sanity per node before moving on:

```bash
ip -br addr           # vmbr0 has the right IP; 10G ports present, DOWN is fine
cat /etc/hostname     # nodeN
timedatectl           # correct zone
```

## Post-install (per node)

Copy the repo to every node and run the script there: RUNBOOK Phase 3.

It can be run again safely. It does: no-subscription repos (deb822 or legacy format,
auto-detected) → full `dist-upgrade` → `/etc/hosts` with all three
nodes → chrony check → optional subscription-nag removal. Then
continue with the mesh (`RUNBOOK.md` Phase 4 / `docs/02`).

## Advanced: unattended installation (optional)

Proxmox supports fully automated installs
([docs](https://pve.proxmox.com/wiki/Automated_Installation)): you bake
an `answer.toml` into the ISO with `proxmox-auto-install-assistant`
and the installer runs hands-off. Worth it if you expect to reinstall
nodes more than once. Per-node answer file matching this build:

```toml
[global]
keyboard = "es"
country = "es"
fqdn = "node1.home.lan"          # ← per node
mailto = "root@home.lan"
timezone = "Europe/Madrid"
root-password = "CHANGE-ME"

[network]
source = "from-answer"
cidr = "10.0.0.11/24"            # ← per node
dns = "10.0.0.254"
gateway = "10.0.0.254"
filter.ID_NET_NAME = "enp3s0"    # ← the 1 GbE NIC name/match

[disk-setup]
filesystem = "ext4"
lvm.swapsize = 8
lvm.hdsize = 215                 # ← its size − 250, if the Ceph databases go on it
disk-list = ["nvme0n1"]          # ← the OS disk; or use filter.ID_MODEL
```

Prepare with:
```bash
proxmox-auto-install-assistant prepare-iso proxmox-ve.iso \
    --fetch-from iso --answer-file answer-node1.toml
```
(one prepared ISO per node, since hostname/IP differ). Validate first:
`proxmox-auto-install-assistant validate-answer answer-node1.toml`.
For a 3-node one-off, the graphical installer is honestly faster.

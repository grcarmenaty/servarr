# 15 — Virtual Machines on Demand and Remote Desktops

Three ways to reach a graphical machine, from "already there" to "in any
browser". All of them also work from outside through WireGuard (docs/09).

## 1. Proxmox itself

The Proxmox web UI, `https://10.0.0.11:8006`, already does this:

- **Create VMs**: *Create VM*, or clone one: turn a finished VM into a template
  (right-click → *Convert to template*), then *Clone*. For scripts there are `qm`
  and the [REST API](https://pve.proxmox.com/pve-docs/api-viewer/).
- **Console in the browser**: the *Console* button of a VM shows its screen,
  including the BIOS and installers, through [noVNC](https://novnc.com).
- **SPICE** for clipboard and audio: set the VM's *Display* to SPICE and open it
  with [virt-viewer](https://virt-manager.org).

Use the address with `https`. `http://proxmox.home.lan` only redirects there,
because the login does not work over plain http.

## 2. Desktop VMs in one command

```bash
bash /root/servarr/scripts/30-create-desktop-vm.sh testbox            # 2 cores, 4 GB, 40 GB disk
bash /root/servarr/scripts/30-create-desktop-vm.sh workbench 8192 4 60
```

The VM is created on the node where you run this. It gets the next free ID from
300 up (lower ones are reserved for the guests in `cluster.env`) and an address
from DHCP. On the first boot it installs Debian 13 with **XFCE and xrdp**, which
takes about 10 minutes. The script prints:

- the login: user `desk` and a random password
- the command that shows the VM's IP address
- how to clean up and how to delete the VM

Connect with any RDP client to `<ip>:3389`: Remmina on Linux, the built-in client
on Windows, Microsoft's *Windows App* on macOS, iOS and Android.

**Clean up after the first login.** The setup file on the node contains the
password (readable by root only), and the VM needs that file at every start. So
until you remove it, the VM cannot start on another node. With 300 as the example,
on its node:

```bash
qm shutdown 300
qm set 300 --delete cicustom,ide2
rm /var/lib/vz/snippets/desktop-300.yaml
qm start 300
```

After that the VM can be migrated, and `ha-manager add vm:300` puts it under HA if
you come to depend on it. `scripts/20-enable-ha.sh` leaves desktops alone. Memory
for them comes out of the reserve for a node failure: check with
`bash scripts/validate-repo.sh` how much there is.

Delete one with
`qm stop 300 && qm destroy 300 --purge && rm -f /var/lib/vz/snippets/desktop-300.yaml`.

For Windows, install one VM from the ISO, turn it into a template and clone it.
RDP is included in the Pro edition.

## 3. Guacamole — desktops in a browser

[Apache Guacamole](https://guacamole.apache.org) (Apache-2.0) runs on cloud-data
and turns a browser into an RDP, VNC and SSH client. Nothing needs to be installed
on the device you sit at. It is deployed together with cloud-data (docs/10).

At `http://desktop.home.lan`:

1. Log in as `guacadmin` / `guacadmin` and **change that password immediately**
   (*Settings → Preferences*). Better: create your own admin user and delete
   `guacadmin`.
2. *Settings → Connections → New Connection*: protocol **RDP**, hostname = the
   VM's IP, port 3389, the login that the script printed, and tick *Ignore server
   certificate*.
3. Optional: *Display → Resize method: Display Update* follows the size of your
   browser window. *Device Redirection → Enable drive* allows file transfer; it
   also needs a drive path.

The IP address can change, because desktops use DHCP. Reserve it in the router if
you keep the VM.

To copy text, press Ctrl+Alt+Shift: the menu that opens has a clipboard field.
Browsers do not let pages on plain http use the clipboard directly.

## Which one

| You want | Use |
|------|-----|
| The screen of any VM, also during installation | Proxmox console |
| A throw-away Linux desktop | the script, then RDP |
| Desktops from a tablet or someone else's computer | Guacamole over WireGuard |
| Many VMs from a script | `qm`, with script 30 as an example |

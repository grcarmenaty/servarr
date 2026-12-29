# 18 — Tesla P40 cards: one per node, in any order

The plan is three cards, one in each node. IDs, addresses, memory and the router are
already prepared for all of them, so the first can go into **any** node.

| Card in | Worker VM | Address |
|---------|-----------|---------|
| node1 | 211 `gpu1` | 10.0.0.16 |
| node2 | 212 `gpu2` | 10.0.0.17 |
| node3 | 213 `gpu3` | 10.0.0.18 |

## What each card brings

| Cards | You get |
|-------|---------|
| none | the model on the CPU: the big one before the first card, the small 4B one after it (docs/16) |
| 1 | the 35B model for chat and reports. If its node fails, back to the CPU model |
| 2 | the same, for more people at once, and **the AI survives a node failure** |
| 3 | even more at once, or a different job for the third card |

For a different job set it in `GPU_MODELS` in `cluster.env` before you add the card (or
change it later and run `deploy-guest.sh gpu3`):

- `local-stock`, the 35B model *before* abliteration. The most useful choice: it can write
  the maintenance reports, because it uses tools and jumps to conclusions less (docs/17).
- `local-dense`, a 27B model. Slower, and in most of Qwen's own tests not better. Its use
  is a node without an SSD.

**Three cards do not make one big model here.** Splitting a model over the network cut
speed by almost half in the one test I found, and llama.cpp calls that function "fragile
and insecure". Three cards in one machine would work, but you would lose the protection
against a node failure, and need a board, power supply and cooling for it. The better
models that then fit are, by Qwen's own tests, not clearly better.

Other jobs that a P40 can do (faster speech recognition, photo recognition for Immich,
image generation) would each need work of their own. None of that is built.

## Do this now: is each node ready?

*Each node*. It changes nothing and needs no card:

```bash
bash /root/servarr/scripts/27-add-p40.sh --check
```

It checks UEFI, the IOMMU, that network ports keep their names, the disk for the models,
and lists the slots of the board. Then check by hand, for each node:

| | Needed |
|---|---|
| **Slot** | a free x16 slot wired to the CPU, next to the 10 GbE card. Read the board's manual: on some boards a slot switches off SATA ports, and you need all six |
| **Room** | the card is 27 cm long and two slots wide, plus 4–6 cm for the fan duct |
| **Power supply** | 650 W at least, better 750 W from a good brand. My estimate per node is 500 W under full load |
| **Power cable** | the card has a **CPU (EPS) 8-pin** socket, *not* PCIe. They look alike and are wired the other way round: a PCIe cable forced in can destroy the card. Use a spare EPS cable of exactly that power supply, or NVIDIA's adapter 030-0571-000 fed by two separate PCIe cables. Nothing fed from SATA or Molex |
| **Cooling** | the card has no fan. Buy a blower with a duct that seals against it. A case fan pointed at it is not enough. Connect the fan to the power supply so that it always runs, also when the VM is off |
| **Starting without a screen** | the card has no video output. If the CPU has no graphics either, try whether the machine starts without any graphics card |

A node that starts in legacy BIOS mode has to be reinstalled in UEFI mode. Do that before
it joins the cluster (RUNBOOK checkpoint 3 looks for it): replacing a node that already
holds Ceph disks is a big operation, and this repo has no tested procedure for it.

### The disk under the lookup table

The 35B model has an 11.5 GB table that stays on disk. For every word it reads 16 random
places in it. An SSD does not notice that. A hard disk manages roughly 100–200 such reads
per second, which would hold the card back badly.

So the models are stored on the node itself (`GPU_STORAGE`, by default `local-lvm` on the
system disk), not on Ceph. **With the NVMe system disks of this cluster nothing is
missing.** Only if a node's system disk were a hard disk:

- best: add a small SSD (128 GB is plenty; an M.2 one needs no SATA port, but check the
  manual for shared ports). In Proxmox: *node → Disks → LVM-Thin → Create*, name it e.g.
  `gpu-ssd`, and set `GPU_STORAGE="gpu-ssd"`. If only this node needs it, put that line in
  `scripts/cluster.local.env` on this node alone. The setting is read when the VM is created;
- or give this node's card `local-dense`, which has no such table.

The deploy measures the disk and tells you if it is too slow.

## A card arrives

One node at a time. Do not open the next one before Ceph is healthy again.

0. **First card? Make room.** The big model on the processor (docs/16) and a card do not fit in memory together.
   Set `AI_CPU_MODEL="small"` and follow *To small* there. Until the card answers, the maintenance agent
   asks you more often. Script 27 refuses to go on before this is done.
1. **Empty the node.** *Any node*, here for node2:
   ```bash
   ha-manager crm-command node-maintenance enable node2
   ceph osd set noout
   ```
   Shut down what HA does not move: `qm shutdown 206` (Wazuh) if this is node3, and desktops.
   Do not move Wazuh: once the other nodes have cards, there may be no room for it. It
   starts again together with node3.
   Wait until the web page shows no running guest on the node, then `poweroff`. Pull its
   power cord before you open it.
2. **Look at the card**: burnt pins, bent fins, missing parts. Photograph the label.
3. **Install card, duct and fan**. Set the BIOS as in RUNBOOK Phase 1, *Above 4G
   Decoding* above all. Start, and check that the fan blows.
4. **Is everything still there?** All disks (`lsblk`), both 10 GbE ports and the mesh
   (RUNBOOK checkpoint 4). Then, on any node:
   ```bash
   ceph osd unset noout
   ```
   Wait for `HEALTH_OK`. Leave the node in maintenance until step 7.
5. **On the node with the card:**
   ```bash
   bash /root/servarr/scripts/27-add-p40.sh
   ```
   It checks the card, reserves it, and asks for a reboot. Reboot, and run it **once
   more**: it creates the VM, installs the driver, downloads the 32 GB model and starts it.
6. `http://10.0.0.27:8404` shows the worker in green under `gpu_main` after a few minutes
   (a card with another job: under `gpu_other`). The rest stays red, because every card is
   listed in both places. Programs and the chat page use it from then on, without any change.
7. **End the maintenance**, on any node, and tell the maintenance agent about the new VM:
   ```bash
   ha-manager crm-command node-maintenance disable node2
   bash /root/servarr/scripts/18-create-aiops-lxc.sh      # on every node
   ```

## Test the card while you can still return it

In the worker VM (`ssh cloud@10.0.0.17`), in `~/ai`. The second-hand seller's return
period is the deadline.

1. **Its history.** Errors are stored on the card itself:
   ```bash
   nvidia-smi -q -x > ~/card-on-arrival.xml
   nvidia-smi -q -d ECC,PAGE_RETIREMENT
   ```
   Return it if any page is *pending*, or if more than a dozen are retired. *ECC Mode* must say
   *Enabled* during these tests: without it the card does not notice bad memory. If it does
   not, `sudo nvidia-smi -e 1` and reboot the VM first.
2. **Speed:** `sudo python3 measure.py`. For comparison: the original model in a similar
   size [answered at 30–38 tokens per second](https://github.com/ahtx/kindi/issues/102) on
   a P40 and read text at 615–800, with a small part of it on the CPU. Long texts are slower.
   This exact file has not been measured by anyone I found.
3. **Heat:** `sudo python3 measure.py 30`. It should stay below 75 °C. Feel the power plug
   as well; it must not get hot. Watch the disks' temperatures too.
4. **Errors:** `sudo dmesg | grep -i xid` must print nothing, and step 1 no new pages.

| You see | Do this |
|---------|------|
| out of memory when loading | turn off the card's error correction: `sudo nvidia-smi -e 0`, reboot the VM. That frees about 1.6 GB; memory errors are then no longer corrected. Or lower `LLAMA_ARG_CTX_SIZE` |
| over 80 °C | stop, improve the airflow |
| slow, and the deploy said the disk is too slow | see *The disk under the lookup table* |
| slow for no visible reason | `nvidia-smi -q -d PERFORMANCE`. If you installed the power saver below, remove it |

With error correction off there is room for more: `LLAMA_ARG_CTX_SIZE=65536`, or
`LLAMA_ARG_N_PARALLEL=4` for four people at once. Test again after each change.

## Protection against heat

- The driver limits the card to **150 W** instead of 250. Reported cost for this kind of
  model: about 1% of its speed. The limit only applies while the VM runs.
- `gpu-guard` stops the model at **87 °C**, before the card slows down (92) or switches
  itself off (95), and starts it again at 65. Meanwhile the other cards or the CPU answer,
  and the maintenance agent reports the worker as not answering.
- Neither replaces a fan. With the VM off, nothing protects the card but airflow.

## Power bill

A P40 with a model loaded draws about 50 W while doing nothing: `watts × 8.76` kWh a year.
At 0.283 € per kWh that is about 125–135 € per card and year.

A small third-party program, [nvidia-pstated](https://github.com/sasha0552/nvidia-pstated)
(GPL-3.0), brings that to about 10 W, 25 € a year. It is optional: the numbers come from one
person, on a machine without VMs, and the version used here is weeks old. Install it when
the card has run well for a while, and measure before and after:

```bash
cd ~/ai && sudo bash low-idle-power.sh          # "remove" undoes it
```

## Afterwards

- **Moving a card** to another node: on its node, destroy the old worker, which holds
  nothing but the model: `qm stop 212 && qm destroy 212 --purge`. Empty that node as in
  step 1, take the card out, and finish with steps 4 and 7. Then *A card arrives* in the new node.
- **Moving it to another slot**: run `27-add-p40.sh` again. Until then Proxmox refuses to
  start the VM. That is intended: a slot number can change when hardware changes, and
  the VM would otherwise take whatever device sits there.
- **A different 24 GB card**: set `GPU_PCI_ID` (`lspci -nn` shows it). A newer card may need a
  newer driver than `ai/bootstrap.sh` allows.
- **Undo the reservation**: `rm /etc/modprobe.d/gpu-passthrough.conf`,
  `update-initramfs -u -k all`, reboot.
- **"BAR" errors** in the VM's `dmesg`: *Above 4G Decoding* is off. If it is on, run
  `qm set 212 --args '-fw_cfg name=opt/ovmf/X-PciMmio64Mb,string=65536'` on the node and
  restart the VM.
- **Updates of the driver and kernel** install themselves. The worker then reboots itself,
  between about 6 and 7 in the morning, because the driver does not work until it does. The
  others answer meanwhile. You may get an alert, and *resolved* 15 minutes later.
- **A worker is stopped after a power cut**: Proxmox tries to start it only once, for about two
  minutes, and its system disk needs Ceph. If Ceph took longer, run `qm start 212` on its node.
- **`nvidia-smi` fails after such a reboot**: `uname -r` must match a package in
  `dpkg -l 'linux-modules-nvidia-580*'`. If not, `sudo apt full-upgrade` and reboot.

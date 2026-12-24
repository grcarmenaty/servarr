# 16 — Local AI server

A chat assistant at `http://chat.home.lan`, an API with keys for your own
programs, speech for Home Assistant, and the model behind the maintenance agent
(docs/17). Everything runs on your hardware; no text leaves the house.

| Part | What it does | Address |
|------|--------------|---------|
| [llama.cpp](https://github.com/ggml-org/llama.cpp) `llama-server` | runs the model | `10.0.0.27:8080`, API keys |
| [Open WebUI](https://github.com/open-webui/open-webui) | accounts, chat page, per-user API keys | `chat.home.lan` |
| Whisper, Piper ([Wyoming](https://github.com/rhasspy/wyoming)) | speech to text, text to speech | `:10300`, `:10301`, no login |

## Pick the hardware: `AI_PROFILE`

One setting in `scripts/cluster.env` decides the machine, the driver, the image
and the model. Clients always use the model name `local-main`, so nothing else
changes when you switch.

| `AI_PROFILE` | Hardware | Model (`local-main`) | VM |
|---|---|---|---|
| `cpu` (default) | none | Qwen3.5-4B Heretic, 2.8 GB | 12 cores, 10 GB, can move |
| `gtx960` | GTX 960, 4 GB | the same | 6 cores, 8 GB, tied to its node |
| `p40` | **Tesla P40, 24 GB (planned)** | Qwen4-35B-A3B OpenUncensored, 32 GB file | 8 cores, 20 GB, tied to its node |

**Start with `cpu` today.** It proves the whole chain (login, API, voice,
maintenance reports) before you buy anything. It is slow: a maintenance report
took 15 s with a 1.7B model and over 3 minutes with this 4B one on four busy
cores. That is fine for a daily report and tiring for chat.

**The GTX 960 gains little.** 4 GB limits it to the same 4B model, and the VM
can then no longer move between nodes. It is a stopgap, not the target.

**The P40 is the real plan.** Its 24 GB hold a model that is useful for chat and
for maintenance reports.

## About the models

All default models are *abliterated*: the internal direction that makes a model
refuse has been removed. They answer without lecturing. Know the price:

- They are **more confident when wrong**. For the Qwen4 build used here, an
  independent test found no loss in maths or coding, but 7 points lower
  truthfulness and 18 points more wrong answers to factual questions.
- They **act when they should not**. Asked to do something none of their tools
  could do, this build tried anyway 45% of the time; the original did 24%.
  ([test results](https://github.com/MoAwadalla/abliteration-side-effects/blob/HEAD/RESULTS.md))
- They will not refuse a harmful instruction, whoever wrote it. So limits have to
  sit outside the model. docs/17 is built that way.

`ai/models.tsv` pins each model by repository revision and SHA-256, and
`fetch-models.sh` refuses a file that does not match.

| Name | Profile | Why |
|------|---------|-----|
| `local-main` | p40 | [OpenUncensored Qwen4-35B-A3B](https://huggingface.co/bartowski/OpenUncensored_Qwen4-35B-A3B-Uncensored-GGUF), Apache-2.0. The only fully unlocked Qwen4 build with independent tests |
| `local-stock` | p40, optional | the same model *before* abliteration, for comparison |
| `local-dense` | p40, optional | [Qwen3.8-27B Heretic](https://huggingface.co/mradermacher/Qwen3.8-27B-heretic-ara-GGUF), Apache-2.0. A light edit that still refuses now and then; slower |
| `local-main` | cpu, gtx960 | [Qwen3.5-4B Heretic](https://huggingface.co/darrellbest/Qwen3.5-4B-Heretic-GGUF), Apache-2.0. Avoid the huihui 4B build: an independent test found it badly damaged |

Get an optional one with `cd ~/ai && bash fetch-models.sh local-dense` in the VM,
then pick it in the chat page. Only one model fits on the card, so switching
unloads the other.

## Deploy

```bash
# on every node (only the planned one acts):
bash /root/servarr/scripts/16-create-ai-vm.sh
# then on any node:
bash /root/servarr/scripts/deploy-guest.sh ai
```

Right after that, do these in order:

1. Open `http://chat.home.lan` and **sign up. The first account is the admin**,
   so do it before you tell anyone the address.
2. Sign-ups close by themselves after that first account. Settings such as this
   one live in Open WebUI's database, so changing the compose file later has no
   effect: use *Admin Panel → Settings*.
3. Create accounts for family members in *Admin Panel → Users*, role *user*. If they need API keys,
   allow them for their group under *Admin Panel → Users → Groups*.

### Use the API

Create a key under *Settings → Account*, then:

```bash
curl http://chat.home.lan/api/chat/completions \
  -H "Authorization: Bearer sk-..." -H "Content-Type: application/json" \
  -d '{"model":"local-main","messages":[{"role":"user","content":"hello"}]}'
```

### Voice in Home Assistant

1. *Settings → Devices & services → Add integration → Wyoming Protocol*, twice:
   `10.0.0.27` port `10300` (Whisper) and port `10301` (Piper).
2. For the thinking part, Home Assistant's own OpenAI integration accepts only
   OpenAI's servers. Install the community integration
   [Local OpenAI LLM](https://github.com/skye-harris/hass_local_openai_llm) through
   HACS. Server URL `http://10.0.0.27:8080/v1`, API key from the AI VM:
   `grep HASS ~/ai/.env`. This combination has not been tried here.
3. Join the three under *Settings → Voice assistants*.

An assistant that can switch things on should only see the devices you choose to
expose to it. That list is the limit, not the model's judgement.

### Web search

*Admin Panel → Settings → Web Search*: engine `searxng`, URL
`http://10.0.0.22:8083/search?q=<query>&format=json`.

## When the Tesla P40 arrives

### Before you buy, check the node

- **Slot**: a free x16 slot and 27 cm of length.
- **Power**: 250 W to spare. The card has a **CPU (EPS) 8-pin** socket, not a
  PCIe one. The two look alike and are wired differently: plugging a PCIe cable
  straight in can destroy the card. Use a spare EPS cable or NVIDIA's adapter.
- **Cooling**: it has no fan and relies on a server's airflow. Buy a fan and duct
  made for it, and run nothing on it before that is fitted.
- **Screen**: it has no video output. If the CPU has no graphics either, check that
  the machine boots without any.
- **BIOS**: SVM, IOMMU and *Above 4G Decoding* on, CSM off.

### Install

1. In `scripts/cluster.env` set `P40_NODE` to the node that has the card and
   `AI_PROFILE="p40"`. Check the memory plan with
   `bash scripts/validate-repo.sh`, and copy the repo to all nodes again
   (RUNBOOK Phase 3).
2. **On that node only:**
   ```bash
   bash /root/servarr/scripts/26-prepare-gpu-passthrough.sh
   ```
   It checks the IOMMU, refuses if another device would be lost along with the
   card, and asks before writing. Then move the node's guests away and reboot it.
3. **On that node:** `bash /root/servarr/scripts/16-create-ai-vm.sh`. It resizes
   the existing VM and attaches the card. If the VM lives on another node, it
   prints the commands to move it.
4. On any node: `bash /root/servarr/scripts/deploy-guest.sh ai`. This installs the
   driver, reboots the VM once, downloads the 32 GB model and starts everything.

Your accounts, chats and API keys stay.

### Measure before you trust it

Nobody has published numbers for this exact file on a P40. The closest is the
original model in a larger size: [35–38 tokens/s](https://github.com/ahtx/kindi/issues/102)
with 21.4 GB of the card in use. In the VM:

```bash
nvidia-smi                                    # memory used, temperature
docker compose logs llama | grep -i 'offloaded\|buffer size'
```

The second command prints nothing at the normal log level. Add `log-verbosity = 4`
under `[*]` in `ai/presets/p40.ini` and deploy again; take it out afterwards.

Then ask for a long answer and read tokens per second under the reply.

| You see | Do this in `ai/presets/p40.ini`, then deploy again |
|---------|------|
| out of memory at load | `n-cpu-moe = 4` for `local-main` |
| still out of memory | `ctx-size = 16384` |
| `nvidia-smi` shows about 22900 instead of 24500 MiB in total | not in the preset: error correction (ECC) takes the rest. If you need it, run `sudo nvidia-smi -e 0` in the VM and reboot it |
| over 85 °C | stop, improve the airflow |
| slow, jerky output | the 11.5 GB lookup table is being read from Ceph instead of RAM: raise the VM's memory in `cluster.env`, copy it to the nodes and run `16-create-ai-vm.sh` on that node |

## Why it is built this way

- **Driver 580, Ubuntu.** 580 is the last NVIDIA driver for both cards (support
  ends June 2028). Debian 13 packages 550, which is too old for current inference
  software, and NVIDIA's own Debian 13 repository starts at 590, which is too new for the cards.
  Ubuntu 24.04 packages 580 with ready-built kernel modules. `bootstrap.sh`
  blocks newer branches.
- **A VM, not a container, for the GPU.** A container would need that old driver on
  the Proxmox host, where it has [already failed to build](https://forum.proxmox.com/threads/nvidia-580-x-kernel-7-0-incompatibility-on-trixie.183421/)
  on newer kernels. In a VM it cannot hurt the hypervisor.
- **llama.cpp, not Ollama.** It has API keys, can force answers into a fixed JSON
  form (docs/17 depends on that), and lets us keep the lookup table off the card.
- **Pinned versions.** The images named `cuda12` still support these cards; the
  CUDA 13 ones do not. Before raising `b13642` in both compose files, check that a
  `server-cuda12-…` tag exists for the new build. Plan a newer card before 2028.

## Alternative: LXC, CPU only

```bash
bash /root/servarr/scripts/17-create-ai-lxc.sh     # on every node
```

The same services installed natively, with less overhead. Use it *instead of* the
VM; they share the IP address. It cannot use a GPU (see above), so if you plan to
get the P40, start with the VM.

## Day to day

| Task | In the VM, in `~/ai` |
|------|------|
| Status and logs | `docker compose ps`, `docker compose logs -f llama` |
| Update | change the versions in the repo, then `deploy-guest.sh ai` |
| More room for models | node: `qm disk resize 207 scsi1 +50G`; VM: `sudo xfs_growfs /mnt/models` |

The VM is started again when its node boots. It is not in HA by default
(`HA_ENROLL_AI`), and with a card attached it cannot be: if that node is down, so
is the assistant. Cluster alerts do not depend on it.

### Troubleshooting

- **`nvidia-smi` fails after the reboot**: `uname -r` must match a package in
  `dpkg -l 'linux-modules-nvidia-580*'`. If not, `sudo apt full-upgrade` and reboot.
- **"BAR" errors in `dmesg`**: *Above 4G Decoding* is off in the BIOS. If it is on,
  run `qm set 207 --args '-fw_cfg name=opt/ovmf/X-PciMmio64Mb,string=65536'` on the
  node and restart the VM.
- **401 from port 8080**: the keys are in `~/ai/.env`; deploy again to re-apply them.

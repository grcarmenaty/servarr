# 16 — Local AI server

A chat assistant at `http://chat.home.lan`, an API with keys for your own
programs, speech for Home Assistant, and the model behind the maintenance agent
(docs/17). Everything runs on your hardware; no text leaves the house.

It works today without a graphics card, and up to three Tesla P40 cards can join
later, in any node and in any order. That is docs/18.

```
 chat page, API, Home Assistant, maintenance agent
                     │   always the same address and model name
              ┌──────▼───────┐
              │   AI front   │  VM 207, can move to any node, under HA
              │    router    │  asks every 5 seconds: which card is ready?
              └─┬────┬────┬──┘
     ┌──────────┘    │    └──────────┐        no card ready?
 ┌───▼────┐     ┌────▼───┐     ┌─────▼──┐    a model on the
 │  gpu1  │     │  gpu2  │     │  gpu3  │    front's own CPU answers
 │ node1  │     │ node2  │     │ node3  │
 └────────┘     └────────┘     └────────┘    each: one VM, one card
```

| Part | What it does | Address |
|------|--------------|---------|
| router ([HAProxy](https://www.haproxy.org)) | one address for all programs; picks a card | `10.0.0.27:8080`, API keys |
| | status page: which card is up | `http://10.0.0.27:8404` |
| [llama.cpp](https://github.com/ggml-org/llama.cpp) `llama-server` | runs a model, on the CPU and on each card | behind the router |
| [Open WebUI](https://github.com/open-webui/open-webui) | accounts, chat page, per-user API keys | `chat.home.lan` |
| decision model | answers fixed questions for the maintenance agent, on the CPU; takes 4 GB of the VM | `:8082`, a key only the agent has (docs/17) |
| Whisper, Piper ([Wyoming](https://github.com/rhasspy/wyoming)) | speech to text, text to speech | `:10300`, `:10301`, no login |

**What to expect without a card.** Everything works (login, API, voice, maintenance reports), but it is
slow: about 7 words a second on four cores. Fine for the maintenance agent, tiring for chat.

**The GTX 960 is not used here.** Its 4 GB only fit the same small model as the CPU.
It is more useful for a desktop VM (docs/15).

## About the models

All default chat models are *abliterated*: the internal direction that makes a model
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

| Name | Runs on | Why |
|------|---------|-----|
| `decider` | the CPU, always | [d3-mini](https://huggingface.co/ggml-org/vllm-d3-mini-GGUF), Apache-2.0. Cannot chat: picks one of the given answers, with a probability. The best of four in our own test. **Not abliterated**, on purpose |
| `local-main` | a P40 | [OpenUncensored Qwen4-35B-A3B](https://huggingface.co/bartowski/OpenUncensored_Qwen4-35B-A3B-Uncensored-GGUF), Apache-2.0. The only fully unlocked Qwen4 build with independent tests |
| `local-main` | the CPU, before there is a card (`AI_CPU_MODEL="big"`) | the same 35B model, compressed much harder. Takes 12 GB of memory. As the second level of the maintenance agent it decided clearly better than a 9B model in our test, and faster (docs/17) |
| `local-main` | the CPU, once there is a card (`"small"`) | [Qwen3.5-4B Heretic](https://huggingface.co/darrellbest/Qwen3.5-4B-Heretic-GGUF), Apache-2.0. Answers while no card is up. Avoid the huihui 4B build: an independent test found it badly damaged |
| `local-stock` | a P40, if you choose it | the 35B model *before* abliteration |
| `local-dense` | a P40, if you choose it | [Qwen3.8-27B Heretic](https://huggingface.co/mradermacher/Qwen3.8-27B-heretic-ara-GGUF), Apache-2.0. A light edit that still refuses now and then. Slower, but needs no SSD |

**The big model on the processor** reads an 11.5 GB table from the disk in small pieces, about 6,000 for a
question of the maintenance agent. With the disk slowed down to the speed of a
hard disk, such a question took 40 to 80 seconds in our test, instead of 25. For chat it is a better but not a fast partner. Changing between big and small also changes the memory of the VM:

1. Set `AI_CPU_MODEL` in `scripts/cluster.env`, run `bash validate-repo.sh`, and copy the repo to the nodes.
2. *To big*, only while no card is installed: first give the memory, on the node of the AI server: `qm set 207 --memory 23552`, then shut the VM down and
   start it. Then `bash deploy-guest.sh ai`.
3. *To small*: first `bash deploy-guest.sh ai`. Then `qm set 207 --memory 14336`, shut down, start.

As a container it is `pct set 108 --memory ...` and `17-create-ai-lxc.sh`.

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
3. Create accounts for family members in *Admin Panel → Users*, role *user*. If
   they need API keys, allow them for their group under *Users → Groups*.

**Open WebUI's own tools are off** on purpose. It has 32 of them, for managing notes,
calendars, automations and even models, and would describe them all to the model with
every message. That is about 10,000 tokens, minutes of waiting on the CPU, and this
model uses tools too eagerly. Uploaded files and web search work without them. If you want
the tools: *Admin Panel → Settings → Models*, switch on the built-in tools and set
*Function Calling* to *Native* (I read these names in the program, not on the page).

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

## How requests find a card

- The router accepts a card only when its model is loaded, and drops it after about
  20 seconds without an answer. Nothing has to be configured for that.
- Several cards with the same model share the work. A chat stays on the card where it
  started, because that card still has it in memory. If the card goes away, the chat
  continues on another; that one answer takes longer. A chat longer than about 16,000 tokens
  (some 12,000 words) needs a card: the CPU model refuses it.
- When a card dies in the middle of an answer, that answer is lost: send it again. In
  a test, the first two requests after both cards died at once failed too.
- The response header `X-Served-By` says who answered: `gpu1`, `gpu2`, `gpu3` or `cpu`.
- A card with **another job** (`GPU_MODELS` in `cluster.env`) answers on port **8081**,
  and its model appears in the chat page by itself.

## Settings of a model

One file per model in `ai/models/`. Each line is an option of
[llama-server](https://github.com/ggml-org/llama.cpp/tree/master/tools/server) as
`LLAMA_ARG_<NAME>`. After a change: `deploy-guest.sh gpu1` (or `ai` for the CPU model).

## Why it is built this way

- **Front and cards are separate.** A VM with a passed-through card cannot move and dies
  with its node. So everything you would miss (accounts, chats, the address) lives in a
  VM that can move, and a card VM holds nothing but a model.
- **Driver 580, Ubuntu.** 580 is the last NVIDIA driver for the P40 (support ends
  June 2028). Debian 13 packages 550, which is too old for current inference
  software, and NVIDIA's own Debian 13 repository starts at 590, which is too new for
  the card. Ubuntu 24.04 packages 580 with ready-built kernel modules.
  `bootstrap.sh` blocks newer branches and the "open" driver, which does not know the card.
- **A VM, not a container, for the card.** A container would need that old driver on
  the Proxmox host, where it has [already failed to build](https://forum.proxmox.com/threads/nvidia-580-x-kernel-7-0-incompatibility-on-trixie.183421/)
  on newer kernels. In a VM it cannot hurt the hypervisor.
- **llama.cpp, not Ollama.** It has API keys, can force answers into a fixed JSON
  form (docs/17 depends on that), and reads the model's lookup table from disk
  instead of filling 11.5 GB of memory in each node.
- **Pinned versions.** The images named `cuda12` still support the P40; the
  CUDA 13 ones do not. Before raising `b13642` (same number in both compose files and in
  `scripts/core/provision-ai-lxc.sh`), check that a
  `server-cuda12-…` tag exists for the new build. Plan newer cards before 2028.

## Alternative for the front: LXC

```bash
bash /root/servarr/scripts/17-create-ai-lxc.sh     # on every node
```

The same services installed natively, with less overhead. Use it *instead of* VM 207;
they share the IP address. It uses the cards in the same way. The difference: a
container restarts when it moves to another node, a VM keeps running.

## Day to day

| Task | Where |
|------|------|
| Which card is up | `http://10.0.0.27:8404` |
| Status and logs | in the VM, in `~/ai`: `docker compose ps`, `docker compose logs -f llama` |
| Update | change the versions in the repo and copy it to the nodes. Then `deploy-guest.sh ai`, and the same for each worker. Each deploy removes the images of versions that no longer run |
| Update HAProxy | it follows version 3.2 without a fixed number. In the front's VM, in `~/ai`: `docker compose pull router && docker compose up -d` |
| Replace an API key | in the front's VM delete its line (`LLAMA_KEY_...`) from `~/ai/.env`. Then `deploy-guest.sh ai` (in the LXC: `/opt/ai/.env`, then script 17), the same for each worker, and `18-create-aiops-lxc.sh` on every node. If it was the `HASS` key, enter the new one in Home Assistant |
| More speed and heat numbers | in a card's VM: `cd ~/ai && sudo python3 measure.py` |

### Troubleshooting

- **Everything is answered by `cpu`**: open the status page. Each card is listed twice, under
  `gpu_main` and `gpu_other`, and is green in one of them. One that is green in neither is
  still loading, too hot (`journalctl -u gpu-guard` in its VM) or failing
  (`docker compose logs llama` there).
- **401**: the front and a card, or a program, have different keys. Deploy `ai` again, then the
  cards, then run script 18 (*Replace an API key* above).
- **The chat page loads but never answers**: open it as `chat.home.lan` or
  `10.0.0.27:3000`. Other addresses are refused, to protect your chats.
- Problems with a card itself: docs/18.

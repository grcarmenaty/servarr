# 17 — AI-led maintenance

A small agent (`aiops`, LXC 109, `10.0.0.15`) watches the cluster, alerts your phone,
writes a daily report with the local AI, and decides what it would do about each
problem. **It starts at stage 0: it only records its decisions.** You unlock more, one
stage at a time, after it has shown that it is right.

```
 Proxmox API ──read-only──►  code: facts, severity, rules, list of valid actions
                                │                │                  │
                      alerts every 15 min   report at 07:00   decisions every 15 min
                         (no AI)           (chat model explains)    │
                                │                │        decision model: one fixed
                                ▼                ▼        question, one option, how sure
                               ntfy on your phone                   │
                                ▲                                   ▼
                                │                        gate in code: all must hold
                                └── asks you, with buttons ──no─────┤
                                                                    └─yes─► one API call
                                                                            did it help?
```

## Who decides what

| | Does | Cannot |
|---|---|---|
| **Rules** | rate each problem, send alerts, settle the clear cases | invent an action |
| **Decision model** (d3-mini, docs/16) | answers a fixed question about a log with one of the given options and a probability | write text, name an action or a guest, see a password, silence an alert |
| **Second level** (the strongest model there is) | decides what the decision model hands over, from the same options, and says why | do more than the decision model may |
| **Chat model** | explains the daily report, picks proposals from a list | run anything, change a severity |
| **Gate** | lets a decision through only if every condition below holds | be argued with: it reads no text |
| **You** | set the stage, judge decisions, approve what the gate stops | – |

That split is the safety design. Log lines and guest names can contain text that tries to
steer a model. [Published attacks](https://arxiv.org/abs/2610.12292) turned such decisions
around with a few ordinary-looking log lines, and the model was just as sure. In our own
test, planted lines raised the wrong go-ahead answers of d3-mini from 16 to 22 of 75. So being sure is not
the protection. The protection is that a fooled model can cause only this: one more backup
attempt, or one message too many.

The chat model's analysis can be plainly false. In a test it wrote "I have started it for
you", when nothing had been started. Trust the findings, `aiops status` and
`/var/lib/aiops-exec/actions.jsonl`, and never run a command that appears only in the analysis.

## The second level

The decision model answers in one glance, in seconds. It does not decide alone when

- **it is not sure**: below 80%, or it could not read the text;
- **its answer would have an effect**: an action, an alarm, a message.

Then a stronger model takes over. It reads the same text and what the agent knows about the machine, writes
two to four sentences of reasoning, and picks one of the same options. **Its answer counts**, with three
exceptions on the careful side:

- **A clear alarm stands.** If the second level disagrees, you get both opinions.
- A failed backup is not repeated if the first look called for a person.
- Two alerts count as one only if both think so.

```
 question ──► decision model ──sure, and nothing would happen──► done
                    │
                    └─ unsure, or it matters ──► second level ──► gate / alarm rules, as before
                                                  │   │
                                          a card is up   no card: the model on the processor
```

| | Second level | On this hardware |
|---|---|---|
| **Before the first P40** | the 35B model, compressed hard, on the processor (`AI_CPU_MODEL="big"`, docs/16) | 25 to 80 seconds for a question; 12 GB of memory |
| **With a P40** | the 35B model as planned for the card, `local-main` | not measured: it needs the card |
| **No card and the small model, or the AI server is off** | nobody; the decision model decides, as far as it is sure, and asks you more often | – |

The agent finds out for every question who is there, so it needs no setting of its own. Before the first card you have
to make room in memory once (docs/18). If a card fails later, you are in the last row until it is back.

**What it brings**, in the 154 cases of the exam, without a card:

| | Decision model alone | With the second level |
|---|---|---|
| Right answers | 112 | 131 |
| Failed backups rightly repeated, of 10 | 3 | 8 |
| ... wrongly, where a person was needed | 0 | 0 |
| Two alerts rightly seen as one, of 15 | 7 | 14 |
| Urgent warnings found, of 10 | 9 | 9 |

The first exception comes from this test. Left to itself, the stronger model would have turned down five of the nine urgent
warnings, and all nine were real. It judges better, but it also calms down too easily. I wrote the rule after seeing
these cases, so stage 0 has to show whether it holds in your house. A 9B model was tested, too: it was no better than the
small one, only slower.

What the second level **cannot** do:

- **Loosen a guardrail.** Every condition below holds for it, too. It only replaces the answer.
- **Hold something up.** Alarms of the rules never pass through it. If it does not answer in 15 minutes
  (security) or two hours (a failed backup), the first answer counts.
- **Switch off an alarm.** See the first exception.

`pct exec 109 -- aiops status` shows who it is, what waits for it, and how much it has decided.

## Install

Needs the core LXCs (docs/09). The AI server can come later.

```bash
bash /root/servarr/scripts/18-create-aiops-lxc.sh      # on every node
```

The script creates the container, a Proxmox user `aiops@pve` with the read-only role
*PVEAuditor*, and ends with a self-test. If you deploy the AI server or ntfy
afterwards, run it again; it picks up the missing keys.

<details><summary>ntfy or the AI server is older than the decision model?</summary>

Then create the new keys first, in this order:

1. On the node of ntfy: `bash 11-create-core-lxcs.sh ntfy`
2. On the node of the AI server: `qm set 207 --memory 23552`, then shut the VM down and start it. As a container:
   `pct set 108 --memory 23552`. With `AI_CPU_MODEL="small"` it is 14336 in both cases.
3. `bash deploy-guest.sh ai`. As a container: `bash 17-create-ai-lxc.sh`
4. `bash 18-create-aiops-lxc.sh`

</details>

| Runs | What | Without the AI server |
|------|------|------|
| every 15 min | new or resolved critical problems, once each | works the same |
| every 15 min | decisions: act, record or ask | rules only; the model's part waits |
| daily 07:00 | full report with analysis and proposals | findings only |

It checks: nodes, quorum, Ceph health, HA state, disks' SMART status, storage and
root disk space, stopped guests, services that do not answer, age of backups,
guests in no backup job, failed tasks, pending updates, the nodes' certificates and your reminders. The services are the core
containers except WireGuard, Nextcloud, Jellyfin, the AI server and each P40 worker. The last
two are on the list only if they existed when script 18 last ran. Watch the rest with Uptime
Kuma (docs/09).

Subscribe to the topic `cluster` in the ntfy app (docs/09). Reports are kept in
`/var/lib/aiops/reports/`.

**Settings to fill in** in `scripts/cluster.env`. Copy the repo to the nodes and run the script
again. If the list of guests or `BACKUP_STORAGE` changed, it asks to renew the rights in Proxmox:

- `BACKUP_STORAGE`: the Proxmox storage with your backups. Empty means their age is
  *not* checked. The agent reads the logs of the backup tasks, because Proxmox shows
  the backup files only to accounts that may also delete them. So it notices a backup
  that did not run or failed, but not one that was deleted later.
- `AIOPS_HEARTBEAT_URL`: in Uptime Kuma add a monitor of type *Push*, interval 20
  minutes, and paste its URL, but starting with `http://10.0.0.8:3001/`: the agent
  does not know the `home.lan` names. Kuma then warns you if the agent goes silent.
  Kuma also sends through ntfy, so when ntfy itself is down nothing reaches you
  unless you give Kuma a second kind of notification, for example e-mail.
- `AIOPS_REMINDERS`: things that expire, such as the Proton VPN key or a bank's consent.

## The stages

All commands with `pct exec 109`, and script 18 with an option, run **on the node where LXC 109 is
now**. HA can move it; `ha-manager status` shows where it is.

| Stage | Without you | With a tap on the phone |
|---|---|---|
| **0** (start) | nothing; it records what it would have done | you mark it *Right* or *Wrong* |
| **1** | rules start a guest that stopped by itself, and restart one whose service is dead | everything else it wants to do |
| **2** | also: repeat a failed backup, and send a warning at once, each only after you confirmed that kind on 20 different days | everything else it wants to do |

Only the guests in `AIOPS_ALLOWED_GUESTS` are ever touched: stateless ones. Databases
(`cloud-data`) and the media VM are left out on purpose.

Expect stage 1 to act rarely. HA (docs/06) already restarts the guests it manages, so the
agent never starts one of those by itself. What remains is mostly a service that hangs.

### Stage 0: watch

Runs from the first install. For each decision to act you get a quiet message: "I would
have: repeat a failed backup once", with *Right* and *Wrong*. Twice a month, judge the
rest and see where it stands:

```bash
pct exec 109 -- aiops review
pct exec 109 -- aiops status
```

How to judge a backup: the message names the guest and the error. *Right* means that simply
repeating it was a good idea. If you do not know, look at the task in Proxmox, or leave it.
A careless *Right* counts towards the proof for stage 2.

### The exam

Once after the AI server is up, and after every change of the decision model: 90 cases with
known answers (154 with Wazuh). Without a card it takes one to two hours, because the second level thinks about most of
them. So leave it to the night: the agent takes it by itself at 02:40 when it is due. To start it now:

```bash
pct exec 109 -- aiops exam
```

Each case is decided the way it would really happen, with the second level. **Every pair of models needs its own
pass.** So when a card arrives, the agent goes back to asking you until the new pair has taken the exam. It does
that by itself, at 02:40 the next night.

It allows no repeated backup where a person was needed, and at most two false alarms among the urgent cases, of which it must find 7 in 10. A repeat where waiting was
better may happen twice: the gate stops it anyway, because then a lock or another backup is still there. With Wazuh it also asks the security
questions (docs/21), which are judged separately. **If it fails**, nothing
the model says happens by itself, but it goes on recording and asking. Rules, alerts, reports and
stage 1 do not need it. A higher limit in `aiops/aiops.conf.example` (`limit_...`) makes the model more
careful; run script 18 and take the exam again. Or leave it at that: stage 1 is a good place to stay.

### Try each action

Before a program may do something alone, do it once yourself:

```bash
bash /root/servarr/scripts/18-create-aiops-lxc.sh --enable-actions
```

Use adguard2 (105); the other DNS server keeps the house online. Wait two minutes after each
step, until the agent can see the problem:

| Action | Prepare | Then |
|---|---|---|
| start | stop guest 105 in the Proxmox web page | `pct exec 109 -- aiops approve start-guest:105` |
| restart | on its node: `pct exec 105 -- systemctl stop AdGuardHome` | `pct exec 109 -- aiops approve restart-guest:105` |
| backup (for stage 2) | a guest from the list without a recent backup, or after a failed one | `pct exec 109 -- aiops approve retry-backup:105` |

It shows the exact call and asks you to type the guest number. The chat model's proposals
in the daily report work the same way, with the ID printed there. It refuses if the
problem is gone, the cluster is degraded, the same action already ran in the last 24
hours, or three actions did.

### Unlock a stage

```bash
bash /root/servarr/scripts/18-create-aiops-lxc.sh --stage 1      # or 2
```

The script refuses until the agent's own records show:

| For stage 1 | For stage 2, also |
|---|---|
| 30 days of recording | the exam passed |
| start and restart each tried once by hand | a backup repeated once by hand |
| no wrong start or restart in the last 30 days | one kind of model decision confirmed on 20 different days, none wrong in between |

Twenty right answers are a modest proof: up to 14% could still be wrong. Several on one day count
once, because one bad evening is one experience. A kind may take a year to get there, or never. That is
fine; until then it asks. Back at any time, without questions: `--stage 0`.

## The guardrails

Before anything runs without you, **all** of these must hold. Otherwise it asks, or does nothing.

| | |
|---|---|
| **Emergency stop** | off. If its file cannot be read, that counts as on |
| **Stage** | high enough. The stage is a file only root can write |
| **Kind** | not switched off after a failure |
| **Proof** | (model) confirmed on 20 days without a mistake in between, and the exam passed by exactly this pair of models, questions and limits |
| **Sure enough** | (model) decided by the second level. Without one: 70% for a backup or an alarm |
| **Guest** | on your list, not locked by another task |
| **Cluster** | all nodes online, quorum, Ceph `HEALTH_OK`, nothing unreadable |
| **Cause** | start: Proxmox's task log shows that nobody stopped it. Restart: it is the only dead guest, and has run for 15 minutes. Two checks in a row |
| **Backup** | storage available and below 85%, no backup running, none succeeded since. This also holds when *you* start one through the agent |
| **Limits** | one action at a time, 40 minutes after the last one, the same one once in 24 hours, three a day; what you started through the agent counts, too |

Afterwards it checks whether the action helped. If not, that **kind of action switches itself
off**, and you get a message with top priority. Look for the cause, then
`pct exec 109 -- aiops resume start-guest`. Marking an action as *Wrong* has the same effect.

A restart is a clean shutdown with three minutes of patience. After that a VM is left as it is,
but **Proxmox kills a container**. If you do not want that for one, take it off the list.

**Emergency stop**, any of these. Alerts and reports go on:

| | |
|---|---|
| On the phone | *Stop everything* under any message that has it. Or in the ntfy app: open the topic `cluster-reply` and send `stop` |
| On the node of LXC 109 | `pct exec 109 -- aiops stop` |
| For good, same node | `bash 18-create-aiops-lxc.sh --disable-actions` deletes the account that can act. Works without internet |

Release it with `pct exec 109 -- aiops resume`. That works only there, not from the phone.
**Try the stop once** from the phone before stage 1, and release it again.

### When it stops deciding

If the agent cannot decide for an hour, it tells you once a day, with the reason. It then does
nothing, which is safe. Alerts and reports do not need this part.

| Message | What to do |
|---|---|
| `state.json is damaged` | `pct exec 109 -- rm /var/lib/aiops-exec/state.json`. It is rebuilt from the journal, and what was switched off stays off. Take the exam again |
| `journal.jsonl is damaged` | open it with `pct exec 109 -- nano /var/lib/aiops-exec/journal.jsonl` and delete the broken line, then run script 18, which repairs the owner of the file |
| the record of actions is damaged | the same with `actions.jsonl` |
| no Proxmox node answered | the cluster or the network; an alert should have told you already |

### The buttons

Each button works once. *Do it* is valid for two hours, *Right* and *Wrong* for three days, and everything is checked again on the
live cluster before it runs. A message that could not be sent follows later. The agent opens no port: the phone sends the answer to ntfy, and the
agent reads it there. *Your phone must reach `ntfy.home.lan`*, at home or through WireGuard.

Whoever can read your ntfy messages can press the buttons. So protect the phone and the ntfy
login. At home the messages travel unencrypted, like everything on `home.lan`.

### Who holds which key

| User in LXC 109 | Runs | Can read |
|---|---|---|
| `aiops` | alerts, report | the read-only Proxmox key |
| `aiops-exec` | decisions, second level, buttons, security guard (docs/21) | the read-only key; the action key **only at stage 1 and 2** |
| `root` | what you type | everything |

The program makes only the three calls above, and can unplug the guests in `AIOPS_ISOLATE_GUESTS` from the
network when you ask for it (docs/21). But the action key itself can do more in
Proxmox, for the listed guests only: stop them, and also **delete their backups or restore one
over the guest**. Proxmox has no smaller right for making backups. So protect LXC 109 like a node.

## Never automated

Not even with approval: Ceph OSDs, pools and flags; node reboots and upgrades;
network, firewall, quorum and HA settings; deleting or restoring anything; users,
tokens and passwords. The agent has no code for these. Do them by hand with docs/07.

## Not built yet

1. **App updates.** In the test d3-mini approved 11 of 20 updates that it should have stopped.
   So it may only ever stop one, never approve it. First move this repo to Forgejo and run
   [Renovate](https://docs.renovatebot.com/) on it: it opens a pull request when a pinned
   version has an update. Two rules: the bot's account must not be able to push to `main`, and
   no CI runner on that repo may hold cluster credentials.
2. **Stuck downloads.** Sonarr and Radarr have no read-only keys, so the agent would need their
   full ones. Use their own *Failed Download Handling* instead.
3. **Cleaning up full disks.** The agent has no login on the guests, and should not get one.

## What has been tested

In simulation: every guardrail on its own, and the answers of a broken or manipulated model
server. With the real programs: the decision model on the exam, and the buttons through ntfy,
which acted within a second. **Not tested:** a real Proxmox cluster, a real phone, and
decisions on real incidents. That is what stage 0 is for.

The exam cases were written and labelled by AI, not taken from your cluster. When a recorded
decision was wrong, you can add it to `aiops/cases.json`, without names or addresses. Copy the
repo, run script 18 and take the exam again. If it then fails, that is a real verdict: this model makes
that mistake.

## Settings and tests

| | |
|---|---|
| Limits and thresholds | `aiops/aiops.conf.example`, then run script 18 again |
| Use the original model for reports | needs a P40 of its own: set it to `local-stock` in `GPU_MODELS` (docs/18). Then `name = local-stock` and port `8081` in `url` there. While that card is down, reports come without analysis |
| Self-test | `pct exec 109 -- runuser -u aiops -- aiops check`, and the same with `-u aiops-exec` for the buttons and the decision model |
| Report now | `pct exec 109 -- systemctl start aiops-report` (returns when it is done, which can take minutes) |
| Logs | `pct exec 109 -- journalctl -u aiops-alerts -u aiops-report -u aiops-decide -u aiops-senior -u aiops-listen` |
| Every decision, with reason and outcome | `/var/lib/aiops-exec/journal.jsonl` |
| Program tests | `python3 aiops/test_aiops.py`, `python3 aiops/test_decide.py` |

If you replaced the Proxmox web certificate with your own, the agent will refuse
to connect: put that certificate's CA in `/etc/aiops/pve-root-ca.pem`.

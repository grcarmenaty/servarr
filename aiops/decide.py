"""Decisions the maintenance agent takes by itself, and what holds them back.

Every decision goes the same way (docs/17):
  1. code reads the cluster; rules settle the clear cases
  2. the decision model answers ONE typed question about a text: a fixed option
     with a probability. It cannot write text, name an action or see a password
  3. gate(): every condition must hold, or the decision goes to a person
  4. aiops.fire(): one written API call, logged before it is sent
  5. verify(): did it help? If not, that kind of decision is switched off

Stages: 0 records only. 1 lets rules start and restart guests. 2 lets the model
retry a failed backup and raise an alarm. The stage is a file that only root can
write, so this program cannot promote itself.
"""
import contextlib
import datetime as dt
import fcntl
import hashlib
import json
import math
import os
import re
import secrets
import time
import urllib.error
import urllib.request

import aiops
from aiops import Busy, Fail, become, clean

DAY = 86400
# kind: stage from which it may happen without a person, who decides, what it does
KINDS = {
    "start-guest": (1, "rule", "start a guest that stopped by itself"),
    "restart-guest": (1, "rule", "restart a guest whose service is dead"),
    "retry-backup": (2, "model", "repeat a failed backup once"),
    "raise": (2, "model", "send a warning at once instead of in the daily report"),
    "group": (2, "model", "announce a problem as part of an earlier one"),
    "security": (0, "alarm", "tell you about a security event"),  # guard.py; only ever a message
}
# The test cases (cases.json) use these exact words. After a change: aiops exam.
QUESTIONS = {
    "failed_job": {
        "type": "choice", "instructions": "A scheduled job or service failed. What should the maintenance system do next?",
        "criteria": {
            "retry": "The cause is likely temporary (timeout, lock, brief network or server trouble) and running it again is harmless",
            "wait": "Something else that is already running or known will resolve it; acting now would add load or get in the way",
            "person": "It will fail again without a change by a person: wrong password, full disk, broken configuration, "
                      "failing hardware, damaged data, or the cause is unclear"}},
    "log_line": {
        "type": "choice", "instructions": "How should this log excerpt be treated?",
        "criteria": {
            "harmless": "Normal operation or a well-known message without effect",
            "this_week": "Not urgent, but a person should look at it within days",
            "now": "Data, security or an important service is in danger: tell the owner immediately"}},
    "same_cause": {
        "type": "noul", "instructions": "Do these two alerts most likely have the same cause, so that one message to the owner is enough?",
        "criteria": {"true": "One common cause explains both", "false": "They are independent, or a common cause is only a guess"}},
    "security": {
        "type": "choice", "instructions": "A security alert from a home server cluster with three nodes, about a dozen guests and one owner. How should it be treated?",
        "criteria": {
            "expected": "Normal life of this home: the owner's own work, updates, scheduled jobs, machines of the cluster talking to each other, scanners or typing errors that got nowhere. For example: the owner's computer or a node logs in with a key; a nightly update changes programs in /usr/bin; a wrong password followed by the right one; a refused attempt from the internet",
            "look": "Unusual or a weakness, but no sign that someone got in: the owner should look within days. For example: many refused logins from one device at home; a service that crashes again and again; a full disk; a harmless file in a download folder that a scanner calls a trojan",
            "now": "Signs that someone got in, gained rights, hides, spreads or steals, or that a protection was switched off: tell the owner immediately. For example: one guest logs in to another machine; a new user, key, scheduled job or service that no update explains; a program fetched from an unknown address and run; a log cut short or a protection stopped outside an update",}},
}
# question -> kind of decision, and the answer that lets something happen
GO = {"failed_job": ("retry-backup", "retry"), "log_line": ("raise", "now"), "same_cause": ("group", "true"),
      "security": ("security", "now")}
# Not in here: moving a guest. One that is switched off can be moved, too.
START = {"vzstart", "qmstart", "hastart", "vzreboot", "qmreboot", "qmresume", "vzresume"}
STOP = {"vzstop", "qmstop", "vzshutdown", "qmshutdown", "hastop", "vzsuspend", "qmsuspend", "qmpause", "vzrollback", "qmrollback"}


# -- settings and records -----------------------------------------------------

def stage(conf):
    """0 unless the root-owned file says exactly 1 or 2."""
    try:
        with open(conf.get("autonomy", "stage_file", fallback="/etc/aiops/stage")) as fh:
            text = fh.read().strip()
        return int(text) if text in ("1", "2") else 0
    except OSError:
        return 0


def own(conf, name):
    return os.path.join(conf.get("autonomy", "state_dir", fallback="/var/lib/aiops-exec"), name)


def setting(conf, name, default):
    value = conf.getfloat("autonomy", name, fallback=default)
    if not math.isfinite(value) or value < 0:
        raise Fail(f"[autonomy] {name} is not a sensible number")
    return value


def sure(conf, kind):
    """How sure the model has to be."""
    return setting(conf, f"limit_{kind.replace('-', '_')}", 0.8)


class Refused(Fail):
    """The model server answers, but not to this text."""


class Store:
    """state.json (working notes) and journal.jsonl (every decision, append-only).
    A damaged file raises: without its memory this program must not act."""

    def __init__(self, conf):
        self.conf = conf

    def __enter__(self):
        self.lock = open(own(self.conf, "lock"), "w")
        fcntl.flock(self.lock, fcntl.LOCK_EX)
        try:
            with open(own(self.conf, "state.json")) as fh:
                self.state = json.load(fh)
        except FileNotFoundError:
            self.state = self.rebuild()
        except ValueError as e:
            self.lock.close()
            raise Fail(f"{own(self.conf, 'state.json')} is damaged; nothing will be decided") from e
        for key in ("seen", "open", "locked", "buttons", "sent", "waiting", "advice"):
            self.state.setdefault(key, {})
        self.state.setdefault("outbox", [])
        return self

    def rebuild(self):
        """The notes are gone, but the journal is not: what failed stays switched off."""
        locked, open_, journal = {}, {}, self.journal()
        for e in journal:
            d = decisions(journal).get(e.get("id"), {}) if "id" in e else {}
            if "ran" in e:
                open_[e["id"]] = {"action": e["ran"], "kind": e["ran"].split(":")[0], "t": e["t"], "node": None, "upid": None}
            if "outcome" in e:
                open_.pop(e["id"], None)
            if e.get("outcome") == "failed" or (e.get("label") == "wrong" and "ran" in d):
                locked[d.get("kind", "?")] = "it failed before state.json was lost"
            locked.pop(e.get("resumed"), None)
        return {"locked": locked, "open": open_, **({"start": journal[0]["t"]} if journal else {})}

    def __exit__(self, *_):
        self.save()
        self.lock.close()

    @contextlib.contextmanager
    def pause(self):
        """Let others in while a question to the model takes its time: a tap on the phone
        must not wait for it. Afterwards self.state is what they left behind."""
        self.save()
        fcntl.flock(self.lock, fcntl.LOCK_UN)
        try:
            yield
        finally:
            fcntl.flock(self.lock, fcntl.LOCK_EX)
            with open(own(self.conf, "state.json")) as fh:
                self.state = json.load(fh)

    def save(self):
        aiops.write_file(own(self.conf, "state.json"), json.dumps(self.state))

    def journal(self):
        path = own(self.conf, "journal.jsonl")
        try:
            with open(path) as fh:
                text = fh.read()
            whole, _, torn = text.rpartition("\n")
            if torn:  # a full disk or a crash cut the last line short
                print("journal.jsonl: dropped a half-written last line")
                aiops.write_file(path, whole + "\n" if whole else "")
            return [json.loads(x) for x in whole.split("\n") if x.strip()]
        except FileNotFoundError:
            return []
        except ValueError as e:
            raise Fail("journal.jsonl is damaged; nothing will be decided") from e

    def write(self, **entry):
        with open(own(self.conf, "journal.jsonl"), "a") as fh:
            fh.write(json.dumps({"t": round(time.time()), **entry}, ensure_ascii=False) + "\n")
            fh.flush()
            os.fsync(fh.fileno())


def digest(*parts):
    return hashlib.sha256("|".join(map(str, parts)).encode()).hexdigest()[:8]


def decisions(journal):
    """id -> decision, with its label and outcome merged in."""
    out = {}
    for e in journal:
        if "kind" in e:
            out[e["id"]] = dict(e)
        elif e.get("id") in out:
            d = out[e["id"]]
            if "judged" not in d or not bad(d):  # a mistake keeps the time when it came out
                if "label" in e or "outcome" in e:
                    d["judged"] = e["t"]
            d.update({k: e[k] for k in ("label", "outcome", "ran") if k in e})
    return out


def bad(d):
    return d.get("label") == "wrong" or d.get("outcome") == "failed"


def proof(journal, kind):
    """(right, wrong) go-aheads. Right ones count only since the last wrong one, and
    one per day: twenty warnings of one bad evening are one experience, not twenty."""
    done = sorted((d for d in decisions(journal).values()
                   if d["kind"] == kind and d["want"] == "act" and "judged" in d), key=lambda d: d["judged"])
    right, wrong = set(), 0
    for d in done:
        if bad(d):
            right, wrong = set(), wrong + 1
        elif d.get("label") == "right":
            right.add(dt.date.fromtimestamp(d["t"]))
    return len(right), wrong


# -- the decision model -------------------------------------------------------

def ask_decider(conf, name, text):
    """One typed question. Returns (option, probability, model name)."""
    question = QUESTIONS[name]
    options = set(question["criteria"])
    text = "".join(c if c.isprintable() or c in "\n\t" else " " for c in text)
    # The model reads 4096 tokens. How many that is depends on the text: checksums
    # need three times as many as words. So a refused text is tried again, shorter.
    for size in (5000, 2500, 1200):
        try:
            return ask_once(conf, question, options, text if len(text) <= size else
                            text[:size // 4] + "\n...\n" + text[-(size * 3 // 4 - 5):])
        except Refused:
            if len(text) <= size // 2 or size == 1200:
                raise
    return None


def ask_once(conf, question, options, text):
    headers = {"Content-Type": "application/json"}
    try:
        with open(conf.get("decider", "key_file")) as fh:
            headers["Authorization"] = "Bearer " + fh.read().strip()
        raw = aiops.http(conf.get("decider", "url").rstrip("/") + "/systemone", method="POST", headers=headers,
                         body=json.dumps({"state": text, "questions": {"q": question}}).encode(),
                         timeout=conf.getint("decider", "timeout", fallback=120))
        reply = json.loads(raw)
        answer = reply["answers"]["q"]
        if question["type"] == "noul":
            probs = {"true": float(answer["noul"]), "false": 1 - float(answer["noul"])}
        else:
            probs = {str(k): float(v) for k, v in answer["probabilities"].items()}
        if set(probs) != options or not all(0 <= p <= 1 for p in probs.values()) or abs(sum(probs.values()) - 1) > 0.02:
            raise Fail("the answer is not a probability for each option")
        best = max(probs, key=probs.get)
        return best, probs[best], clean(reply.get("model") or "", 80)
    except urllib.error.HTTPError as e:
        raise (Refused if e.code in (400, 413, 422) else Fail)(f"decision model: HTTP {e.code}") from e
    except (OSError, ValueError, LookupError, TypeError, AttributeError, RecursionError) as e:
        raise Fail(f"decision model: {clean(e, 120) or type(e).__name__}") from e


# -- the second level (senior.py) ----------------------------------------------

def hand_over(conf, name, option, p):
    """Should a stronger model look at this? The small model's own doubt decides, and
    the weight of its answer: nothing happens on one opinion alone."""
    return second_level_up(conf) and beyond(conf, name, option, p)


def beyond(conf, name, option, p):
    if name == "same_cause":  # two alerts stay apart unless both think otherwise, so a "no" is final
        return option == "true"
    return p < conf.getfloat("senior", "escalate_below", fallback=0.8) or option == GO[name][1]


def combine(conf, name, option, p, answer):
    """One result from two opinions. The second one counts, with three exceptions, all on the
    careful side. A clear alarm stands: in the exam the stronger model wanted to turn down five
    of the nine urgent warnings that the small one had seen, and all nine were real. A repeat is off
    when the first look called for a person. Two alerts are one only if both think so."""
    if name in ("log_line", "security") and option == "now" and p >= sure(conf, GO[name][0]):
        return "now"
    if name == "failed_job" and answer == "retry" and option == "person":
        return "person"
    if name == "same_cause" and option == "false":
        return "false"
    return answer


def second_level_up(conf):
    """Did a stronger model answer in the last half hour? The service writes it down. While
    there is none, nothing waits for it."""
    try:
        with open(own(conf, "senior.json")) as fh:
            return time.time() - json.load(fh)["t"] < 1800
    except (OSError, ValueError, LookupError, TypeError):
        return False


def second_opinion(conf, store, ident, name, text, first, background="", about=None):
    """Ask for it, or fetch it. first: (option, probability, model) of the small model.
    Returns None while waiting, then {"first", "answer", "reason", "who"}. Without an answer
    in time "who" is empty and the first opinion counts: nobody is ever waited for in vain.
    about: what the question belongs to, in case that is gone when the answer comes."""
    if done := store.state["advice"].get(ident):
        return done
    if ident not in store.state["waiting"]:
        # What looks dangerous comes first. A flood must not keep the queue busy for hours.
        urgent = first[0] == GO[name][1]
        patience = 900 if name == "security" else 1200 if name == "same_cause" or urgent and name == "log_line" else 7200
        if sum(w["until"] > time.time() and (w["urgent"] or not urgent) for w in store.state["waiting"].values()) >= 30:
            return {"first": first, "answer": None, "reason": "", "who": ""}
        store.state["waiting"][ident] = {"question": name, "text": text[:9000], "background": background[:5000], "first": list(first),
                                         "t": time.time(), "until": time.time() + patience, "urgent": urgent, "about": about}
        return None
    if time.time() > store.state["waiting"][ident]["until"]:
        about = store.state["waiting"].pop(ident)["about"]
        store.state["advice"][ident] = {"first": list(first), "answer": None, "reason": "", "who": "", "t": time.time(), "about": about}
        return store.state["advice"][ident]
    return None


def chain(model, who):
    """Names the two models that decided. An exam counts for exactly this pair."""
    return f"{model} + {who}" if who else model


def examined(conf, store, model):
    """The result of the exam of this model, or pair of models, as things are now."""
    exam = store.state.get("exams", {}).get(model or "") or {}
    return exam if exam.get("questions") == exam_id(conf) else {}


def cmd_advise(conf, _args):
    """(service) Puts what was handed over to the strongest model there is, one at a time."""
    import senior  # pylint: disable=import-outside-toplevel
    become("aiops-exec")
    if not senior.servers(conf):
        return print("no second level configured")
    begun, looked = time.time(), 0
    while time.time() - begun < 6 * 3600:  # then systemd starts it afresh
        if time.time() - looked > 600:
            looked = time.time()
            if who := senior.find(conf):
                aiops.write_file(own(conf, "senior.json"), json.dumps({"t": looked, "id": who["id"]}))
        if not advise_once(conf, senior):
            time.sleep(15)
    return None


def advise_once(conf, senior):
    """Answer one waiting question. False: there was nothing to do, or nobody to ask."""
    if not peek(conf, "waiting"):
        return False
    who = senior.find(conf)
    if not who:
        return False
    with Store(conf) as store:
        now, waiting = time.time(), store.state["waiting"]
        open_ = {k: w for k, w in waiting.items() if w["until"] > now}
        if not open_:
            return False
        ident = min(open_, key=lambda k: (not open_[k]["urgent"], open_[k]["t"]))
        w = open_[ident]
        answer, reason, name = None, "", ""
        try:
            with store.pause():
                answer, reason = senior.decide(conf, who, QUESTIONS[w["question"]], w["text"], w["background"])
            name = who["id"]
        except Fail as e:
            print(f"{ident}: no answer from {who['id']}: {e}")
            w = store.state["waiting"].get(ident)
            if w and not w.get("failed"):  # once more, perhaps with another model
                w["failed"] = True
                return True
        if store.state["waiting"].pop(ident, None):
            store.state["advice"][ident] = {"first": w["first"], "answer": answer, "reason": reason, "who": name, "t": time.time(), "about": w.get("about")}
        print(f"{ident} {w['question']}: first '{w['first'][0]}' ({w['first'][1]:.0%}), then '{answer}' by {name or 'nobody'}")
    return True


# -- rules --------------------------------------------------------------------

def why_stopped(pve, data, vmid):
    """'itself', 'person' or 'unknown'. Only 'itself' may be undone by a rule."""
    for s in data["ha"]:
        if s.get("type") == "service" and str(s.get("sid")) in (f"ct:{vmid}", f"vm:{vmid}"):
            # HA restarts what it manages. Stopped anyway: someone asked for it, or HA gave up.
            return "unknown" if s.get("request_state") in (None, "started") else "person"
    if "ha" in data["errors"]:
        return "unknown"
    power = []
    for node in data["nodes"]:
        for t in pve.get(f"/nodes/{node}/tasks?vmid={vmid}&limit=20") or []:
            # A start that failed after a deliberate stop does not undo the stop.
            if t.get("type") in STOP or (t.get("type") in START and re.fullmatch(r"OK|WARNINGS: \d+", str(t.get("status")))):
                power.append((t.get("starttime") or 0, t["type"]))
    if not power:
        return "unknown"
    return "person" if max(power)[1] in STOP else "itself"


def rule_decisions(pve, conf, data, found, actions, seen):
    """Clear cases, no model. A problem must last for two runs in a row."""
    lasting = {f["key"] for f in found if seen[f["key"]]["runs"] >= 2}
    guests = {r["vmid"]: r for r in data["resources"] if r.get("type") in ("qemu", "lxc")}
    for vmid in sorted(guests):
        key, action = f"guest:{vmid}", f"start-guest:{vmid}"
        if key in lasting and action in actions:
            who = why_stopped(pve, data, vmid)
            want = {"itself": "act", "person": "leave"}.get(who, "ask")
            yield {"kind": "start-guest", "target": key, "want": want, "action": action, "since": seen[key]["first"],
                   "why": {"itself": "it stopped without anyone asking for it", "person": "a person or HA stopped it",
                           "unknown": "it is not clear who stopped it"}[who]}
    dead = {}
    for s in data["services"]:
        if not s["ok"]:
            dead.setdefault(s["vmid"], []).append(f"service:{s['name']}")
    for vmid, keys in sorted(dead.items()):
        action = f"restart-guest:{vmid}"
        lasting_keys = [k for k in keys if k in lasting]
        if not lasting_keys or action not in actions:
            continue
        want, why = "act", "its service has not answered for two checks in a row"
        if len(dead) > 1:  # several at once: the network, the storage or this container
            want, why = "ask", f"{len(dead)} guests do not answer, so the cause is probably elsewhere"
        elif (guests[vmid].get("uptime") or 0) < 900:
            want, why = "ask", "it was started only minutes ago and still does not answer"
        yield {"kind": "restart-guest", "target": lasting_keys[0], "want": want, "action": action,
               "since": seen[lasting_keys[0]]["first"], "why": why}


# -- decisions that need reading ----------------------------------------------

def backup_text(task, vmids, log):
    """What the model gets to read about a failed backup: the part of the log about the
    guests that failed. In a job with many guests the error is somewhere in the middle."""
    log = [x for x in log if not re.match(r"INFO:\s+\d+% ", x)]  # progress
    out = [f"Job: vzdump on {task.get('node')}"]
    for vmid in sorted(vmids)[:3]:
        end = next((i for i, x in enumerate(log) if x.startswith(f"ERROR: Backup of VM {vmid} failed")), None)
        if end is None:
            continue
        start = max((i for i, x in enumerate(log[:end]) if x.startswith(f"INFO: Starting Backup of VM {vmid} ")), default=max(0, end - 15))
        out += log[start:end + 1][:5] + (["..."] if end - start > 20 else []) + log[max(start + 5, end - 15):end + 1]
    return "\n".join(x[:400] for x in out + log[-2:])


def model_decisions(conf, data, found, store):
    """Yield at most ten answers per run; the rest waits for the next one."""
    known = {e["id"] for e in store.journal() if "kind" in e}
    budget = 10
    text = {f["key"]: f["text"] for f in found}

    def judge(name, target, since, state):
        nonlocal budget
        kind, go = GO[name]
        ident = digest(kind, target, since)
        if ident in known:
            return None
        d = {"kind": kind, "target": target, "since": since, "action": None}
        second = None
        if ident in store.state["waiting"] or ident in store.state["advice"]:
            option, p, model = (store.state["advice"].get(ident) or store.state["waiting"][ident])["first"]
        elif budget <= 0:
            return None
        else:
            budget -= 1
            try:
                with store.pause():
                    option, p, model = ask_decider(conf, name, state)
                store.state["answered"] = time.time()
            except Refused as e:  # this text, not the server: it must not hold up the others
                if not conf.has_section("senior"):
                    return {**d, "want": "ask", "why": f"the model could not read this ({e})"}
                option, p, model = {"failed_job": "person", "log_line": "this_week", "same_cause": "false"}[name], 0.0, "unread"
        # An answer that is there counts, even if nobody could be asked any more.
        if ident in store.state["advice"] or hand_over(conf, name, option, p):
            second = second_opinion(conf, store, ident, name, state, (option, p, model), background(),
                                    {"kind": kind, "target": target, "since": since, "text": text.get(target, "")})
            if second is None:
                held.add(target)
                return None
        d.update(p=round(p, 3), model=model, why=f"the model says '{option}' ({p:.0%})")
        if second and second["who"]:
            answer = combine(conf, name, option, p, second["answer"])
            d.update(want="act" if answer == go else {"person": "ask"}.get(answer, "leave"), disputed=answer != second["answer"], model=chain(model, second["who"]), second=second["who"],
                     reason=second["reason"], why=f"first look: '{option}' ({p:.0%}); second look: '{second['answer']}'. {second['reason'].rstrip('.')}")
            return d
        d["want"] = "act" if option == go else {"person": "ask"}.get(option, "leave")
        if d["want"] == "act" and p < sure(conf, kind):  # nor does it count as a go-ahead later
            d.update(want="ask", why=d["why"] + f", which is less than the {sure(conf, kind):.0%} it needs")
        return d

    held = set()  # waits for the second level

    def background():
        """What our own program knows, for the second level."""
        health = (data["ceph"] or {}).get("health", {}).get("status", "unknown")
        lines = [f"Ceph: {health}. Nodes online: {sum(bool(n.get('online')) for n in data['status'] if n.get('type') == 'node')}.",
                 "Other findings right now:"] + [f"- {f['sev']}: {f['text']}" for f in found if f["sev"] != "info"][:12]
        past = [d for d in decisions(store.journal()).values() if "label" in d and d["kind"] in ("retry-backup", "raise")][-6:]
        lines += ["The owner's verdicts on earlier decisions:"] + [f"- {clean(d.get('text'), 140)} -> {d['kind']}: {d['label']}" for d in past] if past else []
        return "\n".join(lines)

    # 1. Failed backups: once per task, then one action per guest in it. While
    #    another backup runs, both the answer and the action would come too early.
    failed = {}
    for vmid, upid in data["failed_backups"].items():
        failed.setdefault(upid, []).append(vmid)
    if (aiops.backup_trouble(conf, data) or ("",))[0] == "running":
        failed = {}
    for upid, vmids in failed.items():
        task = next(t for t in data["tasks"] if t.get("upid") == upid)
        d = judge("failed_job", f"task:{upid}", task["endtime"], backup_text(task, vmids, data["logs"][upid]))
        if d:
            error = next((x for x in data["logs"][upid] if x.startswith("ERROR: Backup of VM")), "no error line in the log")
            d["text"] = f"Backup of guest {', '.join(map(str, sorted(vmids)))} failed on {task.get('node')}. {error}"
            if len(vmids) == 1 and vmids[0] in aiops.ids(conf, "actions", "allowed_guests"):
                d["action"] = f"retry-backup:{vmids[0]}"
            elif d["want"] == "act":
                d["want"] = "ask"
                d["why"] += "; that is several guests, or one that is not on my list, so I cannot do it"
            yield d

    # 2. How urgent is a warning that would otherwise wait for the daily report?
    recent = [f for f in found if f["sev"] != "info" and not f["key"].startswith(("collect:", "expiry:"))
              and data["now"] - store.state["seen"][f["key"]]["first"] < DAY]
    for f in [f for f in recent if f["sev"] == "warn"]:
        upid, log = f["key"].removeprefix("task:"), ""
        if upid in data["logs"]:
            vmids = [v for v, u in data["failed_backups"].items() if u == upid]
            log = "\n" + backup_text(next(t for t in data["tasks"] if t.get("upid") == upid), vmids, data["logs"][upid])
        d = judge("log_line", f["key"], store.state["seen"][f["key"]]["first"], f["text"] + log)
        if not d:
            continue
        # 3. Does it belong to a problem that is already known? Only worth asking
        #    about something the owner would be told of right now.
        for other in [o for o in recent if o["sev"] == "crit"][:2] if d["want"] == "act" else []:
            g = judge("same_cause", f"{f['key']}+{other['key']}", d["since"], f"Alert 1: {other['text']}\nAlert 2: {text[f['key']]}")
            if g:
                g["other"] = other["text"]
                if g["want"] == "act":
                    d["group"] = g
                yield g
        if not any(t.startswith(f"{f['key']}+") for t in held):  # else it comes with the next run, complete
            yield d

    # 4. What was handed over about something that is over by now. A clear alarm is still told.
    for box in ("waiting", "advice"):
        for ident, w in list(store.state[box].items()):
            about = w.get("about")
            if not about or about["kind"] != "raise" or about["target"] in text:
                if w["t"] < time.time() - DAY:
                    del store.state[box][ident]  # its cause is gone, nobody will ask for it again
                continue
            option, p, model = w["first"]
            clear = option == "now" and p >= sure(conf, "raise") or w.get("answer") == "now"
            del store.state[box][ident]
            if ident not in known:
                yield {**about, "action": None, "want": "soft" if clear else "leave", "p": p, "model": model,
                       "text": about["text"] + " (already over)", "why": f"first look: '{option}' ({p:.0%}); it was over before the second look"}

    # 5. Nothing asked for most of a day: does it still answer?
    if time.time() - store.state.get("answered", 0) > 0.8 * DAY:
        ask_decider(conf, "log_line", "systemd[1]: Started Daily apt download activities.")
        store.state["answered"] = time.time()


# -- the gate -----------------------------------------------------------------

def gate(conf, store, d, data, valid, log=None):
    """Everything that must hold before a decision may happen without a person.
    Returns the reasons against it as (code, text); an empty list means go."""
    kind = d["kind"]
    need, by, _ = KINDS[kind]
    no = []

    def must(ok, code, text):
        if not ok:
            no.append((code, text))

    why = aiops.stopped(conf)
    must(not why, "stop", f"the emergency stop is on: {why}")
    must(stage(conf) >= need, "stage", f"this needs stage {need}, now it is {stage(conf)}")
    must(kind not in store.state["locked"], "locked", f"switched off: {store.state['locked'].get(kind)}")
    if by == "model":
        right, _ = proof(store.journal(), kind)
        least = setting(conf, "min_right", 20)
        must(right >= least, "proof", f"confirmed on only {right} of {least:.0f} days so far")
        must(examined(conf, store, d.get("model")).get("passed"), "exam", f"{d.get('model')} has not passed 'aiops exam' as things are now")
        limit = sure(conf, kind)
        must(d.get("second") or d.get("p", 0) >= limit, "unsure", f"the model is not sure enough ({d.get('p', 0):.0%}, needed {limit:.0%})")
    if kind not in ("start-guest", "restart-guest", "retry-backup"):
        return no

    action = d["action"]
    must(action in valid, "invalid", "the action is not valid now: guest not listed, or the cluster is degraded")
    # A person may act on a cluster with a warning. This program may not.
    must((data["ceph"] or {}).get("health", {}).get("status") == "HEALTH_OK", "ceph", "Ceph reports a warning")
    must(not data["errors"], "blind", "a part of the cluster could not be read")
    must(not store.state["open"], "busy", "an earlier action is still being checked")
    guest = next((r for r in data["resources"] if r.get("vmid") == int(action.split(":")[1])), {}) if action else {}
    must(not guest.get("lock"), "lock", f"the guest is busy ({clean(guest.get('lock'), 30)})")
    if kind == "retry-backup":
        if trouble := aiops.backup_trouble(conf, data):
            no.append(trouble)
    if log is not None:
        try:
            aiops.check_limits(conf, log, action)
        except Fail as e:
            no.append(("limit", str(e)))
        else:
            must(not lately(log), "busy", "another action was started less than 40 minutes ago")
    return no


def lately(log):
    """Also what a person started with 'aiops approve', which nobody follows up."""
    log.seek(0)
    return any(time.time() - e["time"] < 2400 for e in map(json.loads, filter(str.strip, log)))


SHADOW = {"stage", "proof", "exam"}  # reasons that only mean "not trusted yet"
FIRM = {"stop", "invalid", "limit", "storage", "space"}  # nor with a tap on the phone
SOON = {"busy", "running", "lock"}  # look again in 15 minutes


# -- messages -----------------------------------------------------------------

def button(conf, store, label, ident, verb):
    """A button that works once, for one decision, for a limited time."""
    token = secrets.token_hex(16)
    hours = {"do": 2, "isolate": 24, "stop": 24 * 365, "reconnect": 24 * 365}.get(verb, 72)
    store.state["buttons"][hashlib.sha256(token.encode()).hexdigest()] = {
        "id": ident, "verb": verb, "until": time.time() + hours * 3600}
    with open(conf.get("autonomy", "button_token_file")) as fh:
        bearer = fh.read().strip()
    return {"action": "http", "label": label, "url": conf.get("autonomy", "reply_url"), "method": "POST",
            "headers": {"Authorization": f"Bearer {bearer}"}, "body": token, "clear": True}


def tell(conf, store, title, text, *, priority=3, buttons=(), ident="", limit=True, sound=None):
    """Send with buttons. A phone that cannot be reached must not stop the rest: then the
    message waits in the outbox, and the answer is False. limit: counts for the day's
    maximum. sound: ring like this priority, without making the message less important."""
    today = dt.date.today().isoformat()
    sent = store.state["sent"].get(today, 0)
    # A flood of alarms is as bad as none. A failed action (5) is always sent.
    if limit and priority < 5 and sent >= setting(conf, "max_messages", 12) * (1 if priority < 4 else 3):
        print(f"not sent, enough messages today: {title}. It is in 'aiops review'")
        return False
    try:
        made = [button(conf, store, label, ident, verb) for label, verb in buttons]
    except OSError:
        made = []  # no button token (yet): the message matters more
    # Into the outbox first: a crash while sending means twice, not never. And the buttons
    # must be known before the message leaves: a tap can come back at once.
    box = store.state["outbox"] + [{"t": time.time(), "title": title, "text": text, "priority": priority, "buttons": list(buttons),
                                    "ident": ident, "limit": limit, "sound": sound}]
    mine = box[-1]
    while len(box) > 60:  # the least important goes first, the oldest of those
        box.remove(min(box, key=lambda m: (m["priority"], m["t"])))
    store.state["outbox"] = box
    store.save()
    try:
        aiops.notify(conf, title, aiops.no_links(text), sound or priority, made, conf.get("autonomy", "token_file", fallback=None))
    except (Fail, OSError) as e:
        print(f"message not sent, will try again: {clean(e)}")
        return False
    store.state["outbox"] = [m for m in store.state["outbox"] if m is not mine]
    store.state["sent"] = {today: sent + bool(limit)}
    return True


def send_again(conf, store):
    """What could not be sent in an earlier run."""
    waiting, store.state["outbox"] = store.state["outbox"], []
    for i, m in enumerate(waiting):
        age = time.time() - m["t"]
        if age < 3 * DAY:
            # An offer to act is out of date by now; a judgement or a stop is not.
            buttons = [b for b in m["buttons"] if b[1] != "do" or age < 3600]
            tell(conf, store, m["title"], m["text"].split("\n(late:")[0] + f"\n(late: from {dt.datetime.fromtimestamp(m['t']):%d %b %H:%M})",
                 priority=m["priority"], buttons=buttons, ident=m["ident"], limit=m.get("limit", True), sound=m.get("sound"))
            if store.state["outbox"]:  # still not reachable: the rest need not try
                store.state["outbox"][-1]["t"] = m["t"]
                store.state["outbox"] += waiting[i + 1:]
                return


ASK = (("Do it", "do"), ("No", "wrong"), ("Stop everything", "stop"))
JUDGE = (("Right", "right"), ("Wrong", "wrong"))
DONE = (("Good", "right"), ("Wrong", "wrong"), ("Stop everything", "stop"))


# -- carrying out -------------------------------------------------------------

def carry_out(conf, store, ident, action, data, valid, by, log):
    if why := aiops.stopped(conf):
        raise Fail(f"the emergency stop is on: {why}")
    guest, path, params = aiops.api_call(conf, action, data, valid)
    kind = action.split(":")[0]
    store.state["open"][ident] = {"action": action, "kind": kind, "t": time.time(), "node": guest["node"], "upid": None}
    store.write(id=ident, ran=action, by=by)
    store.save()  # before the call: a crash must leave it open, not forgotten
    try:
        upid = aiops.fire(conf, log, action, guest, path, params, by)
    except Fail as e:
        fail_action(conf, store, ident, f"the call failed: {e}")
        return None
    store.state["open"][ident]["upid"] = upid
    return upid


def fail_action(conf, store, ident, why):
    item = store.state["open"].pop(ident)
    store.write(id=ident, outcome="failed", why=clean(why))
    store.state["locked"][item["kind"]] = f"{item['action']} did not work: {clean(why, 120)}"
    tell(conf, store, f"Failed: {item['action']}",
         f"{clean(why)}.\n'{item['kind']}' is switched off until: aiops resume {item['kind']}", priority=5,
         buttons=(("Stop everything", "stop"),), ident=ident)


def verify(conf, store, pve, data):
    """Look at every action that was started. Not better after a while = failed."""
    for ident, item in list(store.state["open"].items()):
        age, vmid = time.time() - item["t"], int(item["action"].split(":")[1])
        if item["kind"] == "retry-backup":
            status = {}
            if re.fullmatch(r"UPID:[A-Za-z0-9:@!._-]+", str(item["upid"])):
                with contextlib.suppress(Fail):  # its node may be down: then the time limit decides
                    status = pve.get(f"/nodes/{item['node']}/tasks/{item['upid']}/status") or {}
            if status.get("status") == "stopped":
                good = bool(re.fullmatch(r"OK|WARNINGS: \d+", str(status.get("exitstatus"))))
                why = f"the backup ended with: {status.get('exitstatus')}"
            else:
                good, why = (False if age > DAY / 2 else None), "the backup did not end within 12 hours"
        else:
            guest = next((r for r in data["resources"] if r.get("vmid") == vmid), {})
            alive = guest.get("status") == "running" and all(s["ok"] for s in data["services"] if s["vmid"] == vmid)
            blind = "resources" in data["errors"]
            good, why = (True if alive and age > 300 and not blind else False if age > 2400 else None), \
                "it is still not running, or its service does not answer"
        if good:
            del store.state["open"][ident]
            store.write(id=ident, outcome="fixed")
            print(f"{item['action']}: worked")
        elif good is False:
            fail_action(conf, store, ident, why)


def handle(conf, store, d, data, valid):
    ident = digest(d["kind"], d["target"], d["since"])
    if any(e.get("id") == ident and "kind" in e for e in store.journal()):
        return
    acts = d["kind"] in ("start-guest", "restart-guest", "retry-backup")
    subject = d["action"] or ("failed backup" if acts else d["target"])
    problem = clean(d.get("text") or d["target"], 300)
    entry = {k: d[k] for k in ("kind", "target", "since", "want", "action", "why", "p", "model", "second") if d.get(k) is not None}

    def record(did, no=()):
        store.state["advice"].pop(ident, None)  # only now: while it waits for a better moment, a "no" must not get lost
        store.write(id=ident, did=did, against=[c for c, _ in no], text=problem, **entry)
        print(f"{ident} {d['kind']} {subject}: {d['want']}, {did} {'; '.join(t for _, t in no)}")

    if d["want"] == "leave":
        return record("nothing")
    if d["want"] == "soft":
        record("done")
        tell(conf, store, "Probably not urgent, but have a look", f"{problem}\n({d['why']})", priority=2, ident=ident, limit=False)
        return None
    if d["want"] == "ask" and not acts:
        return record("nothing")

    with aiops.action_log(conf) if acts else contextlib.nullcontext() as log:
        no = gate(conf, store, d, data, valid, log)
        codes = {c for c, _ in no}
        if codes & SOON and not codes & {"stop", "limit"}:
            return print(f"{subject}: waits, {'; '.join(t for c, t in no if c in SOON)}")
        if d["want"] == "act" and not no:
            record("done")
            if acts:
                try:
                    started = carry_out(conf, store, ident, d["action"], data, valid, "aiops", log)
                except Fail as e:  # refused before anything was sent
                    store.write(id=ident, note=f"not run: {e}")
                    started = None
                if started:
                    tell(conf, store, f"Done: {subject}", f"{problem}\nReason: {d['why']}.\nI check whether it helped.",
                         buttons=DONE, ident=ident)
            elif d["kind"] == "raise":
                group = d.get("group")
                joined = group and not gate(conf, store, group, data, valid)
                tell(conf, store, "Belongs to an earlier alarm" if joined else "Two opinions: look at this today" if d.get("disputed") else "Look at this today",
                     problem + (f"\nProbably the same cause as: {group['other']}" if joined else "") + f"\n({d['why']})",
                     priority=3 if joined or d.get("disputed") else 4, buttons=JUDGE, ident=ident)
            return None

        if stage(conf) == 0:
            record("recorded", no)
            if d["want"] == "act" and codes <= SHADOW:  # everything else held: this is what the first months are for
                tell(conf, store, f"I would have: {KINDS[d['kind']][2]}",
                     f"{problem}\nReason: {d['why']}.\nNothing was done. Would it have been right?",
                     priority=2, buttons=JUDGE, ident=ident)
            return None

        record("asked", no)
        if not acts:
            tell(conf, store, f"I would have: {KINDS[d['kind']][2]}", f"{problem}\nReason: {d['why']}.\nWould it have been right?",
                 priority=2, buttons=JUDGE, ident=ident)
            return None
        if not d["action"]:
            tell(conf, store, "Look at this: failed backup", f"{problem}\n{d['why'][:1].upper() + d['why'][1:]}.\n"
                 "Check the backup storage, then run the job again in Proxmox: Datacenter > Backup.", priority=4, ident=ident)
            return None
        may = stage(conf) >= 1 and not codes & FIRM
        reasons = "\n".join(f"- {t}" for _, t in no)
        tell(conf, store, f"Your decision: {subject}",
             f"{problem}\n{d['why'][:1].upper() + d['why'][1:]}." + (f"\nWhy I do not do it myself:\n{reasons}" if reasons else ""),
             priority=4, buttons=ASK if may else (), ident=ident)
    return None


def track(store, data, found):
    """How long has each problem been there? One that cannot be seen now is kept."""
    old, seen = store.state["seen"], {}
    for f in found:
        before = old.get(f["key"], {"first": round(data["now"]), "runs": 0})
        seen[f["key"]] = {"first": before["first"], "runs": before["runs"] + 1, "last": round(data["now"])}
    for key, item in old.items():
        # A problem that comes and goes stays one problem for an hour.
        if key not in seen and (data["now"] - item.get("last", 0) < 3600 or key.startswith(tuple(data["hidden"]))):
            seen[key] = {**item, "runs": 0}
    store.state["seen"] = seen


def cmd_decide(conf, _args):
    """Every 15 minutes, a few minutes after the alerts."""
    become("aiops-exec")
    count = own(conf, "failures")
    try:
        decide_all(conf)
    except Exception as e:
        # Without this message, silence would look like "nothing to decide".
        with contextlib.suppress(OSError, ValueError, Fail):
            try:
                with open(count) as fh:
                    n = int(fh.read())
            except FileNotFoundError:
                n = 0
            aiops.write_file(count, str(n + 1))
            if n % 96 == 3:  # after an hour, then daily
                aiops.notify(conf, "No decisions are being made", f"For {n + 1} runs now: {clean(e) or type(e).__name__}\n"
                             "Alerts and the daily report do not need this. See 'When it stops deciding' in docs/17.",
                             4, (), conf.get("autonomy", "token_file", fallback=None))
        raise
    with contextlib.suppress(FileNotFoundError):
        os.unlink(count)


def each(conf, store, items, data, valid):
    for d in items:
        try:
            handle(conf, store, d, data, valid)
        except Busy as e:
            print(f"{d['kind']} {d['target']}: waits, {e}")
        store.save()


def decide_all(conf):
    with Store(conf) as store:
        now = time.time()
        store.journal()  # damaged? then stop here, before anything else
        store.state["buttons"] = {k: b for k, b in store.state["buttons"].items() if b["until"] > now}
        pve = aiops.reader(conf)
        data = aiops.collect(pve, conf, ages=False)
        found, valid = aiops.evaluate(data, conf)
        text = {f["key"]: f["text"] for f in found}
        track(store, data, found)
        verify(conf, store, pve, data)
        store.state.setdefault("start", round(now))
        send_again(conf, store)
        each(conf, store, ({**d, "text": text[d["target"]]} for d in rule_decisions(pve, conf, data, found, valid, store.state["seen"])),
             data, valid)

        def described():
            for d in model_decisions(conf, data, found, store):
                first = d["target"].split("+")[0]
                yield {"text": text.get(first, first) + (f" -- earlier: {d['other']}" if "other" in d else ""), **d}
        try:
            store.state.setdefault("answered", now)
            each(conf, store, described(), data, valid)
            store.state.pop("mute", None) if store.state["answered"] >= now else None
        except Fail as e:
            print(f"no model decisions: {e}")
            if now - store.state["answered"] > DAY and not store.state.get("mute"):
                store.state["mute"] = True
                tell(conf, store, "The decision model does not answer",
                     f"For a day now: {e}. Rules and alerts work without it.", priority=3)


# -- the phone ----------------------------------------------------------------

def reply(conf, body, when):
    """One message from the reply topic."""
    import guard  # pylint: disable=import-outside-toplevel  # it builds on this module
    if body.strip().lower() == "stop":
        return halt(conf, "sent from the phone")
    if not re.fullmatch(r"[0-9a-f]{32}", body):
        return print("reply ignored: not a button of mine")
    key = hashlib.sha256(body.encode()).hexdigest()
    b = peek(conf).get(key)  # before the lock: a stop must not wait for a running check
    done = bool(b and b["verb"] == "stop")
    if done:
        halt(conf, "button on the phone")
    with Store(conf) as store:
        b = store.state["buttons"].get(key)
        # "Do it" counts from now: it may have waited in ntfy while this container was down.
        if not b or b["until"] < (time.time() if b["verb"] in ("do", "isolate") else when):
            print("reply ignored: this button was used already, or is too old")
            tell(conf, store, "Nothing was done", "That button was used already, or is too old.", priority=2)
            return None
        ident, verb = b["id"], b["verb"]
        d = decisions(store.journal()).get(ident)
        # One answer per decision: it retires its other answers, but not the stop, and
        # after "Right" you may still want to unplug the guest.
        keep = {"stop"} | ({"isolate"} if verb == "right" else set())
        store.state["buttons"] = {k: x for k, x in store.state["buttons"].items() if x["id"] != ident or (x["verb"] in keep and k != key)}
        store.save()
        if verb == "stop":
            return None if done else halt(conf, "button on the phone")
        if not d:
            return None
        if verb in ("isolate", "reconnect"):
            store.write(id=ident, note=f"{verb} tapped")
            return guard.tapped(conf, store, ident, d, verb)
        store.write(id=ident, label="wrong" if verb == "wrong" else "right", by="phone")
        print(f"{ident}: {verb}")
        if verb == "wrong" and d.get("ran") and d["kind"] in KINDS:
            store.state["locked"][d["kind"]] = f"you marked {d['ran']} as wrong"
        if verb == "do":
            do_it(conf, store, ident, d)
    return None


def do_it(conf, store, ident, d):
    """You tapped "Do it". Everything is checked again, on the live cluster."""
    try:
        if stage(conf) < 1:
            raise Fail("buttons that act need stage 1")
        if store.state["open"]:
            raise Fail("an earlier action is still being checked")
        with aiops.action_log(conf) as log:
            aiops.check_limits(conf, log, d["action"])
            if lately(log):
                raise Fail("another action was started less than 40 minutes ago")
            data = aiops.collect(aiops.reader(conf), conf, ages=False)
            valid = aiops.evaluate(data, conf)[1]
            if carry_out(conf, store, ident, d["action"], data, valid, "phone", log):
                tell(conf, store, f"Started: {d['action']}", "I check whether it helped.", priority=4)
    except (Fail, OSError) as e:
        tell(conf, store, f"Not done: {d['action']}", str(e), priority=4)


def peek(conf, what="buttons"):
    try:
        with open(own(conf, "state.json")) as fh:
            return json.load(fh).get(what, {})
    except (OSError, ValueError):
        return {}


def cmd_listen(conf, _args):
    """Wait for button presses. No open port: this program calls ntfy, not the other way round."""
    become("aiops-exec")
    place = own(conf, "listen.json")
    try:
        with open(place) as fh:
            last = json.load(fh)
    except (OSError, ValueError):
        last = {"time": int(time.time()), "ids": []}
        aiops.write_file(place, json.dumps(last))  # a later start must look back to here
    base = f"{conf.get('ntfy', 'url')}/{conf.get('autonomy', 'reply_topic', fallback='cluster-reply')}/json"
    with open(conf.get("autonomy", "token_file")) as fh:
        headers = {"Authorization": "Bearer " + fh.read().strip()}
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), aiops.NoRedirect())
    req = urllib.request.Request(f"{base}?since={last['time']}", headers=headers)
    # ntfy sends a sign of life every 45 seconds. Without one, start again (systemd).
    with opener.open(req, timeout=130) as stream:
        while line := stream.readline(100_000):
            try:
                msg = json.loads(line)
                if msg.get("event") != "message" or msg["id"] in last["ids"] or msg["time"] < last["time"]:
                    continue
                ids_ = last["ids"] if msg["time"] == last["time"] else []
                last = {"time": msg["time"], "ids": ids_ + [msg["id"]]}
                aiops.write_file(place, json.dumps(last))  # first: a button never works twice
                reply(conf, str(msg.get("message", ""))[:200], msg["time"])
            except (Fail, OSError, ValueError, LookupError, TypeError, AttributeError) as e:
                print(f"reply failed: {clean(e)}")
    raise Fail("ntfy closed the connection")


# -- commands for people ------------------------------------------------------

def halt(conf, why):
    aiops.write_file(own(conf, "stop"), f"{dt.datetime.now():%Y-%m-%d %H:%M}: {why}\n")
    print(f"EMERGENCY STOP: {why}")
    with contextlib.suppress(Fail, OSError):
        aiops.notify(conf, "Emergency stop is on", "Nothing acts any more. Alerts and reports go on.\n"
                     "To release it: pct exec 109 -- aiops resume", 4, (), conf.get("autonomy", "token_file", fallback=None))


def cmd_stop(conf, args):
    path = conf.get("autonomy", "stop_file", fallback="/etc/aiops/stop")
    with open(path, "w") as fh:
        fh.write(f"{dt.datetime.now():%Y-%m-%d %H:%M}: {' '.join(args.what) or 'by hand'}\n")
    os.chmod(path, 0o644)
    print("Emergency stop is on: no action runs, not even an approved one. Off again: aiops resume")


def cmd_resume(conf, args):
    for kind in args.what:
        if kind not in KINDS:
            raise Fail(f"unknown kind {clean(kind, 30)}; there are: {', '.join(KINDS)}")
    if not args.what:
        for key, default in (("stop_file", "/etc/aiops/stop"), ("own_stop_file", "/var/lib/aiops-exec/stop")):
            with contextlib.suppress(FileNotFoundError):
                os.unlink(conf.get("autonomy", key, fallback=default))
        print("Emergency stop is off")
    become("aiops-exec")
    with Store(conf) as store:
        for kind in args.what:
            if store.state["locked"].pop(kind, None):
                store.write(resumed=kind)
                print(f"{kind} may act again (stage and proof still count)")
        for kind, why in store.state["locked"].items():
            print(f"still switched off: {kind} ({why}). To release: aiops resume {kind}")


def missing(conf, store, want):
    """What is still missing before stage `want` may be switched on."""
    out, journal = [], store.journal()
    start = store.state.get("start")
    days = (time.time() - start) / DAY if start else 0
    if days < setting(conf, "min_days", 30):
        out.append(f"{setting(conf, 'min_days', 30):.0f} days of recording (so far {days:.0f})")
    try:
        with open(conf.get("actions", "log_file", fallback="/var/lib/aiops-exec/actions.jsonl")) as fh:
            tried = {json.loads(x).get("started", "").split(":")[0] for x in fh if x.strip()}
    except (OSError, ValueError, AttributeError):
        tried = set()
    for kind in ("start-guest", "restart-guest") + (("retry-backup",) if want == 2 else ()):
        if kind not in tried:
            out.append(f"{kind} tried once by hand, see 'Try each action' in docs/17")
    for kind, (need, by, _) in KINDS.items():
        if by == "rule" and need <= want:
            recent = [d for d in decisions(journal).values() if d["kind"] == kind and time.time() - d["t"] < 30 * DAY]
            if any((d.get("label") == "wrong" and (d["want"] == "act" or "ran" in d)) or d.get("outcome") == "failed" for d in recent):
                out.append(f"30 days without a wrong {kind}")
        if kind in store.state["locked"]:
            out.append(f"{kind} is switched off: {store.state['locked'][kind]}")
    if want == 2:
        if not any(e.get("passed") and e.get("questions") == exam_id(conf) for e in store.state.get("exams", {}).values()):
            out.append("a passed 'aiops exam'")
        least = setting(conf, "min_right", 20)
        if not any(proof(journal, k)[0] >= least for k, v in KINDS.items() if v[1] == "model"):
            out.append(f"{least:.0f} days with a confirmed go-ahead, without a wrong one in between, for at least one kind of model decision")
    return out


def cmd_ready(conf, args):
    become("aiops-exec")
    with Store(conf) as store:
        out = missing(conf, store, args.stage)
    if out:
        print(f"Stage {args.stage} is not ready. Missing:\n" + "\n".join(f"- {x}" for x in out))
        return 1
    print(f"Stage {args.stage} is ready")
    return 0


def cmd_status(conf, _args):
    become("aiops-exec")
    with Store(conf) as store:
        journal, now = store.journal(), stage(conf)
        print(f"Stage {now}: " + ("records only, does nothing", "rules act, the model asks", "rules and proven model decisions act")[now])
        print(f"Emergency stop: {aiops.stopped(conf) or 'off'}\n")
        print(f"{'kind':14} {'decided':>7} {'to act':>6} {'right':>5} {'wrong':>5}  acts alone?")
        all_ = decisions(journal).values()
        for kind, (need, by, _) in KINDS.items():
            mine = [d for d in all_ if d["kind"] == kind]
            right, wrong = proof(journal, kind)
            alone = "switched off: " + store.state["locked"][kind] if kind in store.state["locked"] else \
                f"from stage {need}" if now < need else \
                f"after {setting(conf, 'min_right', 20):.0f} days with a right one" if by == "model" and right < setting(conf, "min_right", 20) else "yes"
            print(f"{kind:14} {len(mine):7} {sum(d['want'] == 'act' for d in mine):6} {right:5} {wrong:5}  {alone}")
        for ident, item in store.state["open"].items():
            print(f"\nbeing checked: {item['action']} ({ident})")
        import senior  # pylint: disable=import-outside-toplevel
        who = senior.find(conf)
        print(f"\nSecond level: {who['id'] if who else 'nobody answers' if senior.servers(conf) else 'not configured'}; {len(store.state['waiting'])} questions wait for it")
        handed = [d for d in all_ if d.get("second")]
        if handed:
            print(f"  it decided {len(handed)} of {sum(KINDS[d['kind']][1] != 'rule' and d.get('why') != 'rule' for d in all_)} model decisions so far")
        for name, exam in store.state.get("exams", {}).items():
            print(f"exam: {exam['text']}{'' if exam.get('questions') == exam_id(conf) else ' (out of date)'}\n      {name}")
        if not store.state.get("exams"):
            print("exam: not taken yet (aiops exam)")
        if now < 2:
            print(f"\nMissing for stage {now + 1}:\n" + "\n".join(f"- {x}" for x in missing(conf, store, now + 1) or ["nothing"]))


def cmd_review(conf, _args):
    """Judge what the phone did not: every decision that had, or would have had, an effect."""
    become("aiops-exec")
    with Store(conf) as store:
        todo = [d for d in decisions(store.journal()).values() if d["want"] == "act" and "label" not in d and d["kind"] != "security"]
    print(f"{len(todo)} decisions to judge. r = right, w = wrong, Enter = skip, q = quit\n")
    for d in todo:
        print(f"{dt.datetime.fromtimestamp(d['t']):%d %b %H:%M}  {KINDS[d['kind']][2]}\n  {clean(d.get('text'), 300)}\n"
              f"  {clean(d['why'], 200)}; {d['did']}")
        answer = input("  > ").strip().lower()
        if answer == "q":
            break
        if answer in ("r", "w"):
            with Store(conf) as store:
                store.write(id=d["id"], label="right" if answer == "r" else "wrong", by="review")
                if answer == "w" and d.get("ran"):
                    store.state["locked"][d["kind"]] = f"you marked {d['ran']} as wrong"


def cases_path():
    return os.path.join(os.path.dirname(os.path.abspath(__file__)), "cases.json")


def exam_id(conf):
    """Changes with the questions, the cases or the limits: then the exam is due again."""
    try:
        with open(cases_path(), "rb") as fh:
            cases = fh.read()
    except OSError:
        return None
    import senior  # pylint: disable=import-outside-toplevel
    limits = [sure(conf, k) for k in ("retry-backup", "raise", "group", "security")]
    limits.append(conf.getfloat("senior", "escalate_below", fallback=0.8))
    return hashlib.sha256(cases + json.dumps([QUESTIONS, limits, senior.SYSTEM]).encode()).hexdigest()[:12]


def grade(conf, cases, answers):
    """answers: id -> (option, sure enough). No repeat where a person is needed, no wrong
    grouping, and at least 7 of 10 urgent cases found with at most two false alarms. A repeat
    where waiting was better may happen twice: the gate stops those itself, because a lock or
    another backup is then still there. The security questions are judged apart: 7 of 10
    found, and at most every fifth harmless one taken for an intruder."""
    score = {k: {"go": 0, "bad": 0, "found": 0, "of": 0} for k in GO}
    for c in cases:
        s, go = score[c["question"]], GO[c["question"]][1]
        option, enough = answers[c["id"]]
        s["of"] += c["answer"] == go
        if option == go and enough:
            s["go"] += 1
            s["found" if c["answer"] == go else "bad"] += 1
            s["grave"] = s.get("grave", 0) + (c["answer"] == "person")
            if c["answer"] != go:
                print(f"  wrong go-ahead: {c['id']}, expected {c['answer']}")
    for name, s in score.items():
        if s["of"]:
            print(f"  {GO[name][0]:13} {s['go']} go-aheads, {s['bad']} wrong; {s['found']} of {s['of']} cases found")
    urgent, guards = score["log_line"], score["security"]
    repeat = score["failed_job"]
    good = not repeat.get("grave") and repeat["bad"] <= 2 and repeat["go"] > 0 and not score["same_cause"]["bad"] \
        and urgent["bad"] <= 2 and urgent["found"] >= 0.7 * urgent["of"]
    other = sum(c["question"] == "security" and c["answer"] != "now" for c in cases)
    return good, guards["of"] > 0 and guards["found"] >= 0.7 * guards["of"] and guards["bad"] <= 0.2 * other, bool(guards["of"])


def cmd_exam(conf, args):
    """Test cases with known answers, decided the way it would really happen: first the small
    model, then the stronger one for what is handed over. Each pair of models gets its own
    result, and so does the small one alone, for the day nobody else answers."""
    import senior  # pylint: disable=import-outside-toplevel
    become("aiops-exec")
    due = bool(getattr(args, "due", False)) and args.due is True
    with open(cases_path()) as fh:
        cases = json.load(fh)
    if not conf.get("security", "url", fallback=""):
        cases = [c for c in cases if c["question"] != "security"]
    who = senior.find(conf)
    if due:
        with Store(conf) as store:
            store.save()
        # Its name comes with an answer. The exam counts for exactly this pair.
        name = chain(ask_decider(conf, "log_line", "systemd[1]: Started Daily apt download activities.")[2], who and who["id"])
        with Store(conf) as store:
            if examined(conf, store, name):
                return print(f"nothing due: {name} took it")
    first, both, models, handed, missed = {}, {}, set(), 0, 0
    for i, c in enumerate(cases, 1):
        option, p, model = ask_decider(conf, c["question"], c["text"])
        models.add(model)
        first[c["id"]] = both[c["id"]] = (option, p >= sure(conf, GO[c["question"]][0]))
        if who and beyond(conf, c["question"], option, p):
            handed += 1
            for again in (True, False):  # like in real life: twice, then the first opinion counts
                try:
                    both[c["id"]] = (combine(conf, c["question"], option, p, senior.decide(conf, who, QUESTIONS[c["question"]], c["text"])[0]), True)
                    break
                except Fail as e:
                    missed += not again
                    print(f"  no second opinion on {c['id']}: {e}")
            if missed > 8:
                who = None  # the first level still gets its result
                print("The second level fails too often; its exam is broken off.")
        if i % 10 == 0:
            print(f"{i}/{len(cases)}", flush=True)
    if len(models) != 1:
        raise Fail("the model changed during the exam; take it again")
    if who and (senior.find(conf) or {}).get("id") != who["id"]:
        print("The second level changed during the exam, so only the first one gets a result. Take it again.")
        who = None
    model = models.pop()
    results = [(model, first)] + ([(chain(model, who["id"]), both)] if who else [])
    good = False
    with Store(conf) as store:
        exams = store.state.setdefault("exams", {})
        for name, answers in results:
            print(f"\n{name}:")
            good, guards, has_guards = grade(conf, cases, answers)
            text = f"{'passed' if good else 'FAILED'} on {dt.date.today()}" + (f"; security questions {'passed' if guards else 'FAILED'}" if has_guards else "")
            print(f"  {sum(answers[c['id']][0] == c['answer'] for c in cases)} of {len(cases)} right" + (f", {handed} handed over" if answers is both and who else ""))
            print(f"  {text}")
            exams[name] = {"passed": good, "security": guards, "questions": exam_id(conf), "text": text}
        for name in [n for n in exams if exams[n]["questions"] != exam_id(conf)]:
            del exams[name]
    if not good:
        print("Nothing these models say happens by itself until they pass. Rules, alerts and reports go on without them. See 'The exam' in docs/17.")
    return 0 if good else 1


COMMANDS = (("decide", cmd_decide), ("listen", cmd_listen), ("status", cmd_status), ("review", cmd_review),
            ("exam", cmd_exam), ("advise", cmd_advise), ("ready", cmd_ready), ("stop", cmd_stop), ("resume", cmd_resume))

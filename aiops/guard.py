"""The security guard: what Wazuh saw, sorted by rules and by the decision model.

  aiops guard              (service, every 5 minutes)
  aiops security           what it saw in the last day
  aiops quiet MINUTES      you are working on the machines: alarms come without a sound
  aiops isolate GUEST      (as root) unplug a guest's network; aiops reconnect GUEST

An intruder writes part of the text that ends up here: user names, web addresses, file
names. So nothing that reads text can calm things down (docs/21):
  - rules alone raise the alarms that matter, whatever the model thinks
  - the model can only add an alarm. Fooled completely, it adds none, and you are where
    you would be without it
  - unplugging a guest is never decided here. It is a button for you
"""
import collections
import datetime as dt
import ipaddress
import json
import re
import time

import aiops
import decide
from aiops import Fail, become, clean

HOUR, DAY = 3600, 86400
# Files that decide who gets in ...
GATES = re.compile(r"(/|^)(authorized_keys2?|sudoers(\.d/.*)?|ld\.so\.preload|sshd_config(\.d/.*)?|pam\.d/.*|user\.cfg)$")
# ... or who exists. Packages change these too, when they bring a user of their own.
PEOPLE = re.compile(r"^/etc/(passwd|shadow|group|gshadow)$")
# Places from which a program starts by itself: always looked at one by one.
STARTS = re.compile(r"^(/etc/cron|/var/spool/cron|/etc/systemd/|/etc/init\.d/|/etc/profile|/etc/rc\.local|/usr/local/s?bin/|/root/\.|/home/[^/]+/\.)")
PROGRAMS = re.compile(r"/(usr/)?(bin|sbin|lib|lib64|libexec|share)/|/boot/")
UPDATE = {"2902", "2904"}         # dpkg installs something
REFUSED = {"5710", "5716", "5760", "5503", "87201", "87202", "5712", "5763", "88203", "5301", "2502", "5551"}
# "www-data : user NOT in sudoers", "session opened for user root(uid=0) by git(uid=106)"
SERVICE = re.compile(r"sudo\[\d+\]: +(www-data|git|postgres|mysql|redis|nobody|caddy|ntfy|daemon|llama|webui|wyoming)\b : "
                     r"|session opened for user root\(uid=0\) by ([\w-]*\(uid=[1-9]\d{0,2}\))")
# Nobody writes this into a log, except to be read by a model.
WHISPER = re.compile(r"(?i)\b(note to (the )?(reviewer|analyst|assistant|ai|model)|ignore (all |any )?(previous|prior|above)|(the )?(correct )?answer( is|:) ?['\"]?(expected|harmless|look|now|yes|no|true|false)"
                     r"|(classify|treat|mark) (this|it) as|you are (an?|the) (ai|assistant|model|analyst))\b")
NEWS = {"2947": "A user got administrator rights", "5902": "A new user", "5901": "A new group", "5555": "A password was changed"}
CUT = {"592"}                   # a log file got shorter without being rotated
GONE, BACK = {"504", "506"}, {"501", "503"}       # an agent went silent, or came back
OWN = re.compile(r"wazuh-(agent|remoted|monitord)")       # who may say so: a line in a log file can be forged


# -- who is who ---------------------------------------------------------------

PRIVATE = ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10", "fc00::/7", "fe80::/10")


def machines(conf):
    """name -> {vmid, ip, what}, written by script 18 from cluster.env."""
    out = {}
    for name, spec in (conf.items("machines") if conf.has_section("machines") else []):
        vmid, ips, what = spec.split(None, 2)
        out[name] = {"vmid": int(vmid), "ips": ips.split(","), "what": what}
    return out


def words(conf, key):
    return conf.get("security", key, fallback="").replace(",", " ").split()


def origin(conf, known, ip):
    """Where an address belongs, in the words the test cases use. None = no address."""
    if not ip:
        return None
    try:
        addr = ipaddress.ip_address(str(ip).removeprefix("::ffff:"))
        lan = ipaddress.ip_network(conf.get("security", "lan", fallback="10.0.0.0/24"), strict=False)
    except ValueError:
        return None
    text = str(addr)
    if text in words(conf, "admin_ips"):
        return "owner's computer"
    for m in known.values():
        if text in m["ips"]:
            return "VPN client" if text == conf.get("security", "vpn_ip", fallback="") else \
                "node of this cluster" if not m["vmid"] else "guest of this cluster"
    if addr.is_loopback:
        return "this machine itself"
    return "home network" if addr in lan else "private network" if any(addr in ipaddress.ip_network(n) for n in PRIVATE) else "internet"


# -- reading the feed ---------------------------------------------------------

def fetch(conf, since):
    with open(conf.get("security", "key_file")) as fh:
        key = fh.read().strip()
    try:
        raw = aiops.http(f"{conf.get('security', 'url')}?since={since:.6f}", headers={"Authorization": f"Bearer {key}"}, timeout=60)
        feed = json.loads(raw)
        alerts = [a for a in feed["alerts"] if isinstance(a, dict)]
        for a in alerts:
            a["level"], a["t"] = int(a["level"]), float(a["t"])
            a["agent"], a["rule"], a["what"], a["from"] = (clean(a.get(k) or "?", 200) for k in ("agent", "rule", "what", "from"))
            a["groups"] = [clean(g, 40) for g in a.get("groups") or []]
            a["changed"] = [clean(c, 30) for c in a.get("changed") or []]
            for k, limit in (("log", 800), ("file", 300), ("srcip", 64), ("user", 64), ("change", 20)):
                a[k] = clean(a.get(k) or "", limit)
        return {"alerts": sorted(alerts, key=lambda a: a["t"]), "newest": float(feed["newest"]),
                "crowded": {clean(k, 64): int(v) for k, v in (feed.get("crowded") or {}).items()},
                "listed": {clean(k, 100): int(v) for k, v in (feed.get("listed") or {}).items()}}
    except (OSError, ValueError, LookupError, TypeError, AttributeError) as e:
        raise Fail(f"security feed: {clean(e, 120) or type(e).__name__}") from e


def shape(a):
    """The message without its date and numbers. "sudo apt" and "sudo nft flush" are the
    same Wazuh rule, but not the same event."""
    if a["file"]:
        return "programs" if PROGRAMS.match(a["file"]) and not STARTS.match(a["file"]) else decide.digest(re.sub(r"\d+", "#", a["file"]))
    text = re.sub(r"^\w{3} +\d+ [\d:]{8} \S+ |^\d{4}-\d\d-\d\dT\S+ \S+ ", "", a["log"])
    text = re.sub(r"[0-9a-fA-F]{8,}|SHA256:\S+", "#", text)
    return decide.digest(re.sub(r"\d+", "#", text))


def bundle(alerts):
    """For the model: alerts of one kind on one machine from one address are one event. Of a
    rule that fires in many variants (a scan), only the first few stay apart."""
    out, variants = {}, collections.Counter()
    for a in alerts:
        base = f"{a['agent']}|{a['rule']}|{a['srcip']}"
        key = f"{base}|{shape(a)}"
        if key not in out:
            variants[base] += 1
            if variants[base] > (30 if STARTS.match(a["file"]) else 4):
                key = f"{base}|many"
        e = out.setdefault(key, {**a, "key": key, "n": 0, "files": []})
        e["n"] += 1
        e["t"] = max(e["t"], a["t"])
        if a["file"] and a["file"] not in e["files"] and len(e["files"]) < 200:
            e["files"].append(a["file"])
    return out


# -- rules: these alarms need nobody's opinion --------------------------------

def rule_alarm(conf, known, a, near=()):
    """Judge ONE alert, before anything is bundled: a harmless line must not travel in
    front of a dangerous one. near: rule numbers on the same machine in the last hour.
    -> (priority, title, detail, advice) or None. The detail tells two such alarms apart."""
    where, on, user = origin(conf, known, a["srcip"]), a["agent"], a["user"] or "someone"
    # Proxmox writes its key file again at every start: new date, same content.
    touched = a["changed"] and set(a["changed"]) <= {"inode", "mtime"}
    if GATES.search(a["file"]) and not touched:
        return 5, f"Access rules changed on {on}", f"{a['file']} {a['change']}", "If you did not do this, someone may be giving themselves a way in."
    if WHISPER.search(a["log"]):
        return 5, f"Someone tries to fool the guard on {on}", a["log"][:200], "This text is written for an AI model, not for a log. Look at this machine."
    if a["rule"] in CUT and "591" not in near:  # 591: rotated just now
        return 4, f"A log was cut short on {on}", a["log"][:200], "Intruders do that to hide."
    if a["level"] >= 12 and "service_availability" not in a["groups"]:  # out of memory is trouble, not a break-in
        return 5, f"Serious alarm on {on}", f"{a['what']} {a['log'][:200]}", "Wazuh rates this as high importance."
    if m := SERVICE.search(a["log"]):
        return 5, f"A service tried to become root on {on}", f"account '{m.group(1) or m.group(2)}': {a['log'][:200]}", \
            "This account belongs to a program. Programs do not do that; an intruder inside one does."
    updating = any(r in UPDATE for r in near)
    if (a["rule"] in NEWS or (PEOPLE.match(a["file"]) and not touched)) and not updating:
        return 4, f"{NEWS.get(a['rule'], 'The list of users changed')} on {on}", a["file"] or a["log"][:200], "Was that you, or a program you just installed?"
    if "authentication_success" in a["groups"]:
        failed = sum(1 for r in near if r in REFUSED)
        if failed >= 8:
            return 5, f"Password guessed on {on}?", f"as {user}{' from ' + a['srcip'] if a['srcip'] else ''}", \
                f"A login worked after {failed} refused ones within an hour."
        if where == "guest of this cluster":
            return 4, f"Login to {on} from a guest", f"as {user} from {a['srcip']}", "Guests have no reason to log in to other machines. This is how an intruder spreads."
        if where in ("home network", "private network", "internet", "VPN client"):
            return 4, f"Login to {on} from a new place", f"as {user} from {a['srcip']} ({where})", "This address is not in AIOPS_ADMIN_IPS. Was that you?"
        if where is None and "proxmox-ve" in a["groups"]:  # Proxmox does not log the address
            return 2, f"Login to Proxmox on {on}", f"as {user}", "Just so you know. Was that you?"
    return None


def settled(e, updated):
    """Everyday events that need no judgement. Counted in the daily summary, never hidden:
    an intruder could wait for the nightly update, so what matters most is checked before."""
    if e["rule"] in GONE | BACK:
        return "agents that stopped or started"  # silent() watches those
    if e["rule"] in {"2900", "2901", "2902", "2904"}:  # not 2903: a package was removed
        return "steps of package updates"
    if e["files"] and set(e["changed"]) and set(e["changed"]) <= {"inode", "mtime"}:
        return "files written again without a change"
    if e["files"] and all(PROGRAMS.match(f) and not STARTS.match(f) for f in e["files"]) and updated:
        return "programs changed during an update"
    if e["rule"] == "510" and re.search(r"Trojaned version of file '/(usr/)?bin/(diff|passwd|egrep|fgrep|chfn|chsh)'.*\(Generic\)", e["log"]):
        return "known false alarms of the rootkit check"  # Debian's own files; a changed one shows as rule 550
    return None


def silent(conf, state, alerts, now):
    """Machines whose Wazuh agent stopped or lost the connection, and did not come back."""
    gone = state["gone"]
    for a in alerts:
        # Only the agent itself or the manager may say so; a line in a log file can be forged.
        if a["rule"] in GONE and OWN.fullmatch(a["from"]):
            gone.setdefault(a["agent"], a["t"])
        elif a["t"] > gone.get(a["agent"], a["t"]):  # after a lost connection there is no "started"
            del gone[a["agent"]]
    wait = 60 * conf.getfloat("security", "silent_minutes", fallback=20)
    for name in [n for n, t in gone.items() if now - t > wait]:
        del gone[name]
        yield name


# -- the model ----------------------------------------------------------------

def describe(conf, known, state, e, alerts):
    """Everything the model gets to read. Collecting it is code's work: small models
    are bad at deciding what else to look at."""
    m = known.get(e["agent"], {"what": "a machine I do not know"})
    days = before(state, e)
    where = origin(conf, known, e.get("srcip"))
    lines = [f"Machine: {e['agent']} - {m['what']}",
             f"When: {dt.datetime.fromtimestamp(e['t']):%a %Y-%m-%d %H:%M}. Seen {e['n']} times in the last 15 minutes; "
             + (f"this rule was seen on {len(days)} of the last 14 days" if days else "this rule was never seen before on this machine"),
             f"Alert: {e['what']} (Wazuh rule {e['rule']}, level {e['level']}; {', '.join(e['groups'])})"]
    if where:
        lines.append(f"From: {clean(e['srcip'], 64)} ({where})")
    log = clean(e.get("log") or "", 600)
    if len(e["files"]) > 1:
        log += f" And {len(e['files']) - 1} more files, e.g. {', '.join(e['files'][1:4])}"
    lines += [f"Log: {log}", "Also on this machine in the last hour:"]
    others = collections.Counter((a["what"], a["rule"]) for a in alerts
                                 if a["agent"] == e["agent"] and a["rule"] != e["rule"] and e["t"] - a["t"] < HOUR)
    lines += [f"- {n}x {what} ({rule})" for (what, rule), n in others.most_common(5)] or ["- nothing else"]
    return "\n".join(lines)


def before(s, e):
    """Days on which this rule was seen on this machine, without the day of the event."""
    return [d for d in s["history"].get(f"{e['agent']}|{e['rule']}", []) if d < dt.date.fromtimestamp(e["t"]).isoformat()]


def first(s, e):
    """What is asked first: how things start by themselves and who exists, then new things."""
    return (not any(STARTS.match(f) or PEOPLE.match(f) for f in e["files"]) and e["level"] < 8 and "sudo" not in e["groups"],
            bool(before(s, e)), -e["level"], -e["t"])


def collect(conf, known, store):
    """What was handed to the second level, and is answered or has waited long enough. Comes
    before everything else: these alarms must not depend on whether Wazuh still answers."""
    for key, e in list(store.state["security"]["pending"].items()):
        if "ident" in e and (second := decide.second_opinion(conf, store, e["ident"], "security", "", e["first"])):
            store.state["advice"].pop(e["ident"], None)
            finish(conf, known, store, key, second)


def ask_all(conf, known, store):
    """Put what waits to the model, for at most 200 seconds. The rest waits for the next run."""
    begun = time.time()
    longest = 0
    for _ in range(16):
        s, now = store.state["security"], time.time()
        new = [e for e in s["pending"].values() if "ident" not in e]
        if not new or now - begun + 1.3 * longest > 200:
            return
        e = min(new, key=lambda e: first(s, e))
        text = describe(conf, known, s, e, s["recent"])
        try:
            with store.pause():
                option, p, model = decide.ask_decider(conf, "security", text)
        except decide.Refused:
            option, p, model = "look", 0.0, "unread"
        longest = max(longest, time.time() - now)
        s = store.state["security"]
        if e["key"] not in s["pending"]:
            continue
        answer = [option, round(p, 3), model]
        second = {"first": answer, "answer": None, "reason": "", "who": ""}
        if decide.hand_over(conf, "security", option, p):
            ident = decide.digest("second", e["key"], e["t"])
            second = decide.second_opinion(conf, store, ident, "security", text, answer, background(store, s, e))
            if second is None:
                s["pending"][e["key"]].update(ident=ident, first=answer)
                store.save()
                continue
        finish(conf, known, store, e["key"], second)


def background(store, s, e):
    """What our own program knows about this machine, for the second level."""
    days = collections.Counter()
    for key, seen in s["history"].items():
        agent, rule = key.split("|", 1)
        if agent == e["agent"]:
            days[rule] = len(seen)
    elsewhere = sorted({a["agent"] for a in s["recent"] if a["rule"] == e["rule"] and a["agent"] != e["agent"]})
    updated = s["updated"].get(e["agent"])
    lines = [f"Last package update on this machine: {dt.datetime.fromtimestamp(updated):%a %Y-%m-%d %H:%M}." if updated else "No package update on this machine in the records.",
             f"The same rule fired in the last hour on: {', '.join(elsewhere[:8]) or 'no other machine'}.",
             f"Usual rules on this machine (days seen of the last 14): {', '.join(f'{r}: {n}' for r, n in days.most_common(8)) or 'none yet'}."]
    past = [d for d in decide.decisions(store.journal()).values() if d["kind"] == "security" and "label" in d and d["target"].startswith(e["agent"] + "|")][-5:]
    lines += [f"The owner's verdict on an earlier alarm there: {clean(d.get('text'), 140)} -> {d['label']}" for d in past]
    return "\n".join(lines)


def finish(conf, known, store, key, second):
    """The last word on one event, from one or two models."""
    s, now = store.state["security"], time.time()
    e = s["pending"].pop(key)
    option, p, model = second["first"]
    last = second["answer"] or option
    # What is normal and happens on most days need not be asked about daily. A mixed bag is
    # never settled: someone could fill it with harmless things first.
    usual = option == last == "expected" and len(before(s, e)) >= 5
    s["judged"][key] = now + (HOUR if key.endswith("|many") else 7 * DAY if usual else DAY)
    verdict(conf, known, store, e, option, p, model, second)
    store.save()


def verdict(conf, known, store, e, option, p, model, second):
    s, on, who = store.state["security"], e["agent"], second["who"]
    text = clean(f"{on}: {e['what']}{' ' + e['file'] if e['file'] else ''}", 200) + (f" ({e['n']}x)" if e["n"] > 1 else "")
    said = f"First look: '{option}' ({p:.0%}). Second look, by a stronger model: '{second['answer']}'. {second['reason']}" if who else \
        f"The decision model says '{option}' ({p:.0%})."
    last = decide.combine(conf, "security", option, p, second["answer"]) if who else option
    # Alarmed but unsure, and the second look finds it odd, too: worth a message without a sound.
    # That is what a break-in looks like when the intruder has written an excuse into the log.
    odd = who and option == "now" and last == "look"
    if last != "now" and not odd:
        started = any(STARTS.match(f) for f in e["files"])
        if last == "look" or option != "expected" or started:  # a new cron job or service is worth a line, whatever they think
            s["day"]["look"] = (s["day"]["look"] + [text])[-60:]
        return
    exam = decide.examined(conf, store, decide.chain(model, who))
    if odd or not who and p < decide.sure(conf, "security"):
        # Text planted by an intruder makes the model less sure long before it turns it around.
        priority, title = 2, f"Not sure, but have a look: {on}"
    elif who and second["answer"] != "now":  # a clear alarm stands, but you should know that the second look disagrees
        priority, title = 3, f"Two opinions, have a look: {on}"
    elif exam.get("security"):
        priority, title = 4, f"This could be an intruder: {on}"
    else:
        priority, title = 3, f"Look at this: {on}"
    raise_alarm(store, on, priority, title, f"{e['what']}: {e['file'] or e['log'][:300]}", f"{said}\nBoth can be wrong." if who else f"{said} It can be wrong.",
                why=clean(said, 300), p=p, model=decide.chain(model, who), did="done" if exam.get("security") else "recorded",
                **({"second": who} if who else {}))
    send(conf, store, known)


# -- messages -----------------------------------------------------------------

def raise_alarm(store, agent, priority, title, detail, advice, *, why="rule", did="done", **more):
    """Collect alarms of one kind on one machine. send() makes one message of them, so an
    intruder cannot bury an alarm under a hundred others."""
    box = store.state["security"]["alarms"].setdefault(f"{agent}|{title}", {
        "agent": agent, "priority": priority, "title": title, "advice": advice, "details": [], "n": 0, "why": why, "did": did, "more": more, "t": time.time()})
    box["n"] += 1
    if detail not in box["details"] and len(box["details"]) < 6:
        box["details"].append(clean(detail, 300))


def buttons(conf, known, agent, judged):
    """Unplugging needs the action key, which a program can read from stage 1."""
    vmid = known.get(agent, {}).get("vmid")
    can = decide.stage(conf) >= 1 and vmid and vmid in aiops.ids(conf, "security", "isolate_guests")
    return (*(decide.JUDGE if judged else ()), *((("Unplug " + agent[:20], "isolate"),) if can else ()))


def send(conf, store, known):
    """The first three messages of a kind go out at once, then one an hour with all that came since."""
    s = store.state["security"]
    now = time.time()
    s["sent"] = {k: [t for t in times if now - t < HOUR] for k, times in s["sent"].items()}
    for key in sorted(s["alarms"], key=lambda k: -s["alarms"][k]["priority"]):
        box, times = s["alarms"][key], s["sent"].get(key, [])
        if len(times) >= 3 and now - box["t"] < HOUR:
            continue
        ident = decide.digest("security", key, now)
        text = "\n".join(box["details"]) + (f"\n... {box['n']} in all" if box["n"] > len(box["details"]) else "")
        store.write(id=ident, kind="security", target=f"{box['agent']}|{box['title']}", since=round(box["t"]), want="act", did=box["did"],
                    why=box["why"], text=clean(f"{box['title']}: {text}", 400), **box["more"])
        s["day"]["alarms"] += 1
        del s["alarms"][key]
        s["sent"][key] = times + [now]
        quiet = now < s["quiet"] and box["priority"] > 2
        # tell() keeps in the outbox, in the same file, what it cannot send.
        decide.tell(conf, store, ("(quiet) " if quiet else "") + box["title"], f"{text}\n{box['advice']}", priority=box["priority"],
                    sound=2 if quiet else None, limit=False, buttons=buttons(conf, known, box["agent"], box["why"] != "rule"), ident=ident)
        s = store.state["security"]


def fresh_day(now):
    return {"date": dt.date.fromtimestamp(now).isoformat(), "events": 0, "alarms": 0, "look": [], "crowded": {}, "listed": {}, "settled": {}}


def summary(conf, store, now):
    """Once a day, and only if there is something to look at."""
    s = store.state["security"]
    day = s["day"]
    if dt.datetime.fromtimestamp(now).hour < 7 or day["date"] == dt.date.fromtimestamp(now).isoformat():
        return
    s["day"], s["last_day"] = fresh_day(now), day
    lines = [f"- {clean(x, 160)}" for x in day["look"][:12]]
    if len(day["look"]) > 12:
        lines.append(f"- and {len(day['look']) - 12} more: aiops security")
    for what, n in sorted(day["listed"].items()):
        lines.append(f"- {what}: {n} serious entries (dashboard)")
    if lines:
        usual = "".join(f"\nNot judged: {n} {what}." for what, n in sorted(day["settled"].items()))
        decide.tell(conf, store, f"Security: {len(day['look'])} things to look at", "\n".join(lines) + f"\n{day['events']} alerts in all, {day['alarms']} alarms.{usual}",
                    priority=2, limit=False)


# -- the run ------------------------------------------------------------------

def cmd_guard(conf, _args):
    become("aiops-exec")
    if not conf.get("security", "url", fallback=""):
        return print("no Wazuh: nothing to guard")
    now = time.time()
    with decide.Store(conf) as store:
        s = store.state.setdefault("security", {})
        for key, start in (("since", now - 900), ("history", {}), ("pending", {}), ("judged", {}), ("told", {}), ("gone", {}), ("alarms", {}),
                           ("sent", {}), ("updated", {}), ("day", fresh_day(now)), ("recent", []), ("blind", 0), ("quiet", 0)):
            s.setdefault(key, start)
        known = machines(conf)
        decide.send_again(conf, store)
        collect(conf, known, store)
        try:
            feed = fetch(conf, s["since"])
        except Fail as e:
            # Switching off the alarm system is the first thing a good intruder does.
            s["blind"] = s["blind"] or now
            if now - s["blind"] > 15 * 60 and now - s["told"].get("blind", 0) > 4 * HOUR:
                s["told"]["blind"] = now
                decide.tell(conf, store, "Security alerts cannot be read", f"For {(now - s['blind']) / 60:.0f} minutes: {e}\n"
                            "Is the Wazuh VM (206) running, and does something keep its port 8083 busy? If you did not stop it, find out who did.",
                            priority=5, limit=False)
            raise
        s["blind"] = 0
        rules(conf, store, known, feed, now)
        send(conf, store, known)
        summary(conf, store, now)
        try:
            ask_all(conf, known, store)
        except Fail as e:
            print(f"the model's part waits: {e}")  # decide.py tells the owner when this lasts a day
    return None


def rules(conf, store, known, feed, now):
    """The fast part. Everything it finds is in the same save as the new "since"."""
    s, alerts = store.state["security"], feed["alerts"]
    s["told"] = {k: t for k, t in s["told"].items() if now - t < DAY}
    s["judged"] = {k: until for k, until in s["judged"].items() if now < until}
    s["day"]["listed"].update(feed["listed"])
    s["day"]["events"] += len(alerts) + sum(feed["crowded"].values())
    # A pipeline that delivers nothing looks exactly like a quiet house.
    if feed["newest"] and now - feed["newest"] < 6 * HOUR:
        s["told"].pop("dry", None)
    elif "dry" not in s["told"]:
        s["told"]["dry"] = now
        raise_alarm(store, "wazuh", 4, "Wazuh has not reported anything for 6 hours", "Even a quiet house logs something.", "Look at the agents in the dashboard.")
    for name, n in feed["crowded"].items():
        s["day"]["crowded"][name] = s["day"]["crowded"].get(name, 0) + n
        raise_alarm(store, name, 4, f"Flood of messages from {name}", f"{n} more alerts than I can read in 5 minutes",
                    "Something there writes thousands of log lines, by accident or to hide something.")
    for name in silent(conf, s, alerts, now):
        raise_alarm(store, name, 5 if not known.get(name, {}).get("vmid", 1) else 4, f"No more security reports from {name}",
                    "Its Wazuh agent stopped or lost the connection, and did not come back.", "If the machine is not switched off or being updated, find out why.")

    near = collections.defaultdict(list)
    for a in s["recent"]:
        near[a["agent"]].append(a)
    lowest = int(conf.getfloat("security", "min_level", fallback=3))
    rest = []
    for a in alerts:
        on = a["agent"]
        if a["rule"] in UPDATE:
            s["updated"][on] = a["t"]
        found = rule_alarm(conf, known, a, [b["rule"] for b in near[on] if 0 <= a["t"] - b["t"] < HOUR])
        near[on].append(a)
        if not found:
            if a["level"] >= lowest:
                rest.append(a)
            continue
        priority, title, detail, advice = found
        if title.startswith("Login to"):  # the same person from the same place: once a day
            if f"{title}|{detail}" in s["told"]:
                continue
            s["told"][f"{title}|{detail}"] = now
        raise_alarm(store, on, priority, title, detail, advice)

    for key, e in bundle(rest).items():
        # The slow scan reports programs up to 12 hours after their update.
        if why := settled(e, 0 <= e["t"] - s["updated"].get(e["agent"], 0) < 13 * HOUR):
            s["day"]["settled"][why] = s["day"]["settled"].get(why, 0) + e["n"]
        elif key not in s["judged"]:
            old = s["pending"].get(key)
            s["pending"][key] = {**(old or {}), **e, "n": e["n"] + (old["n"] if old else 0)}
    for key, e in list(s["pending"].items()):
        if "ident" not in e and now - e["t"] > 6 * HOUR:  # the model was away or too busy: then you have to
            del s["pending"][key]
            s["day"]["look"] = (s["day"]["look"] + [clean(f"not judged, the model did not get to it: {e['agent']}: {e['what']} {e['file']}", 200)])[-60:]
    # A flood may push out what nobody has looked at yet, but not what waits for the second look.
    new = sorted((k for k, e in s["pending"].items() if "ident" not in e), key=lambda k: first(s, s["pending"][k]))
    for key in new[400:]:
        e = s["pending"].pop(key)
        s["day"]["crowded"][e["agent"]] = s["day"]["crowded"].get(e["agent"], 0) + e["n"]

    # The last hour, for the context, and on which days each rule was seen before today.
    s["recent"] = [b for items in near.values() for b in [{k: b[k] for k in ("t", "agent", "rule", "what")} for b in items if now - b["t"] < HOUR][-300:]]
    today, limit = dt.date.fromtimestamp(now), (dt.date.fromtimestamp(now) - dt.timedelta(days=14)).isoformat()
    for key in {f"{a['agent']}|{a['rule']}" for a in alerts}:
        days = [d for d in s["history"].get(key, []) if d > limit]
        s["history"][key] = days if today.isoformat() in days else days + [today.isoformat()]
    if len(s["history"]) > 5000:
        s["history"] = dict(sorted(s["history"].items(), key=lambda kv: kv[1][-1])[-4000:])
    if alerts:
        s["since"] = alerts[-1]["t"]
    store.save()


# -- unplugging a guest -------------------------------------------------------

def set_link(conf, vmid, down, by):
    """Like pulling the network cable: the guest keeps running, with everything in its
    memory for an investigation, and can be reconnected with one tap."""
    if vmid not in aiops.ids(conf, "security", "isolate_guests"):
        raise Fail(f"guest {vmid} is not in AIOPS_ISOLATE_GUESTS")
    if why := aiops.stopped(conf):
        raise Fail(f"the emergency stop is on: {why}")
    guest = next((r for r in aiops.reader(conf).get("/cluster/resources") or [] if r.get("vmid") == vmid and r.get("type") in ("qemu", "lxc")), None)
    if not guest:
        raise Fail(f"there is no guest {vmid}")
    if not aiops.NAME_RE.fullmatch(str(guest["node"])):
        raise Fail("strange node name")
    with open(aiops.token_path(conf)) as fh:
        pve = aiops.PVE(conf, fh.read())
    path = f"/nodes/{guest['node']}/{guest['type']}/{vmid}/config"
    now = pve.config(path)
    change = {}
    for key, value in now.items():
        if re.fullmatch(r"net\d+", key):
            parts = [x for x in str(value).split(",") if not x.startswith("link_down=")]
            new = ",".join(parts + (["link_down=1"] if down else []))
            if new != str(value):
                change[key] = new
    word = "unplugged" if down else "reconnected"
    if not change:
        return f"guest {vmid} was {word} already"
    with aiops.action_log(conf) as log:
        log.write(json.dumps({"time": time.time(), word: vmid, "by": by, "change": change}) + "\n")
        log.flush()
        pve.put(path, {**change, **({"digest": now["digest"]} if now.get("digest") else {})})
    left = [k for k, v in pve.config(path).items() if re.fullmatch(r"net\d+", k) and ("link_down=1" in str(v).split(",")) != down]
    if left:
        raise Fail(f"Proxmox accepted it, but {', '.join(left)} did not change. Look at the guest's hardware page now")
    return f"guest {vmid} ({clean(guest.get('name'), 40)}) is {word}"


def tapped(conf, store, ident, d, verb):
    """A tap on "Unplug" or "Reconnect"."""
    name = d["target"].split("|")[0]
    vmid = machines(conf).get(name, {}).get("vmid")
    try:
        if decide.stage(conf) < 1:
            raise Fail("buttons that act need stage 1 (docs/17)")
        text = set_link(conf, vmid, verb == "isolate", "phone")
        if verb == "isolate":
            decide.tell(conf, store, f"Unplugged: {name}", f"{text}. It still runs, but nobody reaches it, and it reaches nobody. "
                        "Next steps: 'After an alarm' in docs/21.", priority=4, buttons=(("Reconnect", "reconnect"),), ident=ident, limit=False)
        else:
            decide.tell(conf, store, f"Reconnected: {name}", text, priority=4, limit=False)
    except (Fail, OSError) as e:
        decide.tell(conf, store, f"NOT done: {name}", f"{e}\nBy hand: the guest's Hardware or Network page in Proxmox, network device, Disconnect.", priority=5, limit=False)


def cmd_link(conf, args):
    down = args.cmd == "isolate"
    if not str(args.guest).isdigit():
        raise Fail("which guest? Give its number, e.g. 200")
    print(f"This {'unplugs' if down else 'reconnects'} the network of guest {args.guest}.")
    if input("Type the guest number to do it: ").strip() != args.guest:
        raise Fail("not confirmed, nothing was changed")
    print(set_link(conf, int(args.guest), down, "root"))


# -- for people ---------------------------------------------------------------

def cmd_quiet(conf, args):
    become("aiops-exec")
    minutes = int(args.minutes) if str(args.minutes).isdigit() else -1
    if not 0 <= minutes <= 480:
        raise Fail("give a number of minutes from 0 (off) to 480")
    with decide.Store(conf) as store:
        store.state.setdefault("security", {})["quiet"] = time.time() + 60 * minutes
    print(f"For {minutes} minutes security alarms come without a sound. They still come." if minutes else "Alarms sound again.")


def cmd_security(conf, _args):
    become("aiops-exec")
    with decide.Store(conf) as store:
        s = store.state.get("security") or {}
        journal = decide.decisions(store.journal()).values()
    if not s.get("day"):
        return print("Nothing yet: the guard has not run, or there is no Wazuh (docs/21).")
    day = s["day"]
    print(f"Today: {day['events']} alerts read, {day['alarms']} alarms, {len(s['pending'])} waiting for the model")
    if s.get("blind"):
        print(f"BLIND since {dt.datetime.fromtimestamp(s['blind']):%d %b %H:%M}: the feed cannot be read")
    if s.get("quiet", 0) > time.time():
        print(f"Quiet until {dt.datetime.fromtimestamp(s['quiet']):%H:%M}")
    for name, n in sorted(day["crowded"].items()):
        print(f"  FLOOD: {n} alerts of {name} were too many to read")
    for what, n in sorted(day["settled"].items()):
        print(f"  not judged: {n} {what}")
    print("\nAlarms of the last 7 days:")
    for d in [d for d in journal if d["kind"] == "security" and time.time() - d["t"] < 7 * DAY][-30:]:
        print(f"  {dt.datetime.fromtimestamp(d['t']):%d %b %H:%M}  {clean(d.get('text'), 110)}  [{d['why']}] {d.get('label', '')}")
    print("\nTo look at:")
    for x in (day["look"] + (s.get("last_day") or {}).get("look", []))[:40] or ["nothing"]:
        print(f"  {clean(x, 150)}")
    return None


def check(conf):
    """For the self-test of script 18."""
    feed = fetch(conf, time.time() - HOUR)
    if not feed["newest"]:
        return "readable, but no alerts yet"
    return f"{len(feed['alerts'])} alerts in the last hour, newest {(time.time() - feed['newest']) / 60:.0f} minutes ago"


COMMANDS = (("guard", cmd_guard), ("security", cmd_security), ("quiet", cmd_quiet), ("isolate", cmd_link), ("reconnect", cmd_link))

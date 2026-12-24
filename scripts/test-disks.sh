#!/usr/bin/env bash
# Which of these old disks can be trusted? Reads the health data every disk keeps
# about itself, and starts the test built into the disk. NEVER writes to a disk, so
# it is safe on disks with data. Needs nothing from this repo: it also runs from a
# live USB stick (apt install smartmontools python3).
#
#   bash test-disks.sh           # table with a verdict; run it again after --long
#   bash test-disks.sh --long    # start the full surface test in all disks at once
#                                # (hours: 2-3 for 1 TB, 6-8 for 3 TB)
#
# A disk that is missing from the table is dead, or its cable or port is: try it
# with another cable on another port first.
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "run as root"; exit 1; }
[[ $# -eq 0 || ( $# -eq 1 && "$1" == --long ) ]] || { echo "usage: $0 [--long]"; exit 1; }
command -v smartctl >/dev/null || { echo "smartctl is missing: apt install smartmontools"; exit 1; }

# The disk that holds the running system is listed, but not proposed for Ceph.
SYSTEM="$(lsblk -nrspo NAME,TYPE "$(findmnt -no SOURCE /)" 2>/dev/null | awk '$2 == "disk" {print $1}' || true)"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
disks=()
while read -r name type; do
    if [[ "$type" == disk && "$name" != /dev/zram* ]]; then disks+=("$name"); fi
done < <(lsblk -dnpo NAME,TYPE)
[[ ${#disks[@]} -gt 0 ]] || { echo "no disks found"; exit 1; }

for d in "${disks[@]}"; do
    if [[ "${1:-}" == --long ]]; then
        # Does not restart a test that is already running.
        smartctl -t long "$d" >"$work/start" 2>&1 && echo "$d: test started" || echo "$d: not started ($(grep -iE 'progress|support|unable|fail' "$work/start" | head -1 || true))"
    fi
    smartctl -j -a "$d" > "$work/$(basename "$d").json" 2>/dev/null || true      # its exit code is a bit mask, not an error
done

python3 - "$work" "$SYSTEM" "$(lsblk -dno NAME,ROTA | awk '$2 == 1 {print $1}' | tr '\n' ' ')" <<'PY'
import glob, json, os, sys
work, system, rotating = sys.argv[1], sys.argv[2].split(), sys.argv[3].split()
rows, usable = [], []
for path in sorted(glob.glob(work + "/*.json")):
    dev = "/dev/" + os.path.basename(path)[:-5]
    try:
        d = json.load(open(path))
    except ValueError:
        d = {}
    tb = (d.get("user_capacity") or {}).get("bytes", d.get("nvme_total_capacity", 0)) / 1e12
    hours = (d.get("power_on_time") or {}).get("hours")
    bad, watch, test = [], [], "not run"
    attr = {a["id"]: a["raw"]["value"] for a in (d.get("ata_smart_attributes") or {}).get("table", [])}
    nvme = d.get("nvme_smart_health_information_log")
    if "smart_status" not in d and not attr and not nvme:
        rows.append((dev, tb, d.get("model_name", "?"), d.get("serial_number", "?"), hours, "-", "UNKNOWN", ["gives no health data (USB adapter, RAID card, or dying)"]))
        continue
    if (d.get("smart_status") or {}).get("passed") is False: bad.append("the disk itself reports that it is failing")
    # Some makers pack more numbers into the high bytes; the count is in the low ones.
    n = lambda i: attr.get(i, 0) & 0xFFFFFFFF
    if n(197): bad.append(f"{n(197)} unreadable sectors")
    if n(198): bad.append(f"{n(198)} sectors that could not be corrected")
    if n(5) >= 50: bad.append(f"{n(5)} replaced sectors")
    elif n(5): watch.append(f"{n(5)} replaced sectors: fine if the number does not grow")
    if n(199) > 10: watch.append(f"{n(199)} transfer errors: probably the cable, not the disk")
    if (hours or 0) > 50000: watch.append("very old")
    # Hard disks with TRIM are nearly always "SMR": very slow when Ceph rebuilds.
    smr = d.get("rotation_rate") and (d.get("trim") or {}).get("supported")
    if smr: watch.append("probably an SMR disk: avoid for Ceph")
    if nvme:
        test = "-"
        if nvme.get("critical_warning"): bad.append("critical warning")
        if nvme.get("media_errors"): bad.append(f"{nvme['media_errors']} media errors")
        used = nvme.get("percentage_used", 0)
        if used >= 80: watch.append("nearly worn out")
        test = f"{used}% worn"
    else:
        running = ((d.get("ata_smart_data") or {}).get("self_test") or {}).get("status", {})
        log = d.get("ata_smart_self_test_log") or {}
        done = [t for t in (log.get("extended") or log.get("standard") or {}).get("table", [])
                if "xtended" in t.get("type", {}).get("string", "") and "passed" in t.get("status", {})
                and t["status"].get("value", 0) >> 4 != 0xF                       # that one is still running
                and ((hours or 0) - t.get("lifetime_hours", 0)) % 65536 < 1000]   # not one from years ago
        if running.get("string", "").startswith("in progress"):
            test = f"{100 - running.get('remaining_percent', 0)}% done"
        elif done:                                       # newest first
            test = "passed" if done[0]["status"]["passed"] else "FAILED"
            if test == "FAILED": bad.append("full surface test failed")
    verdict = "BAD" if bad else "WATCH" if watch else "GOOD"
    if verdict != "BAD" and not nvme and test != "passed": verdict = "UNTESTED"
    rows.append((dev, tb, d.get("model_name", "?"), d.get("serial_number", "?"), hours, test, verdict, bad + watch))
    # smartctl gives no rotation rate for the oldest disks: ask the kernel then.
    hdd = d["rotation_rate"] if "rotation_rate" in d else os.path.basename(dev) in rotating
    if verdict in ("GOOD", "WATCH") and dev not in system and hdd and not smr: usable.append(tb)
print(f"\n{'disk':<14}{'TB':>5}  {'model':<26}{'serial':<22}{'hours':>7}  {'surface test':<13}verdict")
for dev, tb, model, serial, hours, test, verdict, why in rows:
    print(f"{dev:<14}{tb:>5.1f}  {model[:25]:<26}{serial[:21]:<22}{hours if hours is not None else '?':>7}  {test:<13}{verdict}{' (system disk)' if dev in system else ''}")
    for w in why: print(" " * 21 + "- " + w)
print()
if any(r[6] == "UNTESTED" for r in rows):
    print("UNTESTED: start the surface test with --long, wait, and run this again without it.")
if usable:
    print('Hard disks to use here, for OSD_DISKS_TB in cluster.env:  "' + " ".join(f"{round(t, 1):g}" for t in sorted(usable, reverse=True)) + '"')
PY

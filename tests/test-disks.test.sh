#!/usr/bin/env bash
# test-disks.sh: verdicts from made-up health data in smartctl's JSON form.
source /repo/tests/lib.sh
cat > /tmp/mk.py <<'P'
import json, sys
def disk(tb=1, hours=30000, a=None, test="passed", life=None, **kw):
    d = {"model_name": "M", "serial_number": "S", "user_capacity": {"bytes": int(tb * 1e12)}, "rotation_rate": 7200, "smart_status": {"passed": True},
         "power_on_time": {"hours": hours}, "trim": {"supported": False}, "ata_smart_data": {"self_test": {"status": {"value": 0, "string": "completed without error", "passed": True}}},
         "ata_smart_attributes": {"table": [{"id": i, "raw": {"value": v}} for i, v in {5: 0, 197: 0, 198: 0, 199: 0, **(a or {})}.items()]}}
    t = {"type": {"string": "Extended offline"}, "lifetime_hours": (hours if life is None else life) % 65536}
    if test == "passed": t["status"] = {"value": 0, "string": "Completed without error", "passed": True}
    if test == "failed": t["status"] = {"value": 0x72, "string": "Completed: read failure", "passed": False}
    if test == "running":   # smartctl really says passed: true here
        t["status"] = {"value": 0xF6, "string": "Self-test routine in progress", "remaining_percent": 60, "passed": True}
        d["ata_smart_data"]["self_test"]["status"] = {"value": 0xF6, "string": "in progress, 60% remaining", "remaining_percent": 60}
    if test: d["ata_smart_self_test_log"] = {"standard": {"table": [t]}}
    return {**d, **kw}
D = {"sda": disk(3), "sdb": disk(3, a={197: 8}), "sdc": disk(a={5: 4}), "sdd": disk(test=None), "sde": disk(test="running"),
     "sdf": disk(test="failed"), "sdg": disk(life=100), "sdh": disk(hours=70000), "sdi": disk(trim={"supported": True}), "sdj": disk(a={199: 900}),
     "sdk": disk(smart_status={"passed": False}), "sdm": disk(0.5, rotation_rate=None), "sdn": disk(0.24, rotation_rate=0), "nvme0n1": {"model_name": "N", "serial_number": "S", "nvme_total_capacity": 500 * 10**9,
     "smart_status": {"passed": True}, "nvme_smart_health_information_log": {"critical_warning": 0, "percentage_used": 12, "media_errors": 0}}}
del D["sdm"]["rotation_rate"]      # an old disk: smartctl leaves it out
for k, v in D.items(): json.dump(v, open(f"/tmp/{k}.j", "w"))
open("/tmp/sdl.j", "w").write("{}")
P
python3 /tmp/mk.py
printf '#!/bin/bash\necho "smartctl $*" >> $CALLS; f=/tmp/$(basename "${@: -1}").j; [[ $1 == -j ]] && cat $f; exit 4\n' > /tmp/stubs/smartctl
printf '#!/bin/bash\ncase "$*" in "-dnpo NAME,TYPE") for f in /tmp/*.j; do b=${f##*/}; echo "/dev/${b%%.j} disk"; done; echo "/dev/zram0 disk"; echo "/dev/sr0 rom" ;; -nrspo*) echo "/dev/nvme0n1 disk" ;; "-dno NAME,ROTA") printf "sda 1\\nsdm 1\\nsdn 0\\n" ;; esac\n' > /tmp/stubs/lsblk
printf '#!/bin/bash\necho /dev/mapper/pve-root\n' > /tmp/stubs/findmnt; chmod +x /tmp/stubs/*
v() { grep "^/dev/$1 " /tmp/check.out | grep -qE "$2"; }
run() { bash test-disks.sh > /tmp/check.out 2>&1; }

run; check "runs, although smartctl's exit code is not 0" test $? -eq 0
is() { if v "$2" "$3"; then pass "$1"; else flunk "$1: $(grep "^/dev/$2 " /tmp/check.out)"; fi; }
bash test-disks.sh > /tmp/check.out 2>&1
is "healthy and tested" sda ' passed +GOOD$'
is "unreadable sectors" sdb 'BAD$'
is "a few replaced sectors" sdc 'WATCH$'
is "never tested" sdd 'not run +UNTESTED$'
is "test running, although the log says passed" sde '40% done +UNTESTED$'
is "surface test failed" sdf 'FAILED +BAD$'
is "an old pass does not count" sdg 'not run +UNTESTED$'
is "a recent pass counts after the 16-bit hour counter wrapped" sdh 'passed +WATCH$'
is "SMR" sdi 'WATCH$'
is "cable errors are not the disk's fault" sdj 'WATCH$'
is "the disk says it is failing" sdk 'BAD$'
is "no health data" sdl 'UNKNOWN$'
is "the system disk is marked" nvme0n1 '12% worn +GOOD \(system disk\)$'
if grep -qF 'cluster.env:  "3 1 1 1 0.5"' /tmp/check.out; then pass "proposes only good hard disks, without SMR, with one that hides its speed"; else flunk "proposal: $(tail -1 /tmp/check.out)"; fi
refute "nothing was started" called 'smartctl -t'
refute "no command that can write" called '(^| )(dd|badblocks|wipefs|mkfs)[ .]'
bash test-disks.sh --long > /tmp/check.out 2>&1
check "--long starts the test in every disk" test "$(grep -c 'smartctl -t long' "$CALLS")" -eq 15
refute "other arguments are refused" bash test-disks.sh --wipe

echo "- what the disks mean for the plan"
cap() { bash -c "source ./lib.sh; OSD_DISKS_TB=($1); ceph_capacity"; }
check "ten TB per node" test "$(cap '"3 3 1 1 1 1" "3 3 1 1 1 1" "3 3 1 1 1 1"')" = "5.50 55"
check "one small disk less in one node" test "$(cap '"3 3 1 1 1 1" "3 3 1 1 1" "3 3 1 1 1 1"')" = "4.95 51"
check "one big disk less in one node" test "$(cap '"3 3 1 1 1 1" "3 1 1 1 1" "3 3 1 1 1 1"')" = "3.25 36"
check "a single disk per node can never be rebuilt" test "$(cap '"3" "3" "3"')" = "0.00 0"
finish

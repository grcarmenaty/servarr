#!/usr/bin/env bash
# Repo self-check: run before committing or building. Reads only.
#
#   bash scripts/validate-repo.sh          # everything below, in seconds
#   bash tests/run.sh                      # also EXECUTES the scripts on stubs
#
# Checks: shell syntax, shellcheck (if installed), compose files, template
# tokens, IP and ID collisions, and whether the guests still fit in memory
# (normally, and after losing any one node) and on disk.

set -uo pipefail
(( BASH_VERSINFO[0] >= 4 )) || { echo "This needs bash 4 or newer. On a Mac, run it on a node instead."; exit 1; }
cd "$(dirname "$0")/.." || exit 1
fail=0
bad() { echo -e "  \e[1;31mFAIL\e[0m $*"; fail=1; }
ok()  { echo -e "  \e[1;32mok\e[0m   $*"; }

echo "== shell"
files() { # on a node there is no git
    if git rev-parse --git-dir >/dev/null 2>&1; then git ls-files -co --exclude-standard; else find . -type f | sed 's|^\./||'; fi
}
mapfile -t sh < <(files | grep -E '\.sh$|/wg-add-peer$' | while read -r f; do [[ -f "$f" ]] && echo "$f"; done)
n=0; [[ ${#sh[@]} -gt 0 ]] || { bad "found no scripts to check"; n=1; }
for f in "${sh[@]}"; do bash -n "$f" || { bad "syntax: $f"; n=1; }; done
[[ $n -eq 0 ]] && ok "${#sh[@]} scripts parse"
if command -v shellcheck >/dev/null; then
    if shellcheck -x -S warning "${sh[@]}"; then ok "shellcheck"; else bad "shellcheck (above)"; fi
else echo "  --   shellcheck not installed, skipped"; fi

echo "== compose files"
python3 - <<'PY' || bad "compose files (above)"
import glob, re, sys
try:
    import yaml
except ImportError:
    sys.exit("  python3-yaml is missing: apt install python3-yaml")
class L(yaml.SafeLoader): pass
L.add_multi_constructor("!", lambda l, s, n: None)
err = 0
for f in sorted(glob.glob("**/docker-compose*.yml", recursive=True)):
    try: doc = yaml.load(open(f), Loader=L)
    except yaml.YAMLError as e: print(f"  {f}: {e}"); err = 1; continue
    ports = {}
    for name, svc in (doc.get("services") or {}).items():
        for p in (svc or {}).get("ports") or []:
            host = re.sub(r"^(\d+\.){3}\d+:", "", str(p)).split(":")[0] + ("/udp" if "/udp" in str(p) else "")
            if host in ports: print(f"  {f}: port {host} used by {ports[host]} and {name}"); err = 1
            ports[host] = name
if not err: print("  \033[1;32mok\033[0m   parse, no port used twice")
sys.exit(err)
PY

echo "== template tokens"
subs="$(grep -ohE '@[A-Z0-9_]+@' scripts/*.sh | sort -u)"; n=0
while read -r t; do
    grep -qxF "$t" <<<"$subs" || { bad "token $t is never filled in"; n=1; }
done < <(grep -rohE '@[A-Z0-9_]+@' scripts/core aiops 2>/dev/null | grep -vx '@TOKENS@' | sort -u)
[[ $n -eq 0 ]] && ok "every @TOKEN@ is filled in by a script"

echo "== cluster plan (cluster.env, and cluster.local.env if there is one)"
plan="$(mktemp -d)"; trap 'rm -rf "$plan"' EXIT
for profile in cpu gtx960 p40; do
    ( set -e
      for f in cluster.env cluster.local.env; do
          if [[ -f "scripts/$f" ]]; then sed "s/^AI_PROFILE=.*/AI_PROFILE=${profile}/" "scripts/$f" > "$plan/$f"; fi
      done
      # shellcheck source=/dev/null
      source "$plan/cluster.env"
      # shellcheck source=/dev/null
      if [[ -f "$plan/cluster.local.env" ]]; then source "$plan/cluster.local.env"; fi
      echo "nodes ${NODE_NAMES[*]}"; echo "osd ${OSD_MEMORY_TARGET:-4294967296}"
      g() { echo "guest $1 $2 $3 $4 ${GUEST_NODE[$1]:-NONE} $5"; }   # id name ip mem node disks
      for i in "${!CORE_LXC_NAMES[@]}"; do g "${CORE_LXC_IDS[$i]}" "${CORE_LXC_NAMES[$i]}" "${CORE_LXC_IPS[$i]}" "${CORE_LXC_MEM[$i]}" "$CORE_LXC_DISK_GB"; done
      for i in "${!CLOUD_APP_VMIDS[@]}"; do g "${CLOUD_APP_VMIDS[$i]}" "${CLOUD_APP_NAMES[$i]}" "${CLOUD_APP_IPS[$i]}" "$CLOUD_APP_MEMORY_MB" "$CLOUD_APP_ROOT_GB"; done
      g "$AIOPS_LXC_ID" aiops "$AIOPS_IP" "$AIOPS_MEM" 8
      g "$SERVARR_VMID" servarr "$SERVARR_IP" "$SERVARR_MEMORY_MB" $((SERVARR_ROOT_GB + SERVARR_DATA_GB))
      g "$HAOS_VMID" haos "$HAOS_IP" "$HAOS_MEMORY_MB" 32
      g "$CLOUDDATA_VMID" cloud-data "$CLOUDDATA_IP" "$CLOUDDATA_MEMORY_MB" $((CLOUDDATA_ROOT_GB + CLOUDDATA_DATA_GB))
      g "$PHOTOS_VMID" photos "$PHOTOS_IP" "$PHOTOS_MEMORY_MB" $((PHOTOS_ROOT_GB + PHOTOS_DATA_GB))
      g "$WAZUH_VMID" wazuh "$WAZUH_IP" "$WAZUH_MEMORY_MB" $((WAZUH_ROOT_GB + WAZUH_DATA_GB))
      g "$AI_VMID" ai "$AI_IP" "$AI_MEMORY_MB" $((AI_ROOT_GB + AI_DATA_GB))
      for i in "${!NODE_IPS[@]}"; do echo "ip ${NODE_NAMES[$i]} ${NODE_IPS[$i]}"; done
      out=(); if [[ "$HA_ENROLL_WAZUH" != yes ]]; then out+=("$WAZUH_VMID"); fi
      if [[ "$HA_ENROLL_AI" != yes || "$AI_PROFILE" != cpu ]]; then out+=("$AI_VMID"); fi   # a card pins the VM
      echo "optout ${out[*]}"
    ) | python3 -c '
import sys
P = sys.argv[1]; pinned = {"p40", "gtx960"}
G, ips, err = [], {}, 0
for l in sys.stdin:
    k, *v = l.split()
    if k == "nodes": nodes = v
    elif k == "osd": osd = int(v[0]) / 2**30
    elif k == "guest": G.append((int(v[0]), v[1], v[2], int(v[3]) / 1024, v[4], int(v[5]))); ips.setdefault(v[2], []).append(v[1])
    elif k == "ip": ips.setdefault(v[1], []).append(v[0])
    elif k == "optout": opt = set(map(int, v))
def bad(m):
    global err; err = 1; print(f"  \033[1;31mFAIL\033[0m {P}: {m}")
for ip, who in ips.items():
    if len(who) > 1: bad(f"{ip} is used by {who}")
if len({g[0] for g in G}) != len(G): bad("a guest ID is used twice")
# 62 GB visible of 64, 5 OSDs, 3.5 GB for Proxmox, Ceph mon/mgr/mds and cache
free = 62 - 5 * osd - 3.5
use = {n: sum(g[3] for g in G if g[4] == n) for n in nodes}
if set(g[4] for g in G) - set(nodes): bad("a guest has no valid node in GUEST_NODE")
for n in nodes:
    if use[n] > free: bad(f"{n} needs {use[n]:.1f} GB for guests but has {free:.1f}")
worst = []
for dead in nodes:
    room = {n: free - use[n] for n in nodes if n != dead}
    lost = sorted((g[3] for g in G if g[4] == dead and g[0] not in opt), reverse=True)
    for m in lost:                       # biggest first, into the emptiest node
        n = max(room, key=room.get)
        room[n] -= m
    low = min(room.values()); worst.append((low, dead))
    if low < 0: bad(f"losing {dead}: the HA guests do not fit, {-low:.1f} GB short")
disk = sum(g[5] for g in G) * 2**30 / 1e12
safe = 9 * 0.55
if disk > safe: bad(f"thin disks add up to {disk:.1f} TB, safe capacity is {safe:.2f} TB")
if not err:
    use_s = ", ".join(f"{n} {use[n]:.1f}" for n in nodes); low, dead = min(worst)
    print(f"  \033[1;32mok\033[0m   AI_PROFILE={P}: GB per node {use_s} of {free:.1f}; worst node loss ({dead}) leaves {low:.1f} GB; disks {disk:.1f} of {safe:.2f} TB")
sys.exit(err)' "$profile" || fail=1
done

echo
if [[ $fail -eq 0 ]]; then echo -e "\e[1;32mALL CHECKS PASSED\e[0m"; else echo -e "\e[1;31mCHECKS FAILED\e[0m"; exit 1; fi

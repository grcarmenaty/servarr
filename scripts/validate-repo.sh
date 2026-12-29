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

echo "== files that git leaves out"
if git rev-parse --git-dir >/dev/null 2>&1; then
    # Ignored on purpose: secrets and leftovers. Anything else would be missing in a fresh copy.
    lost="$(git ls-files --others --ignored --exclude-standard | grep -vE '(^|/)(\.env|site\.env|cluster\.local\.env)$|(^|/)(secrets|wg-clients|__pycache__)/|\.(key|pem|token|tmp|bak.*)$|\.DS_Store$' || true)"
    if [[ -z "$lost" ]]; then ok "nothing that is needed"; else bad "ignored by .gitignore, so missing in a fresh copy: ${lost//$'\n'/ }"; fi
else echo "  --   no git here, skipped"; fi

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
    ( # shellcheck source=lib.sh
      source scripts/lib.sh          # reads cluster.env and cluster.local.env
      echo "nodes ${NODE_NAMES[*]}"; echo "osd ${OSD_MEMORY_TARGET:-4294967296} $(ceph_capacity)"
      if [[ ${#OSD_DISKS_TB[@]} -ne ${#NODE_NAMES[@]} ]]; then echo "bad OSD_DISKS_TB needs one entry per node"; fi
      for i in "${!NODE_NAMES[@]}"; do echo "disks ${NODE_NAMES[$i]} $(wc -w <<<"${OSD_DISKS_TB[$i]:-}")"; done
      g() { echo "guest $1 $2 $3 $4 ${GUEST_NODE[$1]:-NONE} $5"; }   # id name ip mem node disks
      for i in "${!CORE_LXC_NAMES[@]}"; do g "${CORE_LXC_IDS[$i]}" "${CORE_LXC_NAMES[$i]}" "${CORE_LXC_IPS[$i]}" "${CORE_LXC_MEM[$i]}" "$CORE_LXC_DISK_GB"; done
      for i in "${!CLOUD_APP_VMIDS[@]}"; do g "${CLOUD_APP_VMIDS[$i]}" "${CLOUD_APP_NAMES[$i]}" "${CLOUD_APP_IPS[$i]}" "$CLOUD_APP_MEMORY_MB" "$CLOUD_APP_ROOT_GB"; done
      g "$AIOPS_LXC_ID" aiops "$AIOPS_IP" "$AIOPS_MEM" 8
      g "$SERVARR_VMID" servarr "$SERVARR_IP" "$SERVARR_MEMORY_MB" $((SERVARR_ROOT_GB + $(servarr_data_gb)))
      g "$HAOS_VMID" haos "$HAOS_IP" "$HAOS_MEMORY_MB" 32
      g "$CLOUDDATA_VMID" cloud-data "$CLOUDDATA_IP" "$CLOUDDATA_MEMORY_MB" $((CLOUDDATA_ROOT_GB + CLOUDDATA_DATA_GB))
      g "$PHOTOS_VMID" photos "$PHOTOS_IP" "$PHOTOS_MEMORY_MB" $((PHOTOS_ROOT_GB + PHOTOS_DATA_GB))
      g "$WAZUH_VMID" wazuh "$WAZUH_IP" "$WAZUH_MEMORY_MB" $((WAZUH_ROOT_GB + WAZUH_DATA_GB))
      g "$AI_VMID" ai "$AI_IP" "$(ai_memory_mb small)" $((AI_ROOT_GB + AI_DATA_GB))
      # Without a card the AI server may run the big model; 27-add-p40.sh insists on the small one.
      [[ "$AI_CPU_MODEL" == big || "$AI_CPU_MODEL" == small ]] || { echo "bad AI_CPU_MODEL must be big or small, not '$AI_CPU_MODEL'"; AI_CPU_MODEL=small; }
      echo "nocard $AI_VMID $(ai_memory_mb)"; echo "cpumodel $AI_CPU_MODEL"
      # Models live on GPU_STORAGE; only the system disk is on Ceph.
      onceph=0; if [[ "$GPU_STORAGE" == "$VM_POOL" || "$GPU_STORAGE" == "$MEDIA_POOL" ]]; then onceph=$GPU_MODELS_GB; fi
      for i in "${!GPU_VMIDS[@]}"; do echo "worker ${GPU_VMIDS[$i]} ${GPU_NAMES[$i]} ${GPU_IPS[$i]} $GPU_MEMORY_MB ${GUEST_NODE[${GPU_VMIDS[$i]}]:-NONE} $((GPU_ROOT_GB + 1 + onceph))"; done
      for i in "${!NODE_IPS[@]}"; do echo "ip ${NODE_NAMES[$i]} ${NODE_IPS[$i]}"; done; echo "ip nas ${NAS_IP}"
      out=(); if [[ "$HA_ENROLL_WAZUH" != yes ]]; then out+=("$WAZUH_VMID"); fi
      if [[ "$HA_ENROLL_AI" != yes ]]; then out+=("$AI_VMID"); fi
      echo "optout ${out[*]}"
      # The pairs that 20-enable-ha.sh keeps on different nodes.
      echo "apart ${CLOUD_APP_VMIDS[*]:0:2}"; echo "apart ${CORE_LXC_IDS[0]} ${CORE_LXC_IDS[4]}"
      # 27-add-p40.sh and the router count on this order and on three entries.
      for i in "${!NODE_NAMES[@]}"; do
          id="${GPU_VMIDS[$i]:-}"; model="${GPU_MODELS[$i]:-}"
          [[ -n "$id" && -n "$model" && "${GPU_NAMES[$i]:-}" == gpu* && -n "${GPU_IPS[$i]:-}" ]] || { echo "bad GPU_NAMES (must start with gpu), GPU_VMIDS, GPU_IPS and GPU_MODELS need an entry for ${NODE_NAMES[$i]}"; continue; }
          [[ "${GUEST_NODE[$id]:-}" == "${NODE_NAMES[$i]}" ]] || echo "bad GPU worker ${id} belongs to ${NODE_NAMES[$i]}, but GUEST_NODE says ${GUEST_NODE[$id]:-nothing}"
          [[ -f "ai/models/${model}.env" ]] || echo "bad GPU_MODELS: there is no model '${model}' (ai/models/)"
      done
    ) | python3 -c '
import itertools, sys
G, W, ips, apart, disks, err = [], [], {}, {}, {}, 0
def bad(m):
    global err; err = 1; print(f"  \033[1;31mFAIL\033[0m {m}")
def ok(m): print(f"  \033[1;32mok\033[0m   {m}")
for l in sys.stdin:
    k, *v = l.split()
    if k == "nodes": nodes = v
    elif k == "osd": osd, safe = int(v[0]) / 2**30, float(v[1])
    elif k == "disks": disks[v[0]] = int(v[1])
    elif k in ("guest", "worker"):
        (G if k == "guest" else W).append((int(v[0]), v[1], v[2], int(v[3]) / 1024, v[4], int(v[5]))); ips.setdefault(v[2], []).append(v[1])
    elif k == "ip": ips.setdefault(v[1], []).append(v[0])
    elif k == "optout": opt = set(map(int, v))
    elif k == "apart": a, b = map(int, v); apart[a] = b; apart[b] = a
    elif k == "cpumodel": big = v[0] == "big"
    elif k == "nocard": nocard = {int(v[0]): int(v[1]) / 1024}
    elif k == "bad": bad(" ".join(v))
for ip, who in ips.items():
    if len(who) > 1: bad(f"{ip} is used by {who}")
if len({g[0] for g in G + W}) != len(G + W): bad("a guest ID is used twice")
if set(g[4] for g in G + W) - set(nodes): bad("a guest has no valid node in GUEST_NODE"); sys.exit(1)
if len({w[4] for w in W}) != len(W): bad("two GPU workers are planned for one node")
# 62 GB visible of 64, the OSDs, 3.5 GB for Proxmox, Ceph mon/mgr/mds and cache
free = {n: 62 - disks[n] * osd - 3.5 for n in nodes}
# Cards can arrive in any order: check every combination of nodes that have one.
for r in range(len(W) + 1):
    low, fits = (99, ""), True
    if r == 0: cards, G = G, [(*g[:3], nocard.get(g[0], g[3]), *g[4:]) for g in G]      # the AI server with AI_CPU_MODEL
    elif r == 1: G = cards
    for have in itertools.combinations(W, r):
        where = "+".join(w[4] for w in have) or "none"
        use = {n: sum(g[3] for g in G + list(have) if g[4] == n) for n in nodes}
        for n in nodes:
            if use[n] > free[n]: bad(f"P40 in {where}: {n} needs {use[n]:.1f} GB for guests but has {free[n]:.1f}"); fits = False
        for dead in nodes:                   # a worker dies with its node, the HA guests move
            room = {n: free[n] - use[n] for n in nodes if n != dead}
            at = {g[0]: g[4] for g in G if g[4] != dead}
            # Like Proxmox: one by one in order of their ID, to the emptiest node
            # that does not hold the other half of the pair.
            for g in sorted(g for g in G if g[4] == dead and g[0] not in opt):
                may = [n for n in room if n != at.get(apart.get(g[0]))]
                if not may: continue
                n = at[g[0]] = max(may, key=room.get); room[n] -= g[3]
            low = min(low, (min(room.values(), default=0), f"P40 in {where}, {dead} lost"))
    if low[0] < 0: bad(f"{r} cards: the HA guests do not fit, {-low[0]:.1f} GB short ({low[1]})")
    elif fits: ok(f"{r} x P40, in any combination of nodes: fits; in the worst case {low[0]:.1f} GB stay free ({low[1]})" + (", with AI_CPU_MODEL=small" if r and big else ""))
disk = sum(g[5] for g in G + W) * 2**30 / 1e12
if disk > safe: bad(f"thin disks add up to {disk:.1f} TB, with OSD_DISKS_TB only {safe:.2f} TB are safe: put the media on the NAS (MEDIA_ON), or make a data disk smaller (PHOTOS_DATA_GB, CLOUDDATA_DATA_GB)")
else: ok(f"disks {disk:.1f} of {safe:.2f} TB on Ceph, with all three workers")
sys.exit(err)' || fail=1

echo
if [[ $fail -eq 0 ]]; then echo -e "\e[1;32mALL CHECKS PASSED\e[0m"; else echo -e "\e[1;31mCHECKS FAILED\e[0m"; exit 1; fi

#!/usr/bin/env bash
# The documentation against the repo: names that must exist, tables that must
# match cluster.env, and one order in the RUNBOOK.
source /repo/tests/lib.sh
cd /repo || exit 1
source scripts/cluster.env

missing() { while read -r f; do compgen -G "$1/$f${2:-}" >/dev/null || echo "missing: $f"; done; }
none() { local out; out="$(cat)"; echo "$out"; [[ -z "$out" ]]; }
check "every script the docs run exists" none < <(
    grep -ohE '\b[0-9]{2}-[a-z][a-z-]*\.sh\b|\bdeploy-guest\.sh\b' RUNBOOK.md README.md docs/*.md | sort -u | missing scripts)
check "every docs/NN the texts point to exists" none < <(
    grep -ohE 'docs/[0-9]{2}' RUNBOOK.md README.md docs/*.md scripts/*.sh scripts/cluster.env | sort -u | cut -d/ -f2 | missing docs '-*.md')

declare -A label=([200]=servarr [201]="Home Assistant" [202]=cloud-data [203]=cloud1 [204]=cloud2 [205]=photos
    [206]=Wazuh [207]="AI server" [101]=adguard [102]=caddy [103]=wireguard [104]=kuma [105]=adguard2 [106]=ntfy
    [107]=forgejo [109]=aiops [211]=gpu1 [212]=gpu2 [213]=gpu3)
check "guest placement in docs/00 and docs/06 matches GUEST_NODE" none < <(
    for id in "${!GUEST_NODE[@]}"; do
        [[ $id != 108 ]] || continue
        for doc in docs/00-this-cluster.md docs/06-ha-and-vms.md; do
            grep "^| ${GUEST_NODE[$id]} |" "$doc" | grep -qiwF "${label[$id]:-?}" || echo "$doc: $id is not on ${GUEST_NODE[$id]}"
        done
    done)

check "docs/12 lists the program behind every image" none < <(
    sed -nE 's/^ *image: *([^ ]+).*/\1/p' {servarr,ai,cloud/data,cloud/app}/docker-compose*.yml | sed -E 's|:[^:/]*$||; s|.*/||' | sort -u |
    while read -r name; do
        case "$name" in           # images named after a role, not a program
            postgres) name=postgresql ;; core) name="Firefly III" ;; data-importer) name="Data Importer" ;; server) name=vaultwarden ;;
            legacy) name=ersatztv ;; guacd) name=guacamole ;; matrix-conduit) name=conduit ;; element-web) name="Element Web" ;;
            wyoming-*) name="${name/-/ }" ;; karakeep-chrome) name=karakeep ;; nextcloud-smb) name=nextcloud ;; open-webui) name="Open WebUI" ;;
        esac
        grep -qiE "^\|[^|]*$name" docs/12-software-catalog.md || echo "not listed: $name"
    done)

check "docs/03 names every BIOS setting of RUNBOOK Phase 1" none < <(
    sed -n '/^## Phase 1:/,/^\*\*Checkpoint/p' RUNBOOK.md | sed -nE 's/^\| ([A-Z][A-Za-z0-9]*( 4G Decoding| Boot| mode)?).*/\1/p' | grep -vx Setting |
    while read -r w; do sed -n '/^## BIOS/,/^## Ident/p' docs/03-*.md | grep -qi "\*\*$w" || echo "not in docs/03: $w"; done)
# A model with another job answers on the second port only (ai/haproxy.cfg).
check "docs/17: reports from local-stock ask the port for other models" \
    grep -qE '^\| Use the original model.*GPU_MODELS.*8081' docs/17-ai-maintenance.md

# Meilisearch ships Enterprise-Edition parts under BUSL-1.1 (not OSI), so the
# catalog must not label it plain MIT, and the intro's exception list must name it.
check "docs/12: Meilisearch is marked BUSL, not plain MIT" \
    grep -qE '^\| Meilisearch .*BUSL' docs/12-software-catalog.md
check "docs/12: the OSI-exception note (intro) names Meilisearch" \
    bash -c "sed -n '1,7p' docs/12-software-catalog.md | grep -qi Meilisearch"

last() { grep -nF -- "$1" RUNBOOK.md | tail -1 | cut -d: -f1; }
check "RUNBOOK: HA runs again after the last guest is created" \
    test "$(last 'bash 20-enable-ha.sh')" -gt "$(last '18-create-aiops-lxc.sh')"
finish

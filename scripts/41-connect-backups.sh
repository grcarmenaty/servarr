#!/usr/bin/env bash
# Connect the cluster to the backup server on the NAS (docs/19) and back up all guests
# every night, encrypted. Run ONCE on any node, after 40-setup-nas.sh. Safe to re-run.
#
#   bash 41-connect-backups.sh

source "$(dirname "$0")/lib.sh"
require_root
require_pve
[[ $# -eq 0 ]] || die "this script takes no arguments"
STORE="$BACKUP_STORAGE"
[[ -n "$STORE" ]] || die "BACKUP_STORAGE is empty in cluster.env"
KEY="/etc/pve/priv/storage/${STORE}.enc"

if pvesm status --storage "$STORE" >/dev/null 2>&1; then
    log "The storage ${STORE} exists already"
else
    echo "40-setup-nas.sh printed these two on the NAS:"
    read -rsp "  password of pve@pbs: " password; echo
    read -rp  "  fingerprint: " fingerprint
    [[ -n "$password" && "$fingerprint" =~ ^([0-9a-fA-F]{2}:){31}[0-9a-fA-F]{2}$ ]] || die "the fingerprint is 32 pairs of hex digits with colons between them"
    pvesm add pbs "$STORE" --server "$NAS_IP" --datastore backup --username pve@pbs \
        --password "$password" --fingerprint "$fingerprint" --content backup --encryption-key autogen
fi
[[ -s "$KEY" ]] || die "the storage ${STORE} has no encryption key: its backups would be readable on the disks of the NAS (docs/09)"

if ! pvesh get /cluster/backup --output-format json | python3 -c 'import json,sys; sys.exit(not any(j.get("storage") == sys.argv[1] for j in json.load(sys.stdin)))' "$STORE"; then
    # 03:30: Immich writes its database dump at 02:00. Fleecing: a guest that writes
    # during its backup does not have to wait for the slow disks.
    pvesh create /cluster/backup --all 1 --storage "$STORE" --schedule 03:30 --mode snapshot \
        --fleecing "enabled=1,storage=${VM_POOL}" --notes-template '{{guestname}}' --comment 'All guests, nightly (docs/19)'
fi

echo
warn "Without this key every backup is worthless once the cluster is lost:"
cat "$KEY"
echo
confirm "Have you saved it OUTSIDE the cluster and the NAS, in your password manager?" \
    || die "do that now, then run this again"
log "Connected. First backup now: Datacenter → Backup → Run now. Then restore one (RUNBOOK Phase 11)"

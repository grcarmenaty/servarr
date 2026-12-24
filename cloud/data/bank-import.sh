#!/usr/bin/env bash
# Run every import configuration saved in the importer's import/ directory.
# bank-import.timer starts this daily. Result: journalctl -u bank-import
set -euo pipefail
cd "$(dirname "$0")"
URL="${IMPORTER_URL:-http://localhost:8081}"

env_get() { sed -n "s/^$1=//p" .env | tail -1; }     # .env is not shell syntax, never source it

if ! compgen -G "$(env_get CONFIG_ROOT)/firefly-importer/import/*.json" >/dev/null; then
    echo "No saved import configurations yet, nothing to do."
    exit 0
fi
start="$(date +%s)"
# The secret goes in through stdin: arguments are visible in the process list.
answer="$(env_get AUTO_IMPORT_SECRET | tr -d '\n' | curl -sS --max-time 3000 -w '\nHTTP %{http_code}' \
    -H 'Accept: application/json' --data-urlencode directory=/import --data-urlencode secret@- "${URL}/autoimport")"

# The importer answers "200, seems to have worked" even when a bank refused, so
# read its log as well. Normal, although logged as errors: duplicates, because
# every run overlaps the last one, and an account without new transactions.
errors="$(docker logs --since "$start" firefly-importer 2>&1 | grep -F '.ERROR:' \
    | grep -vE 'Duplicate of transaction|Exit code is|Zero transactions!|No transactions in array' | cut -c1-400 || true)"
if [[ "$answer" != *$'\n'"HTTP 200" || "$answer" == *'"error"'* || -n "$errors" ]]; then
    echo "The bank import failed: $(tail -1 <<<"$answer")" >&2
    echo "$errors" >&2
    # An error page is HTML; the reason is in this one paragraph.
    sed -n '/text-danger/,/<\/p>/{/</d;s/^ *//;p}' <<<"$answer" >&2
    exit 1
fi
echo "Bank import done."

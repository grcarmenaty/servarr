#!/usr/bin/env bash
# Execute the scripts against a fake Proxmox node. Every tests/*.test.sh runs
# in its own throwaway Debian container, all in parallel. Needs docker.
#
#   bash tests/run.sh [name...]     e.g. bash tests/run.sh create-guests
#
# This proves control flow, not that Proxmox or Ceph accept the commands: the
# qm/pct/ceph/... in tests/stubs only record their arguments.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
IMAGE=servarr-tests
docker build -q -t "$IMAGE" tests >/dev/null || exit 1
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
names=("$@"); if [[ $# -eq 0 ]]; then for f in tests/*.test.sh; do f="${f##*/}"; names+=("${f%.test.sh}"); done; fi
for n in "${names[@]}"; do
    ( docker run --rm --network none -v "$PWD:/repo:ro" "$IMAGE" timeout 120 bash "/repo/tests/${n}.test.sh" >"$tmp/$n" 2>&1; echo $? >"$tmp/$n.rc" ) &
done
wait; bad=0
for n in "${names[@]}"; do
    if [[ "$(cat "$tmp/$n.rc")" == 0 ]]; then echo "ok    $n ($(grep -c '^  pass' "$tmp/$n") checks)"
    else    # the failed checks with what they printed, then the end of the output
        bad=1; echo "FAIL  $n"
        { grep -A5 '^  FAIL' "$tmp/$n" | head -60; echo "..."; tail -8 "$tmp/$n"; } | sed 's/^/      /'
    fi
done
exit $bad

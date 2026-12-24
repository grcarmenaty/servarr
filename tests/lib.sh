# shellcheck shell=bash
# Sourced by the *.test.sh files, inside the container.
set -uo pipefail
cp -r /repo /root/servarr && cd /root/servarr/scripts || exit 1
export CALLS=/tmp/calls FAKE_NODE=node1
: > "$CALLS"
cp -r /repo/tests/stubs /tmp/stubs && chmod +x /tmp/stubs/* && export PATH="/tmp/stubs:$PATH"
FAILED=0
pass() { echo "  pass  $*"; }
flunk() { echo "  FAIL  $*"; FAILED=1; }
# check "<what>" <command...>: passes when the command succeeds. The output of
# the last command stays in /tmp/check.out for said().
_run() { "$@" >/tmp/check.new 2>&1; local rc=$?; if [[ "$1" != said ]]; then mv /tmp/check.new /tmp/check.out; fi; return $rc; }
check() { local what="$1"; shift; if _run "$@"; then pass "$what"; else flunk "$what"; tail -5 /tmp/check.out | sed 's/^/        /'; fi; }
refute() { local what="$1"; shift; if _run "$@"; then flunk "$what"; else pass "$what"; fi; }
said() { grep -qE -- "$1" /tmp/check.out; }       # did the last command print this?
called() { grep -qE -- "$1" "$CALLS"; }          # was a stub called like this?
# A cluster with three nodes as pvecm would leave it.
fake_cluster() {
    mkdir -p /etc/pve/priv /etc/pve/nodes/node{1,2,3}/{qemu-server,lxc} /root/.ssh
    echo "[global]" > /etc/pve/ceph.conf
    printf 'ssh-rsa AAAA%s root@node%s\n' 1 1 2 2 3 3 > /etc/pve/priv/authorized_keys
}
finish() { exit $FAILED; }

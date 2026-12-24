#!/usr/bin/env bash
# Install + enroll the Wazuh agent on this machine (docs/14). Works on Proxmox
# nodes, VMs and LXCs; needs no other file when both arguments are given:
#
#   bash 25-install-wazuh-agent.sh <manager-ip> <version>
#   bash 25-install-wazuh-agent.sh            # on a node: takes both from cluster.env
#
# The version must be the manager's (WAZUH_VERSION): a manager refuses agents
# that are newer than itself. Safe to re-run; run it again with a new version
# to upgrade. Debian/Proxmox only (apt).

set -euo pipefail
log() { echo -e "\e[1;32m==>\e[0m $*"; }
die() { echo -e "\e[1;31mERROR:\e[0m $*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die "run as root"

MANAGER="${1:-}" VERSION="${2:-}"
if [[ $# -eq 0 && -f "$(dirname "$0")/cluster.env" ]]; then
    # shellcheck source=cluster.env
    source "$(dirname "$0")/cluster.env"
    # shellcheck source=/dev/null
    if [[ -f "$(dirname "$0")/cluster.local.env" ]]; then source "$(dirname "$0")/cluster.local.env"; fi
    MANAGER="$WAZUH_IP" VERSION="$WAZUH_VERSION"
fi
[[ -n "$MANAGER" && -n "$VERSION" ]] || die "usage: $0 <manager-ip> <version>   e.g. $0 10.0.0.26 4.14.6"
export DEBIAN_FRONTEND=noninteractive

installed="$(dpkg-query -W -f='${db:Status-Status} ${Version}' wazuh-agent 2>/dev/null || true)"
if [[ "$installed" == "installed ${VERSION}-"* ]] && systemctl is-active --quiet wazuh-agent; then
    log "wazuh-agent ${VERSION} already running (manager: $(grep -oPm1 '(?<=<address>)[^<]+' /var/ossec/etc/ossec.conf || echo '?'))"
    exit 0
fi

log "Adding Wazuh apt repository"
apt-get update
apt-get install -y curl gnupg
mkdir -p /etc/apt/keyrings
curl -fsSL https://packages.wazuh.com/key/GPG-KEY-WAZUH \
    | gpg --batch --yes --dearmor -o /etc/apt/keyrings/wazuh.gpg
chmod a+r /etc/apt/keyrings/wazuh.gpg
echo "deb [signed-by=/etc/apt/keyrings/wazuh.gpg] https://packages.wazuh.com/4.x/apt/ stable main" \
    > /etc/apt/sources.list.d/wazuh.list
apt-get update

log "Installing agent ${VERSION}, enrolling with manager ${MANAGER}"
# The package is on hold (below), so that apt upgrade never overtakes the manager.
# force-confold: an upgrade must not stop to ask about configuration files.
WAZUH_MANAGER="$MANAGER" apt-get install -y --allow-downgrades --allow-change-held-packages \
    -o Dpkg::Options::=--force-confold \
    "wazuh-agent=${VERSION}-1"
apt-mark hold wazuh-agent >/dev/null

systemctl daemon-reload
systemctl enable wazuh-agent
systemctl restart wazuh-agent

log "Agent running. It should appear in the dashboard (Agents) within a minute."

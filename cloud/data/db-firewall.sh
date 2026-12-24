#!/usr/bin/env bash
# Only cloud1 and cloud2 may reach the published ports of Postgres and Valkey.
# Docker handles published ports before ufw or the INPUT chain see them;
# DOCKER-USER is the chain it leaves for rules like these. Runs before Docker
# at every boot (cloud-db-firewall.service), so there is no open moment.
set -euo pipefail
cd "$(dirname "$0")"

ip_of() { sed -n "s/^$1=//p" .env | tail -1; }
C1="$(ip_of CLOUD1_IP)"; C2="$(ip_of CLOUD2_IP)"
[[ -n "$C1" && -n "$C2" ]] || { echo "CLOUD1_IP or CLOUD2_IP is missing in .env" >&2; exit 1; }

# One transaction: replaces the whole CLOUD-DB chain.
iptables-restore --wait --noflush <<RULES
*filter
:CLOUD-DB - [0:0]
-A CLOUD-DB -s ${C1} -j RETURN
-A CLOUD-DB -s ${C2} -j RETURN
-A CLOUD-DB -j DROP
COMMIT
RULES
iptables -w -N DOCKER-USER 2>/dev/null || true
# ctstate DNAT = came in through a published port. Containers talking to each
# other do not match.
jump=(DOCKER-USER -p tcp -m conntrack --ctstate DNAT -m multiport --dports '5432,6379' -j CLOUD-DB)
iptables -w -C "${jump[@]}" 2>/dev/null || iptables -w -I "${jump[@]}"

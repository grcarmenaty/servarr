#!/usr/bin/env bash
# Only cloud1 and cloud2 may reach the published ports of Postgres and Valkey,
# and only Caddy, which asks for a password, may reach the bank importer (8081).
# Docker handles published ports before ufw or the INPUT chain see them;
# DOCKER-USER is the chain it leaves for rules like these. Runs before Docker
# at every boot (cloud-db-firewall.service), so there is no open moment.
set -euo pipefail
cd "$(dirname "$0")"

ip_of() { sed -n "s/^$1=//p" .env | tail -1; }
C1="$(ip_of CLOUD1_IP)"; C2="$(ip_of CLOUD2_IP)"; CADDY="$(ip_of CADDY_IP)"
[[ -n "$C1" && -n "$C2" && -n "$CADDY" ]] || { echo "CLOUD1_IP, CLOUD2_IP or CADDY_IP is missing in .env" >&2; exit 1; }

# One transaction: replaces both chains as a whole.
iptables-restore --wait --noflush <<RULES
*filter
:CLOUD-DB - [0:0]
:CLOUD-IMPORTER - [0:0]
-A CLOUD-DB -s ${C1} -j RETURN
-A CLOUD-DB -s ${C2} -j RETURN
-A CLOUD-DB -j DROP
-A CLOUD-IMPORTER -s ${CADDY} -j RETURN
-A CLOUD-IMPORTER -j DROP
COMMIT
RULES
iptables -w -N DOCKER-USER 2>/dev/null || true
# ctstate DNAT = came in through a published port. Containers talking to each
# other do not match.
jump=(DOCKER-USER -p tcp -m conntrack --ctstate DNAT -m multiport --dports '5432,6379' -j CLOUD-DB)
iptables -w -C "${jump[@]}" 2>/dev/null || iptables -w -I "${jump[@]}"
# Here Docker has already changed 8081 into the container's own port, which
# other apps use too, so match the port the client asked for. ORIGINAL: only
# requests, not the answers.
jump=(DOCKER-USER -p tcp -m conntrack --ctstate DNAT --ctdir ORIGINAL --ctorigdstport 8081 -j CLOUD-IMPORTER)
iptables -w -C "${jump[@]}" 2>/dev/null || iptables -w -I "${jump[@]}"

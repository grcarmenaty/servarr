#!/usr/bin/env bash
# Node hardening. Run on EVERY node. Idempotent.
#
#   bash 21-harden-nodes.sh              # fail2ban for SSH and the web UI
#   bash 21-harden-nodes.sh --keys-only  # also switch off SSH password login
#
# --keys-only needs ADMIN_SSH_PUBKEY in cluster.local.env, so that you cannot
# lock yourself out. Run it after all nodes have joined the cluster.

source "$(dirname "$0")/lib.sh"
require_root
require_pve
[[ $# -eq 0 || ( $# -eq 1 && "$1" == --keys-only ) ]] || die "usage: $0 [--keys-only]"

if [[ "${1:-}" == --keys-only ]]; then
    [[ -n "$ADMIN_SSH_PUBKEY" ]] || die "set ADMIN_SSH_PUBKEY in cluster.local.env first (your PC's public key)"
    ssh-keygen -lf - <<<"$ADMIN_SSH_PUBKEY" || die "ADMIN_SSH_PUBKEY is not a public key — copy the whole line of your PC's .pub file"
    KEYS=/root/.ssh/authorized_keys       # shared by all nodes through /etc/pve
    # The empty line keeps the key apart from a last line without a line end.
    grep -qxF "$ADMIN_SSH_PUBKEY" "$KEYS" || printf '\n%s\n' "$ADMIN_SSH_PUBKEY" >> "$KEYS"
    cat > /etc/ssh/sshd_config.d/10-keys-only.conf <<'EOF'
# Written by 21-harden-nodes.sh --keys-only
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
EOF
    if ! sshd -t; then rm /etc/ssh/sshd_config.d/10-keys-only.conf; die "sshd refuses the new config — removed it again"; fi
    systemctl reload ssh
    log "SSH now accepts keys only. Test a NEW login from your PC before closing this one."
fi

log "Installing fail2ban"
export DEBIAN_FRONTEND=noninteractive
apt-get update
# Debian's fail2ban bans with nft. It only recommends "nftables | iptables", and
# a node has iptables: without nft it lists bans but blocks nobody.
apt-get install -y fail2ban nftables

# Exempt only what the cluster itself needs. The LAN is where an attacker would
# be, so your own PC can be banned too: 'fail2ban-client unban --all' on the
# console, or wait an hour.
IGNORE="127.0.0.1/8 ::1 ${NODE_IPS[*]}"
if [[ "${#CEPH_IPS[@]}" -gt 0 ]]; then IGNORE+=" ${CEPH_NETWORK}"; fi

log "Configuring jails (sshd + Proxmox web UI login), never banning: ${IGNORE}"
cat > /etc/fail2ban/jail.d/homelab.conf <<EOF
[DEFAULT]
ignoreip = ${IGNORE}
bantime  = 1h
findtime = 10m
maxretry = 5

[sshd]
enabled = true
backend = systemd

[proxmox]
enabled = true
port = https,http,8006
filter = proxmox
backend = systemd
EOF

cat > /etc/fail2ban/filter.d/proxmox.conf <<'EOF'
[Definition]
failregex = pvedaemon\[.*authentication failure; rhost=<HOST> user=.* msg=.*
journalmatch = _SYSTEMD_UNIT=pvedaemon.service
EOF

systemctl enable fail2ban
systemctl restart fail2ban
sleep 2
fail2ban-client status

echo
log "Done. Who is banned:  fail2ban-client status proxmox   (or sshd)"
if [[ ! -f /etc/ssh/sshd_config.d/10-keys-only.conf ]]; then
    log "Still to do: --keys-only (this script), and TOTP for root@pam (docs/13)."
fi

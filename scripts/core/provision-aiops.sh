#!/usr/bin/env bash
# Runs inside the aiops LXC, started by 18-create-aiops-lxc.sh. Safe to re-run.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q python3 ca-certificates unattended-upgrades

id -u aiops >/dev/null 2>&1 || useradd --system --home-dir /var/lib/aiops --shell /usr/sbin/nologin aiops
install -d -o aiops -g aiops -m 750 /var/lib/aiops
install -d -m 755 /etc/aiops
# /usr/bin, because "pct exec" does not search /usr/local/bin.
install -m 755 /root/aiops.py /usr/bin/aiops
install -m 644 /root/aiops.conf /etc/aiops/aiops.conf
install -m 644 /root/pve-root-ca.pem /etc/aiops/pve-root-ca.pem
rm -f /root/aiops.py /root/aiops.conf /root/pve-root-ca.pem

unit() { # unit <name> <description> <command> <timeout> <schedule>
    cat > "/etc/systemd/system/$1.service" <<EOF
[Unit]
Description=$2
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=aiops
ExecStart=/usr/bin/aiops $3
TimeoutStartSec=$4
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=/var/lib/aiops
EOF
    cat > "/etc/systemd/system/$1.timer" <<EOF
[Unit]
Description=$2

[Timer]
OnCalendar=$5
Persistent=true

[Install]
WantedBy=timers.target
EOF
}
unit aiops-alerts "Cluster alerts (rules only, no AI)" alerts 300 "*:0/15"
unit aiops-report "Daily cluster report with AI analysis" report 1800 "*-*-* 07:00"
systemctl daemon-reload

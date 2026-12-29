#!/usr/bin/env bash
# Runs inside the aiops LXC, started by 18-create-aiops-lxc.sh. Safe to re-run.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q python3 ca-certificates unattended-upgrades

id -u aiops >/dev/null 2>&1 || useradd --system --home-dir /var/lib/aiops --shell /usr/sbin/nologin aiops
# A second user for the part that may act (docs/17). The daily report, which handles
# the chat model's text, runs as "aiops" and can read neither its files nor its keys.
id -u aiops-exec >/dev/null 2>&1 || useradd --system --home-dir /var/lib/aiops-exec --shell /usr/sbin/nologin aiops-exec
getent group aiops-read >/dev/null || groupadd --system aiops-read
usermod -aG aiops-read aiops
usermod -aG aiops-read aiops-exec
install -d -o aiops -g aiops -m 750 /var/lib/aiops
install -d -o aiops-exec -g aiops-exec -m 700 /var/lib/aiops-exec
if [[ -s /var/log/aiops-actions.jsonl && ! -e /var/lib/aiops-exec/actions.jsonl ]]; then     # its earlier place
    mv /var/log/aiops-actions.jsonl /var/lib/aiops-exec/actions.jsonl
fi
touch /var/lib/aiops-exec/actions.jsonl
chmod 600 /var/lib/aiops-exec/actions.jsonl
# Also repairs files that someone edited as root.
chown -R aiops:aiops /var/lib/aiops
chown -R aiops-exec:aiops-exec /var/lib/aiops-exec
install -d -m 755 /etc/aiops /usr/lib/aiops
for f in aiops.py decide.py guard.py senior.py cases.json; do install -m 644 "/root/$f" "/usr/lib/aiops/$f"; done
chmod 755 /usr/lib/aiops/aiops.py
# /usr/bin, because "pct exec" does not search /usr/local/bin.
ln -sfn /usr/lib/aiops/aiops.py /usr/bin/aiops
install -m 644 /root/aiops.conf /etc/aiops/aiops.conf
install -m 644 /root/pve-root-ca.pem /etc/aiops/pve-root-ca.pem
rm -f /root/{aiops.py,decide.py,guard.py,senior.py,cases.json,aiops.conf,pve-root-ca.pem}

hardening() { # hardening <paths it may write>
    cat <<EOF
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=$1
EOF
}
unit() { # unit <name> <description> <command> <timeout> <schedule> <user> <paths it may write>
    cat > "/etc/systemd/system/$1.service" <<EOF
[Unit]
Description=$2
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=$6
ExecStart=/usr/bin/aiops $3
TimeoutStartSec=$4
$(hardening "$7")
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
unit aiops-alerts "Cluster alerts (rules only, no AI)" alerts 300 "*:0/15" aiops /var/lib/aiops
unit aiops-report "Daily cluster report with AI analysis" report 1800 "*-*-* 07:00" aiops /var/lib/aiops
unit aiops-decide "Maintenance decisions within the stage you set" decide 840 "*:05/15" aiops-exec /var/lib/aiops-exec
unit aiops-guard "Security alerts (docs/21)" guard 280 "*:03/5" aiops-exec /var/lib/aiops-exec
# At night, and only if the models have changed since the last exam: a card arrived, or left.
unit aiops-exam "Exam for a new pair of models (docs/17)" "exam --due" 14400 "*-*-* 02:40" aiops-exec /var/lib/aiops-exec
cat > /etc/systemd/system/aiops-senior.service <<EOF
[Unit]
Description=Hands difficult decisions to the strongest model there is (docs/17)
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
User=aiops-exec
Environment=PYTHONUNBUFFERED=1
ExecStart=/usr/bin/aiops advise
Restart=always
RestartSec=30
$(hardening /var/lib/aiops-exec)

[Install]
WantedBy=multi-user.target
EOF
cat > /etc/systemd/system/aiops-listen.service <<EOF
[Unit]
Description=Answers from the phone buttons
After=network-online.target
Wants=network-online.target
ConditionPathExists=/etc/aiops/ntfy-exec.token
StartLimitIntervalSec=0

[Service]
User=aiops-exec
Environment=PYTHONUNBUFFERED=1
ExecStart=/usr/bin/aiops listen
Restart=always
RestartSec=15
$(hardening /var/lib/aiops-exec)

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload

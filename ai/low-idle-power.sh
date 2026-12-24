#!/usr/bin/env bash
# Optional, in a GPU worker (docs/18): a P40 with a model loaded draws about 50 W
# while it does nothing. nvidia-pstated (GPL-3.0) lets it rest at about 10 W.
# It is a small third-party program without an NVIDIA equivalent, so it is not
# installed by default. Do this only after the card has worked well without it.
#
#   sudo bash low-idle-power.sh            # install
#   sudo bash low-idle-power.sh remove
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "run with sudo"; exit 1; }
BIN=/usr/local/bin/nvidia-pstated; UNIT=/etc/systemd/system/nvidia-pstated.service
URL=https://github.com/sasha0552/nvidia-pstated/releases/download/v1.1.0/nvidia-pstated
SHA=793ae55e80ba9240ec27870992bcc3c31b31853ebfa83922b38dcba4336fe2f7

if [[ "${1:-}" == remove ]]; then
    systemctl disable --now nvidia-pstated 2>/dev/null || true
    rm -f "$BIN" "$UNIT"; systemctl daemon-reload
    echo "Removed. Reboot this VM, so that the card returns to its normal state."
    exit 0
fi
nvidia-smi >/dev/null || { echo "ERROR: no working NVIDIA driver here"; exit 1; }
tmp="$(mktemp)"; trap 'rm -f "$tmp"' EXIT
curl -fsSL -o "$tmp" "$URL"
echo "$SHA  $tmp" | sha256sum -c --status || { echo "ERROR: checksum mismatch, nothing installed"; exit 1; }
install -o root -g root -m 755 "$tmp" "$BIN"
cat > "$UNIT" <<EOF
[Unit]
Description=Let the idle GPU rest in a low power state
After=gpu-power-limit.service

[Service]
ExecStart=$BIN --temperature-threshold 80
DynamicUser=yes
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
IPAddressDeny=any
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now nvidia-pstated
sleep 3
if ! systemctl is-active -q nvidia-pstated; then
    journalctl -u nvidia-pstated -n 5 --no-pager -o cat
    echo "ERROR: it does not run (messages above). Undo it: sudo bash low-idle-power.sh remove"; exit 1
fi
echo "Installed. Wait a minute without using the AI, then check (expect P8 and about 10 W):"
echo "  nvidia-smi --query-gpu=pstate,power.draw --format=csv"
echo "Then measure the speed again (docs/18). If it dropped: sudo bash low-idle-power.sh remove"

#!/usr/bin/env bash
# Provision WireGuard (remote-access VPN) inside the wireguard LXC.
# Pushed + run by 11-create-core-lxcs.sh; expects /root/wg-add-peer pushed
# alongside. @TOKENS@ are substituted before push. Safe to re-run: keys and
# clients are kept, the endpoint and DNS for new clients are refreshed.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

WG_NET="@WG_SUBNET@"                      # e.g. 10.8.0.0/24
WG_SERVER_IP="${WG_NET%.*/*}.1"           # first host, e.g. 10.8.0.1

echo "==> base packages + unattended security updates"
apt-get update
apt-get install -y unattended-upgrades
# Without "recommends": those pull in a whole kernel, which a container never
# boots. WireGuard itself is part of the node's kernel.
apt-get install -y --no-install-recommends wireguard-tools iptables iproute2 qrencode
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF

umask 077
if [[ -f /etc/wireguard/wg0.conf ]]; then
    echo "==> wg0 already configured"
else
    echo "==> generating server config"
    wg genkey > /etc/wireguard/server.key
    wg pubkey < /etc/wireguard/server.key > /etc/wireguard/server.pub

    cat > /etc/wireguard/wg0.conf <<EOF
[Interface]
Address = ${WG_SERVER_IP}/${WG_NET#*/}
ListenPort = 51820
PrivateKey = $(cat /etc/wireguard/server.key)
PostUp = iptables -t nat -A POSTROUTING -s ${WG_NET} -o eth0 -j MASQUERADE
PostDown = iptables -t nat -D POSTROUTING -s ${WG_NET} -o eth0 -j MASQUERADE
EOF
fi

# settings wg-add-peer needs later
cat > /etc/wireguard/params <<EOF
WG_NET="${WG_NET}"
WG_ENDPOINT="@WG_ENDPOINT@"
CLIENT_DNS="@ADGUARD_IP@, @ADGUARD2_IP@"
LAN_NET="@LAN_CIDR@"
EOF

echo "==> enabling forwarding + service"
echo 'net.ipv4.ip_forward = 1' > /etc/sysctl.d/99-wireguard.conf
sysctl -p /etc/sysctl.d/99-wireguard.conf
install -m 0755 /root/wg-add-peer /usr/local/bin/wg-add-peer
systemctl enable --now wg-quick@wg0

echo "==> done. Add clients with:  pct exec @THIS_ID@ -- /usr/local/bin/wg-add-peer <device-name>"
if grep -q '^WG_ENDPOINT=""' /etc/wireguard/params; then
    echo "WARNING: WG_ENDPOINT is empty. Set it in cluster.local.env (your DDNS"
    echo "         name:51820) and run this again before you add clients."
fi
echo "    Remember: forward UDP 51820 on the router → @WIREGUARD_IP@ (docs/09)"

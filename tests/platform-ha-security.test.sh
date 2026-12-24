#!/usr/bin/env bash
# shellcheck shell=bash
# HA enrolment, node hardening, firewall, ntopng.
source /repo/tests/lib.sh
fake_cluster
answer() { printf "$1" | bash "${@:2}"; }
# stub <name> < body. The shared stubs are links to one file: remove first.
stub() { rm -f "/tmp/stubs/$1"; printf '#!/bin/bash\necho "$FAKE_NODE %s $*" >> "$CALLS"\n' "$1" > "/tmp/stubs/$1"; cat >> "/tmp/stubs/$1"; chmod +x "/tmp/stubs/$1"; }
printf '#!/bin/bash\n' > /tmp/stubs/sleep; chmod +x /tmp/stubs/sleep
stub pvecm <<<'echo "Quorate:          ${Q:-Yes}"'
N=/etc/pve/nodes; H=/etc/pve/ha; mkdir -p $H; touch $H/res
for g in node1/qemu-server/203 node1/qemu-server/205 node2/qemu-server/204 node3/qemu-server/206 node3/qemu-server/207 node2/qemu-server/200 node1/lxc/101 node2/lxc/105; do echo "memory: 1" > $N/$g.conf; done
echo "tags: provisioning" > $N/node2/qemu-server/202.conf
# keeps the resource list; refuses rules like the real one (seen on PVE 9.3):
# for unmanaged guests, and until the HA manager knows the nodes
stub ha-manager <<'S'
R=/etc/pve/ha/res
case "$1 $2" in
    "config "*) while read -r s; do printf '%s\n\tstate started\n\n' $s; done < $R ;;
    "add "*) echo $2 >> $R ;;
    "remove "*) sed -i "/^$2\$/d" $R ;;
    "rules add") a="$*"; a="${a##*--resources }"
        for s in ${a//,/ }; do grep -qx $s $R || { echo "cannot use unmanaged resource(s) $s." >&2; exit 255; }; done
        n=$(( $(cat /tmp/tries 2>/dev/null || echo 0) + 1 )); echo $n > /tmp/tries
        [ $n -ge 4 ] || { echo "resources: rule defines more resources than available nodes" >&2; exit 2; }
        echo "resource-affinity: $4" >> /etc/pve/ha/rules.cfg ;;
esac
S
echo vm:206 > $H/res; echo vm:207 >> $H/res; echo "hostpci0: 01:00" >> $N/node3/qemu-server/207.conf
refute "ha: refuses without quorum" env Q=No bash 20-enable-ha.sh
check "ha: runs from node1" bash 20-enable-ha.sh
check "ha: a guest off its planned node is listed" said 'ha-manager migrate vm:200 node3'
for s in vm:203 vm:204 vm:205 vm:200 ct:101 ct:105; do check "ha: $s enrolled, whatever its node" grep -qx $s $H/res; done
refute "ha: wazuh (HA_ENROLL_WAZUH=no) was taken out" grep -qx vm:206 $H/res
refute "ha: a GPU guest was taken out" grep -qx vm:207 $H/res
refute "ha: a half-created guest is not enrolled" grep -qx vm:202 $H/res
check "ha: memory-aware scheduler" called 'pvesh set /cluster/options --crs ha=static'
check "ha: both rules exist, after waiting for the HA manager" test "$(wc -l < $H/rules.cfg)" -eq 2
: > "$CALLS"; check "ha: re-run" bash 20-enable-ha.sh
refute "ha: ... changes nothing" called 'ha-manager (add|remove|rules add)'
check "ha: ... but completes the rules, in case a guest had left one" called 'ha-manager rules set resource-affinity nextcloud-apart --resources vm:203,vm:204'
rm $H/rules.cfg; echo "tags: provisioning" > $N/node2/qemu-server/204.conf; sed -i /vm:204/d $H/res
check "ha: a half-created cloud2 does not stop the script" bash 20-enable-ha.sh
check "ha: ... only its rule waits" bash -c "grep -q dns-apart $H/rules.cfg && ! grep -q nextcloud-apart $H/rules.cfg"
echo "memory: 1" > $N/node2/qemu-server/204.conf; echo vm:204 >> $H/res; rm $H/rules.cfg
stub ha-manager <<<'[ "$1" = config ] && sed "s/$/\n/" /etc/pve/ha/res; [ "$1 $2" = "rules add" ] && { echo "some other problem" >&2; exit 1; }; exit 0'
refute "ha: a rule error stops the script" bash 20-enable-ha.sh
check "ha: ... and is shown" said 'some other problem'

# ── 21 ──
mkdir -p /etc/fail2ban/{jail.d,filter.d} /etc/ssh/sshd_config.d
printf 'PubkeyAuthentication yes\n' > /etc/ssh/sshd_config
stub fail2ban-client <<<''; stub sshd <<<''
check "harden: runs" bash 21-harden-nodes.sh
check "harden: exempts loopback, nodes and mesh only" grep -qx 'ignoreip = 127.0.0.1/8 ::1 10.0.0.11 10.0.0.12 10.0.0.13 10.10.10.0/24' /etc/fail2ban/jail.d/homelab.conf
check "harden: installs nft, which the bans need" called 'apt-get install .*fail2ban.* nftables'
refute "harden: --keys-only without your key is refused" bash 21-harden-nodes.sh --keys-only
refute "harden: ... and leaves password login on" test -e /etc/ssh/sshd_config.d/10-keys-only.conf
K=/root/.ssh/authorized_keys; printf 'ssh-rsa AAAAold no-line-end' > $K
echo 'ADMIN_SSH_PUBKEY="AAAAC3NzaC1lZDI1NTE5"' > cluster.local.env
refute "harden: --keys-only with half a key is refused" bash 21-harden-nodes.sh --keys-only
refute "harden: ... and leaves password login on, too" test -e /etc/ssh/sshd_config.d/10-keys-only.conf
ssh-keygen -q -t ed25519 -N '' -C me@pc -f /tmp/pc; echo "ADMIN_SSH_PUBKEY='$(cat /tmp/pc.pub)'" > cluster.local.env
check "harden: --keys-only with a key" bash 21-harden-nodes.sh --keys-only
check "harden: ... adds the key" grep -qxFf /tmp/pc.pub $K
check "harden: ... and switches passwords off" grep -q '^PasswordAuthentication no' /etc/ssh/sshd_config.d/10-keys-only.conf

# ── 22 ──
FW=/etc/pve/firewall/cluster.fw
stub pvesh <<'S'
[ "$3" = --enable ] && sed -i "s/^enable:.*/enable: $4/" /etc/pve/firewall/cluster.fw
exit 0
S
refute "firewall: 'no' stops it" answer 'n\n' 22-enable-firewall.sh
check "firewall: ... and it was never enabled" bash -c "grep -qx 'enable: 0' $FW && ! grep -q 'enable 1' $CALLS"
check "firewall: allows the maintenance agent" grep -q '^IN ACCEPT -source 10.0.0.15 -p tcp -dport 8006' $FW
check "firewall: allows the mesh" grep -q '^IN ACCEPT -source 10.10.10.0/24 #' $FW
refute "firewall: no confirmation after enabling" answer 'y\n' 22-enable-firewall.sh
check "firewall: ... switches it off again" grep -qx 'enable: 0' $FW
mkfifo /tmp/in; bash 22-enable-firewall.sh </tmp/in >/tmp/fw.out 2>&1 & P=$!
exec 7>/tmp/in; echo y >&7
for _ in $(seq 100); do grep -q 'pick it up' /tmp/fw.out && break; command -p sleep 0.1; done
check "firewall: on while it waits for the answer" grep -qx 'enable: 1' $FW
kill -HUP $P; wait $P; exec 7>&-
check "firewall: a dropped connection switches it off" grep -qx 'enable: 0' $FW
check "firewall: confirmed" answer 'y\ny\n' 22-enable-firewall.sh
check "firewall: ... stays on" grep -qx 'enable: 1' $FW
check "firewall: re-run is harmless" bash 22-enable-firewall.sh
rm $FW; echo 'CEPH_IPS=(); CEPH_NETWORK=10.0.0.0/24' > cluster.local.env
refute "firewall: written without a mesh" answer 'n\n' 22-enable-firewall.sh
refute "firewall: ... does not open everything to the LAN" grep -q '^IN ACCEPT -source 10.0.0.0/24 #' $FW
rm cluster.local.env

# ── 23 ──
stub wget <<<'[ "$FAIL_ON" != wget ] || exit 4; while [ $# -gt 0 ]; do [ "$1" = -O ] && echo key > "$2"; shift; done'
stub redis-cli <<'S'
case "$1" in get) cat /tmp/redis-$2 2>/dev/null ;; set) echo "$3" > /tmp/redis-$2 ;; esac
exit 0
S
refute "ntopng: stops when the key cannot be downloaded" env FAIL_ON=wget bash 23-install-ntopng.sh
refute "ntopng: ... without leaving a broken apt source" test -e /etc/apt/sources.list.d/ntop.list
refute "ntopng: a service that does not start fails" env FAIL_ON='is-active.*ntopng' bash 23-install-ntopng.sh
check "ntopng: ... but the new password was shown" said 'Login: admin / [A-Za-z0-9]{16}'
rm /tmp/redis-*
check "ntopng: installs" bash 23-install-ntopng.sh
check "ntopng: from the ntop.org repository" grep -q '^deb .*packages.ntop.org/apt-stable/trixie/ x64/$' /etc/apt/sources.list.d/ntop.list
C=/etc/ntopng/ntopng.conf.d/homelab.conf
check "ntopng: watches the bridge, listens on the LAN address" bash -c "grep -qx -- '-i=vmbr0' $C && grep -qx -- '-w=10.0.0.11:3000' $C"
refute "ntopng: login stays required" grep -qE '^(-l|--disable-login)' $C
refute "ntopng: no kernel module" called 'apt-get .*dkms'
check "ntopng: a random admin password was set" bash -c '[ -s /tmp/redis-ntopng.user.admin.password ] && [ "$(cat /tmp/redis-ntopng.user.admin.password)" != 21232f297a57a5a743894a0e4a801fc3 ]'
cp /tmp/redis-ntopng.user.admin.password /tmp/pw1
check "ntopng: re-run" bash 23-install-ntopng.sh
check "ntopng: ... keeps the password" cmp /tmp/pw1 /tmp/redis-ntopng.user.admin.password
finish

#!/usr/bin/env bash
# The maintenance agent: its own unit tests, then the container and accounts.
source /repo/tests/lib.sh
fake_cluster
echo CA > /etc/pve/pve-root-ca.pem
check "agent unit tests" python3 /root/servarr/aiops/test_aiops.py
touch /etc/pve/nodes/node2/lxc/106.conf
rm -f /tmp/stubs/pveum /tmp/stubs/pct
cat > /tmp/stubs/pveum <<'S'
#!/usr/bin/env bash
echo "$FAKE_NODE pveum $*" >> "$CALLS"
case "$*" in
  "user list"*) cat /tmp/users 2>/dev/null; true ;;
  "user token list"*) cat /tmp/tokens 2>/dev/null; true ;;
  "user add"*) echo "\"$3\"" >> /tmp/users ;;
  "user token add"*) echo "\"$5\"" >> /tmp/tokens; echo "{\"full-tokenid\":\"$4!$5\",\"value\":\"secret\"}" ;;
esac
S
cat > /tmp/stubs/ssh <<'S'
#!/usr/bin/env bash
echo "$FAKE_NODE ssh $*" >> "$CALLS"
case "$*" in *aiops.token*) [[ -z "${NO_NTFY:-}" ]] && echo tk_x ;; *LLAMA_KEY*) [[ -z "${NO_AI:-}" ]] && echo key ;; esac
S
# keep what is pushed, answer "test -s" from it
sed -i 's|^case "$verb" in$|&\n    push) if [[ "$me" == pct ]]; then mkdir -p "/tmp/ct/$(dirname "$4")"; cp "$3" "/tmp/ct/$4"; fi ;;\n    exec) shift 3; [[ "$1 $2" == "test -s" ]] \&\& { test -s "/tmp/ct/$3"; exit; }; [[ "$1 $2" == "rm -f" ]] \&\& rm -f "/tmp/ct/$3"; exit 0 ;;|' /tmp/stubs/qm
ln -s qm /tmp/stubs/pct
export OUT_pveam="system debian-13-standard_13.1-2_amd64.tar.zst
system debian-13-standard_13.1-2_arm64.tar.zst"
C=/tmp/ct

check "other nodes leave it alone" env FAKE_NODE=node2 bash 18-create-aiops-lxc.sh
refute "nothing created there" called 'pct create'
chmod +x /tmp/stubs/*
check "node1 creates it" bash 18-create-aiops-lxc.sh
check "unprivileged, starts with the node" called 'pct create 109.*--unprivileged 1.*--onboot 1'
check "every token in the config was filled in" bash -c "! grep -E '@[A-Z_]+@' $C/root/aiops.conf"
check "config has all nodes" grep -q '^hosts = 10.0.0.11 10.0.0.12 10.0.0.13' $C/root/aiops.conf
check "config parses, with services and no action guests lost" python3 -c "
import configparser; c=configparser.ConfigParser(interpolation=None); c.read('$C/root/aiops.conf')
assert len(c['services'])==9 and '202' not in c['actions']['allowed_guests']"
check "read-only role for user and token" called "acl modify / --tokens aiops@pve!collector --roles PVEAuditor"
check "collector token stored" grep -qx 'aiops@pve!collector=secret' $C/etc/aiops/collector.token
check "ntfy and model keys fetched" test -s $C/etc/aiops/ntfy.token -a -s $C/etc/aiops/model.key
refute "no action account in phase 1" called 'aiops-exec'
refute "no action token in phase 1" test -e $C/etc/aiops/executor.token

: > "$CALLS"
check "re-run keeps the token" bash 18-create-aiops-lxc.sh
refute "no new token" called 'token add'
touch /etc/pve/nodes/node3/qemu-server/{207,213}.conf; rm /tmp/tokens
check "restored into a new cluster, which does not know the token" bash 18-create-aiops-lxc.sh
check "makes a new one" called 'user token add aiops@pve collector'
check "it watches the AI server and the card that exist now, and no others" python3 -c "
import configparser; c=configparser.ConfigParser(interpolation=None); c.read('$C/root/aiops.conf'); s=dict(c['services'])
assert s['ai'] == '207 http://10.0.0.27:8080/health' and s['gpu3'] == '213 http://10.0.0.18:8080/health' and len(s) == 11, s"
rm /etc/pve/nodes/node3/qemu-server/{207,213}.conf
refute "phase 2 needs a yes" bash -c 'echo n | bash 18-create-aiops-lxc.sh --enable-actions'
refute "nothing granted" called 'aiops-exec'
check "phase 2" bash -c 'echo y | bash 18-create-aiops-lxc.sh --enable-actions'
check "rights only on listed guests" called 'acl modify /vms/101 --tokens aiops-exec@pve!approve --roles AiopsGuest'
refute "never on everything" called 'acl modify (/|/vms) --(users|tokens) aiops-exec'
refute "never on cloud-data" called 'acl modify /vms/202'
check "action token stored" test -s $C/etc/aiops/executor.token
refute "no rights on storage that it does not need" called 'role add AiopsBackup.*Audit'
sed -i 's/^AIOPS_ALLOWED_GUESTS=.*/AIOPS_ALLOWED_GUESTS="104"/' cluster.env; : > "$CALLS"
check "shorter guest list" bash -c 'echo y | bash 18-create-aiops-lxc.sh --enable-actions'
check "old rights are dropped before new ones" bash -c "grep -E 'user delete aiops-exec|acl modify /vms' $CALLS | head -1 | grep -q 'user delete'"
refute "removed guest gets none" called 'acl modify /vms/101'
check "phase 2 off again" bash 18-create-aiops-lxc.sh --disable-actions
refute "action token gone" test -e $C/etc/aiops/executor.token
check "account gone" called 'user delete aiops-exec@pve'

rm -rf $C /etc/pve/nodes/node1/lxc/109.conf
check "works before ntfy and the AI exist" env NO_AI=1 NO_NTFY=1 bash 18-create-aiops-lxc.sh
check "and says what is missing" said 'no key from the AI server'
refute "bad argument" bash 18-create-aiops-lxc.sh --yolo
check "uses the amd64 template" called 'pct create 109 local:vztmpl/debian-13-standard_13.1-2_amd64'
check "installs where pct exec finds it" grep -q '/usr/bin/aiops$' /repo/scripts/core/provision-aiops.sh

echo 'tags: provisioning' >> /etc/pve/nodes/node1/lxc/109.conf; : > "$CALLS"
check "a half-finished set-up continues" bash 18-create-aiops-lxc.sh
refute "without a second container" called 'pct create'
refute "and is marked finished" grep -q provisioning /etc/pve/nodes/node1/lxc/109.conf
finish

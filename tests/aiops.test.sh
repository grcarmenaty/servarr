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
case "$*" in *.token*) [[ -z "${NO_NTFY:-}" ]] && echo tk_x ;; *LLAMA_KEY*|*DECIDER_KEY*) [[ -z "${NO_AI:-}" ]] && echo key ;; *feed.key*) [[ -z "${NO_FEED:-}" ]] && echo feedkey ;; esac
S
# keep what is pushed, answer "test -s" from it
sed -i 's|^case "$verb" in$|&\n    push) if [[ "$me" == pct ]]; then mkdir -p "/tmp/ct/$(dirname "$4")"; cp "$3" "/tmp/ct/$4"; fi ;;\n    exec) shift 3; [[ "$1 $2" == "test -s" ]] \&\& { test -s "/tmp/ct/$3"; exit; }; [[ "$1 $2" == "rm -f" ]] \&\& { for f in "${@:3}"; do rm -f "/tmp/ct/$f"; done; }; [[ "$1" == cat ]] \&\& { cat "/tmp/ct/$2"; exit; }; [[ "$1 $2" == "aiops ready" ]] \&\& exit "${NOT_READY:-0}"; exit 0 ;;|' /tmp/stubs/qm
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
check "keys for decisions and buttons too" test -s $C/etc/aiops/decider.key -a -s $C/etc/aiops/ntfy-exec.token -a -s $C/etc/aiops/ntfy-button.token
check "the report's user cannot read the button keys" called 'exec 109 -- chown aiops-exec:aiops-exec /etc/aiops/ntfy-button.token'
check "all programs are copied" test -s $C/root/decide.py -a -s $C/root/cases.json
check "decisions run, and the buttons are heard" called 'systemctl (enable --now|restart) .*(aiops-decide.timer|aiops-listen)'
refute "it starts at stage 0" test -e $C/etc/aiops/stage
conf() { python3 -c "
import configparser; c=configparser.ConfigParser(interpolation=None); c.read('$C/root/aiops.conf'); $1"; }
check "without Wazuh there is no feed" conf "assert c['security']['url'] == ''"
check "the guard knows every machine by name and address" conf "
m = c['machines']; assert m['node1'].startswith('0 10.0.0.11,10.10.10.11 ') and m['servarr'].startswith('200 10.0.0.20 ') and m['adguard2'].startswith('105 10.0.0.9 ') and len(m) == 22, (len(m), dict(m))"
touch /etc/pve/nodes/node3/qemu-server/206.conf
check "with a Wazuh server" bash 18-create-aiops-lxc.sh
check "it reads the feed" conf "assert c['security']['url'] == 'http://10.0.0.26:8083/alerts' and c['security']['vpn_ip'] == '10.0.0.7' and '202' in c['security']['isolate_guests']"
check "with its key, for one user only" called 'chown aiops-exec:aiops-exec /etc/aiops/feed.key'
check "without a key it goes on and says what to do" env NO_FEED=1 bash 18-create-aiops-lxc.sh
check "namely" said "deploy-guest.sh wazuh"
check "nobody may unplug DNS, ntfy, the VPN or this agent" conf "assert not set(c['security']['isolate_guests'].split()) & {'101','103','105','106','109'}"
touch /etc/pve/nodes/node3/lxc/108.conf
check "an AI server that is a container" bash 18-create-aiops-lxc.sh
check "is known by its own number" conf "assert c['machines']['ai'].startswith('108 ') and '108' in c['security']['isolate_guests'].split() and '207' not in c['security']['isolate_guests']"
rm /etc/pve/nodes/node3/lxc/108.conf /etc/pve/nodes/node3/qemu-server/206.conf
refute "no action account in phase 1" called 'aiops-exec@pve'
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
refute "nothing granted" called 'aiops-exec@pve'
check "phase 2" bash -c 'echo y | bash 18-create-aiops-lxc.sh --enable-actions'
check "rights only on listed guests" called 'acl modify /vms/101 --tokens aiops-exec@pve!approve --roles AiopsGuest'
refute "never on everything" called 'acl modify (/|/vms) --(users|tokens) aiops-exec'
refute "never the right to start, stop or restore cloud-data" called 'acl modify /vms/202 .*(AiopsGuest|AiopsBackup)'
check "only to unplug it" called 'acl modify /vms/202 --tokens aiops-exec@pve!approve --roles AiopsNetwork'
check "with the right on the bridge that Proxmox wants for it" called 'acl modify /sdn/zones/localnetwork/vmbr0 --tokens aiops-exec@pve!approve --roles AiopsBridge'
check "a role that can do nothing else" called 'role add AiopsNetwork --privs VM.Audit VM.Config.Network$'
check "action token stored" test -s $C/etc/aiops/executor.token
refute "no rights on storage that it does not need" called 'role add AiopsBackup.*Audit'
sed -i 's/^AIOPS_ALLOWED_GUESTS=.*/AIOPS_ALLOWED_GUESTS="104"/' cluster.env; : > "$CALLS"
check "shorter guest list" bash -c 'echo y | bash 18-create-aiops-lxc.sh --enable-actions'
check "old rights are dropped before new ones" bash -c "grep -E 'user delete aiops-exec|acl modify /vms' $CALLS | head -1 | grep -q 'user delete'"
refute "removed guest gets none" called 'acl modify /vms/101'

echo "== stages"
check "at stage 0 only root can read the action key" called 'chown root:root /etc/aiops/executor.token'
refute "a stage that is not ready stays off" bash -c 'yes | NOT_READY=1 bash 18-create-aiops-lxc.sh --stage 1'
refute "also without a trace" test -e $C/etc/aiops/stage
refute "it needs a yes" bash -c 'echo n | bash 18-create-aiops-lxc.sh --stage 1'
refute "still off" test -e $C/etc/aiops/stage
for bad in "--stage" "--stage 3" "--stage 1 now" "--stage=1"; do refute "refuses '$bad'" bash 18-create-aiops-lxc.sh $bad; done
: > "$CALLS"
check "stage 1" bash -c 'echo y | bash 18-create-aiops-lxc.sh --stage 1'
check "is written down" grep -qx 1 $C/etc/aiops/stage
check "now its own user can read the action key" called 'chown root:aiops-exec /etc/aiops/executor.token'
: > "$CALLS"
check "an ordinary re-run" bash 18-create-aiops-lxc.sh
check "keeps the stage" grep -qx 1 $C/etc/aiops/stage
check "and the key's owner" called 'chown root:aiops-exec /etc/aiops/executor.token'
sed -i 's/^AIOPS_ALLOWED_GUESTS=.*/AIOPS_ALLOWED_GUESTS="104 105"/' cluster.env; : > "$CALLS"
check "a longer guest list" bash -c 'echo y | bash 18-create-aiops-lxc.sh'
check "brings the rights in Proxmox along" called 'acl modify /vms/105 --tokens aiops-exec@pve'
: > "$CALLS"; check "the next run" bash 18-create-aiops-lxc.sh
check "watching starts before any question" bash -c "[[ \$(grep -n 'aiops-decide.timer' 18-create-aiops-lxc.sh | cut -d: -f1) -lt \$(grep -n '^ask_actions()' 18-create-aiops-lxc.sh | cut -d: -f1) ]]"
mv /tmp/tokens /tmp/tokens.old; grep -v approve /tmp/tokens.old > /tmp/tokens; : > "$CALLS"
check "restored into a new cluster, answered with no: goes on" bash -c 'echo n | bash 18-create-aiops-lxc.sh'
check "but says so" said 'Rights not renewed'
check "answered with yes" bash -c 'echo y | bash 18-create-aiops-lxc.sh'
check "it gets a new key" called 'user token add aiops-exec@pve approve'
: > "$CALLS"
refute "leaves them alone" called 'acl modify /vms'
for mode in "--stage 0" --disable-actions "--stage 2"; do
    mv /etc/pve/nodes/node1/lxc/109.conf /etc/pve/nodes/node2/lxc/
    refute "on the wrong node, $mode is an error" bash 18-create-aiops-lxc.sh $mode
    check "that says where to go" said 'runs on node2 now'
    mv /etc/pve/nodes/node2/lxc/109.conf /etc/pve/nodes/node1/lxc/
done
: > "$CALLS"
check "back to stage 0 asks nothing" bash -c 'bash 18-create-aiops-lxc.sh --stage 0 </dev/null'
refute "the stage is gone" test -e $C/etc/aiops/stage
check "and the key is root's again" called 'chown root:root /etc/aiops/executor.token'
echo 2 > $C/etc/aiops/stage
: > "$CALLS"
check "actions off again, with the internet down" env FAIL_ON='exec 109 .*(debian|provision)' bash 18-create-aiops-lxc.sh --disable-actions
refute "it does not even try to update" called 'provision'
refute "that ends every stage" test -e $C/etc/aiops/stage

echo "== reminders"
sed -i 's/^AIOPS_REMINDERS=.*/AIOPS_REMINDERS="Proton VPN key = 2027-11-30; bank = 2027-04-02"/' cluster.env
check "reminders" bash 18-create-aiops-lxc.sh
check "end up in the config" python3 -c "
import configparser; c=configparser.ConfigParser(interpolation=None); c.read('$C/root/aiops.conf')
assert dict(c['reminders']) == {'proton vpn key': '2027-11-30', 'bank': '2027-04-02'}; assert c['autonomy']['reply_url'] == 'http://ntfy.home.lan/cluster-reply'"
sed -i 's/^AIOPS_REMINDERS=.*/AIOPS_REMINDERS="bank = next spring"/' cluster.env
refute "a date it cannot read is an error" bash 18-create-aiops-lxc.sh
sed -i 's/^AIOPS_REMINDERS=.*/AIOPS_REMINDERS=""/' cluster.env
refute "action token gone" test -e $C/etc/aiops/executor.token
check "account gone" called 'user delete aiops-exec@pve'

rm -rf $C /etc/pve/nodes/node1/lxc/109.conf
check "works before ntfy and the AI exist" env NO_AI=1 NO_NTFY=1 bash 18-create-aiops-lxc.sh
check "and says what is missing" said 'no key from the AI server'
refute "bad argument" bash 18-create-aiops-lxc.sh --yolo
check "uses the amd64 template" called 'pct create 109 local:vztmpl/debian-13-standard_13.1-2_amd64'
check "installs where pct exec finds it" grep -q ' /usr/bin/aiops$' /repo/scripts/core/provision-aiops.sh

echo 'tags: provisioning' >> /etc/pve/nodes/node1/lxc/109.conf; : > "$CALLS"
check "a half-finished set-up continues" bash 18-create-aiops-lxc.sh
refute "without a second container" called 'pct create'
refute "and is marked finished" grep -q provisioning /etc/pve/nodes/node1/lxc/109.conf
finish

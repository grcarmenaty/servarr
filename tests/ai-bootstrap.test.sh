#!/usr/bin/env bash
# ai/bootstrap.sh: the front, and a GPU worker with driver, reboot and heat guard.
source /repo/tests/lib.sh
useradd -m cloud; cd /root/servarr/ai || exit 1; cp ../scripts/guest-lib.sh .
sed -i 's/^ID=.*/ID=ubuntu/' /etc/os-release
mkdir -p /proc-fake /var/lib /etc/apt/preferences.d; echo boot1 > /tmp/boot
sed -i 's#/proc/sys/kernel/random/boot_id#/tmp/boot#g; s#/proc/meminfo#/tmp/meminfo#' bootstrap.sh
echo 'MemTotal: 14500000 kB' > /tmp/meminfo
printf '#!/bin/sh\necho "fetch $*" >> $CALLS\n' > fetch-models.sh
site() { printf 'DOMAIN=home.lan\nTIMEZONE=Europe/Madrid\nGPU_MODEL=%s\nGUEST_NAME=%s\n' "${2:-}" "$1" > site.env; }
for c in python3 docker timedatectl cloud-init nvidia-ctk mountpoint blkid usermod; do ln -sf _record /tmp/stubs/$c; done
printf '#!/bin/sh\n[ -e /tmp/driver-works ] && echo "Tesla P40, 24576 MiB, 580"\n' > /tmp/stubs/nvidia-smi
chmod +x /tmp/stubs/*; touch /etc/fstab; mknod /tmp/blk b 7 99 2>/dev/null
export SUDO_USER=cloud OUT_blkid=uuid1 DATA_DISK=/tmp/blk
boot() { bash bootstrap.sh; }

site ai
check "the front" boot
check "it runs the front's stack" grep -qx COMPOSE_FILE=docker-compose.yml .env
check "a key for each of the four clients" test "$(sort -u secrets/llama_keys | grep -cE '^[0-9a-f]{48}$')" -eq 4
check "the router's key is one of them" grep -qxF "$(sed -n 's/^LLAMA_KEY_ROUTER=//p' .env)" secrets/llama_keys
check "keys are private" test "$(stat -c %a secrets/llama_keys)" = 600
check "fetches the small model" called 'fetch cpu-small'
check "and runs it" grep -qx CPU_MODEL=cpu-small .env
echo AI_CPU_MODEL=big >> site.env
refute "the big one needs more memory than this" boot
check "and says how to give it" said 'qm set'
echo 'MemTotal: 24000000 kB' > /tmp/meminfo; : > "$CALLS"
check "with enough of it" boot
check "it is fetched" called 'fetch cpu-big'
check "and runs" grep -qx CPU_MODEL=cpu-big .env
check "every model of the list has its settings" bash -c 'awk "\$1 == \"front\" {print \$2, \$5}" models.tsv | while read -r n f; do grep -qx "LLAMA_ARG_MODEL=/models/$f" "models/$n.env" || exit 1; done'
sed -i /AI_CPU_MODEL/d site.env
check "and the decision model" called 'fetch decider'
check "which has a key of its own" grep -qxF "$(sed -n 's/^DECIDER_KEY=//p' .env)" secrets/decider_keys
refute "that does not open the chat models" grep -qxF "$(cat secrets/decider_keys)" secrets/llama_keys
check "its name carries the checksum of its file" bash -c 'sha="$(awk "\$2 == \"decider\" {print \$7}" models.tsv)"; [[ ${#sha} == 64 ]] && grep -qx "LLAMA_ARG_ALIAS=.*-${sha:0:8}" models/decider.env'
k="$(cat secrets/llama_keys)"
sum() { grep '^ROUTER_CONFIG_SUM=' .env; }
s1="$(sum)"; boot >/dev/null 2>&1
check "same settings, same checksum: nothing restarts" test "$(sum)" = "$s1"
echo '# edited' >> haproxy.cfg; boot >/dev/null 2>&1
check "an edited router config restarts the router" test "$(sum)" != "$s1"
check "compose uses the checksums" test "$(grep -c '_CONFIG_SUM' docker-compose.yml)" -eq 3
old="$(grep '^LLAMA_KEY_' .env)"; s1="$(grep '^LLAMA_CONFIG_SUM=' .env)"
sed -i '/^LLAMA_KEY_AIOPS=/d' .env; : > "$CALLS"; boot >/dev/null 2>&1
keys="$(grep '^LLAMA_KEY_' .env)"
check "a deleted key is made new, the other three stay" test "$(sort <(echo "$old") <(echo "$keys") | uniq -d | wc -l)" -eq 3 -a "$(wc -l <<<"$keys")" -eq 4
check "and the model server restarts with it" test "$(grep '^LLAMA_CONFIG_SUM=' .env)" != "$s1"
check "images of old versions are removed" called 'docker image prune -af'
k="$(cat secrets/llama_keys)"

# Open WebUI keeps its own copy of the key
cat > /tmp/db.py <<'P'
import json, sqlite3, sys
c = sqlite3.connect("/tmp/webui.db")
if sys.argv[1:]:
    c.execute("CREATE TABLE config (key TEXT PRIMARY KEY, value JSON)")
    c.executemany("INSERT INTO config VALUES (?, ?)", [("openai.api_keys", '["old", "mine", "old"]'), ("openai.api_base_urls",
        '["http://router:8080/v1", "http://example.org/v1", "http://127.0.0.1:8081/v1"]')]); c.commit()
print(",".join(json.loads(c.execute("SELECT value FROM config WHERE key = 'openai.api_keys'").fetchone()[0])))
P
/usr/bin/python3 /tmp/db.py new >/dev/null; /usr/bin/python3 webui-key.py /tmp/webui.db NEW >/dev/null
check "a new key replaces the router's, not a person's own" test "$(/usr/bin/python3 /tmp/db.py)" = NEW,mine,NEW
check "no database yet: nothing to do" /usr/bin/python3 webui-key.py /tmp/none.db NEW
check "the front does this on every deploy" called 'python3 webui-key.py /opt/ai/open-webui/webui.db [0-9a-f]{48}'

rm .env; site gpu2 local-main
refute "a worker without a card stops" boot
check "and says what to run" said 27-add-p40
export FAKE_GPU=p40
boot >/dev/null 2>&1; rc=$?
check "asks for a reboot after the driver" test $rc -eq 75
check "installed the 580 packages" called 'install.*linux-modules-nvidia-580-server-generic'
pin="$(sed -n 's#^Package: /\([^ ]*\)/ .*#\1#p' /etc/apt/preferences.d/nvidia-580)"
check "open drivers, which do not know the P40, are blocked" grep -q 'nvidia\.\*-open' /etc/apt/preferences.d/nvidia-580
check "the pin blocks newer drivers" bash -c "printf '%s\n' nvidia-utils-590-server libnvidia-gl-615 | grep -cE '$pin' | grep -qx 2"
refute "but not our own, whose name also holds a 6.8 kernel" bash -c "echo linux-modules-nvidia-580-server-6.8.0-163-generic | grep -E '$pin'"
echo boot2 > /tmp/boot; boot > /tmp/out 2>&1; rc=$?
check "driver still dead after the reboot: stops, no loop" test $rc -eq 1
printf '#!/bin/sh\n[ -e /tmp/mismatch ] && { echo "Failed to initialize NVML: Driver/library version mismatch"; exit 18; }\n[ -e /tmp/driver-works ] && echo "Tesla P40, 24576 MiB, 580"\n' > /tmp/stubs/nvidia-smi
touch /tmp/mismatch; boot >/dev/null 2>&1; rc=$?
check "the driver was updated under the running module: asks for a reboot" test $rc -eq 75
rm -f /run/reboot-required; hook="$(sed -n 's/^DPkg::Post-Invoke { "\(.*\)"; };$/\1/p' /etc/apt/apt.conf.d/52gpu-worker)"
sh -c "$hook"; check "an automatic driver update requests one too" test -e /run/reboot-required
rm -f /tmp/mismatch /run/reboot-required; sh -c "$hook"; refute "other updates do not" test -e /run/reboot-required
check "apt accepts the setting" bash -c "apt-config dump | grep -q 'Automatic-Reboot \"true\"'"
touch /tmp/driver-works
refute "driver works, but no keys from the front: stops" boot
check "and says so" said 'deploy the AI front'
echo "$keys" >> site.env
check "with the keys: finishes" boot
check "it runs only the model server" grep -qx COMPOSE_FILE=docker-compose.gpu.yml .env
check "it tests the disk under the lookup table" called 'python3 table-speed.py'
site gpu2 nonsense; echo "$keys" >> site.env
refute "an unknown model stops" boot
site gpu2 local-dense; echo "$keys" >> site.env; : > "$CALLS"
check "the dense model" boot
check "is fetched" called 'fetch local-dense'
refute "and needs no disk test" called table-speed
check "power limit service" grep -q 'nvidia-smi -pl 150' /etc/systemd/system/gpu-power-limit.service
check "the limit survives a restart of the model server" grep -q 'nvidia-smi -pm 1' /etc/systemd/system/gpu-power-limit.service
# After=multi-user.target made a loop with low-idle-power.sh: systemd then left one of the two out
refute "and does not wait for the end of the boot" grep -q 'After=multi-user' /etc/systemd/system/gpu-power-limit.service
check "same keys as before" test "$(cat secrets/llama_keys)" = "$k"

# ── heat guard ────────────────────────────────────────────────────────────
printf '#!/bin/sh\ncat /tmp/temp\n' > /tmp/stubs/nvidia-smi; : > "$CALLS"
# a container that is up or not, as /tmp/up says
rm /tmp/stubs/docker; cat > /tmp/stubs/docker <<'D'
#!/bin/sh
echo "docker $*" >> "$CALLS"
case "$*" in "compose ps"*) if [ -e /tmp/up ]; then echo id; fi ;; "compose stop"*) rm -f /tmp/up ;; "compose start"*) touch /tmp/up ;; esac
D
chmod +x /tmp/stubs/docker; touch /tmp/up
export FLAG=/tmp/guard PAUSE=0.1
guard() { echo "$1" > /tmp/temp; timeout 0.6 bash gpu-guard.sh >/tmp/g.out 2>&1; true; }
guard 70; refute "70 C: nothing happens" called compose
guard 90; check "90 C: stops the model" called 'docker compose stop'
check "once" test "$(grep -c 'compose stop' "$CALLS")" -eq 1
guard 75; refute "75 C: stays off" called 'compose start'
touch /tmp/up; : > "$CALLS"; guard 90; check "started by a deploy while hot: stopped again" called 'docker compose stop'
sed -i 's/"compose start"\*) /&[ -e \/tmp\/broken ] \&\& exit 1; /' /tmp/stubs/docker; touch /tmp/broken
guard 60; check "60 C, but Docker is not ready: tries again later" test -e /tmp/guard; rm /tmp/broken
guard 60; check "60 C: starts it again" called 'docker compose start'
: > "$CALLS"; guard "N/A"; refute "an unreadable temperature changes nothing" called compose
finish

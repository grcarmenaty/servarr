#!/usr/bin/env bash
# ai/bootstrap.sh: driver install, one reboot, no reboot loop, profiles.
source /repo/tests/lib.sh
useradd -m cloud; cd /root/servarr/ai || exit 1; cp ../scripts/guest-lib.sh .
sed -i 's/^ID=.*/ID=ubuntu/' /etc/os-release
mkdir -p /proc-fake /var/lib /etc/apt/preferences.d; echo boot1 > /tmp/boot
sed -i 's#/proc/sys/kernel/random/boot_id#/tmp/boot#g' bootstrap.sh
printf '#!/bin/sh\necho "fetch $*" >> $CALLS\n' > fetch-models.sh
site() { printf 'DOMAIN=home.lan\nTIMEZONE=Europe/Madrid\nAI_PROFILE=%s\n' "$1" > site.env; }
for c in docker timedatectl cloud-init nvidia-ctk mountpoint blkid usermod; do ln -sf _record /tmp/stubs/$c; done
printf '#!/bin/sh\n[ -e /tmp/driver-works ] && echo "Tesla P40, 24576 MiB, 580"\n' > /tmp/stubs/nvidia-smi
chmod +x /tmp/stubs/*; touch /etc/fstab; mknod /tmp/blk b 7 99 2>/dev/null
export SUDO_USER=cloud OUT_blkid=uuid1 DATA_DISK=/tmp/blk
boot() { bash bootstrap.sh; }

site cpu
check "cpu profile" boot
check "no GPU overlay" grep -qx COMPOSE_FILE=docker-compose.yml .env
check "three keys for three clients" test "$(sort -u secrets/llama_keys | grep -cE '^[0-9a-f]{48}$')" -eq 3
check "keys are private" test "$(stat -c %a secrets/llama_keys)" = 600
check "fetches the model" called 'fetch local-main'
k="$(cat secrets/llama_keys)"
sum() { grep '^LLAMA_CONFIG_SUM=' .env; }
s1="$(sum)"; boot >/dev/null 2>&1
check "same preset, same checksum: the model server keeps running" test "$(sum)" = "$s1"
echo '; edited' >> presets/cpu.ini; boot >/dev/null 2>&1
check "an edited preset changes it, so compose restarts the server" test "$(sum)" != "$s1"
check "compose uses the checksum" grep -q 'LLAMA_CONFIG_SUM' docker-compose.yml

site p40
refute "p40 without a card stops" boot
check "and says what to run" said 16-create-ai-vm
export FAKE_GPU=p40
boot >/dev/null 2>&1; rc=$?
check "asks for a reboot after the driver" test $rc -eq 75
check "installed the 580 packages" called 'install.*linux-modules-nvidia-580-server-generic'
pin="$(sed -n 's#^Package: /\(.*\)/$#\1#p' /etc/apt/preferences.d/nvidia-580)"
check "the pin blocks newer drivers" bash -c "printf '%s\n' nvidia-utils-590-server libnvidia-gl-615 | grep -cE '$pin' | grep -qx 2"
refute "but not our own, whose name also holds a 6.8 kernel" bash -c "echo linux-modules-nvidia-580-server-6.8.0-163-generic | grep -E '$pin'"
echo boot2 > /tmp/boot; boot > /tmp/out 2>&1; rc=$?
check "driver still dead after the reboot: stops, no loop" test $rc -eq 1
touch /tmp/driver-works
check "driver works: finishes" boot
check "GPU overlay is on for every compose command" grep -qx COMPOSE_FILE=docker-compose.yml:docker-compose.gpu.yml .env
check "power limit service" grep -q 'nvidia-smi -pl 150' /etc/systemd/system/gpu-power-limit.service
check "the limit survives a restart of the model server" grep -q 'nvidia-smi -pm 1' /etc/systemd/system/gpu-power-limit.service
check "same keys as before" test "$(cat secrets/llama_keys)" = "$k"
finish

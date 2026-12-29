#!/usr/bin/env bash
# Set up the AI front ("ai") (docs/16) or a GPU worker ("gpu1", "gpu2", "gpu3", docs/18).
# Run through scripts/deploy-guest.sh, which also reboots the VM and calls this
# again when it exits with code 75. Safe to re-run.

cd "$(dirname "$0")" || exit 1
source ./guest-lib.sh
guest_init
env_init

GPU_PACKAGES=(linux-modules-nvidia-580-server-generic nvidia-headless-no-dkms-580-server
              nvidia-utils-580-server libnvidia-gl-580-server)

setup_gpu() {
    apt-get install -y -q pciutils
    [[ -n "$(lspci -d 10de:)" ]] || die "this VM has no NVIDIA card — run 27-add-p40.sh on its node"
    [[ "$(. /etc/os-release && echo "$ID")" == ubuntu ]] || die "a GPU worker needs the Ubuntu VM that 27-add-p40.sh creates"

    # 580 is the last driver for the P40. 590 and newer do not know it, and
    # neither do the "open" builds of any version.
    cat > /etc/apt/preferences.d/nvidia-580 <<'EOF'
Package: /nvidia.*-(59[0-9]|[6-9][0-9][0-9])(-|$)/ /nvidia.*-open(-|$)/
Pin: release *
Pin-Priority: -1
EOF
    # Security updates replace the driver's programs at once, but its kernel module only
    # at a reboot. Until then nvidia-smi fails: gpu-guard is blind, and the model cannot
    # be started again. So this VM reboots itself after such an update, in the early morning.
    cat > /etc/apt/apt.conf.d/52gpu-worker <<'EOF'
Unattended-Upgrade::Automatic-Reboot "true";
DPkg::Post-Invoke { "if timeout 20 nvidia-smi 2>&1 | grep -q mismatch; then touch /run/reboot-required; fi"; };
EOF
    if grep -q mismatch <<<"$(nvidia-smi 2>&1 || true)"; then exit "$REBOOT_NEEDED"; fi
    if ! nvidia-smi >/dev/null 2>&1; then
        if [[ -f /var/lib/ai-driver-installed && "$(cat /var/lib/ai-driver-installed)" != "$(cat /proc/sys/kernel/random/boot_id)" ]]; then
            dmesg | grep -iE 'nvidia|nvrm' | tail -15 >&2 || true
            die "the NVIDIA driver is installed and the VM was rebooted, but nvidia-smi still fails (messages above; docs/18, Afterwards)"
        fi
        log "Installing the NVIDIA 580 driver and the kernel it was built for"
        apt-get -y -q full-upgrade
        apt-get install -y -q --no-install-recommends "${GPU_PACKAGES[@]}"
        cat /proc/sys/kernel/random/boot_id > /var/lib/ai-driver-installed
        exit "$REBOOT_NEEDED"
    fi
    log "GPU: $(nvidia-smi --query-gpu=name,memory.total,driver_version --format=csv,noheader)"

    if ! command -v nvidia-ctk >/dev/null; then
        log "Installing the NVIDIA container toolkit"
        curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey \
            | gpg --batch --yes --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
        echo "deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://nvidia.github.io/libnvidia-container/stable/deb/amd64 /" \
            > /etc/apt/sources.list.d/nvidia-container-toolkit.list
        apt-get update -q
        apt-get install -y -q nvidia-container-toolkit
    fi
    nvidia-ctk runtime configure --runtime=docker
    systemctl restart docker

    # The P40 may draw 250 W. This cap costs little speed and much less heat.
    cat > /etc/systemd/system/gpu-power-limit.service <<'EOF'
[Unit]
Description=Limit the GPU to 150 W
After=nvidia-persistenced.service

[Service]
Type=oneshot
# Without persistence mode the limit is lost whenever the model server restarts.
ExecStart=/usr/bin/nvidia-smi -pm 1
ExecStart=/usr/bin/nvidia-smi -pl 150

[Install]
WantedBy=multi-user.target
EOF
    cat > /etc/systemd/system/gpu-guard.service <<EOF
[Unit]
Description=Stop the model when the GPU gets too hot
After=docker.service

[Service]
ExecStart=/bin/bash "${PWD}/gpu-guard.sh"
Restart=always

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now gpu-power-limit.service gpu-guard.service
    systemctl restart gpu-guard.service        # in case the script changed
}

install_docker
if [[ "$GUEST_NAME" == gpu* ]]; then
    [[ -f "models/${GPU_MODEL}.env" ]] || die "GPU_MODELS has '${GPU_MODEL}' for ${GUEST_NAME}, but there is no models/${GPU_MODEL}.env"
    env_set AI_ROLE gpu
    env_set COMPOSE_FILE docker-compose.gpu.yml
    model="$GPU_MODEL"
    setup_gpu
else
    env_set AI_ROLE front
    env_set COMPOSE_FILE docker-compose.yml
    model="cpu-${AI_CPU_MODEL:-small}"
    [[ -f "models/${model}.env" ]] || die "AI_CPU_MODEL is '${AI_CPU_MODEL:-}', but it must be big or small"
    # Too little memory does not fail, it crawls: the model would be read from the disk again for every word.
    if [[ "$model" == cpu-big ]] && (( $(awk '/^MemTotal/ {print int($2 / 1024)}' /proc/meminfo) < 21000 )); then
        die "the big model needs more memory than this machine has. On its node: qm set 207 --memory 23552, then shut it down and start it (docs/16)"
    fi
    env_set CPU_MODEL "$model"
    # The workers get these from here (deploy-guest.sh), so they are made once.
    for key in LLAMA_KEY_WEBUI LLAMA_KEY_AIOPS LLAMA_KEY_HASS LLAMA_KEY_ROUTER WEBUI_SECRET_KEY DECIDER_KEY; do env_secret "$key" 48; done
fi

setup_data_disk /mnt/models
mkdir -p /mnt/models/{gguf,whisper,piper} /opt/ai/open-webui
chown "$LOGIN_USER:$LOGIN_USER" /mnt/models/gguf

install -d -m 700 secrets
for key in LLAMA_KEY_WEBUI LLAMA_KEY_AIOPS LLAMA_KEY_HASS LLAMA_KEY_ROUTER; do
    [[ "$(env_get "$key")" =~ ^[0-9a-f]{48}$ ]] || die "${key} is missing in .env — deploy the AI front again, then this worker"
    env_get "$key"
done > secrets/llama_keys
chmod 600 secrets/llama_keys
env_set LLAMA_CONFIG_SUM "$(sha256sum < secrets/llama_keys | cut -c1-16)"
env_set ROUTER_CONFIG_SUM "$(sha256sum < haproxy.cfg | cut -c1-16)"
if [[ "$GUEST_NAME" != gpu* ]]; then
    python3 webui-key.py /opt/ai/open-webui/webui.db "$(env_get LLAMA_KEY_WEBUI)"
    env_get DECIDER_KEY > secrets/decider_keys
    chmod 600 secrets/decider_keys
    env_set DECIDER_CONFIG_SUM "$(cat secrets/decider_keys models/decider.env | sha256sum | cut -c1-16)"
    bash fetch-models.sh decider
fi

bash fetch-models.sh "$model"
if [[ "$GUEST_NAME" == gpu* && "$model" != local-dense ]]; then
    log "Can this disk keep up with the model's lookup table?"
    python3 table-speed.py /mnt/models/gguf || warn "see 'The disk under the lookup table' in docs/18"
fi
# The images of earlier versions, or a few updates fill the system disk. The running
# version stays: Docker keeps every image that a container uses.
docker image prune -af >/dev/null || warn "could not remove old images"
log "Bootstrap done"

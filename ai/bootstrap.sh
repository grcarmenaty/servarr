#!/usr/bin/env bash
# Set up the AI VM (docs/16). Run through scripts/deploy-guest.sh ai, which
# also reboots the VM and calls this again when it exits with code 75.
# Safe to re-run; re-run it after changing AI_PROFILE.

cd "$(dirname "$0")" || exit 1
source ./guest-lib.sh
guest_init
env_init

GPU_PACKAGES=(linux-modules-nvidia-580-server-generic nvidia-headless-no-dkms-580-server
              nvidia-utils-580-server libnvidia-gl-580-server)

setup_gpu() {
    apt-get install -y -q pciutils
    lspci -d 10de: | grep -q . || die "AI_PROFILE=${AI_PROFILE} but this VM has no NVIDIA card — on ${AI_PROFILE}'s node run 16-create-ai-vm.sh again"
    [[ "$(. /etc/os-release && echo "$ID")" == ubuntu ]] || die "the GPU profiles need the Ubuntu VM that 16-create-ai-vm.sh creates"

    # 580 is the last driver for these cards. 590 and newer do not know them.
    cat > /etc/apt/preferences.d/nvidia-580 <<'EOF'
Package: /nvidia.*-(59[0-9]|[6-9][0-9][0-9])(-|$)/
Pin: release *
Pin-Priority: -1
EOF
    if ! nvidia-smi >/dev/null 2>&1; then
        if [[ -f /var/lib/ai-driver-installed && "$(cat /var/lib/ai-driver-installed)" != "$(cat /proc/sys/kernel/random/boot_id)" ]]; then
            dmesg | grep -iE 'nvidia|nvrm' | tail -15 >&2 || true
            die "the NVIDIA driver is installed and the VM was rebooted, but nvidia-smi still fails (messages above; docs/16, Troubleshooting)"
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
    if [[ "$AI_PROFILE" == p40 ]]; then
        cat > /etc/systemd/system/gpu-power-limit.service <<'EOF'
[Unit]
Description=Limit the GPU to 150 W
After=multi-user.target

[Service]
Type=oneshot
# Without persistence mode the limit is lost whenever the model server restarts.
ExecStart=/usr/bin/nvidia-smi -pm 1
ExecStart=/usr/bin/nvidia-smi -pl 150

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable --now gpu-power-limit.service
    fi
}

install_docker
if [[ "$AI_PROFILE" == cpu ]]; then
    env_set COMPOSE_FILE docker-compose.yml
else
    setup_gpu
    env_set COMPOSE_FILE docker-compose.yml:docker-compose.gpu.yml
fi

setup_data_disk /mnt/models
mkdir -p /mnt/models/{gguf,whisper,piper} /opt/ai/open-webui
chown "$LOGIN_USER:$LOGIN_USER" /mnt/models/gguf

for key in LLAMA_KEY_WEBUI LLAMA_KEY_AIOPS LLAMA_KEY_HASS WEBUI_SECRET_KEY; do env_secret "$key" 48; done
install -d -m 700 secrets
printf '%s\n' "$(env_get LLAMA_KEY_WEBUI)" "$(env_get LLAMA_KEY_AIOPS)" "$(env_get LLAMA_KEY_HASS)" > secrets/llama_keys
chmod 600 secrets/llama_keys
env_set LLAMA_CONFIG_SUM "$(cat "presets/${AI_PROFILE}.ini" secrets/llama_keys | sha256sum | cut -c1-16)"

bash fetch-models.sh local-main
log "Bootstrap done"

#!/usr/bin/env bash
# Runs inside the AI LXC, started by 17-create-ai-lxc.sh. Installs the same
# software as the VM's compose file, natively. Safe to re-run.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
export PATH="/usr/local/bin:$PATH"      # "pct exec" leaves it out, and uv lives there
# Keep in step with ai/docker-compose.yml.
LLAMA_BUILD=b13642
WEBUI_VERSION=0.14.3
WHISPER_VERSION=3.13.0
PIPER_VERSION=2.5.7
log() { echo -e "\e[1;32m==>\e[0m $*"; }

apt-get update -q
apt-get install -y -q curl ca-certificates openssl ffmpeg libgomp1 haproxy unattended-upgrades

APP=/opt/ai
mkdir -p "$APP/secrets" /mnt/models/{gguf,whisper,piper}
tar -C "$APP" -xf /root/ai.tar
[[ -f "$APP/.env" ]] || (umask 077; echo "AI_ROLE=front" > "$APP/.env")
for key in LLAMA_KEY_WEBUI LLAMA_KEY_AIOPS LLAMA_KEY_HASS LLAMA_KEY_ROUTER WEBUI_SECRET_KEY DECIDER_KEY; do
    grep -q "^$key=" "$APP/.env" || echo "$key=$(openssl rand -hex 24)" >> "$APP/.env"
done
id -u llama >/dev/null 2>&1 || useradd --system --home-dir "$APP" --shell /usr/sbin/nologin llama
id -u webui >/dev/null 2>&1 || useradd --system --home-dir "$APP/open-webui" --shell /usr/sbin/nologin webui
id -u wyoming >/dev/null 2>&1 || useradd --system --home-dir /mnt/models --shell /usr/sbin/nologin wyoming

# ── llama-server ─────────────────────────────────────────────────────────
if [[ ! -x "$APP/llama-$LLAMA_BUILD/llama-server" ]]; then
    log "Installing llama.cpp $LLAMA_BUILD"
    tmp="$(mktemp -d)"
    curl -fsSL "https://github.com/ggml-org/llama.cpp/releases/download/$LLAMA_BUILD/llama-$LLAMA_BUILD-bin-ubuntu-x64.tar.gz" | tar -xz -C "$tmp"
    bin="$(dirname "$(find "$tmp" -name llama-server -type f | head -1)")"
    rm -rf "$APP/llama-$LLAMA_BUILD"
    mv "$bin" "$APP/llama-$LLAMA_BUILD"
    chmod 755 "$APP/llama-$LLAMA_BUILD"
    rm -rf "$tmp"
fi
sed 's|=/models/|=/mnt/models/gguf/|' "$APP/models/@CPU_MODEL@.env" > "$APP/llama.env"
sed 's|=/models/|=/mnt/models/gguf/|' "$APP/models/decider.env" > "$APP/decider.env"
sed -n 's/^LLAMA_KEY_[A-Z]*=//p' "$APP/.env" > "$APP/secrets/llama_keys"
sed -n 's/^DECIDER_KEY=//p' "$APP/.env" > "$APP/secrets/decider_keys"
chown -R llama:llama "$APP/secrets"
chmod 700 "$APP/secrets"
(cd "$APP" && bash fetch-models.sh @CPU_MODEL@ && bash fetch-models.sh decider)
cat > /etc/systemd/system/llama.service <<EOF
[Unit]
Description=llama.cpp model server (the small model on the CPU)
After=network-online.target
Wants=network-online.target

[Service]
User=llama
EnvironmentFile=$APP/llama.env
ExecStart=$APP/llama-$LLAMA_BUILD/llama-server --host 127.0.0.1 --port 8090 --api-key-file $APP/secrets/llama_keys
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

# ── the router: sends requests to a GPU worker that is ready, see haproxy.cfg ──
(umask 077; cat > /etc/default/haproxy <<EOF
LLAMA_KEY_ROUTER=$(sed -n 's/^LLAMA_KEY_ROUTER=//p' "$APP/.env")
GPU1_IP=@GPU1_IP@
GPU2_IP=@GPU2_IP@
GPU3_IP=@GPU3_IP@
CPU_LLAMA=127.0.0.1:8090
EOF
)
(set -a; . /etc/default/haproxy; haproxy -c -q -f "$APP/haproxy.cfg")
install -m 644 "$APP/haproxy.cfg" /etc/haproxy/haproxy.cfg

# ── Python programs: uv brings Python 3.12, Open WebUI does not run on 3.13 ──
if ! command -v uv >/dev/null; then
    curl -fsSL https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin INSTALLER_NO_MODIFY_PATH=1 sh
fi
export UV_PYTHON_INSTALL_DIR=/opt/uv-python UV_LINK_MODE=copy
venv() { # venv <name> <package==version>
    local dir="$APP/$1"
    if [[ "$(cat "$dir/.installed" 2>/dev/null)" == "$2" ]]; then return; fi
    log "Installing $2"
    [[ -x "$dir/venv/bin/python" ]] || uv venv --python 3.12 "$dir/venv"
    uv pip install --torch-backend cpu --python "$dir/venv/bin/python" "$2"
    echo "$2" > "$dir/.installed"
}
venv open-webui "open-webui==$WEBUI_VERSION"
venv whisper "wyoming-faster-whisper==$WHISPER_VERSION"
venv piper "wyoming-piper==$PIPER_VERSION"
# The decision model of the maintenance agent (docs/17), with a key of its own.
cat > /etc/systemd/system/decider.service <<EOF
[Unit]
Description=llama.cpp decision model (docs/17)
After=network-online.target
Wants=network-online.target

[Service]
User=llama
EnvironmentFile=$APP/decider.env
ExecStart=$APP/llama-$LLAMA_BUILD/llama-server --host 0.0.0.0 --port 8082 --api-key-file $APP/secrets/decider_keys
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
mkdir -p "$APP/open-webui/data"
chown -R webui:webui "$APP/open-webui/data"
chown -R wyoming:wyoming /mnt/models/whisper /mnt/models/piper

webui_key="$(sed -n 's/^LLAMA_KEY_WEBUI=//p' "$APP/.env")"
(umask 077; cat > "$APP/open-webui.env" <<EOF
DATA_DIR=$APP/open-webui/data
HF_HOME=$APP/open-webui/data/cache/embedding/models
ENABLE_OLLAMA_API=false
OPENAI_API_BASE_URLS=http://127.0.0.1:8080/v1;http://127.0.0.1:8081/v1
OPENAI_API_KEYS=$webui_key;$webui_key
ENABLE_FORWARD_USER_INFO_HEADERS=true
DEFAULT_MODEL_METADATA='{"capabilities": {"builtin_tools": false}}'
DEFAULT_MODEL_PARAMS='{"function_calling": "legacy"}'
WEBUI_SECRET_KEY=$(sed -n 's/^WEBUI_SECRET_KEY=//p' "$APP/.env")
WEBUI_URL=http://chat.@DOMAIN@
CORS_ALLOW_ORIGIN=http://chat.@DOMAIN@;http://@AI_IP@:3000
ENABLE_SIGNUP=true
DEFAULT_USER_ROLE=pending
ENABLE_API_KEYS=true
EOF
)
"$APP/open-webui/venv/bin/python" "$APP/webui-key.py" "$APP/open-webui/data/webui.db" "$webui_key"
unit() { # unit <name> <user> <command> [extra line]
    cat > "/etc/systemd/system/$1.service" <<EOF
[Unit]
Description=$1
After=network-online.target llama.service
Wants=network-online.target

[Service]
User=$2
${4:-}
ExecStart=$3
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
}
unit open-webui webui "$APP/open-webui/venv/bin/open-webui serve --host 0.0.0.0 --port 3000" "EnvironmentFile=$APP/open-webui.env
WorkingDirectory=$APP/open-webui/data"
unit whisper wyoming "$APP/whisper/venv/bin/wyoming-faster-whisper --uri tcp://0.0.0.0:10300 --model small-int8 --language es --data-dir /mnt/models/whisper --download-dir /mnt/models/whisper" "Environment=HF_HOME=/mnt/models/whisper/.cache"      # its default is not writable
unit piper wyoming "$APP/piper/venv/bin/wyoming-piper --uri tcp://0.0.0.0:10301 --voice es_ES-davefx-medium --data-dir /mnt/models/piper --download-dir /mnt/models/piper"
systemctl daemon-reload
systemctl enable haproxy llama decider open-webui whisper piper
systemctl restart haproxy llama decider open-webui whisper piper

log "Waiting for the model server"
for _ in $(seq 60); do
    if curl -fsS http://127.0.0.1:8080/health >/dev/null 2>&1; then log "Done"; exit 0; fi
    sleep 2
done
journalctl -u llama -n 20 --no-pager
exit 1

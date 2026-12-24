#!/usr/bin/env bash
# Runs in a GPU worker as gpu-guard.service. The P40 has no fan of its own: if the
# added one fails, stop the model before the card throttles (92 C) or shuts
# down (95 C). The AI front then uses the other workers or the CPU, and the
# maintenance agent reports this worker. Starts the model again once it is cool.
set -uo pipefail
cd "$(dirname "$0")" || exit 1
STOP_AT="${STOP_AT:-87}"; START_AT="${START_AT:-65}"; PAUSE="${PAUSE:-10}"
# Only undo our own stop, not one by a person. Survives a reboot, because Docker
# does not start a stopped container again by itself.
FLAG="${FLAG:-/var/lib/gpu-guard.stopped}"

while true; do
    t="$(timeout 10 nvidia-smi --query-gpu=temperature.gpu --format=csv,noheader 2>/dev/null | sort -n | tail -1)"
    if [[ ! "$t" =~ ^[0-9]+$ ]]; then
        echo "cannot read the card's temperature"
    elif (( t >= STOP_AT )); then
        # Look at the container, not at the flag: a deploy may have started it again.
        [[ -n "$(docker compose ps -q --status running --status restarting llama)" ]] || { sleep "$PAUSE"; continue; }
        echo "card at ${t} C: stopping the model. Check the fan and the air duct."
        touch "$FLAG"; docker compose stop -t 5 llama
    elif (( t <= START_AT )) && [[ -e "$FLAG" ]]; then
        echo "card at ${t} C: starting the model again"
        # Forget our stop only when it worked: Docker may not be ready yet.
        docker compose start llama && rm -f "$FLAG"
    fi
    sleep "$PAUSE"
done

#!/usr/bin/env bash
# Download a model for this machine (front or GPU worker) and verify its checksum.
#
#   bash fetch-models.sh [name]        # default: local-main
#
# models.tsv pins repository revision, size and SHA-256, so what runs is
# exactly what was reviewed. Interrupted downloads resume.
set -euo pipefail
cd "$(dirname "$0")"
WANT="${1:-local-main}"
DIR="${MODEL_DIR:-/mnt/models/gguf}"
BASE="${HF_BASE:-https://huggingface.co}"
ROLE="$(sed -n 's/^AI_ROLE=//p' .env | tail -1)"

found=0
while IFS=$'\t' read -r role name repo rev file bytes sha; do
    [[ "$role" == "$ROLE" && "$name" == "$WANT" ]] || continue
    found=1
    if [[ -f "$DIR/$file" ]]; then echo "==> $name: $file is already here"; continue; fi
    part="$DIR/$file.part"
    have="$(stat -c %s "$part" 2>/dev/null || echo 0)"
    free="$(df --output=avail -B1 "$DIR" | tail -1)"
    if (( bytes - have > free )); then
        echo "ERROR: $file needs $(( (bytes - have) / 1000000000 )) GB more, but only $(( free / 1000000000 )) GB is free in $DIR. Delete a model there that you no longer use" >&2; exit 1
    fi
    echo "==> $name: downloading $file ($(( bytes / 1000000 )) MB)"
    if (( have < bytes )); then
        quiet=(); [[ -t 2 ]] || quiet=(-sS)
        curl -fL "${quiet[@]}" --retry 5 --retry-delay 5 -C - -o "$part" "$BASE/$repo/resolve/$rev/$file"
    fi
    echo "==> verifying"
    if ! echo "$sha  $part" | sha256sum -c --status; then
        rm -f "$part"
        echo "ERROR: checksum mismatch, the download was deleted. Run this again." >&2; exit 1
    fi
    mv "$part" "$DIR/$file"
done < models.tsv
[[ $found -eq 1 ]] || { echo "ERROR: no model '$WANT' for role '$ROLE' in models.tsv" >&2; exit 1; }

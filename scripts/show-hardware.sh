#!/usr/bin/env bash
# What is in this machine, and what of it will be a problem for the plan? Reads only. Runs
# on any Linux, also from a live USB stick. No serial numbers or addresses in the output, so
# you can show it to others.
#
#   bash show-hardware.sh          # as root

set -uo pipefail
[[ $EUID -eq 0 ]] || { echo "run as root"; exit 1; }
SYS="${SYS:-/sys}"; PROC="${PROC:-/proc}"
notes=()
for c in dmidecode ethtool lspci lsblk; do
    command -v "$c" >/dev/null || notes+=("${c} is missing, so something above is incomplete: apt install dmidecode ethtool pciutils")
done
head() { echo; echo "── $* "; }

cpu="$(sed -n 's/^model name.*: //p' "$PROC/cpuinfo" | sed -n 1p)"
flags=" $(sed -n 's/^flags.*: //p' "$PROC/cpuinfo" | sed -n 1p) "
head "Processor and board"
echo "  ${cpu:-unknown}, $(grep -c '^processor' "$PROC/cpuinfo") threads"
echo "  board: $(cat "$SYS/class/dmi/id/board_vendor" "$SYS/class/dmi/id/board_name" 2>/dev/null | paste -sd' '), BIOS of $(cat "$SYS/class/dmi/id/bios_date" 2>/dev/null)"
if [[ "$flags" != *" svm "* && "$flags" != *" vmx "* ]]; then notes+=("virtualisation is off: switch on SVM (AMD) or VT-x (Intel) in the BIOS"); fi
for f in avx2 bmi2 fma f16c movbe; do
    if [[ "$flags" != *" $f "* ]]; then notes+=("the processor lacks ${f}: VMs of the type x86-64-v3 do not start here (VM_CPU_TYPE)"); break; fi
done
if ! compgen -G "$SYS/kernel/iommu_groups/*" >/dev/null; then notes+=("the IOMMU is off (BIOS: IOMMU or VT-d): needed only for a graphics card in a VM"); fi
[[ -d "$SYS/firmware/efi" ]] && echo "  started in UEFI mode" || notes+=("started in legacy BIOS mode: switch CSM off before you install Proxmox")

head "Memory"
gb="$(awk '/^MemTotal/ {printf "%.0f", $2 / 1048576}' "$PROC/meminfo")"
echo "  ${gb} GB usable"
dmidecode -t memory 2>/dev/null | awk -F': ' '/^\tSize: [0-9]/ {s=$2} /^\tType: DDR/ {t=$2} /^\tConfigured Memory Speed: [0-9]/ {print "  " s " " t " " $2}' | sort | uniq -c

head "Slots of the board"
dmidecode -t slot 2>/dev/null | awk -F': ' '/Designation/ {d=$2} /^\tType:/ {t=$2} /Current Usage/ {printf "  %-24s %-28s %s\n", d, t, $2}'

head "Graphics"
gpus="$(lspci 2>/dev/null | grep -E 'VGA|3D controller|Display controller' | cut -d: -f3- | sed 's/^/ /')"
echo "${gpus:-  none}"

head "Network ports"
n10=0
for dev in "$SYS"/class/net/*/device; do
    [[ -e "$dev" ]] || continue
    nic="$(basename "$(dirname "$dev")")"
    [[ -d "$SYS/class/net/$nic/wireless" ]] && continue
    info="$(ethtool "$nic" 2>/dev/null)"
    top="$(grep -oE '[0-9]+base' <<<"$info" | grep -oE '[0-9]+' | sort -n | tail -1)"
    case "$(sed -n 's/^\s*Port: //p' <<<"$info")" in
        "Twisted Pair"|TP) kind="RJ45" ;;
        FIBRE|"Direct Attach Copper"|None|Other|"") kind="SFP+ slot, or unknown" ;;
        *) kind="other" ;;
    esac
    echo "  ${nic}: up to ${top:-?} Mbit/s, ${kind}, driver $(basename "$(readlink -f "$dev/driver" 2>/dev/null)" 2>/dev/null)"
    if (( ${top:-0} >= 10000 )); then n10=$((n10 + 1)); fi
done
if (( n10 < 2 )); then notes+=("${n10} ports with 10 Gbit/s seen: a node of the cluster needs two (the NAS none). An SFP+ slot without a module may show no speed"); fi

head "Disks"
lsblk -dno NAME,SIZE,ROTA,TRAN,MODEL -e 7,11,252,253 2>/dev/null | awk '{k = $3 ? "hard disk" : "SSD"; m = $5; for (i = 6; i <= NF; i++) m = m " " $i; printf "  %-9s %7s  %-9s %-5s %s\n", $1, $2, k, $4, m}'

head "Look at"
if [[ ${#notes[@]} -eq 0 ]]; then echo "  nothing special"; else printf '  - %s\n' "${notes[@]}"; fi
echo "  The health of the disks: test-disks.sh"

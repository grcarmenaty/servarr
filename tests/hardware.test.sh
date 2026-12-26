#!/usr/bin/env bash
# show-hardware.sh with made-up machines.
source /repo/tests/lib.sh
cd /repo/scripts || exit 1
export SYS=/tmp/s PROC=/tmp/p; mkdir -p $SYS/class/dmi/id $SYS/class/net $SYS/kernel/iommu_groups/0 $SYS/firmware/efi $PROC
echo B450 > $SYS/class/dmi/id/board_name
for c in lspci dmidecode lsblk ethtool; do rm -f /tmp/stubs/$c; done
printf '#!/bin/bash\necho "0a:00.0 3D controller: NVIDIA Corporation GP102GL [Tesla P40]"\n' > /tmp/stubs/lspci
printf '#!/bin/bash\n' > /tmp/stubs/dmidecode
printf '#!/bin/bash\necho "sda 931.5G 1 sata WDC WD10 EZEX"; echo "nvme0n1 500G 0 nvme X"\n' > /tmp/stubs/lsblk
cat > /tmp/stubs/ethtool <<'S'
#!/bin/bash
case "$1" in lan) echo "	Supported link modes: 1000baseT/Full"; echo "	Port: Twisted Pair" ;; *) echo "	Supported link modes: 1000baseT/Full 10000baseT/Full"; echo "	Port: ${PORT:-FIBRE}" ;; esac
S
chmod +x /tmp/stubs/*
nic() { mkdir -p "$SYS/class/net/$1/device"; }
cpu() { printf 'processor : 0\nmodel name\t: %s\nflags\t\t: %s\nprocessor : 1\nmodel name\t: x\n' "$1" "$2" > $PROC/cpuinfo; }
echo 'MemTotal:       65700000 kB' > $PROC/meminfo
nic lan; nic ten0; nic ten1; cpu "AMD Ryzen 7 1700" "svm avx2 bmi2 fma f16c movbe"
check "a good node" bash show-hardware.sh
check "processor and threads" said 'Ryzen 7 1700, 2 threads'
check "memory" said '63 GB'
check "10 GbE port, SFP+" said 'ten0: up to 10000 Mbit/s, SFP+'
check "graphics" said 'Tesla P40'
check "hard disk and SSD are told apart" said 'sda .*hard disk .*WDC WD10 EZEX'
check "nothing to look at" said 'nothing special'
PORT="Twisted Pair" check "RJ45" bash show-hardware.sh; check "is named" said 'ten0: .*RJ45'
rm -r $SYS/firmware/efi $SYS/kernel/iommu_groups/0 $SYS/class/net/ten1; cpu "old" "sse2"
check "a bad one" bash show-hardware.sh
for w in 'virtualisation is off' 'lacks avx2' 'IOMMU is off' 'legacy BIOS' '1 ports with 10 Gbit'; do check "says: $w" said "$w"; done
finish

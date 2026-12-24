#!/usr/bin/env bash
# 26-prepare-gpu-passthrough.sh: only touches the host after all checks.
source /repo/tests/lib.sh
fake_cluster
export FAKE_GPU=p40
sed -i 's#/sys/#/tmp/sys/#g' 26-prepare-gpu-passthrough.sh
M=/etc/modprobe.d/gpu-passthrough.conf; mkdir -p /etc/modprobe.d /etc/modules-load.d
G=/tmp/sys/kernel/iommu_groups; D=/tmp/sys/bus/pci/devices
run() { echo "$1" | bash 26-prepare-gpu-passthrough.sh; }

refute "IOMMU off: stops" run y
check "and names the BIOS setting" said IOMMU
mkdir -p $G/14/devices $D/0000:0a:00.0; ln -s $G/14 $D/0000:0a:00.0/iommu_group
touch $G/14/devices/0000:0a:00.0 $G/14/devices/0000:00:01.0
refute "answering no changes nothing" run n
refute "no config written" test -e $M
check "yes reserves the card" run y
check "with the card's ID" grep -q 'ids=10de:1b38$' $M
check "re-run is fine" run y
rm $M; touch $G/14/devices/0000:00:01.1
mv /tmp/stubs/lspci /tmp/lspci.real
printf '#!/bin/bash\n[[ "$*" == *00:01.1* ]] && { echo "00:01.1 0600: 1022:1632"; exit; }\nexec bash /tmp/lspci.real "$@"\n' > /tmp/stubs/lspci; chmod +x /tmp/stubs/lspci
check "the dummy host bridge of a Ryzen CPU in the group is no obstacle" run y
check "the card is reserved" test -e $M
rm $M; export FAKE_GPU=two; touch $G/14/devices/0000:01:00.0
refute "another device in the group: stops" bash -c 'echo y | bash 26-prepare-gpu-passthrough.sh 0a:00'
refute "and writes nothing" test -e $M
G=/tmp/sys/kernel/iommu_groups
mkdir -p $G/15/devices $D/0000:01:00.0; ln -s $G/15 $D/0000:01:00.0/iommu_group; touch $G/15/devices/0000:01:00.0 $G/15/devices/0000:01:00.1
rm $G/14/devices/0000:01:00.0
both() { echo y | bash 26-prepare-gpu-passthrough.sh "$1"; }
check "a P40 next to a GTX 960" both 0a:00
refute "a P40 has no screen to lose" said 'goes dark'
check "then the GTX 960 as well" both 01:00
check "its screen goes dark, although there is a P40" said 'goes dark'
check "both cards stay reserved" grep -q 'ids=10de:0fba,10de:1401,10de:1b38$' $M
check "also when the P40 comes last" both 0a:00
check "and both are there" grep -q 'ids=10de:0fba,10de:1401,10de:1b38$' $M
finish

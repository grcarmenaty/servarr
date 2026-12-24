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
check "and prints the next script" said '16-create-ai-vm.sh'
check "with the card's ID" grep -q 'ids=10de:1b38$' $M
check "re-run is fine" run y
rm $M; export FAKE_GPU=two; touch $G/14/devices/0000:01:00.0
refute "another device in the group: stops" bash -c 'echo y | bash 26-prepare-gpu-passthrough.sh 0a:00'
refute "and writes nothing" test -e $M
finish

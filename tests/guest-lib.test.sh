#!/usr/bin/env bash
# guest-lib.sh: .env handling and the data disk guard.
source /repo/tests/lib.sh
useradd -m media; mkdir -p /g && cd /g || exit 1
cp /repo/scripts/guest-lib.sh .
printf '# example\nSECRET=CHANGE-ME\nPLAIN=default\nIP=\n' > .env.example
printf 'IP=10.0.0.9\nTIMEZONE=Europe/Madrid\nWITH_EQ=a=b\n' > site.env
in_lib() { bash -c "source ./guest-lib.sh; LOGIN_USER=media; source ./site.env; $1"; }

check "first run creates .env" in_lib 'env_init; env_secret SECRET 32'
check "owned by the login user, private" test "$(stat -c '%U %a' .env)" = "media 600"
s1="$(grep ^SECRET= .env)"
check "secret is 32 characters" test ${#s1} -eq 39
check "site value filled in" grep -qx 'IP=10.0.0.9' .env
check "value containing = survives" grep -qx 'WITH_EQ=a=b' .env

in_lib 'env_set PLAIN "it&s | a \\ /weird/ \$value"'
check "special characters are stored as they are" grep -qxF 'PLAIN=it&s | a \ /weird/ $value' .env
echo 'NEWKEY=CHANGE-ME' >> .env.example; sed -i 's/10.0.0.9/10.0.0.10/' site.env
check "second run" in_lib 'env_init; env_secret SECRET 32; env_secret NEWKEY 20'
check "keeps the secret" grep -qx "$s1" .env
check "keeps your edit" grep -qF 'PLAIN=it&s' .env
check "adds the new key" grep -qE '^NEWKEY=[0-9a-f]{20}$' .env
check "updates the site value" grep -qx 'IP=10.0.0.10' .env
check "no key twice" bash -c '! cut -d= -f1 .env | grep -E "^[A-Z]" | sort | uniq -d | grep .'
check "still owned by the login user" test "$(stat -c '%U %a' .env)" = "media 600"

cp site.env /tmp/site.ok; printf 'TIMEZONE=UTC\nPW=Tom&Jerry $HOME `id` x\n' > site.env
for c in timedatectl cloud-init systemctl; do ln -sf _record /tmp/stubs/$c; done
check "a password in site.env is text, not shell code" bash -c 'source ./guest-lib.sh; SUDO_USER=media guest_init; env_init; [[ "$PW" == "Tom&Jerry \$HOME \`id\` x" && $TIMEZONE == UTC ]] && grep -qxF "PW=$PW" .env'
check "waits when the daily updates hold the lock" grep -q 'DPkg::Lock::Timeout "[1-9]' /etc/apt/apt.conf.d/90-wait-for-lock
dpkg-query -s bash > /var/lib/dpkg/updates/0000      # what a power cut in the middle of dpkg leaves
bash -c 'source ./guest-lib.sh; SUDO_USER=media guest_init' >/dev/null 2>&1
refute "finishes an interrupted installation" test -e /var/lib/dpkg/updates/0000
cp /tmp/site.ok site.env
refute "refuses to run without sudo from a user" in_lib 'SUDO_USER= guest_init'
refute "refuses without site.env" bash -c 'mv site.env x; source ./guest-lib.sh; guest_init; r=$?; mv x site.env; exit $r'
mv x site.env 2>/dev/null
refute "missing data disk stops" in_lib 'DATA_DISK=/dev/nope setup_data_disk /mnt/x'

# A fake disk: blkid knows its filesystem, so nothing is formatted.
mknod /tmp/disk1 b 7 99 && ln -sf _record /tmp/stubs/mount && printf '#!/bin/sh\nexit 1\n' > /tmp/stubs/mountpoint
printf '#!/bin/sh\ncase "$*" in *UUID*) echo "$FAKE_UUID";; esac\n' > /tmp/stubs/blkid; chmod +x /tmp/stubs/*
echo 'UUID=old /mnt/data xfs defaults,noatime 0 2' >> /etc/fstab; echo 'UUID=other /mnt/data2 xfs defaults 0 2' >> /etc/fstab
export FAKE_UUID=new DATA_DISK=/tmp/disk1
check "data disk is mounted" in_lib 'setup_data_disk /mnt/data; setup_data_disk /mnt/data'
check "the VM boots even without it" grep -qx 'UUID=new /mnt/data xfs defaults,noatime,nofail 0 2' /etc/fstab
check "a replaced disk replaces its line, once" test "$(grep -c ' /mnt/data ' /etc/fstab)" -eq 1
check "other mounts are left alone" grep -q ' /mnt/data2 ' /etc/fstab
check "Docker waits for the disk" grep -qx 'RequiresMountsFor=/mnt/data' /etc/systemd/system/docker.service.d/data-disk.conf
finish

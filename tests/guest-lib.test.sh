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

refute "refuses to run without sudo from a user" in_lib 'SUDO_USER= guest_init'
refute "refuses without site.env" bash -c 'mv site.env x; source ./guest-lib.sh; guest_init; r=$?; mv x site.env; exit $r'
mv x site.env 2>/dev/null
refute "missing data disk stops" in_lib 'DATA_DISK=/dev/nope setup_data_disk /mnt/x'
finish

#!/usr/bin/env bash
# deploy-guest.sh against fake guests: each host is a directory in /guests.
source /repo/tests/lib.sh
fake_cluster
rm -f /tmp/stubs/{ssh,sudo,docker,curl,sleep}
cat > /tmp/stubs/ssh <<'S'
#!/usr/bin/env bash
while [[ "$1" == -* ]]; do if [[ "$1" == -o ]]; then shift 2; else shift; fi; done
host="${1#*@}"; shift; echo "$FAKE_NODE ssh $host $*" >> "$CALLS"
if [[ -n "${SSH_ERR:-}" ]]; then echo "$SSH_ERR" >&2; exit 255; fi
mkdir -p "/guests/$host" && cd "/guests/$host" && exec bash -c "$*"
S
printf '#!/bin/sh\ncase "$*" in *reboot*) echo "guest reboot" >> $CALLS; exit 0;; esac\nexec "$@"\n' > /tmp/stubs/sudo
printf '#!/bin/sh\necho "docker $*" >> $CALLS\n' > /tmp/stubs/docker
printf '#!/bin/sh\necho "{\\"installed\\":${CLOUD1_READY:-false}}"\n' > /tmp/stubs/curl
printf '#!/bin/sh\n' > /tmp/stubs/sleep
chmod +x /tmp/stubs/*
# Only the hand-over is tested here, so the stacks get tiny bootstraps.
R=/root/servarr
printf 'echo "boot $(grep ^GUEST_NAME= site.env)" >> $CALLS\n' | tee $R/photos/bootstrap.sh $R/cloud/app/bootstrap.sh > $R/cloud/data/bootstrap.sh
G=/guests

check "photos deploys" bash deploy-guest.sh photos
check "files arrive with the library" test -s $G/10.0.0.25/photos/guest-lib.sh
check "site.env has cluster.env values" grep -qx 'CLOUDDATA_IP=10.0.0.22' $G/10.0.0.25/photos/site.env
check "and is private" test "$(stat -c %a $G/10.0.0.25/photos/site.env)" = 600
echo SECRET=1 > $G/10.0.0.25/photos/.env; echo LEAK=1 > $R/photos/.env
check "deploy again" bash deploy-guest.sh photos
check "the guest's own .env is kept" grep -qx SECRET=1 $G/10.0.0.25/photos/.env

refute "cloud1 before cloud-data stops" bash deploy-guest.sh cloud1
check "and says why" said 'deploy cloud-data first'
check "cloud-data deploys" bash deploy-guest.sh cloud-data
printf 'POSTGRES_PASSWORD=p\nREDIS_PASSWORD=r\nNEXTCLOUD_ADMIN_PASSWORD=n\nOTHER=x\n' > $G/10.0.0.22/cloud-data/.env
check "cloud1 deploys" bash deploy-guest.sh cloud1
check "with the shared password" grep -qx POSTGRES_PASSWORD=p $G/10.0.0.23/cloud-app/site.env
refute "but nothing else" grep -q OTHER $G/10.0.0.23/cloud-app/site.env
refute "cloud2 waits for cloud1's install" bash deploy-guest.sh cloud2
check "cloud2 afterwards" env CLOUD1_READY=true bash deploy-guest.sh cloud2

cat > $R/ai/bootstrap.sh <<'B'
n=$(cat n 2>/dev/null || echo 0); echo $((n+1)) > n; [ "$n" -ge 1 ] || exit 75
B
: > "$CALLS"
check "ai: reboots when asked and continues" bash deploy-guest.sh ai
check "one reboot" test "$(grep -c 'guest reboot' "$CALLS")" -eq 1
check "then starts the stack" called 'docker compose up -d'
echo 'exit 3' > $R/ai/bootstrap.sh; : > "$CALLS"
refute "a failing bootstrap is an error" bash deploy-guest.sh ai
refute "and nothing is started" called 'docker compose up'
: > "$CALLS"
refute "a changed host key stops the deploy" env SSH_ERR='WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!' bash deploy-guest.sh photos
check "with the command that helps" said 'ssh-keygen -R 10.0.0.25 -f /root/.ssh/known_hosts_guests'
check "at once, not after 5 minutes" test "$(grep -c ' ssh ' "$CALLS")" -eq 1
refute "a VM that refuses this node's key" env SSH_ERR='Permission denied (publickey).' bash deploy-guest.sh photos
check "says so" said 'Permission denied.*try another node'
refute "unknown name" bash deploy-guest.sh nope
finish

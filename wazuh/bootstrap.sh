#!/usr/bin/env bash
# Setup inside the Wazuh VM: Docker with its data on the big disk, kernel
# tuning for the indexer, and Wazuh's OFFICIAL single-node compose, cloned at
# WAZUH_VERSION (cluster.env). Starts the stack itself. Run by deploy-guest.sh.
# Safe to re-run: an existing deployment is not changed.
cd "$(dirname "$0")" || exit 1
source ./guest-lib.sh
guest_init
# Before Docker is installed, so all event history lands on the data disk.
setup_data_disk /var/lib/docker
install_docker

# required by the indexer (OpenSearch)
echo 'vm.max_map_count = 262144' > /etc/sysctl.d/99-wazuh.conf
sysctl -p /etc/sysctl.d/99-wazuh.conf

if [[ ! -d wazuh-docker ]]; then
    log "Cloning wazuh-docker v${WAZUH_VERSION}"
    apt-get install -y -q git
    rm -rf wazuh-docker.part
    git clone -q -c advice.detachedHead=false -b "v${WAZUH_VERSION}" --depth 1 \
        https://github.com/wazuh/wazuh-docker.git wazuh-docker.part
    log "Replacing Wazuh's public default passwords (they are in .env here)"
    apt-get install -y -q apache2-utils
    python3 set-passwords.py wazuh-docker.part/single-node .env
    chown -R "$LOGIN_USER:$LOGIN_USER" wazuh-docker.part .env
    chmod 700 wazuh-docker.part                    # the passwords are also in its files
    mv wazuh-docker.part wazuh-docker
elif ! grep -q "wazuh-manager:${WAZUH_VERSION}\$" wazuh-docker/single-node/docker-compose.yml; then
    warn "cluster.env asks for Wazuh ${WAZUH_VERSION}, but another version is deployed. Upgrade it by hand: docs/14-wazuh-siem.md"
fi

cd wazuh-docker/single-node || exit 1
certs=config/wazuh_indexer_ssl_certs
if [[ ! -f $certs/root-ca-manager.key ]]; then     # the last file the generator writes
    log "Generating indexer certificates"
    docker compose -f generate-indexer-certs.yml run --rm generator
fi

log "Starting Wazuh (the first start takes several minutes)"
docker compose up -d
log "Wazuh is starting → http://siem.${DOMAIN}. User admin, password: grep ADMIN ~/wazuh/.env in this VM"

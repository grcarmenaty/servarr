# 14 — Wazuh: SIEM / Host Intrusion Detection

[Wazuh](https://wazuh.com) ([GPL-2.0 manager](https://github.com/wazuh/wazuh),
Apache-2.0 indexer and dashboard) collects security events in one place. An agent
on every node and guest sends them to a central manager, which correlates them,
raises alerts and keeps the history.

What it adds to fail2ban (docs/13):

- **File integrity monitoring**: a change in `/etc` or another watched directory
  is reported
- **Log analysis** across all machines: failed logins, sudo use, kernel messages
- **Vulnerability detection**: compares installed packages with known CVEs
- **CIS benchmark checks**: an audit of each host's configuration, with hints
- Alerts mapped to MITRE ATT&CK, searchable in one dashboard

You do not have to watch the dashboard: the security guard (docs/21) reads the alerts and tells
your phone what matters.

It is the heaviest infrastructure service here and the house works without it. If
you need its 8 GB of memory for something else, shut this VM down first.

| Item | Value |
|------|-------|
| VM | `wazuh` (206), 10.0.0.26, 4 cores / 8 GB |
| Data disk | 100 GB for the event history, **not backed up** |
| Dashboard | `http://siem.home.lan` (Caddy) or `https://10.0.0.26` (self-signed) |
| Version | `WAZUH_VERSION` in `cluster.env` ([releases](https://github.com/wazuh/wazuh-docker/releases)) |
| HA | off by default: `HA_ENROLL_WAZUH` in `cluster.env` (docs/06) |

## Deploy

```bash
# on every node (only the planned one creates it):
bash /root/servarr/scripts/15-create-wazuh-vm.sh

# then once, on any node:
bash /root/servarr/scripts/deploy-guest.sh wazuh
```

`deploy-guest.sh` copies `wazuh/` into the VM and runs `bootstrap.sh` there. That
mounts the data disk at `/var/lib/docker`, so Docker's volumes and with them the
event history are on it. It sets `vm.max_map_count`, clones Wazuh's own
[single-node deployment](https://documentation.wazuh.com/4.14/deployment-options/docker/wazuh-container.html)
at the pinned version, generates passwords and certificates and starts the stack. The
first start takes several minutes.

**Log in** at `http://siem.home.lan` as `admin`. The password was generated in the VM:

```bash
ssh cloud@10.0.0.26 grep ADMIN wazuh/.env
```

Wazuh comes with seven accounts whose passwords are public. Before the first start
`set-passwords.py` gives the three that are needed random passwords, removes the other four,
and keeps the ports 9200 and 55000 inside the VM. To change a password later, use the
[official procedure](https://documentation.wazuh.com/4.14/deployment-options/docker/changing-default-password.html):
after the first start Wazuh no longer reads them from its files.

On a Wi-Fi you do not trust, open `https://10.0.0.26` instead: `http://` sends the
password unencrypted.

## Enroll agents

The agent must have **the same version as the manager**. By default the manager
refuses agents that are newer than itself, so the script installs exactly the
version you give it and stops `apt upgrade` from changing it.

*Any node*. It covers the nodes, all containers and all VMs that exist, and can be repeated at any time:

```bash
bash /root/servarr/scripts/28-enroll-wazuh.sh              # all
bash /root/servarr/scripts/28-enroll-wazuh.sh cloud1 105   # only these, by name or ID
```

It runs `25-install-wazuh-agent.sh` on each machine. For another Debian machine, copy that file there and run
`bash 25-install-wazuh-agent.sh 10.0.0.26 <version>` with the version from `cluster.env`.

The manager gives all agents the settings in `wazuh/agent.conf`: keys, sudo rights, cron jobs and
services are watched all the time instead of every 12 hours. `wazuh/homelab_rules.xml` adds a rule for a
message that Wazuh does not know from newer kernels.

Agents appear in the dashboard within a minute. The Home Assistant VM cannot run
one.

## What to look at in the first month

1. The list of agents: are all of them active?
2. *Vulnerability Detection*: expect a long list. Look at the critical ones; most
   disappear with the next round of updates.
3. *Configuration Assessment*: go through the report of each host once, fix what is
   easy and accept the rest deliberately.
4. *Threat Hunting*: skim it weekly once you know what is normal.

## Upgrades

Manager first, agents second. Stay on 4.14.x with these steps: version 5 is a new
major version with its own migration guide.

1. In the VM, in `~/wazuh/wazuh-docker/single-node`, follow the
   [official upgrade guide](https://documentation.wazuh.com/4.14/deployment-options/docker/upgrading-wazuh-docker.html).
   The deploy changed files there (the passwords), so put those changes aside
   before the checkout and back afterwards:

   ```bash
   docker compose down
   git stash
   git fetch --depth 1 origin tag v<new>
   git checkout v<new>
   git stash pop
   docker compose up -d
   ```

2. Set `WAZUH_VERSION` in `cluster.env` and copy the repo to the nodes.
3. Run `deploy-guest.sh wazuh`, so the alert feed uses the new version (docs/21).
4. Run `28-enroll-wazuh.sh` again. It upgrades the agents and keeps their registration.

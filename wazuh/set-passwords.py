#!/usr/bin/env python3
"""Run by bootstrap.sh on a fresh copy of wazuh-docker, before the first start: Wazuh
reads these files into its database then, and only then. Upstream ships seven accounts
with public passwords. This gives three of them random ones, removes the four that
nothing uses, and stops publishing two ports that only Wazuh itself needs.

    python3 set-passwords.py <single-node folder> <file for the passwords>
"""
import os, re, secrets, string, subprocess, sys

folder, out = sys.argv[1:]
UNUSED = ("kibanaro", "logstash", "readall", "snapshotrestore")


def new():      # Wazuh's API insists on upper, lower, digit and symbol
    return "".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(28)) + "-Wz9"


def edit(name, *changes):
    path = os.path.join(folder, name)
    text = open(path).read()
    for pattern, new_text, times in changes:
        text, n = re.subn(pattern, lambda m: new_text, text, flags=re.M)
        if n != times:      # upstream changed the file: do not deploy half-protected
            sys.exit(f"ERROR: {name}: expected {times} x {pattern!r}, found {n}")
    open(path, "w").write(text)


def bcrypt(password):
    r = subprocess.run(["htpasswd", "-niBC", "12", "x"], input=password, capture_output=True, text=True, check=True)
    return r.stdout.strip().split(":", 1)[1]


admin, server, api = new(), new(), new()
edit("docker-compose.yml",
     (r"INDEXER_PASSWORD=SecretPassword$", "INDEXER_PASSWORD=" + admin, 2),
     (r"DASHBOARD_PASSWORD=kibanaserver$", "DASHBOARD_PASSWORD=" + server, 1),
     (r"API_PASSWORD=MyS3cr37P450r\.\*-$", "API_PASSWORD=" + api, 2),
     (r'"9200:9200"', '"127.0.0.1:9200:9200"', 1),
     (r'"55000:55000"', '"127.0.0.1:55000:55000"', 1))
edit("config/wazuh_dashboard/wazuh.yml", (r'password: "MyS3cr37P450r\.\*-"', f'password: "{api}"', 1))
users = "config/wazuh_indexer/internal_users.yml"
edit(users,
     *[(rf"^{u}:\n(?:[ ].*\n?|\n)+", "", 1) for u in UNUSED],
     *[(rf'^{u}:\n  hash: ".*"', f'{u}:\n  hash: "{bcrypt(p)}"', 1) for u, p in (("admin", admin), ("kibanaserver", server))])
left = re.findall(r"^([a-z_]\w*):", open(os.path.join(folder, users)).read(), re.M)
if left != ["_meta", "admin", "kibanaserver"]:
    sys.exit(f"ERROR: unexpected accounts in {users}: {left}")

with open(os.open(out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
    f.write("# Made by set-passwords.py. Only a record: changing it here changes nothing.\n"
            f"WAZUH_ADMIN_PASSWORD={admin}\nWAZUH_KIBANASERVER_PASSWORD={server}\nWAZUH_API_PASSWORD={api}\n")

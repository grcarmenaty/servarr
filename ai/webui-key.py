#!/usr/bin/env python3
"""Give Open WebUI the current API key of the router. It copies its settings into its
database at the first start and ignores the environment from then on, so after a
key change the chat page would have no models. Connections added by hand stay as they are.

    python3 webui-key.py /opt/ai/open-webui/webui.db <key>
"""
import json, os, re, sqlite3, sys

db, key = sys.argv[1:]
if os.path.exists(db):                      # else: first deploy, the environment counts
    con = sqlite3.connect(db, timeout=30)
    if con.execute("SELECT 1 FROM sqlite_master WHERE name = 'config'").fetchone():
        conf = {k: json.loads(v) for k, v in con.execute(
            "SELECT key, value FROM config WHERE key IN ('openai.api_base_urls', 'openai.api_keys')")}
        urls, old = conf.get("openai.api_base_urls") or [], conf.get("openai.api_keys") or []
        old += [""] * (len(urls) - len(old))
        new = [key if re.match(r"http://(router|127\.0\.0\.1):808[01]/", u) else k for u, k in zip(urls, old)]
        if urls and new != old[:len(urls)]:
            con.execute("UPDATE config SET value = ? WHERE key = 'openai.api_keys'", (json.dumps(new),))
            con.commit()
            print("Open WebUI: new API key set")

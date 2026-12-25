#!/usr/bin/env python3
"""Weekly price check (docs/20). Reads watch.toml, asks each shop once, and writes

  history.csv   every price ever seen; an empty price means "looked, but no price"
  README.md     the current table, which GitHub shows in this folder
  news.md       only if something is worth a message (not kept in git)

Python 3.11 or newer, nothing to install:   python3 prices/check.py
It obeys robots.txt, says who it is, and gives up when a shop refuses.
"""
import csv, datetime, html, json, os, re, sys, time, tomllib, urllib.error, urllib.parse, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
AGENT = "servarr-price-watch/1.0"
FIELDS = ["date", "item", "shop", "price_eur", "title", "url", "note"]
IN_STOCK = {"instock", "limitedavailability", "onlineonly", "lowstock"}
PAUSE = float(os.environ.get("PRICE_WATCH_PAUSE", "3"))      # seconds between two requests to one shop
last_request, robots, pages = {}, {}, {}


class NoPrice(Exception):
    """The reason is the text; it ends up in the table."""


def get(url):
    host = urllib.parse.urlsplit(url).netloc
    for attempt in (1, 2):
        wait = last_request.get(host, 0) + PAUSE - time.monotonic()
        if wait > 0: time.sleep(wait)
        try:
            request = urllib.request.Request(url, headers={"User-Agent": AGENT, "Accept": "text/html,*/*;q=0.5", "Accept-Language": "es,en;q=0.7"})
            with urllib.request.urlopen(request, timeout=30) as r:
                if urllib.parse.urlsplit(r.url).netloc.removeprefix("www.") != host.removeprefix("www."):
                    raise NoPrice("sends to another site")
                return r.read(8_000_000).decode(r.headers.get_content_charset() or "utf-8", "replace")
        except urllib.error.HTTPError as e:
            if e.code in (404, 410): raise NoPrice("page is gone") from e
            if e.code < 500 or attempt == 2: raise NoPrice(f"refused ({e.code})" if e.code in (401, 403, 429) else f"error {e.code}") from e
        except OSError as e:                                  # no connection, timeout, bad certificate
            if attempt == 2: raise NoPrice("not reachable") from e
        finally:
            last_request[host] = time.monotonic()


def rules_for(text, agent):
    """The rules of robots.txt for this agent, or else those for everybody (*)."""
    groups, names, open_group = {}, [], False
    for line in text.splitlines():
        key, _, value = line.split("#")[0].partition(":")
        key, value = key.strip().lower(), value.strip()
        if key == "user-agent":
            if not open_group: names = []
            names.append(value.lower()); groups.setdefault(value.lower(), []); open_group = True
        elif key in ("allow", "disallow"):
            open_group = False
            if value:
                for n in names: groups[n].append((key == "allow", value))
    return groups.get(agent.split("/")[0].lower(), groups.get("*", []))


def allowed(rules, url):
    """The longest rule that fits wins; * and $ as in RFC 9309, which Python's own parser ignores."""
    parts = urllib.parse.urlsplit(url)
    path = urllib.parse.unquote(parts.path or "/") + ("?" + parts.query if parts.query else "")
    fits = [(len(rule), allow) for allow, rule in rules
            if re.match(re.escape(urllib.parse.unquote(rule)).replace(r"\*", ".*").replace(r"\$", "$"), path)]
    return max(fits, default=(0, True))[1]


def may_read(url):
    base = "{0.scheme}://{0.netloc}".format(urllib.parse.urlsplit(url))
    if base not in robots:
        try: robots[base] = rules_for(get(base + "/robots.txt"), AGENT)
        except NoPrice as e: robots[base] = [] if str(e) == "page is gone" else str(e)      # refused or broken: ask nothing else
    if isinstance(robots[base], str): raise NoPrice(robots[base])
    if not allowed(robots[base], url): raise NoPrice("not allowed by robots.txt")


def read(url):
    """A page that two items use is fetched once."""
    if url not in pages:
        try: may_read(url); pages[url] = get(url)
        except NoPrice as e: pages[url] = e
    if isinstance(pages[url], NoPrice): raise pages[url]
    return pages[url]


def walk(node):
    if isinstance(node, dict):
        yield node
        for v in node.values(): yield from walk(v)
    elif isinstance(node, list):
        for v in node: yield from walk(v)


def number(text):
    """1478.21, "1.478,21", "1,478.21 EUR" -> 1478.21"""
    if isinstance(text, (int, float)): return float(text)
    t = re.sub(r"[^\d.,]", "", str(text or ""))
    if re.search(r"[.,]\d{1,2}$", t): t = re.sub(r"[.,]", "", t[:-3] if t[-3] in ".," else t[:-2]) + "." + re.split(r"[.,]", t)[-1]
    else: t = re.sub(r"[.,]", "", t)
    try: return float(t)
    except ValueError: return None


def offers(page, url):
    """All products with a price that a page declares as schema.org data."""
    found = []
    for block in re.findall(r"<script[^>]*application/(?:ld\+)?json[^>]*>(.*?)</script>", page, re.S | re.I):
        try: data = json.loads(block, strict=False)
        except ValueError: continue
        for node in walk(data):
            if "Product" not in str(node.get("@type")): continue
            for o in walk(node.get("offers")):
                price = number(o.get("price"))                # not lowPrice: nobody knows of what
                if price is None: continue
                found.append({
                    "title": html.unescape(html.unescape(str(node.get("name") or ""))),
                    "price": price,
                    "currency": o.get("priceCurrency", "EUR"),
                    "stock": str(o.get("availability") or "InStock").rsplit("/", 1)[-1].lower(),
                    "url": urllib.parse.urljoin(url, str(o.get("url") or node.get("url") or url)),
                })
    return found


def plain(text, length=90):
    """Text from a shop goes into a table and into messages: no links, mentions or markup."""
    text = re.sub(r"https?:|www\.|//", " ", str(text), flags=re.I)      # GitHub turns bare addresses into links
    return re.sub(r"\s+", " ", re.sub(r"[^\w\s.,;+/%\"'()-]|_", " ", text)).strip()[:length]


def look(item, source):
    page = read(source["url"])
    host = urllib.parse.urlsplit(source["url"]).netloc
    good, sold_out = [], False
    if "price" in source:                                     # a shop without such data: patterns in watch.toml
        price = re.search(source["price"], page, re.S)
        if not price: raise NoPrice("the page has changed")
        if not re.search(source["stock"], page): raise NoPrice("sold out")
        return {"price": number(price[1]), "title": item["name"], "url": source["url"]}
    if "list" in source:
        found = [{"title": html.unescape(json.loads(f'"{t}"', strict=False)), "price": number(p), "currency": "EUR", "stock": "instock", "url": source["url"]}
                 for t, p in re.findall(source["list"], page)]
        if not found: raise NoPrice("the page has changed")
    else:
        found = offers(page, source["url"])
    for o in found:
        if not re.search(item["match"], o["title"], re.I) or re.search(item.get("not", r"(?!)"), o["title"], re.I): continue
        if o["currency"] != "EUR" or not o["price"]: continue
        o["price"] *= 1 + source.get("add_vat", 0) / 100
        if o["stock"] not in IN_STOCK: sold_out = True; continue
        if urllib.parse.urlsplit(o["url"]).netloc != host: o["url"] = source["url"]
        o["url"] = urllib.parse.quote(o["url"], safe=":/?&=%#+,;~-._")     # so that it cannot break out of a link
        good.append(o)
    if not good: raise NoPrice("sold out" if sold_out else "nothing that fits")
    return min(good, key=lambda o: o["price"])


def best(rows, item, date):
    prices = [r for r in rows if r["item"] == item and r["date"] == date and r["price_eur"]]
    return min(prices, key=lambda r: float(r["price_eur"]), default=None)


def euro(x): return f"{float(x):,.2f} €"


def main():
    today = os.environ.get("PRICE_WATCH_DATE") or datetime.date.today().isoformat()
    with open(f"{HERE}/watch.toml", "rb") as f: items = tomllib.load(f)["item"]
    path = f"{HERE}/history.csv"
    old = list(csv.DictReader(open(path, newline=""))) if os.path.exists(path) else []
    old = [r for r in old if r["date"] != today]              # a second run on one day replaces the first
    new = []
    for item in items:
        for source in item["source"]:
            row = dict.fromkeys(FIELDS, "") | {"date": today, "item": item["name"], "shop": source["shop"], "url": source["url"]}
            try:
                o = look(item, source)
                row |= {"price_eur": f"{o['price']:.2f}", "title": plain(o["title"]), "url": o["url"]}
            except NoPrice as e:
                row["note"] = str(e)
            new.append(row)
            print(f"{item['name']:<28} {source['shop']:<18} {row['price_eur'] or row['note']}")
    with open(path, "w", newline="") as f:
        w = csv.DictWriter(f, FIELDS, lineterminator="\n"); w.writeheader(); w.writerows(old + new)

    news, table = [], []
    if not old: news.append("The price check is running. You get a message here when something reaches your limit, or its price changes by 10% or more.")
    for item in items:
        name, limit = item["name"], item["limit"]
        dates = sorted({r["date"] for r in old if r["item"] == name and r["price_eur"]})
        now, before = best(new, name, today), best(old, name, dates[-1]) if dates else None
        verdict, change = "no price today", ""
        if now:
            p = float(now["price_eur"])
            verdict = "**BUY**" if p <= limit else "wait"
            if before:
                q = float(before["price_eur"]); percent = (p - q) / q * 100
                change = f"{percent:+.0f}%" if abs(percent) >= 0.5 else "same"
                if abs(percent) >= 10: news.append(f"**{name}**: {euro(q)} → {euro(p)} ({change}), [{now['shop']}]({now['url']})")
            if p <= limit and not (before and float(before["price_eur"]) <= limit):
                news.insert(0, f"**{name} is at your limit**: {euro(p)}, limit {euro(limit)}, [{now['shop']}]({now['url']}). {item.get('check', '')}".strip())
            table.append(f"| {name} | {euro(limit)} | {euro(p)} | {change} | [{now['shop']}]({now['url']}): {now['title']} | {verdict} |")
        else:
            table.append(f"| {name} | {euro(limit)} | | | | {verdict} |")
    for r in new:                                             # a page that has been useless for three checks
        past = [o for o in old if (o["item"], o["shop"]) == (r["item"], r["shop"])][-3:]
        if r["note"] and len(past) == 3 and past[0]["price_eur"] and not past[1]["price_eur"] and not past[2]["price_eur"]:
            news.append(f"{r['shop']} has given no price for *{r['item']}* three times in a row ({r['note']}). Look for another page in `prices/watch.toml`.")

    with open(f"{HERE}/README.md", "w") as f:
        f.write(f"""# Prices

Last check: **{today}**. Written by `check.py`, every Saturday. Limits and pages: [`watch.toml`](watch.toml).
All prices so far: [`history.csv`](history.csv).

| What | Your limit | Best price | Since last time | Where | |
|---|---|---|---|---|---|
""" + "\n".join(table) + "\n\n**No price today:** " + ("; ".join(f"{r['shop']} ({r['item']}): {r['note']}" for r in new if r["note"]) or "none") + """.

Shipping is not included. Not covered are Wallapop, Milanuncios, Vinted and Kleinanzeigen, which do not want
programs: set alerts there yourself (docs/20).
""")
    news_path = f"{HERE}/news.md"
    if os.path.exists(news_path): os.remove(news_path)
    if news:
        with open(news_path, "w") as f: f.write("\n".join(f"- {n}" for n in news) + "\n")
    print("\n" + ("\n".join(news) if news else "No news."))
    if not any(r["price_eur"] for r in new):
        sys.exit("not a single price: the script or the network is broken")


if __name__ == "__main__":
    main()

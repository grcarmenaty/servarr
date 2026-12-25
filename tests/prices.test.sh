#!/usr/bin/env bash
# prices/check.py against made-up shops on this machine.
source /repo/tests/lib.sh
cp -r /repo/prices /tmp/prices; cd /tmp/prices || exit 1; rm -f history.csv README.md news.md
mkdir -p /tmp/shop
cat > /tmp/shop.py <<'PY'
import http.server, os, sys, threading
class H(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a): super().__init__(*a, directory="/tmp/shop")
    def log_message(self, *a): open("/tmp/requests", "a").write(f"{self.server.server_port} {self.path} {self.headers['User-Agent']}\n")
    def do_GET(self):
        if self.server.server_port == 8002 or self.path == "/blocked": self.send_error(403)
        elif self.path == "/flaky" and not os.path.exists("/tmp/tried"): open("/tmp/tried", "w"); self.send_error(503)
        elif self.path == "/away": self.send_response(302); self.send_header("Location", "http://127.0.0.1:8001/a.html"); self.end_headers()
        else:
            if self.path == "/flaky": self.path = "/a.html"
            super().do_GET()
for p in (8001, 8002): threading.Thread(target=http.server.ThreadingHTTPServer(("127.0.0.1", p), H).serve_forever).start()
PY
python3 /tmp/shop.py & trap 'kill %1' EXIT; sleep 1
printf 'User-agent: *\nDisallow: /secret\n' > /tmp/shop/robots.txt
page() { printf '<html><script type="application/ld+json">%s</script></html>' "$2" > "/tmp/shop/$1"; }
offer() { echo "{\"@type\":\"Product\",\"name\":\"$1\",\"offers\":{\"@type\":\"Offer\",\"price\":\"$2\",\"priceCurrency\":\"${4:-EUR}\",\"availability\":\"https://schema.org/${3:-InStock}\"}}"; }
watch() { : > watch.toml; local i="$1"; shift; printf '[[item]]\nname = "SSD"\nlimit = %s\nmatch = "1[.,]92"\nnot = "SAS"\ncheck = "Ask for SMART."\n' "$i" > watch.toml
          for u in "$@"; do printf '[[item.source]]\nshop = "%s"\nurl = "http://%s"\n' "${u##*/}" "$u" >> watch.toml; done; }
export PRICE_WATCH_PAUSE=0 A=localhost:8001
day() { env PRICE_WATCH_DATE="$1" python3 check.py; }
note() { grep -q ",$1,.*,$2\$" history.csv; }

echo "- reading"
page a.html "$(offer 'Samsung 1.92TB SATA' 399.99)"
watch 280 $A/a.html
check "a price" day 2027-01-02
check "in the history" grep -q '^2027-01-02,SSD,a.html,399.99,Samsung 1.92TB SATA,' history.csv
check "in the table" grep -q '| SSD | 280.00 € | 399.99 € |  | .* | wait |' README.md
check "the first time it says that it works" grep -q "is running" news.md
refute "above the limit is no news" grep -q "SSD" news.md
check "says who it is" grep -q 'servarr-price-watch' /tmp/requests
page list.html "[$(offer 'Samsung 1.92TB SAS' 50),$(offer 'Intel 960GB SATA' 60),$(offer 'Intel 1,92TB SATA' 70 OutOfStock),$(offer 'Dell 1.92TB' 80 InStock USD),$(offer 'Dell 1.92 TB SATA' '1.310,50'),$(offer 'HP 1.92 TB SATA' '1,420.00')]"
watch 280 $A/list.html; check "a list page" day 2027-01-02
check "takes the cheapest that fits, is in stock and in euros" grep -q '^2027-01-02,SSD,list.html,1310.50,Dell 1.92 TB SATA' history.csv
check "a second run on one day replaces the first" test "$(wc -l < history.csv)" -eq 2
page evil.html "$(offer '1.92 @someone [x](http:\/\/evil) www.evil.com <img> | `a`' 300)"
watch 280 $A/evil.html; check "a page with tricks in its title" day 2027-01-02
refute "they do not reach the table" grep -E '@someone|http://evil|www\.|<img>|`a`' README.md

echo '<b id="p">1.382,00 €</b><i class="green">' > /tmp/shop/own.html
own() { watch 280 $A/own.html; printf "price = 'id=\"p\">([^<]+)'\nstock = 'class=\"green\"'\n" >> watch.toml; }
own; check "a shop without such data, with patterns" day 2027-01-02
check "its price" grep -q '^2027-01-02,SSD,own.html,1382.00,' history.csv
echo '<b id="p">1.382,00 €</b><i class="red">' > /tmp/shop/own.html; watch 280 $A/evil.html $A/own.html; printf "price = 'id=\"p\">([^<]+)'\nstock = 'class=\"green\"'\n" >> watch.toml
day 2027-01-02 > /dev/null; check "sold out there" grep -q ',own.html,,.*,sold out$' history.csv

echo 'x.push({"n":"HP 1.92TB 2.5\" SATA","p":"310.00"});x.push({"n":"HP 1.92TB SAS","p":"9.00"})' > /tmp/shop/js.html
watch 280 $A/js.html; echo "list = '\"n\":\"((?:[^\"\\\\]|\\\\.)+)\",\"p\":\"([\d.]+)\"'" >> watch.toml; echo "add_vat = 21" >> watch.toml
check "a list in a script, prices without VAT" day 2027-01-02
check "the right one, with VAT" grep -q '^2027-01-02,SSD,js.html,375.10,"HP 1.92TB 2.5"" SATA"' history.csv
check "robots.txt with wildcards" python3 - <<'PY'
import check
r = check.rules_for("User-agent: a\nUser-agent: b\nDisallow: /\n\nUser-Agent: *\nDisallow: /*?\nAllow: /*?*ts=\nDisallow: /x/*.php$ # c\nDisallow:\n", check.AGENT)
ok = lambda u: check.allowed(r, "https://s" + u)
assert ok("/") and ok("/p/a") and not ok("/p?a=1") and ok("/p?a=1&ts=2") and not ok("/x/a.php") and ok("/x/a.php7")
r = check.rules_for("User-agent: servarr-price-watch\nDisallow: /\nUser-agent: *\nAllow: /", check.AGENT); assert not ok("/p")
assert check.allowed(check.rules_for("", check.AGENT), "https://s/p")
PY

echo "- refusals"
page gone.html "$(offer '1.92' 5 SoldOut)"
watch 280 $A/a.html $A/secret/a.html $A/blocked $A/nothing $A/gone.html $A/away $A/flaky localhost:8002/a.html
: > /tmp/requests; check "the others still count" day 2027-01-03
check "robots.txt is obeyed" note a.html 'not allowed by robots.txt'
refute "without asking for the page" grep -q '/secret' /tmp/requests
check "refused" note blocked 'refused (403)'
check "gone" note nothing 'page is gone'
check "sold out" note gone.html 'sold out'
check "another site is not followed" note away 'sends to another site'
check "a short failure is tried again" grep -q '^2027-01-03,SSD,flaky,399.99' history.csv
check "a shop that hides its robots.txt is left alone" test "$(grep '^8002' /tmp/requests | grep -o ' /[a-z.]*' | sort -u)" = " /robots.txt"
watch 280 localhost:8009/a.html; refute "nothing at all: the job fails, so GitHub tells you" day 2027-01-03

echo "- news"
rm history.csv; watch 280 $A/a.html; day 2027-01-02 >/dev/null; check "first" test -e news.md
page a.html "$(offer 'Samsung 1.92TB SATA' 379.99)"; day 2027-01-09 >/dev/null
refute "5% less is no news" test -e news.md
check "but it is in the table" grep -q '| -5% |' README.md
page a.html "$(offer 'Samsung 1.92TB SATA' 300)"; day 2027-01-16 >/dev/null; check "21% less is" grep -q '379.99 € → 300.00 € (-21%)' news.md
page a.html "$(offer 'Samsung 1.92TB SATA' 275)"; day 2027-01-23 >/dev/null; check "at the limit" grep -q 'is at your limit\*\*: 275.00 €.*Ask for SMART' news.md
check "and BUY in the table" grep -qF '**BUY**' README.md
day 2027-01-30 >/dev/null; refute "said once, not every week" test -e news.md
rm /tmp/shop/a.html; watch 280 $A/a.html $A/list.html
for d in 02-06 02-13; do day 2027-$d >/dev/null; done; refute "a missing page is no news at first" grep -q 'three times' news.md
day 2027-02-20 >/dev/null; check "the third time it is" grep -q 'a.html has given no price' news.md
day 2027-02-27 >/dev/null; refute "said once" grep -q 'has given no price' news.md

echo "- the real list"
check "is complete" python3 - <<'PY'
import re, tomllib
items = tomllib.load(open("/repo/prices/watch.toml", "rb"))["item"]
assert len({i["name"] for i in items}) == len(items)
for i in items:
    assert i["limit"] > 0 and i["source"], i["name"]; re.compile(i["match"]); re.compile(i.get("not", ""))
    for s in i["source"]: assert s["url"].startswith("https://") and s["shop"], s
PY
finish

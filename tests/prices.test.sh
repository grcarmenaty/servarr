#!/usr/bin/env bash
# prices/check.py against made-up shops on this machine.
source /repo/tests/lib.sh
cp -r /repo/prices /tmp/prices; cd /tmp/prices || exit 1; rm -f history.csv README.md news.md
mkdir -p /tmp/shop
cat > /tmp/shop.py <<'PY'
import http.server, os, sys, threading, time
class H(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a): super().__init__(*a, directory="/tmp/shop")
    def log_message(self, *a): open("/tmp/requests", "a").write(f"{self.server.server_port} {self.path} {self.headers['User-Agent']}\n")
    def do_GET(self):
        if self.server.server_port == 8002 or self.path == "/blocked": self.send_error(403)
        elif self.path == "/flaky" and not os.path.exists("/tmp/tried"): open("/tmp/tried", "w"); self.send_error(503)
        elif self.path == "/slow":
            self.send_response(200); self.end_headers()
            for _ in range(40): self.wfile.write(b"x"); self.wfile.flush(); time.sleep(0.2)
        elif self.path == "/cut": self.send_response(200); self.send_header("Content-Length", "999"); self.end_headers(); self.wfile.write(b"x")
        elif self.path == "/odd": self.send_response(200); self.send_header("Content-Type", "text/html; charset=utf8mb4"); self.end_headers(); self.wfile.write(b"x")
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
note() { grep -q ",$1,.*,$2,[0-9]*\$" history.csv; }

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
day 2027-01-02 > /dev/null; check "sold out there" grep -q ',own.html,,.*,sold out,280$' history.csv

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
page a.html "$(offer 'Samsung 1.92TB SATA' 300)"; day 2027-01-16 >/dev/null; check "21% less is" grep -q 'got cheaper: 300.00 €, was 379.99 €' news.md
page a.html "$(offer 'Samsung 1.92TB SATA' 275)"; day 2027-01-23 >/dev/null; check "at the limit" grep -q 'is at your limit\*\*: 275.00 €.*Ask for SMART' news.md
check "and BUY in the table" grep -qF '**BUY**' README.md
day 2027-01-30 >/dev/null; refute "said once, not every week" test -e news.md
rm /tmp/shop/a.html; watch 280 $A/a.html $A/list.html
for d in 02-06 02-13; do day 2027-$d >/dev/null; done; refute "a missing page is no news at first" grep -q 'has not worked' news.md
day 2027-02-20 >/dev/null; check "the third time it is" grep -q 'page of a.html for .* has not worked three times' news.md
day 2027-02-27 >/dev/null; refute "said once" grep -q 'has not worked' news.md

echo "- the limits of a normal year"
run() { page x.html "$(offer 'x 1.92' "$2" "${4:-InStock}")"; page y.html "$(offer 'y 1.92' 276)"; watch "$3" $A/x.html $A/y.html; day "2027-$1" >/dev/null; }
rm -f history.csv; run 03-06 200 180; run 03-13 200 180 SoldOut; check "the cheapest shop fails: shown" grep -q '| +38% |' README.md
run 03-20 200 180; refute "and comes back: no false news" test -e news.md
run 03-27 170 180; check "at the limit" grep -q 'at your limit' news.md
run 04-03 190 180; run 04-10 175 180; check "again after a pause: said again" grep -q 'at your limit' news.md
run 04-17 174 180; refute "still there: not again" test -e news.md
run 04-24 150 180; check "much cheaper still: said" grep -q 'at your limit.*150.00' news.md
run 05-01 200 180; run 05-08 200 210; check "you raise the limit above the price: said" grep -q 'at your limit' news.md
run 05-08 200 210; refute "a second run that day does not repeat it" test -e news.md
check "but keeps one set of rows" test "$(grep -c ^2027-05-08 history.csv)" -eq 2
printf '<html>x</html>' > /tmp/shop/x.html; watch 280 $A/odd $A/y.html; check "a page in an unknown encoding does not stop the others" day 2027-05-15
check "history without the newer column still works" bash -c "cut -d, -f1-7 history.csv > h && mv h history.csv && PRICE_WATCH_DATE=2027-05-22 python3 check.py"

echo "- odd pages"
rm -f history.csv; page x.html "$(offer 'Fan for 1.92' 25)"; watch 280 $A/x.html $A/y.html; sed -i 's/^limit/min = 80\nlimit/' watch.toml; day 2027-06-05 >/dev/null
check "a fan is not a bargain" note x.html 'nothing that fits'
page x.html '{"@type":"Product","name":"1.92","offers":[{"@type":"Offer","availability":"https://schema.org/OutOfStock","priceSpecification":[{"@type":"UnitPriceSpecification","price":"150.00","priceCurrency":"EUR"}]}]}'
watch 280 $A/x.html $A/y.html; day 2027-06-05 >/dev/null; check "sold out, price one level deeper" note x.html 'sold out'
sed -i 's/OutOf/In/' /tmp/shop/x.html; day 2027-06-05 >/dev/null; check "in stock" grep -q '^2027-06-05,SSD,x.html,150.00' history.csv
echo '<b id="p">Preis auf Anfrage</b><i class="green">' > /tmp/shop/own.html; own
printf '[[item.source]]\nshop = "y"\nurl = "http://%s/y.html"\n' $A >> watch.toml; check "price on request does not stop the others" day 2027-06-05
check "and has no price" note own.html 'nothing that fits'
echo '<b id="p">250,00 €</b><i class="green">' > /tmp/shop/own.html; own; echo 'add_vat = 21' >> watch.toml; day 2027-06-05 >/dev/null; check "VAT is added there too" grep -q ',own.html,302.50,' history.csv
watch 280 $A/slow $A/cut $A/y.html; check "slow and cut pages do not stop the others" env PRICE_WATCH_PAGE_TIME=1 PRICE_WATCH_DATE=2027-06-05 python3 check.py
check "slow" note slow 'too slow'
rm history.csv; run 07-03 170 180; for d in 07-10 07-17; do run $d 170 180 SoldOut; done; sed -i 's/276/290/' /tmp/shop/y.html; run 07-24 172 180; check "a new offer after weeks without one: said" grep -q 'at your limit' news.md
rm history.csv; watch 280 $A/never $A/y.html; for d in 1 2 3; do day 2027-08-0$d >/dev/null; done; check "a page that never worked is reported too" grep -q 'has not worked' news.md
check "numbers" python3 - <<'PY'
from check import number as n
for t, w in {"1.478,21": 1478.21, "1,478.21 EUR": 1478.21, "1 478,21 €": 1478.21, "399.99": 399.99, "1.478": 1478, "99,9": 99.9, "199.9900": 199.99, "340.909091": 340.909091, "ab 382,00 € inkl. 19% MwSt": 382, "1478.21": 1478.21, "": None, None: None, "x": None, 250: 250}.items(): assert n(t) == w, (t, n(t))
PY
check "the filters of the real list" python3 - <<'PY'
import re, tomllib
I = {i["name"]: i for i in tomllib.load(open("/repo/prices/watch.toml", "rb"))["item"]}
def ok(item, title): i = I[item]; return bool(re.search(i["match"], title, re.I)) and not re.search(i.get("not", "(?!)"), title, re.I)
P, S, B = "Tesla P40 24 GB, used", "SSD 1.92 TB, used, eBay", "SSD 3.84 TB, used"
for t in ("Nvidia Tesla P40 24GB GPU GDDR5 PCIE x16 Accelerator Card 900-2G610-0000-000", "NVIDIA Tesla P40 24GB con kit de ventilador"): assert ok(P, t), t
for t in ("NVIDIA Tesla P40 24GB faulty", "Tesla P40 defekt", "Tesla P40 no funciona", "Nvidia Quadro P400"): assert not ok(P, t), t
for t in ('SAMSUNG PM883 MZ-7LH1T90 1,92TB SATA 6,0Gbps 2,5in SSD', "Kingston DC500M 1.92TB Enterprise SSD SATA 2.5\" SEDC500M/1920G"): assert ok(S, t), t
for t in ("PM883 240GB 480GB 960GB 1.92TB 3.84TB SATA", "1.92TB SAS SSD", "HP 1.92TB NVMe U.2", "Samsung PM883 960GB", "10x 1.92TB SATA"): assert not ok(S, t), t
assert ok(B, "Micron 5300 PRO 3.84TB 3840GB 2.5\" SATA") and not ok(B, "1.92TB / 3.84TB SATA SSD")
for i in I.values(): assert 0 < i["min"] < i["limit"], i["name"]
PY

echo "- the job on GitHub"
python3 -c "import yaml;j=yaml.safe_load(open('/repo/.github/workflows/price-watch.yml'));open('/tmp/due','w').write([s for s in j['jobs']['check']['steps'] if s.get('id')=='due'][0]['run'])"
due() { mkdir -p /tmp/w/prices; : > /tmp/out; printf 'date,item\n2020-01-01,x\n%s,x\n' "$(date -d "$2" +%F)" > /tmp/w/prices/history.csv; (cd /tmp/w && GITHUB_EVENT_NAME="$1" GITHUB_OUTPUT=/tmp/out bash -e /tmp/due); grep -q yes /tmp/out; }
check "checks after a week" due schedule '7 days ago'
refute "the backup time does nothing after a check today" due schedule today
refute "nor after one yesterday" due schedule yesterday
check "but it does after two days" due schedule '2 days ago'
check "a changed limit is always checked at once" due push today
rm /tmp/w/prices/history.csv; check "the very first time" bash -c 'cd /tmp/w; : > /tmp/out; GITHUB_EVENT_NAME=schedule GITHUB_OUTPUT=/tmp/out bash -e /tmp/due; grep -q yes /tmp/out'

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

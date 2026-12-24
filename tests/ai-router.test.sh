#!/usr/bin/env bash
# ai/haproxy.cfg with a real HAProxy and pretend model servers that come and go.
source /repo/tests/lib.sh
cat > /tmp/srv.py <<'P'
# srv.py <ip> <name> <model>: 503 until /tmp/ready.<name> exists, like llama-server
import http.server, json, os, sys
ip, name, model = sys.argv[1:]
class H(http.server.BaseHTTPRequestHandler):
    def send(s, code, d):
        b = json.dumps(d, separators=(",", ":")).encode(); s.send_response(code)
        s.send_header("Content-Length", str(len(b))); s.end_headers(); s.wfile.write(b)
    def do_GET(s):
        if s.headers.get("Authorization") not in ("Bearer router", "Bearer user"): return s.send(401, {})
        if not os.path.exists("/tmp/ready." + name): return s.send(503, {"error": "Loading model"})
        s.send(200, {"data": [{"id": model}]})
    def do_POST(s):
        s.rfile.read(int(s.headers.get("Content-Length", 0)))
        s.send(200 if s.headers.get("Authorization") == "Bearer user" else 401, {})
    def log_message(s, *a): pass
http.server.ThreadingHTTPServer.address_family = 2
class S(http.server.ThreadingHTTPServer):
    def server_bind(s): import socketserver; socketserver.TCPServer.server_bind(s); s.server_name, s.server_port = ip, 8080
S((ip, 8080), H).serve_forever()
P
# faster checks than in real life; everything else is the shipped file
sed -E 's/inter 5s/inter 300ms/; s/bind :/bind 127.0.0.1:/' /repo/ai/haproxy.cfg > /tmp/h.cfg
export LLAMA_KEY_ROUTER=router GPU1_IP=127.0.1.16 GPU2_IP=127.0.1.17 GPU3_IP=127.0.1.18 CPU_LLAMA=127.0.1.9:8080
haproxy -c -f /tmp/h.cfg >/tmp/chk 2>&1; rc=$?
refute "without warnings" grep -qi warning /tmp/chk
check "Debian's HAProxy accepts the file ($(haproxy -v | grep -oE '3\.[0-9]+\.[0-9]+' | head -1))" test $rc -eq 0
srv() { python3 /tmp/srv.py "$1" "$2" "$3" & }
touch /tmp/ready.cpu; srv 127.0.1.9 cpu local-main
haproxy -f /tmp/h.cfg >/tmp/hap.log 2>&1 &
by() { curl -s -m 5 -o /dev/null -D - -H "Authorization: Bearer ${KEY:-user}" ${CHAT:+-H "X-OpenWebUI-Chat-Id: $CHAT"} -d '{}' "http://127.0.0.1:${PORT:-8080}/v1/chat/completions" | tr -d '\r' | sed -n 's/^x-served-by: //pI; s/^HTTP[^ ]* \([0-9]*\).*/\1/p' | tr '\n' ' '; }
soon() { for _ in $(seq 25); do [[ "$(by)" == "$1 " ]] && return 0; sleep .2; done; echo "last answer: $(by)"; return 1; }

check "no card: the CPU answers" soon "200 cpu"
srv 127.0.1.17 gpu2 local-main; sleep 1.5
check "a card that is still loading is left alone" test "$(by)" = "200 cpu "
touch /tmp/ready.gpu2; check "loaded: it takes over by itself" soon "200 gpu2"
touch /tmp/ready.gpu1; srv 127.0.1.16 gpu1 local-main; check "a second card joins" soon "200 gpu1"
same=1; for c in a b c d e; do one="$(CHAT=$c by)"; for _ in 1 2 3; do [[ "$(CHAT=$c by)" == "$one" ]] || same=0; done; done
check "a chat stays on its card" test $same -eq 1
check "a wrong key is refused" test "$(KEY=x by | cut -d' ' -f1)" = 401
check "nobody serves another model yet" test "$(PORT=8081 by | cut -d' ' -f1)" = 503
touch /tmp/ready.gpu3; srv 127.0.1.18 gpu3 local-dense; g3=$!
check "a card with another job answers on 8081" env bash -c "$(declare -f by soon); PORT=8081 soon '200 gpu3'"
main=1; for _ in 1 2 3 4 5 6; do [[ "$(by)" == *gpu3* ]] && main=0; done
check "and never as local-main" test $main -eq 1
kill %3; check "node2 dies: node1 carries on" soon "200 gpu1"
rm /tmp/ready.gpu1; check "the last card fails: back to the CPU" soon "200 cpu"
check "status page" bash -c 'curl -s http://127.0.0.1:8404/ | grep -q gpu_main'
finish

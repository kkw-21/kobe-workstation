#!/bin/zsh
# Builds test/desk_link.swift and runs the "desk" exchange between two copies
# on this Mac, on a spare port, without touching the installed bridges.
#   ./test/desk_link.sh
set -euo pipefail
cd "${0:A:h}/.."
work="$(/usr/bin/mktemp -d)"
trap '[[ -n "${server:-}" ]] && kill $server 2>/dev/null; /bin/rm -rf "$work"' EXIT
/bin/cp test/desk_link.swift "$work/main.swift"   # top-level code must be in main.swift
/usr/bin/swiftc "$work/main.swift" menu/desk.swift menu/usage.swift shared/peer_link.swift -o "$work/desk_link"
printf 'role = receiver\nport = 47890\nsecret = desk-link-test\n' > "$work/receiver.conf"
printf 'role = sender\npeer_host = 127.0.0.1\nport = 47890\nsecret = desk-link-test\ntimeout_ms = 500\n' > "$work/sender.conf"
printf 'board_url = http://127.0.0.1:47891\n' >> "$work/sender.conf"
KOBE_WORKSTATION_PEER_CONF="$work/receiver.conf" "$work/desk_link" serve 2>/dev/null &
server=$!
/bin/sleep 1
KOBE_WORKSTATION_PEER_CONF="$work/sender.conf" "$work/desk_link" 2>/dev/null

# The sender's round: this Mac's reading and the peer's, posted to the board.
# A recorder stands in for the board and keeps each request.
/usr/bin/python3 - "$work" <<'PY' &
import http.server, sys
class Recorder(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        open(sys.argv[1] + "/posts", "ab").write(self.path.encode() + b" " + body + b"\n")
        self.send_response(200); self.end_headers(); self.wfile.write(b"{}")
    def log_message(self, *args): pass
http.server.HTTPServer(("127.0.0.1", 47891), Recorder).serve_forever()
PY
recorder=$!
/bin/sleep 1
KOBE_WORKSTATION_PEER_CONF="$work/sender.conf" "$work/desk_link" report 2>/dev/null
kill $recorder 2>/dev/null
/usr/bin/python3 - "$work/posts" <<'PY'
import json, sys
posts = [line.split(" ", 1) for line in open(sys.argv[1], encoding="utf-8").read().splitlines()]
assert [path for path, _ in posts] == ["/api/board/machine"] * 2, f"expected two posts, got {[p for p, _ in posts]}"
own, peer = (json.loads(body) for _, body in posts)
assert own["local"] is True and peer["local"] is False, "local flags are wrong"
assert own["displays"] and own["displays"] == peer["displays"] and "rev" in own, "posted readings are wrong"
print("PASS: sender posted its own desk (local) and the peer's, once each")
PY

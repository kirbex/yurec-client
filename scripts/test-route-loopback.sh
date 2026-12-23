#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
: "${SING_BOX_BINARY:?Set SING_BOX_BINARY to the absolute path of a local sing-box executable}"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -parse-as-library -module-cache-path "${SWIFT_MODULE_CACHE_PATH:-$scratch/cache}" \
    YurecClient/Managers/RouteCatalog.swift YurecClient/Managers/RouteSelection.swift \
    YurecClient/Managers/RouteProbe.swift Tests/RouteLoopbackTests.swift -o "$scratch/tests"
python3 - "$scratch/tests" "$SING_BOX_BINARY" <<'PY'
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
import subprocess
import sys
import threading

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(self.server.label)

    def log_message(self, *args):
        pass

servers = []
try:
    for label in (b"A", b"B"):
        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        server.label = label
        servers.append(server)
        threading.Thread(target=server.serve_forever, daemon=True).start()
    subprocess.run(sys.argv[1:] + [str(s.server_port) for s in servers], check=True,
                   timeout=40 * int(os.environ.get("ROUTE_TEST_CYCLES", "1")))
finally:
    for server in servers:
        server.shutdown()
        server.server_close()
PY

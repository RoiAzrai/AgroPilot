#!/usr/bin/env python3
"""A local stand-in for the npm registry's audit endpoint. Standard library only.

    python3 fake_npm_registry.py REPORT.json   # prints the port, then serves

`npm audit` POSTs the lockfile's packages to <registry>/-/npm/v1/security/advisories/bulk
and judges the advisories it gets back. This server answers that request with the
fixture file, byte for byte, so `npm audit --audit-level=critical --registry=...` runs
unchanged against a report we control. Every other request gets 404 (npm then reports
"No fix available"; for the bulk call it falls back to /audits/quick and errors).
"""

import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BULK = "/-/npm/v1/security/advisories/bulk"


def make_handler(body: bytes):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt, *args) -> None:
            sys.stderr.write("fake registry: " + (fmt % args) + "\n")

        def _reply(self, status: int, payload: bytes = b"") -> None:
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def do_POST(self) -> None:
            self.rfile.read(int(self.headers.get("Content-Length") or 0))
            if self.path == BULK:
                self._reply(200, body)
            else:
                self._reply(404)

        def do_GET(self) -> None:
            self._reply(404)

    return Handler


def main() -> None:
    with open(sys.argv[1], "rb") as handle:
        body = handle.read()
    server = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(body))
    print(server.server_address[1], flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()

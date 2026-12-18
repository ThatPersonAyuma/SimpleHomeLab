#!/usr/bin/env python3
"""Zero-dependency smoke-test HTTP server (stdlib only, 64 MB budget).

Echoes X-Forwarded-Prefix and X-Forwarded-For so Tailscale Funnel -> Caddy ->
container routing can be verified end to end.
"""
import json
import os
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BIND_HOST = os.environ.get("BIND_HOST", "0.0.0.0")
BIND_PORT = int(os.environ.get("PORT", "8000"))


class SmokeHandler(BaseHTTPRequestHandler):
    server_version = "homelab-smoke/1.0"

    def _send_json(self, code, payload):
        data = json.dumps(payload, sort_keys=True).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path in ("/health", "/healthz"):
            self._send_json(200, {"status": "ok"})
            return
        self._send_json(
            200,
            {
                "service": "smoke-test",
                "path": self.path,
                "host": self.headers.get("Host"),
                "x_forwarded_prefix": self.headers.get("X-Forwarded-Prefix"),
                "x_forwarded_for": self.headers.get("X-Forwarded-For"),
                "x_forwarded_host": self.headers.get("X-Forwarded-Host"),
            },
        )

    def do_HEAD(self):
        self.do_GET()

    def log_message(self, fmt, *args):
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))


def main():
    ThreadingHTTPServer((BIND_HOST, BIND_PORT), SmokeHandler).serve_forever()


if __name__ == "__main__":
    main()

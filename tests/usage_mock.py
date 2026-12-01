#!/usr/bin/env python3
import json, sys, time
from http.server import BaseHTTPRequestHandler, HTTPServer

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 8766
hits = {}
by_token = {}


def usage_body():
    now = int(time.time())
    return {
        "five_hour": {"utilization": 63.0, "resets_at": "2099-01-01T00:00:00Z"},
        "seven_day": {"utilization": 38.0, "resets_at": "2099-01-01T00:00:00Z"},
        "rate_limit": {
            "primary_window": {"used_percent": 63, "limit_window_seconds": 18000, "reset_at": now + 5400},
            "secondary_window": {"used_percent": 38, "limit_window_seconds": 604800, "reset_at": now + 200000},
        },
    }


class H(BaseHTTPRequestHandler):
    def reply(self, code, body, headers=None):
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(json.dumps(body).encode())

    def do_GET(self):
        if self.path == "/count":
            return self.reply(200, hits)
        if self.path == "/reset":
            hits.clear(); by_token.clear()
            return self.reply(200, {})
        token = (self.headers.get("Authorization") or "").replace("Bearer ", "")
        hits[token] = hits.get(token, 0) + 1
        n = hits[token]
        if token == "good-token":
            return self.reply(200, usage_body())
        if token == "rl-once-token":
            if n == 1:
                return self.reply(429, {"error": {"type": "rate_limit_error"}}, {"Retry-After": "2"})
            return self.reply(200, usage_body())
        if token == "rl-noheader-token":
            return self.reply(429, {"error": {"type": "rate_limit_error"}})
        if token == "snap-then-rl-token":
            if n == 1:
                return self.reply(200, usage_body())
            return self.reply(429, {"error": {"type": "rate_limit_error"}}, {"Retry-After": "240"})
        return self.reply(401, {"error": {"type": "authentication_error", "message": "invalid bearer token"}})

    def log_message(self, *a):
        pass


HTTPServer(("127.0.0.1", PORT), H).serve_forever()

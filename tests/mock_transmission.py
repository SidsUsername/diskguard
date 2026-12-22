#!/usr/bin/env python3
"""Fake Transmission RPC server + notification sink for the diskguard tests.

Endpoints
  POST /transmission/rpc   Transmission RPC (session-get, torrent-get/stop/start)
  POST /ntfy               records an ntfy notification
  POST /webhook            records a JSON webhook notification
  GET  /_state             dump everything as JSON
  POST /_control           merge JSON into the state (torrents, auth, ...)
"""
import base64
import json
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SESSION_ID = "test-session-id-123"
LOCK = threading.Lock()
STATE = {
    "torrents": [],        # {"hashString", "status", "complete"}
    "notifications": [],   # successful deliveries
    "failed": {"ntfy": 0, "webhook": 0},
    "fail_next": {"ntfy": 0, "webhook": 0},
    "auth": None,          # "user:pass" or None
    "require_host": None,  # Host header that must be sent, else HTTP 421
    "rpc_calls": 0,
    "handshakes": 0,
}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):  # silence
        pass

    def _send(self, code, body=b"", headers=None, ctype="application/json"):
        if isinstance(body, str):
            body = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/_state":
            with LOCK:
                return self._send(200, json.dumps(STATE))
        self._send(404, "not found", ctype="text/plain")

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.path == "/transmission/rpc":
            return self._rpc(raw)
        if self.path in ("/ntfy", "/webhook"):
            return self._notify(self.path[1:], raw)
        if self.path == "/_control":
            with LOCK:
                STATE.update(json.loads(raw))
            return self._send(200, "{}")
        self._send(404, "not found", ctype="text/plain")

    def _notify(self, channel, raw):
        with LOCK:
            if STATE["fail_next"][channel] > 0:
                STATE["fail_next"][channel] -= 1
                STATE["failed"][channel] += 1
                return self._send(500, "boom", ctype="text/plain")
            entry = {"channel": channel}
            if channel == "ntfy":
                entry.update(
                    title=self.headers.get("Title"),
                    priority=self.headers.get("Priority"),
                    tags=self.headers.get("Tags"),
                    auth=self.headers.get("Authorization"),
                    message=raw.decode(),
                )
            else:
                entry.update(json.loads(raw))
            STATE["notifications"].append(entry)
        self._send(200, "ok", ctype="text/plain")

    def _rpc(self, raw):
        with LOCK:
            host = self.headers.get("Host", "").split(":")[0]
            if STATE["require_host"] and host != STATE["require_host"]:
                return self._send(421, "Misdirected Request", ctype="text/plain")
            if STATE["auth"]:
                want = "Basic " + base64.b64encode(STATE["auth"].encode()).decode()
                if self.headers.get("Authorization") != want:
                    return self._send(
                        401, "Unauthorized",
                        {"WWW-Authenticate": 'Basic realm="Transmission"'}, "text/plain")
            if self.headers.get("X-Transmission-Session-Id") != SESSION_ID:
                STATE["handshakes"] += 1
                return self._send(
                    409, "409: Conflict", {"X-Transmission-Session-Id": SESSION_ID}, "text/html")
            STATE["rpc_calls"] += 1
            req = json.loads(raw)
            method, args = req.get("method"), req.get("arguments", {})
            if method == "session-get":
                result = {"version": "4.0.5 (mock)"}
            elif method == "torrent-get":
                fields = args.get("fields", [])
                result = {"torrents": [{k: t[k] for k in fields if k in t} for t in STATE["torrents"]]}
            elif method in ("torrent-stop", "torrent-start"):
                ids = args.get("ids")
                for t in STATE["torrents"]:
                    if ids is None or t["hashString"] in ids:
                        if method == "torrent-stop":
                            t["status"] = 0
                        else:
                            t["status"] = 6 if t.get("complete") else 4
                result = {}
            else:
                return self._send(200, json.dumps({"arguments": {}, "result": "no method name"}))
            self._send(200, json.dumps({"arguments": result, "result": "success"}))


if __name__ == "__main__":
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    with open(sys.argv[1], "w") as f:
        f.write(str(server.server_address[1]))
    server.serve_forever()

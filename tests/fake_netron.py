"""A stand-in NETRON EN4 on 127.0.0.1:8088, built from a real node's JSON (tests/fixtures).
POST /save_dmx_port updates its port table the way the real firmware does."""
import json, os, sys, urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer
D = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures") + os.sep
state = {n: json.loads(open(D + n).read()) for n in ("Setting.json", "index.json", "DMXPorts.json", "DMXPortsGet.json")}
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, fmt, *a): print("LOG", fmt % a, flush=True)
    def _send(self, code, body):
        b = body.encode()
        self.send_response(code); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        n = self.path.lstrip("/")
        if n in state:
            body = json.dumps(state[n], separators=(",", ":"))
            if n == "DMXPorts.json": body += " " * 300      # the real node pads this file
            self._send(200, body)
        else: self._send(404, "")
    def do_POST(self):
        raw = self.rfile.read(int(self.headers["Content-Length"])).decode()
        print("POST", self.path, raw, flush=True)
        f = dict(urllib.parse.parse_qsl(raw, keep_blank_values=True))
        idx = int(f.pop("idx")); f.pop("EndFlag", None)
        p = state["DMXPorts.json"][idx - 1]
        for k, v in f.items(): p[k] = v if k == "ptLabel" else int(v)
        self._send(200, "")
HTTPServer(("127.0.0.1", 8088), H).serve_forever()

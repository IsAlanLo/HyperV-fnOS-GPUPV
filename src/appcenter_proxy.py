#!/usr/bin/env python3
"""HTTP-over-unix-socket proxy in front of the fnOS app center.

Why this exists
---------------
ai_manager (the photo album AI) refuses to enable GPU acceleration unless the
app center reports an installed app named "Nvidia" from source "sysapp" - it
builds the key "Nvidia@sysapp" and looks it up in the installed list.  Under
GPU-P there is no PCI NVIDIA driver package to install (the guest uses the
host's WSL userland through /dev/dxg), so that entry never exists and the
toggle stays off.

This proxy forwards every request to the real app center socket and, for
GET /rpc/v1/app/installed only, appends one synthetic entry to the installed
list.  The real app center database is not touched.  If anything about the
response is unexpected the original bytes are returned unchanged, so a broken
proxy degrades to "no GPU in the photo app", never to a broken app center.

usage: appcenter_proxy.py [--listen PATH] [--upstream PATH]
env:   GPUP_PROXY_LISTEN, GPUP_PROXY_UPSTREAM, GPUP_PROXY_APP_NAME,
       GPUP_PROXY_APP_SOURCE, NVIDIA_SMI
"""
import argparse
import http.client
import json
import os
import socket
import socketserver
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler

LISTEN = os.environ.get("GPUP_PROXY_LISTEN", "/run/fnos-gpup-ai/appcenter.sock")
UPSTREAM = os.environ.get("GPUP_PROXY_UPSTREAM", "/run/com.trim.app.center.sock")
TARGET_PATH = "/rpc/v1/app/installed"
NVIDIA_SMI = os.environ.get("NVIDIA_SMI", "/usr/lib/wsl/lib/nvidia-smi")

APP_NAME = os.environ.get("GPUP_PROXY_APP_NAME", "Nvidia")
APP_SOURCE = os.environ.get("GPUP_PROXY_APP_SOURCE", "sysapp")

FAKE_APP = {
    "app_name": "Nvidia-Driver-580",
    "name": APP_NAME,
    "source": APP_SOURCE,
    "version": "580.97",
    "status": "running",
    "install_type": "root",
    "path": "/var/apps/Nvidia-Driver-580",
    "is_uninstall": False,
    "is_stop": False,
    "is_docker": False,
    "manual_install": False,
}

_gpu_ok = False
_gpu_checked = 0.0
_gpu_lock = threading.Lock()


def gpu_present():
    """True when exactly one NVIDIA GPU is visible.  Cached for 60 s."""
    global _gpu_ok, _gpu_checked
    with _gpu_lock:
        now = time.time()
        if now - _gpu_checked < 60:
            return _gpu_ok
        try:
            out = os.popen("%s --query-gpu=name --format=csv,noheader 2>/dev/null"
                           % NVIDIA_SMI).read()
            _gpu_ok = len([r for r in out.splitlines() if r.strip()]) == 1
        except Exception:
            _gpu_ok = False
        _gpu_checked = now
        return _gpu_ok


def _is_app_list(val, key):
    if val:
        return all(isinstance(e, dict) and "name" in e for e in val)
    return key in ("list", "apps", "installed")


def _inject(node):
    """Append FAKE_APP to every installed-app list found in the tree."""
    hit = False
    if isinstance(node, dict):
        for key, val in node.items():
            if isinstance(val, list) and _is_app_list(val, key):
                if not any(isinstance(e, dict) and e.get("name") == APP_NAME
                           for e in val):
                    val.append(dict(FAKE_APP))
                hit = True
            elif _inject(val):
                hit = True
    elif isinstance(node, list):
        if _is_app_list(node, None):
            if not any(isinstance(e, dict) and e.get("name") == APP_NAME
                       for e in node):
                node.append(dict(FAKE_APP))
            return True
        for item in node:
            if _inject(item):
                hit = True
    return hit


def patch_body(body):
    try:
        doc = json.loads(body)
    except Exception:
        return body
    if not _inject(doc):
        return body
    return json.dumps(doc, separators=(",", ":")).encode()


class Upstream(http.client.HTTPConnection):
    def __init__(self):
        super().__init__("localhost")
        self.unix_path = UPSTREAM

    def connect(self):
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(30)
        sock.connect(self.unix_path)
        self.sock = sock


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def _forward(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else None
        headers = {k: v for k, v in self.headers.items()
                   if k.lower() not in ("host", "connection")}
        try:
            conn = Upstream()
            conn.request(self.command, self.path, body=body, headers=headers)
            resp = conn.getresponse()
            data = resp.read()
            status = resp.status
            out_headers = [(k, v) for k, v in resp.getheaders()
                           if k.lower() not in ("transfer-encoding",
                                                "content-length", "connection")]
        except Exception as exc:
            sys.stderr.write("appcenter_proxy: upstream failed: %s\n" % exc)
            self.send_error(502, "upstream unavailable")
            return

        if self.path.split("?")[0] == TARGET_PATH and gpu_present():
            data = patch_body(data)

        self.send_response(status)
        for key, val in out_headers:
            self.send_header(key, val)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_GET = _forward
    do_POST = _forward
    do_PUT = _forward
    do_DELETE = _forward


class Server(socketserver.ThreadingUnixStreamServer):
    daemon_threads = True
    allow_reuse_address = True

    def get_request(self):
        req, _ = super().get_request()
        return req, ("unix", 0)


def main():
    global LISTEN, UPSTREAM
    ap = argparse.ArgumentParser()
    ap.add_argument("--listen", default=LISTEN)
    ap.add_argument("--upstream", default=UPSTREAM)
    args = ap.parse_args()
    LISTEN, UPSTREAM = args.listen, args.upstream

    if os.path.exists(LISTEN):
        os.unlink(LISTEN)
    srv = Server(LISTEN, Handler)
    os.chmod(LISTEN, 0o660)
    sys.stderr.write("appcenter_proxy: listening on %s -> %s\n"
                     % (LISTEN, UPSTREAM))
    srv.serve_forever()


if __name__ == "__main__":
    main()

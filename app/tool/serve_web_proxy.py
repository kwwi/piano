#!/usr/bin/env python3
"""Serve the Flutter web build and forward API calls to the local backend.

The upload page must call the API on the same origin as the page. A browser
that opens a forwarded preview cannot reach the backend at 127.0.0.1:8000.

Usage (from app/, after `flutter build web`):
  python3 tool/serve_web_proxy.py
"""
from __future__ import annotations

import argparse
import http.client
import http.server
from pathlib import Path
from urllib.parse import urlsplit

API_PREFIXES = ("/jobs", "/omr")
HOP_BY_HOP = {
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailers",
    "transfer-encoding",
    "upgrade",
    "host",
    "content-length",
}


def _is_api(path: str) -> bool:
    route = urlsplit(path).path
    return route.startswith(API_PREFIXES)


class Handler(http.server.SimpleHTTPRequestHandler):
    backend_host = "127.0.0.1"
    backend_port = 8000

    def do_GET(self) -> None:
        if _is_api(self.path):
            self._proxy()
            return
        super().do_GET()

    def do_HEAD(self) -> None:
        if _is_api(self.path):
            self._proxy()
            return
        super().do_HEAD()

    def do_POST(self) -> None:
        if _is_api(self.path):
            self._proxy()
            return
        self.send_error(404, "Not found")

    def do_OPTIONS(self) -> None:
        if _is_api(self.path):
            self._proxy()
            return
        self.send_error(404, "Not found")

    def _proxy(self) -> None:
        length = int(self.headers.get("Content-Length", "0") or 0)
        body = self.rfile.read(length) if length else None
        headers = {
            key: value
            for key, value in self.headers.items()
            if key.lower() not in HOP_BY_HOP
        }
        conn = http.client.HTTPConnection(
            self.backend_host, self.backend_port, timeout=600
        )
        try:
            conn.request(self.command, self.path, body=body, headers=headers)
            resp = conn.getresponse()
            payload = resp.read()
        except OSError as exc:
            self.send_error(502, f"Backend unavailable: {exc}")
            return
        finally:
            conn.close()

        self.send_response(resp.status, resp.reason)
        for key, value in resp.getheaders():
            if key.lower() in HOP_BY_HOP:
                continue
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(payload)

    def end_headers(self) -> None:
        # The upload page is opened through a forwarded preview. A cached
        # main.dart.js keeps posting to 127.0.0.1:8000 and the browser reports
        # ERR_CONNECTION_REFUSED.
        self.send_header("Cache-Control", "no-store, max-age=0")
        super().end_headers()

    def log_message(self, fmt: str, *args) -> None:
        super().log_message(fmt, *args)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bind", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8080)
    parser.add_argument("--backend-port", type=int, default=8000)
    parser.add_argument(
        "--directory",
        default=str(Path(__file__).resolve().parents[1] / "build" / "web"),
    )
    args = parser.parse_args()
    Handler.backend_port = args.backend_port

    def factory(*handler_args, **handler_kwargs):
        return Handler(*handler_args, directory=args.directory, **handler_kwargs)

    server = http.server.ThreadingHTTPServer((args.bind, args.port), factory)
    print(
        f"Serving {args.directory} on http://{args.bind}:{args.port}/ "
        f"and proxying /jobs and /omr to 127.0.0.1:{args.backend_port}",
        flush=True,
    )
    server.serve_forever()


if __name__ == "__main__":
    main()

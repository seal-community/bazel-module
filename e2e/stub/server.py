"""Stub Seal artifact server for the e2e test.

Serves out/files/** and requires `Authorization: Basic base64(project:token)`.
It also accepts proxy-style requests (`GET http://host/path`), so Bazel can reach
it through HTTP_PROXY under a real *.sealsecurity.io host name. Every request is
appended to out/server.log.

Usage: server.py <out dir> <port> <project> <token>
"""

import base64
import http.server
import os
import sys
import urllib.parse


def make_handler(out_dir: str, expected: str):
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            url = urllib.parse.urlsplit(self.path)
            host = url.netloc or self.headers.get("Host", "")
            path = urllib.parse.unquote(url.path)
            auth = self.headers.get("Authorization", "")
            authorized = auth == expected
            target = os.path.realpath(os.path.join(out_dir, "files", path.lstrip("/")))
            inside = target.startswith(os.path.realpath(os.path.join(out_dir, "files")) + os.sep)
            status = 401 if not authorized else 200 if inside and os.path.isfile(target) else 404
            with open(os.path.join(out_dir, "server.log"), "a") as log:
                log.write(f"{status} host={host} path={path} authorization={'valid' if authorized else repr(auth[:6] + '...' if auth else '')} user-agent={self.headers.get('User-Agent', '')}\n")
            if status != 200:
                self.send_error(status)
                return
            with open(target, "rb") as f:
                data = f.read()
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def log_message(self, *args):
            pass

    return Handler


def main(out_dir: str, port: str, project: str, token: str) -> None:
    expected = "Basic " + base64.b64encode(f"{project}:{token}".encode()).decode()
    http.server.ThreadingHTTPServer(("127.0.0.1", int(port)), make_handler(out_dir, expected)).serve_forever()


if __name__ == "__main__":
    main(*sys.argv[1:5])

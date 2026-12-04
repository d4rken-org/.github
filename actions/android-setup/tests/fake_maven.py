"""Fake Maven repository for the android-setup tests.

Serves --root as a Maven repository on 127.0.0.1, 404s anything missing, appends every
request path to --log and writes the bound port to --port-file once it is listening.

  --mode 503         answer 503 to every request
  --missing PATH     answer 404 for PATH (relative to the repository root), serve the rest
"""

import argparse
import http.server
import os
import posixpath
import threading
import urllib.parse


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", required=True)
    parser.add_argument("--log", required=True)
    parser.add_argument("--port-file", required=True)
    parser.add_argument("--mode", choices=["serve", "503"], default="serve")
    parser.add_argument("--missing", default=None)
    args = parser.parse_args()

    root = os.path.realpath(args.root)
    missing = args.missing.strip("/") if args.missing else None
    log_lock = threading.Lock()

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format, *log_args):
            pass

        def _respond(self, send_body):
            path = urllib.parse.unquote(urllib.parse.urlsplit(self.path).path)
            with log_lock, open(args.log, "a", encoding="utf-8") as log:
                log.write(f"{self.command} {path}\n")

            if args.mode == "503":
                return self._status(503)
            relative = posixpath.normpath(path).lstrip("/")
            if relative == missing:
                return self._status(404)
            file = os.path.realpath(os.path.join(root, relative))
            if not file.startswith(root + os.sep) or not os.path.isfile(file):
                return self._status(404)
            with open(file, "rb") as f:
                body = f.read()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if send_body:
                self.wfile.write(body)

        def _status(self, code):
            self.send_response(code)
            self.send_header("Content-Length", "0")
            self.end_headers()

        def do_GET(self):
            self._respond(True)

        def do_HEAD(self):
            self._respond(False)

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    tmp = args.port_file + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(str(server.server_address[1]))
    os.replace(tmp, args.port_file)
    server.serve_forever()


if __name__ == "__main__":
    main()

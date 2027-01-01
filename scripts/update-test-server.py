#!/usr/bin/env python3
"""Server HTTP locale per le prove dell'aggiornamento automatico (#90).

Uso:
  python3 scripts/update-test-server.py \
      --root <dir con manifest.json, manifest.json.sig e v<ver>/<file>> \
      --port-file <file dove scrivere la porta scelta> \
      --mode-file <file di controllo della modalità: ok|bad-sig|drop|slow|silent>
"""

import argparse
import http.server
import os
import socketserver
import sys
import time


class ReusableTCPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def server_bind(self):
        # HTTPServer.server_bind chiama socket.getfqdn(): una ricerca DNS inversa che su
        # macOS può durare molti secondi. Il nome qui non serve.
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]


def make_handler(root: str, mode_file: str):
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            sys.stderr.write("[update-srv] " + (fmt % args) + "\n")
            sys.stderr.flush()

        def read_mode(self) -> str:
            try:
                with open(mode_file, "r", encoding="utf-8") as f:
                    return f.read().strip() or "ok"
            except OSError:
                return "ok"

        def do_GET(self):
            mode = self.read_mode()
            if mode == "silent":
                # Connessione accettata ma muta: verifica timeout/chiusura immediata.
                time.sleep(60)
                return

            rel = self.path.lstrip("/").split("?", 1)[0]
            if not rel or ".." in rel.split("/"):
                self.send_error(404)
                return

            full = os.path.join(root, rel)
            if not os.path.isfile(full):
                self.send_error(404)
                return

            with open(full, "rb") as f:
                data = bytearray(f.read())

            if rel == "manifest.json.sig" and mode == "bad-sig" and len(data) > 0:
                data[0] ^= 0xFF

            is_pkg = rel.startswith("v") and "/" in rel
            if is_pkg and mode == "drop":
                # Invia intestazione completa ma chiude a metà trasferimento.
                self.send_response(200)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                half = max(1, len(data) // 4)
                try:
                    self.wfile.write(data[:half])
                    self.wfile.flush()
                except OSError:
                    pass
                return

            if mode == "slow":
                self.send_response(200)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                step = max(1, len(data) // 20)
                try:
                    for i in range(0, len(data), step):
                        self.wfile.write(data[i : i + step])
                        self.wfile.flush()
                        time.sleep(0.25)
                except OSError:
                    pass
                return

            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            try:
                self.wfile.write(data)
            except OSError:
                pass

    return Handler


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True)
    ap.add_argument("--port-file", required=True)
    ap.add_argument("--mode-file", required=True)
    ap.add_argument("--port", type=int, default=0)
    args = ap.parse_args()

    srv = ReusableTCPServer(("127.0.0.1", args.port), make_handler(args.root, args.mode_file))
    port = srv.server_address[1]
    tmp = args.port_file + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(str(port) + "\n")
    os.replace(tmp, args.port_file)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()


if __name__ == "__main__":
    main()

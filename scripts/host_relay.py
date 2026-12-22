#!/usr/bin/env python3
"""Optional Stock MacBook Neo Steam Relay (lowest possible Steam ban risk).

Runs on your MacBook Neo alongside 100% unmodified macOS Steam. When "Use Stock
MacBook Neo Relay" is enabled in iPad Settings, AoE2Pad forwards Steam IPC over
LAN/Tailscale TCP to this relay so Valve only ever talks to stock macOS Steam.

Protocol (authenticated with 256-bit shared token):
  AOE2RELAY1 I <token>\n -> "PID <relay_pid> STEAM <0|1>\n"
  AOE2RELAY1 P <token>\n -> "OK <steam_osx_pid> <steam_macos_dir>/steam_osx\n"
  AOE2RELAY1 S <token>\n -> raw bidirectional TCP tunnel to 127.0.0.1:57343
"""
from __future__ import annotations

import argparse
import hmac
import os
import select
import socket
import subprocess
import threading
from pathlib import Path

STEAM_EXE = Path.home() / "Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steam_osx"


def steam_osx_pid() -> int:
    proc = subprocess.run(["pgrep", "-x", "steam_osx"], capture_output=True, text=True)
    for line in proc.stdout.splitlines():
        if line.strip().isdigit():
            return int(line.strip())
    return 0


def steam_port_open(port: int = 57343) -> bool:
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=1.0):
            return True
    except OSError:
        return False


def pipe_sockets(a: socket.socket, b: socket.socket) -> None:
    try:
        while True:
            r, _, _ = select.select([a, b], [], [], 60.0)
            if not r:
                continue
            for src in r:
                data = src.recv(65536)
                if not data:
                    return
                dst = b if src is a else a
                dst.sendall(data)
    except OSError:
        pass
    finally:
        for s in (a, b):
            try:
                s.close()
            except OSError:
                pass


def handle_client(conn: socket.socket, token: str, steam_port: int) -> None:
    try:
        conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        header = b""
        while b"\n" not in header and len(header) < 256:
            chunk = conn.recv(256 - len(header))
            if not chunk:
                conn.close()
                return
            header += chunk
        line, rest = header.split(b"\n", 1)
        parts = line.decode("utf-8", "replace").split(" ")
        if len(parts) != 3 or parts[0] != "AOE2RELAY1" or not hmac.compare_digest(parts[2], token):
            conn.close()
            return
        kind = parts[1]
        if kind == "I":
            up = 1 if (steam_osx_pid() > 0 and steam_port_open(steam_port)) else 0
            conn.sendall(f"PID {os.getpid()} STEAM {up}\n".encode())
            conn.close()
        elif kind == "P":
            pid = steam_osx_pid()
            if pid > 0 and STEAM_EXE.is_file():
                conn.sendall(f"OK {pid} {STEAM_EXE}\n".encode())
            else:
                conn.sendall(b"ERR steam_not_running\n")
            conn.close()
        elif kind == "S":
            upstream = socket.create_connection(("127.0.0.1", steam_port), timeout=5.0)
            upstream.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            if rest:
                upstream.sendall(rest)
            pipe_sockets(conn, upstream)
        else:
            conn.close()
    except OSError:
        try:
            conn.close()
        except OSError:
            pass


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--bind", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=61343)
    ap.add_argument("--steam-port", type=int, default=57343)
    ap.add_argument("--token-file", type=Path, required=True)
    args = ap.parse_args()

    token = args.token_file.read_text(encoding="utf-8").strip()
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((args.bind, args.port))
    srv.listen(64)
    print(f"[AoE2Pad Relay] Listening on {args.bind}:{args.port} -> stock Steam 127.0.0.1:{args.steam_port}", flush=True)

    while True:
        conn, _ = srv.accept()
        threading.Thread(target=handle_client, args=(conn, token, args.steam_port), daemon=True).start()


if __name__ == "__main__":
    raise SystemExit(main())

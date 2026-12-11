#!/usr/bin/env python3
"""在 PC 上经 Telnet 23 登录原厂 014 并顺序执行 shell 命令（明文口令，仅实验室 LAN）。"""
import socket
import sys
import time

host = sys.argv[1] if len(sys.argv) > 1 else "192.168.199.1"
password = sys.argv[2] if len(sys.argv) > 2 else ""
cmds = sys.argv[3:] or ["id", "cat /etc/openwrt_version 2>/dev/null || echo unknown"]

if not password:
    sys.stderr.write("usage: telnet-run.py [host] <password> [cmd ...]\n")
    sys.exit(2)


def read_all(sock, timeout=2):
    sock.settimeout(timeout)
    chunks = []
    try:
        while True:
            chunks.append(sock.recv(4096))
    except TimeoutError:
        pass
    return b"".join(chunks)


s = socket.create_connection((host, 23), timeout=12)
time.sleep(0.3)
read_all(s)
s.sendall(b"root\r\n")
time.sleep(0.4)
read_all(s)
s.sendall(password.encode() + b"\n")
time.sleep(0.8)
banner = read_all(s).decode("utf-8", "replace")
if "login:" in banner and "Password:" not in banner:
    print(banner, file=sys.stderr)
    sys.exit(1)
for c in cmds:
    print(f"### {c}")
    s.sendall((c + "\n").encode())
    time.sleep(0.7)
    print(read_all(s).decode("utf-8", "replace"))
s.close()
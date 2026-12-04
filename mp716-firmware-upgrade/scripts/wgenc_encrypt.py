#!/usr/bin/env python3
"""Encrypt a WireGuard .conf for MP716 WGENC1 download bodies."""
from __future__ import annotations

import argparse
import base64
import hashlib
import os
import sys

try:
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
except ImportError:
    print("pip install cryptography", file=sys.stderr)
    raise SystemExit(2)


def encrypt_conf(plain: bytes, secret: str) -> str:
    key = hashlib.sha256(secret.encode("utf-8")).digest()
    nonce = os.urandom(12)
    enc = AESGCM(key).encrypt(nonce, plain, None)
    tag, ct = enc[-16:], enc[:-16]
    blob = nonce + tag + ct
    return "WGENC1:" + base64.b64encode(blob).decode("ascii")


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("conf", nargs="?", type=argparse.FileType("rb"), default=sys.stdin.buffer)
    p.add_argument("-s", "--secret", required=True, help="RouterReport.SharedSecret / main.secret")
    args = p.parse_args()
    data = args.conf.read()
    if len(data) > 8192:
        raise SystemExit("conf too large (max 8192 bytes)")
    sys.stdout.write(encrypt_conf(data, args.secret))


if __name__ == "__main__":
    main()
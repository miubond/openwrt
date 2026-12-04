#!/usr/bin/env python3
import base64
import hashlib
import os
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))

from cryptography.hazmat.primitives.ciphers.aead import AESGCM  # noqa: E402

import wgenc_encrypt  # noqa: E402


class WgencEncryptTest(unittest.TestCase):
    def test_roundtrip_python(self):
        secret = "lab-shared-secret"
        plain = b"[Interface]\nPrivateKey = abc\n[Peer]\nPublicKey = def\n"
        body = wgenc_encrypt.encrypt_conf(plain, secret)
        self.assertTrue(body.startswith("WGENC1:"))
        blob = base64.b64decode(body.split(":", 1)[1])
        nonce, tag, ct = blob[:12], blob[12:28], blob[28:]
        key = hashlib.sha256(secret.encode()).digest()
        out = AESGCM(key).decrypt(nonce, ct + tag, None)
        self.assertEqual(out, plain)

    def test_cli_stdout(self):
        conf = "[Interface]\n"
        proc = subprocess.run(
            [sys.executable, str(ROOT / "scripts" / "wgenc_encrypt.py"), "-s", "s"],
            input=conf.encode(),
            capture_output=True,
            check=True,
        )
        self.assertTrue(proc.stdout.decode().startswith("WGENC1:"))


if __name__ == "__main__":
    unittest.main()
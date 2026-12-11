"""Offline migration image gate tests."""

from __future__ import annotations

import json
import hashlib
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
VERIFY = ROOT / "scripts" / "firmware-migration" / "verify-firmware.py"
DUMP = ROOT.parent.parent / "openwrt_system" / "firmware" / "staging" / "factory-mtd-from-device.bin"


class MigrationVerifyFirmware(unittest.TestCase):
    def test_recovery_payload_preserves_stock_bytes_and_has_openwrt_metadata(self) -> None:
        from packer.image_format import split_sysupgrade_metadata
        from packer.sign_factory_recovery import factory_recovery_payload
        from packer.size_budget import ERASE_BLOCK_BYTES
        from tests.support.images import unified_candidate

        stock, _, _ = split_sysupgrade_metadata(unified_candidate())
        with patch("packer.sign_factory_recovery.REFERENCE_SHA256", hashlib.sha256(stock).hexdigest()):
            with self.assertRaisesRegex(ValueError, "SHA-256"):
                factory_recovery_payload(stock + b"\0")
            payload = factory_recovery_payload(stock)
        body, _, metadata = split_sysupgrade_metadata(payload)
        self.assertEqual(body, stock)
        self.assertEqual(metadata["supported_devices"], ["yunxm,mp716"])
        self.assertEqual(metadata["version"]["target"], "ramips/mt76x8")
        self.assertEqual((len(payload) - 1) // ERASE_BLOCK_BYTES, (len(stock) - 1) // ERASE_BLOCK_BYTES)

    def test_partition_dump_blocked_as_upgrade(self) -> None:
        if not DUMP.is_file():
            self.skipTest("factory-mtd-from-device.bin not in staging")
        out = ROOT / "build" / "test-factory-migration-report.json"
        out.parent.mkdir(parents=True, exist_ok=True)
        proc = subprocess.run(
            [sys.executable, str(VERIFY), str(DUMP), "-o", str(out)],
            cwd=ROOT,
            capture_output=True,
            text=True,
        )
        self.assertEqual(proc.returncode, 2)
        report = json.loads(out.read_text(encoding="utf-8"))
        self.assertFalse(report["publish_allowed"])
        self.assertEqual(report["kind"], "firmware-partition-dump")

    def test_manifest_factory_recovery_fields(self) -> None:
        sys.path.insert(0, str(ROOT))
        from packer.manifest import ImageError, canonicalize, validate_factory_recovery_fields

        fields = {
            "allow_downgrade": True,
            "base_firmware": "014",
            "build_time": "2026-12-11T00:00:00Z",
            "custom_firmware": "0.14.0",
            "firmware_version": "0.14.0",
            "format_version": 1,
            "hardware_revision": "mp716-mt7628an-64m-8m",
            "image_type": "factory-recovery",
            "payload_sha256": "a" * 64,
            "payload_size": 6815748,
            "product": "MP716",
            "signing_key_id": "b" * 16,
            "upgrade_engine": "1.0.0",
            "web_ui": "0.14.0",
        }
        validate_factory_recovery_fields(fields)
        canonicalize(fields)
        bad = dict(fields)
        bad["base_firmware"] = "015"
        with self.assertRaises(ImageError):
            validate_factory_recovery_fields(bad)


if __name__ == "__main__":
    unittest.main()

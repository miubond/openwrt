from __future__ import annotations

import hashlib
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest

from tests.integration.test_sysupgrade_adapter import bash, posix
from tests.support.images import new_seed
from packer.mp716_fwpack import public_from_seed

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / "integration/ram-web/mp716-open-production-gate.sh"


class ProductionGateTests(unittest.TestCase):
    def setUp(self):
        self.shell = bash()
        if self.shell is None:
            self.skipTest("A shell is required to exercise the production gate")
        root = Path(self.enterContext(TemporaryDirectory()))
        self.config = root / "mp716-upgrade"
        self.config.mkdir()
        (self.config / "flash-gate").write_text("closed\n")
        (self.config / "platform").write_text("unconfirmed\n")
        (self.config / "upgrade-policy").write_text("production\n")
        (self.config / "device.profile").write_bytes(b"hardware_revision=mp716-r1\n")
        self.pub = self.config / "upgrade.pub"
        self.pub.write_bytes(public_from_seed(new_seed()))
        board = root / "board"
        board.write_bytes(b"yunxm,mp716\n")
        self.lab = root / "allow-flash-upgrade"
        self.lab.touch()
        self.script = root / SOURCE.name
        self.script.write_bytes(
            SOURCE.read_text(encoding="utf-8").replace(
                "/etc/mp716-upgrade", posix(self.config),
            ).replace(
                "/tmp/sysinfo/board_name", posix(board),
            ).replace("/etc/mp716/allow-flash-upgrade", posix(self.lab)).encode()
        )
        self.record = root / "acceptance"
        self.fields = {
            "board": "yunxm,mp716",
            "hardware_revision": "mp716-r1",
            "serial_recovery": "PASS",
            "platform_validation": "PASS",
            "release_key_sha256": hashlib.sha256(self.pub.read_bytes()).hexdigest(),
        }

    def request_open(self, **changes):
        fields = self.fields | changes
        self.record.write_bytes("".join(f"{key}={value}\n" for key, value in fields.items()).encode())
        return subprocess.run(
            [self.shell, posix(self.script), "--acceptance-record", posix(self.record)],
            capture_output=True, text=True, check=False,
        )

    def test_wrong_key_missing_recovery_or_test_profile_keeps_gate_closed(self):
        for changes in ({"release_key_sha256": "0" * 64}, {"serial_recovery": "PENDING"},
                        {"platform_validation": "FAIL"}, {"hardware_revision": "mp716-r2"}):
            with self.subTest(changes=changes):
                self.assertNotEqual(self.request_open(**changes).returncode, 0)
                self.assertEqual((self.config / "flash-gate").read_text().strip(), "closed")
                self.assertFalse((self.config / "production-release.sha256").exists())
        (self.config / "device.profile").write_bytes(b"hardware_revision=ci-lab\n")
        self.assertNotEqual(self.request_open(hardware_revision="ci-lab").returncode, 0)
        self.assertFalse((self.config / "production-release.sha256").exists())

    def test_matching_record_opens_gate_and_pins_the_public_key(self):
        result = self.request_open()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.config / "production-release.sha256").read_text().strip(),
                         self.fields["release_key_sha256"])
        self.assertEqual((self.config / "flash-gate").read_text().strip(), "serial-recovery-verified")
        self.assertEqual((self.config / "platform").read_text().strip(), "confirmed")
        self.assertFalse(self.lab.exists())

    def test_operator_waiver_is_explicit_and_preserves_platform_and_key_checks(self):
        self.assertNotEqual(self.request_open(serial_recovery="NOT_VERIFIED").returncode, 0)
        (self.config / "recovery-policy").write_bytes(b"operator-waived\n")
        self.assertNotEqual(self.request_open(serial_recovery="NOT_VERIFIED", platform_validation="FAIL").returncode, 0)
        self.assertNotEqual(self.request_open(serial_recovery="NOT_VERIFIED", release_key_sha256="0" * 64).returncode, 0)
        self.assertEqual((self.config / "flash-gate").read_text().strip(), "closed")
        self.assertFalse((self.config / "production-release.sha256").exists())
        result = self.request_open(serial_recovery="NOT_VERIFIED")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.config / "flash-gate").read_text().strip(), "operator-approved")
        self.assertEqual((self.config / "production-release.sha256").read_text().strip(),
                         self.fields["release_key_sha256"])

from __future__ import annotations

import json
import os
import shutil
import struct
import subprocess
import sys
import unittest
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))

from packer.image_format import FWTOOL_TRAILER, code  # noqa: E402
from packer.mp716_fwpack import pack_file  # noqa: E402
from packer.size_budget import PRODUCTION_MAX_BYTES  # noqa: E402
from tests.support.images import signed_image, uimage_payload, unified_candidate, write_meminfo, write_profile  # noqa: E402

EXE = ROOT / "build" / "host" / ("mp716-upgraded.exe" if os.name == "nt" else "mp716-upgraded")
CGI = ROOT / "build" / "host" / ("mp716-upgrade.exe" if os.name == "nt" else "mp716-upgrade")


def run_json(args: list[str]) -> tuple[int, dict]:
    proc = subprocess.run([str(EXE), *args], capture_output=True, text=True, check=False)
    if not proc.stdout.strip():
        raise AssertionError(proc.stderr)
    return proc.returncode, json.loads(proc.stdout)


class DeviceCliTests(unittest.TestCase):
    def setUp(self) -> None:
        self.root = ROOT / "build" / "device-tests"
        if self.root.exists():
            shutil.rmtree(self.root)
        self.root.mkdir()
        self.blob, self.seed, public = signed_image()
        self.image = self.root / "good.mp716upd"
        self.image.write_bytes(self.blob)
        (self.root / "upgrade.pub").write_bytes(public)
        write_profile(self.root / "device.profile")
        write_meminfo(self.root / "meminfo", 40000)
        self.public = public

    def check(self, image: Path, meminfo: Path | None = None) -> tuple[int, dict]:
        args = ["check", "--root", str(self.root), "--image", str(image)]
        if meminfo:
            args.extend(["--meminfo", str(meminfo), "--require-memory"])
        return run_json(args)

    def sign_unified(self) -> Path:
        candidate = self.root / "factory.bin"
        private = self.root / "test.priv"
        output = self.root / "MP716-1.0.20.bin"
        candidate.write_bytes(unified_candidate())
        private.write_bytes(self.seed)
        report = pack_file(
            candidate, private, output, hardware_revision="mp716-r0-test", firmware_version="1.0.20",
            base_firmware="014", web_ui="0.2.8", upgrade_engine="1.0.0",
            build_time="2026-12-01T11:00:00Z", allow_downgrade=False,
            expected_public_key=self.public, unified=True,
        )
        self.assertTrue(report["ok"], report)
        return output

    def test_c_accepts_python_signature(self) -> None:
        code_rc, report = self.check(self.image, self.root / "meminfo")
        self.assertEqual(report["code"], 0, report)
        self.assertEqual(code_rc, 0)
        self.assertFalse(report["flash_write"])
        self.assertFalse(report["upgraded"])
        self.assertEqual(report["vendor_software_version"], "014")
        self.assertEqual(report["firmware_version"], "1.0.0")
        self.assertFalse(report["historical_offset_match"])
        self.assertTrue(report["signature_checked"])
        self.assertFalse(report["unified_bin"])

    def test_c_accepts_the_packer_signed_bin_without_extraction(self) -> None:
        image = self.sign_unified()
        rc, report = self.check(image, self.root / "meminfo")
        self.assertEqual(rc, 0, report)
        self.assertTrue(report["signature_checked"])
        self.assertTrue(report["unified_bin"])
        self.assertFalse(report["flash_write"])
        self.assertEqual(report["firmware_version"], "1.0.20")

        extracted = self.root / "extracted.bin"
        rc, report = run_json(["check", "--root", str(self.root), "--image", str(image), "--extract", str(extracted)])
        self.assertEqual(rc, code("usage"), report)
        self.assertFalse(extracted.exists())

        write_profile(self.root / "device.profile", installed_custom_firmware="1.0.20")
        rc, report = self.check(image)
        self.assertEqual(rc, code("downgrade"), report)
        self.assertFalse(report["unified_bin"])

    def test_c_rejects_unsigned_tampered_and_oversized_bins(self) -> None:
        image = self.sign_unified()
        original = image.read_bytes()
        trailer = len(original) - FWTOOL_TRAILER.size
        bad_sig = bytearray(original)
        last_hex = trailer - 3
        bad_sig[last_hex] = ord("0") if bad_sig[last_hex] != ord("0") else ord("1")
        struct.pack_into(">I", bad_sig, trailer + 4, zlib.crc32(bad_sig[:trailer]) ^ 0xFFFFFFFF)
        bad_crc = bytearray(original)
        bad_crc[trailer + 4] ^= 1
        bad_size = bytearray(original)
        struct.pack_into(">I", bad_size, trailer + 12, 32769)

        for contents, error in (
            (unified_candidate(), "format"),
            (bad_sig, "signature"),
            (bad_crc, "hash"),
            (bad_size, "format"),
            (original + bytes(PRODUCTION_MAX_BYTES - len(original) + 1), "size"),
        ):
            with self.subTest(error=error):
                image.write_bytes(contents)
                rc, report = self.check(image)
                self.assertEqual(rc, code(error), report)
                self.assertFalse(report["signature_checked"])
                self.assertFalse(report["unified_bin"])
                self.assertFalse(report["flash_write"])

    def test_raw_public_key_preserves_trailing_space(self) -> None:
        blob, _, public = signed_image(seed=(230).to_bytes(32, "little"))
        self.assertTrue(public.endswith(b" "))
        self.image.write_bytes(blob)
        (self.root / "upgrade.pub").write_bytes(public)
        rc, report = self.check(self.image)
        self.assertEqual(rc, 0, report)
        self.assertTrue(report["signature_checked"])

    def test_c_rejects_bad_signature_and_downgrade(self) -> None:
        bad = bytearray(self.blob)
        bad[-1] ^= 1
        path = self.root / "bad.mp716upd"
        path.write_bytes(bad)
        rc, report = self.check(path, self.root / "meminfo")
        self.assertEqual(report["code"], code("signature"))
        self.assertNotEqual(rc, 0)
        write_profile(self.root / "device.profile", installed_custom_firmware="2.0.0")
        rc, report = self.check(self.image, self.root / "meminfo")
        self.assertEqual(report["code"], code("downgrade"))

    def test_extraction_requires_a_valid_signature_and_new_output(self) -> None:
        payload = self.root / "sysupgrade.bin"
        args = ["check", "--root", str(self.root), "--image", str(self.image), "--extract", str(payload)]
        bad = bytearray(self.blob)
        bad[-1] ^= 1
        self.image.write_bytes(bad)
        rc, report = run_json(args)
        self.assertEqual(rc, code("signature"), report)
        self.assertFalse(payload.exists())
        self.image.write_bytes(self.blob)
        rc, report = run_json(args)
        self.assertEqual(rc, 0, report)
        self.assertEqual(payload.read_bytes(), uimage_payload())
        rc, report = run_json(args)
        self.assertEqual(rc, code("io"), report)
        self.assertEqual(payload.read_bytes(), uimage_payload())

    def test_state_write_failure_stops_verify_and_apply(self) -> None:
        (self.root / "incoming.mp716upd").write_bytes(self.blob)
        state = self.root / "state"
        state.write_text("state=UPLOADING\ndetail=upload_stored\n", encoding="utf-8")
        (self.root / "state.tmp").mkdir()
        rc, report = run_json(["verify", "--root", str(self.root)])
        self.assertEqual(rc, code("io"), report)
        self.assertEqual(state.read_text(encoding="utf-8"), "state=UPLOADING\ndetail=upload_stored\n")

        state.write_text("state=READY\n", encoding="utf-8")
        fakemtd = self.root / "firmware.fakemtd"
        contents = b"\xa5" * 0x7B0000
        fakemtd.write_bytes(contents)
        runtime = self.root / "mp716-upgraded.exe"
        runtime.touch()
        rc, report = run_json([
            "apply", "--root", str(self.root), "--backend", "fake",
            "--fakemtd", str(fakemtd), "--runtime-path", str(runtime),
        ])
        self.assertEqual(rc, code("io"), report)
        self.assertEqual(fakemtd.read_bytes(), contents)
        self.assertEqual(state.read_text(encoding="utf-8"), "state=READY\n")

    def test_low_memory_and_flash_flag(self) -> None:
        write_meminfo(self.root / "low.meminfo", 100)
        rc, report = self.check(self.image, self.root / "low.meminfo")
        self.assertEqual(report["code"], code("low_memory"))
        self.assertNotEqual(rc, 0)
        rc, report = run_json(["info", "--root", str(self.root), "--allow-flash-upgrade"])
        self.assertEqual(report["code"], code("flash_disabled"))
        self.assertFalse(report["flash_write"])

    def test_apply_does_not_mark_success_or_change_profile(self) -> None:
        fakemtd = self.root / "firmware.fakemtd"
        fakemtd.write_bytes(b"\xa5" * (0x7B0000))
        runtime = self.root / "mp716-upgraded.exe"
        runtime.write_bytes(b"runtime")
        incoming = self.root / "incoming.mp716upd"
        incoming.write_bytes(self.blob)
        (self.root / "state").write_text(
            "state=READY\ncode=0\nerror=ok\ndetail=verified\nexpected_custom_firmware=\npayload_sha256=\nbytes_programmed=0\nerased=0\nunrecoverable=0\n",
            encoding="utf-8",
        )
        rc, report = run_json(
            [
                "apply",
                "--root",
                str(self.root),
                "--backend",
                "fake",
                "--fakemtd",
                str(fakemtd),
                "--runtime-path",
                str(runtime),
                "--meminfo",
                str(self.root / "meminfo"),
            ]
        )
        self.assertEqual(report["code"], 0, report)
        self.assertEqual(report["state"], "REBOOT_REQUIRED")
        self.assertFalse(report["upgraded"])
        self.assertFalse(report["flash_write"])
        self.assertTrue(report["fake_mtd"])
        profile = (self.root / "device.profile").read_text(encoding="utf-8")
        self.assertIn("installed_custom_firmware=\n", profile)
        rc, status = run_json(["status", "--root", str(self.root)])
        self.assertEqual(status["state"], "REBOOT_REQUIRED")
        self.assertEqual(status["code"], 0)
        rc, boot = run_json(["boot-verify", "--root", str(self.root)])
        self.assertNotEqual(boot["code"], 0)
        self.assertFalse(boot["upgraded"])
        write_profile(self.root / "device.profile", installed_custom_firmware="1.0.0")
        (self.root / "state").write_text(
            (self.root / "state").read_text(encoding="utf-8").replace("state=FAILED", "state=REBOOT_REQUIRED").replace("state=BOOT_VERIFYING", "state=REBOOT_REQUIRED"),
            encoding="utf-8",
        )
        # The failed boot-verify consumed the pending state. A second success
        # requires the pending record to still be reboot-required.
        text = (self.root / "state").read_text(encoding="utf-8")
        if "state=REBOOT_REQUIRED" not in text:
            text = text.replace("state=FAILED", "state=REBOOT_REQUIRED", 1)
            (self.root / "state").write_text(text, encoding="utf-8")
        rc, boot = run_json(["boot-verify", "--root", str(self.root)])
        self.assertEqual(boot["code"], 0, boot)
        self.assertTrue(boot["upgraded"])
        self.assertEqual(boot["state"], "SUCCESS")
        rc, status = run_json(["status", "--root", str(self.root)])
        self.assertEqual(rc, 0, status)
        self.assertEqual(status["state"], "SUCCESS")
        self.assertTrue(status["upgraded"])


if __name__ == "__main__":
    unittest.main()

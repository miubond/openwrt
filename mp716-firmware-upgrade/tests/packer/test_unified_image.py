from __future__ import annotations

import hashlib
import struct
import tempfile
import unittest
import zlib
from pathlib import Path

from packer.image_format import FWTOOL_TRAILER, split_sysupgrade_metadata
from packer.mp716_fwpack import pack_file, public_from_seed
from packer.mp716_fwverify import verify_file
from packer.size_budget import PRODUCTION_MAX_BYTES
from packer.unified_image import AUTH_END, AUTH_FIELD, prepare_prefix
from tests.support.images import new_seed, uimage_payload, unified_candidate, write_profile


class UnifiedImageTests(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        work = Path(temporary.name)
        self.candidate = work / "candidate.bin"
        self.unified = work / "MP716-1.0.20.bin"
        self.private = work / "test.priv"
        self.public = work / "test.pub"
        self.profile = work / "device.profile"
        seed = new_seed()
        self.private.write_bytes(seed)
        self.public.write_bytes(public_from_seed(seed))
        write_profile(self.profile, installed_custom_firmware="1.0.19")

    def _pack(self, candidate: bytes) -> dict:
        self.candidate.write_bytes(candidate)
        return pack_file(
            self.candidate, self.private, self.unified, hardware_revision="mp716-r0-test",
            firmware_version="1.0.20", base_firmware="014", web_ui="0.2.8", upgrade_engine="1.0.0",
            build_time="2026-12-01T11:00:00Z", allow_downgrade=False,
            expected_public_key=self.public.read_bytes(), unified=True,
        )

    def _update_crc(self, data: bytearray) -> bytes:
        end = len(data) - FWTOOL_TRAILER.size
        struct.pack_into(">I", data, end + 4, (zlib.crc32(data[:end]) ^ 0xFFFFFFFF))
        return bytes(data)

    def test_signed_image_keeps_native_body_and_board_metadata(self) -> None:
        candidate = unified_candidate()
        packed = self._pack(candidate)
        self.assertTrue(packed["ok"], packed)
        self.assertEqual(packed["container_format"], "MP716BIN")
        stock_body, _, stock_meta = split_sysupgrade_metadata(candidate)
        native_body, _, signed_meta = split_sysupgrade_metadata(self.unified.read_bytes())
        self.assertEqual(native_body, stock_body)
        self.assertTrue(bytes.fromhex(signed_meta.pop(AUTH_FIELD)).startswith(b"MP716BIN"))
        self.assertEqual(signed_meta, stock_meta)

        report = verify_file(self.unified, self.public, self.profile)
        self.assertTrue(report["ok"], report)
        self.assertTrue(report["signature_checked"])
        self.assertFalse(report["flash_write"])
        self.assertEqual(report["firmware_version"], "1.0.20")
        prefix, _ = prepare_prefix(candidate)
        self.assertEqual(report["payload_sha256"], hashlib.sha256(prefix).hexdigest())
        self.assertEqual(report["payload_size"], len(prefix))
        extra = self.unified.with_name("extracted.bin")
        self.assertEqual(verify_file(self.unified, self.public, self.profile, extract_sysupgrade=extra)["error"], "usage")
        self.assertFalse(extra.exists())

        write_profile(self.profile, installed_custom_firmware="1.0.20")
        self.assertEqual(verify_file(self.unified, self.public, self.profile)["error"], "downgrade")
        self.assertEqual(self._pack(self.unified.read_bytes())["error"], "format")

    def test_unsigned_and_tampered_images_are_rejected(self) -> None:
        stock = unified_candidate()
        self.candidate.write_bytes(stock)
        self.assertEqual(verify_file(self.candidate, self.public, self.profile)["error"], "format")
        self.assertTrue(self._pack(stock)["ok"])
        blob = self.unified.read_bytes()

        bad_body = bytearray(blob)
        bad_body[len(uimage_payload())] ^= 1
        bad_signature = bytearray(blob)
        last_hex = len(blob) - FWTOOL_TRAILER.size - len(AUTH_END) - 1
        bad_signature[last_hex] = ord("0") if bad_signature[last_hex] != ord("0") else ord("1")
        bad_metadata = bytearray(blob)
        bad_metadata[-FWTOOL_TRAILER.size + 4] ^= 1
        cases = (
            (self._update_crc(bad_body), "hash"),
            (self._update_crc(bad_signature), "signature"),
            (bytes(bad_metadata), "hash"),
            (blob + b"\0", "format"),
            (blob + bytes(PRODUCTION_MAX_BYTES - len(blob) + 1), "size"),
        )
        for candidate, error in cases:
            with self.subTest(error=error):
                self.unified.write_bytes(candidate)
                report = verify_file(self.unified, self.public, self.profile)
                self.assertEqual(report["error"], error, report)
                self.assertFalse(report["flash_write"])

        self.unified.write_bytes(blob)
        self.public.write_bytes(public_from_seed(new_seed()))
        self.assertEqual(verify_file(self.unified, self.public, self.profile)["error"], "signature")

    def test_signer_rejects_wrong_board_and_growth_into_another_erase_block(self) -> None:
        for candidate, error in (
            (unified_candidate(board="other,router"), "product"),
            (unified_candidate(model=b"OTHER"), "uimage"),
            (unified_candidate(pad_to_erase=True), "size"),
        ):
            with self.subTest(error=error):
                report = self._pack(candidate)
                self.assertEqual(report["error"], error, report)
                self.assertFalse(self.unified.exists())

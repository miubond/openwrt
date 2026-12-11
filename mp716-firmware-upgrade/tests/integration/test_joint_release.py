"""Exercise the release gates and the production signature handoff offline."""

import hashlib
import importlib.util
import json
import os
import sys
import tempfile
import unittest
import zlib
from pathlib import Path
from unittest.mock import patch

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from packer.image_format import FWTOOL_TRAILER, ImageError, split_sysupgrade_metadata
from packer.size_budget import ERASE_BLOCK_BYTES, FIRMWARE_PARTITION_BYTES, ROOTFS_DATA_BUDGET_BYTES
from tests.support.images import uimage_payload

ROOT = Path(__file__).resolve().parents[2]


def script(name):
    spec = importlib.util.spec_from_file_location(name, ROOT / f"scripts/{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class JointReleaseTests(unittest.TestCase):
    def test_unified_upgrade_gate_checks_the_dispatched_apply_module(self):
        gate = script("verify-joint-image")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            def stage(name, content):
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(content)

            source = ROOT / "integration/ram-web"
            stage("usr/sbin/mp716-upgraded", b'"unified_bin"')
            stage("usr/share/mp716/firmware-apply.uc", (source / "firmware-apply.uc").read_bytes())
            self.assertFalse(gate.supports_unified_upgrade(root))
            stage("usr/share/mp716/httpd.uc", (source / "httpd.uc").read_bytes())
            self.assertTrue(gate.supports_unified_upgrade(root))
            stage("usr/share/mp716/firmware-apply.uc", b"export function apply_firmware_job() {}")
            self.assertFalse(gate.supports_unified_upgrade(root))

    def test_stock_candidate_can_be_retried_without_overwriting_existing_files(self):
        stage = script("stage-factory-install")
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "factory"
            image = b"candidate"
            report = {"image": "factory.bin", "sha256": hashlib.sha256(image).hexdigest()}
            stage.stage_candidate(output, image, report)
            path = output / report["image"]
            original_mtime = path.stat().st_mtime_ns
            stage.stage_candidate(output, image, report)
            self.assertEqual(path.stat().st_mtime_ns, original_mtime)
            path.write_bytes(b"changed")
            with self.assertRaisesRegex(ValueError, "Output conflicts"):
                stage.stage_candidate(output, image, report)
            self.assertEqual(path.read_bytes(), b"changed")

    def test_stock_first_install_preserves_payload_and_requires_inspected_mp716_image(self):
        stage = script("stage-factory-install")
        body = uimage_payload() + b"\xff" * 12 + b"\xde\xad\xc0\xde"
        span = len(uimage_payload())
        metadata = {
            "supported_devices": ["yunxm,mp716"],
            "version": {"version": (ROOT / "config/openwrt.version").read_text().strip(),
                        "target": "ramips/mt76x8"},
        }
        commit = "a" * 40
        inspection = {"firmware_source_commit": commit, "flash_span_bytes": span,
                      "overlay_bytes": FIRMWARE_PARTITION_BYTES - ERASE_BLOCK_BYTES}

        def native_image(metadata, extra_padding=0):
            record = bytes(8) + json.dumps(metadata).encode("ascii")
            unsigned = body + b"\xff" * extra_padding + record
            return unsigned + FWTOOL_TRAILER.pack(b"FWx0", zlib.crc32(unsigned) ^ 0xFFFFFFFF,
                                                 1, bytes(3), len(record) + FWTOOL_TRAILER.size)

        native = native_image(metadata)
        inspection["image_sha256"] = hashlib.sha256(native).hexdigest()
        candidate, report = stage.factory_image(native, inspection, commit)
        self.assertEqual(len(candidate), len(native))
        self.assertEqual(candidate[32:64], b"ZC-AP".ljust(32, b"\0"))
        rebuilt_body, record, actual_metadata = split_sysupgrade_metadata(candidate)
        self.assertEqual(rebuilt_body[64:], body[64:])
        self.assertEqual(record, split_sysupgrade_metadata(native)[1])
        self.assertEqual(actual_metadata, metadata)
        self.assertEqual(report["hardware_acceptance"], "UNVERIFIED")
        self.assertFalse(report["vendor_web_upload_tested"])
        self.assertFalse(report["appended_signature_tested"])
        self.assertFalse(report["production_flash_allowed"])

        with self.assertRaisesRegex(ValueError, "build commit"):
            stage.factory_image(native, inspection, "b" * 40)
        with self.assertRaisesRegex(ValueError, "production size gate"):
            stage.factory_image(native, {**inspection, "overlay_bytes": 0}, commit)
        damaged = native[:-1] + bytes([native[-1] ^ 1])
        with self.assertRaisesRegex(ValueError, "does not match"):
            stage.factory_image(damaged, inspection, commit)
        crc_offset = len(native) - FWTOOL_TRAILER.size + 4
        damaged = native[:crc_offset] + bytes([native[crc_offset] ^ 1]) + native[crc_offset + 1:]
        with self.assertRaisesRegex(ImageError, "metadata CRC"):
            stage.factory_image(damaged, {**inspection, "image_sha256": hashlib.sha256(damaged).hexdigest()}, commit)
        wrong_board = native_image({**metadata, "supported_devices": ["another,router"]})
        with self.assertRaisesRegex(ValueError, "native MP716"):
            stage.factory_image(wrong_board,
                                {**inspection, "image_sha256": hashlib.sha256(wrong_board).hexdigest()}, commit)

        limit = FIRMWARE_PARTITION_BYTES - ROOTFS_DATA_BUDGET_BYTES
        boundary = native_image(metadata, limit - len(native))
        _, boundary_report = stage.factory_image(
            boundary, {**inspection, "image_sha256": hashlib.sha256(boundary).hexdigest()}, commit)
        self.assertEqual(boundary_report["overlay_bytes"], FIRMWARE_PARTITION_BYTES - ERASE_BLOCK_BYTES)
        self.assertEqual(boundary_report["full_write_erase_span_bytes"], limit)
        self.assertEqual(boundary_report["unwritten_tail_after_full_image_bytes"], ROOTFS_DATA_BUDGET_BYTES)
        oversized = native_image(metadata, limit - len(native) + 1)
        with self.assertRaisesRegex(ValueError, "Complete stock image leaves less"):
            stage.factory_image(
                oversized, {**inspection, "image_sha256": hashlib.sha256(oversized).hexdigest()}, commit)

    def test_contract_and_extra_web_files_fail_closed(self):
        gate = script("check-web-release")
        self.assertEqual(gate.check_contract(), "mp716-native/v1")
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp)
            (dist / "assets").mkdir()
            (dist / "index.html").write_bytes(b'<script src="/mp716/assets/main-abcdefgh.js"></script>')
            entry = dist / "assets/main-abcdefgh.js"
            entry.write_bytes(b'const url="/cgi-bin/mp716";')
            self.assertEqual(len(gate.check_dist(dist)), 2)
            for name, error in (
                ("main-abcdefgh.js.map", "Unexpected production Web file"),
                ("unused-abcdefgh.js", "Unreferenced Web assets"),
            ):
                extra = dist / "assets" / name
                extra.write_bytes(b"debug")
                with self.assertRaisesRegex(ValueError, error):
                    gate.check_dist(dist)
                extra.unlink()
            entry.unlink()
            with self.assertRaisesRegex(ValueError, "Web index assets are missing"):
                gate.check_dist(dist)

    def test_release_names_signing_and_rejecting_wrong_keys(self):
        stage = script("stage-production-release")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            inputs = root / "inputs"
            lan, ram = inputs / "target-images", inputs / "ram-images"
            lan.mkdir(parents=True)
            ram.mkdir()
            payload = lan / "openwrt-yunxm_mp716-squashfs-sysupgrade.bin"
            body = uimage_payload()
            metadata = {
                "supported_devices": ["yunxm,mp716"],
                "version": {"version": stage.config("openwrt.version"), "target": "ramips/mt76x8"},
            }
            record = bytes(8) + json.dumps(metadata).encode("ascii")
            payload.write_bytes(body + record + FWTOOL_TRAILER.pack(
                b"FWx0", zlib.crc32(body + record) ^ 0xFFFFFFFF, 1, bytes(3), len(record) + FWTOOL_TRAILER.size))
            ram_image = ram / "openwrt-yunxm_mp716-initramfs-kernel.bin"
            ram_image.write_bytes(b"synthetic RAM fixture")
            pub, priv = root / "upgrade.pub", root / "upg.priv"
            key = Ed25519PrivateKey.generate()
            pub.write_bytes(key.public_key().public_bytes_raw())
            priv.write_bytes(key.private_bytes_raw())
            for directory, image, filename, kind in (
                (lan, payload, "sysupgrade-upgrade.pub", "sysupgrade"),
                (ram, ram_image, "ram-upgrade.pub", "initramfs"),
            ):
                (directory / "vpn-plugin-abi-report.json").write_text(
                    json.dumps({
                        "ok": True, "openwrt_commit": stage.config("openwrt.commit"),
                        "vpn_profile": "openvpn-wireguard", "openvpn_sha256": "1" * 64,
                        "wireguard_tools_sha256": "2" * 64,
                        "delivery": {"image": image.name, "image_type": kind, "image_sha256": stage.digest(image)},
                    }), encoding="utf-8")
                (directory / "ucode-compile.log").write_text("ucode compile passed\n", encoding="utf-8")
                (directory / filename).write_bytes(pub.read_bytes())
                (directory / "rootfs-manifest.json").write_text(json.dumps({
                    "image": image.name, "image_sha256": stage.digest(image), "bytes": image.stat().st_size,
                    "firmware_version": stage.config("firmware.version"),
                    "layout": {"kernel_crc32": "passed", "uimage_header_crc32": "passed", "asset_count": 1},
                    "packages": {"kernel": "fixture"},
                }), encoding="utf-8")
            (lan / "openwrt.config").write_text("fixture\n", encoding="ascii")
            (lan / "sysupgrade-metadata.json").write_text(json.dumps(metadata), encoding="utf-8")
            inspected = {
                "image_sha256": stage.digest(payload), "api_contract": stage.config("native-api.version"),
                "firmware_source_commit": stage.git("rev-parse", "HEAD"),
                "firmware_web_profile_sha256": stage.profile_digest(),
                "kernel": "fixture", "overlay_bytes": FIRMWARE_PARTITION_BYTES - ERASE_BLOCK_BYTES,
                "flash_span_bytes": len(body), "web_files": 1,
            }
            (lan / "joint-image.json").write_text(json.dumps(inspected), encoding="utf-8")
            version = stage.config("firmware.version")
            web = stage.effective_web_version()
            profile = stage.load_profile(ROOT / "config/production-device.profile")
            profile.update(installed_custom_firmware=version, web_ui=web)
            (inputs / "target-device.profile").write_text(
                "".join(f"{key}={value}\n" for key, value in profile.items()), encoding="ascii")
            output = root / "release"
            candidate = root / "candidate"
            sign = [sys.executable, "scripts/stage-production-release.py", "--inputs", str(inputs),
                    "--public-key", str(pub), "--private-key", str(priv)]
            # The fixture lives outside the source checkout, like the signing runner.
            with patch.dict(os.environ, {"GITHUB_SHA": stage.git("rev-parse", "HEAD")}):
                with self.assertRaisesRegex(ValueError, "lacks the unified BIN"):
                    stage.release(inputs, pub, priv, candidate)
                request_path = inputs / "release-request.json"
                request = {"format": "legacy-mp716upd", "firmware_source_commit": os.environ["GITHUB_SHA"],
                           "firmware_version": version}
                request_path.write_text(json.dumps(request), encoding="utf-8")
                with self.assertRaisesRegex(ValueError, "signing format conflicts"):
                    stage.release(inputs, pub, priv, candidate, unified_candidate=True)
                stage.invoke([*sign, "--output", str(output)], root / "legacy-sign-result.json")
                request["format"] = "unified-bin"
                request_path.write_text(json.dumps({**request, "firmware_source_commit": "0" * 40}), encoding="utf-8")
                with self.assertRaisesRegex(ValueError, "Release request does not match the build"):
                    stage.release(inputs, pub, priv, candidate)
                request_path.write_text(json.dumps(request), encoding="utf-8")
                inspected["unified_bin_supported"] = True
                (lan / "joint-image.json").write_text(json.dumps(inspected), encoding="utf-8")
                vpn_report = ram / "vpn-plugin-abi-report.json"
                vpn = stage.read_json(vpn_report)
                vpn_report.write_text(json.dumps({**vpn, "vpn_profile": "legacy"}), encoding="utf-8")
                with self.assertRaisesRegex(ValueError, "Missing OpenVPN and WireGuard verification"):
                    stage.release(inputs, pub, priv, candidate)
                vpn_report.write_text(json.dumps(vpn), encoding="utf-8")
                rootfs_path = ram / "rootfs-manifest.json"
                rootfs = stage.read_json(rootfs_path)
                rootfs_path.write_text(json.dumps({**rootfs, "image_sha256": "0" * 64}), encoding="utf-8")
                with self.assertRaisesRegex(ValueError, "invalid inspected rootfs manifest"):
                    stage.release(inputs, pub, priv, candidate)
                rootfs_path.write_text(json.dumps(rootfs), encoding="utf-8")
                (ram / "ram-upgrade.pub").write_bytes(bytes(32))
                with self.assertRaisesRegex(ValueError, "Embedded release key differs"):
                    stage.release(inputs, pub, priv, candidate)
                (ram / "ram-upgrade.pub").write_bytes(pub.read_bytes())
                stage.invoke([*sign, "--output", str(candidate)], root / "sign-result.json")
            manifest = stage.read_json(output / "build-manifest.json")
            self.assertEqual(manifest["hardware_acceptance"], "UNVERIFIED")
            self.assertEqual(manifest["customer_upgrade_file"], f"MP716-{version}.mp716upd")
            for item in manifest["artifacts"]:
                path = output / item["name"]
                self.assertEqual(item["sha256"], hashlib.sha256(path.read_bytes()).hexdigest())
            candidate_manifest = stage.read_json(candidate / "build-manifest.json")
            signed_path = candidate / f"MP716-{version}.bin"
            self.assertEqual(candidate_manifest["customer_upgrade_file"], signed_path.name)
            self.assertEqual(candidate_manifest["customer_upgrade_sha256"], stage.digest(signed_path))
            self.assertFalse(candidate_manifest["production_flash_allowed"])
            self.assertEqual(set(candidate_manifest["upload_entrypoints"].values()), {"UNVERIFIED"})
            self.assertFalse(list(candidate.glob("*.mp716upd")))
            self.assertEqual({p.name for p in candidate.glob("*.bin")}, {
                signed_path.name, f"MP716-{version}-sysupgrade.bin", f"MP716-{version}-initramfs.bin",
            })
            signed_body, _, signed_meta = split_sysupgrade_metadata(signed_path.read_bytes())
            self.assertEqual(signed_body[:4], b"\x27\x05\x19\x56")
            self.assertEqual(signed_body[32:64], b"ZC-AP".ljust(32, b"\0"))
            self.assertEqual(signed_body[64:], body[64:])
            self.assertIn("mp716_auth", signed_meta)

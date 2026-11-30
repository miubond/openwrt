"""Exercise the release gates and the production signature handoff offline."""

import hashlib
import importlib.util
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from tests.support.images import uimage_payload

ROOT = Path(__file__).resolve().parents[2]


def script(name):
    spec = importlib.util.spec_from_file_location(name, ROOT / f"scripts/{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class JointReleaseTests(unittest.TestCase):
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
            payload.write_bytes(uimage_payload())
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
                        "delivery": {"image": image.name, "image_type": kind, "image_sha256": stage.digest(image)},
                    }), encoding="utf-8")
                (directory / "ucode-compile.log").write_text("ucode compile passed\n", encoding="utf-8")
                (directory / filename).write_bytes(pub.read_bytes())
            (lan / "openwrt.config").write_text("fixture\n", encoding="ascii")
            (lan / "sysupgrade-metadata.json").write_text(json.dumps({
                "supported_devices": ["yunxm,mp716"],
                "version": {"version": stage.config("openwrt.version"), "target": "ramips/mt76x8"},
            }), encoding="utf-8")
            (lan / "joint-image.json").write_text(json.dumps({
                "image_sha256": stage.digest(payload), "api_contract": stage.config("native-api.version"),
                "firmware_source_commit": stage.git("rev-parse", "HEAD"),
                "kernel": "fixture", "overlay_bytes": 1048576,
            }), encoding="utf-8")
            version = stage.config("firmware.version")
            web = stage.read_json(ROOT / "web/package.json")["version"]
            profile = stage.load_profile(ROOT / "config/production-device.profile")
            profile.update(installed_custom_firmware=version, web_ui=web)
            (inputs / "target-device.profile").write_text(
                "".join(f"{key}={value}\n" for key, value in profile.items()), encoding="ascii")
            output = root / "release"
            # The fixture lives outside the source checkout, like the signing runner.
            with patch.dict(os.environ, {"GITHUB_SHA": stage.git("rev-parse", "HEAD")}):
                (ram / "ram-upgrade.pub").write_bytes(bytes(32))
                with self.assertRaisesRegex(ValueError, "Embedded release key differs"):
                    stage.release(inputs, pub, priv, output)
                (ram / "ram-upgrade.pub").write_bytes(pub.read_bytes())
                stage.release(inputs, pub, priv, output)
            manifest = stage.read_json(output / "build-manifest.json")
            self.assertEqual(manifest["hardware_acceptance"], "UNVERIFIED")
            self.assertEqual(manifest["customer_upgrade_file"], f"MP716-{version}.mp716upd")
            for item in manifest["artifacts"]:
                path = output / item["name"]
                self.assertEqual(item["sha256"], hashlib.sha256(path.read_bytes()).hexdigest())

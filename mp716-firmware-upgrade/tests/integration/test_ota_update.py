from __future__ import annotations

import hashlib
import importlib.util
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from packer.mp716_fwpack import public_from_seed
from packer.mp716_fwverify import load_profile, verify_file
from tests.support.images import new_seed, uimage_payload, write_profile

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("build_ota_update", ROOT / "scripts/build-ota-update.py")
ota = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(ota)


class OtaUpdateTests(unittest.TestCase):
    def setUp(self):
        self.work = Path(self.enterContext(TemporaryDirectory()))
        self.key = self.work / "release.priv"
        self.pub = self.work / "upgrade.pub"
        self.profile = self.work / "installed.profile"
        self.out = self.work / "update"
        self.version = (ROOT / "config/firmware.version").read_text(encoding="ascii").strip()
        seed = new_seed()
        self.key.write_bytes(seed)
        self.pub.write_bytes(public_from_seed(seed))
        write_profile(self.profile, hardware_revision="mp716-r1", installed_custom_firmware="0.0.0")

    def build(self):
        return ota.build_update(self.profile, self.pub, self.key, self.out)

    def image_fixture(self, web, profile, public_key, output):
        self.assertEqual(load_profile(profile)["installed_custom_firmware"], self.version)
        self.assertEqual(load_profile(profile)["hardware_revision"], "mp716-r1")
        output.mkdir()
        (output / "openwrt-yunxm_mp716-squashfs-sysupgrade.bin").write_bytes(uimage_payload())
        (output / "sysupgrade-upgrade.pub").write_bytes(public_key.read_bytes())
        (output / "build-report.json").write_text("{}", encoding="utf-8")
        (output / "ucode-compile.log").write_text("compile passed\n", encoding="utf-8")

    def test_update_is_signed_with_the_key_in_the_image_and_verified_for_installed_profile(self):
        with patch.object(ota, "build_image", side_effect=self.image_fixture):
            package = self.build()
        self.assertTrue(verify_file(package, self.pub, self.profile)["ok"])
        self.assertEqual((self.out / "upgrade.pub").read_bytes(), self.pub.read_bytes())
        self.assertEqual(json.loads((self.out / "verify.json").read_text())["test_status"], "UNVERIFIED")
        self.assertEqual(
            (self.out / "SHA256SUMS").read_text().split(),
            [hashlib.sha256(package.read_bytes()).hexdigest(), package.name],
        )
        self.assertFalse(list(self.out.glob("*.priv")))

    def test_rejects_unenrolled_targets_and_wrong_keys_before_building(self):
        with patch.object(ota, "build_image") as build:
            write_profile(self.profile, hardware_revision="ci-lab", installed_custom_firmware="0.0.0")
            with self.assertRaisesRegex(ValueError, "hardware revision"):
                self.build()
            write_profile(self.profile, hardware_revision="mp716-r1", installed_custom_firmware=self.version)
            with self.assertRaisesRegex(ValueError, "newer"):
                self.build()
            write_profile(self.profile, hardware_revision="mp716-r1", installed_custom_firmware="0.0.0")
            self.pub.write_bytes(public_from_seed(new_seed()))
            with self.assertRaisesRegex(ValueError, "does not match the device public key"):
                self.build()
            build.assert_not_called()
        self.assertFalse(self.out.exists())

    def test_rejects_a_different_public_key_extracted_from_the_image(self):
        def image_with_wrong_key(web, profile, public_key, output):
            self.image_fixture(web, profile, public_key, output)
            (output / "sysupgrade-upgrade.pub").write_bytes(public_from_seed(new_seed()))

        with patch.object(ota, "build_image", side_effect=image_with_wrong_key):
            with self.assertRaisesRegex(ValueError, "does not contain the device public key"):
                self.build()
        self.assertFalse(self.out.exists())

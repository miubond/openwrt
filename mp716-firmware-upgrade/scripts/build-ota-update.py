#!/usr/bin/env python3
"""Build a MP716 Web update against a provisioned device profile and signing key."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from packer.image_format import ImageError
from packer.manifest import parse_semver
from packer.mp716_fwpack import load_seed, pack_file, public_from_seed
from packer.mp716_fwverify import load_profile, load_public_key, verify_file
from packer.size_budget import check_mp716upd
from scripts.release_preflight import release_signing_key, validate_release_revision
from scripts.firmware_web_profile import effective_web_version


def build_image(web: Path, profile: Path, public_key: Path, output: Path) -> None:
    subprocess.run(
        [sys.executable, "scripts/sync-web-reference.py"], cwd=ROOT, check=True,
    )
    subprocess.run(
        ["npm", "ci", "--prefix", "web", "--no-audit", "--no-fund"], cwd=ROOT, check=True,
    )
    subprocess.run(["npm", "test", "--prefix", "web"], cwd=ROOT, check=True)
    subprocess.run(
        ["npm", "run", "--prefix", "web", "build:openwrt", "--",
         "--config", "../scripts/vite.firmware.mjs", "--outDir", str(web)],
        cwd=ROOT, check=True,
    )
    env = dict(os.environ)
    env.pop("MP716_HOSTPKG_SESSION", None)
    # The existing builder compares the supplied public key to the SquashFS.
    env.update(MP716_TEST_PUBLIC_KEY=str(public_key), MP716_REQUIRE_UCODE_COMPILE="1")
    subprocess.run(
        ["bash", "scripts/build-openwrt-cached.sh", "--lan-candidate", str(web), str(profile), str(output)],
        cwd=ROOT, env=env, check=True,
    )


def build_update(profile_path: Path, public_key_path: Path, key_path: Path, output: Path) -> Path:
    installed = load_profile(profile_path)
    if installed.get("product") != "MP716":
        raise ValueError("The target profile must declare product=MP716")
    revision = installed.get("hardware_revision", "")
    validate_release_revision(revision)
    base = installed.get("base_firmware")
    if base != "014" or installed.get("vendor_software_version") != base:
        raise ValueError("The target profile is missing a matching original firmware version (014)")
    version = (ROOT / "config/firmware.version").read_text(encoding="ascii").strip()
    if parse_semver(version) <= parse_semver(installed.get("installed_custom_firmware", "")):
        raise ValueError("The build version must be newer than the installed firmware")
    key = release_signing_key(key_path)
    trusted_key = load_public_key(public_key_path)
    if public_from_seed(load_seed(key)) != trusted_key:
        raise ValueError("The signing key does not match the device public key")

    web_ui = effective_web_version()
    upgrade_engine = installed.get("upgrade_engine", "")
    parse_semver(web_ui)
    parse_semver(upgrade_engine)
    output = output.resolve()
    if output.exists():
        raise ValueError(f"Output directory already exists: {output}")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".mp716-ota-", dir=output.parent) as temp:
        work = Path(temp)
        deliverable = work / "update"
        deliverable.mkdir()
        public_key = deliverable / "upgrade.pub"
        public_key.write_bytes(trusted_key)
        image_profile = deliverable / "device.profile"
        image_profile.write_text(
            f"product=MP716\nhardware_revision={revision}\nbase_firmware={base}\n"
            f"vendor_software_version={base}\ninstalled_custom_firmware={version}\n"
            f"web_ui={web_ui}\nupgrade_engine={upgrade_engine}\n",
            encoding="ascii",
        )
        images = work / "images"
        build_image(work / "web", image_profile, public_key, images)
        if (images / "sysupgrade-upgrade.pub").read_bytes() != trusted_key:
            raise ValueError("The built image does not contain the device public key")
        (payload,) = images.glob("*-yunxm_mp716-squashfs-sysupgrade.bin")
        package = deliverable / f"mp716-{version}-update.mp716upd"
        packed = pack_file(
            payload, key, package, hardware_revision=revision, firmware_version=version,
            base_firmware=base, web_ui=web_ui, upgrade_engine=upgrade_engine,
            build_time="", allow_downgrade=False, expected_public_key=trusted_key,
        )
        if not packed["ok"]:
            raise ValueError(packed["detail"])
        budget = check_mp716upd(package)
        if not budget.ok:
            raise ValueError(budget.reason)
        verification = verify_file(package, public_key, profile_path)
        if not verification["ok"]:
            raise ValueError(verification["detail"])
        verification["test_status"] = "UNVERIFIED"
        verification["flash_span_bytes"] = budget.flash_image_bytes
        (deliverable / "verify.json").write_text(
            json.dumps(verification, indent=2, sort_keys=True) + "\n", encoding="utf-8",
        )
        digest = hashlib.sha256(package.read_bytes()).hexdigest()
        (deliverable / "SHA256SUMS").write_text(f"{digest}  {package.name}\n", encoding="ascii")
        for name in ("build-report.json", "ucode-compile.log"):
            shutil.copyfile(images / name, deliverable / name)
        deliverable.rename(output)
    return output / package.name


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--device-profile", type=Path, required=True, help="currently provisioned MP716 profile")
    parser.add_argument("--trusted-public-key", type=Path, required=True, help="public key already trusted by the device")
    parser.add_argument("--private-key", type=Path, required=True, help="matching signing seed outside the repository")
    parser.add_argument("--output", type=Path, required=True, help="new directory for the update package and reports")
    args = parser.parse_args()
    try:
        package = build_update(args.device_profile, args.trusted_public_key, args.private_key, args.output)
    except (ImageError, OSError, ValueError, subprocess.CalledProcessError) as exc:
        print(f"Build failed: {exc}", file=sys.stderr)
        return 1
    print(package)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

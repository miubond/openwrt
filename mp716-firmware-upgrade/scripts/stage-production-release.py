#!/usr/bin/env python3
"""Assemble a production-signed delivery from an inspected native image pair."""

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path

PROJECT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(PROJECT))

from packer.image_format import ImageError
from packer.mp716_fwverify import load_profile, load_public_key
from packer.size_budget import ROOTFS_DATA_BUDGET_BYTES, check_mp716upd
from packer.unified_image import prepare_prefix
from scripts.firmware_web_profile import effective_web_version, profile_digest


def require(condition, message):
    if not condition:
        raise ValueError(message)


def read_json(path):
    return json.loads(path.read_text(encoding="utf-8"))


def config(name):
    return (PROJECT / "config" / name).read_text(encoding="ascii").strip()


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def artifact(directory, pattern):
    paths = sorted(directory.glob(pattern))
    require(len(paths) == 1 and paths[0].is_file(), f"Expected one {pattern} in {directory}")
    return paths[0]


def invoke(args, report):
    result = subprocess.run(args, cwd=PROJECT, stdout=subprocess.PIPE, check=False)
    report.write_bytes(result.stdout)
    require(result.returncode == 0, f"Failed {Path(args[1]).name}: {result.stdout.decode(errors='replace')}")
    return read_json(report)


def git(*args):
    return subprocess.check_output(["git", "-C", str(PROJECT), *args], text=True).strip()


def release(inputs, public_path, key, output, *, unified_candidate=None):
    version = config("firmware.version")
    require(re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version), "Invalid firmware version")
    commit = git("rev-parse", "HEAD")
    require(commit == os.environ.get("GITHUB_SHA", commit), "Release checkout commit mismatch")
    request_path = inputs / "release-request.json"
    source_snapshot_sha256 = None
    if request_path.exists():
        request = read_json(request_path)
        require(isinstance(request, dict) and request.get("firmware_source_commit") == commit
                and request.get("firmware_version") == version, "Release request does not match the build")
        source_snapshot_sha256 = request.get("source_snapshot_sha256")
        if source_snapshot_sha256 is not None:
            require(isinstance(source_snapshot_sha256, str)
                    and re.fullmatch(r"[0-9a-f]{64}", source_snapshot_sha256),
                    "Invalid source snapshot SHA-256 in release request")
        requested_format = request.get("format")
        require(requested_format in ("unified-bin", "legacy-mp716upd"), "Unknown release request format")
        requested_unified = requested_format == "unified-bin"
        require(unified_candidate is None or unified_candidate == requested_unified,
                "Requested signing format conflicts with the build")
        unified_candidate = requested_unified
    if unified_candidate is None:
        unified_candidate = True
    epoch = int(git("show", "-s", "--format=%ct", commit))
    build_time = datetime.fromtimestamp(epoch, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    source = read_json(PROJECT / "web/frontend-source.json")
    web_version = effective_web_version()
    lan, ram = inputs / "target-images", inputs / "ram-images"
    sysupgrade = artifact(lan, "*-yunxm_mp716-squashfs-sysupgrade.bin")
    initramfs = artifact(ram, "*-yunxm_mp716-initramfs*-kernel.bin")
    api = config("native-api.version")
    native = read_json(lan / "sysupgrade-metadata.json")
    require("yunxm,mp716" in native["supported_devices"]
            and native["version"]["version"] == config("openwrt.version")
            and native["version"]["target"] == "ramips/mt76x8", "OpenWrt target metadata mismatch")
    inspected = read_json(lan / "joint-image.json")
    require(inspected["image_sha256"] == digest(sysupgrade) and inspected["api_contract"] == api
            and inspected["firmware_source_commit"] == commit
            and inspected["overlay_bytes"] >= ROOTFS_DATA_BUDGET_BYTES, "Sysupgrade inspection mismatch")
    if unified_candidate:
        require(inspected.get("unified_bin_supported") is True, "Inspected image lacks the unified BIN upgrade runtime")
    web_profile_hash = profile_digest()
    require(inspected.get("firmware_web_profile_sha256") == web_profile_hash,
            "Inspected Vue build does not match the release Web profile")
    rootfs_manifests = {}
    for image, directory, kind in ((sysupgrade, lan, "sysupgrade"), (initramfs, ram, "initramfs")):
        abi = read_json(directory / "vpn-plugin-abi-report.json")
        delivery = abi["delivery"]
        require(abi["ok"] is True and abi["openwrt_commit"] == config("openwrt.commit")
                and delivery["image"] == image.name and delivery["image_type"] == kind
                and delivery["image_sha256"] == digest(image), "VPN ABI report does not match image")
        require(abi.get("vpn_profile") == "openvpn-wireguard"
                and all(re.fullmatch(r"[0-9a-f]{64}", abi.get(field) or "")
                        for field in ("openvpn_sha256", "wireguard_tools_sha256")),
                "Missing OpenVPN and WireGuard verification for " + image.name)
        require("ucode compile passed" in (directory / "ucode-compile.log").read_text(encoding="utf-8"),
                f"Missing target ucode compile check for {image.name}")
        rootfs = read_json(directory / "rootfs-manifest.json")
        require(rootfs["image"] == image.name and rootfs["image_sha256"] == digest(image)
                and rootfs["bytes"] == image.stat().st_size and rootfs["firmware_version"] == version
                and rootfs["layout"]["kernel_crc32"] == "passed" and rootfs["packages"],
                f"Missing or invalid inspected rootfs manifest for {image.name}")
        if kind == "initramfs":
            require(rootfs["layout"]["uimage_header_crc32"] == "passed"
                    and rootfs["layout"]["asset_count"] == inspected["web_files"],
                    "RAM image header or Vue asset count differs from inspection")
        rootfs_manifests[kind] = rootfs
    public = load_public_key(public_path)
    require(public == (lan / "sysupgrade-upgrade.pub").read_bytes() == (ram / "ram-upgrade.pub").read_bytes(),
            "Embedded release key differs from the trusted signing key")
    profile = load_profile(inputs / "target-device.profile")
    release_profile = load_profile(PROJECT / "config/production-device.profile")
    require(profile == {**release_profile, "installed_custom_firmware": version, "web_ui": web_version},
            "Production device profile mismatch")
    if output.exists():
        raise ValueError(f"Release output already exists: {output}")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as staging:
        stage = Path(staging)
        extension = ".bin" if unified_candidate else ".mp716upd"
        package = stage / f"MP716-{version}{extension}"
        with tempfile.TemporaryDirectory(dir=stage) as temporary:
            payload = sysupgrade
            expected_hash = inspected["image_sha256"]
            format_option = []
            if unified_candidate:
                temp = Path(temporary)
                factory_dir = temp / "factory"
                factory = invoke([sys.executable, "scripts/stage-factory-install.py", str(sysupgrade),
                                  "--inspection", str(lan / "joint-image.json"), "--build-commit", commit,
                                  "--version", version, "--output", str(factory_dir)], temp / "factory.json")
                payload = factory_dir / factory["image"]
                signed_prefix, _ = prepare_prefix(payload.read_bytes())
                expected_hash = hashlib.sha256(signed_prefix).hexdigest()
                format_option = ["--unified"]
            invoke([sys.executable, "scripts/release_preflight.py", "--payload", str(payload),
                    "--private-key", str(key), "--trusted-public-key", str(public_path),
                    "--out", str(package), "--hardware-revision", profile["hardware_revision"],
                    "--firmware-version", version, "--base-firmware", profile["base_firmware"],
                    "--web-ui", web_version, "--upgrade-engine", profile["upgrade_engine"],
                    "--build-time", build_time, *format_option], stage / "pack.json")
        verification = invoke([sys.executable, "packer/mp716_fwverify.py", str(package),
                               "--public-key", str(public_path), "--profile",
                               str(PROJECT / "config/production-device.profile")], stage / "offline-verify.json")
        require(verification["ok"] and verification["signature_checked"] and verification["payload_sha256"] == expected_hash,
                "Signed package does not match the inspected payload")
        if unified_candidate:
            require(verification.get("container_format") == "MP716BIN", "Expected a unified MP716 BIN")
            flash_span = inspected["flash_span_bytes"]
        else:
            size = check_mp716upd(package)
            require(size.ok, size.reason)
            flash_span = size.flash_image_bytes
        sys_name = stage / f"MP716-{version}-sysupgrade.bin"
        ram_name = stage / f"MP716-{version}-initramfs.bin"
        shutil.copyfile(sysupgrade, sys_name)
        shutil.copyfile(initramfs, ram_name)
        files = [
            {"name": path.name, "sha256": digest(path), "bytes": path.stat().st_size, "purpose": purpose}
            for path, purpose in ((package, "unified_upgrade_candidate" if unified_candidate else "production_upgrade"),
                                  (sys_name, "internal_sysupgrade"),
                                  (ram_name, "ram_verification"))
        ]
        upgrade_artifact = files[0]
        manifest = {
            "product": "MP716", "board": "yunxm,mp716", "hardware_revision": profile["hardware_revision"],
            "firmware_version": version, "firmware_source_commit": commit, "build_time_utc": build_time,
            "openwrt_version": config("openwrt.version"), "openwrt_commit": config("openwrt.commit"),
            "kernel": inspected["kernel"], "web_version": web_version, "vpn_profile": "openvpn-wireguard",
            "frontend_source_commit": source["source_commit"],
            "frontend_source_tree_sha256": source["source_tree_sha256"],
            "firmware_web_profile_sha256": web_profile_hash,
            "api_contract": api, "api_source_commit": commit, "upgrade_engine": profile["upgrade_engine"],
            "signing_public_key_sha256": hashlib.sha256(public).hexdigest(),
            "flash_span_bytes": flash_span, "overlay_bytes": inspected["overlay_bytes"],
            "offline_signature_verified": True, "hardware_acceptance": "UNVERIFIED",
            "customer_upgrade_file": upgrade_artifact["name"],
            "customer_upgrade_sha256": upgrade_artifact["sha256"], "artifacts": files,
        }
        if source_snapshot_sha256 is not None:
            manifest["source_snapshot_sha256"] = source_snapshot_sha256
        if unified_candidate:
            manifest["production_flash_allowed"] = False
            manifest["upload_entrypoints"] = {"stock_014_web": "UNVERIFIED", "native_web": "UNVERIFIED"}
        manifest_path = stage / "build-manifest.json"
        packages_path = stage / "firmware-package-manifest.json"
        packages_path.write_text(json.dumps(rootfs_manifests, indent=2) + "\n", encoding="utf-8")
        manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
        (stage / "SHA256SUMS").write_text(
            "".join(f"{item['sha256']}  {item['name']}\n" for item in files)
            + "".join(f"{digest(path)}  {path.name}\n" for path in (manifest_path, packages_path)), encoding="ascii",
        )
        shutil.copyfile(inputs / "target-device.profile", stage / "device.profile")
        shutil.copyfile(lan / "openwrt.config", stage / "openwrt.config")
        shutil.copyfile(lan / "joint-image.json", stage / "joint-image.json")
        stage.rename(output)
    print(json.dumps(manifest))


if __name__ == "__main__":
    import argparse

    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("inputs", "public-key", "private-key", "output"):
        parser.add_argument(f"--{name}", required=True, type=Path)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--unified-candidate", action="store_true", default=None,
                      help="require the unified BIN format")
    mode.add_argument("--legacy-mp716upd", dest="unified_candidate", action="store_false",
                      help="sign a legacy container for existing devices")
    args = parser.parse_args()
    try:
        release(args.inputs.resolve(), args.public_key.resolve(), args.private_key.resolve(), args.output.resolve(),
                unified_candidate=args.unified_candidate)
    except (ValueError, OSError, ImageError, KeyError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"{exc}\n")

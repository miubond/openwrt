#!/usr/bin/env python3
"""Bind the standalone Image Builder to the MP716 compiled inputs."""

import argparse
import hashlib
import json
import re
import shutil
import subprocess
from pathlib import Path

PROJECT = Path(__file__).resolve().parents[1]
TARGET = "ramips/mt76x8/yunxm_mp716"
MANIFEST = "imagebuilder-manifest.json"
COMPILED_INPUTS = (
    "device", "agent", "shared", "openwrt-overlay", "integration/openwrt-package",
    "integration/ram-web/dhcp-discover.c", "scripts/prepare-native-services.py",
    "scripts/build-openwrt-test.sh", "config/openwrt.commit", "config/openwrt.version",
)


def hash_file(path):
    with path.open("rb") as data:
        return hashlib.file_digest(data, "sha256").hexdigest()


def base_digest():
    paths = subprocess.check_output(
        ["git", "-C", str(PROJECT), "ls-files", "-z", "--", *COMPILED_INPUTS],
    ).decode("utf-8").split("\0")
    files = {name: hash_file(PROJECT / name) for name in sorted(filter(None, paths))}
    return hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest()


def create(archive, config, output):
    output.mkdir(parents=True, exist_ok=False)
    shutil.copyfile(archive, output / archive.name)
    shutil.copyfile(config, output / "openwrt.config")
    manifest = {
        "schema": 1, "target": TARGET, "compiled_inputs_sha256": base_digest(),
        "archive": archive.name, "archive_sha256": hash_file(archive),
        "config_sha256": hash_file(config),
        "openwrt_commit": (PROJECT / "config/openwrt.commit").read_text(encoding="ascii").strip(),
        "base_firmware_commit": subprocess.check_output(
            ["git", "-C", str(PROJECT), "rev-parse", "HEAD"], text=True,
        ).strip(),
    }
    path = output / MANIFEST
    path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="ascii")
    print(f"MP716 Image Builder manifest SHA256: {hash_file(path)}")


def verify(output, expected):
    path = output / MANIFEST
    if not re.fullmatch(r"[0-9a-f]{64}", expected) or hash_file(path) != expected:
        raise ValueError("Image Builder manifest does not match the supplied SHA256")
    manifest = json.loads(path.read_text(encoding="ascii"))
    if (manifest["schema"] != 1 or manifest["target"] != TARGET
            or manifest["compiled_inputs_sha256"] != base_digest()):
        raise ValueError("MP716 compiled inputs changed. Export a new Image Builder with the full workflow.")
    name = manifest["archive"]
    if not re.fullmatch(r"openwrt-imagebuilder-[A-Za-z0-9_.-]+\.tar\.zst", name):
        raise ValueError("Unexpected Image Builder archive name")
    archive = output / name
    if hash_file(archive) != manifest["archive_sha256"]:
        raise ValueError("Image Builder archive SHA256 mismatch")
    if hash_file(output / "openwrt.config") != manifest["config_sha256"]:
        raise ValueError("Image Builder package selection SHA256 mismatch")
    print(archive.resolve())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    create_parser = sub.add_parser("create")
    for name in ("archive", "config", "output"):
        create_parser.add_argument(name, type=Path)
    verify_parser = sub.add_parser("verify")
    verify_parser.add_argument("output", type=Path)
    verify_parser.add_argument("sha256")
    args = parser.parse_args()
    try:
        if args.command == "create":
            create(args.archive, args.config, args.output)
        else:
            verify(args.output, args.sha256)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"{exc}\n")


if __name__ == "__main__":
    main()

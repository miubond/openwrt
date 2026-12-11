#!/usr/bin/env python3
"""Key a runner-local baseline by compiled inputs and OpenWrt build policy."""

import hashlib
import json
from pathlib import Path
import subprocess
import sys


PROJECT = Path(__file__).resolve().parents[1]
BASE = (
    "openwrt-overlay", "config/openwrt.commit", "config/openwrt-packages.commit",
    "config/openwrt-toolchain.conf", "config/openwrt.version",
    "scripts/build-openwrt-test.sh", "scripts/prepare-native-services.py",
    "integration/ram-web/ram-web.dtsi", "integration/openwrt-package",
)
MP716_PACKAGE = ("agent", "device", "shared", "integration/ram-web/dhcp-discover.c")


def digest(paths):
    files = subprocess.check_output([
        "git", "ls-files", "-z", "--cached", "--others", "--exclude-standard",
        "--", *paths,
    ], cwd=PROJECT).decode().split("\0")
    contents = {}
    for name in sorted(set(files) - {""}):
        file = PROJECT / name
        if file.is_symlink():
            raise ValueError(f"Unexpected symlink in build inputs: {name}")
        if file.is_file():
            with file.open("rb") as stream:
                contents[name] = hashlib.file_digest(stream, "sha256").hexdigest()
        elif file.exists():
            raise ValueError(f"Unexpected build input type: {name}")
        else:
            contents[name] = None
    return hashlib.sha256(json.dumps(contents, sort_keys=True).encode()).hexdigest()


if __name__ == "__main__":
    profile = Path(sys.argv[1]).resolve(strict=True)
    settings = (
        digest(BASE), digest(MP716_PACKAGE),
        hashlib.sha256(profile.read_bytes()).hexdigest(),
        sys.argv[2],  # Image Builder changes the effective OpenWrt config.
    )
    print("\n".join(settings))

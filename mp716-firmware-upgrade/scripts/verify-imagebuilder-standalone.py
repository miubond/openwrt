#!/usr/bin/env python3
"""Confirm a fast Image Builder output is a complete, gate-checked LAN upgrade candidate."""

from __future__ import annotations

import argparse
import json
from pathlib import Path

REQUIRED = (
    "joint-image.json",
    "rootfs-files.txt",
    "vpn-crypto-report.json",
    "vpn-plugin-abi-report.json",
    "ucode-compile.log",
    "offline-verify.json",
    "openwrt.config",
    "imagebuilder-manifest.json",
)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    output = args.output.resolve()
    missing = [name for name in REQUIRED if not (output / name).is_file()]
    if missing:
        raise SystemExit(f"Standalone Image Builder output missing: {', '.join(missing)}")
    joint = json.loads((output / "joint-image.json").read_text(encoding="utf-8"))
    offline = json.loads((output / "offline-verify.json").read_text(encoding="utf-8"))
    bins = list(output.glob("*-yunxm_mp716-squashfs-sysupgrade.bin"))
    if len(bins) != 1:
        raise SystemExit("Expected exactly one sysupgrade image")
    if joint.get("static_checks_passed") is not True:
        raise SystemExit("joint-image.json reports static_checks_passed != true")
    if offline.get("ok") is not True:
        raise SystemExit("offline mp716upd verification failed")
    report = {
        "schema": 1,
        "hardware_acceptance": "UNVERIFIED",
        "production_ready": False,
        "sysupgrade": bins[0].name,
        "bytes": bins[0].stat().st_size,
        "upgradeable": True,
        "gates": REQUIRED,
    }
    print(json.dumps(report, indent=2))
    (output / "imagebuilder-standalone-report.json").write_text(
        json.dumps(report, indent=2) + "\n", encoding="utf-8",
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
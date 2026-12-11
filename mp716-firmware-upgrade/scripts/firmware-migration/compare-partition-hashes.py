#!/usr/bin/env python3
"""Compare full-flash or partition dumps against expected regions (offline)."""

from __future__ import annotations

import argparse
import hashlib
import json
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

from _flash_layout import (  # noqa: E402
    CONFIG_BYTES,
    FACTORY_BYTES,
    FIRMWARE_BYTES,
    FIRMWARE_OFFSET,
    FLASH_CHIP_BYTES,
    UBOOT_BYTES,
)


def sha256_slice(data: bytes, start: int, length: int) -> str:
    return hashlib.sha256(data[start : start + length]).hexdigest()


def analyze_fullflash(path: Path) -> dict:
    data = path.read_bytes()
    if len(data) != FLASH_CHIP_BYTES:
        return {"ok": False, "error": f"expected {FLASH_CHIP_BYTES} bytes, got {len(data)}"}
    regions = {
        "u-boot": {"offset": 0, "length": UBOOT_BYTES},
        "config": {"offset": UBOOT_BYTES, "length": CONFIG_BYTES},
        "factory": {"offset": UBOOT_BYTES + CONFIG_BYTES, "length": FACTORY_BYTES},
        "firmware": {"offset": FIRMWARE_OFFSET, "length": FIRMWARE_BYTES},
    }
    out = {"ok": True, "file": str(path), "sha256_whole": hashlib.sha256(data).hexdigest(), "regions": {}}
    for name, spec in regions.items():
        out["regions"][name] = {
            **spec,
            "sha256": sha256_slice(data, spec["offset"], spec["length"]),
        }
    return out


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Compare MP716 flash region hashes (read-only).")
    parser.add_argument("image", type=Path, help="mp716-fullflash.bin or firmware partition dump")
    parser.add_argument("--expect", type=Path, help="JSON with expected region sha256 values")
    parser.add_argument("-o", "--json-out", type=Path)
    args = parser.parse_args(argv)
    path = args.image.resolve()
    data = path.read_bytes()
    if len(data) == FLASH_CHIP_BYTES:
        report = analyze_fullflash(path)
    elif len(data) == FIRMWARE_BYTES:
        report = {
            "ok": True,
            "file": str(path),
            "kind": "firmware-only",
            "sha256": hashlib.sha256(data).hexdigest(),
            "note": "Compare against stock upgrade bin separately; dump is not an upgrade package.",
        }
    else:
        report = {"ok": False, "error": f"unrecognized size {len(data)}"}

    if args.expect and report.get("ok"):
        expected = json.loads(args.expect.read_text(encoding="utf-8"))
        mismatches = []
        for name, spec in expected.get("regions", {}).items():
            got = report.get("regions", {}).get(name, {}).get("sha256")
            if got and got != spec:
                mismatches.append({"region": name, "expected": spec, "got": got})
        report["expect_compare"] = {"ok": not mismatches, "mismatches": mismatches}
        report["ok"] = report["ok"] and not mismatches

    text = json.dumps(report, indent=2, ensure_ascii=False) + "\n"
    if args.json_out:
        args.json_out.write_text(text, encoding="utf-8")
    print(text)
    return 0 if report.get("ok") else 2


if __name__ == "__main__":
    raise SystemExit(main())
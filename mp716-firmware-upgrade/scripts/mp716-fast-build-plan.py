#!/usr/bin/env python3
"""Choose full OpenWrt baseline vs standalone Image Builder fast packaging."""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

PROJECT = Path(__file__).resolve().parents[1]

# Changes here invalidate the exported Image Builder / kernel baseline.
FULL_PREFIXES = (
    "openwrt-overlay/",
    "config/openwrt.",
    "integration/ram-web/ram-web.dtsi",
    "integration/ram-web/dhcp-discover.c",
    "integration/openwrt-package/",
    "device/",
    "agent/",
    "shared/",
    "scripts/build-openwrt-test.sh",
    "scripts/prepare-native-services.py",
)

FAST_PREFIXES = (
    "web/",
    "integration/ram-web/",
    "scripts/",
    "config/firmware.version",
    "config/test-device.profile",
    "config/production-device.profile",
)

FULL_FILE = re.compile(
    r"^(openwrt-overlay/|config/openwrt\.|integration/ram-web/ram-web\.dtsi|"
    r"integration/ram-web/dhcp-discover\.c|integration/openwrt-package/|device/|agent/|shared/"
    r"|scripts/build-openwrt-test\.sh|scripts/prepare-native-services\.py)",
)


def changed_files(base: str, head: str) -> list[str]:
    output = subprocess.check_output(
        ["git", "diff", "--name-only", f"{base}..{head}", "--", "."],
        cwd=PROJECT,
        text=True,
    )
    return [line for line in output.splitlines() if line.strip()]


def classify(paths: list[str]) -> dict:
    full = [path for path in paths if FULL_FILE.match(path)]
    fast_only = [
        path for path in paths
        if not FULL_FILE.match(path)
        and (path.startswith(FAST_PREFIXES) or path.endswith((".uc", ".vue", ".ts", ".css", ".json")))
    ]
    other = [path for path in paths if path not in full and path not in fast_only]
    if full:
        mode = "full-build"
        reason = "compiled_baseline_inputs_changed"
    elif other:
        mode = "full-build"
        reason = "unclassified_changes"
    elif fast_only:
        mode = "fast-firmware"
        reason = "web_ucode_or_runtime_scripts_only"
    else:
        mode = "fast-firmware"
        reason = "no_diff_or_dispatch"
    return {
        "mode": mode,
        "reason": reason,
        "full_paths": full,
        "fast_paths": fast_only,
        "other_paths": other,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", default="HEAD~1")
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    plan = classify(changed_files(args.base, args.head))
    plan["hardware_acceptance"] = "UNVERIFIED"
    plan["production_ready"] = False
    if args.json:
        print(json.dumps(plan, indent=2))
    else:
        print(f"mode={plan['mode']} reason={plan['reason']}")
    return 0 if plan["mode"] == "fast-firmware" else 1


if __name__ == "__main__":
    sys.exit(main())
#!/usr/bin/env python3
"""Summarize build measurements and independent rootfs/signing checks."""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess

PROJECT = Path(__file__).resolve().parents[1]
BUILD = PROJECT / "build"
PROFILES = {"lan": "target-images", "ram": "ram-images"}


def read(path):
    return path.read_text(encoding="utf-8", errors="replace") if path.is_file() else ""


def json_report(path):
    contents = read(path)
    return json.loads(contents) if contents else None


def elapsed(log, label):
    result = re.search(rf"^{re.escape(label)} elapsed: ([0-9.]+) s", log, re.M)
    return float(result[1]) if result else None


def key_values(log, prefix):
    line = next((line for line in reversed(log.splitlines()) if line.startswith(prefix)), "")
    return dict(re.findall(r"(\w+)=([\w-]+)", line))


def ccache(log):
    result = re.search(r"^\s*Hits:\s+(\d+)\s*/\s*(\d+)\s*\(\s*([0-9.]+)\s*%\)", log, re.M)
    if result:
        return {"hits": int(result[1]), "lookups": int(result[2]), "hit_percent": float(result[3])}
    return None


def cache_bytes(variable):
    value = os.getenv(variable)
    if not value or not Path(value).is_dir():
        return 0
    result = subprocess.run(["du", "-sb", "--", value], capture_output=True, text=True, check=False)
    return int(result.stdout.split()[0]) if result.returncode == 0 else None


def collect_profile(label, path):
    log = read(BUILD / "ci-logs" / ("sysupgrade.log" if label == "lan" else "initramfs.log"))
    make_log = read(path / "build.log")
    plan = key_values(log, "MP716 build plan:")
    toolchain = re.search(r"^MP716 toolchain cache (hit|cold or incomplete): ([a-f0-9]{64}) "
                          r"reason=(\w+) bytes=(\d+)", log, re.M)
    cache = {"status": "not_run"} if not toolchain else {
        "status": "hit" if toolchain[1] == "hit" else "miss",
        "key": toolchain[2], "reason": toolchain[3], "bytes": int(toolchain[4]),
    }
    timing = {
        "wall_seconds": elapsed(log, "LAN sysupgrade" if label == "lan" else "RAM initramfs"),
        "download_seconds": elapsed(read(path / "download.log"), "OpenWrt downloads"),
        "make_seconds": elapsed(make_log, "OpenWrt make"),
        "package_compile_targets_invoked": sorted(set(re.findall(
            r"^time: package/(\S+?)/compile#", make_log, re.M))),
        "rebuilt_apks": read(path / "rebuilt-apks.txt").splitlines(),
        "plan": plan or None,
    }
    manifest = json_report(path / "rootfs-manifest.json")
    layout = {
        "rootfs": manifest["layout"] if manifest else None,
        "joint_image": json_report(path / "joint-image.json"),
        "build_report": json_report(path / "build-report.json"),
        "vpn_crypto": json_report(path / "vpn-crypto-report.json"),
        "vpn_plugin_abi": json_report(path / "vpn-plugin-abi-report.json"),
    }
    return timing, cache, ccache(read(path / "ccache.log")), manifest, layout


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--status", required=True, type=int)
    parser.add_argument("--wall-seconds", required=True, type=int)
    args = parser.parse_args()
    timings, toolchains, compilers, manifests, layouts = {}, {}, {}, {}, {}
    for label, path in PROFILES.items():
        timings[label], toolchains[label], compilers[label], manifests[label], layouts[label] = (
            collect_profile(label, BUILD / path)
        )
    status = "failed" if args.status else "passed"
    if not args.status and (None in manifests.values() or not all(layout["build_report"] for layout in layouts.values())):
        raise ValueError("Completed image build is missing final rootfs reports")
    resources = json_report(BUILD / "web-release-check.json")
    logs = re.sub(r"\x1b\[[0-9;]*m", "", read(BUILD / "ci-logs/vue-build.log"))
    counts = {label: int(match[1]) if (match := re.search(rf"{label}\s+(\d+) passed", logs)) else None
              for label in ("Test Files", "Tests")}
    common = {"schema": 1, "image_build": status, "hardware_acceptance": "UNVERIFIED"}
    reports = {
        "build-timing-report.json": {**common, "requested_mode": os.getenv("MP716_BUILD_MODE", "auto"),
                                     "wall_seconds": args.wall_seconds,
                                     "web_seconds": elapsed(read(BUILD / "ci-logs/web.log"), "MP716 Web build"),
                                     "profiles": timings},
        "cache-hit-report.json": {**common, "toolchain": toolchains, "ccache": compilers,
                                  "download_bytes": cache_bytes("MP716_DOWNLOAD_DIR"),
                                  "ccache_bytes": cache_bytes("MP716_CCACHE_DIR")},
        "cache-invalidation-report.json": {
            **common, "openwrt_commit": read(PROJECT / "config/openwrt.commit").strip(),
            "packages_feed_commit": read(PROJECT / "config/openwrt-packages.commit").strip(),
            "toolchain": toolchains, "baselines": {label: entry["plan"] for label, entry in timings.items()},
        },
        "firmware-package-manifest.json": {**common, "profiles": manifests},
        "image-layout-report.json": {**common, "profiles": layouts,
                                      "final_signature_check": "pending_release_packaging"},
        "web-assets-report.json": {**common, "asset_count": len(resources["files"]) if resources else None,
                                    "vitest": counts, "bundle": resources},
        "firmware-size-report.json": {**common, "profiles": {
            label: manifest["bytes"] if manifest else None for label, manifest in manifests.items()},
            "lan_overlay_bytes": (layouts["lan"]["joint_image"] or {}).get("overlay_bytes")},
    }
    for name, body in reports.items():
        (BUILD / name).write_text(json.dumps(body, indent=2, sort_keys=True) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()

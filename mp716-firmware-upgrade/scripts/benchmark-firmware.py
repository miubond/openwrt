#!/usr/bin/env python3
"""Run seven repeatable MP716 build scenarios in a dedicated Git checkout."""

import argparse
import difflib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time


PROJECT = Path(__file__).resolve().parents[1]
REPORTS = (
    "build-timing-report.json", "cache-hit-report.json", "cache-invalidation-report.json",
    "firmware-package-manifest.json", "image-layout-report.json", "web-assets-report.json",
    "firmware-size-report.json",
)


def lab_build(output):
    env = dict(os.environ)
    for name in ("MP716_CI_SIGNING_KEY", "MP716_TEST_PUBLIC_KEY", "MP716_RAM_TEST_PUBLIC_KEY",
                 "MP716_FACTORY_ROOT_PASSWORD_HASH", "MP716_FACTORY_WEB_PASSWORD_HASH", "GITHUB_SHA"):
        env.pop(name, None)
    command = [sys.executable, "scripts/prepare-ci-test-key.py", "--output", str(output / "lab-keys")]
    subprocess.run(command, cwd=PROJECT, env=env, check=True)
    env.update({"MP716_OPENWRT_CACHE_DIR": str(output / "cache"),
           "MP716_CCACHE_DIR": str(output / "ccache"), "MP716_DOWNLOAD_DIR": str(output / "downloads"),
           "MP716_PRODUCTION_PUBLIC_KEY": str(output / "lab-keys/upgrade.pub"), "MP716_KEEP_BASELINE": "1",
           "MP716_EXPORT_IMAGEBUILDER": "0", "MP716_EXPORT_WIREGUARD_RAM": "0",
           "SOURCE_DATE_EPOCH": subprocess.check_output(
               ["git", "show", "-s", "--format=%ct", "HEAD"], cwd=PROJECT, text=True).strip()})

    page = "src/pages/DashboardPage.vue"
    vue_source = (PROJECT / "web" / page).read_text(encoding="utf-8").splitlines(keepends=True)
    vue_variant = vue_source + ["\n<style scoped>\n:global(.mp716-perf-fixture) { color: #123456; }\n</style>\n"]
    vue_patch = "".join(difflib.unified_diff(vue_source, vue_variant, "a/" + page, "b/" + page))
    scenarios = [
        ("cold", "full-build", None, None),
        ("same-source", "auto", None, None),
        ("vue-only", "auto", "config/native-web-css.patch",
         lambda source: source + "\ndiff --git a/" + page + " b/" + page + "\n" + vue_patch),
        ("ucode-only", "auto", "integration/ram-web/cloud-report-lib.uc",
         lambda source: source + "\n/* MP716 performance fixture. */\n"),
        ("agent", "auto", "agent/main.c",
         lambda source: source + "\n/* MP716 performance fixture. */\n"),
        ("dts", "auto", "openwrt-overlay/target/linux/ramips/dts/mt7628an_yunxm_mp716.dts",
         lambda source: source.replace('/ {\n', '/ {\n\tmp716,performance-fixture;\n', 1)),
        ("package-config", "auto", "scripts/build-openwrt-test.sh",
         lambda source: source.replace("CONFIG_BUSYBOX_CONFIG_PING=y\n",
                                       "CONFIG_BUSYBOX_CONFIG_PING=y\nCONFIG_BUSYBOX_CONFIG_WHOAMI=y\n", 1)),
    ]
    results = {}
    for label, mode, relative, transform in scenarios:
        directory = output / label
        directory.mkdir()
        source = PROJECT / relative if relative else None
        if source:
            original = source.read_bytes()
            variant = transform(original.decode("utf-8"))
            if variant.encode("utf-8") == original:
                raise ValueError(f"Benchmark fixture did not change {relative}")
            source.write_text(variant, encoding="utf-8", newline="\n")
        started = time.monotonic()
        try:
            with (directory / "build.log").open("wb") as log:
                status = subprocess.run(["bash", "scripts/mp716-build-mode.sh", mode], cwd=PROJECT,
                                        env=env, stdout=log, stderr=subprocess.STDOUT).returncode
            for report in REPORTS:
                observed = PROJECT / "build" / report
                if observed.is_file():
                    shutil.copyfile(observed, directory / report)
            if status == 0:
                with (directory / "signature.log").open("wb") as log:
                    status = subprocess.run([
                        sys.executable, "scripts/stage-production-release.py", "--inputs", "build",
                        "--public-key", env["MP716_PRODUCTION_PUBLIC_KEY"], "--private-key",
                        str(output / "lab-keys/ci-test.priv"), "--output", str(directory / "signed"),
                        "--unified-candidate",
                    ], cwd=PROJECT, env=env, stdout=log, stderr=subprocess.STDOUT).returncode
                if status == 0:
                    layout_path = directory / "image-layout-report.json"
                    layout = json.loads(layout_path.read_text())
                    layout["final_signature_check"] = {
                        "signing": "test-key",
                        "result": json.loads((directory / "signed/offline-verify.json").read_text()),
                    }
                    layout_path.write_text(json.dumps(layout, indent=2) + "\n", encoding="utf-8")
                    size_path = directory / "firmware-size-report.json"
                    sizes = json.loads(size_path.read_text())
                    release = json.loads((directory / "signed/build-manifest.json").read_text())
                    sizes["signed_candidate"] = release["artifacts"][0]
                    size_path.write_text(json.dumps(sizes, indent=2) + "\n", encoding="utf-8")
            results[label] = {"status": "passed" if status == 0 else "failed", "exit_status": status,
                              "seconds": round(time.monotonic() - started, 3), "changed_path": relative}
        finally:
            if source:
                source.write_bytes(original)
            (output / "benchmark-summary.json").write_text(
                json.dumps({"hardware_acceptance": "UNVERIFIED", "signing": "test-key",
                            "scenarios": results}, indent=2) + "\n", encoding="utf-8")
    return int(any(result["status"] != "passed" for result in results.values()))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--isolated-checkout", action="store_true", required=True)
    args = parser.parse_args()
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=False)
    try:
        return lab_build(output)
    finally:
        (output / "lab-keys/ci-test.priv").unlink(missing_ok=True)


if __name__ == "__main__":
    sys.exit(main())

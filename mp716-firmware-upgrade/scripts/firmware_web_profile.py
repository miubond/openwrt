"""Build the device-specific Vue UI in a temporary copy of the pinned source."""

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

PROJECT = Path(__file__).resolve().parents[1]
WEB = PROJECT / "web"
PATCH = PROJECT / "config/native-web-vpn.patch"
PROFILE_FILES = (
    "src/nav.ts",
    "src/router/index.ts",
    "src/nav.spec.ts",
    "src/pages/DevicesPage.spec.ts",
    "src/pages/advanced/WireGuardPages.spec.ts",
    "src/api/adapters/device-adapter.ts",
    "tests/unit/native-http-methods.spec.ts",
    "native-web-contract.json",
)


def stage(directory, files):
    for name in files:
        destination = directory / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(WEB / name, destination)
    # The staging directory may be inside the firmware checkout. Apply paths
    # relative to this copy, regardless of the caller's Git work tree.
    env = {**os.environ, "GIT_CEILING_DIRECTORIES": str(directory.parent)}
    subprocess.run(["git", "apply", "--no-index", str(PATCH)], cwd=directory, env=env, check=True)


def effective_contract():
    with tempfile.TemporaryDirectory() as temp:
        directory = Path(temp).resolve()
        stage(directory, PROFILE_FILES)
        return json.loads((directory / "native-web-contract.json").read_text(encoding="utf-8"))


def build(output, web_package=None):
    source = json.loads((WEB / "frontend-source.json").read_text(encoding="utf-8"))
    # This location also lets standard Node resolution use the npm ci in WEB.
    with tempfile.TemporaryDirectory(prefix=".firmware-", dir=WEB) as temp:
        workspace = Path(temp)
        directory = workspace / "web"
        stage(directory, source["files"])
        scripts = workspace / "scripts"
        scripts.mkdir()
        shutil.copyfile(PROJECT / "scripts/vite.firmware.mjs", scripts / "vite.firmware.mjs")
        npm = "npm.cmd" if os.name == "nt" else "npm"
        subprocess.run([npm, "test"], cwd=directory, check=True)
        subprocess.run([npm, "run", "build:openwrt", "--", "--config", "../scripts/vite.firmware.mjs",
                        "--outDir", str(output), "--emptyOutDir"], cwd=directory, check=True)
        if web_package:
            subprocess.run([sys.executable, directory / "scripts/package-native-web.py",
                            "--build-commit", source["source_commit"], "--dist", output,
                            "--output", web_package], check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dist", type=Path, required=True)
    parser.add_argument("--web-package", type=Path)
    args = parser.parse_args()
    build(args.dist.resolve(), args.web_package.resolve() if args.web_package else None)

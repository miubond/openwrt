"""Build the device-specific Vue UI in a temporary copy of the pinned source."""

import argparse
import hashlib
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
RECOVERY_PATCH = PROJECT / "config/native-web-recovery.patch"
TEST_PATCH = PROJECT / "config/native-web-tests.patch"
CSS_PATCH = PROJECT / "config/native-web-css.patch"
CUTOFF_PATCH = PROJECT / "config/native-web-cutoff.patch"
RELEASE_PATCHES = (PATCH, RECOVERY_PATCH, CUTOFF_PATCH, CSS_PATCH)


def release_patches():
    mode = os.environ.get("MP716_WEB_PATCH_MODE", "")
    if mode == "skip":
        return ()
    if mode == "cutoff-only":
        return (CUTOFF_PATCH, CSS_PATCH)
    return RELEASE_PATCHES


def stage(directory, files, patches=None, *, partial=False):
    if patches is None:
        patches = release_patches()
    for name in files:
        destination = directory / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(WEB / name, destination)
    # The staging directory may be inside the firmware checkout. Apply paths
    # relative to this copy, regardless of the caller's Git work tree.
    env = {**os.environ, "GIT_CEILING_DIRECTORIES": str(directory.parent)}
    includes = [f"--include={name}" for name in files] if partial else []
    for patch in patches:
        subprocess.run(["git", "apply", "--no-index", *includes, str(patch)], cwd=directory, env=env, check=True)


def profile_digest():
    return hashlib.sha256(b"".join(hashlib.sha256(patch.read_bytes()).digest()
                                   for patch in (*RELEASE_PATCHES, TEST_PATCH))).hexdigest()


def effective_web_version():
    direct = json.loads((WEB / "package.json").read_text(encoding="utf-8"))
    if os.environ.get("MP716_WEB_DIST_SOURCE"):
        return direct["version"]
    with tempfile.TemporaryDirectory() as temp:
        directory = Path(temp).resolve()
        try:
            stage(directory, ("package.json",), (RECOVERY_PATCH,), partial=True)
            return json.loads((directory / "package.json").read_text(encoding="utf-8"))["version"]
        except subprocess.CalledProcessError:
            return direct["version"]


def effective_contract():
    with tempfile.TemporaryDirectory() as temp:
        directory = Path(temp).resolve()
        stage(directory, ("native-web-contract.json",), partial=True)
        return json.loads((directory / "native-web-contract.json").read_text(encoding="utf-8"))


def build(output, web_package=None):
    source = json.loads((WEB / "frontend-source.json").read_text(encoding="utf-8"))
    # This location also lets standard Node resolution use the npm ci in WEB.
    with tempfile.TemporaryDirectory(prefix=".firmware-", dir=WEB) as temp:
        workspace = Path(temp)
        directory = workspace / "web"
        stage(directory, source["files"], (*release_patches(), TEST_PATCH))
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
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--dist", type=Path)
    action.add_argument("--version", action="store_true")
    parser.add_argument("--web-package", type=Path)
    args = parser.parse_args()
    if args.version:
        print(effective_web_version())
    else:
        build(args.dist.resolve(), args.web_package.resolve() if args.web_package else None)

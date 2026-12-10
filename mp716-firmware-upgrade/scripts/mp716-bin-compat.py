#!/usr/bin/env python3
"""Test the signed 1.0.20 BIN on a 1.0.19 MP716 using temporary RAM mounts."""

import argparse
import hashlib
import importlib.util
import io
import ipaddress
import json
from pathlib import Path
import shlex
import subprocess
import sys
import tarfile
import tempfile

PROJECT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(PROJECT))

from packer.image_format import ImageError, inspect_payload
from packer.mp716_fwverify import load_public_key, verify_file

FILES = (
    "usr/sbin/mp716-upgraded",
    "usr/sbin/mp716-sysupgrade",
    "usr/share/mp716/httpd.uc",
    "usr/share/mp716/firmware-job.uc",
)
ABI_FILES = ("etc/openwrt_release", "usr/bin/ucode", "lib/libc.so", "lib/libgcc_s.so.1")
BASELINE = "1.0.19"
CANDIDATE = "1.0.20"


def digest(data):
    return hashlib.sha256(data).hexdigest()


def read_runtime(image, key, extractor, work):
    pinned = work / "signed.bin"
    capacity = 8 * 1024 * 1024
    with image.open("rb") as source:
        blob = source.read(capacity + 1)
    if len(blob) > capacity:
        raise ValueError("Candidate exceeds the 8 MiB Flash size")
    pinned.write_bytes(blob)
    public = load_public_key(key)
    expected_key = work / "upgrade.pub"
    expected_key.write_bytes(public)
    profile = work / "profile"
    original = (PROJECT / "config/production-device.profile").read_text(encoding="ascii")
    profile.write_text(original.replace("installed_custom_firmware=0.0.0", f"installed_custom_firmware={BASELINE}"),
                       encoding="ascii")
    report = verify_file(pinned, expected_key, profile)
    if not (report["ok"] and report["signature_checked"] and report.get("container_format") == "MP716BIN"
            and report["firmware_version"] == CANDIDATE):
        raise ValueError(f"Expected a signed MP716 {CANDIDATE} BIN: {report['error']}")

    info = inspect_payload(blob)
    filesystem = work / "root.squashfs"
    offset = info.squashfs_offset
    filesystem.write_bytes(blob[offset:offset + info.squashfs_bytes_used])

    def cat(name):
        return subprocess.check_output([extractor, "-c", f"/{name}", str(filesystem)])

    if cat("etc/mp716-upgrade/upgrade.pub") != public:
        raise ValueError("Candidate embeds a different upgrade key")
    if cat("etc/mp716-build.version").strip() != CANDIDATE.encode("ascii"):
        raise ValueError("Signed version and embedded version differ")

    files = {name: cat(name) for name in FILES}
    verifier = files[FILES[0]]
    if (not verifier.startswith(b"\x7fELF\x01\x01\x01") or verifier[18:20] != b"\x08\x00"
            or b'"unified_bin"' not in verifier or b"apply_in_place" not in files[FILES[2]]):
        raise ValueError("Candidate lacks the MIPS unified BIN runtime")

    spec = importlib.util.spec_from_file_location("web_release", PROJECT / "scripts/check-web-release.py")
    gate = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(gate)
    web = work / "web"
    web.mkdir()
    prefix = "www/mp716/"
    inventory = subprocess.check_output([extractor, "-d", str(filesystem)], encoding="utf-8")
    for line in inventory.splitlines():
        kind, name, *_ = line.split()
        if not name.startswith(prefix) or (kind == "dir" and name == prefix + "assets"):
            continue
        relative = name[len(prefix):]
        if kind != "file" or (relative not in gate.PUBLIC and not gate.ASSET.fullmatch(relative)):
            raise ValueError(f"Unexpected Web entry in signed candidate: {name}")
        path = web / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(cat(name))
    files.update({f"www/mp716/{name}": (web / name).read_bytes() for name in gate.check_dist(web)})
    if files["www/mp716/index.html"] != cat("www/index.html"):
        raise ValueError("Candidate has different root and MP716 Web entry pages")

    checks = {name: digest(cat(name)) for name in ABI_FILES}
    checks["etc/mp716-upgrade/upgrade.pub"] = digest(public)
    install = io.BytesIO()
    with tarfile.open(fileobj=install, mode="w", format=tarfile.USTAR_FORMAT) as archive:
        for name, data in files.items():
            member = tarfile.TarInfo(name)
            member.size = len(data)
            member.mode = 0o755 if name.startswith("usr/sbin/") else 0o644
            archive.addfile(member, io.BytesIO(data))
    return install.getvalue(), checks, digest(blob), len(files)


def router_action(router, mode, *, archive=b"", checks=None):
    ip = str(ipaddress.IPv4Address(router))
    script = (PROJECT / "scripts/mp716-bin-compat.sh").read_text(encoding="ascii")
    args = [mode, BASELINE]
    if checks is not None:
        args += [str((len(archive) + 1023) // 1024),
                 *(checks[name] for name in (*ABI_FILES, "etc/mp716-upgrade/upgrade.pub"))]
    command = "sh -c " + shlex.quote(script) + " mp716-bin-compat " + shlex.join(args)
    subprocess.run(["ssh", "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=10",
                    f"root@{ip}", command], input=archive, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--image", type=Path, help="officially signed MP716-1.0.20.bin")
    parser.add_argument("--public-key", type=Path, help="existing trusted production public key")
    parser.add_argument("--rdsquashfs", default="rdsquashfs", help="squashfs-tools-ng extractor executable")
    parser.add_argument("--router", help="known SSH host on the MP716 LAN, as an IPv4 address")
    parser.add_argument("--remove", action="store_true", help="unmount the installed RAM compatibility files")
    args = parser.parse_args()
    if args.remove and (not args.router or args.image or args.public_key):
        parser.error("--remove requires only --router")
    if not args.remove and (not args.image or not args.public_key):
        parser.error("--image and --public-key are required")
    try:
        if args.remove:
            router_action(args.router, "remove")
            return
        with tempfile.TemporaryDirectory(prefix="mp716-bin-compat-") as temp:
            archive, checks, sha256, count = read_runtime(args.image, args.public_key, args.rdsquashfs, Path(temp))
        if args.router:
            router_action(args.router, "install", archive=archive, checks=checks)
        print(json.dumps({"image_sha256": sha256, "runtime_files": count, "ram_installed": bool(args.router)}))
    except (OSError, ValueError, ImageError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"{exc}\n")


if __name__ == "__main__":
    main()

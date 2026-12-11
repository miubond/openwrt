#!/usr/bin/env python3
"""Check that the native bundle in SquashFS is exactly the release input."""

import argparse
import hashlib
import json
import subprocess
import sys
import tempfile
from pathlib import Path

PROJECT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(PROJECT))

from packer.image_format import inspect_payload
from packer.size_budget import (
    ERASE_BLOCK_BYTES, FIRMWARE_PARTITION_BYTES, ROOTFS_DATA_BUDGET_BYTES, check_sysupgrade_image,
)
from scripts.firmware_web_profile import profile_digest


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def supports_unified_upgrade(root):
    verifier = root / "usr/sbin/mp716-upgraded"
    httpd = root / "usr/share/mp716/httpd.uc"
    apply = root / "usr/share/mp716/firmware-apply.uc"
    return (
        all(path.is_file() for path in (verifier, httpd, apply))
        and b'"unified_bin"' in verifier.read_bytes()
        and b"from '/usr/share/mp716/firmware-apply.uc'" in httpd.read_bytes()
        and b"apply_firmware_job(job_id" in httpd.read_bytes()
        and b"rev.report.unified_bin === true ? 'apply_in_place'" in apply.read_bytes()
    )


def verify(image, unsquashfs, web_report, staged_root):
    web_profile_hash = profile_digest()
    if web_report.get("firmware_web_profile_sha256") != web_profile_hash:
        raise ValueError("Vue build report does not match the firmware Web profile")
    budget = check_sysupgrade_image(image)
    if not budget.ok:
        raise ValueError(budget.reason)
    # rootfs_data starts at the next erase boundary from the end of SquashFS.
    aligned = (budget.flash_image_bytes + ERASE_BLOCK_BYTES - 1) // ERASE_BLOCK_BYTES * ERASE_BLOCK_BYTES
    free = FIRMWARE_PARTITION_BYTES - aligned
    if free < ROOTFS_DATA_BUDGET_BYTES:
        raise ValueError(f"Image leaves only {free} bytes for rootfs_data")
    info = inspect_payload(image.read_bytes())
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp) / "image"
        paths = {file.relative_to(staged_root).as_posix()
                 for file in staged_root.rglob("*") if file.is_file()}
        verifier = "usr/sbin/mp716-upgraded"
        subprocess.run(
            [str(unsquashfs), "-no-progress", "-d", str(root), "-offset",
             str(info.squashfs_offset), str(image), "www", "usr/share/mp716",
             *sorted((paths | {verifier}) - {"www", "usr/share/mp716"})],
            check=True, stdout=subprocess.DEVNULL,
        )
        web = root / "www/mp716"
        observed = {file.relative_to(web).as_posix(): digest(file)
                    for file in web.rglob("*") if file.is_file() and not file.is_symlink()}
        if observed != web_report["files"] or any(file.is_symlink() for file in web.rglob("*")):
            raise ValueError("SquashFS Web file set or contents do not match the pinned Vue build")
        if digest(root / "www/index.html") != observed["index.html"]:
            raise ValueError("Management IP root does not serve the native Vue index")
        for item in (root / "www", root / "usr/share/mp716"):
            for file in item.rglob("*"):
                if file.suffix in {".map", ".bak", ".old"} or file.name in {"experiment", "mock", "__tests__"}:
                    raise ValueError(f"Unexpected debug, mock or backup file: {file.relative_to(root)}")
        # Compare the delivered API, CGI and policy byte for byte with staging.
        for name in sorted(paths):
            result = root / name
            if result.is_symlink() or digest(result) != digest(staged_root / name):
                raise ValueError(f"Overlay mismatch in SquashFS: {name}")
        return {
            "image_sha256": digest(image),
            "firmware_source_commit": subprocess.check_output(
                ["git", "-C", str(PROJECT), "rev-parse", "HEAD"], text=True,
            ).strip(),
            "kernel": info.uimage_name,
            "squashfs_offset": info.squashfs_offset,
            "flash_span_bytes": budget.flash_image_bytes,
            "overlay_bytes": free,
            "api_contract": web_report["api_contract"],
            "firmware_web_profile_sha256": web_profile_hash,
            "unified_bin_supported": supports_unified_upgrade(root),
            "native_overlay_files": len(paths),
            "web_files": len(observed),
        }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image", type=Path)
    parser.add_argument("unsquashfs", type=Path)
    parser.add_argument("--web-report", required=True, type=Path)
    parser.add_argument("--staged-root", required=True, type=Path)
    parser.add_argument("--report", required=True, type=Path)
    args = parser.parse_args()
    try:
        report = verify(args.image, args.unsquashfs,
                        json.loads(args.web_report.read_text(encoding="utf-8")), args.staged_root)
        args.report.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
        print(json.dumps(report))
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"{exc}\n")


if __name__ == "__main__":
    main()

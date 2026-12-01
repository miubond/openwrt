#!/usr/bin/env python3
"""Stage an offline-only MP716 stock 014 first-install candidate."""

import argparse
import hashlib
import json
import re
import struct
import sys
import tempfile
import zlib
from pathlib import Path

PROJECT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(PROJECT))

from packer.image_format import FWTOOL_TRAILER, ImageError, inspect_payload, split_sysupgrade_metadata
from packer.size_budget import (
    ERASE_BLOCK_BYTES, FIRMWARE_PARTITION_BYTES, PRODUCTION_MAX_BYTES, ROOTFS_DATA_BUDGET_BYTES,
)

STOCK_MODEL = b"ZC-AP"
UIMAGE_HEADER_BYTES = 64


def factory_image(native, inspection, commit):
    source_sha256 = hashlib.sha256(native).hexdigest()
    if (not isinstance(inspection, dict) or inspection.get("image_sha256") != source_sha256 or
            inspection.get("firmware_source_commit") != commit):
        raise ValueError("Native image does not match the joint inspection and build commit")
    if len(native) > FIRMWARE_PARTITION_BYTES:
        raise ValueError("Native image exceeds the MP716 firmware partition")

    body, record, metadata = split_sysupgrade_metadata(native)
    version = metadata.get("version", {})
    openwrt_version = (PROJECT / "config/openwrt.version").read_text(encoding="ascii").strip()
    if (metadata.get("supported_devices") != ["yunxm,mp716"] or not isinstance(version, dict) or
            version.get("target") != "ramips/mt76x8" or version.get("version") != openwrt_version):
        raise ValueError("Expected a native MP716 sysupgrade image for the pinned OpenWrt target")
    info = inspect_payload(body)
    span = info.squashfs_offset + info.squashfs_bytes_used
    aligned = (span + ERASE_BLOCK_BYTES - 1) // ERASE_BLOCK_BYTES * ERASE_BLOCK_BYTES
    overlay = FIRMWARE_PARTITION_BYTES - aligned
    if (span > PRODUCTION_MAX_BYTES or overlay < ROOTFS_DATA_BUDGET_BYTES or
            overlay != inspection.get("overlay_bytes") or span != inspection.get("flash_span_bytes")):
        raise ValueError("MP716 Flash span or Overlay does not match the production size gate")
    # The stock updater may write the whole upload, including padding and metadata.
    # Count every erase block that the candidate could touch under that assumption.
    full_write_erase_span = (len(native) + ERASE_BLOCK_BYTES - 1) // ERASE_BLOCK_BYTES * ERASE_BLOCK_BYTES
    unwritten_tail = FIRMWARE_PARTITION_BYTES - full_write_erase_span
    if unwritten_tail < ROOTFS_DATA_BUDGET_BYTES:
        raise ValueError("Complete stock image leaves less than the required 1 MiB after erase-block alignment")
    if struct.unpack_from(">II", body, 16) != (0x80000000, 0x80000000):
        raise ValueError("Unexpected MP716 uImage load or entry address")

    # The stock web updater uses the board's factory model as the uImage name.
    # Retain the native kernel, SquashFS, padding, and OpenWrt metadata record.
    header = bytearray(body[:UIMAGE_HEADER_BYTES])
    header[32:64] = STOCK_MODEL.ljust(32, b"\0")
    struct.pack_into(">I", header, 4, 0)
    struct.pack_into(">I", header, 4, zlib.crc32(header))
    image = bytes(header) + body[UIMAGE_HEADER_BYTES:] + record
    _, _, kind, reserved, size = FWTOOL_TRAILER.unpack_from(native, len(native) - FWTOOL_TRAILER.size)
    image += FWTOOL_TRAILER.pack(b"FWx0", zlib.crc32(image) ^ 0xFFFFFFFF, kind, reserved, size)

    rebuilt_body, _, _ = split_sysupgrade_metadata(image)
    result = inspect_payload(rebuilt_body)
    if result.uimage_name != STOCK_MODEL.decode("ascii"):
        raise ValueError("Staged uImage model does not match stock 014")
    return image, {
        "product": "MP716",
        "board": "yunxm,mp716",
        "stock_firmware": "014",
        "openwrt_version": openwrt_version,
        "firmware_source_commit": commit,
        "source_sysupgrade_sha256": source_sha256,
        "source_uimage_name": info.uimage_name,
        "uimage_name": result.uimage_name,
        "flash_span_bytes": span,
        "overlay_bytes": overlay,
        "full_write_erase_span_bytes": full_write_erase_span,
        "unwritten_tail_after_full_image_bytes": unwritten_tail,
        "offline_validation": "PASS",
        "hardware_acceptance": "UNVERIFIED",
        "vendor_web_upload_tested": False,
        "appended_signature_tested": False,
        "production_flash_allowed": False,
    }


def stage_candidate(output, image, report):
    name = report["image"]
    report_name = "factory-install-report.json"
    files = {
        name: image,
        report_name: (json.dumps(report, indent=2) + "\n").encode("utf-8"),
        "SHA256SUMS": f"{report['sha256']}  {name}\n".encode("ascii"),
    }

    def verify_existing():
        if output.is_symlink() or not output.is_dir() or {path.name for path in output.iterdir()} != files.keys():
            raise ValueError(f"Output exists with different files: {output}")
        for name, expected in files.items():
            path = output / name
            if path.is_symlink() or not path.is_file():
                raise ValueError(f"Output contains an unexpected file: {path}")
            observed = path.read_bytes()
            if name == report_name:
                observed = observed.replace(b"\r\n", b"\n")
            if observed != expected:
                raise ValueError(f"Output conflicts with the requested candidate: {path}")

    if output.exists() or output.is_symlink():
        verify_existing()
        return

    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as temp:
        staging = Path(temp) / "artifact"
        staging.mkdir()
        for name, data in files.items():
            (staging / name).write_bytes(data)
        try:
            staging.rename(output)
        except OSError:
            if not output.exists() and not output.is_symlink():
                raise
            # A parallel build may have published this candidate first.
            verify_existing()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sysupgrade", type=Path)
    parser.add_argument("--inspection", required=True, type=Path)
    parser.add_argument("--build-commit", required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    try:
        if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", args.version):
            raise ValueError("Invalid firmware version")
        if not re.fullmatch(r"[0-9a-f]{40}", args.build_commit):
            raise ValueError("Invalid build commit")
        inspection = json.loads(args.inspection.read_text(encoding="utf-8"))
        image, report = factory_image(args.sysupgrade.read_bytes(), inspection, args.build_commit)
        name = f"MP716-{args.version}-factory-install-014-UNVERIFIED.bin"
        digest = hashlib.sha256(image).hexdigest()
        report.update(firmware_version=args.version, image=name, bytes=len(image), sha256=digest)
        stage_candidate(args.output, image, report)
        print(json.dumps(report))
    except (OSError, ValueError, ImageError) as exc:
        parser.exit(1, f"{exc}\n")


if __name__ == "__main__":
    main()

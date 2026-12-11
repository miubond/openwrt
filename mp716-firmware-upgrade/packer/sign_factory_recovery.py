#!/usr/bin/env python3
"""Sign vendor stock 014 payload as MP716 factory-recovery container (offline)."""

from __future__ import annotations

import argparse
import hashlib
import json
import sys
import zlib
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from packer.audit_vendor_image import REFERENCE_SHA256
from packer.image_format import FWTOOL_TRAILER, ImageError, inspect_payload
from packer.manifest import canonicalize, validate_factory_recovery_fields
from packer.mp716_fwpack import build_container, build_manifest, load_seed, public_from_seed
from packer.size_budget import ERASE_BLOCK_BYTES, PRODUCTION_MAX_BYTES


def factory_recovery_payload(stock: bytes) -> bytes:
    if hashlib.sha256(stock).hexdigest() != REFERENCE_SHA256:
        raise ValueError("stock BIN does not match the measured 014 SHA-256")
    info = inspect_payload(stock)
    if info.uimage_name != "ZC-AP":
        raise ValueError(f"expected ZC-AP uImage name, got {info.uimage_name}")
    metadata = {
        "metadata_version": "1.1",
        "compat_version": "1.0",
        "supported_devices": ["yunxm,mp716"],
        "version": {"board": "yunxm_mp716", "target": "ramips/mt76x8", "version": "WEB014"},
    }
    record = bytes(8) + json.dumps(metadata, sort_keys=True, separators=(",", ":")).encode("ascii")
    data = stock + record
    trailer = FWTOOL_TRAILER.pack(
        b"FWx0", zlib.crc32(data) ^ 0xFFFFFFFF, 1, bytes(3), len(record) + FWTOOL_TRAILER.size
    )
    stock_span = (len(stock) + ERASE_BLOCK_BYTES - 1) // ERASE_BLOCK_BYTES * ERASE_BLOCK_BYTES
    if len(data) + len(trailer) > min(stock_span, PRODUCTION_MAX_BYTES):
        raise ValueError("signed recovery payload exceeds the measured 014 erase span")
    return data + trailer


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Build signed MP716 factory-recovery package for stock 014.")
    parser.add_argument("--stock-bin", type=Path, required=True, help="HUAYI_ZC-AP ... 014.bin")
    parser.add_argument("--private-key", type=Path, required=True)
    parser.add_argument("--hardware-revision", required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--upgrade-engine", default="1.0.0")
    parser.add_argument("--web-ui", default="0.14.0")
    args = parser.parse_args(argv)

    try:
        payload = factory_recovery_payload(args.stock_bin.read_bytes())
    except (ImageError, OSError, ValueError) as exc:
        parser.exit(2, f"{exc}\n")

    seed = load_seed(args.private_key)
    public = public_from_seed(seed)
    build_time = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    fields = build_manifest(
        payload=payload,
        hardware_revision=args.hardware_revision,
        firmware_version="0.14.0",
        base_firmware="014",
        web_ui=args.web_ui,
        upgrade_engine=args.upgrade_engine,
        build_time=build_time,
        allow_downgrade=True,
        public_key=public,
        image_type="factory-recovery",
        custom_firmware="0.14.0",
    )
    validate_factory_recovery_fields(fields)
    canonicalize(fields)
    blob = build_container(payload, fields, seed, enforce_structure=True)
    args.out.write_bytes(blob)
    print(f"wrote {args.out} ({len(blob)} bytes) stock_sha={REFERENCE_SHA256[:12]}...")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

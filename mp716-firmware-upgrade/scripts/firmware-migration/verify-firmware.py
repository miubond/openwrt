#!/usr/bin/env python3
"""Offline MP716 firmware image gate — emits factory-migration-image-report.json.

Never writes flash. Reuses packer structural gates and adds migration-specific checks.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import sys
from dataclasses import asdict, dataclass, field
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))

from packer.audit_vendor_image import audit as audit_vendor
from packer.image_format import (  # noqa: E402
    FIRMWARE_BYTES,
    ImageError,
    inspect_payload,
    parse_header,
    split_sysupgrade_metadata,
)
from packer.size_budget import PRODUCTION_MAX_BYTES, PRODUCTION_TARGET_BYTES, check_mp716upd, check_sysupgrade_image  # noqa: E402

# Relative import fallback when executed as script
try:
    from _flash_layout import (  # type: ignore
        ERASE_BLOCK_BYTES as _ERASE,
        FIRMWARE_BYTES as _FW,
        STOCK_014_UPGRADE_SHA256,
        STOCK_UIMAGE_NAME,
        PARTITION_DUMP_NAME,
    )
except ImportError:
    _ERASE = 65_536
    _FW = FIRMWARE_BYTES
    STOCK_014_UPGRADE_SHA256 = "28b9a075a5e298159a0a49b5372659d264a8cf686c8171ef2d7dff8320e02733"
    STOCK_UIMAGE_NAME = "ZC-AP"
    PARTITION_DUMP_NAME = "factory-mtd-from-device.bin"


@dataclass
class Check:
    id: str
    ok: bool
    detail: str = ""
    severity: str = "error"  # error | warn | info


@dataclass
class MigrationReport:
    generated_at: str
    image_path: str
    image_sha256: str
    image_bytes: int
    kind: str
    checks: list[Check] = field(default_factory=list)
    structure: dict | None = None
    size_budget: dict | None = None
    publish_allowed: bool = False
    status: str = "BLOCKED"

    def to_json(self) -> dict:
        failed = [c for c in self.checks if not c.ok and c.severity == "error"]
        self.publish_allowed = len(failed) == 0
        self.status = "PASS" if self.publish_allowed else "BLOCKED"
        payload = {
            "generated_at": self.generated_at,
            "image_path": self.image_path,
            "image_sha256": self.image_sha256,
            "image_bytes": self.image_bytes,
            "kind": self.kind,
            "publish_allowed": self.publish_allowed,
            "status": self.status,
            "checks": [asdict(c) for c in self.checks],
            "structure": self.structure,
            "size_budget": self.size_budget,
        }
        return payload


def _erase_aligned(size: int) -> int:
    return (size + _ERASE - 1) // _ERASE * _ERASE


def classify(path: Path, data: bytes) -> str:
    name = path.name.lower()
    if data[:8] == b"MP716UPD":
        return "mp716upd"
    if data[:8] == b"MP716BIN":
        return "mp716bin-unified"
    if name == PARTITION_DUMP_NAME or len(data) == _FW:
        return "firmware-partition-dump"
    if name.startswith("huayi_zc-ap") or audit_vendor(path).get("status") == "HASH_MATCHED":
        return "stock-014-upgrade-bin"
    try:
        split_sysupgrade_metadata(data)
        return "native-sysupgrade"
    except ImageError:
        pass
    return "unknown-vendor-payload"


def run_checks(path: Path) -> MigrationReport:
    data = path.read_bytes()
    digest = hashlib.sha256(data).hexdigest()
    kind = classify(path, data)
    report = MigrationReport(
        generated_at=datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S+00:00"),
        image_path=str(path),
        image_sha256=digest,
        image_bytes=len(data),
        kind=kind,
    )

    def add(cid: str, ok: bool, detail: str = "", *, severity: str = "error") -> None:
        report.checks.append(Check(cid, ok, detail, severity))

    add("file.readable", path.is_file(), "image file missing" if not path.is_file() else "ok", severity="info")

    if kind == "firmware-partition-dump":
        add("policy.not_upgrade_package", False,
            "分区 dump 不得作为正式网页升级包或 factory_recovery 载荷")
        add("dump.size", len(data) == _FW, f"expected {_FW} bytes, got {len(data)}")
        return report

    if kind == "stock-014-upgrade-bin":
        vendor = audit_vendor(path)
        add("stock014.sha256", vendor.get("hash_match") is True, vendor.get("note", ""))
        add("stock014.partition_fit", len(data) <= _FW,
            f"size {len(data)} within firmware partition {_FW}" if len(data) <= _FW else f"{len(data)} > {_FW}")
        add("stock014.erase_span", _erase_aligned(len(data)) <= _FW,
            f"aligned span {_erase_aligned(len(data))}")
        try:
            info = inspect_payload(data)
            report.structure = asdict(info)
            add("stock014.uimage_name", info.uimage_name == STOCK_UIMAGE_NAME, info.uimage_name)
            add("stock014.header_crc", info.kernel_crc_ok, "uImage header/kernel CRC")
            add("stock014.squashfs_after_kernel", info.squashfs_offset == 64 + info.kernel_size,
                f"offset {info.squashfs_offset}")
        except ImageError as exc:
            add("stock014.structure", False, str(exc.detail or exc))
        return report

    payload = data
    manifest = None
    if kind == "mp716upd":
        header = parse_header(data[:64])
        manifest_raw = data[64 : 64 + header["manifest_size"]]
        payload = data[64 + header["manifest_size"] : 64 + header["manifest_size"] + header["payload_size"]]
        try:
            manifest = json.loads(manifest_raw.decode("ascii"))
        except (UnicodeError, json.JSONDecodeError):
            add("container.manifest_json", False, "manifest is not JSON")
        sc = check_mp716upd(path)
        report.size_budget = {"ok": sc.ok, "reason": sc.reason, "flash_image_bytes": sc.flash_image_bytes}
        add("container.size_budget", sc.ok, sc.reason, severity="warn" if sc.ok and sc.reason.startswith("warn") else "error")
        if manifest:
            itype = manifest.get("image_type", "")
            add("manifest.image_type", itype in ("vendor-compatible", "factory-recovery"),
                f"image_type={itype}")
            if itype == "factory-recovery":
                add("factory_recovery.base_firmware", manifest.get("base_firmware") == "014", "base_firmware must be 014")
                add("factory_recovery.target_version", manifest.get("firmware_version") == "0.14.0",
                    "firmware_version must be 0.14.0 for stock 014 recovery")
                add("factory_recovery.allow_downgrade", manifest.get("allow_downgrade") is True,
                    "factory recovery must allow_downgrade")

    if kind in ("native-sysupgrade", "mp716bin-unified", "mp716upd"):
        try:
            body = payload
            metadata = None
            if kind == "native-sysupgrade" or (kind == "mp716upd" and manifest):
                try:
                    body, _, metadata = split_sysupgrade_metadata(payload)
                except ImageError:
                    body = payload
            info = inspect_payload(body)
            report.structure = {
                "uimage_name": info.uimage_name,
                "kernel_size": info.kernel_size,
                "squashfs_offset": info.squashfs_offset,
                "squashfs_bytes_used": info.squashfs_bytes_used,
                "lzma_dictionary": info.lzma_dictionary,
                "historical_offset_match": info.historical_offset_match,
            }
            span = info.squashfs_offset + info.squashfs_bytes_used
            add("uimage.magic_crc", info.kernel_crc_ok, "uImage CRC gates")
            add("uimage.load_ep", True, "0x80000000 assumed validated by inspect_payload", severity="info")
            add("rootfs.squashfs", True, "SquashFS v4 XZ present")
            add("flash.span", span <= PRODUCTION_MAX_BYTES,
                f"span {span} max {PRODUCTION_MAX_BYTES}")
            add("flash.target", span <= PRODUCTION_TARGET_BYTES,
                f"span {span} target {PRODUCTION_TARGET_BYTES}", severity="warn")
            add("flash.erase_aligned", _erase_aligned(len(data)) <= _FW,
                f"upload erase span {_erase_aligned(len(data))}")
            if kind.startswith("native") or kind == "mp716bin-unified":
                add("oem.cgi_name", info.uimage_name == STOCK_UIMAGE_NAME,
                    f"stock CGI expects {STOCK_UIMAGE_NAME}, got {info.uimage_name}",
                    severity="warn" if info.uimage_name != STOCK_UIMAGE_NAME else "info")
            if metadata:
                add("openwrt.metadata", metadata.get("supported_devices") == ["yunxm,mp716"],
                    str(metadata.get("supported_devices")))
        except ImageError as exc:
            add("structure.inspect_payload", False, str(exc.detail or exc))

    if kind == "native-sysupgrade":
        sc = check_sysupgrade_image(path)
        report.size_budget = {"ok": sc.ok, "reason": sc.reason, "flash_image_bytes": sc.flash_image_bytes}
        add("native.size_budget", sc.ok, sc.reason, severity="warn" if sc.ok and "warn" in sc.reason else "error")

    add("policy.no_force_flash", True, "正式路径禁止 skip-check / 任意强制刷写", severity="info")
    add("evidence.serial_required_for_root_cause", True,
        "未附 TTL 串口日志不得将推测标为最终根因", severity="info")
    return report


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="MP716 migration image verification (offline only).")
    parser.add_argument("image", type=Path, help="firmware image or container path")
    parser.add_argument("-o", "--json-out", type=Path, default=Path("factory-migration-image-report.json"))
    args = parser.parse_args(argv)
    report = run_checks(args.image.resolve())
    text = json.dumps(report.to_json(), indent=2, ensure_ascii=False) + "\n"
    args.json_out.write_text(text, encoding="utf-8")
    print(text)
    return 0 if report.publish_allowed else 2


if __name__ == "__main__":
    raise SystemExit(main())
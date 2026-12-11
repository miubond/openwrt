#!/usr/bin/env python3
"""Inspect the APK manifest in the delivered MP716 rootfs."""

import argparse
import hashlib
import json
import lzma
from pathlib import Path
import re
import stat
import struct
import subprocess
import sys
import zlib

PROJECT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(PROJECT))
from packer.image_format import ImageError, inspect_payload


def cpio_entries(data):
    entries = {}
    cursor = 0
    while cursor + 110 <= len(data):
        header = data[cursor:cursor + 110]
        if header[:6] not in (b"070701", b"070702"):
            raise ValueError("Invalid newc initramfs header")
        mode = int(header[14:22], 16)
        size = int(header[54:62], 16)
        name_size = int(header[94:102], 16)
        name_end = cursor + 110 + name_size
        if not name_size or name_end > len(data) or data[name_end - 1] != 0:
            raise ValueError("Invalid initramfs entry name")
        name = data[cursor + 110:name_end - 1].decode().removeprefix("./")
        if name == "TRAILER!!!":
            return entries
        start = (name_end + 3) & ~3
        if start + size > len(data) or name in entries:
            raise ValueError(f"Invalid initramfs entry: {name}")
        entries[name] = (mode, data[start:start + size])
        cursor = (start + size + 3) & ~3
    raise ValueError("Missing initramfs CPIO trailer")


def unpack_lzma(data, limit):
    decoder = lzma.LZMADecompressor(format=lzma.FORMAT_ALONE, memlimit=64 * 1024 * 1024)
    result = decoder.decompress(data, max_length=limit + 1)
    if len(result) > limit or not decoder.eof:
        raise ValueError("Invalid or oversized compressed RAM image")
    return result


def inspect_ram(image, cpio, embedded, web_report, firmware_version):
    header = bytearray(image[:64])
    if len(header) != 64:
        raise ValueError("RAM image has no complete uImage header")
    magic, header_crc, _, kernel_size, load, entry, kernel_crc = struct.unpack_from(">7I", header)
    header[4:8] = bytes(4)
    kernel = image[64:]
    if (magic != 0x27051956 or header[28:32] != bytes((5, 5, 2, 3))
            or load != 0x80000000 or entry != 0x80000000
            or kernel_size != len(kernel) or len(image) > 8 * 1024 * 1024
            or zlib.crc32(header) != header_crc or zlib.crc32(kernel) != kernel_crc):
        raise ValueError("RAM uImage header, size, boot addresses or CRC32 are invalid")
    if embedded not in unpack_lzma(kernel, 32 * 1024 * 1024):
        raise ValueError("Validated initramfs is absent from the final RAM image")
    if unpack_lzma(embedded, 24 * 1024 * 1024) != cpio:
        raise ValueError("Embedded initramfs differs from the inspected CPIO")
    files = cpio_entries(cpio)
    assets = {}
    for name, (mode, contents) in files.items():
        if name.startswith("www/mp716/") and not stat.S_ISDIR(mode):
            if not stat.S_ISREG(mode):
                raise ValueError(f"Unexpected non-regular file in RAM Web assets: {name}")
            assets[name.removeprefix("www/mp716/")] = hashlib.sha256(contents).hexdigest()
    if assets != web_report["files"] or files["www/index.html"][1] != files["www/mp716/index.html"][1]:
        raise ValueError("RAM image contains a different Vue bundle")
    if files["etc/mp716-build.version"][1].decode().strip() != firmware_version:
        raise ValueError("RAM image version differs from the build version")
    return files["lib/apk/db/installed"][1], {
        "uimage_header_crc32": "passed", "kernel_crc32": "passed",
        "embedded_cpio_sha256": hashlib.sha256(cpio).hexdigest(), "asset_count": len(assets),
    }


def package_versions(database):
    observed = {}
    for record in database.decode().split("\n\n"):
        metadata = dict(line.split(":", 1) for line in record.splitlines()
                        if line.startswith(("P:", "V:")))
        if "P" not in metadata:
            continue
        name = metadata["P"]
        if name in observed or not metadata.get("V"):
            raise ValueError(f"Invalid installed package record: {name}")
        if re.search(r"^(?:docker|dockerd|containerd|podman|runc|python(?:[0-9]+)?|libpython|"
                     r"go|golang|gcc|g\+\+|binutils|clang|llvm|make)(?:[.0-9-]|$)", name):
            raise ValueError(f"Unexpected development or container package: {name}")
        observed[name] = metadata["V"]
    if not {"kernel", "base-files", "mp716-sysupgrade", "uhttpd", "rpcd", "dropbear"} <= observed.keys():
        raise ValueError("Required packages are missing from the actual rootfs")
    return observed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image", type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--unsquashfs", type=Path)
    parser.add_argument("--cpio", type=Path)
    parser.add_argument("--embedded", type=Path)
    parser.add_argument("--web-report", type=Path)
    args = parser.parse_args()
    try:
        image = args.image.read_bytes()
        version = (PROJECT / "config/firmware.version").read_text().strip()
        delivery_name = args.image.name
        if args.unsquashfs:
            info = inspect_payload(image)
            if not info.kernel_crc_ok:
                raise ValueError("LAN image kernel CRC32 mismatch")
            def read_entry(name):
                return subprocess.check_output([str(args.unsquashfs.resolve()), "-offset",
                                                str(info.squashfs_offset), "-cat", str(args.image), name])
            if read_entry("etc/mp716-build.version").decode().strip() != version:
                raise ValueError("LAN image version differs from the build version")
            database = read_entry("lib/apk/db/installed")
            layout = {"kernel_crc32": "passed", "squashfs_offset": info.squashfs_offset}
        else:
            database, layout = inspect_ram(image, args.cpio.read_bytes(), args.embedded.read_bytes(),
                                          json.loads(args.web_report.read_text()), version)
            # OpenWrt names the kernel before the assembly script copies it
            # under the RAM Web delivery name. The verifier also binds bytes.
            if delivery_name.endswith("-initramfs-kernel.bin"):
                delivery_name = delivery_name.removesuffix("-kernel.bin") + "-ram-web-kernel.bin"
        report = {"image": delivery_name, "source_image": args.image.name,
                  "image_sha256": hashlib.sha256(image).hexdigest(),
                  "bytes": len(image), "firmware_version": version, "layout": layout,
                  "packages": package_versions(database)}
        args.output.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    except (OSError, ValueError, KeyError, ImageError, lzma.LZMAError, subprocess.CalledProcessError) as exc:
        parser.exit(1, f"Rootfs inspection failed: {exc}\n")


if __name__ == "__main__":
    main()

"""MP716BIN authentication stored in the final OpenWrt fwtool info record."""

from __future__ import annotations

import hashlib
import json
import re
import zlib

from packer.image_format import (
    FWTOOL_TRAILER, HEADER_BYTES, SIGNATURE_BYTES, ImageError,
    code, parse_header, split_sysupgrade_metadata,
)
from packer.size_budget import ERASE_BLOCK_BYTES, PRODUCTION_MAX_BYTES

MAGIC = b"MP716BIN"
AUTH_FIELD = "mp716_auth"
AUTH_MARKER = b',"mp716_auth":"'
AUTH_END = b'"}'
RECORD_LIMIT = 30 * 1024 + 8 + FWTOOL_TRAILER.size  # OpenWrt metadata limit plus framing.
INFO_HEADER = bytes(8)
STOCK_NAME = b"ZC-AP".ljust(32, b"\0")


def _canonical_metadata(metadata: dict) -> bytes:
    try:
        return json.dumps(metadata, ensure_ascii=True, sort_keys=True, separators=(",", ":"),
                          allow_nan=False).encode("ascii")
    except (ValueError, RecursionError) as exc:
        raise ImageError(code("format"), "format", "invalid OpenWrt metadata value") from exc


def _check_native(body: bytes, metadata: dict) -> None:
    version = metadata.get("version")
    if (metadata.get("supported_devices") != ["yunxm,mp716"]
            or not isinstance(version, dict) or version.get("target") != "ramips/mt76x8"):
        raise ImageError(code("product"), "product", "sysupgrade metadata does not target MP716")
    if body[32:64] != STOCK_NAME:
        raise ImageError(code("uimage"), "uimage", "MP716BIN requires the ZC-AP uImage name")


def prepare_prefix(candidate: bytes) -> tuple[bytes, int]:
    """Return the signed prefix and firmware body length from a checked candidate."""
    if len(candidate) > PRODUCTION_MAX_BYTES:
        raise ImageError(code("size"), "size", "factory candidate exceeds the production image size")
    body, _, metadata = split_sysupgrade_metadata(candidate, record_limit=RECORD_LIMIT)
    _check_native(body, metadata)
    if AUTH_FIELD in metadata:
        raise ImageError(code("format"), "format", "factory candidate already contains MP716 authentication")
    return body + INFO_HEADER + _canonical_metadata(metadata)[:-1], len(body)


def _erase_span(size: int) -> int:
    return (size + ERASE_BLOCK_BYTES - 1) // ERASE_BLOCK_BYTES * ERASE_BLOCK_BYTES


def assemble_image(prefix: bytes, body_size: int, candidate_size: int, envelope: bytes) -> bytes:
    """Append authentication without growing the original flash erase span."""
    info = prefix + AUTH_MARKER + envelope.hex().encode("ascii") + AUTH_END
    record_size = len(info) - body_size + FWTOOL_TRAILER.size
    total = len(info) + FWTOOL_TRAILER.size
    if (record_size > RECORD_LIMIT or total > PRODUCTION_MAX_BYTES
            or _erase_span(total) > _erase_span(candidate_size)):
        raise ImageError(code("size"), "size", "MP716BIN exceeds the factory erase span or metadata limit")
    return info + FWTOOL_TRAILER.pack(b"FWx0", zlib.crc32(info) ^ 0xFFFFFFFF, 1, bytes(3), record_size)


def parse_image(blob: bytes) -> tuple[bytes, bytes, dict, bytes, bytes, bytes]:
    """Read `(body, header, header_info, manifest, signature, digest)` for verification."""
    if len(blob) > PRODUCTION_MAX_BYTES:
        raise ImageError(code("size"), "size", "MP716BIN exceeds the production image size")
    body, record, metadata = split_sysupgrade_metadata(blob, record_limit=RECORD_LIMIT)
    _check_native(body, metadata)
    metadata_prefix, marker, suffix = record[len(INFO_HEADER):].rpartition(AUTH_MARKER)
    if not marker or not suffix.endswith(AUTH_END):
        raise ImageError(code("format"), "format", "MP716BIN authentication field is missing or misplaced")
    encoded = suffix[:-len(AUTH_END)]
    if (len(encoded) % 2 or not re.fullmatch(rb"[0-9a-f]+", encoded)
            or metadata.pop(AUTH_FIELD, None) != encoded.decode("ascii")):
        raise ImageError(code("format"), "format", "MP716BIN authentication must use lowercase hex")
    if metadata_prefix + b"}" != _canonical_metadata(metadata):
        raise ImageError(code("not_canonical"), "not_canonical", "MP716BIN metadata is not canonical")

    envelope = bytes.fromhex(encoded.decode("ascii"))
    header = envelope[:HEADER_BYTES]
    header_info = parse_header(header, magic=MAGIC)
    manifest_end = HEADER_BYTES + header_info["manifest_size"]
    if len(envelope) != manifest_end + SIGNATURE_BYTES:
        raise ImageError(code("format"), "format", "MP716BIN authentication lengths do not match")
    prefix_end = len(body) + len(INFO_HEADER) + len(metadata_prefix)
    if header_info["payload_size"] != prefix_end:
        raise ImageError(code("format"), "format", "MP716BIN signed prefix length does not match")
    digest = hashlib.sha256(memoryview(blob)[:prefix_end]).digest()
    return body, header, header_info, envelope[HEADER_BYTES:manifest_end], envelope[manifest_end:], digest

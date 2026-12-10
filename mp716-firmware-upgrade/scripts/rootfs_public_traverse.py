"""Fail images whose public directories are not traversable by non-root service users."""

from __future__ import annotations

import re
from pathlib import Path

# hostapd (network), dnsmasq, uhttpd and similar must traverse these without root.
PUBLIC_TRAVERSE_DIRS = (
    "",
    "bin",
    "etc",
    "etc/config",
    "lib",
    "sbin",
    "usr",
    "var",
    "www",
    "www/cgi-bin",
    "www/mp716",
)

MODE_LINE = re.compile(
    r"^(?P<mode>[dl-][rwx-]{9})\s+(?P<name>\S+)\s*$"
)


def other_may_traverse(mode: str) -> bool:
    if not mode.startswith("d") or len(mode) != 10:
        return False
    return mode[9] == "x"


def assert_extracted_tree(root: Path) -> None:
    errors: list[str] = []
    for relative in PUBLIC_TRAVERSE_DIRS:
        path = root if relative == "" else root / relative
        if not path.exists():
            errors.append(f"missing public path: {relative or '/'}")
            continue
        if not path.is_dir():
            errors.append(f"not a directory: {relative or '/'}")
            continue
        mode = path.stat().st_mode & 0o777
        if not (mode & 0o001):
            errors.append(f"directory lacks other+execute ({oct(mode)}): {relative or '/'}")
    if errors:
        raise AssertionError("rootfs public traverse audit failed:\n  " + "\n  ".join(errors))


def _listing_key(prefix: str, relative: str) -> str:
    if relative == "":
        if prefix.endswith("/"):
            return prefix.rstrip("/")
        return "." if not prefix else prefix.rstrip("/")
    return f"{prefix}{relative}" if prefix else relative


def audit_mode_listing(listing: Path, *, prefix: str = "") -> None:
    """Parse unsquashfs -ll or cpio -itv lines; prefix is e.g. squashfs-root/."""
    required = {_listing_key(prefix, d): d for d in PUBLIC_TRAVERSE_DIRS}
    seen: dict[str, str] = {}
    for raw in listing.read_text(encoding="utf-8", errors="replace").splitlines():
        line = raw.strip()
        if not line:
            continue
        parts = line.split()
        if len(parts) < 2:
            continue
        mode, name = parts[0], parts[-1]
        name = name.removeprefix("./")
        if name not in required:
            continue
        seen[name] = mode
    errors: list[str] = []
    for name, label in required.items():
        mode = seen.get(name)
        if mode is None:
            errors.append(f"missing listing entry: {label or '/'}")
            continue
        if not other_may_traverse(mode):
            errors.append(f"directory lacks other+execute ({mode}): {label or '/'}")
    if errors:
        raise AssertionError("rootfs mode listing audit failed:\n  " + "\n  ".join(errors))
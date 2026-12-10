#!/usr/bin/env python3
"""Sign an MP716 package offline for an already provisioned public key."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from packer.image_format import ImageError
from packer.manifest import FORBIDDEN_HARDWARE
from packer.mp716_fwpack import add_pack_arguments, pack_file
from packer.mp716_fwverify import load_public_key


def release_signing_key(path: Path) -> Path:
    key = path.resolve()
    repository = next((path for path in (ROOT, *ROOT.parents) if (path / ".git").exists()), ROOT)
    if key.is_relative_to(repository):
        raise ValueError("signing key must stay outside the git repository")
    return key


def validate_release_revision(revision: str) -> None:
    normalized = revision.strip().lower()
    if (normalized in FORBIDDEN_HARDWARE or normalized == "ci-lab" or normalized.endswith("-test")
            or len(revision) > 32 or not revision.isascii() or not revision.isprintable() or " " in revision):
        raise ValueError("hardware revision is not a release value")


def main(argv: list[str]) -> int:
    if "--allow-flash-upgrade" in argv or "allow-flash-upgrade" in argv:
        print("real flash upgrade is disabled", file=sys.stderr)
        return 24
    if any(arg.startswith("/dev/mtd") or "mtdblock" in arg for arg in argv):
        print("refusing a device path", file=sys.stderr)
        return 23
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    add_pack_arguments(parser)
    parser.add_argument("--trusted-public-key", required=True, type=Path,
                        help="public key already provisioned on the target device")
    args = parser.parse_args(argv[1:])
    try:
        key = release_signing_key(Path(args.private_key))
    except ValueError as exc:
        print(exc, file=sys.stderr)
        return 1
    out = Path(args.out)
    try:
        validate_release_revision(args.hardware_revision)
    except ValueError as exc:
        print(exc, file=sys.stderr)
        return 12
    if args.allow_downgrade:
        print("release signing requires a forward upgrade", file=sys.stderr)
        return 14
    extension = ".bin" if args.unified else ".mp716upd"
    if out.suffix != extension:
        print(f"output must use the {extension} extension", file=sys.stderr)
        return 23
    if out.resolve() in {key, args.trusted_public_key.resolve(), Path(args.payload).resolve()}:
        print("output must be separate from the keys and payload", file=sys.stderr)
        return 23
    try:
        public_key = load_public_key(args.trusted_public_key)
    except (OSError, ImageError) as exc:
        print(f"cannot read the trusted public key: {exc}", file=sys.stderr)
        return 1

    result = pack_file(
        Path(args.payload), key, out,
        hardware_revision=args.hardware_revision,
        firmware_version=args.firmware_version,
        base_firmware=args.base_firmware,
        web_ui=args.web_ui,
        upgrade_engine=args.upgrade_engine,
        build_time=args.build_time,
        allow_downgrade=False,
        expected_public_key=public_key,
        unified=args.unified,
    )
    print(json.dumps(result, sort_keys=True))
    return int(result["code"])


if __name__ == "__main__":
    sys.exit(main(sys.argv))

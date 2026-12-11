#!/usr/bin/env python3
"""Record the current Image Builder artifact pointer for fast CI workflows."""

from __future__ import annotations

import hashlib
import json
import os
from datetime import datetime, timezone
from pathlib import Path

PROJECT = Path(__file__).resolve().parents[1]
BUILDER = PROJECT / "build" / "target-images" / "imagebuilder"
MANIFEST = BUILDER / "imagebuilder-manifest.json"


def digest(path: Path) -> str:
    return hashlib.file_digest(path.open("rb"), "sha256").hexdigest()


def main() -> int:
    if not MANIFEST.is_file():
        raise SystemExit(f"Missing Image Builder export: {MANIFEST}")
    body = {
        "schema": 1,
        "generated_at": datetime.now(timezone.utc).isoformat(),
        "run_id": os.environ.get("GITHUB_RUN_ID", ""),
        "workflow": os.environ.get("GITHUB_WORKFLOW", ""),
        "ref": os.environ.get("GITHUB_REF", ""),
        "sha": os.environ.get("GITHUB_SHA", ""),
        "manifest_sha256": digest(MANIFEST),
        "openwrt_commit": (PROJECT / "config/openwrt.commit").read_text(encoding="ascii").strip(),
        "hardware_acceptance": "UNVERIFIED",
        "production_ready": False,
        "artifact_name": f"mp716-imagebuilder-{os.environ.get('GITHUB_RUN_ID', 'local')}",
    }
    out = PROJECT / "build" / "imagebuilder-registry.json"
    out.write_text(json.dumps(body, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(json.dumps(body, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
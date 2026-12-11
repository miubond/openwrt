#!/usr/bin/env python3
"""Record observed Actions cache entries, including silent save failures."""

import json
import os
from pathlib import Path
import subprocess


def request(route, *fields):
    try:
        process = subprocess.run(["gh", "api", "--method", "GET", route, *fields],
                                 capture_output=True, check=True, timeout=20)
        return json.loads(process.stdout)
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def main():
    repo = os.environ["GITHUB_REPOSITORY"]
    ref = os.environ.get("GITHUB_REF")
    base = f"repos/{repo}/actions/cache"
    entries = {}
    for label in ("toolchain", "download", "ccache"):
        key = os.environ.get(f"{label.upper()}_KEY")
        save = os.environ.get(f"{label.upper()}_SAVE") or None
        exact = os.environ.get(f"{label.upper()}_HIT") or None
        inventory = request(f"{base}s", "-f", f"key={key}") if key else None
        matches = [{field: item.get(field) for field in ("ref", "size_in_bytes", "created_at", "last_accessed_at")}
                   for item in (inventory or {}).get("actions_caches", ()) if item["key"] == key]
        current = next((item for item in matches if item["ref"] == ref), None)
        entries[label] = {"key": key, "exact_restore": exact, "save_step": save,
                          "observed_entries": matches, "api_available": inventory is not None}
        if save in ("success", "failure") and inventory is not None and not current:
            print(f"::warning::{label} cache save not visible for the current ref. "
                  "Check the save log and repository cache usage.")
    path = Path("build/cache-hit-report.json")
    report = json.loads(path.read_text()) if path.is_file() else {"image_build": "not_run"}
    report["actions_cache"] = {"ref": ref, "entries": entries, "repository_usage": request(f"{base}/usage")}
    path.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Locate the newest published MP716 Image Builder registry entry via GitHub API."""

from __future__ import annotations

import argparse
import hashlib
import io
import json
import os
import sys
import urllib.request
import zipfile
from pathlib import Path


def api(path: str, token: str) -> dict:
    request = urllib.request.Request(
        f"https://api.github.com{path}",
        headers={
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {token}",
            "X-GitHub-Api-Version": "2022-11-28",
        },
    )
    with urllib.request.urlopen(request, timeout=60) as response:
        return json.loads(response.read().decode())


def download_registry(token: str, artifact_id: int) -> dict:
    repo = os.environ["GITHUB_REPOSITORY"]
    request = urllib.request.Request(
        f"https://api.github.com/repos/{repo}/actions/artifacts/{artifact_id}/zip",
        headers={"Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json"},
    )
    with urllib.request.urlopen(request, timeout=300) as response:
        data = response.read()
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        name = next(n for n in archive.namelist() if n.endswith("imagebuilder-registry.json"))
        return json.loads(archive.read(name).decode())


def latest_registry(token: str) -> dict:
    repo = os.environ["GITHUB_REPOSITORY"]
    page = api(
        f"/repos/{repo}/actions/artifacts?per_page=30&name=mp716-imagebuilder-registry",
        token,
    )
    artifacts = [item for item in page.get("artifacts", []) if not item.get("expired")]
    if not artifacts:
        raise ValueError("No mp716-imagebuilder-registry artifact found. Run a full firmware build with Image Builder export.")
    artifacts.sort(key=lambda item: item["created_at"], reverse=True)
    body = download_registry(token, artifacts[0]["id"])
    if body.get("schema") != 1:
        raise ValueError("Unsupported registry schema")
    for key in ("run_id", "manifest_sha256"):
        if not body.get(key):
            raise ValueError(f"Registry missing {key}")
    return body


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--github-output", type=Path, help="Write run_id and manifest_sha256 for Actions")
    args = parser.parse_args()
    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
    if not token:
        raise SystemExit("GITHUB_TOKEN is required to resolve the Image Builder baseline")
    if not os.environ.get("GITHUB_REPOSITORY"):
        raise SystemExit("GITHUB_REPOSITORY is required")
    body = latest_registry(token)
    print(f"run_id={body['run_id']} manifest_sha256={body['manifest_sha256']}")
    if args.github_output:
        args.github_output.write_text(
            f"run_id={body['run_id']}\nmanifest_sha256={body['manifest_sha256']}\n",
            encoding="utf-8",
        )
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, ValueError, urllib.error.URLError) as exc:
        print(exc, file=sys.stderr)
        raise SystemExit(1)
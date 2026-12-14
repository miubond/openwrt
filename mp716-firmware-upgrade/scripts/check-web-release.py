#!/usr/bin/env python3
"""Verify the pinned API contract and the exact native Web assets to ship."""

import argparse
import hashlib
import json
import os
import re
import sys
from pathlib import Path

PROJECT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(PROJECT / "scripts"))
from firmware_web_profile import effective_contract, profile_digest

ASSET = re.compile(r"assets/[A-Za-z0-9_.-]+-[A-Za-z0-9_-]{8}\.(?:js|css|svg|png|webp|woff2?)")
PUBLIC = {"index.html", "favicon.svg"}
FORBIDDEN = (
    b"sourceMappingURL=", b"/cgi-bin/cgi_huayi.cgi", b"/cgi-bin/cgi_stream.cgi",
    b"factory-dev-bypass", b"mock-state", b"mock-adapter", b"mock account", b"login.mockHint",
    "mock 账号".encode(), "mock 帳號".encode(),
)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def check_contract():
    frontend = effective_contract()
    backend = PROJECT / "integration/ram-web"
    api = (PROJECT / "config/native-api.version").read_text(encoding="ascii").strip()
    capability = (backend / "capabilities.uc").read_text(encoding="utf-8")
    require(frontend["api_contract"] == api and f"apiContract:'{api}'" in capability,
            "Frontend and Native API contract versions differ")
    routes = json.loads((backend / "native-routes.json").read_text(encoding="utf-8"))
    missing = set(frontend["required_routes"]) - set(routes)
    require(not missing, "Native API routes missing: " + ", ".join(sorted(missing)))
    return api


def check_dist(dist):
    files = {}
    for path in sorted(dist.rglob("*")):
        require(not path.is_symlink(), f"Unexpected Web symlink: {path}")
        if path.is_dir():
            continue
        name = path.relative_to(dist).as_posix()
        require(path.is_file() and (name in PUBLIC or ASSET.fullmatch(name)),
                f"Unexpected production Web file: {name}")
        files[name] = path.read_bytes()
    require("index.html" in files, "Missing Web index.html")
    require(0 < sum(map(len, files.values())) <= 2 * 1024 * 1024,
            "Native Web distribution exceeds its 2 MiB limit")
    index = files["index.html"]
    references = {ref.decode() for ref in re.findall(rb"""["']/mp716/([^"']+)["']""", index)}
    require(references <= files.keys() and any(name.endswith(".js") for name in references),
            "Web index assets are missing or do not use the /mp716/ base")
    scripts = b"\n".join(data for name, data in files.items() if name.endswith(".js"))
    require(b"/cgi-bin/mp716" in scripts, "Missing native CGI in Web bundle")
    for marker in FORBIDDEN:
        require(not any(marker in data for name, data in files.items()
                        if name.endswith((".html", ".js", ".css"))),
                f"Debug, mock or legacy code in Web bundle: {marker.decode()}")
    # Vite loads split chunks by filename, either relative to an importer or
    # via its generated preload table. Follow both from the HTML entry point.
    assets = files.keys() - {"index.html"}
    pending = list(references)
    reachable = set(references)
    while pending:
        content = files[pending.pop()]
        for name in assets - reachable:
            if Path(name).name.encode() in content:
                pending.append(name)
                reachable.add(name)
    require(assets <= reachable, "Unreferenced Web assets: " + ", ".join(sorted(assets - reachable)))
    return {name: hashlib.sha256(data).hexdigest() for name, data in files.items()}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dist", type=Path)
    parser.add_argument("--report", type=Path)
    args = parser.parse_args()
    try:
        if os.environ.get("MP716_RELAX_WEB_CONTRACT"):
            api = (PROJECT / "config/native-api.version").read_text(encoding="ascii").strip()
            report = {"api_contract": api, "firmware_web_profile_sha256": profile_digest(),
                      "contract_check": "relaxed"}
        else:
            report = {"api_contract": check_contract(), "firmware_web_profile_sha256": profile_digest()}
        if args.dist:
            report["files"] = check_dist(args.dist)
            chunks = {match.group(1) for name in report["files"]
                      if (match := re.fullmatch(r"assets/(.+)-[A-Za-z0-9_-]{8}\.js", name))}
            if not os.environ.get("MP716_RELAX_WEB_CONTRACT"):
                for page in ("OpenVpnPage", "WireGuardClientPage"):
                    require(page in chunks, f"Missing production VPN page: {page}")
                for page in ("PptpClientPage", "L2tpClientPage", "VpnServerPage", "VpnUsersPage", "VpnStatusPage"):
                    require(page not in chunks, f"Unexpected legacy VPN page: {page}")
        data = json.dumps(report, indent=2, sort_keys=True) + "\n"
        if args.report:
            args.report.write_text(data, encoding="utf-8")
        print(f"Native Web contract: {report['api_contract']}, assets: {len(report.get('files', {}))}")
    except (ValueError, OSError, KeyError) as exc:
        parser.exit(1, f"{exc}\n")


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Summarize OpenWrt build.log time: lines into coarse build phases."""

from __future__ import annotations

import re
from pathlib import Path

TIME_LINE = re.compile(
    r"^time: ([^#]+)#(?:[0-9.]+|-)?\s+([0-9.]+)\s+([0-9.]+)\s+([0-9.]+)",
)

RULES = (
    ("host_tools", re.compile(r"^(tools/|toolchain/links)")),
    ("toolchain", re.compile(r"^toolchain/")),
    ("kernel", re.compile(r"^target/linux/")),
    ("packages", re.compile(r"^package/")),
    ("image", re.compile(r"^target/(install|image|rootfs|sdk)")),
)


def classify(target: str) -> str:
    for label, pattern in RULES:
        if pattern.search(target):
            return label
    return "other"


def parse_log(text: str) -> dict:
    totals = {label: 0.0 for label, _ in RULES}
    totals["other"] = 0.0
    targets: dict[str, float] = {}
    for line in text.splitlines():
        match = TIME_LINE.match(line.strip())
        if not match:
            continue
        target, _date, _user, elapsed = match.groups()
        seconds = float(elapsed)
        label = classify(target)
        totals[label] += seconds
        targets[target] = targets.get(target, 0.0) + seconds
    totals["make_logged_seconds"] = round(sum(totals.values()), 3)
    for key in list(totals):
        if key != "make_logged_seconds":
            totals[key] = round(totals[key], 3)
    hot = sorted(targets.items(), key=lambda item: item[1], reverse=True)[:12]
    return {"seconds": totals, "top_targets": [{"target": name, "seconds": round(secs, 3)} for name, secs in hot]}


def main() -> None:
    import argparse
    import json

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("build_log", type=Path)
    args = parser.parse_args()
    print(json.dumps(parse_log(args.build_log.read_text(encoding="utf-8", errors="replace")), indent=2))


if __name__ == "__main__":
    main()
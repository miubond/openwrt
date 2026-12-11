#!/usr/bin/env python3
"""Merge migration test JSON artifacts into mp716-bidirectional-upgrade-report.md (draft)."""

from __future__ import annotations

import argparse
import json
from datetime import datetime, timezone
from pathlib import Path


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--artifacts", nargs="*", type=Path, default=[], help="JSON reports from verify/collect/compare")
    parser.add_argument("-o", "--out", type=Path, default=Path("mp716-bidirectional-upgrade-report.md"))
    args = parser.parse_args()

    lines = [
        "# MP716 双向迁移验收报告（生成稿）",
        "",
        f"生成时间（UTC）：{datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')}",
        "",
        "> 未完成项标记 **UNVERIFIED**。禁止在无实验室授权时自动刷写生产设备。",
        "",
        "## 证据附件",
        "",
    ]
    for path in args.artifacts:
        if not path.is_file():
            lines.append(f"- MISSING: `{path}`")
            continue
        try:
            payload = json.loads(path.read_text(encoding="utf-8"))
            status = payload.get("status") or ("PASS" if payload.get("ok") else "BLOCKED")
        except json.JSONDecodeError:
            status = "INVALID_JSON"
        lines.append(f"- `{path.name}` — **{status}**")

    lines.extend(
        [
            "",
            "## 闭环矩阵",
            "",
            "| 场景 | 状态 | 证据 |",
            "|------|------|------|",
            "| 原厂 014 → 自研最新（保留迁移 / 首装不保留旧 UCI） | UNVERIFIED | 实机 + 串口 |",
            "| 自研 → 原厂 014（factory_recovery / SSH mtd） | UNVERIFIED | 2026-12-11 实验室 SSH 单向上线 |",
            "| 恢复原厂后 → 自研最新 | UNVERIFIED | |",
            "| 10 轮双向连续升级 | UNVERIFIED | |",
            "| TTL / TFTP 救砖 | UNVERIFIED | |",
            "| Flash/RAM 容量压测 | UNVERIFIED | |",
            "| Agent / VPN / 云端档案恢复 | UNVERIFIED | |",
            "",
            "## P0 开放项",
            "",
            "- 原厂 CGI 首次安装候选实机写入验收",
            "- factory_recovery 签名包设备端 apply 闭环",
            "- 升级互斥对原厂 streamid=4 残余风险说明",
            "",
        ]
    )
    args.out.write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"wrote {args.out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
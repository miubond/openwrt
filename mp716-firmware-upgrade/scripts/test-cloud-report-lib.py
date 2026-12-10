#!/usr/bin/env python3
"""Run the actual ucode protocol tests with a host interpreter."""
from __future__ import annotations
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--ucode', default=os.environ.get('UCODE') or shutil.which('ucode'))
    args = parser.parse_args()
    if not args.ucode:
        parser.error('ucode is required; use --ucode PATH or the target-image test harness')
    library = ROOT / 'integration/ram-web/cloud-report-lib.uc'
    test = (ROOT / 'integration/ram-web/tests/cloud-report.uc').read_text(encoding='utf-8')
    test = test.replace("'/usr/share/mp716/cloud-report-lib.uc'", json.dumps(library.as_posix()))
    (ROOT / 'build').mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='cloud-ucode-', dir=ROOT / 'build') as folder:
        path = Path(folder) / 'test.uc'
        path.write_text(test, encoding='utf-8')
        return subprocess.run([args.ucode, str(path)], check=False).returncode


if __name__ == '__main__':
    raise SystemExit(main())

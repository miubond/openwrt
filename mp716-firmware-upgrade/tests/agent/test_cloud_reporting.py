"""Keep the legacy plaintext report helper confined to local fixtures."""

import os
from pathlib import Path
import shutil
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[2]


class CloudReportingTests(unittest.TestCase):
    def test_plaintext_report_rejects_non_loopback_before_reading_payload(self):
        shell = shutil.which('sh')
        if os.name == 'nt' and not shell:
            shell = r'D:\Program Files\Git\bin\bash.exe'
        if not shell or not Path(shell).is_file():
            self.skipTest('A POSIX shell is required')
        helper = ROOT / 'integration/ram-web/cloud-report-io.sh'
        for mode in ('tcp', 'http', 'auto'):
            with self.subTest(mode=mode):
                result = subprocess.run(
                    [shell, helper.as_posix(), mode, '198.51.100.1', '9527', '80', 'missing-secret', 'missing-report'],
                    capture_output=True, text=True, timeout=5,
                )
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn('restricted to loopback tests', result.stderr)
        for port, path, expected in (
            ('80@198.51.100.1', '/api', 'Invalid report port'),
            ('80', '@198.51.100.1', 'Invalid report path'),
        ):
            with self.subTest(port=port, path=path):
                result = subprocess.run(
                    [shell, helper.as_posix(), 'http', '127.0.0.1', '9527', port, 'missing', 'missing', path],
                    capture_output=True, text=True, timeout=5,
                )
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn(expected, result.stderr)

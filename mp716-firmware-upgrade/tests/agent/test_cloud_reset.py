"""Exercise product reset with every absolute path redirected into a fixture."""
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class CloudResetTests(unittest.TestCase):
    def test_reset_restores_local_settings_and_retains_cloud_bytes(self):
        shell = shutil.which('bash') or shutil.which('sh')
        if os.name == 'nt':
            shell = r'D:\Program Files\Git\bin\bash.exe'
        if not shell or not Path(shell).is_file():
            self.skipTest('A POSIX shell is required')
        (ROOT / 'build').mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(prefix='cloud-reset-', dir=ROOT / 'build') as folder:
            root = Path(folder).resolve()

            def write(path, data):
                file = root / path
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_bytes(data)

            (root / 'overlay/upper').mkdir(parents=True)
            (root / 'tmp').mkdir()
            retained = {
                'etc/config/mp716_cloud': b"server=cloud.example\nport=1234\n",
                'etc/mp716-cloud/state.json': b'{"vpn_status":1,"amound_end":987,"limitspeed":1,"client_max":16}',
                'etc/mp716-cloud/wgclient.conf': b'[Interface]\nPrivateKey = retained\n',
            }
            for path, data in retained.items():
                write(path, data)
            write('etc/config/network', b'custom network')
            write('etc/config/sqm', b'custom queue')
            write('etc/mp716-admin/access.json', b'old admin')
            write('etc/mp716-admin/.clock', b'old clock')
            write('etc/mp716-admin/factory-reset-marker', b'confirmation')
            write('etc/mp716-vpn/client.key', b'old local vpn')
            write('root/.ssh/authorized_keys', b'old key')
            write('etc/shadow', b'old password')
            write('rom/etc/config/network', b'factory network')
            write('rom/etc/config/mp716_cloud', b'factory server must not replace cloud')
            write('rom/etc/shadow', b'factory password')
            write('rom/etc/uci-defaults/99-mp716-cloud-report', b'cloud bootstrap')
            source = (ROOT / 'integration/ram-web/cloud-factory-reset.sh').read_text()
            source = re.sub(r'(?<![\w/.-])/(etc|rom|overlay|root|tmp|sbin)(?=/)',
                            lambda m: root.as_posix() + m[0], source)
            # No production filesystem path may survive the rewrite.
            self.assertIsNone(re.search(r'(?<![\w/.-])/(etc|rom|overlay|root|tmp|sbin)/', source))
            source = source.replace('\nsync\n', '\n: # fixture sync\n')
            script = root / 'reset.sh'
            script.write_text(source, newline='\n')
            result = subprocess.run([shell, script.as_posix()], capture_output=True)
            self.assertEqual(result.returncode, 0, result.stderr.decode(errors='replace'))
            for path, data in retained.items():
                self.assertEqual((root / path).read_bytes(), data, path)
            self.assertEqual((root / 'etc/config/network').read_bytes(), b'factory network')
            self.assertEqual((root / 'etc/shadow').read_bytes(), b'factory password')
            self.assertFalse((root / 'etc/config/sqm').exists())
            self.assertFalse((root / 'root/.ssh').exists())
            self.assertFalse((root / 'etc/mp716-vpn').exists())
            self.assertFalse((root / 'etc/mp716-admin/.clock').exists())
            self.assertTrue((root / 'etc/mp716-admin/factory-reset-marker').exists())
            self.assertTrue((root / 'etc/uci-defaults/99-mp716-cloud-report').exists())
            self.assertFalse((root / 'tmp/mp716-cloud-reset.lock').exists())


if __name__ == '__main__':
    unittest.main()

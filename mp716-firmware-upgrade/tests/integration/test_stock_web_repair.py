"""Repair uci-defaults for 1.0.37 stock migrations without rpcd.mp716_web."""
import os
import shlex
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
REPAIR = ROOT / 'integration/ram-web/98-mp716-015-repair-stock-web-login'
HELPER = ROOT / 'integration/ram-web/mp716-stock-web-rpcd.sh'
SHELL = shutil.which('sh')
ADMIN_MD5 = '21232f297a57a5a743894a0e4a801fc3'
ADMIN_CRYPT = '$6$repaired$' + 'a' * 86

STUBS = r'''
board_name() { echo yunxm,mp716; }
md5sum() { printf '%s\n' "21232f297a57a5a743894a0e4a801fc3"; }
busybox() {
	[ "$1" = cryptpw ] || return 127
	echo '$6$repaired$'$(printf '%086d' 0)
}
uci() {
    case "$2" in
        get)
            case "$3" in
                rpcd.mp716_web) printf '%s\n' "$RPCD_WEB" ;;
                system.login.http_user) printf '%s\n' "$HTTP_USER" ;;
                system.login.http_pass) printf '%s\n' "$HTTP_PASS" ;;
            esac ;;
        batch) command cat > "$UCI_BATCH" ;;
    esac
}
'''


@unittest.skipUnless(SHELL, 'repair script needs a POSIX shell')
class StockWebRepairTests(unittest.TestCase):
    def run_repair(self, *, rpcd_web='', http_user='', http_pass='', persist=None, factory=None, shadow_admin=None):
        tmp = Path(self.enterContext(tempfile.TemporaryDirectory()))
        upgrade = tmp / 'mp716-upgrade'
        upgrade.mkdir()
        if persist:
            (upgrade / 'migrated-stock-web.hash').write_bytes(persist.encode() + b'\n')
        if factory:
            (upgrade / 'factory-web.sha512').write_bytes(factory.encode() + b'\n')
        shadow = tmp / 'shadow'
        lines = ['root:$1$root$' + 'r' * 22 + ':0:0:99999:7:::']
        if shadow_admin is not None:
            lines.append(f'admin:{shadow_admin}:0:0:99999:7:::')
        shadow.write_bytes(('\n'.join(lines) + '\n').encode())
        rpcd = tmp / 'rpcd'
        rpcd.write_bytes(b'')
        batch = tmp / 'uci-batch'
        q = lambda path: shlex.quote(path.as_posix())
        helper = tmp / 'mp716-stock-web-rpcd.sh'
        helper.write_bytes(
            HELPER.read_text()
            .replace('/etc/config/rpcd', q(rpcd))
            .replace('/etc/shadow', q(shadow))
            .replace('/etc/mp716-upgrade/', q(upgrade) + '/')
            .encode()
        )
        script = REPAIR.read_text(encoding='utf-8').replace('. /lib/functions/system.sh', '')
        script = script.replace('/usr/share/mp716/mp716-stock-web-rpcd.sh', q(helper))
        script = script.replace('/etc/mp716-upgrade/', q(upgrade) + '/')
        script = script.replace('/etc/shadow', q(shadow))
        script = script.replace('/etc/config/rpcd', q(rpcd))
        script = script.replace('/etc/mp716-migration/stock-014', q(tmp / 'missing-stock'))
        script = script.replace('/etc/mp716-migration/migration.json', q(tmp / 'missing-plan'))
        result = subprocess.run(
            [SHELL], input=(STUBS + script).encode(), capture_output=True, timeout=15,
            env={**os.environ, 'RPCD_WEB': rpcd_web, 'HTTP_USER': http_user, 'HTTP_PASS': http_pass,
                 'UCI_BATCH': batch.as_posix()},
        )
        commands = batch.read_text().splitlines() if batch.exists() else []
        root_hash = ''
        for line in shadow.read_text().splitlines():
            if line.startswith('root:'):
                root_hash = line.split(':', 2)[1]
                break
        return result.returncode, commands, root_hash

    def test_persisted_hash_repairs_web_login(self):
        status, commands, root_hash = self.run_repair(persist=ADMIN_CRYPT)
        self.assertEqual(status, 0)
        self.assertIn(f"set rpcd.mp716_web.password='{ADMIN_CRYPT}'", commands)
        self.assertEqual(root_hash, ADMIN_CRYPT)

    def test_huayi_http_md5_admin_repairs_web_login(self):
        status, commands, root_hash = self.run_repair(http_user='admin', http_pass=ADMIN_MD5)
        self.assertEqual(status, 0)
        self.assertTrue(any('set rpcd.mp716_web=login' in line for line in commands))
        self.assertTrue(root_hash.startswith('$6$repaired$'))

    def test_existing_web_login_is_left_alone(self):
        status, commands, _root = self.run_repair(rpcd_web='login', http_user='admin', http_pass=ADMIN_MD5)
        self.assertEqual((status, commands), (0, []))


if __name__ == '__main__':
    unittest.main()
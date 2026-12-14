"""A stock 014 migration must leave a Web login the user can know."""
import os
import shlex
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / 'integration/migration/99-mp716-stock-014'
HELPER = ROOT / 'integration/ram-web/mp716-stock-web-rpcd.sh'
FLASH = ROOT / 'integration/migration/mp716-migration-production-flash.sh'
SHELL = shutil.which('sh')
STOCK_ROOT_HASH = '$1$rootsalt$' + 'r' * 22
STOCK_ADMIN_HASH = '$1$adminslt$' + 'a' * 22
FACTORY_WEB_HASH = '$6$NLfVQZySIO/yUmXJ$' + 'F' * 86
FACTORY_ROOT_HASH = '$6$A49oQZySIO/yUmXJ$' + 'R' * 86

STUBS = r'''
board_name() { echo yunxm,mp716; }
ucode() { return "$UCODE_STATUS"; }
uci() {
    case "$2" in
        get) printf '%s\n' "$RPCD_WEB" ;;
        batch) command cat > "$UCI_BATCH" ;;
    esac
}
'''


def shadow(admin_hash):
    rows = [f'root:{STOCK_ROOT_HASH}:0:0:99999:7:::', 'daemon:*:0:0:99999:7:::']
    if admin_hash is not None:
        rows.append(f'admin:{admin_hash}:0:0:99999:7:::')
    return ('\n'.join(rows) + '\n').encode()


@unittest.skipUnless(SHELL, 'Stock migration needs a POSIX shell')
class StockMigrationCredentialTests(unittest.TestCase):
    def run_migration(self, admin_hash=STOCK_ADMIN_HASH, factory_hash=FACTORY_WEB_HASH,
                      factory_root=None, rpcd_web='', ucode_status=0, planned=False):
        tmp = Path(self.enterContext(tempfile.TemporaryDirectory()))
        directory = tmp / 'mp716-migration'
        stock = directory / 'stock-014'
        if planned:
            directory.mkdir()
            (directory / 'migration.json').write_bytes(b'{}\n')
            (directory / 'root-password.hash').write_bytes(STOCK_ROOT_HASH.encode() + b'\n')
        else:
            (stock / 'uci').mkdir(parents=True)
            (stock / 'shadow').write_bytes(shadow(admin_hash))
            (stock / 'uci/network').write_bytes(b'')
        upgrade = tmp / 'mp716-upgrade'
        upgrade.mkdir()
        (upgrade / 'upgrade.pub').write_bytes(b'\x11' * 32)
        q = lambda path: shlex.quote(path.as_posix())
        flash_helper = tmp / 'mp716-migration-production-flash.sh'
        flash_helper.write_bytes(FLASH.read_bytes().replace(
            b'/lib/upgrade/keep.d/mp716-admin', q(tmp / 'keep.mp716-admin').encode()
        ).replace(
            b'/etc/mp716-upgrade', q(upgrade).encode()
        ))
        if factory_hash is not None:
            (upgrade / 'factory-web.sha512').write_bytes(factory_hash.encode() + b'\n')
        if factory_root is not None:
            (upgrade / 'factory-root.sha512').write_bytes(factory_root.encode() + b'\n')
        rpcd = tmp / 'rpcd'
        rpcd.write_bytes(b'')
        batch = tmp / 'uci-batch'
        helper = tmp / 'mp716-stock-web-rpcd.sh'
        system_shadow = tmp / 'system-shadow'
        system_shadow.write_bytes(f'root:{STOCK_ROOT_HASH}:0:0:99999:7:::\n'.encode())
        helper.write_bytes(
            HELPER.read_text()
            .replace('/etc/config/rpcd', q(rpcd))
            .replace('/etc/shadow', q(system_shadow))
            .replace('/etc/.mp716-sync-root-shadow.', q(tmp) + '/sync-root-shadow.')
            .encode()
        )
        script = SCRIPT.read_text().replace('. /lib/functions/system.sh', '')
        script = script.replace('/usr/share/mp716/mp716-stock-web-rpcd.sh', q(helper))
        script = script.replace('/etc/mp716-migration', q(directory))
        script = script.replace('/etc/mp716-upgrade/', q(upgrade) + '/')
        script = script.replace('/etc/config/rpcd', q(rpcd))
        script = script.replace('/etc/.mp716-shadow.', q(tmp) + '/shadow.')
        script = script.replace('/tmp/mp716-stock-uci.', q(tmp) + '/stock-uci.')
        script = script.replace('/usr/bin/ucode', 'ucode')
        script = script.replace(
            '/usr/share/mp716/mp716-migration-production-flash.sh', q(flash_helper)
        )
        result = subprocess.run(
            [SHELL], input=(STUBS + script).encode(), capture_output=True, timeout=20,
            env={**os.environ, 'RPCD_WEB': rpcd_web, 'UCI_BATCH': batch.as_posix(),
                 'UCODE_STATUS': str(ucode_status)},
        )
        commands = batch.read_text().splitlines() if batch.exists() else []
        root_hash = ''
        for line in system_shadow.read_text().splitlines():
            if line.startswith('root:'):
                root_hash = line.split(':', 2)[1]
                break
        leftovers = sorted(p.name for p in tmp.iterdir() if p.name.startswith(('shadow.', 'sync-root-shadow.')))
        self.assertEqual(leftovers, [])
        upgrade_policy = upgrade / 'upgrade-policy'
        flash_gate = upgrade / 'flash-gate'
        platform = upgrade / 'platform'
        return result.returncode, commands, directory.exists(), root_hash, {
            'policy': upgrade_policy.read_text().strip() if upgrade_policy.is_file() else '',
            'gate': flash_gate.read_text().strip() if flash_gate.is_file() else '',
            'platform': platform.read_text().strip() if platform.is_file() else '',
        }

    def assert_web_login(self, commands, password_hash):
        self.assertIn('set rpcd.mp716_web=login', commands)
        self.assertIn("set rpcd.mp716_web.username='admin'", commands)
        self.assertIn(f"set rpcd.mp716_web.password='{password_hash}'", commands)
        self.assertEqual(commands[-1], 'commit rpcd')

    def test_stock_admin_password_becomes_web_and_ssh_password(self):
        status, commands, pending, root_hash, policy = self.run_migration(factory_root=FACTORY_ROOT_HASH)
        self.assertEqual((status, pending), (0, False))
        self.assert_web_login(commands, STOCK_ADMIN_HASH)
        self.assertEqual(root_hash, STOCK_ADMIN_HASH)
        self.assertNotIn(STOCK_ROOT_HASH, '\n'.join(commands))
        self.assertEqual(policy['gate'], 'operator-approved')
        self.assertEqual(policy['platform'], 'confirmed')
        self.assertEqual(policy['policy'], 'production')

    def test_locked_or_missing_stock_admin_uses_factory_credentials(self):
        for admin_hash in ('*', '!', '', None, '$1$short$abc'):
            with self.subTest(admin_hash=admin_hash):
                status, commands, pending, root_hash, _policy = self.run_migration(
                    admin_hash=admin_hash, factory_root=FACTORY_ROOT_HASH)
                self.assertEqual((status, pending), (0, False))
                self.assert_web_login(commands, FACTORY_WEB_HASH)
                self.assertEqual(root_hash, FACTORY_ROOT_HASH)

    def test_factory_web_without_factory_root_keeps_stock_root(self):
        status, commands, pending, root_hash, _policy = self.run_migration(admin_hash='*')
        self.assertEqual((status, pending), (0, False))
        self.assert_web_login(commands, FACTORY_WEB_HASH)
        self.assertEqual(root_hash, STOCK_ROOT_HASH)

    def test_planned_migration_uses_factory_web_account(self):
        status, commands, pending, root_hash, _policy = self.run_migration(planned=True)
        self.assertEqual((status, pending), (0, False))
        self.assert_web_login(commands, FACTORY_WEB_HASH)
        self.assertEqual(root_hash, STOCK_ROOT_HASH)

    def test_existing_web_account_is_kept(self):
        status, commands, pending, root_hash, _policy = self.run_migration(rpcd_web='login')
        self.assertEqual((status, commands, pending), (0, [], False))
        self.assertEqual(root_hash, STOCK_ADMIN_HASH)

    def test_no_usable_web_hash_keeps_root_login(self):
        status, commands, pending, root_hash, _policy = self.run_migration(admin_hash='*', factory_hash=None)
        self.assertEqual((status, commands, pending, root_hash), (0, [], False, STOCK_ROOT_HASH))

    def test_malformed_factory_hash_keeps_migration_pending(self):
        for bad in ("$6$salt$abc'def", '$1$salt$abc', 'admin'):
            with self.subTest(factory_hash=bad):
                status, commands, pending, root_hash, _policy = self.run_migration(admin_hash='*', factory_hash=bad)
                self.assertEqual((status, commands, pending, root_hash), (1, [], True, STOCK_ROOT_HASH))

    def test_failed_migration_does_not_touch_credentials(self):
        status, commands, pending, root_hash, policy = self.run_migration(ucode_status=1)
        self.assertEqual((status, commands, pending, root_hash), (1, [], True, STOCK_ROOT_HASH))
        self.assertEqual(policy['gate'], '')


if __name__ == '__main__':
    unittest.main()

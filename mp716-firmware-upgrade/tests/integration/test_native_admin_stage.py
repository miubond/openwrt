"""The staged native gateway must include its runtime dependency closure."""
import importlib.util
import json
import os
from pathlib import Path
import re
import tempfile
import unittest

PROJECT = Path(__file__).resolve().parents[2]
SOURCE = PROJECT / 'integration/ram-web'
spec = importlib.util.spec_from_file_location('native_admin_stage', SOURCE / 'stage.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class NativeAdminStageTests(unittest.TestCase):
    def setUp(self):
        (PROJECT / 'build').mkdir(exist_ok=True)
        self.work = tempfile.TemporaryDirectory(prefix='native-stage-', dir=PROJECT / 'build')
        self.addCleanup(self.work.cleanup)
        self.root = Path(self.work.name) / 'root'
        module.stage(SOURCE / 'web-input.zip', self.root)

    def test_all_native_module_and_hook_references_are_installed(self):
        files = list((self.root / 'usr/share/mp716').glob('*'))
        files += list((self.root / 'etc/init.d').glob('mp716-*'))
        missing = set()
        for file in files:
            if file.suffix not in ('.uc', '.sh') and file.parent.name != 'init.d':
                continue
            source = file.read_text(encoding='utf-8')
            for absolute in re.findall(r'/usr/share/mp716/[A-Za-z0-9_.-]+\.(?:uc|sh|json)', source):
                if not (self.root / absolute.lstrip('/')).is_file():
                    missing.add(f'{file.name}: {absolute}')
        self.assertEqual(missing, set())
        routes = json.loads((self.root / 'usr/share/mp716/native-routes.json').read_text())
        self.assertIn('POST system/sche-reboot', routes)
        self.assertIn('POST vpn/openvpn/upload', routes)

    def test_firmware_build_date_is_a_utc_timestamp_not_openwrt_description(self):
        version = (PROJECT / 'config/firmware.version').read_text(encoding='ascii').strip()
        stamp = (self.root / 'etc/mp716-build.date').read_text(encoding='ascii').strip()
        self.assertEqual((self.root / 'etc/mp716-build.version').read_text(encoding='ascii').strip(), version)
        self.assertRegex(stamp, r'^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$')
        meta = (self.root / 'usr/share/mp716/build-meta.uc').read_text(encoding='utf-8')
        self.assertIn("'/etc/mp716-build.date'", meta)
        self.assertNotIn('DISTRIB_DESCRIPTION', meta)
        self.assertNotIn('(?:', meta)

    def test_firmware_publish_meta_only_exposes_real_web_upload_time(self):
        meta = (PROJECT / 'integration/ram-web/build-meta.uc').read_text(encoding='utf-8')
        start = meta.index('export function firmware_publish_meta()')
        end = meta.index('export function firmware_publish_date()', start)
        block = meta[start:end]
        self.assertNotIn('seed_upload_provenance_if_missing', block)
        self.assertNotIn('firmware_build_date', block)
        self.assertIn("record.provenance == 'image'", block)
        self.assertIn("source: 'upload'", block)

    def test_firmware_build_date_honors_source_date_epoch(self):
        previous = os.environ.get('SOURCE_DATE_EPOCH')
        os.environ['SOURCE_DATE_EPOCH'] = '1700000000'

        def restore_epoch():
            if previous is None:
                os.environ.pop('SOURCE_DATE_EPOCH', None)
            else:
                os.environ['SOURCE_DATE_EPOCH'] = previous

        self.addCleanup(restore_epoch)
        module.stage(SOURCE / 'web-input.zip', self.root)
        self.assertEqual(
            (self.root / 'etc/mp716-build.date').read_text(encoding='ascii').strip(),
            '2023-11-14 22:13:20',
        )

    def test_lan_candidate_includes_release_upgrade_overlay_paths(self):
        uci96 = (self.root / 'etc/uci-defaults/96-mp716-upgrade-policy').read_text(encoding='utf-8')
        self.assertIn('closed', uci96)
        self.assertIn('unconfirmed', uci96)
        self.assertNotIn('serial-recovery-verified', uci96)
        self.assertIn('production', uci96)

    def test_factory_port_map_defaults_installed(self):
        self.assertTrue((self.root / 'usr/share/mp716/port-map-chassis-default.json').is_file())
        chassis = json.loads((self.root / 'usr/share/mp716/port-map-chassis-default.json').read_text(encoding='utf-8'))
        labels = {row['switch_port']: row['label'] for row in chassis['mappings']}
        self.assertEqual(labels, {0: 'LAN4', 1: 'LAN3', 2: 'LAN2', 3: 'LAN1', 4: 'WAN'})
        self.assertTrue((self.root / 'etc/uci-defaults/94-mp716-port-map-defaults').is_file())
        self.assertTrue((self.root / 'etc/uci-defaults/97-mp716-admin-upgrade-retain').is_file())
        retain = (self.root / 'etc/uci-defaults/97-mp716-admin-upgrade-retain').read_text()
        self.assertIn('mp716-upgrade-keep-sync.sh', retain)
        self.assertIn('mp716-port-map-defaults.sh', (self.root / 'etc/uci-defaults/94-mp716-port-map-defaults').read_text())

    def test_factory_wireless_defaults_enable_radio(self):
        script = self.root / 'etc/uci-defaults/97-mp716-wireless-defaults'
        self.assertTrue(script.is_file())
        body = script.read_text(encoding='utf-8')
        self.assertIn('default_radio0', body)
        self.assertIn('delete "wireless.$sec.disabled"', body)
        self.assertIn('/sbin/wifi up', body)

    def test_ssh_lan_defaults_and_upgrade_normalization_are_staged(self):
        config = (self.root / 'etc/config/dropbear').read_bytes()
        self.assertIn(b"option enable '1'\n", config)
        self.assertIn(b"option DirectInterface 'lan'\n", config)
        self.assertIn(b"option Port '22'\n", config)
        hook = self.root / 'etc/uci-defaults/95-mp716-ssh-lan'
        self.assertEqual(hook.read_bytes(), (SOURCE / hook.name).read_bytes().replace(b'\r\n', b'\n'))

    def test_cloud_reporting_trigger_hooks_are_staged(self):
        name = '95-mp716-cloud-report'
        expected = (SOURCE / name).read_bytes().replace(b'\r\n', b'\n')
        for subsystem in ('iface', 'tty', 'usbmisc'):
            with self.subTest(subsystem=subsystem):
                hook = self.root / 'etc/hotplug.d' / subsystem / name
                self.assertEqual(hook.read_bytes(), expected)
                if os.name != 'nt':
                    self.assertEqual(hook.stat().st_mode & 0o777, 0o755)
        cloud_init = self.root / 'etc/init.d/mp716-cloud-report'
        self.assertIn('extra_command "report_now"', cloud_init.read_text())

    def test_stock_migration_program_is_staged_before_admin_and_without_private_inputs(self):
        scripts = sorted(path.name for path in (self.root / 'etc/uci-defaults').iterdir())
        migration = '98-mp716-014-migration'
        self.assertLess(scripts.index('97-mp716-wireless-defaults'), scripts.index(migration))
        self.assertLess(scripts.index(migration), scripts.index('98-mp716-admin'))
        self.assertTrue((self.root / 'usr/share/mp716/stock-014-migration.uc').is_file())
        self.assertTrue((self.root / 'usr/share/mp716/stock-014-web.uc').is_file())
        self.assertFalse((self.root / 'etc/mp716-migration').exists())
        self.assertNotIn('mp716-migration/', (self.root / 'lib/upgrade/mp716-config.allow').read_text())

    def test_native_services_survive_boot_and_upgrade_configuration_retention(self):
        defaults = (self.root / 'etc/uci-defaults/98-mp716-admin').read_text()
        for service in ('mp716-admin', 'mp716-vpn', 'mp716-timefix', 'mp716-wifi-recover'):
            self.assertIn(f'/etc/init.d/{service} enable', defaults)
            self.assertIn(f'/etc/init.d/{service} start', defaults)
            self.assertTrue((self.root / 'etc/init.d' / service).is_file())
        rc_links = {
            'S18mp716-admin': '../init.d/mp716-admin',
            'S59mp716-vpn': '../init.d/mp716-vpn',
            'S98mp716-wifi-recover': '../init.d/mp716-wifi-recover',
            'S95mp716-sysupgrade': '../init.d/mp716-sysupgrade',
            'S99mp716-timefix': '../init.d/mp716-timefix',
            'S99mp716-cloud-report': '../init.d/mp716-cloud-report',
        }
        for link, target in rc_links.items():
            path = self.root / 'etc/rc.d' / link
            if os.name == 'nt':
                self.assertTrue(path.is_file(), link)
            else:
                self.assertTrue(path.is_symlink(), link)
                self.assertEqual(os.readlink(path), target)
        self.assertNotIn('mp716-cloud-report', defaults)
        cloud_config = (self.root / 'etc/config/mp716_cloud').read_text(encoding='ascii')
        self.assertIn("option enabled '1'", cloud_config)
        self.assertIn("option report_url 'https://vpn.x.cloudlink.hk/api/v1/router/report'", cloud_config)
        self.assertIn("option allow_trusted_tcp '0'", cloud_config)
        self.assertIn("option tcp_command_ack '0'", cloud_config)
        tick = (self.root / 'usr/share/mp716/admin-tick.uc').read_text(encoding='utf-8')
        self.assertIn('tick_system()', tick)
        self.assertIn('recovery_supervisor_tick()', tick)
        self.assertIn('warm_api_cache', tick)
        keep = (self.root / 'lib/upgrade/keep.d/mp716-admin').read_text()
        paths = keep.splitlines()
        self.assertIn('/etc/mp716-vpn/client.ovpn', paths)
        self.assertIn('/etc/mp716-admin/port-map.json', paths)
        self.assertFalse(any(path.endswith('/') or path.startswith('/www/') for path in paths))
        for name in ('flash-gate', 'platform', 'upgrade-policy', 'device.profile', 'upgrade.pub',
                     'production-release.sha256', 'recovery-policy'):
            self.assertIn(f'/etc/mp716-upgrade/{name}', keep)
        self.assertIn('/etc/mp716/allow-factory-recovery', paths)

    def test_root_and_legacy_entries_share_vue_assets_and_preserve_native_api(self):
        dist = Path(self.work.name) / 'dist'
        (dist / 'assets').mkdir(parents=True)
        html = b'<html><script src="/mp716/assets/app.js"></script></html>'
        (dist / 'index.html').write_bytes(html)
        (dist / 'assets/app.js').write_bytes(b'const api="/cgi-bin/mp716";')
        old_assets = self.root / 'www/mp716/assets'
        old_assets.mkdir(parents=True, exist_ok=True)
        (old_assets / 'old.js.map').write_text('old build output', encoding='utf-8')
        api = (self.root / 'www/cgi-bin/mp716').read_bytes()
        module.stage(SOURCE / 'web-input.zip', self.root, web_dist=dist)
        self.assertEqual((self.root / 'www/index.html').read_bytes(), html)
        self.assertEqual((self.root / 'www/mp716/index.html').read_bytes(), html)
        self.assertEqual((self.root / 'www/mp716/assets/app.js').read_bytes(),
                         (dist / 'assets/app.js').read_bytes())
        self.assertFalse((old_assets / 'old.js.map').exists())
        self.assertTrue((self.root / 'usr/share/mp716/firmware-verify-task.uc').is_file())
        self.assertEqual((self.root / 'www/cgi-bin/mp716').read_bytes(), api)

    @unittest.skipIf(os.name == 'nt', 'Windows does not preserve Unix executable mode bits')
    def test_hooks_and_services_are_executable(self):
        paths = list((self.root / 'usr/share/mp716').glob('*.sh'))
        paths += list((self.root / 'etc/init.d').glob('mp716-*'))
        for path in paths:
            with self.subTest(path=path):
                self.assertEqual(path.stat().st_mode & 0o777, 0o755)


if __name__ == '__main__':
    unittest.main()

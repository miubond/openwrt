import copy
import hashlib
import importlib.util
import io
import json
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location('stock_migration', ROOT / 'scripts/plan-stock-migration.py')
migration = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(migration)


def source_files():
    return {
        'network': """config interface lan
option ifname eth0.1
option ipaddr 192.168.199.1
option netmask 255.255.255.0
option macaddr 02:11:22:33:44:02
config interface wan
option ifname eth0.2
option proto dhcp
option macaddr 02:11:22:33:44:03
option mtu 1499
""",
        'system': """config mode mode
option wan_type wired
option opmode 0
config system system
option hostname MP716
config timeserver ntp
option enabled 1
list server time.example.test
""",
        'dhcp': """config dhcp lan
option start 1
option limit 254
option leasetime 7200
config host
option mac 02:11:22:33:55:66
option ip 192.168.199.50
option leasetime 0
""",
        'wireless': """config wifi-device radio0
option disabled 0
option channel 6
config wifi-iface radio0_0
option network lan
option mode ap
option ssid "Example AP"
option key "example-password"
option encryption psk-mixed+ccmp
option disabled 0
""",
        'upnpd': """config upnpd config
option enable_upnp 1
option enable_natpmp 1
option secure_mode 1
config perm_rule
option action allow
option ext_ports 1024-65535
config perm_rule
option action deny
option ext_ports 0-65535
""",
        'huayi_firewall': """config firewall remote
option remote_enable 1
option port 80
config firewall wanping
option wanping_en 0
""",
        'openvpn': """package openvpn
config openvpn unused
option enabled 0
""",
    }


def source():
    return {name: migration.parse_uci(text) for name, text in source_files().items()}


class StockMigrationTests(unittest.TestCase):
    def test_plan_preserves_wan_and_excludes_router_from_dhcp_pool(self):
        plan, report = migration.plan(source())
        self.assertEqual(plan['version'], 1)
        values = {change[1]: change[2] for change in plan['changes'] if change[0] == 'set'}
        self.assertEqual(values['network.wan.device'], 'eth0.2')
        self.assertEqual(values['network.wan.mtu'], '1499')
        self.assertEqual(values['dhcp.lan.start'], '2')
        self.assertEqual(values['dhcp.lan.limit'], '253')
        self.assertEqual(values['dhcp.mp716_stock_0.leasetime'], 'infinite')
        self.assertEqual(values['wireless.default_radio0.key'], 'example-password')
        self.assertEqual(values['upnpd.config.enabled'], '1')
        self.assertEqual(values['firewall.mp716_stock_http.dest_port'], '80')
        self.assertEqual(values['firewall.@rule[1].enabled'], '0')
        self.assertIn(['delete', 'network.lan.netmask'], plan['changes'])
        self.assertIn(['delete', 'system.ntp.server'], plan['changes'])
        self.assertIn(['add_list', 'system.ntp.server', 'time.example.test'], plan['changes'])
        self.assertNotIn('example-password', str(report))
        self.assertFalse(report['configuration_applied'])

    def test_factory_014_defaults_with_bridged_lan_ifname_and_omitted_wan_ifname_and_macs(self):
        configs = source()
        configs['network'][0]['options']['ifname'] = 'eth0.1 ra0'
        configs['network'][0]['options'].pop('macaddr', None)
        configs['network'][1]['options'].pop('ifname', None)
        configs['network'][1]['options'].pop('macaddr', None)
        configs['huayi_firewall'][0]['options']['remote_enable'] = '0'
        configs['huayi_firewall'][0]['options']['port'] = '8080'
        plan, _ = migration.plan(configs)
        values = {change[1]: change[2] for change in plan['changes'] if change[0] == 'set'}
        self.assertEqual(values['network.lan.ipaddr'], '192.168.199.1/24')
        self.assertEqual(values['network.lan.device'], 'br-lan')
        self.assertEqual(values['network.wan.device'], 'eth0.2')
        self.assertNotIn('network.lan.macaddr', values)
        self.assertNotIn('network.wan.macaddr', values)
        self.assertEqual(values['wireless.default_radio0.ssid'], 'Example AP')

    def test_open_wifi_without_key_is_migrated(self):
        configs = source()
        configs['wireless'][1]['options']['encryption'] = 'none'
        configs['wireless'][1]['options'].pop('key', None)
        plan, _ = migration.plan(configs)
        values = {change[1]: change[2] for change in plan['changes'] if change[0] == 'set'}
        self.assertEqual(values['wireless.default_radio0.encryption'], 'none')
        self.assertNotIn('wireless.default_radio0.key', values)

    def test_active_unsupported_vpn_blocks_plan(self):
        configs = source()
        configs['openvpn'][0]['options']['enabled'] = '1'
        with self.assertRaisesRegex(ValueError, 'openvpn'):
            migration.plan(configs)

    def test_unmeasured_topology_is_not_silently_converted(self):
        configs = source()
        configs['network'][1]['options']['proto'] = 'pppoe'
        with self.assertRaisesRegex(ValueError, 'DHCP WAN'):
            migration.plan(configs)

    def test_wifi_quotes_are_data_and_control_characters_are_rejected(self):
        configs = source()
        value = "AP 'quoted' $(echo test);"
        configs['wireless'][1]['options']['ssid'] = value
        plan, _ = migration.plan(configs)
        self.assertIn(['set', 'wireless.default_radio0.ssid', value], plan['changes'])
        configs['wireless'][1]['options']['key'] = 'example\ncommit firewall'
        with self.assertRaisesRegex(ValueError, 'Control characters'):
            migration.plan(configs)

    def test_nonstandard_upnp_rule_layout_requires_review(self):
        configs = source()
        configs['upnpd'].append(copy.deepcopy(configs['upnpd'][-1]))
        with self.assertRaisesRegex(ValueError, 'permission rule'):
            migration.plan(configs)

    def test_generated_archive_contains_only_private_configuration_data(self):
        root_hash = '$6$example$' + ('a' * 86)
        with tempfile.TemporaryDirectory() as directory:
            backup = Path(directory) / 'backup.tar.gz'
            output = Path(directory) / 'migration'
            contents = {'etc/config/' + name: data for name, data in source_files().items()}
            contents['etc/shadow'] = f'root:{root_hash}:0:0:99999:7:::\n'
            contents['etc/uci-defaults/99-ignored'] = '#!/bin/sh\nexit 23\n'
            with tarfile.open(backup, 'w:gz') as archive:
                for name, data in contents.items():
                    body = data.encode()
                    member = tarfile.TarInfo(name)
                    member.size = len(body)
                    archive.addfile(member, io.BytesIO(body))

            result = subprocess.run([sys.executable, '-B', str(ROOT / 'scripts/plan-stock-migration.py'),
                                     str(backup), '--output', str(output)],
                                    check=True, capture_output=True, text=True)
            expected = {
                'etc/mp716-migration/migration.json': (output / 'migration.json').read_bytes(),
                'etc/mp716-migration/root-password.hash': (root_hash + '\n').encode(),
            }
            archive_path = output / 'mp716-stock-014-migration.tar.gz'
            with tarfile.open(archive_path, 'r:gz') as archive:
                self.assertEqual(archive.getnames(), list(expected))
                for member in archive:
                    self.assertTrue(member.isfile())
                    self.assertEqual((member.mode, member.uid, member.gid), (0o600, 0, 0))
                    self.assertEqual(archive.extractfile(member).read(), expected[member.name])

            plan, _ = migration.plan(source())
            self.assertEqual(json.loads(expected['etc/mp716-migration/migration.json']), plan)
            self.assertNotIn(root_hash, result.stdout)
            self.assertNotIn('example-password', result.stdout)
            self.assertEqual(json.loads(result.stdout)['migration_archive_sha256'],
                             hashlib.sha256(archive_path.read_bytes()).hexdigest())

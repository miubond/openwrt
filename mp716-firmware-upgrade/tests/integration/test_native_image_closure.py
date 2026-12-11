"""Reject incomplete final-image listings without starting target services."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
BASH = shutil.which('bash') or (r'D:\Program Files\Git\bin\bash.exe' if os.name == 'nt' else None)
SOURCE = (ROOT / 'scripts/check-native-rootfs.sh').read_text()
CONTRACT = SOURCE.split('# BEGIN NATIVE ROOTFS CLOSURE\n', 1)[1].split('# END NATIVE ROOTFS CLOSURE', 1)[0]


def shell_path(path):
    path = path.resolve().as_posix()
    return '/' + path[0].lower() + path[2:] if len(path) > 1 and path[1] == ':' else path


@unittest.skipUnless(BASH and Path(BASH).is_file(), 'bash not available')
class NativeImageClosureTests(unittest.TestCase):
    def check_listing(self, mutation='', prefix='', compression=''):
        (ROOT / 'build').mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(prefix='image-closure-', dir=ROOT / 'build') as directory:
            harness_path = Path(directory) / 'run-check.sh'
            harness = '#!/usr/bin/env bash\nset -eu\n' + CONTRACT + r'''
listing="$TEST_DIR/listing"
for entry in "${native_entries[@]}"; do printf '%s%s\n' "$TEST_PREFIX" "$entry"; done > "$listing"
printf '%susr/lib/pppd/2.5.2/pppoe.so\n' "$TEST_PREFIX" >> "$listing"
for module in cfg80211 mac80211 mt76 mt7603e ppp_generic pppox pppoe tun wireguard \
 ehci-hcd ehci-platform ohci-hcd ohci-platform usbnet qmi_wwan cdc-wdm \
 usbserial usb_wwan option cdc-acm; do
 printf '%slib/modules/6.12.112/%s.ko%s\n' "$TEST_PREFIX" "$module" "$TEST_COMPRESSION" >> "$listing"
done
# Stock init scripts are retained for inspection; their rc.d links are forbidden.
printf '%setc/init.d/openvpn\n' "$TEST_PREFIX" >> "$listing"
''' + mutation + '\ncheck_native_rootfs "$listing" "$TEST_PREFIX"\n'
            harness_path.write_text(harness, encoding='utf-8', newline='\n')
            env = {**os.environ, 'TEST_DIR': shell_path(Path(directory)),
                   'TEST_PREFIX': prefix, 'TEST_COMPRESSION': compression}
            return subprocess.run([BASH, shell_path(harness_path)], env=env, text=True, capture_output=True)

    def test_complete_ram_and_lan_listings_pass_the_same_contract(self):
        for prefix, compression in [('', ''), ('squashfs-root/', '.zst')]:
            with self.subTest(prefix=prefix):
                result = self.check_listing(prefix=prefix, compression=compression)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_directory_mode_gate_follows_openwrt_var_symlink(self):
        directories = ('bin', 'etc', 'etc/config', 'etc/init.d', 'etc/rc.d', 'lib', 'sbin', 'usr',
                       'usr/bin', 'usr/sbin', 'usr/share', 'usr/share/mp716', 'www', 'www/cgi-bin', 'www/mp716')
        executables = ('bin/busybox', 'usr/bin/ucode', 'usr/sbin/wpad', 'usr/sbin/dnsmasq',
                       'usr/sbin/uhttpd', 'usr/sbin/mp716-cloud-agent', 'www/cgi-bin/mp716')
        readable = ('www/index.html', 'www/mp716/index.html', 'usr/share/mp716/cloud-report.uc', 'etc/mp716-build.version')
        with tempfile.TemporaryDirectory() as directory:
            listing = Path(directory) / 'modes.txt'
            for prefix in ('', 'squashfs-root/'):
                root = prefix.rstrip('/') or '.'
                rows = [f'drwxr-xr-x root/root 0 {prefix}{path}' for path in directories]
                rows += [f'-rwxr-xr-x root/root 0 {prefix}{path}' for path in executables]
                rows += [f'-rw-r--r-- root/root 0 {prefix}{path}' for path in readable]
                root_row = f'drwxr-xr-x root/root 0 {root}'
                for target, mode, root_entries, result in (
                    ('tmp', 'drwxrwxrwt', [root_row], 0),
                    ('/tmp', 'drwx-----T', [root_row], 1),
                    ('etc', 'drwxrwxrwt', [root_row], 1),
                    ('tmp', 'drwxrwxrwt', [], int(bool(prefix))),
                    ('tmp', 'drwxrwxrwt', [f'drwx------ root/root 0 {root}'], 1),
                    ('tmp', 'drwxrwxrwt', [f'lrwxrwxrwx root/root 0 {root} -> tmp'], 1),
                ):
                    with self.subTest(prefix=prefix, target=target, mode=mode, root_entries=root_entries):
                        listing.write_text('\n'.join(root_entries + rows + [f'lrwxrwxrwx root/root 0 {prefix}var -> {target}',
                                                            f'{mode} root/root 0 {prefix}tmp']) + '\n')
                        env = {**os.environ, 'TEST_LISTING': shell_path(listing), 'TEST_PREFIX': prefix}
                        script = listing.parent / f'check-access-{prefix.replace("/", "_")}.sh'
                        script.write_text(
                            '#!/usr/bin/env bash\nset -eu\n' + CONTRACT +
                            '\ncheck_native_rootfs_access "$TEST_LISTING" "$TEST_PREFIX"\n',
                            encoding='utf-8',
                            newline='\n',
                        )
                        check = subprocess.run([BASH, shell_path(script)], env=env, text=True, capture_output=True)
                        self.assertEqual(check.returncode, result, check.stderr)

    def test_missing_native_runtime_module_is_rejected(self):
        result = self.check_listing(r'''sed -i '/usr\/share\/mp716\/apply-task.uc$/d' "$listing"''')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('apply-task.uc', result.stderr)

    def test_wireless_data_paths_are_required_with_driver_debugfs_disabled(self):
        for pattern in ('mac80211[.]ko', 'mt7603e[.]ko', 'usr/sbin/iw'):
            with self.subTest(pattern=pattern):
                result = self.check_listing(f"sed -i '\\|/{pattern}$|d' \"$listing\"", prefix='squashfs-root/')
                self.assertNotEqual(result.returncode, 0, result.stderr)
                self.assertIn('Missing native rootfs', result.stderr)

    def test_pppd_without_its_wired_pppoe_plugin_is_rejected(self):
        result = self.check_listing(r'''sed -i '/\/pppoe.so$/d' "$listing"''')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('pppoe', result.stderr)

    def test_old_vpn_runtimes_cannot_reenter_via_stale_imagebuilder(self):
        for name in ['usr/lib/ipsec/charon', 'usr/sbin/xl2tpd', 'lib/modules/6.12.112/pptp.ko.zst']:
            with self.subTest(name=name):
                result = self.check_listing(f'''printf '%s{name}\\n' "$TEST_PREFIX" >> "$listing"''',
                                            prefix='squashfs-root/')
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('Removed PPTP, L2TP or IPsec', result.stderr)

    def test_retained_vpn_runtime_is_required(self):
        for name in ('openvpn', 'wg', 'tun.ko', 'wireguard.ko'):
            with self.subTest(name=name):
                result = self.check_listing(f'''sed -i '\\|/{name}$|d' "$listing"''')
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('Missing native rootfs', result.stderr)

    def test_missing_usb_host_controller_support_is_rejected(self):
        for module in ('ehci-platform', 'ohci-platform'):
            with self.subTest(module=module):
                result = self.check_listing(f"sed -i '/{module}\\.ko$/d' \"$listing\"")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(module, result.stderr)

    def test_missing_modem_identity_support_is_rejected(self):
        for path in ('sbin/uqmi', 'lib/netifd/proto/qmi.sh', 'lib/netifd/proto/wwan.sh'):
            with self.subTest(path=path):
                result = self.check_listing(f"sed -i '\\@{path}$@d' \"$listing\"")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(path, result.stderr)
        for module in ('usbnet', 'qmi_wwan', 'cdc-wdm', 'usbserial', 'usb_wwan', 'option', 'cdc-acm'):
            with self.subTest(module=module):
                result = self.check_listing(f"sed -i '/\\/{module}\\.ko\\.zst$/d' \"$listing\"",
                                            prefix='squashfs-root/', compression='.zst')
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(module, result.stderr)

    def test_stock_vpn_start_and_stop_links_are_rejected_in_both_images(self):
        for prefix in ['', 'squashfs-root/']:
            for link in ['S60pptpd', 'S60xl2tpd', 'S90openvpn', 'S90ipsec', 'K10ipsec']:
                with self.subTest(prefix=prefix, link=link):
                    result = self.check_listing(f"printf '%setc/rc.d/{link}\\n' \"$TEST_PREFIX\" >> \"$listing\"", prefix)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn('autostart conflicts', result.stderr)

    def test_missing_managed_service_start_link_is_rejected(self):
        result = self.check_listing(r'''sed -i '/\/S59mp716-vpn$/d' "$listing"''')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('S59mp716-vpn', result.stderr)


if __name__ == '__main__':
    unittest.main()

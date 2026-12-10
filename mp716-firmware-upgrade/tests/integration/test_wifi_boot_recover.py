import os
import shlex
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[2] / 'integration/ram-web/wifi-recover.sh'
SHELL = shutil.which('sh')

# Stubs keep hardware, persistent files, and the boot delay out of the test.
DEVICES = r'''
cat() { echo yunxm,mp716; }
sleep() {
    cpu_ticks=$((cpu_ticks + 100))
    cpu_idle=$((cpu_idle + CPU_IDLE_STEP))
    printf 'cpu %s 0 0 %s 0 0 0 0 0 0\n' "$((cpu_ticks - cpu_idle))" "$cpu_idle" > "$CPU_STATS"
}
logger() { :; }
wifi() { printf '%s\n' "$*"; }
uci() {
    case "$3" in
        wireless.radio0) echo wifi-device ;;
        wireless.default_radio0) echo wifi-iface ;;
        wireless.radio0.disabled) echo "$RADIO_DISABLED" ;;
        *) echo 0 ;;
    esac
}
ubus() {
    case "$4.$5" in
        hostapd.phy0-ap0.get_status) echo "$AP_STATUS" ;;
        hostapd.phy0-ap0.get_clients) echo "$AP_CLIENTS" ;;
        network.wireless.status) echo radio ;;
        *) return 1 ;;
    esac
}
jsonfilter() {
    case "$4" in
        @.radio0.up) echo true ;;
        @.status) printf '%s\n' "$2" ;;
    esac
}
ucode() {
    case "$(command cat)" in
        '{"clients":{}}') return 0 ;;
        '{"clients":{"client":{}}}') return 1 ;;
        *) return 2 ;;
    esac
}
logread() { printf '%s\n' "$BOOT_LOG"; }
'''

START_FAILURE = 'hostapd: hostapd.add_iface failed for phy phy0 ifname=phy0-ap0'
PHY_FAILURE = 'netifd: radio0 (4276): wifi-scripts: Bug: PHY is undefined for device'
AP_ENABLED = 'hostapd: phy0-ap0: AP-ENABLED'
BEACON_ERROR = 'hostapd: nl80211: nl80211_recv_beacons->nl_recvmsgs failed: -5'


@unittest.skipUnless(SHELL, 'Wi-Fi boot recovery needs a POSIX shell')
class WifiBootRecoverTests(unittest.TestCase):
    def test_native_upgrade_does_not_reset_wireless_defaults(self):
        defaults = SCRIPT.with_name('97-mp716-wireless-defaults').read_text()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            marker = root / 'wireless-restored'
            marker.touch()
            script = defaults.replace('. /lib/functions.sh', 'board_name() { echo yunxm,mp716; }')
            script = script.replace('/etc/mp716-upgrade/wireless-restored', shlex.quote(marker.as_posix()))
            script = script.replace('uci ', 'unexpected_uci ').replace('/sbin/wifi', 'unexpected_wifi')
            trap = 'unexpected_uci() { printf "unexpected uci\n" >&2; }; unexpected_wifi() { printf "unexpected wifi\n" >&2; }'
            result = subprocess.run([SHELL], input=(trap + '\n' + script).encode(), capture_output=True, check=True)
            self.assertEqual(result.stderr, b'')
            self.assertFalse(marker.exists())

    def test_only_the_failed_idle_ap_is_restarted(self):
        failing_boot = '\n'.join([START_FAILURE, AP_ENABLED])
        cases = {
            'failure': (failing_boot, '{}', 'ENABLED', '0', ['down radio0', 'up radio0']),
            'phy_lookup_failed': (PHY_FAILURE + '\n' + AP_ENABLED, '{}', 'ENABLED', '0', ['down radio0', 'up radio0']),
            'newer_ap_clean': (failing_boot + '\n' + AP_ENABLED, '{}', 'ENABLED', '0', []),
            'healthy': (AP_ENABLED, '{}', 'ENABLED', '0', []),
            'beacon_error': (AP_ENABLED + '\n' + BEACON_ERROR, '{}', 'ENABLED', '0', ['down radio0', 'up radio0']),
            'beacon_error_then_enabled': (AP_ENABLED + '\n' + BEACON_ERROR + '\n' + AP_ENABLED,
                                          '{}', 'ENABLED', '0', ['down radio0', 'up radio0']),
            'clean_cycle_after_beacon_error': (AP_ENABLED + '\n' + BEACON_ERROR + '\n' + AP_ENABLED + '\n' + AP_ENABLED,
                                               '{}', 'ENABLED', '0', []),
            'has_clients': (failing_boot, '{"client":{}}', 'ENABLED', '0', []),
            'clients_unknown': (failing_boot, '', 'ENABLED', '0', []),
            'still_starting': (failing_boot, '{}', 'COUNTRY_UPDATE', '0', []),
            'disabled': (failing_boot, '{}', 'ENABLED', '1', []),
        }
        cases['cpu_busy'] = (failing_boot, '{}', 'ENABLED', '0', [])
        with tempfile.TemporaryDirectory() as tmp:
            cpu_stats = (Path(tmp) / 'stat').as_posix()
            script = SCRIPT.read_text().replace('/sbin/wifi', 'wifi').replace('/usr/bin/ucode', 'ucode')
            script = script.replace('"$poll" -lt 84', '"$poll" -lt 8')
            script = script.replace('/proc/stat', shlex.quote(cpu_stats)).replace('$(awk -F:', '$(mock_root -F:', 1)
            script = (DEVICES + '\nmock_root() { echo configured; }\n' + script).encode()
            for name, (log, clients, status, disabled, expected) in cases.items():
                with self.subTest(name=name):
                    result = subprocess.run(
                        [SHELL], input=script, capture_output=True, check=True, timeout=20,
                        env={**os.environ, 'BOOT_LOG': log, 'CPU_STATS': cpu_stats,
                             'CPU_IDLE_STEP': '0' if name == 'cpu_busy' else '90',
                             'AP_CLIENTS': '{"clients":' + clients + '}' if clients else '{}',
                             'AP_STATUS': status, 'RADIO_DISABLED': disabled},
                    )
                    self.assertEqual(result.stdout.decode().splitlines(), expected)

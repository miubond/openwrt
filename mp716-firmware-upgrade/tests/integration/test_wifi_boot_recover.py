import os
import shutil
import subprocess
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[2] / 'integration/ram-web/wifi-recover.sh'
SHELL = shutil.which('sh')

# Stubs keep hardware, persistent files, and the boot delay out of the test.
DEVICES = r'''
cat() { echo yunxm,mp716; }
sleep() { :; }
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
        @.status|@.clients) printf '%s\n' "$2" ;;
    esac
}
logread() { printf '%s\n' "$BOOT_LOG"; }
'''

START_FAILURE = 'hostapd: hostapd.add_iface failed for phy phy0 ifname=phy0-ap0'
AP_ENABLED = 'hostapd: phy0-ap0: AP-ENABLED'
BEACON_ERROR = 'hostapd: nl80211: nl80211_recv_beacons->nl_recvmsgs failed: -5'


@unittest.skipUnless(SHELL, 'Wi-Fi boot recovery needs a POSIX shell')
class WifiBootRecoverTests(unittest.TestCase):
    def test_only_the_failed_idle_ap_is_restarted(self):
        failing_boot = '\n'.join([START_FAILURE, AP_ENABLED, BEACON_ERROR])
        cases = {
            'failure': (failing_boot, '{}', 'ENABLED', '0', ['down radio0', 'up radio0']),
            'healthy': (AP_ENABLED, '{}', 'ENABLED', '0', []),
            'beacon_error_only': (AP_ENABLED + '\n' + BEACON_ERROR, '{}', 'ENABLED', '0', []),
            'has_clients': (failing_boot, '{"client":{}}', 'ENABLED', '0', []),
            'clients_unknown': (failing_boot, '', 'ENABLED', '0', []),
            'still_starting': (failing_boot, '{}', 'COUNTRY_UPDATE', '0', []),
            'disabled': (failing_boot, '{}', 'ENABLED', '1', []),
        }
        script = SCRIPT.read_text().replace('/sbin/wifi', 'wifi').replace('"$poll" -lt 84', '"$poll" -lt 8').replace(
            '$(awk -F:', '$(mock_root -F:', 1
        )
        script = (DEVICES + '\nmock_root() { echo configured; }\n' + script).encode()
        for name, (log, clients, status, disabled, expected) in cases.items():
            with self.subTest(name=name):
                result = subprocess.run(
                    [SHELL], input=script, capture_output=True, check=True, timeout=20,
                    env={**os.environ, 'BOOT_LOG': log, 'AP_CLIENTS': clients,
                         'AP_STATUS': status, 'RADIO_DISABLED': disabled},
                )
                self.assertEqual(result.stdout.decode().splitlines(), expected)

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
cat() {
    case "$1" in
        /tmp/sysinfo/board_name) echo yunxm,mp716 ;;
        */statistics/tx_packets) printf '%s\n' "$TX_PACKETS" ;;
        *) command cat "$@" ;;
    esac
}
sleep() { :; }
logger() { :; }
wifi() {
    printf '%s\n' "$*"
    if [ "$1" = up ] && [ "$RECOVER_BEACON" = yes ]; then
        BOOT_LOG="$BOOT_LOG
hostapd: phy0-ap0: AP-DISABLED
hostapd: phy0-ap0: AP-ENABLED"
    fi
}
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
        hostapd.) echo hostapd ;;
        *) return 1 ;;
    esac
}
jsonfilter() {
    case "$4" in
        @.radio0.up) echo "$RADIO_UP" ;;
        @.radio0.retry_setup_failed) echo "$SETUP_FAILED" ;;
        @.radio0.pending) echo "$PENDING" ;;
        @.status) printf '%s\n' "$2" ;;
        @.clients) printf '%s\n' "$2" ;;
    esac
}
logread() { printf '%s\n' "$BOOT_LOG"; }
'''

AP_ENABLED = 'hostapd: phy0-ap0: AP-ENABLED'
AP_DISABLED = 'hostapd: phy0-ap0: AP-DISABLED'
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

    def run_recovery(self, **overrides):
        script = SCRIPT.read_text().replace('/sbin/wifi', 'wifi')
        script = script.replace('"$poll" -lt 84', '"$poll" -lt 8')
        script = script.replace('[ -e /sys/class/ieee80211/phy0/index ]', 'true')
        script = script.replace('$(awk -F:', '$(mock_root -F:', 1)
        script = (DEVICES + '\nmock_root() { echo configured; }\n' + script).encode()
        env = {**os.environ, 'RADIO_UP': 'true', 'SETUP_FAILED': 'false', 'PENDING': 'false',
               'AP_CLIENTS': '{}', 'AP_STATUS': 'ENABLED', 'RADIO_DISABLED': '0',
               'TX_PACKETS': '0', 'BOOT_LOG': AP_ENABLED + '\n' + BEACON_ERROR,
               'RECOVER_BEACON': 'yes', **overrides}
        result = subprocess.run([SHELL], input=script, capture_output=True, timeout=20, env=env)
        return result.returncode, result.stdout.decode().splitlines()

    def test_only_the_idle_ap_with_current_beacon_failure_is_restarted(self):
        cases = {
            'beacon_error': ({}, ['down radio0', 'up radio0']),
            'beacon_error_before_enable': ({'BOOT_LOG': BEACON_ERROR + '\n' + AP_ENABLED},
                                           ['down radio0', 'up radio0']),
            'clean_restart': ({'BOOT_LOG': '\n'.join([BEACON_ERROR, AP_DISABLED, AP_ENABLED])}, []),
            'healthy_idle': ({'BOOT_LOG': AP_ENABLED}, []),
            'has_clients': ({'AP_CLIENTS': '{"client":{}}'}, []),
            'clients_unknown': ({'AP_CLIENTS': ''}, []),
            'tx_counter_missing': ({'TX_PACKETS': ''}, []),
            'tx_packets_present': ({'TX_PACKETS': '25'}, []),
            'still_starting': ({'AP_STATUS': 'COUNTRY_UPDATE'}, []),
            'disabled': ({'RADIO_DISABLED': '1'}, []),
        }
        for name, (env, expected) in cases.items():
            with self.subTest(name=name):
                self.assertEqual(self.run_recovery(**env), (0, expected))
        self.assertEqual(self.run_recovery(RECOVER_BEACON='no'), (1, ['down radio0', 'up radio0']))

    def test_netifd_setup_failure_keeps_its_retry_limit(self):
        self.assertEqual(self.run_recovery(RADIO_UP='false', SETUP_FAILED='true'),
                         (1, ['up radio0', 'up radio0']))
        self.assertEqual(self.run_recovery(RADIO_UP='false', SETUP_FAILED='true', PENDING='true'), (0, []))

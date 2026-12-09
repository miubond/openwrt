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
    if [ "$3" = list ]; then echo hostapd; return; fi
    case "$4.$5" in
        hostapd.phy0-ap0.get_status) echo "$AP_STATUS" ;;
        hostapd.phy0-ap0.get_clients) echo "$AP_CLIENTS" ;;
        network.wireless.status) echo radio ;;
        *) return 1 ;;
    esac
}
jsonfilter() {
    case "$4" in
        @.radio0.up) echo "$RADIO_UP" ;;
        @.radio0.retry_setup_failed) echo "$SETUP_FAILED" ;;
        @.radio0.pending) echo false ;;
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

    def test_retries_only_a_current_setup_failure(self):
        stale_log = "\n".join([START_FAILURE, AP_ENABLED, BEACON_ERROR])
        cases = {
            "recovered": ("true", "true", "ENABLED", "0", []),
            "still_starting": ("true", "true", "COUNTRY_UPDATE", "0", []),
            "current_failure": ("false", "true", "", "0", ["up radio0", "up radio0"]),
            "no_setup_failure": ("false", "false", "", "0", []),
            "disabled": ("false", "true", "", "1", []),
        }
        with tempfile.TemporaryDirectory() as tmp:
            phy = Path(tmp) / "index"
            phy.touch()
            script = SCRIPT.read_text().replace("/sbin/wifi", "wifi")
            script = script.replace('"$poll" -lt 84', '"$poll" -lt 8')
            script = script.replace("/sys/class/ieee80211/phy0/index", shlex.quote(phy.as_posix()))
            script = script.replace("$(awk -F:", "$(mock_root -F:", 1)
            stubs = DEVICES + "\nmock_root() { echo configured; }\nsleep() { :; }\n"
            for name, (up, failed, ap, disabled, expected) in cases.items():
                with self.subTest(name=name):
                    proc = subprocess.run(
                        [SHELL], input=(stubs + script).encode(), capture_output=True,
                        timeout=20,
                        env={**os.environ, "BOOT_LOG": stale_log, "RADIO_UP": up,
                             "SETUP_FAILED": failed, "AP_STATUS": ap,
                             "RADIO_DISABLED": disabled},
                    )
                    self.assertEqual(proc.returncode, 1 if name == "current_failure" else 0)
                    self.assertEqual(proc.stdout.decode().splitlines(), expected)

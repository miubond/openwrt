"""Run the real pinned JSON parser; stub only service/network/mount effects."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / 'integration/ram-web/mp716-vpn.init'
BASH = shutil.which('bash') or (r'D:\Program Files\Git\bin\bash.exe' if os.name == 'nt' else None)
def jsonfilter_tool():
    configured = os.environ.get('JSONFILTER')
    if configured:
        return shutil.which(configured) or (configured if Path(configured).is_file() else None)
    found = shutil.which('jsonfilter')
    if found:
        return found
    for path in (ROOT/'build/jsonfilter-host/jsonfilter.exe', ROOT/'build/host-tools/jsonfilter'):
        if path.is_file():
            return str(path)
    return None


def shell_path(path):
    value=Path(path).resolve().as_posix()
    return '/'+value[0].lower()+value[2:] if len(value)>1 and value[1]==':' else value


class VpnServiceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.jsonfilter = jsonfilter_tool()
        strict = os.environ.get('CI','').lower() == 'true' or os.environ.get('MP716_REQUIRE_JSONFILTER') == '1'
        if not BASH or not Path(BASH).is_file() or not cls.jsonfilter:
            message='Real jsonfilter and bash are required; set JSONFILTER (see tests/README-jsonfilter.md)'
            if strict:
                raise RuntimeError(message)
            raise unittest.SkipTest(message)

    def exercise(self, new_plan, old_plan=None, renderer_status=0):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            rt = work / "run"
            rt.mkdir()
            if old_plan is not None:
                (rt / "services.json").write_text(old_plan, encoding="utf-8")
            (work / "new.json").write_text(new_plan, encoding="utf-8")
            source = SOURCE.read_text().replace("/usr/bin/jsonfilter", '"$REAL_JSONFILTER"')
            source = source.replace("/usr/bin/ucode", "mock_render")
            source = source.replace("/bin/ubus", "mock_ubus").replace("/etc/init.d/firewall", "mock_firewall")
            (work / "service.sh").write_text(source, encoding="utf-8", newline="\n")
            harness = r"""
set -eu
. "$STAGE/service.sh"
runtime="$STAGE/run"
log() { echo "$*" >> "$STAGE/events"; }
mock_render() {
    log render
    [ "$RENDER_STATUS" = 0 ] || return "$RENDER_STATUS"
    cp "$STAGE/new.json" "$runtime/services.json"
}
mock_ubus() { log "ubus $*"; }
mock_firewall() { log "firewall $*"; }
sleep() { :; }
procd_open_instance() { log "instance $*"; }
procd_set_param() { log "param $*"; }
procd_close_instance() { log close; }
ret=0
start_service || ret=$?
wait
exit "$ret"
"""
            result = subprocess.run([BASH, "-c", harness], capture_output=True, text=True,
                                    env={**os.environ, "STAGE": shell_path(work),
                                         "REAL_JSONFILTER": shell_path(self.jsonfilter),
                                         "RENDER_STATUS": str(renderer_status)})
            events = work / "events"
            return result.returncode, events.read_text().splitlines() if events.exists() else []

    def test_openvpn_is_the_only_registered_service(self):
        old = json.dumps({"pptp": True, "l2tp": True, "ipsec": True, "openvpn": False})
        code, events = self.exercise('{"openvpn":true}', old)
        self.assertEqual(code, 0)
        self.assertEqual([e for e in events if e.startswith("instance ")], ["instance openvpn"])
        self.assertIn("ubus call network reload", events)
        self.assertIn("firewall reload", events)
        self.assertTrue(any(e.startswith("param command /usr/sbin/openvpn --config ") for e in events))

    def test_old_enabled_tunnels_cannot_start_or_reload_disabled_service(self):
        legacy = '{"pptp":true,"l2tp":true,"ipsec":true,"openvpn":false,"chap":true}'
        for old in (None, legacy):
            with self.subTest(old=old):
                self.assertEqual(self.exercise(legacy, old), (0, ["render"]))

    def test_disabling_openvpn_reloads_firewall(self):
        code, events = self.exercise('{"openvpn":false}', '{"openvpn":true}')
        self.assertEqual(code, 0)
        self.assertIn("firewall reload", events)
        self.assertFalse(any(e.startswith("instance ") for e in events))

    def test_invalid_old_or_rendered_plan_fails_before_service_effects(self):
        for bad in ('{}', '[]', '{', 'null', '{"openvpn":"true"}', '{"openvpn":1}',
                    '{"openvpn":null}', '{"openvpn":{}}', '{"openvpn":true}junk',
                    '{"openvpn":true}\nnull', r'{"openvpn\u0000ignored":true}'):
            with self.subTest(bad=bad):
                self.assertNotEqual(self.exercise('{"openvpn":true}', bad)[0], 0)
                code, events = self.exercise(bad)
                self.assertNotEqual(code, 0)
                self.assertEqual(events, ["render"])

    def test_renderer_failure_never_starts_a_service(self):
        code, events = self.exercise('{"openvpn":true}', renderer_status=1)
        self.assertNotEqual(code, 0)
        self.assertEqual(events, ["render"])


if __name__ == "__main__":
    unittest.main()

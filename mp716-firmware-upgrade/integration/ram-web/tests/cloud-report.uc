// Host/device harness for cloud-report-lib pure helpers.
import {
	mac_ok, derive_imei, default_state, normalize_state, parse_response,
	build_report, report_json, traffic_after_delta, vpn_fields_present, boot_reset_serial,
	filter_command, vpn_url_allowed, vpn_connected,
} from '/usr/share/mp716/cloud-report-lib.uc';

let passed = [];
function assert(ok, name) {
	if (!ok) die('FAIL ' + name);
	push(passed, name);
}
function rejects(fn, needle, name) {
	let message = null;
	try { fn(); } catch (e) { message = e.message || sprintf('%s', e); }
	assert(message != null && (!needle || index(message, needle) >= 0), name + (message ? '' : ' (accepted)'));
}

assert(mac_ok('00:1c:a3:36:3c:f8') && !mac_ok('001ca3363cf8') && !mac_ok(''), 'mac_ok');
assert(derive_imei('00:1c:a3:36:3c:f8', '') == '001CA3363CF8', 'imei_from_mac');
assert(derive_imei('00:1c:a3:36:3c:f8', '860000000000001') == '860000000000001', 'imei_override');
assert(derive_imei('bad', '') == '', 'imei_bad_mac');

let st = normalize_state({ amound_end: '10', vpn_status: 2, serial_num: '3' });
assert(st.amound_end == 10 && st.vpn_status == 1 && st.serial_num == 3, 'normalize_state');

let body = build_report({
	IMEI: '001CA3363CF8', MAC: '00:1C:A3:36:3C:F8', amound_start: 1, amound_end: 2,
	ssid: 'MP716', key: 'cGFzcw==', hidden: 0, conn_cnt: 1, gateway_ipaddr: '192.168.199.1',
	limitspeed: 0, serial_num: 0, vpn_account: '', vpn_key: '', vpn_status: 0,
});
assert(body.IMEI == '001CA3363CF8' && body.amound_end == 2 && body.hidden == 0, 'build_report');
let js = report_json(body);
assert(index(js, '"IMEI":"001CA3363CF8"') >= 0 || index(js, '"IMEI": "001CA3363CF8"') >= 0, 'report_json');
rejects(() => build_report({}), 'IMEI', 'build_requires_imei');

let resp = parse_response('{"status":0,"nexttime":60}\n');
assert(resp.status == 0 && resp.nexttime == 60 && resp.command == null, 'parse_ok');
resp = parse_response('{"status":1,"nexttime":5,"command":{"ssid":"X","vpn_status":1}}');
assert(resp.status == 1 && resp.command.ssid == 'X' && vpn_fields_present(resp.command), 'parse_command');
rejects(() => parse_response(''), '空', 'parse_empty');
rejects(() => parse_response('{"nexttime":1}'), 'status', 'parse_missing_status');

let t0 = default_state();
t0.last_wan_bytes = 1024;
t0.amound_end = 5;
let t1 = traffic_after_delta(t0, 1024 + 2048);
assert(t1.amound_end == 7 && t1.last_wan_bytes == 3072, 'traffic_delta_kb');

let booted = boot_reset_serial({ amound_end: 99, serial_num: 7, vpn_status: 1, limitspeed: 1 });
assert(booted.serial_num == 0 && booted.amound_end == 99 && booted.vpn_status == 1 && booted.limitspeed == 1, 'boot_keeps_traffic_resets_serial');

let ignored = [];
let filtered = filter_command({ssid:'Cloud', hidden:0, reboot:'sh -c evil'}, (k) => push(ignored,k));
assert(filtered.ssid == 'Cloud' && filtered.hidden == 0 && length(keys(filtered)) == 2 && ignored[0] == 'reboot', 'command_whitelist');
assert(length(keys(filter_command({}))) == 0, 'missing_fields_stay_missing');
rejects(() => filter_command({vpn_status:2}), null, 'reject_invalid_vpn_switch');
rejects(() => filter_command({hidden:'1'}), null, 'reject_string_number');
rejects(() => filter_command({amound_end:-1}), null, 'reject_negative_counter');
rejects(() => filter_command({port:65536}), null, 'reject_invalid_port');
rejects(() => filter_command({server:'host;reboot'}), null, 'reject_server_injection');
rejects(() => parse_response('{"status":"0"}'), null, 'reject_string_status');
assert(vpn_url_allowed('https://vpn.example/conf', 'vpn.example'), 'allow_current_server');
assert(vpn_url_allowed('http://[2001:db8::1]:80/conf', '2001:db8::1'), 'allow_ipv6_server');
for (let url in ['file:///etc/shadow','http://evil.test/conf','http://vpn.example@evil.test/conf',
	'http://vpn.example.evil.test/conf','http://vpn.example/\nconf'])
	assert(!vpn_url_allowed(url,'vpn.example'), 'reject_url_'+url);
assert(!vpn_connected({up:true,latestHandshake:0,handshakeAgeSec:-1}), 'up_without_handshake_is_offline');
assert(vpn_connected({up:true,latestHandshake:100,handshakeAgeSec:180}), 'recent_handshake_is_online');
assert(!vpn_connected({up:true,latestHandshake:100,handshakeAgeSec:181}), 'stale_handshake_is_offline');
assert(!vpn_connected({up:false,latestHandshake:100,handshakeAgeSec:1}), 'down_with_handshake_is_offline');
let small = default_state();
for (let total in [256,512,768,1024]) small = traffic_after_delta(small,total);
assert(small.amound_end == 1 && small.traffic_remainder == 0, 'fractional_kb_is_not_lost');
small = boot_reset_serial({...small, amound_end:42, last_wan_bytes:999999});
small = traffic_after_delta(small,2048);
assert(small.amound_end == 44, 'reboot_keeps_counter_and_counts_new_boot_bytes');

print(sprintf('cloud-report tests passed: %d\n', length(passed)));

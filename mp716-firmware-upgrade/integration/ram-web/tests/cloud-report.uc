// Host/device harness for cloud-report-lib pure helpers.
import {
	mac_ok, default_state, normalize_state, bind_cloud_identity, bind_device_identity, bind_command_endpoint, parse_response,
	build_report, report_json, traffic_after_delta, limitspeed_scope, vpn_fields_present, boot_reset_serial,
	filter_command, filter_vpn_only_command, report_endpoint, configured_report_endpoint, migration_endpoint, report_imei, report_device_id, vpn_url_allowed, vpn_connected, wifi_key_reporting,
	wg_download_require_encrypted, wg_plaintext_conf, wg_enc_payload_valid, WG_ENC_PREFIX,
	stage_command_ack, complete_access_ack, reject_access_command, apply_pending_qos, terminal_cutoff_active, wan_tcp_input_allowed, wan_ssh_port, wan_web_endpoints, vpn_observation,
	ACCESS_COMMAND_FIELDS, wan_web_ports, root_password_set, shadow_with_root_hash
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

const fleet_report_url = 'https://vpn.x.cloudlink.hk/api/v1/router/report';
const same_host_port = 'https://vpn.x.cloudlink.hk:8443/api/v1/router/report';
const other_report_url = 'https://backup.example.test:8443/api/v1/router/report';
assert(configured_report_endpoint('tcp://vpn.x.cloudlink.hk:9527', false)?.url == fleet_report_url, 'legacy_fleet_config_uses_https');
assert(configured_report_endpoint(other_report_url, false)?.url == other_report_url, 'custom_https_config_preserved');
assert(!configured_report_endpoint('tcp://backup.example.test:9527', true), 'unrecognized_tcp_hostname_rejected');
assert(configured_report_endpoint('tcp://10.0.0.2:9527', true)?.transport == 'tcp', 'private_trusted_tcp_preserved');
assert(migration_endpoint(fleet_report_url, same_host_port, null)?.port == 8443, 'endpoint_migration_same_tls_host');
assert(!migration_endpoint(fleet_report_url, other_report_url, null), 'endpoint_migration_rejects_unapproved_origin');
assert(migration_endpoint(fleet_report_url, other_report_url, [other_report_url])?.port == 8443, 'endpoint_migration_accepts_local_allowlist');
assert(!migration_endpoint(fleet_report_url, 'http://backup.example.test/api/v1/router/telemetry', [other_report_url]), 'endpoint_migration_rejects_plaintext');
assert(!migration_endpoint(fleet_report_url, 'https://backup.example.test/api/v1/router/report', [other_report_url]), 'endpoint_migration_checks_port');
assert(filter_command({ report_url: same_host_port }).report_url == same_host_port, 'report_url_command_is_validated');
let vpn_cutoff = filter_vpn_only_command(filter_command({ limitspeed: 1, vpn_status: 0, ssid: 'other', client_max: 10 }));
assert(vpn_cutoff.limitspeed == 1 && vpn_cutoff.vpn_status == 0 && length(keys(vpn_cutoff)) == 2, 'vpn_only_allows_cutoff_and_vpn_disable');
let vpn_restore = filter_vpn_only_command(filter_command({ limitspeed: 0, vpn_status: 1 }));
assert(vpn_restore.limitspeed === 0 && vpn_restore.vpn_status == 1, 'vpn_only_allows_restore_and_vpn_enable');
assert(length(keys(filter_vpn_only_command(filter_command({ limitspeed: 512 })))) == 0, 'vpn_only_still_rejects_rate_limiting');
const cutoff_chain = 'table inet mp716_cloud_limit {\n chain forward {\n'
	+ '  type filter hook forward priority -10; policy accept;\n'
	+ '  iifname "br-lan" oifname != "br-lan" counter packets 1 bytes 128 drop\n'
	+ '  iifname != "br-lan" oifname "br-lan" counter packets 0 bytes 0 drop\n'
	+ ' }\n}\n';
assert(terminal_cutoff_active(() => ({ code: 0, output: cutoff_chain })), 'active_cutoff_requires_both_forward_rules');
assert(!terminal_cutoff_active(() => ({ code: 1, output: cutoff_chain })), 'failed_rules_query_does_not_show_cutoff');
let incomplete_chain = replace(cutoff_chain, /iifname !=.+drop/, '');
assert(!terminal_cutoff_active(() => ({ code: 0, output: incomplete_chain })), 'incomplete_cutoff_does_not_show_active');
let policy_state = { ...default_state(), command_ack: 10, pending_command: { limitspeed: 1 } };
stage_command_ack(policy_state, 11);
rejects(() => apply_pending_qos(policy_state, () => die('rule verification failed')), 'rule verification failed', 'failed_cutoff_application');
assert(policy_state.command_ack == 10 && policy_state.limitspeed == 0 && policy_state.pending_qos_ack == 11,
	'failed_cutoff_keeps_prior_ack_and_policy');
policy_state = boot_reset_serial(normalize_state(policy_state));
apply_pending_qos(policy_state, (value) => assert(value === 1, 'retries_pending_cutoff_after_boot'));
assert(policy_state.command_ack == 11 && policy_state.limitspeed == 1 && policy_state.pending_qos_ack == 0,
	'cutoff_ack_follows_verification');
policy_state.pending_command = { limitspeed: 0 };
stage_command_ack(policy_state, 12);
assert(policy_state.command_ack == 11 && policy_state.pending_qos_ack == 12, 'restore_also_defers_ack');
apply_pending_qos(policy_state, (value) => assert(value === 0, 'applies_pending_restore'));
assert(policy_state.command_ack == 12 && policy_state.limitspeed == 0, 'restore_ack_follows_table_removal');
policy_state.pending_command = { limitspeed: 1 };
stage_command_ack(policy_state, 13);
bind_command_endpoint(policy_state, other_report_url);
assert(policy_state.pending_qos_ack == 0, 'endpoint_change_discards_pending_qos_ack');
let access_state = { ...default_state(), command_ack: 10,
	pending_command: { admin_password_hash: '$fixture', wan_ssh: 1, limitspeed: 1 } };
stage_command_ack(access_state, 11);
apply_pending_qos(access_state, (value) => assert(value === 1, 'mixed_access_batch_applies_qos'));
delete access_state.pending_command.limitspeed;
assert(access_state.pending_access_ack == 11 && access_state.command_ack == 10 && !complete_access_ack(access_state),
	'qos_does_not_ack_a_failed_management_batch');
delete access_state.pending_command.admin_password_hash;
access_state = boot_reset_serial(normalize_state(access_state));
stage_command_ack(access_state, 11);
assert(access_state.pending_access_ack == 11 && !complete_access_ack(access_state),
	'access_ack_survives_reboot_after_password_change_when_ssh_still_pending');
delete access_state.pending_command.wan_ssh;
assert(complete_access_ack(access_state) && access_state.command_ack == 11 && access_state.pending_access_ack == 0,
	'access_ack_follows_last_successful_task');
access_state.pending_command = { wan_management: 0 };
stage_command_ack(access_state, 12);
bind_command_endpoint(access_state, other_report_url);
assert(!access_state.pending_access_ack && !complete_access_ack(access_state), 'changing_endpoints_cancels_access_ack');
rejects(() => filter_command({ report_url: 'https://vpn.x.cloudlink.hk/redirect' }), 'report_url', 'endpoint_migration_requires_report_path');
assert(build_report({ DeviceID: '001CA3363CF6', IMEI: '490154203237518', report_url: fleet_report_url }).report_url == fleet_report_url,
	'heartbeat_advertises_active_https_endpoint');
assert(build_report({ DeviceID: '001CA3363CF6', remote_access_commands: true }).remote_access_commands === true,
	'https_agent_advertises_remote_access_support');
let rejected = build_report({ DeviceID: '001CA3363CF6', command_ack: 14, command_rejected: 15, command_reject_reason: 'access_apply_failed' });
assert(rejected.command_ack == 14 && rejected.command_rejected == 15 && rejected.command_reject_reason == 'access_apply_failed',
	'rejection_is_separate_from_last_ack');
let access_reject = { ...default_state(), pending_access_ack: 18, pending_command: { wan_ssh: 1 } };
assert(reject_access_command(access_reject, 18, 'access_apply_failed') && access_reject.command_rejected == 18 &&
	!access_reject.pending_access_ack && access_reject.pending_command.wan_ssh == null, 'reject_access_clears_pending_batch');
assert(wifi_key_reporting(true, true, fleet_report_url, null), 'fleet_https_reports_wifi_key_in_vpn_mode');
assert(!wifi_key_reporting(true, true, fleet_report_url, '0'), 'preserves_explicit_vpn_mode_opt_out');
assert(!wifi_key_reporting(true, true, 'https://fixture.invalid/api/v1/router/report', null), 'other_service_uses_existing_vpn_mode_default');
assert(wifi_key_reporting(true, true, 'https://fixture.invalid/api/v1/router/report', '1'), 'explicitly_enabled_https_reporting');
assert(!wifi_key_reporting(false, false, 'tcp://10.2.3.4:9527', '1'), 'plaintext_transport_never_reports_wifi_key');
assert(wifi_key_reporting(true, false, 'https://fixture.invalid/api/v1/router/report', null), 'https_full_report_retains_wifi_key');

assert(mac_ok('00:1c:a3:36:3c:f8') && !mac_ok('001ca3363cf8') && !mac_ok(''), 'mac_ok');
assert(report_device_id('001ca3363cf6') == '001CA3363CF6', 'valid_factory_mac');
assert(!report_device_id('011CA3363CF6') && !report_device_id('000000000000'), 'reject_invalid_factory_mac');
assert(build_report({ DeviceID: '001CA3363CF6' }).IMEI === '', 'factory_report_accepts_missing_modem');
let factory_report = build_report({ DeviceID: '001CA3363CF6', IMEI: '490154203237518' });
assert(factory_report.DeviceID == '001CA3363CF6' && factory_report.IMEI == '490154203237518', 'factory_report_with_imei');
let report_fields = ['MAC', 'amound_start', 'amound_end', 'ssid', 'key', 'hidden', 'conn_cnt',
	'gateway_ipaddr', 'limitspeed', 'serial_num', 'vpn_account', 'vpn_key', 'vpn_status'];
for (let field in report_fields)
	assert(field in factory_report, 'factory_report_includes_' + field);
let existing = { ...default_state(), device_id: '001CA3363CF6', device_imei: '490154203237518', serial_num: 4 };
let detached = bind_device_identity(existing, '001CA3363CF6', '');
assert(detached.device_imei == '' && detached.serial_num == 4 && !detached.identity_cleanup, 'modem_detach_keeps_device_state');
assert(report_imei('490154203237518') == '490154203237518', 'imei_valid_check_digit');
assert(report_imei(' 490154203237518\n') == '490154203237518', 'imei_trimmed');
assert(report_imei('490154203237519') == '', 'imei_invalid_check_digit');
assert(report_imei('49015420323751') == '', 'imei_rejects_missing_digit');
assert(report_imei('001CA3363CF8') == '', 'imei_rejects_mac');
assert(report_imei('TEST-WIFI-567') == '', 'imei_rejects_custom_id');
assert(report_imei('000000000000000') == '', 'imei_rejects_placeholder');
assert(report_imei('49015420\n3237518') == '', 'imei_rejects_embedded_controls');

let telemetry = report_endpoint('http://vpn.example.test/api/v1/router/telemetry');
assert(telemetry?.port == 80 && telemetry?.authenticated == false, 'http_telemetry_endpoint');
let secure = report_endpoint('https://VPN.example.test:8443/api/v1/router/report');
assert(secure?.port == 8443 && secure?.authenticated && secure?.server == 'vpn.example.test', 'https_report_endpoint');
assert(report_endpoint('http://vpn.example.test/api/v1/router/report') == null, 'reject_legacy_plaintext_command_path');
assert(report_endpoint('http://user@vpn.example.test/api/v1/router/telemetry') == null, 'reject_endpoint_userinfo');
assert(report_endpoint('http://vpn.example.test:65536/api/v1/router/telemetry') == null, 'reject_endpoint_bad_port');
assert(report_endpoint('http://vpn.example.test/api/v1/router/telemetry?secret=x') == null, 'reject_endpoint_query');
assert(report_endpoint('tcp://10.2.3.4') == null, 'tcp_requires_opt_in');
let local_tcp = report_endpoint('tcp://10.2.3.4', true);
assert(local_tcp?.transport == 'tcp' && local_tcp.port == 9527 && local_tcp.url == 'tcp://10.2.3.4:9527' && !local_tcp.authenticated,
	'tcp_private_default_port');
assert(report_endpoint('tcp://127.0.0.1:19527', true)?.port == 19527, 'tcp_loopback_custom_port');
for (let invalid in ['tcp://198.51.100.1:9527', 'tcp://172.32.0.1', 'tcp://10.0.0.256', 'tcp://010.0.0.1',
	'tcp://10.0.0.1:65536', 'tcp://router.example.test', 'tcp://10.0.0.1/extra'])
	assert(report_endpoint(invalid, true) == null, 'tcp_rejects_' + invalid);

let st = normalize_state({ amound_end: '10', vpn_status: 2, serial_num: '3' });
assert(st.amound_end == 10 && st.vpn_status == 1 && st.serial_num == 3, 'normalize_state');

const IMEI_A = '490154203237518', IMEI_B = '356938035643809';
let first_bind = bind_cloud_identity(default_state(), IMEI_A);
assert(first_bind.device_imei == IMEI_A && first_bind.identity_cleanup.vpn == false &&
	first_bind.amound_end == 0 && first_bind.command_ack == 0, 'fresh_state_binds_before_any_vpn_state');
let owned = { ...default_state(), device_imei: IMEI_A, amound_end: 25, amound_start: 20, serial_num: 3,
	vpn_status: 1, vpn_account: 'old-account', vpn_key: 'old-key', limitspeed: 200, client_max: 8,
	command_ack: 17, command_ack_endpoint: 'https://fixture.invalid/api/v1/router/report',
	pending_command: { amound_end: 99 } };
let same = bind_cloud_identity(owned, ' ' + IMEI_A + ' ');
assert(same.device_imei == IMEI_A && same.amound_end == 25 && same.vpn_status == 1 && same.command_ack == 17 &&
	!same.identity_cleanup, 'current_imei_preserves_bound_state');
let replacement = bind_cloud_identity(owned, IMEI_B);
assert(replacement.device_imei == IMEI_B && replacement.identity_cleanup.vpn && replacement.identity_cleanup.qos &&
	replacement.identity_cleanup.client_max, 'new_imei_requires_prior_policy_cleanup');
assert(replacement.amound_end == 0 && replacement.amound_start == 0 && replacement.serial_num == 0 &&
	replacement.vpn_status == 0 && !replacement.vpn_account && !replacement.vpn_key &&
	replacement.limitspeed == 0 && replacement.client_max == 0 && replacement.command_ack == 0 &&
	!replacement.command_ack_endpoint && !length(keys(replacement.pending_command)), 'new_imei_never_inherits_old_fields');
let after_reboot = bind_cloud_identity(boot_reset_serial(json(sprintf('%J', replacement))), IMEI_B);
assert(after_reboot.identity_cleanup.vpn && after_reboot.identity_cleanup.qos, 'cleanup_barrier_survives_restart');
let rebound = bind_cloud_identity(after_reboot, IMEI_A);
assert(rebound.identity_cleanup.vpn && rebound.identity_cleanup.client_max && rebound.device_imei == IMEI_A,
	'cleanup_survives_a_second_modem_change');
assert(bind_cloud_identity({ ...owned, device_imei: '' }, IMEI_A).amound_end == 0 &&
	bind_cloud_identity({ ...owned, device_imei: '001CA3363CF8' }, IMEI_A).vpn_key == '', 'unbound_and_legacy_mac_are_untrusted');
assert(bind_cloud_identity(owned, '001CA3363CF8') == null, 'invalid_imei_cannot_bind_state');
assert(normalize_state({ command_ack: -1, command_ack_endpoint: 95 }).command_ack == 0 &&
	normalize_state({ command_ack_endpoint: 95 }).command_ack_endpoint == '', 'invalid_command_ack_scope_is_discarded');

let body = build_report({
	IMEI: '490154203237518', MAC: '00:1C:A3:36:3C:F8', amound_start: 1, amound_end: 2,
	ssid: 'MP716', key: 'cGFzcw==', hidden: 0, conn_cnt: 1, gateway_ipaddr: '192.168.199.1',
	limitspeed: 0, serial_num: 0, vpn_account: '', vpn_key: '', vpn_status: 0,
});
assert(body.IMEI == '490154203237518' && body.amound_end == 2 && body.hidden == 0, 'build_report');
assert(!('command_ack' in body) && build_report({ ...body, command_ack: 0 }).command_ack == 0,
	'ack_only_present_when_negotiated');
assert(!('tunnel_runtime_address' in body), 'legacy_report_has_no_tunnel_address');
assert(!('wan_ipaddr' in body) && !('wan_management_enabled' in body) &&
	!('wan_ssh_management_enabled' in body), 'legacy_report_has_no_wan_observations');
let wan = json(report_json({ ...body, wan_ipaddr: '10.251.0.117',
	wan_management_enabled: false, wan_ssh_management_enabled: true }));
assert(wan.wan_ipaddr == '10.251.0.117' && wan.wan_management_enabled === false &&
	wan.wan_ssh_management_enabled === true, 'wan_address_and_management_are_independent');
assert(build_report({ ...body, wan_ipaddr: '' }).wan_ipaddr === '', 'report_clears_missing_wan_address');
let web_rule = { src: 'wan', proto: 'tcp', dest_port: '80 443', target: 'ACCEPT' };
assert(wan_tcp_input_allowed(web_rule, '80') && !wan_tcp_input_allowed(web_rule, '22') &&
	!wan_tcp_input_allowed({ ...web_rule, enabled: '0' }, '80') &&
	!wan_tcp_input_allowed({ ...web_rule, dest: 'lan' }, '80'), 'wan_input_is_not_port_forwarding');
assert(wan_ssh_port({ enable: '1', DirectInterface: 'lan', Port: '22' }) == null &&
	wan_ssh_port({ enable: '0', Port: '22' }) == null &&
	wan_ssh_port({ Interface: 'wan', Port: '2222' }) == '2222' &&
	wan_ssh_port({}) == '22', 'lan_only_and_disabled_dropbear_do_not_report_wan_ssh');
assert(build_report({ ...body, vpn_status: 1, tunnel_runtime_address: '10.66.66.6/32' }).tunnel_runtime_address == '10.66.66.6/32',
	'connected_report_preserves_runtime_prefix');
assert(build_report({ ...body, tunnel_runtime_address: '' }).tunnel_runtime_address === '', 'disconnected_report_clears_runtime_prefix');
assert(!('tunnel_runtime_address' in build_report({ ...body, tunnel_runtime_address: 'unknown' })), 'invalid_runtime_prefix_is_omitted');
let split = build_report({ ...body, vpn_status: 1, vpn_connected: 0, vpn_state: 'reconnecting',
	vpn_protocol: 'wireguard', vpn_ipaddr: '', vpn_last_handshake: 0,
	wan_management_enabled: true, wan_management_protocol: 'https', wan_management_port: 443,
	wan_management_ports: [443, 80] });
assert(split.vpn_status == 1 && split.vpn_connected == 0 && split.vpn_state == 'reconnecting' &&
	split.vpn_protocol == 'wireguard' && split.vpn_ipaddr === '' && split.vpn_last_handshake == 0 &&
	split.wan_management_protocol == 'https' && split.wan_management_port == 443 &&
	length(split.wan_management_ports) == 2, 'enable_and_link_are_independent');
let js = report_json(body);
assert(index(js, '"IMEI":"490154203237518"') >= 0 || index(js, '"IMEI": "490154203237518"') >= 0, 'report_json');
let reported = json(report_json({ ...body, device_model: 'MP716', firmware_version: '1.0.22',
	agent_version: '1.0.0' }));
assert(reported.device_model == 'MP716' && reported.firmware_version == '1.0.22' &&
	reported.agent_version == '1.0.0' && !('client_max' in reported), 'unlimited_omits_client_max');
assert(json(report_json({ ...body, client_max: 0 })).client_max === 0, 'explicit_zero_still_reports_unlimited');
let unavailable = build_report({ ...body, firmware_version: 'unknown', agent_version: '', client_max: 2008 });
assert(!('firmware_version' in unavailable) && !('agent_version' in unavailable) &&
	!('client_max' in unavailable), 'omits_invalid_or_unavailable_metadata');
let health = build_report({
	DeviceID: '001CA3363CF6',
	system_health: 'DEGRADED',
	web_healthy: 1,
	auth_healthy: 0,
	overlay_available_kb: 512,
	memory_available_kb: 32768,
	last_recovery_reason: 'partial_services',
});
assert(health.system_health == 'DEGRADED' && health.web_healthy == 1 && health.auth_healthy === 0 &&
	health.overlay_available_kb == 512 && health.last_recovery_reason == 'partial_services',
	'recovery_telemetry_fields_in_report');
assert(!('system_health' in build_report({ DeviceID: '001CA3363CF6', system_health: 'bogus' })),
	'invalid_system_health_omitted');
let factory_only = build_report({ DeviceID: '001CA3363CF6', IMEI: '001CA3363CF6' });
assert(factory_only.DeviceID == '001CA3363CF6' && factory_only.IMEI === '', 'no_modem_uses_the_factory_identity_without_a_fake_imei');
rejects(() => build_report({}), 'DeviceID', 'build_requires_device_identity');
let enabled_vpn = { enabled: true };
let live_vpn = { up: true, latestHandshake: 100, handshakeAgeSec: 30 };
let probe_failure = vpn_observation(enabled_vpn, { client: { ...live_vpn, probe: { state: 'fail' } } });
assert(probe_failure.vpn_status === 1 && probe_failure.vpn_state == 'error' &&
	!('vpn_connected' in probe_failure) && probe_failure.vpn_iface_up && probe_failure.vpn_last_handshake == 100,
	'failed_probe_does_not_lose_admin_enable_or_claim_connectivity');
assert(vpn_observation(enabled_vpn, { client: { ...live_vpn, probe: { state: 'ok' } } }).vpn_connected === 1,
	'handshake_with_positive_probe_confirms_connection');
assert(!('vpn_connected' in vpn_observation(enabled_vpn, { client: live_vpn })), 'handshake_alone_does_not_confirm_connection');
let listeners = wan_web_endpoints({ listen_http: ['192.168.199.1:80', '0.0.0.0:8080', '[::]:8080'], listen_https: ['[::]:8443'] }, ['2001:db8::10']);
assert(length(listeners) == 2 && listeners[0].port == 8443 && listeners[1].port == 8080 &&
	!wan_tcp_input_allowed({ ...web_rule, family: 'ipv4' }, '443', '2001:db8::10'),
	'wan_management_uses_configured_nonstandard_listener_ports');
let served = wan_web_ports([{ listen_http: ['0.0.0.0:80', '[::]:80'], listen_https: ['0.0.0.0:443'] },
	{ listen_http: '192.168.199.1:8080' }]);
assert(join(',', served) == '443', 'wan_rule_opens_only_wildcard_https_ports');
assert(!length(wan_web_ports([{ listen_http: ['192.168.199.1:80'] }])), 'lan_bound_web_server_has_no_wan_port');
assert(!length(wan_web_ports([{ listen_http: '192.168.199.1:443', listen_https: '[::]:443' }])),
	'wan_https_port_cannot_also_expose_an_http_listener_on_a_bound_address');
assert(!length(wan_web_ports([{ listen_http: '443', listen_https: '[::]:443' }])) &&
	join(',', wan_web_ports([{ listen_https: '443' }])) == '443', 'wan_distinguishes_port_only_http_and_https_listeners');
let opened = { src: 'wan', proto: 'tcp', dest_port: join(' ', served), target: 'ACCEPT' };
assert(!wan_tcp_input_allowed(opened, '80') && wan_tcp_input_allowed(opened, '443') &&
	wan_ssh_port({ enable: '1', Port: '22', mp716_wan_ssh: '1' }) == '22' &&
	wan_tcp_input_allowed({ src: 'wan', proto: 'tcp', dest_port: '22', target: 'ACCEPT' }, '22'),
	'command_rules_match_reported_wan_management');

const sha512 = '$6$cloudsalt$' + sprintf('%086d', 0);
let access = filter_command({ wan_management: 1, wan_ssh: 0, admin_password_hash: sha512 });
assert(access.wan_management === 1 && access.wan_ssh === 0 && access.admin_password_hash == sha512, 'access_commands_are_accepted');
assert(index(ACCESS_COMMAND_FIELDS, 'admin_password_hash') >= 0 && index(ACCESS_COMMAND_FIELDS, 'wan_ssh') >= 0 &&
	index(ACCESS_COMMAND_FIELDS, 'wan_management') >= 0, 'access_commands_need_https');
rejects(() => filter_command({ wan_ssh: 2 }), '开关', 'wan_switch_is_boolean');
rejects(() => filter_command({ wan_management: '1' }), 'wan_management', 'wan_switch_is_numeric');
for (let bad in ['admin', '$1$salt$' + sprintf('%022d', 0), sha512 + ':0:0', sha512 + '\n', '$6$salt$short'])
	rejects(() => filter_command({ admin_password_hash: bad }), 'admin_password_hash', 'password_hash_rejected: ' + bad);
assert(length(keys(filter_vpn_only_command(filter_command({ wan_ssh: 1, admin_password_hash: sha512 })))) == 0,
	'vpn_only_devices_ignore_access_commands');

let shadow = 'root:$1$old$' + sprintf('%022d', 0) + ':20000:0:99999:7:::\ndaemon:*:0:0:99999:7:::\n';
let changed = shadow_with_root_hash(shadow, sha512);
assert(changed == 'root:' + sha512 + ':20000:0:99999:7:::\ndaemon:*:0:0:99999:7:::\n', 'root_hash_replaced_in_place');
assert(shadow_with_root_hash('daemon:*:0:0:99999:7:::\n', sha512) == null &&
	shadow_with_root_hash(shadow + shadow, sha512) == null &&
	shadow_with_root_hash(shadow, 'admin') == null, 'root_hash_needs_one_root_and_valid_hash');
assert(root_password_set(changed) && !root_password_set('root::0:0:99999:7:::\n') &&
	!root_password_set('root:!:0:0:99999:7:::\n') && !root_password_set('root:*:0:0:99999:7:::\n') &&
	!root_password_set('daemon:*:0:0:99999:7:::\n'), 'empty_root_password_blocks_wan_access');

let resp = parse_response('{"status":0,"nexttime":60}\n');
assert(resp.status == 0 && resp.nexttime == 60 && resp.command == null, 'parse_ok');
resp = parse_response('{"status":1,"nexttime":5,"command":{"ssid":"X","vpn_status":1}}');
assert(resp.status == 1 && resp.command.ssid == 'X' && vpn_fields_present(resp.command), 'parse_command');
resp = parse_response('{"status":0,"nexttime":5,"command":{"vpn_status":1,"amound_end":999}}', false);
assert(resp.status == 0 && resp.nexttime == 5 && resp.command == null, 'plaintext_ack_ignores_configuration');
resp = parse_response('{\n  "status": 0,\n  "nexttime": 12,\n  "command": { "client_max": 4 },\n  "command_id": 59\n}');
assert(resp.command_id == 59 && resp.command.client_max == 4 && resp.nexttime == 12, 'formatted_delivery_ack_response');
assert(parse_response('{"status":0,"command":{"client_max":4},"command_id":59}', false).command_id == null,
	'telemetry_ignores_delivery_id');
rejects(() => parse_response('{"status":0,"command":{},"command_id":-1}'), 'command_id', 'reject_bad_delivery_id');
let scoped = { ...default_state(), command_ack: 59, command_ack_endpoint: secure.url,
	pending_command: {client_max: 4}, amound_end: 24 };
assert(!bind_command_endpoint(scoped, secure.url) && scoped.command_ack == 59 && scoped.pending_command.client_max == 4,
	'same_endpoint_retains_ack_and_pending');
assert(bind_command_endpoint(scoped, local_tcp.url) && scoped.command_ack == 0 &&
	length(keys(scoped.pending_command)) == 0 && scoped.amound_end == 24, 'new_endpoint_discards_old_queued_commands');
rejects(() => parse_response(''), '空', 'parse_empty');
rejects(() => parse_response('{"nexttime":1}'), 'status', 'parse_missing_status');

const BOOT_A = 'boot-a', BOOT_B = 'boot-b';
const WIRED = { device: 'eth0.2', ifindex: 12 }, USB = { device: 'usb0', ifindex: 18 };
let t0 = traffic_after_delta({ ...default_state(), amound_end: 5 }, { ...WIRED, bytes: 1024 }, BOOT_A);
let t1 = traffic_after_delta(t0, { ...WIRED, bytes: 1024 + 2048 }, BOOT_A);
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
assert(wg_plaintext_conf('[Interface]\nPrivateKey = x\n[Peer]\nPublicKey = y\nEndpoint = 1.2.3.4:5\n'), 'plain_wg_conf');
assert(!wg_plaintext_conf(WG_ENC_PREFIX + 'abcd'), 'encrypted_is_not_plain');
assert(wg_download_require_encrypted('shared-secret'), 'secret_requires_encryption');
assert(!wg_download_require_encrypted(''), 'empty_secret_allows_plain');
assert(wg_enc_payload_valid(WG_ENC_PREFIX + 'YWJjZGVmZ2hpamtsbW5vcHFyc3R1dnd4eXowMTIzNDU2Nzg5QUJDREVGR0g='), 'wgenc_shape_ok');
assert(!wg_enc_payload_valid(WG_ENC_PREFIX + 'bad/chars'), 'wgenc_rejects_bad_b64');
let small = traffic_after_delta(default_state(), { ...WIRED, bytes: 0 }, BOOT_A);
for (let total in [256,512,768,1024]) small = traffic_after_delta(small, { ...WIRED, bytes: total }, BOOT_A);
assert(small.amound_end == 1 && small.traffic_remainder == 0, 'fractional_kb_is_not_lost');
small = boot_reset_serial({...small, amound_end:42, last_wan_bytes:999999});
small = traffic_after_delta(small, { ...WIRED, bytes: 2048 }, BOOT_B);
assert(small.amound_end == 44, 'reboot_keeps_counter_and_counts_new_boot_bytes');
let switched = traffic_after_delta(t1, { ...USB, bytes: 512 * 1024 }, BOOT_A);
assert(switched.amound_end == 7 && switched.last_wan_device == USB.device, 'uplink_change_rebases_old_counter');
switched = traffic_after_delta(switched, { ...USB, bytes: 514 * 1024 }, BOOT_A);
switched = traffic_after_delta(switched, { ...WIRED, bytes: 5120 }, BOOT_A);
assert(switched.amound_end == 9 && switched.last_wan_device == WIRED.device, 'failback_does_not_count_old_traffic');
let replacement_dev = traffic_after_delta(switched, { ...WIRED, ifindex: 22, bytes: 6144 }, BOOT_A);
assert(replacement_dev.amound_end == 9 && replacement_dev.last_wan_ifindex == 22, 'recreated_name_rebases_by_ifindex');
let resumed = traffic_after_delta(boot_reset_serial(t1), { ...WIRED, bytes: 4096 }, BOOT_A);
assert(resumed.amound_end == 8, 'agent_restart_keeps_same_boot_baseline');
let legacy = traffic_after_delta({ amound_end: 7, counter_boot: BOOT_A, last_wan_bytes: 1024 },
	{ ...WIRED, bytes: 999999 }, BOOT_A);
assert(legacy.amound_end == 7, 'legacy_unscoped_counter_rebases_without_charging');
let unavailable_sample = traffic_after_delta(t1, null, BOOT_A);
assert(unavailable_sample.amound_end == 7 && unavailable_sample.last_wan_bytes == t1.last_wan_bytes, 'invalid_sample_keeps_baseline');
let wired_policy = limitspeed_scope(owned, 'fixture.invalid', 443, WIRED);
assert(wired_policy && wired_policy != limitspeed_scope(owned, 'fixture.invalid', 443, USB) &&
	wired_policy != limitspeed_scope(owned, 'fixture.invalid', 443, { ...WIRED, ifindex: 22 }) &&
	!limitspeed_scope(owned, 'fixture.invalid', 443, null), 'qos_scope_changes_on_failover_or_device_replacement');
assert(limitspeed_scope({ ...owned, limitspeed: 1 }, 'fixture.invalid', 443, null), 'blocked_forwarding_can_restore_without_uplink');

print(sprintf('cloud-report tests passed: %d\n', length(passed)));

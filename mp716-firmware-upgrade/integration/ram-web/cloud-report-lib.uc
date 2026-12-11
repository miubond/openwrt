'use strict';
/** Pure helpers for cloud report (host-testable without ubus/vpn). */

const SHA512_CRYPT = /^\$6\$(rounds=[0-9]{4,9}\$)?[.\/0-9A-Za-z]{1,16}\$[.\/0-9A-Za-z]{86}$/;
export const ACCESS_COMMAND_FIELDS = ['wan_management', 'wan_ssh', 'admin_password_hash'];

export function access_fields_present(cmd) {
	for (let key in ACCESS_COMMAND_FIELDS)
		if (cmd?.[key] != null) return true;
	return false;
};

export function mac_ok(value) {
	return type(value) == 'string' && !!match(lc(value), /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/);
};

export function report_device_id(value) {
	let id = type(value) == 'string' ? uc(value) : '';
	if (!match(id, /^[0-9A-F][02468ACE][0-9A-F]{10}$/) || id == '000000000000') return '';
	return id;
};

export function report_imei(value, factory_fallback) {
	let imei = type(value) == 'string' ? trim(value) : '';
	if (imei && imei == report_device_id(factory_fallback)) return imei;
	if (!match(imei, /^[0-9]{15}$/) || imei == '000000000000000') return '';
	let total = 0;
	for (let i = 0; i < length(imei); i++) {
		let digit = int(substr(imei, i, 1));
		if (i % 2) digit *= 2;
		total += digit > 9 ? digit - 9 : digit;
	}
	return total % 10 == 0 ? imei : '';
};

export function report_endpoint(url, allow_trusted_tcp) {
	if (type(url) != 'string' || length(url) > 512) return null;
	if (index(url, 'tcp://') == 0) {
		if (allow_trusted_tcp !== true) return null;
		let tcp = match(url, /^tcp:\/\/([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3})(:([1-9][0-9]{0,4}))?$/);
		if (!tcp) return null;
		let octets = split(tcp[1], '.');
		for (let octet in octets)
			if (int(octet) > 255 || (length(octet) > 1 && substr(octet, 0, 1) == '0')) return null;
		let a = int(octets[0]), b = int(octets[1]);
		if (a != 10 && a != 127 && !(a == 172 && b >= 16 && b <= 31) && !(a == 192 && b == 168))
			return null;
		let port = tcp[3] ? int(tcp[3]) : 9527;
		if (port > 65535) return null;
		return { url: sprintf('tcp://%s:%d', tcp[1], port), server: tcp[1], port, authenticated: false, transport: 'tcp' };
	}
	let parts = match(url, /^(https?):\/\/(\[[0-9A-Fa-f:]+\]|[A-Za-z0-9.\-]+)(:([0-9]{1,5}))?\/api\/v1\/router\/(report|telemetry)$/);
	if (!parts) return null;
	let authenticated = parts[1] == 'https';
	if (parts[5] != (authenticated ? 'report' : 'telemetry')) return null;
	let port = parts[4] ? int(parts[4]) : (authenticated ? 443 : 80);
	if (port < 1 || port > 65535) return null;
	let server = lc(replace(replace(parts[2], /^\[/, ''), /\]$/, ''));
	return { url, server, port, authenticated, transport: parts[1] };
};

// Resolve only the retired fleet endpoint saved by older firmware.
export function configured_report_endpoint(url, allow_trusted_tcp) {
	if (url == 'tcp://vpn.x.cloudlink.hk:9527')
		url = 'https://vpn.x.cloudlink.hk/api/v1/router/report';
	return report_endpoint(url, allow_trusted_tcp);
};

export function migration_endpoint(current, target, approved) {
	let source = report_endpoint(current, false);
	let destination = report_endpoint(target, false);
	if (!source?.authenticated || !destination?.authenticated) return null;
	if (source.server == destination.server) return destination;
	for (let url in (type(approved) == 'array' ? approved : [approved])) {
		let entry = report_endpoint(url, false);
		if (entry?.authenticated && entry.server == destination.server && entry.port == destination.port)
			return destination;
	}
	return null;
};

export function default_state() {
	return {
		amound_end: 0,
		amound_start: 0,
		last_wan_bytes: 0,
		last_wan_device: '',
		last_wan_ifindex: 0,
		traffic_remainder: 0,
		counter_boot: '',
		device_id: '',
		device_imei: '',
		identity_cleanup: null,
		pending_command: {},
		command_ack: 0,
		pending_qos_ack: 0,
		pending_access_ack: 0,
		access_fail_ack: 0,
		access_fail_count: 0,
		command_rejected: 0,
		command_reject_reason: '',
		command_ack_endpoint: '',
		endpoint_failed: 0,
		vpn_status: 0,
		vpn_account: '',
		vpn_key: '',
		limitspeed: 0,
		client_max: 0,
		serial_num: 0,
	};
};

export function normalize_state(doc) {
	let base = default_state();
	if (type(doc) != 'object')
		return base;
	for (let k in keys(base))
		if (doc[k] != null)
			base[k] = doc[k];
	base.amound_end = int(base.amound_end || 0);
	base.amound_start = int(base.amound_start || 0);
	base.last_wan_bytes = max(0, int(base.last_wan_bytes || 0));
	if (type(base.last_wan_device) != 'string') base.last_wan_device = '';
	if (type(base.last_wan_ifindex) != 'int' || base.last_wan_ifindex < 1) base.last_wan_ifindex = 0;
	if (type(base.counter_boot) != 'string') base.counter_boot = '';
	base.device_id = report_device_id(base.device_id);
	base.device_imei = report_imei(base.device_imei, base.device_id);
	if (type(base.traffic_remainder) != 'int' || base.traffic_remainder < 0 || base.traffic_remainder > 1023)
		base.traffic_remainder = 0;
	base.vpn_status = int(base.vpn_status || 0) ? 1 : 0;
	base.limitspeed = int(base.limitspeed || 0);
	base.client_max = int(base.client_max || 0);
	base.serial_num = int(base.serial_num || 0);
	if (type(base.pending_command) != 'object') base.pending_command = {};
	if (type(base.command_ack) != 'int' || base.command_ack < 0) base.command_ack = 0;
	if (type(base.pending_qos_ack) != 'int' || base.pending_qos_ack <= base.command_ack ||
	    base.pending_command.limitspeed == null)
		base.pending_qos_ack = 0;
	if (type(base.pending_access_ack) != 'int' || base.pending_access_ack <= base.command_ack)
		base.pending_access_ack = 0;
	if (type(base.access_fail_ack) != 'int' || base.access_fail_ack < 0) base.access_fail_ack = 0;
	if (type(base.access_fail_count) != 'int' || base.access_fail_count < 0) base.access_fail_count = 0;
	if (type(base.command_rejected) != 'int' || base.command_rejected <= base.command_ack)
		base.command_rejected = 0;
	if (type(base.command_reject_reason) != 'string' ||
	    (base.command_reject_reason != 'access_unsupported' && base.command_reject_reason != 'access_apply_failed'))
		base.command_reject_reason = '';
	if (base.command_rejected == 0) base.command_reject_reason = '';
	if (type(base.endpoint_failed) != 'int' || base.endpoint_failed != base.command_ack)
		base.endpoint_failed = 0;
	if (type(base.command_ack_endpoint) != 'string' || length(base.command_ack_endpoint) > 512)
		base.command_ack_endpoint = '';
	if (type(base.vpn_account) != 'string') base.vpn_account = '';
	if (type(base.vpn_key) != 'string') base.vpn_key = '';
	return base;
};

export function vpn_fields_present(cmd) {
	return type(cmd) == 'object' &&
		(cmd.vpn_status != null || cmd.vpn_file != null || cmd.vpn_account != null || cmd.vpn_key != null);
};

/** Only state already bound to the same verified identity can be inherited. */
function reset_identity(previous) {
	let state = default_state();
	// Persist this barrier before touching old configuration. It survives failures
	// and holds the cleanup ownership flags even if the IMEI changes again.
	state.identity_cleanup = {
		vpn: !!previous.identity_cleanup?.vpn || previous.vpn_status > 0 ||
			!!previous.vpn_account || !!previous.vpn_key || vpn_fields_present(previous.pending_command),
		qos: !!previous.identity_cleanup?.qos || previous.limitspeed > 0 || previous.pending_command.limitspeed != null,
		client_max: !!previous.identity_cleanup?.client_max || previous.client_max > 0 || previous.pending_command.client_max != null,
	};
	return state;
};

export function bind_cloud_identity(doc, candidate) {
	let imei = report_imei(candidate);
	if (!imei) return null;
	let previous = normalize_state(doc);
	if (previous.device_imei == imei) return previous;
	let state = reset_identity(previous);
	state.device_imei = imei;
	return state;
};

export function bind_device_identity(doc, candidate, modem_imei) {
	let id = report_device_id(candidate), imei = report_imei(modem_imei, id);
	if (!id) return null;
	let previous = normalize_state(doc);
	let same = previous.device_id == id ||
		(!previous.device_id && imei && previous.device_imei == imei);
	let state = same ? previous : reset_identity(previous);
	state.device_id = id;
	state.device_imei = imei;
	return state;
};

/** A new endpoint has a separate delivery sequence and command queue. */
export function bind_command_endpoint(state, endpoint) {
	if (state.command_ack_endpoint == endpoint) return false;
	state.pending_command = {};
	state.command_ack = 0;
	state.pending_qos_ack = 0;
	state.pending_access_ack = 0;
	state.command_rejected = 0;
	state.command_reject_reason = '';
	state.endpoint_failed = 0;
	state.command_ack_endpoint = endpoint;
	return true;
};

/** Negative acknowledgement for a remote-access batch that cannot be applied. */
export function reject_access_command(state, command_id, reason) {
	if (command_id == null || command_id <= state.command_ack || command_id <= state.command_rejected)
		return false;
	if (reason != 'access_unsupported' && reason != 'access_apply_failed')
		return false;
	state.command_rejected = command_id;
	state.command_reject_reason = reason;
	if (state.pending_access_ack == command_id) {
		state.pending_access_ack = 0;
		for (let key in ACCESS_COMMAND_FIELDS)
			delete state.pending_command[key];
	}
	return true;
};

export function stage_command_ack(state, command_id) {
	if (command_id == null) return;
	if (command_id > state.command_rejected) {
		state.command_rejected = 0;
		state.command_reject_reason = '';
	}
	if (state.pending_access_ack > 0 || access_fields_present(state.pending_command)) {
		state.pending_access_ack = max(state.pending_access_ack, command_id);
		state.pending_qos_ack = 0;
		return;
	}
	if (state.pending_command.limitspeed != null) {
		state.pending_qos_ack = command_id;
		return;
	}
	state.command_ack = command_id;
	state.endpoint_failed = 0;
};

export function complete_access_ack(state) {
	if (!state.pending_access_ack || length(keys(state.pending_command))) return false;
	state.command_ack = state.pending_access_ack;
	state.pending_access_ack = 0;
	state.command_rejected = 0;
	state.command_reject_reason = '';
	state.endpoint_failed = 0;
	return true;
};

export function apply_pending_qos(state, apply) {
	let value = state.pending_command.limitspeed;
	apply(value);
	state.limitspeed = value;
	if (state.pending_qos_ack > 0) {
		state.command_ack = state.pending_qos_ack;
		state.pending_qos_ack = 0;
		state.endpoint_failed = 0;
	}
};

export function terminal_cutoff_active(run) {
	let rule = run('nft -n -y list chain inet mp716_cloud_limit forward 2>/dev/null');
	if (rule.code != 0) return false;
	let lines = filter(map(split(rule.output, '\n'), (line) => trim(line)), (line) => length(line));
	return length(lines) == 7 &&
		lines[0] == 'table inet mp716_cloud_limit {' && lines[1] == 'chain forward {' &&
		lines[2] == 'type filter hook forward priority -10; policy accept;' &&
		!!match(lines[3], /^iifname "br-lan" oifname != "br-lan" counter packets [0-9]+ bytes [0-9]+ drop$/) &&
		!!match(lines[4], /^iifname != "br-lan" oifname "br-lan" counter packets [0-9]+ bytes [0-9]+ drop$/) &&
		lines[5] == '}' && lines[6] == '}';
};

export function parse_response(raw, accept_commands) {
	if (type(raw) != 'string')
		die('应答无效');
	let body = trim(raw);
	if (!length(body))
		die('应答为空');
	let doc = json(body);
	if (type(doc) != 'object')
		die('应答不是对象');
	let status = int(doc.status);
	if (type(doc.status) != 'int')
		die('应答缺少 status');
	if (doc.nexttime != null && type(doc.nexttime) != 'int') die('nexttime 无效');
	let nexttime = int(doc.nexttime == null ? 60 : doc.nexttime);
	if (nexttime < 0) nexttime = 60;
	if (nexttime > 86400) nexttime = 86400;
	let command_obj = null;
	let command_id = null;
	if (accept_commands !== false && doc.command != null) {
		if (type(doc.command) != 'object')
			die('command 无效');
		command_obj = doc.command;
		if (doc.command_id != null) {
			if (type(doc.command_id) != 'int' || doc.command_id <= 0 || doc.command_id > 9007199254740991)
				die('command_id 无效');
			command_id = doc.command_id;
		}
	}
	return { status, nexttime, command: command_obj, command_id };
};

export function wifi_key_reporting(authenticated, vpn_only, url, preference) {
	return authenticated && (!vpn_only ||
		(preference == null ? url == 'https://vpn.x.cloudlink.hk/api/v1/router/report' : preference == '1'));
};

function port_in_rule(port, value) {
	if (value == port) return true;
	let range = match(value, /^([0-9]{1,5})[:-]([0-9]{1,5})$/);
	return !!range && int(range[1]) <= int(port) && int(range[2]) >= int(port);
}

// A WAN input rule applies to the router itself. Forwarding rules target other hosts.
export function wan_tcp_input_allowed(rule, port, address) {
	if (rule?.enabled == '0' || rule?.src != 'wan' || rule?.dest || rule?.target != 'ACCEPT') return false;
	let family = address ? (index(address, ':') >= 0 ? 'ipv6' : 'ipv4') : null;
	if (family && index(['ipv4', 'ipv6'], rule.family) >= 0 && rule.family != family) return false;
	let ports = type(rule.dest_port) == 'array' ? rule.dest_port : split(rule.dest_port || '', /\s+/);
	let protocols = type(rule.proto) == 'array' ? rule.proto : split(rule.proto || 'tcp', /\s+/);
	return length(filter(ports, (value) => port_in_rule(port, value))) > 0 &&
		(index(protocols, 'tcp') >= 0 || index(protocols, 'all') >= 0);
};

export function wan_web_endpoints(section, addresses, include_bound) {
	let endpoints = [];
	for (let protocol in ['https', 'http']) {
		let raw = section['listen_' + protocol];
		let sockets = type(raw) == 'array' ? raw : split(raw || '', /\s+/);
		for (let socket in sockets) {
			let row = match(socket, /^((.*):)?([0-9]{1,5})$/);
			if (!row) continue;
			let host = replace(row[2] || '', /^\[|\]$/g, ''), port = int(row[3]);
			let wildcard = host == '' || (index(['0.0.0.0', '::'], host) >= 0 &&
				(!length(addresses) || length(filter(addresses, (address) => (index(address, ':') >= 0) == (host == '::'))) > 0));
			if (port > 0 && port <= 65535 && (include_bound || wildcard || index(addresses, host) >= 0))
				push(endpoints, { protocol, port });
		}
	}
	return endpoints;
};

// WAN port rules are independent of the listener address and address family.
export function wan_web_ports(sections) {
	let ports = [], plaintext = [];
	for (let section in sections || [])
		for (let endpoint in wan_web_endpoints(section, [], true))
			if (endpoint.protocol == 'http') push(plaintext, endpoint.port);
	for (let section in sections || []) {
		for (let endpoint in wan_web_endpoints(section, [])) {
			if (endpoint.protocol != 'https' || index(plaintext, endpoint.port) >= 0) continue;
			let port = sprintf('%d', endpoint.port);
			if (index(ports, port) < 0) push(ports, port);
		}
	}
	return sort(ports, (a, b) => int(a) - int(b));
};

export function root_password_set(shadow) {
	for (let row in split(shadow || '', '\n')) {
		let fields = split(row, ':');
		if (fields[0] == 'root') return !!match(fields[1] || '', /^\$[0-9A-Za-z]+\$.+$/);
	}
	return false;
};

// Returns null unless the file has exactly one root record.
export function shadow_with_root_hash(shadow, hash) {
	if (type(shadow) != 'string' || type(hash) != 'string' || !match(hash, SHA512_CRYPT)) return null;
	let rows = split(shadow, '\n'), roots = 0;
	for (let i = 0; i < length(rows); i++) {
		let fields = split(rows[i], ':');
		if (fields[0] != 'root') continue;
		if (length(fields) < 2) return null;
		fields[1] = hash;
		rows[i] = join(':', fields);
		roots++;
	}
	return roots == 1 ? join('\n', rows) : null;
};

export function wan_ssh_port(section) {
	let binding = section?.DirectInterface || section?.Interface;
	if (!section || section.enable == '0' || (binding && index(['wan', 'wan6', 'wan_usb'], binding) < 0)) return null;
	let port = section.Port || '22';
	return match(port, /^[0-9]{1,5}$/) && int(port) > 0 && int(port) <= 65535 ? sprintf('%d', int(port)) : null;
};

export function vpn_connected(client) {
	return client?.up == true && client.latestHandshake > 0 &&
		client.handshakeAgeSec >= 0 && client.handshakeAgeSec <= 180;
};

export function vpn_observation(config, runtime, reconnecting) {
	let enabled = config?.enabled === true;
	let state = { vpn_status: enabled ? 1 : 0, vpn_protocol: 'wireguard', vpn_state: 'unknown' };
	if (!enabled) return { ...state, vpn_state: 'disabled', vpn_connected: 0, vpn_iface_up: false };
	let client = runtime?.client;
	if (!client) return state;
	state.vpn_iface_up = client.up === true;
	if (client.latestHandshake > 0) state.vpn_last_handshake = client.latestHandshake;
	if (client.probe?.state) state.vpn_probe_state = client.probe.state;
	if (runtime.available === false || client.error) return { ...state, vpn_state: 'error', vpn_connected: 0 };
	if (!client.up) return { ...state, vpn_state: reconnecting ? 'reconnecting' : 'disconnected', vpn_connected: 0 };
	if (vpn_connected(client)) {
		if (client.probe?.state == 'ok') return { ...state, vpn_state: 'connected', vpn_connected: 1 };
		if (client.probe?.state == 'fail') return { ...state, vpn_state: 'error' };
		return state; // A recent handshake alone does not test reachability.
	}
	return { ...state, vpn_state: client.latestHandshake > 0 ? 'reconnecting' : 'connecting', vpn_connected: 0 };
};

export function build_report(fields) {
	let id = report_device_id(fields?.DeviceID);
	let imei = report_imei(fields?.IMEI);
	if (!id && !imei) die('缺少有效 DeviceID 或 IMEI');
	let body = {
		IMEI: imei,
		MAC: fields.MAC || '',
		amound_start: int(fields.amound_start || 0),
		amound_end: int(fields.amound_end || 0),
		ssid: fields.ssid || '',
		key: fields.key || '',
		hidden: int(fields.hidden || 0) ? 1 : 0,
		conn_cnt: int(fields.conn_cnt || 0),
		gateway_ipaddr: fields.gateway_ipaddr || '',
		limitspeed: int(fields.limitspeed || 0),
		serial_num: int(fields.serial_num || 0),
		vpn_account: fields.vpn_account || '',
		vpn_key: fields.vpn_key || '',
		vpn_status: int(fields.vpn_status || 0) ? 1 : 0,
	};
	if (type(fields.vpn_connected) == 'bool' || type(fields.vpn_connected) == 'int')
		body.vpn_connected = int(fields.vpn_connected) ? 1 : 0;
	if (type(fields.vpn_state) == 'string' && match(fields.vpn_state,
		/^(disabled|connecting|connected|reconnecting|disconnected|error|unknown)$/))
		body.vpn_state = fields.vpn_state;
	if (type(fields.vpn_protocol) == 'string' && match(fields.vpn_protocol, /^(wireguard|openvpn)$/))
		body.vpn_protocol = fields.vpn_protocol;
	if (type(fields.vpn_ipaddr) == 'string' && (fields.vpn_ipaddr == '' ||
		match(fields.vpn_ipaddr, /^[0-9a-fA-F:.]{1,45}$/)))
		body.vpn_ipaddr = fields.vpn_ipaddr;
	if (type(fields.vpn_last_handshake) == 'int' && fields.vpn_last_handshake >= 0)
		body.vpn_last_handshake = fields.vpn_last_handshake;
	if (type(fields.wan_ipaddr) == 'string') body.wan_ipaddr = fields.wan_ipaddr;
	for (let field in ['wan_management_enabled', 'wan_ssh_management_enabled'])
		if (type(fields[field]) == 'bool') body[field] = fields[field];
	if (type(fields.vpn_probe_state) == 'string' && match(fields.vpn_probe_state, /^(ok|fail|skipped)$/))
		body.vpn_probe_state = fields.vpn_probe_state;
	if (type(fields.vpn_iface_up) == 'bool') body.vpn_iface_up = fields.vpn_iface_up;
	if (type(fields.wan_management_endpoints) == 'array') body.wan_management_endpoints = fields.wan_management_endpoints;
	if (type(fields.wan_management_protocol) == 'string' && match(fields.wan_management_protocol, /^(http|https)$/))
		body.wan_management_protocol = fields.wan_management_protocol;
	if (type(fields.wan_management_port) == 'int' && fields.wan_management_port > 0 && fields.wan_management_port <= 65535)
		body.wan_management_port = fields.wan_management_port;
	if (type(fields.wan_management_ports) == 'array') {
		let ports = filter(map(fields.wan_management_ports, (p) => int(p)),
			(p) => p > 0 && p <= 65535);
		if (length(ports)) body.wan_management_ports = ports;
	}
	if (id) body.DeviceID = id;
	for (let name in ['device_model', 'firmware_version', 'agent_version']) {
		let value = fields[name];
		if (type(value) == 'string' && value != 'unknown' && match(value, /^[A-Za-z0-9][A-Za-z0-9._+-]{0,63}$/))
			body[name] = value;
	}
	if (type(fields.client_max) == 'int' && fields.client_max >= 0 && fields.client_max <= 2007)
		body.client_max = fields.client_max;
	let tunnel = fields.tunnel_runtime_address;
	if (type(tunnel) == 'string' && (tunnel == '' || match(tunnel, /^[0-9a-fA-F:.]{1,45}\/[0-9]{1,3}$/)))
		body.tunnel_runtime_address = tunnel;
	if (fields.command_ack != null) body.command_ack = fields.command_ack;
	if (fields.command_rejected > 0 && fields.command_rejected > (fields.command_ack || 0)) {
		body.command_rejected = fields.command_rejected;
		if (fields.command_reject_reason == 'access_unsupported' || fields.command_reject_reason == 'access_apply_failed')
			body.command_reject_reason = fields.command_reject_reason;
	}
	if (fields.endpoint_failed > 0 && fields.endpoint_failed == fields.command_ack)
		body.endpoint_failed = fields.endpoint_failed;
	if (fields.remote_access_commands === true) body.remote_access_commands = true;
	if (report_endpoint(fields.report_url, false)?.authenticated) body.report_url = fields.report_url;
	let state_re = /^(BOOTING|INITIALIZING|CHECKING|HEALTHY|DEGRADED|SAFE_MODE|RECOVERY_REQUIRED|UPGRADING)$/;
	for (let name in ['system_health', 'boot_state']) {
		let v = fields[name];
		if (type(v) == 'string' && match(v, state_re)) body[name] = v;
	}
	for (let name in ['web_healthy', 'auth_healthy', 'ssh_healthy', 'lan_healthy', 'recovery_mode', 'config_rollback_pending']) {
		if (type(fields[name]) == 'int') body[name] = fields[name] ? 1 : 0;
	}
	if (type(fields.wan_healthy) == 'int') body.wan_healthy = fields.wan_healthy ? 1 : 0;
	else if (type(fields.wan_healthy) == 'bool') body.wan_healthy = fields.wan_healthy ? 1 : 0;
	if (type(fields.overlay_available_kb) == 'int' && fields.overlay_available_kb >= 0)
		body.overlay_available_kb = fields.overlay_available_kb;
	if (type(fields.memory_available_kb) == 'int' && fields.memory_available_kb >= 0)
		body.memory_available_kb = fields.memory_available_kb;
	if (type(fields.last_recovery_reason) == 'string' && length(fields.last_recovery_reason) <= 128 &&
		!match(fields.last_recovery_reason, /[[:cntrl:]]/))
		body.last_recovery_reason = fields.last_recovery_reason;
	return body;
};

export function report_json(fields) {
	return sprintf('%J', build_report(fields));
};

export function traffic_after_delta(state, sample, boot) {
	let s = normalize_state(state);
	if (type(boot) != 'string' || !length(boot) || type(sample?.device) != 'string' || !length(sample.device) ||
		type(sample.ifindex) != 'int' || sample.ifindex < 1 || type(sample.bytes) != 'int' || sample.bytes < 0)
		return s;
	let delta = 0;
	if (s.counter_boot && s.counter_boot != boot)
		delta = sample.bytes; // A proven kernel reboot starts counters at zero.
	else if (s.counter_boot == boot && s.last_wan_device == sample.device && s.last_wan_ifindex == sample.ifindex)
		delta = sample.bytes >= s.last_wan_bytes ? sample.bytes - s.last_wan_bytes : sample.bytes;
	// A new uplink (or legacy state with no device provenance) is rebased. Bytes
	// sent along that uplink before its first observation cannot be attributed.
	let bytes = delta + int(s.traffic_remainder || 0);
	s.amound_end += int(bytes / 1024);
	s.traffic_remainder = bytes % 1024;
	s.counter_boot = boot;
	s.last_wan_device = sample.device;
	s.last_wan_ifindex = sample.ifindex;
	s.last_wan_bytes = sample.bytes;
	if (s.amound_end < s.amound_start)
		s.amound_end = s.amound_start;
	return s;
};

export function limitspeed_scope(state, server, port, uplink) {
	let value = state.limitspeed;
	if (value <= 0 || (value > 1 && !uplink)) return '';
	return sprintf('%J', [state.device_id || state.device_imei, value, server, port, uplink]);
};

/** Reboot clears serial_num only; traffic and cloud policy fields persist. */
export function boot_reset_serial(state) {
	let s = normalize_state(state);
	s.serial_num = 0;
	return s;
};

const COMMAND_FIELDS = ['ssid','key','hidden','amound_end','limitspeed','client_max',
	'server','port','report_url','vpn_file','vpn_account','vpn_key','vpn_status', ...ACCESS_COMMAND_FIELDS];

export function filter_command(command_obj, unknown) {
	if (type(command_obj) != 'object') die('command 无效');
	let out = {};
	for (let k in keys(command_obj)) {
		if (index(COMMAND_FIELDS, k) < 0) { if (unknown) unknown(k); continue; }
		let v = command_obj[k];
		if (k == 'report_url') {
			if (!report_endpoint(v, false)?.authenticated) die('report_url 无效');
		} else if (k == 'admin_password_hash') {
			if (type(v) != 'string' || !match(v, SHA512_CRYPT)) die('admin_password_hash 无效');
		} else if (index(['ssid','key','server','vpn_file','vpn_account','vpn_key'], k) >= 0) {
			if (type(v) != 'string' || length(v) > (k == 'vpn_file' ? 2048 : 256) || index(v, '\x00') >= 0)
				die('command 字符串无效: ' + k);
		} else if (type(v) != 'int' || v < 0 || v > 9007199254740991) die('command 数值无效: ' + k);
		if (index(['hidden', 'vpn_status', 'wan_management', 'wan_ssh'], k) >= 0 && v != 0 && v != 1) die('command 开关无效');
		if (k == 'ssid' && (length(v) < 1 || length(v) > 32)) die('ssid 无效');
		if (k == 'server' && (!length(v) || length(v) > 253 || !match(v, /^[A-Za-z0-9.:\-]+$/))) die('server 无效');
		if (k == 'port' && (v < 1 || v > 65535)) die('port 无效');
		if (k == 'client_max' && v > 2007) die('client_max 无效');
		if (k == 'limitspeed' && v > 1000000) die('limitspeed 无效');
		out[k] = v;
	}
	return out;
};

export function filter_vpn_only_command(cmd) {
	let out = {};
	for (let key in ['vpn_status', 'vpn_file', 'vpn_account', 'vpn_key']) {
		if (cmd[key] != null) out[key] = cmd[key];
	}
	if (cmd.limitspeed === 0 || cmd.limitspeed === 1)
		out.limitspeed = cmd.limitspeed;
	return out;
};

// Do not follow redirects: a trusted URL must not redirect to another host.
export function vpn_url_allowed(url, server) {
	if (type(url) != 'string' || index(url, '\x00') >= 0 || match(url, /[[:cntrl:][:space:]]/)) return false;
	let m = match(url, /^https?:\/\/(\[[0-9A-Fa-f:]+\]|[A-Za-z0-9.\-]+)(:[0-9]+)?(\/[^#]*)?$/);
	if (!m) return false;
	let host = replace(replace(lc(m[1]), /^\[/, ''), /\]$/, '');
	return host == lc(server);
};

export const WG_ENC_PREFIX = 'WGENC1:';
export const WG_ENC_OVERHEAD = 12 + 16;

export function wg_download_require_encrypted(secret) {
	return type(secret) == 'string' && length(trim(secret)) > 0;
};

export function wg_plaintext_conf(body) {
	let text = trim(body || '');
	if (!length(text) || index(text, WG_ENC_PREFIX) == 0)
		return null;
	return match(text, /^\[(I|i)nterface\]/) ? body : null;
};

export function wg_enc_payload_valid(body) {
	if (type(body) != 'string' || index(body, WG_ENC_PREFIX) != 0)
		return false;
	let b64 = replace(trim(substr(body, length(WG_ENC_PREFIX))), /\s+/g, '');
	return length(b64) >= 48 && !match(b64, /[^A-Za-z0-9+\/=]/);
};

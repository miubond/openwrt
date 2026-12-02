'use strict';
/** Pure helpers for cloud report (host-testable without ubus/vpn). */

export function mac_ok(value) {
	return type(value) == 'string' && !!match(lc(value), /^([0-9a-f]{2}:){5}[0-9a-f]{2}$/);
};

export function derive_imei(mac, override) {
	if (type(override) == 'string') {
		let v = trim(override);
		if (length(v) >= 8 && length(v) <= 32 && match(v, /^[0-9A-Za-z]+$/))
			return v;
	}
	if (!mac_ok(mac))
		return '';
	return replace(uc(mac), ':', '');
};

export function default_state() {
	return {
		amound_end: 0,
		amound_start: 0,
		last_wan_bytes: 0,
		traffic_remainder: 0,
		counter_boot: '',
		device_imei: '',
		pending_command: {},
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
	base.last_wan_bytes = int(base.last_wan_bytes || 0);
	base.vpn_status = int(base.vpn_status || 0) ? 1 : 0;
	base.limitspeed = int(base.limitspeed || 0);
	base.client_max = int(base.client_max || 0);
	base.serial_num = int(base.serial_num || 0);
	if (type(base.vpn_account) != 'string') base.vpn_account = '';
	if (type(base.vpn_key) != 'string') base.vpn_key = '';
	return base;
};

export function parse_response(raw) {
	if (type(raw) != 'string')
		die('应答无效');
	let line = trim(split(raw, '\n')[0] || '');
	if (!length(line))
		die('应答为空');
	let doc = json(line);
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
	if (doc.command != null) {
		if (type(doc.command) != 'object')
			die('command 无效');
		command_obj = doc.command;
	}
	return { status, nexttime, command: command_obj };
};

export function build_report(fields) {
	if (type(fields) != 'object' || !length(fields.IMEI || ''))
		die('缺少 IMEI');
	return {
		IMEI: fields.IMEI,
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
};

export function report_json(fields) {
	return sprintf('%J', build_report(fields));
};

export function traffic_after_delta(state, wan_bytes) {
	let s = normalize_state(state);
	let total = int(wan_bytes);
	if (total < 0)
		return s;
	if (s.last_wan_bytes >= 0) {
		let bytes = (total >= s.last_wan_bytes ? total - s.last_wan_bytes : total) + int(s.traffic_remainder || 0);
		let delta_kb = int(bytes / 1024);
		s.amound_end = int(s.amound_end || 0) + delta_kb;
		s.traffic_remainder = bytes % 1024;
	}
	s.last_wan_bytes = total;
	if (s.amound_end < s.amound_start)
		s.amound_end = s.amound_start;
	return s;
};

export function vpn_fields_present(cmd) {
	return type(cmd) == 'object' &&
		(cmd.vpn_status != null || cmd.vpn_file != null || cmd.vpn_account != null || cmd.vpn_key != null);
};

/** Reboot clears serial_num only; traffic and cloud policy fields persist. */
export function boot_reset_serial(state) {
	let s = normalize_state(state);
	s.serial_num = 0;
	// Kernel counters belong to this boot; never subtract a previous boot's value.
	s.last_wan_bytes = 0;
	return s;
};

const COMMAND_FIELDS = ['ssid','key','hidden','amound_end','limitspeed','client_max',
	'server','port','vpn_file','vpn_account','vpn_key','vpn_status'];

export function filter_command(command_obj, unknown) {
	if (type(command_obj) != 'object') die('command 无效');
	let out = {};
	for (let k in keys(command_obj)) {
		if (index(COMMAND_FIELDS, k) < 0) { if (unknown) unknown(k); continue; }
		let v = command_obj[k];
		if (index(['ssid','key','server','vpn_file','vpn_account','vpn_key'], k) >= 0) {
			if (type(v) != 'string' || length(v) > (k == 'vpn_file' ? 2048 : 256) || index(v, '\x00') >= 0)
				die('command 字符串无效: ' + k);
		} else if (type(v) != 'int' || v < 0 || v > 9007199254740991) die('command 数值无效: ' + k);
		if ((k == 'hidden' || k == 'vpn_status') && v != 0 && v != 1) die('command 开关无效');
		if (k == 'ssid' && (length(v) < 1 || length(v) > 32)) die('ssid 无效');
		if (k == 'server' && (!length(v) || length(v) > 253 || !match(v, /^[A-Za-z0-9.:\-]+$/))) die('server 无效');
		if (k == 'port' && (v < 1 || v > 65535)) die('port 无效');
		if (k == 'client_max' && v > 2007) die('client_max 无效');
		if (k == 'limitspeed' && v > 1000000) die('limitspeed 无效');
		out[k] = v;
	}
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

export function vpn_connected(client) {
	return client?.up == true && client.latestHandshake > 0 &&
		client.handshakeAgeSec >= 0 && client.handshakeAgeSec <= 180;
};

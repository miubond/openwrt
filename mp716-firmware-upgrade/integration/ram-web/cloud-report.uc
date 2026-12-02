'use strict';
/**
 * Cloud router report client (TCP preferred, HTTP fallback via helper).
 * IMEI: LAN MAC without colons (uppercase); optional UCI mp716_cloud.main.imei.
 */
import { readfile, writefile, mkdir, chmod, stat, unlink } from 'fs';
import { cursor } from 'uci';
import { connect } from 'ubus';
import { command, acquire, release, expire, blocking_pending } from '/usr/share/mp716/admin-state.uc';
import { models, sync_network } from '/usr/share/mp716/vpn.uc';
import {
	parse_client_conf, validate_client, wg_models, wg_context, wg_require, wg_status, WG_CLIENT_IF,
} from '/usr/share/mp716/wireguard.uc';
import {
	mac_ok, derive_imei, default_state, normalize_state, parse_response, report_json,
	traffic_after_delta, vpn_fields_present, boot_reset_serial,
	filter_command, vpn_url_allowed, vpn_connected,
} from '/usr/share/mp716/cloud-report-lib.uc';

const STATE_DIR = '/etc/mp716-cloud';
const STATE_FILE = STATE_DIR + '/state.json';
const WG_CONF = STATE_DIR + '/wgclient.conf';
const IO_HELPER = '/usr/share/mp716/cloud-report-io.sh';
const DEFAULT_SERVER = 'vpn.x.cloudlink.hk';
const DEFAULT_PORT = 9527;
const DEFAULT_NEXT = 60;

function quote(s) {
	return "'" + replace(sprintf('%s', s), "'", "'\\''") + "'";
}

function logmsg(msg) {
	command('logger -t mp716-cloud-report ' + quote(substr(sprintf('%s', msg), 0, 200)));
}

export function b64_encode(text) {
	mkdir('/tmp/mp716-cloud', 0700);
	writefile('/tmp/mp716-cloud/b64.in', type(text) == 'string' ? text : '');
	let r = command('base64 /tmp/mp716-cloud/b64.in 2>/dev/null || busybox base64 /tmp/mp716-cloud/b64.in 2>/dev/null || openssl base64 -A -in /tmp/mp716-cloud/b64.in 2>/dev/null');
	unlink('/tmp/mp716-cloud/b64.in');
	return replace(trim(r.output || ''), /\s+/g, '');
};

export function b64_decode(text) {
	if (type(text) != 'string' || !length(text))
		return '';
	mkdir('/tmp/mp716-cloud', 0700);
	writefile('/tmp/mp716-cloud/b64.in', text);
	let r = command('base64 -d /tmp/mp716-cloud/b64.in 2>/dev/null || busybox base64 -d /tmp/mp716-cloud/b64.in 2>/dev/null || openssl base64 -d -A -in /tmp/mp716-cloud/b64.in 2>/dev/null');
	unlink('/tmp/mp716-cloud/b64.in');
	if (r.code != 0)
		die('Base64 解码失败');
	return r.output || '';
};

export function load_state() {
	let raw = readfile(STATE_FILE, 65537);
	if (!stat(STATE_FILE))
		return default_state();
	if (!raw || length(raw) > 65536) die('云端状态文件损坏，保留原文件等待恢复');
	try {
		let doc = json(raw);
		if (type(doc) != 'object' || type(doc.amound_end) != 'int' || doc.amound_end < 0 ||
			type(doc.amound_start) != 'int' || doc.amound_start < 0) die('invalid state');
		return normalize_state(doc);
	}
	catch (e) { die('云端状态文件损坏，保留原文件等待恢复'); }
};

export function save_state(state) {
	mkdir(STATE_DIR, 0700);
	chmod(STATE_DIR, 0700);
	let body = sprintf('%J\n', normalize_state(state));
	if (writefile(STATE_FILE + '.tmp', body) != length(body)) {
		unlink(STATE_FILE + '.tmp');
		die('无法完整保存云上报状态');
	}
	chmod(STATE_FILE + '.tmp', 0600);
	let r = command('/usr/sbin/mp716-cloud-agent --store ' + quote(STATE_FILE + '.tmp') + ' ' + quote(STATE_FILE));
	if (r.code != 0)
		die('无法保存云上报状态');
	chmod(STATE_FILE, 0600);
};

function ensure_cloud_uci(c) {
	if (!stat('/etc/config/mp716_cloud')) {
		writefile('/etc/config/mp716_cloud',
			"config main 'main'\n\toption enabled '0'\n\toption server '" + DEFAULT_SERVER +
			"'\n\toption port '" + DEFAULT_PORT + "'\n\toption http_port '80'\n\toption allow_http_fallback '0'\n\toption secret ''\n\toption imei ''\n\toption http_path '/api/v1/router/report'\n");
		chmod('/etc/config/mp716_cloud', 0600);
		c.load('mp716_cloud');
	}
	if (!c.get('mp716_cloud', 'main'))
		c.set('mp716_cloud', 'main', 'main');
}

function cloud_cfg(c) {
	return {
		// Neither installed reporting transport authenticates the server. Keep
		// reports and cloud commands disabled even for restored configurations.
		enabled: false,
		server: trim(c.get('mp716_cloud', 'main', 'server') || DEFAULT_SERVER),
		port: int(c.get('mp716_cloud', 'main', 'port') || DEFAULT_PORT),
		http_port: int(c.get('mp716_cloud', 'main', 'http_port') || 80),
		secret: trim(c.get('mp716_cloud', 'main', 'secret') || ''),
		imei: trim(c.get('mp716_cloud', 'main', 'imei') || ''),
		http_path: trim(c.get('mp716_cloud', 'main', 'http_path') || '/api/v1/router/report'),
		allow_http: false,
	};
}

function lan_mac(c, bus) {
	let mac = lc(trim(c.get('network', 'lan', 'macaddr') || ''));
	if (mac_ok(mac)) return mac;
	try {
		let st = bus?.call('network.device', 'status', { name: 'br-lan' });
		mac = lc(trim(st?.macaddr || ''));
		if (mac_ok(mac)) return mac;
	} catch (e) {}
	try {
		let board = json(readfile('/etc/board.json') || '{}');
		mac = lc(trim(board.network?.lan?.macaddr || board.network?.wan?.macaddr || ''));
	} catch (e) { mac = ''; }
	return mac_ok(mac) ? mac : '';
}

function lan_ip(c) {
	let ip = trim(c.get('network', 'lan', 'ipaddr') || '');
	return split(ip, '/')[0] || '192.168.199.1';
}

function wifi_fields(c) {
	let ssid = '', key = '', hidden = 0, conn = 0, ap = null;
	c.foreach('wireless', 'wifi-iface', (row) => {
		if (ap || (row.disabled ?? '0') == '1') return;
		if ((row.mode || 'ap') != 'ap') return;
		ap = row;
	});
	if (ap) {
		ssid = ap.ssid || '';
		key = ap.key || '';
		hidden = (ap.hidden || '0') == '1' ? 1 : 0;
	}
	let st = command("iw dev 2>/dev/null | awk '/Interface/{iface=$2} /type AP/{print iface}' | head -1");
	let ifname = trim(st.output || '');
	if (length(ifname)) {
		let assoc = command('iw dev ' + quote(ifname) + ' station dump 2>/dev/null | grep -c "^Station " || true');
		conn = int(trim(assoc.output || '0'));
	}
	return { ssid, key: b64_encode(key), hidden, conn_cnt: conn };
}

function active_wan(bus) {
	let selected = null;
	for (let name in ['wan', 'wan_usb']) {
		let st = bus?.call('network.interface.' + name, 'status', {});
		if (st?.up && (!selected || int(st.metric || 0) < int(selected.metric || 0))) selected = st;
	}
	return selected;
}

function wan_byte_total(bus) {
	try {
		let st = active_wan(bus);
		let dev = st?.l3_device || st?.device;
		if (type(dev) == 'string' && length(dev) && match(dev, /^[A-Za-z0-9_.-]+$/)) {
			let rx = int(trim(readfile('/sys/class/net/' + dev + '/statistics/rx_bytes', 64) || '0'));
			let tx = int(trim(readfile('/sys/class/net/' + dev + '/statistics/tx_bytes', 64) || '0'));
			if (rx >= 0 && tx >= 0) return rx + tx;
		}
	} catch (e) {}
	return -1;
}

function network_ready(bus) {
	try {
		if (bus?.call('network.interface.wan', 'status', {})?.up)
			return true;
	} catch (e) {}
	return length(trim(command('ip -4 route show default 2>/dev/null | head -1').output || '')) > 0;
}

function io_exchange(cfg, body) {
	mkdir('/tmp/mp716-cloud', 0700);
	let body_path = '/tmp/mp716-cloud/report.json';
	let secret_path = '/tmp/mp716-cloud/secret';
	writefile(body_path, body);
	writefile(secret_path, cfg.secret || '');
	chmod(body_path, 0600);
	chmod(secret_path, 0600);
	let cmd = IO_HELPER + ' auto ' + quote(cfg.server) + ' ' + cfg.port + ' ' + cfg.http_port + ' ' +
		quote(secret_path) + ' ' + quote(body_path) + ' ' + quote(cfg.http_path);
	let r = command(cmd);
	unlink(secret_path);
	if (r.code != 0)
		die('上报通信失败: ' + trim(r.output || ('exit ' + r.code)));
	return r.output || '';
}

function download_text(url) {
	if (!vpn_url_allowed(url, cloud_cfg(cursor()).server))
		die('vpn_file URL 无效');
	mkdir('/tmp/mp716-cloud', 0700);
	let out = '/tmp/mp716-cloud/wg.conf';
	// curl does not follow redirects without -L. Limit time and bytes, verify TLS.
	let r = command('timeout 30 curl --fail --silent --show-error --proto =http,https --max-time 25 --max-filesize 8192 -o ' +
		quote(out) + ' -- ' + quote(url) + ' 2>/tmp/mp716-cloud/wget.err');
	if (r.code != 0 || !stat(out)) {
		unlink(out);
		die('下载 WireGuard 配置失败');
	}
	let raw = readfile(out, 8193);
	unlink(out);
	if (!raw || length(raw) > 8192)
		die('WireGuard 配置过大或为空');
	parse_client_conf(raw); // Validate before touching the last usable configuration.
	return raw;
}

function wifi_apply(cmd) {
	let c = cursor();
	let ap = 'default_radio0';
	if (!c.get('wireless', ap)) {
		c.foreach('wireless', 'wifi-iface', (row) => {
			if ((row.mode || 'ap') == 'ap' && (row.disabled ?? '0') != '1')
				ap = row['.name'];
		});
	}
	if (!c.get('wireless', ap) && !c.set('wireless', ap, 'wifi-iface'))
		die('无法准备无线接口');
	if (cmd.ssid != null) {
		if (type(cmd.ssid) != 'string' || length(cmd.ssid) < 1 || length(cmd.ssid) > 32)
			die('ssid 无效');
		c.set('wireless', ap, 'ssid', cmd.ssid);
	}
	if (cmd.key != null) {
		let plain = b64_decode(cmd.key);
		if (length(plain) < 8 || length(plain) > 63)
			die('WiFi 密码长度无效');
		c.set('wireless', ap, 'key', plain);
		let encryption = c.get('wireless', ap, 'encryption') || '';
		c.set('wireless', ap, 'encryption', match(encryption, /^(psk|sae)/) ? encryption : 'psk2+ccmp');
	}
	if (cmd.hidden != null)
		c.set('wireless', ap, 'hidden', int(cmd.hidden) ? '1' : '0');
	if (cmd.client_max != null) {
		if (cmd.client_max == 0) c.delete('wireless', ap, 'max_num_sta');
		else c.set('wireless', ap, 'max_num_sta', sprintf('%d', cmd.client_max));
	}
	if (!c.commit('wireless'))
		die('无法提交无线配置');
	if (command('wifi reload >/dev/null 2>&1').code != 0) die('无线重载失败');
}

function enforce_client_max(max) {
	max = int(max || 0);
	if (max <= 0) return;
	let ifname = trim(command("iw dev 2>/dev/null | awk '/Interface/{iface=$2} /type AP/{print iface}' | head -1").output || '');
	if (!length(ifname)) return;
	let dump = command('iw dev ' + quote(ifname) + ' station dump 2>/dev/null');
	let macs = [];
	for (let line in split(dump.output || '', '\n')) {
		let m = match(line, /^Station ([0-9a-f:]{17}) /);
		if (m) push(macs, m[1]);
	}
	while (length(macs) > max) {
		let victim = pop(macs);
		command('iw dev ' + quote(ifname) + ' station del ' + quote(victim) + ' >/dev/null 2>&1');
	}
}

function apply_limitspeed(value, server, port) {
	value = int(value);
	let c = cursor();
	if (value <= 1) {
		if (stat('/etc/config/sqm') && c.get('sqm', 'mp716_wan')) {
			c.set('sqm', 'mp716_wan', 'enabled', '0');
			if (!c.commit('sqm')) die('无法停用限速');
			if (command('/etc/init.d/sqm restart >/dev/null 2>&1').code != 0) die('无法清理限速');
		}
		if (value == 0) {
			command('nft delete table inet mp716_cloud_limit 2>/dev/null || true');
			return;
		}
	}
	if (value == 1) {
		let resolve = command('resolveip -t 5 ' + quote(server) + ' 2>/dev/null');
		let ips = filter(split(trim(resolve.output || ''), '\n'), (ip) => !!match(ip, /^[0-9A-Fa-f:.]+$/));
		if (!length(ips)) die('无法解析限速服务器');
		let rules = command('nft list table inet mp716_cloud_limit >/dev/null 2>&1').code == 0 ? 'delete table inet mp716_cloud_limit\n' : '';
		rules += 'table inet mp716_cloud_limit {\n  chain forward {\n'
			+ '    type filter hook forward priority -10; policy accept;\n';
		for (let ip in ips)
			rules += sprintf('    iifname "br-lan" %s daddr %s tcp dport %d accept\n', index(ip, ':') >= 0 ? 'ip6' : 'ip', ip, port);
		// Drop existing as well as new LAN internet flows; router OUTPUT (TCP,
		// DNS, WG UDP and config download) remains available to the agent.
		rules += '    iifname "br-lan" oifname != "br-lan" drop\n';
		rules += '  }\n}\n';
		writefile('/tmp/mp716-cloud/limit.nft', rules);
		if (command('nft -f /tmp/mp716-cloud/limit.nft').code != 0) die('断网策略应用失败');
		return;
	}
	if (!stat('/etc/config/sqm')) {
		writefile('/etc/config/sqm', '');
		chmod('/etc/config/sqm', 0644);
		c.load('sqm');
	}
	if (!c.get('sqm', 'mp716_wan') && !c.set('sqm', 'mp716_wan', 'queue'))
		die('无法创建 QoS 队列');
	let bus = connect();
	let wan = active_wan(bus);
	let device = wan?.l3_device || wan?.device;
	if (!device || !match(device, /^[A-Za-z0-9_.-]+$/)) die('WAN 设备不可用');
	c.set('sqm', 'mp716_wan', 'interface', device);
	c.set('sqm', 'mp716_wan', 'enabled', '1');
	// Wire protocol KB/s -> SQM kbit/s (1 KB = 1024 bytes).
	c.set('sqm', 'mp716_wan', 'download', sprintf('%d', int(value * 8192 / 1000)));
	c.set('sqm', 'mp716_wan', 'upload', sprintf('%d', int(value * 8192 / 1000)));
	c.set('sqm', 'mp716_wan', 'qdisc', 'cake');
	c.set('sqm', 'mp716_wan', 'script', 'piece_of_cake.qos');
	if (!c.commit('sqm'))
		die('无法提交限速');
	if (command('/etc/init.d/sqm restart >/dev/null 2>&1').code != 0) die('限速应用失败');
	command('nft delete table inet mp716_cloud_limit 2>/dev/null || true');
}

function save_wg_client(c, cfg) {
	if (!stat('/etc/config/mp716_vpn')) {
		writefile('/etc/config/mp716_vpn', '');
		chmod('/etc/config/mp716_vpn', 0600);
		c.load('mp716_vpn');
	}
	if (!c.get('mp716_vpn', 'wgclient'))
		c.set('mp716_vpn', 'wgclient', 'vpn');
	if (!c.set('mp716_vpn', 'wgclient', 'data', sprintf('%J', cfg)))
		die('无法保存云控 WireGuard');
	if (!c.commit('mp716_vpn'))
		die('无法提交云控 WireGuard');
}

function wg_disconnect(bus) {
	let c = cursor();
	let m = models(c);
	m.wg = wg_models(c);
	let cfg = { ...m.wg.wgclient, enabled: false };
	save_wg_client(c, cfg);
	m.wg.wgclient = cfg;
	sync_network(c, m, bus);
	if (!c.commit('network') || !c.commit('firewall')) die('无法提交 WireGuard 网络配置');
	chmod('/etc/config/network', 0600);
	command('/bin/ubus call network reload >/dev/null 2>&1 || true');
	command('/etc/init.d/firewall reload >/dev/null 2>&1 || true');
	command('/bin/ubus call network.interface.' + WG_CLIENT_IF + ' down >/dev/null 2>&1 || true');
}

function wg_connect_from_conf(bus, raw, enable) {
	wg_require();
	let parsed = parse_client_conf(raw);
	let input = parsed.config;
	input.enabled = true; // Validate required fields even when saving a stopped tunnel.
	if (input.routeMode == 'global')
		input.allowGlobalRoute = true;
	let c = cursor();
	let m = models(c);
	m.wg = wg_models(c);
	let cfg = validate_client(input, m.wg.wgclient, wg_context(c, bus, m));
	cfg.enabled = !!enable;
	if (cfg.routeMode == 'global')
		cfg.allowGlobalRoute = true;
	save_wg_client(c, cfg);
	m.wg.wgclient = cfg;
	sync_network(c, m, bus);
	if (!c.commit('network') || !c.commit('firewall')) die('无法提交 WireGuard 网络配置');
	chmod('/etc/config/network', 0600);
	if (command('/bin/ubus call network reload >/dev/null 2>&1').code != 0) die('WireGuard 网络重载失败');
	if (command('/etc/init.d/firewall reload >/dev/null 2>&1').code != 0) die('WireGuard 防火墙重载失败');
	if (enable) {
		if (command('/bin/ubus call network.interface.' + WG_CLIENT_IF + ' up >/dev/null 2>&1').code != 0) die('WireGuard 启动失败');
		writefile('/tmp/mp716-cloud/last-vpn-attempt', split(readfile('/proc/uptime') || '0', ' ')[0]);
	} else {
		command('/bin/ubus call network.interface.' + WG_CLIENT_IF + ' down >/dev/null 2>&1 || true');
	}
}

function apply_vpn(cmd, state, bus) {
	let desired = cmd.vpn_status ?? state.vpn_status;
	// Explicit stop survives a failed download and must never auto-reconnect.
	if (cmd.vpn_status == 0) { state.vpn_status = 0; save_state(state); }
	wg_disconnect(bus);
	let raw = cmd.vpn_file != null ? download_text(cmd.vpn_file) : readfile(WG_CONF, 8193);
	if (!raw && desired == 1) die('缺少 WireGuard 配置');
	if (raw) {
		// Full semantic validation precedes promotion of the last usable conf.
		wg_connect_from_conf(bus, raw, false);
		if (cmd.vpn_file != null) {
			if (writefile(WG_CONF + '.new', raw) != length(raw)) die('无法暂存 WireGuard 配置');
			chmod(WG_CONF + '.new', 0600);
			if (command('/usr/sbin/mp716-cloud-agent --store ' + quote(WG_CONF + '.new') + ' ' + quote(WG_CONF)).code != 0)
				die('无法保存 WireGuard 配置');
		}
	}
	state.vpn_status = desired;
	if (cmd.vpn_account != null) state.vpn_account = cmd.vpn_account;
	if (cmd.vpn_key != null) state.vpn_key = cmd.vpn_key;
	save_state(state);
	if (desired == 1) wg_connect_from_conf(bus, raw, true);
}

export function apply_command(cmd, state, cfg, bus) {
	cmd = filter_command(cmd, (k) => logmsg('ignored unknown command field: ' + k));
	if (cmd.key != null) {
		let plain = b64_decode(cmd.key);
		if (length(plain) < 8 || length(plain) > 63 || index(plain, '\x00') >= 0 || match(plain, /[\r\n]/)) die('WiFi 密码无效');
	}
	cmd = { ...state.pending_command, ...cmd };
	state.pending_command = cmd;
	save_state(state);
	let queue = [], reconnect = false;
	if (cmd.ssid != null || cmd.key != null || cmd.hidden != null || cmd.client_max != null)
		push(queue, { name: 'wifi', run: () => {
			wifi_apply(cmd);
			if (cmd.client_max != null) { state.client_max = cmd.client_max; enforce_client_max(state.client_max); }
		} });
	if (cmd.amound_end != null) push(queue, { name: 'traffic', run: () => {
		state.amound_end = cmd.amound_end; state.amound_start = cmd.amound_end;
		state.traffic_remainder = 0;
	} });
	if (cmd.server != null || cmd.port != null) push(queue, { name: 'endpoint', run: () => {
		let c = cursor(); ensure_cloud_uci(c);
		if (cmd.server != null) c.set('mp716_cloud', 'main', 'server', cmd.server);
		if (cmd.port != null) c.set('mp716_cloud', 'main', 'port', sprintf('%d', cmd.port));
		if (!c.commit('mp716_cloud')) die('服务器配置提交失败');
		cfg.server = cmd.server ?? cfg.server; cfg.port = cmd.port ?? cfg.port;
		reconnect = true;
	} });
	if (cmd.limitspeed != null || ((cmd.server != null || cmd.port != null) && state.limitspeed == 1))
		push(queue, { name: 'qos', run: () => {
			let value = cmd.limitspeed ?? state.limitspeed;
			apply_limitspeed(value, cfg.server, cfg.port); state.limitspeed = value;
		} });
	if (vpn_fields_present(cmd)) push(queue, { name: 'vpn', run: () => apply_vpn(cmd, state, bus) });
	// One task per subsystem, serialized with the Web configuration lock.
	for (let task in queue) {
		try {
			task.run();
			let fields = task.name == 'wifi' ? ['ssid','key','hidden','client_max'] :
				task.name == 'traffic' ? ['amound_end'] : task.name == 'endpoint' ? ['server','port'] :
				task.name == 'qos' ? ['limitspeed'] : ['vpn_file','vpn_status','vpn_account','vpn_key'];
			for (let k in fields) delete state.pending_command[k];
			save_state(state);
		}
		catch (e) { logmsg('task failed: ' + task.name); }
	}
	return { state, reconnect };
};

function actual_vpn_status(bus) {
	try { return vpn_connected(wg_status(bus, wg_models(cursor()))?.client) ? 1 : 0; }
	catch (e) { return 0; }
}

export function cmd_health() {
	if (!cloud_cfg(cursor()).enabled) return 0;
	let now = int(split(readfile('/proc/uptime') || '0', ' ')[0]);
	let last = int(readfile('/tmp/mp716-cloud/last-health') || '-30');
	if (now >= last && now - last < 30) return 0;
	if (!acquire()) return 0;
	try {
		expire();
		if (!blocking_pending()) {
			writefile('/tmp/mp716-cloud/last-health', sprintf('%d', now));
			let state = load_state();
			if (length(keys(state.pending_command || {}))) apply_command(state.pending_command, state, cloud_cfg(cursor()), connect());
			vpn_reconnect_if_needed(state, connect());
			enforce_client_max(state.client_max);
		}
	} catch (e) { release(); die(e); }
	release();
	return 0;
};

function vpn_reconnect_if_needed(state, bus) {
	if (state.vpn_status != 1) {
		if (wg_models(cursor()).wgclient.enabled) wg_disconnect(bus);
		return;
	}
	let now = int(split(readfile('/proc/uptime') || '0', ' ')[0]);
	let last = int(readfile('/tmp/mp716-cloud/last-vpn-attempt') || '-30');
	if (now >= last && now - last < 30) return;
	try {
		let c = cursor();
		let m = models(c);
		m.wg = wg_models(c);
		if (vpn_connected(wg_status(bus, m.wg)?.client))
			return;
	} catch (e) {}
	let conf = readfile(WG_CONF, 8193);
	if (!conf) return;
	try { wg_disconnect(bus); wg_connect_from_conf(bus, conf, true); }
	catch (e) { logmsg('vpn reconnect: ' + (e.message || e)); }
}

/** Boot: restore traffic/VPN/limitspeed; serial_num restarts at 0. */
export function boot_restore() {
	let c = cursor();
	let cfg = cloud_cfg(c);
	if (!cfg.enabled) return 0;
	mkdir(STATE_DIR, 0700);
	chmod(STATE_DIR, 0700);
	mkdir('/tmp/mp716-cloud', 0700);
	let previous = load_state();
	let state = boot_reset_serial(previous);
	let boot = trim(readfile('/proc/sys/kernel/random/boot_id') || '');
	if (boot && previous.counter_boot == boot) state.last_wan_bytes = previous.last_wan_bytes;
	state.counter_boot = boot;
	save_state(state);
	let bus = connect();
	try {
		if (state.limitspeed)
			apply_limitspeed(state.limitspeed, cfg.server, cfg.port);
	} catch (e) { logmsg('boot limitspeed: ' + (e.message || e)); }
	try {
		if (state.client_max > 0)
			wifi_apply({client_max: state.client_max});
	} catch (e) { logmsg('boot client_max: ' + (e.message || e)); }
	try {
		vpn_reconnect_if_needed(state, bus);
	} catch (e) { logmsg('boot vpn: ' + (e.message || e)); }
	print('OK\n');
	return 0;
};

export function cmd_wan_ready() {
	let bus = connect();
	if (bus && network_ready(bus)) {
		print('READY\n');
		return 0;
	}
	print('NOT_READY\n');
	return 1;
};

export function cmd_endpoint() {
	let cfg = cloud_cfg(cursor());
	if (!cfg.enabled) return 1;
	print(sprintf("SERVER=%s\nPORT=%d\nHTTP_PORT=%d\nHTTP_PATH=%s\nSECRET=%s\nALLOW_HTTP=%s\n",
		cfg.server, cfg.port, cfg.http_port, cfg.http_path, cfg.secret,
		cfg.allow_http ? '1' : '0'));
	return 0;
};

/** Build report JSON to /tmp/mp716-cloud/report.json; persist traffic update. */
export function cmd_prepare() {
	let c = cursor();
	let cfg = cloud_cfg(c);
	if (!cfg.enabled) {
		print('DISABLED\n');
		return 0;
	}
	let bus = connect();
	if (!bus || !network_ready(bus)) {
		print('NOT_READY\n');
		return 1;
	}
	cmd_health();
	let state = load_state();
	state = traffic_after_delta(state, wan_byte_total(bus));
	save_state(state);
	let mac = lan_mac(c, bus);
	let imei = state.device_imei || derive_imei(mac, cfg.imei);
	if (!length(imei)) {
		logmsg('IMEI unavailable');
		print('ERROR imei\n');
		return 1;
	}
	if (!state.device_imei) { state.device_imei = imei; save_state(state); }
	let wifi = wifi_fields(c);
	let body = report_json({
		IMEI: imei,
		MAC: uc(mac),
		amound_start: state.amound_start,
		amound_end: state.amound_end,
		ssid: wifi.ssid,
		key: wifi.key,
		hidden: wifi.hidden,
		conn_cnt: wifi.conn_cnt,
		gateway_ipaddr: lan_ip(c),
		limitspeed: state.limitspeed,
		serial_num: state.serial_num,
		vpn_account: state.vpn_account,
		vpn_key: state.vpn_key,
		vpn_status: actual_vpn_status(bus),
	});
	mkdir('/tmp/mp716-cloud', 0700);
	if (writefile('/tmp/mp716-cloud/report.json', body) != length(body)) die('无法暂存上报');
	chmod('/tmp/mp716-cloud/report.json', 0600);
	print('OK\n');
	return 0;
};

/** Validate response file, apply command, bump serial, print NEXT=. */
export function cmd_handle(path) {
	let c = cursor();
	let cfg = cloud_cfg(c);
	if (!cfg.enabled) return 1;
	let raw = readfile(path || '', 65537);
	if (!raw) die('应答文件缺失');
	let resp = parse_response(raw);
	let bus = connect();
	let state = load_state();
	let reconnect = false;
	if (resp.status != 0) { print('NEXT=0\n'); return 0; }
	if (resp.command) {
		if (!acquire()) die('配置忙，请重试');
		try {
			expire();
			if (blocking_pending()) die('Web 配置等待确认');
			let applied = apply_command(resp.command, state, cfg, bus);
			state = applied.state;
			reconnect = applied.reconnect;
		} catch (e) { release(); die(e); }
		release();
	}
	state.amound_start = state.amound_end;
	state.serial_num = int(state.serial_num || 0) + 1;
	save_state(state);
	if (state.client_max > 0)
		enforce_client_max(state.client_max);
	if (reconnect) print('RECONNECT=1\n');
	print(sprintf('NEXT=%d\n', resp.nexttime));
	return 0;
};

/** One-shot tick (compat): prepare + auto IO + handle. */
export function report_once() {
	let c = cursor();
	let cfg = cloud_cfg(c);
	if (!cfg.enabled) {
		print('NEXT=300\n');
		return 0;
	}
	if (cmd_prepare() != 0) {
		print('NEXT=15\n');
		return 1;
	}
	let body = readfile('/tmp/mp716-cloud/report.json', 65537) || '';
	let raw;
	try { raw = io_exchange(cfg, body); }
	catch (e) {
		logmsg(e.message || e);
		print('NEXT=30\n');
		return 1;
	}
	mkdir('/tmp/mp716-cloud', 0700);
	writefile('/tmp/mp716-cloud/response.json', raw);
	try { return cmd_handle('/tmp/mp716-cloud/response.json'); }
	catch (e) {
		logmsg(e.message || e);
		print('NEXT=30\n');
		return 1;
	}
};

let mode = ARGV[0] || 'tick';
if (mode == 'boot')
	boot_restore();
else if (mode == 'health')
	cmd_health();
else if (mode == 'wan-ready')
	cmd_wan_ready();
else if (mode == 'endpoint')
	exit(cmd_endpoint());
else if (mode == 'prepare')
	exit(cmd_prepare());
else if (mode == 'handle')
	exit(cmd_handle(ARGV[1]));
else if (mode == 'tick')
	report_once();
else
	die('unknown mode: ' + mode);

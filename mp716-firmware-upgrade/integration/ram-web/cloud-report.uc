'use strict';
/**
 * Report via HTTPS, HTTP telemetry, or TCP on a trusted local network.
 * IMEI: read the modem, or use the hardware IMEI configured by the operator.
 */
import { readfile, writefile, mkdir, mkdtemp, chmod, stat, rename, unlink, rmdir } from 'fs';
import { cursor } from 'uci';
import { connect } from 'ubus';
import { command, acquire, release, expire, blocking_pending } from '/usr/share/mp716/admin-state.uc';
import { active_wan_device, active_wan_status } from '/usr/share/mp716/network-values.uc';
import { request as https_request, telemetry_request } from '/usr/share/mp716/cloud-https.uc';
import { refresh_cloud_wan_routes } from '/usr/share/mp716/cloud-wan.uc';
import { read_modem_imei } from '/usr/share/mp716/modem-imei.uc';
import { firmware_version } from '/usr/share/mp716/build-meta.uc';
import { models, sync_network } from '/usr/share/mp716/vpn.uc';
import {
	parse_cloud_client_conf, validate_client, cidr4, ipv6_addr, wg_defaults, wg_models, wg_context, wg_require, wg_status, WG_CLIENT_IF
} from '/usr/share/mp716/wireguard.uc';
import {
	mac_ok, default_state, normalize_state, bind_device_identity, bind_command_endpoint, parse_response, report_json,
	traffic_after_delta, limitspeed_scope, vpn_fields_present, vpn_observation,
	filter_command, filter_vpn_only_command, configured_report_endpoint, migration_endpoint, report_imei, report_device_id, vpn_url_allowed, vpn_connected, wifi_key_reporting,
	stage_command_ack, complete_access_ack, reject_access_command, apply_pending_qos, terminal_cutoff_active, wan_tcp_input_allowed, wan_ssh_port, wan_web_endpoints,
	access_fields_present, wan_web_ports, root_password_set, shadow_with_root_hash,
	WG_ENC_PREFIX, WG_ENC_OVERHEAD, wg_download_require_encrypted, wg_plaintext_conf, wg_enc_payload_valid
} from '/usr/share/mp716/cloud-report-lib.uc';
import { save_web_password_hash, web_login_account, web_password_hash_valid } from '/usr/share/mp716/auth-bootstrap.uc';
import { recovery_telemetry, recovery_supervisor_tick } from '/usr/share/mp716/recovery-supervisor.uc';
import { firmware_job_busy } from '/usr/share/mp716/firmware-job.uc';

const STATE_DIR = '/etc/mp716-cloud';
const STATE_FILE = STATE_DIR + '/state.json';
const WG_CONF = STATE_DIR + '/wgclient.conf';
const REPORT_FILE = '/tmp/mp716-cloud/report.json';
const REPORT_ENDPOINT_FILE = '/tmp/mp716-cloud/report.endpoint';
const RESPONSE_FILE = '/tmp/mp716-cloud/response.json';
const QOS_STAMP = '/tmp/mp716-cloud/limitspeed.scope';
const CLIENT_MAX_RELOAD = '/tmp/mp716-cloud/client-max.reload';
const HEALTH_UPLINK = '/tmp/mp716-cloud/health.uplink';
const WAN_WEB_RULE = 'mp716_wan_web';
const WAN_SSH_RULE = 'mp716_wan_ssh';
const STOCK_WEB_RULE = 'mp716_stock_http';
const WAN_WEB_LABEL = 'MP716-WAN-Web';
const WAN_SSH_LABEL = 'MP716-WAN-SSH';
const STOCK_WEB_LABEL = 'Stock-014-HTTP-management';
const FRAME_MAX = 65536;
const ACCESS_APPLY_FAIL_MAX = 5;
const WIFI_REPORT_DEFAULT_MAX_STA = 32;

function quote(s) {
	return "'" + replace(sprintf('%s', s), "'", "'\\''") + "'";
}

function logmsg(msg) {
	command('logger -t mp716-cloud-report ' + quote(substr(sprintf('%s', msg), 0, 200)));
}

function b64_encode(text) {
	mkdir('/tmp/mp716-cloud', 0700);
	writefile('/tmp/mp716-cloud/b64.in', type(text) == 'string' ? text : '');
	let r = command('base64 /tmp/mp716-cloud/b64.in 2>/dev/null || busybox base64 /tmp/mp716-cloud/b64.in 2>/dev/null || openssl base64 -A -in /tmp/mp716-cloud/b64.in 2>/dev/null');
	unlink('/tmp/mp716-cloud/b64.in');
	return replace(trim(r.output || ''), /\s+/g, '');
};

function b64_decode(text) {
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

function load_state() {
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

function save_state(state) {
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

function cloud_cfg(c) {
	let endpoint = configured_report_endpoint(trim(c.get('mp716_cloud', 'main', 'report_url') || ''),
		c.get('mp716_cloud', 'main', 'allow_trusted_tcp') == '1');
	let authenticated = endpoint?.authenticated == true;
	return {
		enabled: !!endpoint && c.get('mp716_cloud', 'main', 'enabled') == '1' &&
			(!authenticated || !!stat('/usr/share/mp716/strict-uclient-tls')),
		authenticated,
		commands: authenticated || endpoint?.transport == 'tcp',
		transport: endpoint?.transport,
		report_url: endpoint?.url,
		server: endpoint?.server,
		port: endpoint?.port,
		wg_download_host: trim(c.get('mp716_cloud', 'main', 'wg_download_host') || '') || endpoint?.server,
		secret: authenticated ? trim(c.get('mp716_cloud', 'main', 'secret') || '') : '',
		acknowledge: authenticated || (endpoint?.transport == 'tcp' && c.get('mp716_cloud', 'main', 'tcp_command_ack') == '1'),
		vpn_only: authenticated && c.get('mp716_cloud', 'main', 'vpn_only') == '1',
		report_wifi_key: c.get('mp716_cloud', 'main', 'report_wifi_key'),
		wg_split_host: trim(c.get('mp716_cloud', 'main', 'wg_split_host') || ''),
		imei_at_port: trim(c.get('mp716_cloud', 'main', 'imei_at_port') || ''),
		imei_qmi_device: trim(c.get('mp716_cloud', 'main', 'imei_qmi_device') || ''),
	};
}

function current_imei(cfg) {
	return report_imei(read_modem_imei(cfg.imei_at_port, cfg.imei_qmi_device));
}

function factory_device_id() {
	if (trim(readfile('/tmp/sysinfo/board_name') || '') != 'yunxm,mp716') return '';
	let found = [];
	for (let line in split(readfile('/proc/mtd', 4096) || '', '\n')) {
		let row = match(line, /^(mtd[0-9]+): 00010000 00010000 "[Ff]actory"$/);
		if (row) push(found, row[1]);
	}
	if (length(found) != 1) return '';
	let bytes = readfile('/dev/' + found[0] + 'ro', 10);
	if (length(bytes || '') != 10) return '';
	let id = '';
	for (let i = 4; i < 10; i++) id += sprintf('%02X', ord(bytes, i));
	return report_device_id(id);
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

function cloud_ap(c) {
	let ap = 'default_radio0';
	if (!c.get('wireless', ap)) {
		c.foreach('wireless', 'wifi-iface', (row) => {
			if ((row.mode || 'ap') == 'ap' && (row.disabled ?? '0') != '1')
				ap = row['.name'];
		});
	}
	return ap;
}

function wifi_conn_count(bus) {
	let count = 0;
	if (bus) {
		try {
			let status = bus.call('network.wireless', 'status', {});
			for (let name, radio in status || {}) {
				for (let iface in radio.interfaces || []) {
					if (iface.config?.mode != 'ap' || !match(iface.ifname || '', /^[A-Za-z0-9_.-]{1,24}$/))
						continue;
					let clients = bus.call('hostapd.' + iface.ifname, 'get_clients', {})?.clients || {};
					for (let addr, data in clients)
						if (data.assoc || data.authorized) count++;
				}
			}
			return count;
		} catch (e) { }
	}
	let ifname = trim(command("/usr/sbin/iw dev 2>/dev/null | awk '/Interface/{iface=$2} /type AP/{print iface}' | head -1").output || '');
	if (!length(ifname)) return 0;
	return int(trim(command('/usr/sbin/iw dev ' + quote(ifname) +
		' station dump 2>/dev/null | grep -c "^Station " || true').output || '0'));
}

function wifi_fields(c, include_key, bus) {
	let ap_name = cloud_ap(c);
	let ssid = '', key = '', hidden = 0, client_max = null;
	if (c.get('wireless', ap_name)) {
		ssid = c.get('wireless', ap_name, 'ssid') || '';
		key = include_key ? (c.get('wireless', ap_name, 'key') || '') : '';
		hidden = (c.get('wireless', ap_name, 'hidden') || '0') == '1' ? 1 : 0;
		let configured_max = trim(c.get('wireless', ap_name, 'max_num_sta') || '');
		if (match(configured_max, /^[1-9][0-9]{0,3}$/))
			client_max = int(configured_max);
		else if ((c.get('wireless', ap_name, 'disabled') || '0') != '1')
			client_max = WIFI_REPORT_DEFAULT_MAX_STA;
	}
	let conn = wifi_conn_count(bus);
	return { ssid, key: b64_encode(key), hidden, conn_cnt: conn, client_max };
}

function selected_wan_device(bus) {
	try {
		let dev = active_wan_device(bus);
		if (dev) return dev;
	} catch (e) {}
	try {
		let status = bus?.call('network.interface.wan6', 'status', {});
		let dev = status?.l3_device || status?.device;
		if (status?.up && type(dev) == 'string' && match(dev, /^[A-Za-z0-9_.-]+$/)) return dev;
	} catch (e) {}
	return null;
}

function wan_uplink(bus) {
	let device = selected_wan_device(bus);
	if (!device) return null;
	let ifindex = int(trim(readfile('/sys/class/net/' + device + '/ifindex', 32) || '0'));
	return ifindex > 0 ? { device, ifindex } : null;
}

function wan_sample(uplink) {
	if (!uplink) return null;
	let path = '/sys/class/net/' + uplink.device;
	let rx = trim(readfile(path + '/statistics/rx_bytes', 64) || '');
	let tx = trim(readfile(path + '/statistics/tx_bytes', 64) || '');
	if (!match(rx, /^[0-9]+$/) || !match(tx, /^[0-9]+$/) ||
		int(trim(readfile(path + '/ifindex', 32) || '0')) != uplink.ifindex) return null;
	return { ...uplink, bytes: int(rx) + int(tx) };
}

function network_ready(bus) {
	for (let name in ['wan', 'wan_usb', 'wan6']) {
		try {
			if (bus?.call('network.interface.' + name, 'status', {})?.up) return true;
		} catch (e) {}
	}
	return length(trim(command('ip -4 route show default 2>/dev/null; ip -6 route show default 2>/dev/null').output || '')) > 0;
}

function wan_report_address(bus, wan6) {
	let active;
	try { active = active_wan_status(bus); } catch (e) {}
	for (let row in active?.['ipv4-address'] || []) {
		let address = row.address;
		if (type(address) == 'string' && address != '0.0.0.0' && cidr4(address + '/32')) return address;
	}
	for (let iface in [active, wan6]) {
		if (!iface?.up) continue;
		for (let row in iface['ipv6-address'] || []) {
			let address = row.address;
			if (type(address) == 'string' && index(address, ':') >= 0 && ipv6_addr(address) &&
				!match(address, /^(fe[89ab]|ff|::(?:1)?$)/i)) return address;
		}
	}
	return '';
}

function wan_management_state(c, address) {
	let state = { web: null, ssh: null, endpoints: null }, rules = [];
	try {
		if (!c.foreach('firewall', 'rule', (rule) => push(rules, rule))) return state;
	} catch (e) { return state; }
	let listeners = [];
	try {
		if (c.foreach('uhttpd', 'uhttpd', (section) => {
			for (let endpoint in wan_web_endpoints(section, address ? [address] : [])) push(listeners, endpoint);
		})) {
			state.endpoints = [];
			for (let endpoint in listeners) {
				if (!length(filter(rules, (rule) => wan_tcp_input_allowed(rule, sprintf('%d', endpoint.port), address)))) continue;
				if (!length(filter(state.endpoints, (entry) => entry.port == endpoint.port && entry.protocol == endpoint.protocol)))
					push(state.endpoints, endpoint);
			}
			state.web = length(state.endpoints) > 0;
		}
	} catch (e) {}
	let ports = [];
	try {
		if (c.foreach('dropbear', 'dropbear', (section) => {
			let port = wan_ssh_port(section);
			if (port) push(ports, port);
		})) state.ssh = length(filter(ports, (port) => length(filter(rules, (rule) => wan_tcp_input_allowed(rule, port, address))) > 0)) > 0;
	} catch (e) {}
	return state;
}

function vpn_recent_reconnect_attempt() {
	let now = int(split(readfile('/proc/uptime') || '0', ' ')[0]);
	let last = int(readfile('/tmp/mp716-cloud/last-vpn-attempt') || '-1');
	return last >= 0 && now >= last && now - last < 30;
}

function decrypt_wg_enc1(body, secret) {
	secret = trim(secret || '');
	if (!length(secret))
		die('缺少云共享密钥，无法解密 WireGuard 配置');
	if (!wg_enc_payload_valid(body))
		die('加密 WireGuard 配置格式无效');
	let bin = b64_decode(replace(trim(substr(body, length(WG_ENC_PREFIX))), /\s+/g, ''));
	if (length(bin) <= WG_ENC_OVERHEAD)
		die('加密 WireGuard 配置过短');
	mkdir('/tmp/mp716-cloud', 0700);
	writefile('/tmp/mp716-cloud/wg.bin', bin);
	writefile('/tmp/mp716-cloud/wg.secret', secret);
	let r = command('/usr/sbin/mp716-cloud-agent --wgenc-decrypt /tmp/mp716-cloud/wg.secret /tmp/mp716-cloud/wg.bin');
	for (let f in ['/tmp/mp716-cloud/wg.bin', '/tmp/mp716-cloud/wg.secret'])
		unlink(f);
	if (r.code != 0 || !length(r.output || '') || length(r.output) > 8192)
		die('解密 WireGuard 配置失败');
	return r.output;
}

function decode_wg_download(body, secret) {
	let plain = wg_plaintext_conf(body);
	if (plain != null) {
		if (wg_download_require_encrypted(secret))
			die('已配置云共享密钥，WireGuard 配置须使用 WGENC1 加密下发');
		return plain;
	}
	if (index(trim(body || ''), WG_ENC_PREFIX) == 0)
		return decrypt_wg_enc1(body, secret);
	die('WireGuard 配置格式无效');
}

function download_wg_config(url, secret) {
	if (index(url, 'https://') != 0 || !vpn_url_allowed(url, cloud_cfg(cursor()).wg_download_host))
		die('vpn_file URL 无效');
	let headers = {};
	secret = trim(secret || '');
	if (length(secret))
		headers['X-Router-Secret'] = secret;
	let raw = https_request(url, { max_bytes: 16384, timeout_ms: 15000, headers });
	if (!raw || length(raw) > 16384)
		die('下载 WireGuard 配置失败');
	return decode_wg_download(raw, secret);
}

function wifi_apply(cmd) {
	let c = cursor();
	let ap = cloud_ap(c);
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
	let ifname = trim(command("/usr/sbin/iw dev 2>/dev/null | awk '/Interface/{iface=$2} /type AP/{print iface}' | head -1").output || '');
	if (!length(ifname)) return;
	let dump = command('/usr/sbin/iw dev ' + quote(ifname) + ' station dump 2>/dev/null');
	let macs = [];
	for (let line in split(dump.output || '', '\n')) {
		let m = match(line, /^Station ([0-9a-f:]{17}) /);
		if (m) push(macs, m[1]);
	}
	while (length(macs) > max) {
		let victim = pop(macs);
		command('/usr/sbin/iw dev ' + quote(ifname) + ' station del ' + quote(victim) + ' >/dev/null 2>&1');
	}
}

function cutoff_table_exists() {
	let result = command('nft list tables 2>/dev/null');
	if (result.code != 0) die('无法查询断网策略');
	return index(split(result.output, '\n'), 'table inet mp716_cloud_limit') >= 0;
}

function remove_cutoff() {
	if (cutoff_table_exists() && (command('nft delete table inet mp716_cloud_limit').code != 0 || cutoff_table_exists()))
		die('无法解除断网策略');
}

function apply_limitspeed(value, device) {
	value = int(value);
	let c = cursor();
	if (value <= 1) {
		if (stat('/etc/config/sqm') && c.get('sqm', 'mp716_wan')) {
			c.set('sqm', 'mp716_wan', 'enabled', '0');
			if (!c.commit('sqm')) die('无法停用限速');
			if (command('/etc/init.d/sqm restart >/dev/null 2>&1').code != 0) die('无法清理限速');
		}
		if (value == 0) {
			remove_cutoff();
			return;
		}
	}
	if (value == 1) {
		if (terminal_cutoff_active(command)) return;
		let rules = cutoff_table_exists() ? 'delete table inet mp716_cloud_limit\n' : '';
		rules += 'table inet mp716_cloud_limit {\n  chain forward {\n'
			+ '    type filter hook forward priority -10; policy accept;\n'
			+ '    iifname "br-lan" oifname != "br-lan" counter drop\n'
			+ '    iifname != "br-lan" oifname "br-lan" counter drop\n'
			+ '  }\n}\n';
		// The agent uses router-local OUTPUT, so the cutoff needs no DNS or LAN exception.
		if (writefile('/tmp/mp716-cloud/limit.nft', rules) != length(rules)) die('无法暂存断网策略');
		if (command('nft -f /tmp/mp716-cloud/limit.nft').code != 0 || !terminal_cutoff_active(command))
			die('断网策略应用失败');
		return;
	}
	if (!stat('/etc/config/sqm')) {
		writefile('/etc/config/sqm', '');
		chmod('/etc/config/sqm', 0644);
		c.load('sqm');
	}
	if (!c.get('sqm', 'mp716_wan') && !c.set('sqm', 'mp716_wan', 'queue'))
		die('无法创建 QoS 队列');
	device = device || selected_wan_device(connect());
	if (!device) die('WAN 设备不可用');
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
	remove_cutoff();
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

function wg_reload_firewall() {
	let reload = command('/etc/init.d/firewall reload 2>&1');
	if (reload.code == 0 || stat('/var/run/fw4.state') ||
		index(reload.output, 'The fw4 firewall does not appear to be loaded.') < 0)
		return reload;
	// The running table survives a missing state file. Keep it in place and
	// let fw4 apply a checked ruleset atomically while it recreates the state.
	return command('nft list table inet fw4 >/dev/null 2>&1 && /sbin/fw4 -q check && /sbin/fw4 start && test -s /var/run/fw4.state');
}

function wg_disconnect(bus, erase_profile) {
	if (erase_profile && !bus) die('暂时无法清理旧身份的 WireGuard 网络');
	let c = cursor();
	let m = models(c);
	m.wg = wg_models(c);
	let cfg = erase_profile ? wg_defaults('wgclient') : { ...m.wg.wgclient, enabled: false };
	save_wg_client(c, cfg);
	m.wg.wgclient = cfg;
	sync_network(c, m, bus);
	if (!c.commit('network') || !c.commit('firewall')) die('无法提交 WireGuard 网络配置');
	chmod('/etc/config/network', 0600);
	let network = command('/bin/ubus call network reload >/dev/null 2>&1');
	let firewall = wg_reload_firewall();
	command('/bin/ubus call network.interface.' + WG_CLIENT_IF + ' down >/dev/null 2>&1 || true');
	if (erase_profile) {
		if (stat('/sys/class/net/' + WG_CLIENT_IF) && command('ip link set dev ' + WG_CLIENT_IF + ' down').code != 0)
			die('无法停用旧 WireGuard 接口');
		if (network.code != 0 || firewall.code != 0) die('无法重载旧 WireGuard 网络');
	}
}

function wg_apply_client(c, m, bus, cfg) {
	let change_address = cfg.enabled && m.wg.wgclient?.enabled &&
		join(',', m.wg.wgclient.addresses || []) != join(',', cfg.addresses || []);
	save_wg_client(c, cfg);
	m.wg.wgclient = cfg;
	sync_network(c, m, bus);
	if (!c.commit('network') || !c.commit('firewall')) die('无法提交 WireGuard 网络配置');
	chmod('/etc/config/network', 0600);
	if (command('/bin/ubus call network reload >/dev/null 2>&1').code != 0) die('WireGuard 网络重载失败');
	if (wg_reload_firewall().code != 0) die('WireGuard 防火墙重载失败');
	if (cfg.enabled) {
		// netifd can retain the previous kernel address after a config reload.
		if (change_address && stat('/sys/class/net/' + WG_CLIENT_IF) &&
			command('/bin/ubus call network.interface.' + WG_CLIENT_IF + ' down >/dev/null 2>&1').code != 0)
			die('无法释放修改前的 WireGuard 隧道地址');
		if (command('/bin/ubus call network.interface.' + WG_CLIENT_IF + ' up >/dev/null 2>&1').code != 0) die('WireGuard 启动失败');
		writefile('/tmp/mp716-cloud/last-vpn-attempt', split(readfile('/proc/uptime') || '0', ' ')[0]);
	} else {
		command('/bin/ubus call network.interface.' + WG_CLIENT_IF + ' down >/dev/null 2>&1 || true');
	}
}

function wg_connect_from_conf(bus, raw, enable, save_profile) {
	wg_require();
	let c = cursor();
	let input = parse_cloud_client_conf(raw, cloud_cfg(c).wg_split_host);
	input.enabled = true; // Validate even when saving a stopped tunnel.
	if (input.routeMode == 'global') input.allowGlobalRoute = true;
	let m = models(c);
	m.wg = wg_models(c);
	let previous = m.wg.wgclient;
	let cfg = validate_client(input, previous, wg_context(c, bus, m));
	cfg.enabled = !!enable;
	if (cfg.routeMode == 'global') cfg.allowGlobalRoute = true;
	let staged = WG_CONF + '.new';
	let failure = null;
	try {
		if (save_profile && (writefile(staged, raw) != length(raw) || !chmod(staged, 0600)))
			die('无法暂存 WireGuard 配置');
		try {
			wg_apply_client(c, m, bus, cfg);
			if (save_profile && command('/usr/sbin/mp716-cloud-agent --store ' + quote(staged) + ' ' + quote(WG_CONF)).code != 0)
				die('无法保存 WireGuard 配置');
		} catch (e) {
			try {
				let rollback = cursor();
				let old = models(rollback);
				old.wg = wg_models(rollback);
				wg_apply_client(rollback, old, bus, previous);
			} catch (_) { logmsg('WireGuard rollback failed'); }
			die(e);
		}
	} catch (e) { failure = e; }
	if (save_profile) unlink(staged);
	if (failure != null) die(failure);
}

function apply_vpn(cmd, state, bus) {
	let desired = cmd.vpn_status ?? state.vpn_status;
	// Explicit stop survives a failed download and must never auto-reconnect.
	if (cmd.vpn_status == 0) {
		state.vpn_status = 0;
		save_state(state);
		wg_disconnect(bus);
	}
	let raw = cmd.vpn_file != null ?
		download_wg_config(cmd.vpn_file, cloud_cfg(cursor()).secret) : readfile(WG_CONF, 8193);
	if (!raw && desired == 1) die('缺少 WireGuard 配置');
	if (raw) wg_connect_from_conf(bus, raw, desired == 1, cmd.vpn_file != null);
	state.vpn_status = desired;
	if (cmd.vpn_account != null) state.vpn_account = cmd.vpn_account;
	if (cmd.vpn_key != null) state.vpn_key = cmd.vpn_key;
	save_state(state);
}

function web_password_set(c) {
	if (web_login_account(c) == 'admin') return web_password_hash_valid(c.get('rpcd', 'mp716_web', 'password'));
	return root_password_set(readfile('/etc/shadow'));
}

function uhttpd_primary(c) {
	let name = null;
	c.foreach('uhttpd', 'uhttpd', (s) => { if (!name) name = s['.name']; });
	return name;
}

function uhttpd_wan_https_ready(c) {
	let sections = [];
	c.foreach('uhttpd', 'uhttpd', (section) => push(sections, section));
	return length(wan_web_ports(sections)) > 0;
}

/** WAN 管理仅放行独立 HTTPS 口；镜像默认常只有 HTTP，执行指令前补齐证书与 0.0.0.0:443。 */
function ensure_uhttpd_wan_https(c) {
	if (uhttpd_wan_https_ready(c)) return;
	let main = uhttpd_primary(c);
	if (!main) die('Web 服务未配置');
	let cert = '/etc/uhttpd.crt';
	let key = '/etc/uhttpd.key';
	if (!stat(cert) || !stat(key)) {
		let gen = null;
		for (let tool in ['/usr/bin/px5g', '/sbin/px5g', 'px5g']) {
			gen = command(tool + ' selfsigned -days 730 -newkey rsa:2048 -keyout ' + quote(key) +
				' -out ' + quote(cert) + ' 2>/dev/null');
			if (gen.code == 0 && stat(cert) && stat(key)) break;
		}
		if (!stat(cert) || !stat(key)) {
			for (let tool in ['/usr/bin/openssl', '/usr/sbin/openssl', 'openssl']) {
				gen = command(tool + ' req -x509 -nodes -newkey rsa:2048 -keyout ' + quote(key) +
					' -out ' + quote(cert) + ' -days 730 -subj /CN=MP716 2>/dev/null');
				if (gen.code == 0 && stat(cert) && stat(key)) break;
			}
		}
		if ((!stat(cert) || !stat(key)) && stat('/rom/etc/uhttpd.crt') && stat('/rom/etc/uhttpd.key')) {
			command('cp /rom/etc/uhttpd.crt ' + quote(cert) + ' && cp /rom/etc/uhttpd.key ' + quote(key));
		}
		if (!stat(cert) || !stat(key))
			die('无法生成 HTTPS 证书（镜像缺 px5g/openssl，需预置 /etc/uhttpd.crt）');
		chmod(key, 0600);
		chmod(cert, 0644);
	}
	if (!c.set('uhttpd', main, 'cert', cert) || !c.set('uhttpd', main, 'key', key))
		die('无法配置 HTTPS 证书');
	let raw = c.get('uhttpd', main, 'listen_https');
	let sockets = type(raw) == 'array' ? raw : (length(trim(raw || '')) ? split(raw, /\s+/) : []);
	let wan = '0.0.0.0:443';
	if (index(sockets, wan) < 0) push(sockets, wan);
	if (!c.set('uhttpd', main, 'listen_https', sockets)) die('无法配置 HTTPS 监听');
	if (!c.commit('uhttpd')) die('无法提交 Web 服务配置');
	if (command('/etc/init.d/uhttpd restart >/dev/null 2>&1').code != 0) die('Web 服务重载失败');
	let listens = int(trim(command("netstat -ltn 2>/dev/null | grep -c ':443 ' || true").output || '0'));
	if (listens < 1) die('uhttpd 未监听 TCP 443');
	if (!uhttpd_wan_https_ready(c)) die('Web 服务没有可单独放行的 HTTPS 监听端口');
}

function apply_admin_password(hash) {
	let c = cursor();
	let separate_web = web_login_account(c) == 'admin';
	let original = readfile('/etc/shadow');
	let shadow = shadow_with_root_hash(original, hash);
	if (shadow == null) die('账号文件中的 root 记录无效');
	let rpcd = separate_web ? readfile('/etc/config/rpcd') : null;
	if (separate_web && !rpcd) die('无法读取原 Web 凭据配置');
	let work = mkdtemp('/etc/.mp716-cloud-password.XXXXXX');
	if (!work) die('无法创建凭据暂存目录');
	let root_changed = false, web_attempted = false, keep_backup = false, failure;
	let staged = work + '/shadow.new', old_root = work + '/shadow.old', old_web = work + '/rpcd.old';
	try {
		for (let entry in [[staged, shadow], [old_root, original], ...(separate_web ? [[old_web, rpcd]] : [])]) {
			if (writefile(entry[0], entry[1]) != length(entry[1]) || !chmod(entry[0], 0600))
				die('无法暂存管理员凭据');
		}
		if (!rename(staged, '/etc/shadow')) die('无法保存 root 密码');
		root_changed = true;
		if (separate_web) {
			web_attempted = true;
			save_web_password_hash(c, hash);
		}
		if (command('/etc/init.d/rpcd restart >/dev/null 2>&1').code != 0)
			die('无法使旧 Web 会话失效');
	} catch (e) {
		failure = e;
		if (web_attempted && !rename(old_web, '/etc/config/rpcd')) keep_backup = true;
		if (root_changed && !rename(old_root, '/etc/shadow')) keep_backup = true;
		if (root_changed) command('/etc/init.d/rpcd restart >/dev/null 2>&1');
		if (keep_backup) logmsg('password rollback incomplete; preserved ' + work);
	}
	unlink(staged);
	if (!keep_backup) {
		unlink(old_root);
		unlink(old_web);
		rmdir(work);
	}
	if (failure) die(failure);
}

function set_wan_rule(c, name, label, ports) {
	if (!ports) {
		if (c.get('firewall', name) && !c.delete('firewall', name))
			die('无法删除 WAN 放行规则');
		return;
	}
	if (!c.set('firewall', name, 'rule') || !c.set('firewall', name, 'name', label) ||
		!c.set('firewall', name, 'src', 'wan') || !c.set('firewall', name, 'proto', 'tcp') ||
		!c.set('firewall', name, 'dest_port', ports) || !c.set('firewall', name, 'target', 'ACCEPT'))
		die('无法写入 WAN 放行规则');
	c.delete('firewall', name, 'enabled');
}

function commit_firewall(c) {
	if (!c.commit('firewall')) die('无法提交防火墙配置');
	if (wg_reload_firewall().code != 0) die('防火墙重载失败');
}

function verify_wan_rule(label, enabled) {
	let chain = command('nft -n list chain inet fw4 input_wan 2>/dev/null');
	if (chain.code != 0 || (index(chain.output, '"!fw4: ' + label + '"') >= 0) != enabled)
		die('运行中的 WAN 放行规则与指令不一致');
}

function verify_wan_web_state(c, bus, enable) {
	let addresses = [''];
	for (let name in ['wan', 'wan_usb', 'wan6']) {
		let status;
		try { status = bus.call('network.interface.' + name, 'status', {}); } catch (e) {}
		if (!status?.up) continue;
		for (let field in ['ipv4-address', 'ipv6-address'])
			for (let item in status[field] || [])
				if (type(item.address) == 'string' && item.address) push(addresses, item.address);
	}
	let accessible = false;
	for (let address in addresses) {
		let state = wan_management_state(c, address);
		if (state.web == null) die('无法读取 WAN Web 规则');
		if (enable && length(filter(state.endpoints, (e) => e.protocol == 'http')))
			die('已有 WAN 规则放行 HTTP 管理');
		accessible = accessible || state.web;
	}
	if (accessible !== enable)
		die('WAN Web 管理状态与指令不一致');
}

function apply_wan_management(enable, bus) {
	let c = cursor();
	let ports = null;
	if (enable) {
		if (!web_password_set(c)) die('管理员密码未设置，不能开放 WAN 管理');
		ensure_uhttpd_wan_https(c);
		let sections = [];
		c.foreach('uhttpd', 'uhttpd', (section) => push(sections, section));
		ports = wan_web_ports(sections);
		if (!length(ports)) die('Web 服务没有可单独放行的 HTTPS 监听端口');
	}
	set_wan_rule(c, STOCK_WEB_RULE, STOCK_WEB_LABEL, null);
	set_wan_rule(c, WAN_WEB_RULE, WAN_WEB_LABEL, ports);
	if (enable) verify_wan_web_state(c, bus, true);
	commit_firewall(c);
	verify_wan_rule(STOCK_WEB_LABEL, false);
	verify_wan_rule(WAN_WEB_LABEL, enable);
	verify_wan_web_state(cursor(), bus, enable);
}

function dropbear_primary(c) {
	let primary = c.get('dropbear', 'main') == 'dropbear' ? 'main' : null;
	if (!primary) c.foreach('dropbear', 'dropbear', (s) => { if (!primary && s.enable != '0') primary = s['.name']; });
	if (!primary) die('SSH 服务未配置');
	return primary;
}

function apply_wan_ssh(enable) {
	let c = cursor();
	if (enable && !root_password_set(readfile('/etc/shadow'))) die('root 密码未设置，不能开放 WAN SSH');
	let primary = dropbear_primary(c);
	let port = c.get('dropbear', primary, 'Port') || '22';
	if (enable && (!match(port, /^[0-9]{1,5}$/) || int(port) < 1 || int(port) > 65535)) die('SSH 端口无效');
	if (!enable) {
		set_wan_rule(c, WAN_SSH_RULE, WAN_SSH_LABEL, null);
		commit_firewall(c);
		verify_wan_rule(WAN_SSH_LABEL, false);
	}
	// LAN SSH stays on in both states; 95-mp716-ssh-lan keeps this choice across upgrades.
	if (enable) {
		c.delete('dropbear', primary, 'DirectInterface');
		c.delete('dropbear', primary, 'Interface');
		if (!c.set('dropbear', primary, 'mp716_wan_ssh', '1')) die('无法记录 WAN SSH 配置');
	} else {
		if (!c.set('dropbear', primary, 'DirectInterface', 'lan')) die('无法恢复 LAN SSH 监听');
		c.delete('dropbear', primary, 'mp716_wan_ssh');
	}
	if (!c.commit('dropbear')) die('无法提交 SSH 配置');
	if (command('/etc/init.d/dropbear reload >/dev/null 2>&1 && /etc/init.d/dropbear running').code != 0)
		die('SSH 服务重载失败');
	if (enable) {
		set_wan_rule(c, WAN_SSH_RULE, WAN_SSH_LABEL, [sprintf('%d', int(port))]);
		commit_firewall(c);
		verify_wan_rule(WAN_SSH_LABEL, true);
	}
	if (wan_management_state(cursor()).ssh !== enable) die('WAN SSH 状态与指令不一致');
}

function note_access_apply_outcome(state, had_access_task, access_task_failed) {
	if (!state.pending_access_ack || !access_fields_present(state.pending_command)) {
		state.access_fail_ack = 0;
		state.access_fail_count = 0;
		return;
	}
	if (!had_access_task || !access_task_failed) return;
	let ack = state.pending_access_ack;
	if (state.access_fail_ack != ack) {
		state.access_fail_ack = ack;
		state.access_fail_count = 0;
	}
	state.access_fail_count++;
	if (state.access_fail_count >= ACCESS_APPLY_FAIL_MAX) {
		reject_access_command(state, ack, 'access_apply_failed');
		state.access_fail_ack = 0;
		state.access_fail_count = 0;
		logmsg('access batch rejected after repeated apply failures');
	}
}

function apply_command(cmd, state, cfg, bus, command_id) {
	cmd = filter_command(cmd, (k) => logmsg('ignored unknown command field: ' + k));
	if (cmd.key != null) {
		let plain = b64_decode(cmd.key);
		if (length(plain) < 8 || length(plain) > 63 || index(plain, '\x00') >= 0 || match(plain, /[\r\n]/)) die('WiFi 密码无效');
	}
	bind_command_endpoint(state, cfg.report_url);
	// On a repeated access batch, retry just the work still saved on the device.
	cmd = command_id != null && command_id == state.pending_access_ack ?
		state.pending_command : { ...state.pending_command, ...cmd };
	if ((!cfg.authenticated || cfg.vpn_only) && access_fields_present(cmd))
		die('当前通道不允许远程管理指令');
	if (cfg.vpn_only) cmd = filter_vpn_only_command(cmd);
	if (cmd.server != null || cmd.port != null) {
		logmsg('report endpoint changes require local configuration');
		delete cmd.server;
		delete cmd.port;
	}
	state.pending_command = cmd;
	stage_command_ack(state, command_id);
	save_state(state);
	let queue = [];
	// The password goes first so a command that also opens WAN access never exposes the old one.
	if (cmd.admin_password_hash != null)
		push(queue, { name: 'password', fields: ['admin_password_hash'],
			run: () => apply_admin_password(cmd.admin_password_hash) });
	if (cmd.wan_management != null)
		push(queue, { name: 'wan_web', fields: ['wan_management'], after_password: cmd.wan_management == 1,
			run: () => apply_wan_management(cmd.wan_management == 1, bus) });
	if (cmd.wan_ssh != null)
		push(queue, { name: 'wan_ssh', fields: ['wan_ssh'], after_password: cmd.wan_ssh == 1,
			run: () => apply_wan_ssh(cmd.wan_ssh == 1) });
	if (cmd.ssid != null || cmd.key != null || cmd.hidden != null || cmd.client_max != null)
		push(queue, { name: 'wifi', fields: ['ssid','key','hidden','client_max'], run: () => {
			wifi_apply(cmd);
			if (cmd.client_max != null) { state.client_max = cmd.client_max; enforce_client_max(state.client_max); }
		} });
	if (cmd.amound_end != null) push(queue, { name: 'traffic', fields: ['amound_end'], run: () => {
		state.amound_end = cmd.amound_end; state.amound_start = cmd.amound_end;
		state.traffic_remainder = 0;
	} });
	if (cmd.limitspeed != null)
		push(queue, { name: 'qos', fields: ['limitspeed'], run: () => apply_pending_qos(state, apply_limitspeed) });
	if (vpn_fields_present(cmd))
		push(queue, { name: 'vpn', fields: ['vpn_file','vpn_status','vpn_account','vpn_key'], run: () => apply_vpn(cmd, state, bus) });
	// One task per subsystem, serialized with the Web configuration lock.
	let had_access_task = false;
	let access_task_failed = false;
	for (let task in queue) {
		if (index(['password', 'wan_web', 'wan_ssh'], task.name) >= 0) had_access_task = true;
		if (task.after_password && state.pending_command.admin_password_hash != null) {
			logmsg('task waits for password change: ' + task.name);
			continue;
		}
		try {
			task.run();
			for (let k in task.fields) delete state.pending_command[k];
			if (index(['password', 'wan_web', 'wan_ssh'], task.name) >= 0) {
				state.access_fail_count = 0;
				state.access_fail_ack = state.pending_access_ack || 0;
			}
			complete_access_ack(state);
			save_state(state);
		}
		catch (e) {
			logmsg('task failed: ' + task.name + ': ' + (e?.message || e));
			if (index(['password', 'wan_web', 'wan_ssh'], task.name) >= 0)
				access_task_failed = true;
		}
	}
	note_access_apply_outcome(state, had_access_task, access_task_failed);
	if (complete_access_ack(state)) save_state(state);
	return state;
};

function actual_vpn_status(bus) {
	try { return vpn_connected(wg_status(bus, wg_models(cursor()))?.client) ? 1 : 0; }
	catch (e) { return 0; }
}

function actual_vpn_address(bus) {
	try {
		let iface = bus.call('network.interface.' + WG_CLIENT_IF, 'status', {});
		if (iface?.up !== true) return null;
		let ipv4 = iface['ipv4-address']?.[0];
		let address = ipv4 || iface['ipv6-address']?.[0];
		if (type(address?.address) != 'string' || type(address.mask) != 'int' ||
		    address.mask < 0 || address.mask > (ipv4 ? 32 : 128)) return null;
		return sprintf('%s/%d', address.address, address.mask);
	} catch (e) { return null; }
}

function apply_client_max(value) {
	let c = cursor();
	let configured = c.get('wireless', cloud_ap(c), 'max_num_sta') || null;
	if (configured != (value > 0 ? sprintf('%d', value) : null) || stat(CLIENT_MAX_RELOAD)) {
		if (writefile(CLIENT_MAX_RELOAD, '1') != 1) die('无法暂存接入数恢复任务');
		wifi_apply({ client_max: value });
		unlink(CLIENT_MAX_RELOAD);
	}
	enforce_client_max(value);
}

function stale_vpn_policy() {
	let old_vpn = wg_models(cursor()).wgclient;
	return !!(stat(WG_CONF) || old_vpn.enabled || old_vpn.privateKey || stat('/sys/class/net/' + WG_CLIENT_IF));
}

function clear_identity_policy(state, cfg, bus) {
	if (state.identity_cleanup.vpn || stale_vpn_policy()) wg_disconnect(bus, true);
	for (let path in [WG_CONF, WG_CONF + '.new']) {
		if (stat(path) && !unlink(path)) die('无法清理旧 WireGuard 配置');
	}
	if (state.identity_cleanup.qos) {
		apply_limitspeed(0);
		if (command('nft list table inet mp716_cloud_limit >/dev/null 2>&1').code == 0)
			die('无法清理旧身份的限速规则');
	}
	if (state.identity_cleanup.client_max || stat(CLIENT_MAX_RELOAD)) apply_client_max(0);
	let c = cursor();
	if (c.get('firewall', WAN_WEB_RULE)) apply_wan_management(false, bus);
	let wan_ssh = !!c.get('firewall', WAN_SSH_RULE);
	c.foreach('dropbear', 'dropbear', (s) => { if (s.mp716_wan_ssh == '1') wan_ssh = true; });
	if (wan_ssh) apply_wan_ssh(false);
	for (let path in [QOS_STAMP, HEALTH_UPLINK, '/tmp/mp716-cloud/last-health', '/tmp/mp716-cloud/last-vpn-attempt'])
		unlink(path);
}

function ensure_report_identity(cfg, id, imei, bus) {
	let previous = load_state();
	if (previous.device_id == id && previous.device_imei == imei &&
		(!cfg.commands || !previous.identity_cleanup)) return previous;
	if (!acquire()) die('设备身份切换等待配置锁');
	let state;
	try {
		expire();
		if (blocking_pending()) die('Web 配置等待确认');
		previous = load_state();
		state = bind_device_identity(previous, id, imei);
		if (!state) die('出厂设备标识无效');
		if (cfg.commands && state.identity_cleanup) {
			if (state.device_id != previous.device_id) {
				if (!state.identity_cleanup.vpn) state.identity_cleanup.vpn = stale_vpn_policy();
				save_state(state);
			}
			clear_identity_policy(state, cfg, bus);
			state.identity_cleanup = null;
		}
		save_state(state);
	} catch (e) { release(); die(e); }
	release();
	return state;
}

function bound_report_state(id, commands) {
	let state = load_state();
	if (!id || state.device_id != id || (commands && state.identity_cleanup)) die('上报身份未完成绑定或已变更');
	return state;
}

function reconcile_limitspeed(state, cfg, uplink) {
	let value = state.limitspeed;
	let stamp = limitspeed_scope(state, cfg.server, cfg.port, uplink);
	if (!stamp) {
		unlink(QOS_STAMP);
		return;
	}
	if (readfile(QOS_STAMP, 1024) == stamp) {
		if (value == 1 && terminal_cutoff_active(command)) return;
		if (value > 1) {
			let c = cursor();
			let rate = sprintf('%d', int(value * 8192 / 1000));
			if (c.get('sqm', 'mp716_wan', 'enabled') == '1' && c.get('sqm', 'mp716_wan', 'interface') == uplink.device &&
				c.get('sqm', 'mp716_wan', 'download') == rate && c.get('sqm', 'mp716_wan', 'upload') == rate &&
				command('tc qdisc show dev ' + quote(uplink.device) + " 2>/dev/null | grep -q '^qdisc cake '").code == 0) return;
		}
	}
	unlink(QOS_STAMP);
	apply_limitspeed(value, uplink?.device);
	writefile(QOS_STAMP, stamp);
}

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

function cmd_health(cfg, id, imei, bus, uplink, force) {
	cfg = cfg ?? cloud_cfg(cursor());
	if (!cfg.enabled || !cfg.commands) return 0;
	let now = int(split(readfile('/proc/uptime') || '0', ' ')[0]);
	let last = int(readfile('/tmp/mp716-cloud/last-health') || '-30');
	bus = bus ?? connect();
	uplink = uplink ?? wan_uplink(bus);
	let scope = sprintf('%J', uplink);
	if (!force && now >= last && now - last < 30 && readfile(HEALTH_UPLINK, 1024) == scope) return 0;
	id = id ?? factory_device_id();
	if (!id) return 0;
	imei = imei ?? current_imei(cfg);
	ensure_report_identity(cfg, id, imei, bus);
	if (!acquire()) return 0;
	try {
		expire();
		if (!blocking_pending()) {
			writefile('/tmp/mp716-cloud/last-health', sprintf('%d', now));
			writefile(HEALTH_UPLINK, scope);
			let state = load_state();
			if (id == state.device_id && !state.identity_cleanup) {
				if (bind_command_endpoint(state, cfg.report_url)) save_state(state);
				if (length(keys(state.pending_command))) state = apply_command(state.pending_command, state, cfg, bus);
				if (!cfg.vpn_only || state.limitspeed == 1) {
					try { reconcile_limitspeed(state, cfg, uplink); }
					catch (e) { logmsg('health limitspeed reconciliation failed'); }
				}
				if (!cfg.vpn_only && state.client_max > 0) {
					try { apply_client_max(state.client_max); }
					catch (e) { logmsg('health client_max reconciliation failed'); }
				}
				vpn_reconnect_if_needed(state, bus);
			}
		}
	} catch (e) { release(); die(e); }
	release();
	return 0;
};

/** Boot: restore traffic, report sequence, VPN and limitspeed. */
function boot_restore() {
	let c = cursor();
	let cfg = cloud_cfg(c);
	if (!cfg.enabled) return 0;
	mkdir(STATE_DIR, 0700);
	chmod(STATE_DIR, 0700);
	mkdir('/tmp/mp716-cloud', 0700);
	let id = factory_device_id();
	if (!id) return 0;
	let imei = current_imei(cfg);
	let bus = connect();
	ensure_report_identity(cfg, id, imei, bus);
	if (cfg.commands) {
		unlink(QOS_STAMP);
		cmd_health(cfg, id, imei, bus, null, true);
	}
	print('OK\n');
	return 0;
};

function cmd_wan_ready() {
	let bus = connect();
	if (bus && network_ready(bus)) {
		print('READY\n');
		return 0;
	}
	print('NOT_READY\n');
	return 1;
};

function cmd_endpoint() {
	let cfg = cloud_cfg(cursor());
	if (!cfg.report_url) return 2;
	if (!cfg.enabled) return cfg.authenticated && !stat('/usr/share/mp716/strict-uclient-tls') ? 3 : 1;
	if (cfg.transport == 'tcp')
		print(sprintf('SERVER=%s\nPORT=%d\n', cfg.server, cfg.port));
	else
		print(sprintf('TRANSPORT=%s\n', cfg.transport));
	return 0;
};

function cmd_modem_imei() {
	let cfg = cloud_cfg(cursor());
	let imei = read_modem_imei(cfg.imei_at_port, cfg.imei_qmi_device);
	if (!imei) return 1;
	print(imei + '\n');
	return 0;
}

/** Build report JSON to /tmp/mp716-cloud/report.json; persist traffic update. */
function cmd_prepare(tcp_target) {
	let c = cursor();
	let cfg = cloud_cfg(c);
	if (!cfg.enabled) {
		print('DISABLED\n');
		return 0;
	}
	if (cfg.transport == 'tcp' ? cfg.report_url != tcp_target : tcp_target != null) return 1;
	let id = factory_device_id();
	if (!id) {
		logmsg('valid Factory device ID unavailable');
		print('ERROR device-id\n');
		return 1;
	}
	let imei = current_imei(cfg);
	let bus = connect();
	if (!bus || !network_ready(bus)) {
		print('NOT_READY\n');
		return 1;
	}
	ensure_report_identity(cfg, id, imei, bus);
	let uplink = wan_uplink(bus);
	let wan6;
	try { wan6 = bus.call('network.interface.wan6', 'status', {}); } catch (e) {}
	try {
		refresh_cloud_wan_routes(uplink?.device, wan6?.up ? wan6.l3_device : null, wg_models(c).wgclient,
			[cfg.server, cfg.wg_download_host]);
	} catch (e) { logmsg('cloud WAN route refresh failed'); }
	if (cfg.commands) {
		if (!firmware_job_busy()) {
			try { recovery_supervisor_tick(); } catch (e) { logmsg('recovery supervisor tick failed'); }
		}
		cmd_health(cfg, id, imei, bus, uplink);
	}
	let boot = trim(readfile('/proc/sys/kernel/random/boot_id') || '');
	let state = traffic_after_delta(bound_report_state(id, cfg.commands), wan_sample(uplink), boot);
	let mac = lan_mac(c, bus);
	save_state(state);
	let include_credentials = cfg.authenticated && !cfg.vpn_only;
	let wifi = wifi_fields(c, wifi_key_reporting(cfg.authenticated, cfg.vpn_only, cfg.report_url, cfg.report_wifi_key), bus);
	let agent_version = command('/usr/sbin/mp716-cloud-agent --version 2>/dev/null');
	let model = wg_models(c), runtime;
	try { runtime = wg_status(bus, model); } catch (e) {}
	let vpn = vpn_observation(model.wgclient, runtime, vpn_recent_reconnect_attempt());
	let runtime_prefix = vpn.vpn_iface_up ? actual_vpn_address(bus) : null;
	let wan_ipaddr = wan_report_address(bus, wan6);
	let management = wan_management_state(c, wan_ipaddr);
	let web = filter(management.endpoints || [], (entry) => entry.protocol == 'https')[0] || management.endpoints?.[0];
	let health = recovery_telemetry();
	let body = report_json({
		DeviceID: id,
		IMEI: imei,
		MAC: uc(mac),
		device_model: 'MP716',
		firmware_version: firmware_version(),
		agent_version: agent_version.code == 0 ? trim(agent_version.output) : '',
		amound_start: state.amound_start,
		amound_end: state.amound_end,
		ssid: wifi.ssid,
		key: wifi.key,
		hidden: wifi.hidden,
		conn_cnt: wifi.conn_cnt,
		client_max: wifi.client_max,
		gateway_ipaddr: lan_ip(c),
		wan_ipaddr,
		wan_management_enabled: management.web,
		wan_management_protocol: web?.protocol,
		wan_management_port: web?.port,
		wan_management_ports: map(management.endpoints || [], (entry) => entry.port),
		wan_management_endpoints: management.endpoints,
		wan_ssh_management_enabled: management.ssh,
		limitspeed: state.limitspeed,
		serial_num: state.serial_num,
		report_url: cfg.authenticated ? cfg.report_url : null,
		remote_access_commands: cfg.authenticated || null,
		command_ack: cfg.acknowledge ? (state.command_ack_endpoint == cfg.report_url ? state.command_ack : 0) : null,
		command_rejected: cfg.acknowledge && state.command_ack_endpoint == cfg.report_url ? state.command_rejected : null,
		command_reject_reason: cfg.acknowledge && state.command_rejected > state.command_ack ?
			state.command_reject_reason : null,
		endpoint_failed: cfg.authenticated && state.command_ack_endpoint == cfg.report_url ? state.endpoint_failed : null,
		vpn_account: include_credentials ? state.vpn_account : '',
		vpn_key: include_credentials ? state.vpn_key : '',
		...vpn,
		vpn_ipaddr: runtime_prefix ? split(runtime_prefix, '/')[0] : '',
		tunnel_runtime_address: cfg.authenticated ? (runtime_prefix || '') : null,
		...(health || {}),
	});
	mkdir('/tmp/mp716-cloud', 0700);
	unlink(REPORT_ENDPOINT_FILE);
	if (writefile(REPORT_FILE, body) != length(body)) die('无法暂存上报');
	chmod(REPORT_FILE, 0600);
	if (writefile(REPORT_ENDPOINT_FILE, cfg.report_url) != length(cfg.report_url) || !chmod(REPORT_ENDPOINT_FILE, 0600))
		die('无法绑定上报端点');
	print('OK\n');
	return 0;
};

function cmd_exchange() {
	let cfg = cloud_cfg(cursor());
	if (!cfg.enabled || cfg.transport == 'tcp' || readfile(REPORT_ENDPOINT_FILE, 513) != cfg.report_url)
		return 1;
	let temporary = RESPONSE_FILE + '.tmp';
	unlink(temporary);
	try {
		let body = readfile(REPORT_FILE, FRAME_MAX + 1);
		if (!body || length(body) > FRAME_MAX) die('待上报数据无效');
		let sent = json(body), id = factory_device_id(), state = bound_report_state(id, cfg.commands);
		if (!id || sent?.DeviceID != id || sent.IMEI !== state.device_imei)
			die('待上报设备身份无效或已变更');
		let response;
		if (cfg.authenticated) {
			let headers = { 'Content-Type': 'application/json', Accept: 'application/json' };
			if (cfg.secret) headers['X-Router-Secret'] = cfg.secret;
			response = https_request(cfg.report_url, { method: 'POST', headers, body, max_bytes: FRAME_MAX, timeout_ms: 30000 });
		} else {
			response = telemetry_request(cfg.report_url, body);
		}
		let accepted = sprintf('%J', parse_response(response, cfg.commands));
		if (writefile(temporary, accepted) != length(accepted) || !chmod(temporary, 0600) || !rename(temporary, RESPONSE_FILE))
			die('无法保存上报应答');
	} catch (e) {
		unlink(temporary);
		logmsg('report exchange failed');
		return 1;
	}
	return 0;
}

function migrate_report_endpoint(target_url, command_id, cfg, state, bus) {
	if (!cfg.authenticated || type(command_id) != 'int' || command_id <= 0) return false;
	let c = cursor();
	if (cloud_cfg(c).report_url != cfg.report_url) return false;
	let target = migration_endpoint(cfg.report_url, target_url, c.get('mp716_cloud', 'main', 'report_migration_url'));
	if (!target) return false;
	if (target.url == cfg.report_url) return true;
	let headers = { 'Content-Type': 'application/json', Accept: 'application/json' };
	if (cfg.secret) headers['X-Router-Secret'] = cfg.secret;
	try {
		if (cfg.server != target.server) {
			let uplink = wan_uplink(bus);
			let wan6;
			try { wan6 = bus.call('network.interface.wan6', 'status', {}); } catch (e) {}
			try {
				refresh_cloud_wan_routes(uplink?.device, wan6?.up ? wan6.l3_device : null,
					wg_models(c).wgclient, [cfg.server, cfg.wg_download_host, target.server]);
			} catch (e) { logmsg('候选上报地址的 WAN 路由刷新失败'); }
		}
		let reply = json(https_request(target.url, {
			method: 'POST', headers, timeout_ms: 8000, max_bytes: 1024,
			body: sprintf('%J', { DeviceID: state.device_id, IMEI: state.device_imei,
				report_url: target.url, endpoint_check: command_id }),
		}));
		if (reply?.status !== 0 || reply.endpoint_check !== command_id) return false;
		if (!c.get('mp716_cloud', 'main', 'wg_download_host') && cfg.server != target.server &&
		    !c.set('mp716_cloud', 'main', 'wg_download_host', cfg.wg_download_host))
			return false;
		if (cfg.server == target.server && cfg.vpn_only && cfg.report_wifi_key == null &&
		    wifi_key_reporting(true, true, cfg.report_url, null) &&
		    !c.set('mp716_cloud', 'main', 'report_wifi_key', '1'))
			return false;
		return c.set('mp716_cloud', 'main', 'report_url', target.url) && c.commit('mp716_cloud');
	} catch (e) { return false; }
}

/** Validate response file, apply command, bump serial, print NEXT=. */
function cmd_handle(path) {
	let c = cursor();
	let cfg = cloud_cfg(c);
	if (!cfg.enabled || readfile(REPORT_ENDPOINT_FILE, 513) != cfg.report_url) return 1;
	let raw = readfile(path || '', FRAME_MAX + 1);
	if (!raw || length(raw) > FRAME_MAX) die('应答文件无效');
	let resp = parse_response(raw, cfg.commands);
	if (resp.status != 0) { print(sprintf('NEXT=%d\n', resp.nexttime)); return 0; }
	let sent = readfile(REPORT_FILE, FRAME_MAX + 1);
	if (!sent || length(sent) > FRAME_MAX) die('待上报数据无效');
	let id = factory_device_id(), state = bound_report_state(id, cfg.commands);
	let sent_report = json(sent);
	if (!id || sent_report?.DeviceID != id || sent_report.IMEI !== state.device_imei)
		die('应答对应的设备身份无效或已变更');
	let duplicate = resp.command_id != null && state.command_ack_endpoint == cfg.report_url &&
		resp.command_id <= max(state.command_ack, state.command_rejected);
	let next = resp.nexttime;
	if (cfg.commands && resp.command && !duplicate) {
		if (!acquire()) die('配置忙，请重试');
		try {
			expire();
			if (blocking_pending()) die('Web 配置等待确认');
			let bus = connect();
			let target = resp.command.report_url;
			delete resp.command.report_url;
			if (target != null && cfg.authenticated) {
				if (length(keys(resp.command)) || length(keys(state.pending_command)))
					state = apply_command(resp.command, state, cfg, bus, null);
				if (resp.command_id != null && !length(keys(state.pending_command))) {
					let migrated = migrate_report_endpoint(target, resp.command_id, cfg, state, bus);
					bind_command_endpoint(state, migrated ? target : cfg.report_url);
					state.command_ack = resp.command_id;
					state.endpoint_failed = migrated ? 0 : resp.command_id;
					if (!migrated) logmsg('上报端点切换失败，继续使用原地址');
					next = 0;
				}
			} else {
				state = apply_command(resp.command, state, cfg, bus, resp.command_id);
			}
		} catch (e) {
			let message = e?.message || e;
			if (resp.command_id != null && access_fields_present(resp.command) &&
			    (message == '当前通道不允许远程管理指令' || index(message, '远程管理') >= 0))
				reject_access_command(state, resp.command_id, 'access_unsupported');
			release();
			save_state(state);
			die(e);
		}
		release();
	}
	state.amound_start = state.amound_end;
	state.serial_num = int(state.serial_num || 0) + 1;
	save_state(state);
	if (cfg.commands && !cfg.vpn_only && state.client_max > 0)
		enforce_client_max(state.client_max);
	print(sprintf('NEXT=%d\n', next));
	return 0;
};

/** One-shot compatibility entry point. The service uses the C Agent lock. */
function report_once() {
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
	unlink(RESPONSE_FILE);
	if (cmd_exchange() != 0) {
		print('NEXT=30\n');
		return 1;
	}
	try { return cmd_handle(RESPONSE_FILE); }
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
else if (mode == 'modem-imei')
	exit(cmd_modem_imei());
else if (mode == 'device-id') {
	let id = factory_device_id();
	if (id) print(id + '\n');
	exit(id ? 0 : 1);
}
else if (mode == 'prepare')
	exit(cmd_prepare(ARGV[1]));
else if (mode == 'exchange')
	exit(cmd_exchange());
else if (mode == 'handle')
	exit(cmd_handle(ARGV[1]));
else if (mode == 'tick')
	exit(report_once());
else
	die('unknown mode: ' + mode);

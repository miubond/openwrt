'use strict';

// Interpret the quarantined stock UCI files as data, then use the same
// versioned allowlisted plan as the offline stock-014 migration.
// ucode requires `export function ... { ... };` (trailing semicolon).
function named_section(config, package_name, name, kind) {
	const row = config.get_all(package_name, name);
	if (!row || row['.type'] != kind)
		die('missing stock section: ' + package_name + '.' + name);
	return row;
}

function sections(config, package_name, kind) {
	const rows = [];
	config.foreach(package_name, kind, (row) => { push(rows, row); });
	return rows;
}

function scalar(value) {
	if (type(value) != 'string' || length(value) > 512 ||
	    index(value, '\x00') >= 0 || match(value, /[[:cntrl:]]/))
		die('invalid stock configuration value');
	return value;
}

function number_in(value, min, max) {
	if (type(value) != 'string' || !match(value, /^(0|[1-9][0-9]{0,8})$/))
		die('invalid stock numeric configuration');
	const n = int(value);
	if (n < min || n > max)
		die('stock numeric configuration out of range');
	return n;
}

function ipv4(value) {
	const octets = split(scalar(value), '.');
	if (length(octets) != 4)
		die('invalid stock IPv4 address');
	for (let i = 0; i < 4; i++)
		octets[i] = number_in(octets[i], 0, 255);
	return octets;
}

function mac_address(value) {
	const mac = lc(scalar(value));
	if (!match(mac, /^[0-9a-f][02468ace](:[0-9a-f]{2}){5}$/) ||
	    mac == '00:00:00:00:00:00')
		die('invalid stock interface MAC');
	return mac;
}

function put_options(changes, prefix, source, names) {
	for (let i = 0; i < length(names); i++) {
		let name = names[i], value = source[name], key = prefix + name;
		if (value == null)
			continue;
		if (type(value) == 'array' && (key == 'network.wan.dns' || key == 'system.ntp.server')) {
			push(changes, ['delete', key]);
			for (let j = 0; j < length(value); j++)
				push(changes, ['add_list', key, scalar(value[j])]);
		}
		else {
			push(changes, ['set', key, scalar(value)]);
		}
	}
}

function check_stock_mode(config) {
	const mode = named_section(config, 'system', 'mode', 'mode');
	if (mode.wan_type != 'wired' || mode.opmode != '0')
		die('stock WAN is not in wired router mode');

	const services = ['ddns', 'ppl2tp', 'pptpd', 'xl2tpd', 'openvpn'];
	for (let i = 0; i < length(services); i++)
		config.foreach(services[i], null, (row) => {
			if (row.enable == '1' || row.enabled == '1')
				die('active stock service needs explicit adaptation: ' + services[i]);
		});
	config.foreach('huayi_qos', null, (row) => {
		if ((row.qos_mode ?? '0') != '0')
			die('active stock QoS needs explicit adaptation');
	});
	config.foreach('huayi_firewall', null, (row) => {
		const rules = ['mac_filter', 'url_filter', 'ip_port_filter', 'port_forward',
			'conn_limit', 'acl_count', 'dmz_enable'];
		for (let i = 0; i < length(rules); i++)
			if ((row[rules[i]] ?? '0') != '0')
				die('active stock firewall policy needs explicit adaptation: ' + rules[i]);
	});
}

function migrate_dhcp(config, changes, lan) {
	const dhcp = named_section(config, 'dhcp', 'lan', 'dhcp');
	let start = number_in(dhcp.start, 1, 254);
	let end = start + number_in(dhcp.limit, 1, 254) - 1;
	if (start == lan[3])
		start++;
	if (end == lan[3])
		end--;
	if (start > end || end > 254 || (start <= lan[3] && lan[3] <= end))
		die('stock DHCP pool conflicts with the router address');
	put_options(changes, 'dhcp.lan.', {
		ignore: dhcp.ignore ?? '0', start: sprintf('%d', start),
		limit: sprintf('%d', end - start + 1), leasetime: dhcp.leasetime ?? '7200',
	}, ['ignore', 'start', 'limit', 'leasetime']);

	const dnsmasq = sections(config, 'dhcp', 'dnsmasq');
	if (length(dnsmasq) > 1)
		die('multiple stock DNS servers need explicit adaptation');
	if (length(dnsmasq))
		put_options(changes, 'dhcp.@dnsmasq[0].', dnsmasq[0], [
			'domainneeded', 'boguspriv', 'filterwin2k', 'localise_queries',
			'rebind_protection', 'rebind_localhost', 'local', 'domain', 'expandhosts',
			'nonegcache', 'authoritative', 'readethers', 'localservice',
		]);
	const hosts = sections(config, 'dhcp', 'host');
	if (length(hosts) > 253)
		die('too many stock static DHCP leases');
	for (let i = 0; i < length(hosts); i++) {
		const host = hosts[i], addr = ipv4(host.ip);
		if (addr[0] != lan[0] || addr[1] != lan[1] || addr[2] != lan[2] ||
		    addr[3] == 0 || addr[3] == 255 || addr[3] == lan[3])
			die('stock static DHCP lease conflicts with LAN');
		const name = 'dhcp.mp716_stock_' + i;
		push(changes, ['set', name, 'host']);
		put_options(changes, name + '.', host, ['ip', 'mac', 'name', 'dns']);
		push(changes, ['set', name + '.leasetime',
			host.leasetime == '0' ? 'infinite' : scalar(host.leasetime ?? '7200')]);
	}
}

function migrate_wifi(config, changes) {
	const radios = sections(config, 'wireless', 'wifi-device');
	const aps = filter(sections(config, 'wireless', 'wifi-iface'),
		(row) => (row.disabled ?? '0') == '0');
	if (length(radios) != 1 || length(aps) != 1)
		die('unsupported stock Wi-Fi topology');
	const radio = radios[0], ap = aps[0];
	if (ap.mode != 'ap' || ap.network != 'lan' || (ap.macfilterenable ?? '0') != '0')
		die('stock Wi-Fi is not a single LAN AP');

	put_options(changes, 'wireless.radio0.', {
		disabled: radio.disabled ?? '0', country: radio.country ?? 'CN',
		channel: radio.channel ?? 'auto', htmode: 'HT20',
	}, ['disabled', 'country', 'channel', 'htmode']);
	push(changes, ['set', 'wireless.default_radio0', 'wifi-iface']);
	const enc = scalar(ap.encryption);
	const wifi_opts = {
		device: 'radio0', network: 'lan', mode: 'ap', disabled: '0',
		ssid: scalar(ap.ssid), encryption: enc,
		hidden: ap.hidden ?? '0', isolate: ap.noforward ?? '0',
	};
	const wifi_keys = ['device', 'network', 'mode', 'disabled', 'ssid', 'encryption', 'hidden', 'isolate'];
	if (enc != 'none') {
		wifi_opts.key = scalar(ap.key);
		push(wifi_keys, 'key');
	}
	put_options(changes, 'wireless.default_radio0.', wifi_opts, wifi_keys);
}

function migrate_services(config, changes) {
	const system = sections(config, 'system', 'system');
	if (length(system) != 1)
		die('invalid stock system layout');
	put_options(changes, 'system.@system[0].', system[0], ['hostname', 'timezone', 'log_size']);
	put_options(changes, 'system.ntp.', named_section(config, 'system', 'ntp', 'timeserver'),
		['enabled', 'enable_server', 'server']);

	const upnp = named_section(config, 'upnpd', 'config', 'upnpd');
	push(changes, ['set', 'upnpd.config.enabled', upnp.enable_upnp == '1' || upnp.enable_natpmp == '1' ? '1' : '0']);
	put_options(changes, 'upnpd.config.', upnp,
		['enable_upnp', 'enable_natpmp', 'secure_mode', 'log_output', 'port', 'download', 'upload', 'uuid']);
	push(changes, ['set', 'upnpd.config.external_iface', 'wan']);
	push(changes, ['set', 'upnpd.config.internal_iface', 'lan']);
	const permissions = sections(config, 'upnpd', 'perm_rule');
	if (length(permissions) != 2)
		die('stock UPnP permission layout needs explicit adaptation');
	for (let i = 0; i < 2; i++)
		put_options(changes, 'upnpd.@perm_rule[' + i + '].', permissions[i],
			['action', 'ext_ports', 'int_addr', 'int_ports', 'comment']);

	const remote = named_section(config, 'huayi_firewall', 'remote', 'firewall');
	if (remote.remote_enable == '1') {
		if (remote.port != '80' || (remote.remoteip && remote.remoteip != '0.0.0.0'))
			die('restricted or nonstandard stock remote management needs explicit adaptation');
		push(changes, ['set', 'firewall.mp716_stock_http', 'rule']);
		put_options(changes, 'firewall.mp716_stock_http.', {
			name: 'Stock-014-HTTP-management', src: 'wan', proto: 'tcp',
			dest_port: '80', target: 'ACCEPT', family: 'ipv4',
		}, ['name', 'src', 'proto', 'dest_port', 'target', 'family']);
	}
	const wanping = config.get_all('huayi_firewall', 'wanping');
	if (wanping?.wanping_en == '0')
		push(changes, ['set', 'firewall.@rule[1].enabled', '0']);
}

export function stock_web_plan(config) {
	check_stock_mode(config);
	const lan = named_section(config, 'network', 'lan', 'interface');
	const wan = named_section(config, 'network', 'wan', 'interface');
	const lan_ok = lan.ifname == 'eth0.1' || lan.ifname == 'eth0.1 ra0';
	const wan_ok = !wan.ifname || wan.ifname == 'eth0.2';
	if (!lan_ok || !wan_ok || wan.proto != 'dhcp')
		die('unsupported stock LAN/WAN topology');
	const address = ipv4(lan.ipaddr);
	if (lan.netmask != '255.255.255.0' || address[3] == 0 || address[3] == 255)
		die('stock migration requires a /24 management address');
	number_in(wan.mtu ?? '1500', 576, 1500);
	const changes = [
		['set', 'network.lan.ipaddr', lan.ipaddr + '/24'],
		['delete', 'network.lan.netmask'],
		['set', 'network.lan.device', 'br-lan'],
		['set', 'network.wan.device', 'eth0.2'],
		['set', 'network.wan.proto', 'dhcp'],
	];
	if (lan.macaddr)
		push(changes, ['set', 'network.lan.macaddr', mac_address(lan.macaddr)]);
	if (wan.macaddr)
		push(changes, ['set', 'network.wan.macaddr', mac_address(wan.macaddr)]);
	put_options(changes, 'network.wan.', wan, ['hostname', 'mtu', 'peerdns', 'dns', 'metric']);
	migrate_dhcp(config, changes, address);
	migrate_wifi(config, changes);
	migrate_services(config, changes);
	return { version: 1, changes: changes };
};

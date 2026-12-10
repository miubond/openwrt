'use strict';

import { readfile, writefile, stat, chmod, rename } from 'fs';
import { cursor } from 'uci';
import { stock_web_plan } from '/usr/share/mp716/stock-014-web.uc';

const directory = '/etc/mp716-migration/';
const stock_directory = directory + 'stock-014/';
const fields = [
	/^network\.lan\.(ipaddr|device|macaddr)$/,
	/^network\.wan\.(device|proto|macaddr|hostname|mtu|peerdns|dns|metric)$/,
	/^dhcp\.lan\.(ignore|start|limit|leasetime)$/,
	/^dhcp\.@dnsmasq\[0\]\.(domainneeded|boguspriv|filterwin2k|localise_queries|rebind_protection|rebind_localhost|local|domain|expandhosts|nonegcache|authoritative|readethers|localservice)$/,
	/^dhcp\.mp716_stock_[0-9]{1,3}(\.(ip|mac|name|dns|leasetime))?$/,
	/^wireless\.radio0\.(disabled|country|channel|htmode)$/,
	/^wireless\.default_radio0(\.(device|network|mode|disabled|ssid|key|encryption|hidden|isolate))?$/,
	/^system\.(@system\[0\]\.(hostname|timezone|log_size)|ntp\.(enabled|enable_server|server))$/,
	/^upnpd\.config\.(enabled|enable_upnp|enable_natpmp|secure_mode|log_output|port|download|upload|uuid|internal_iface|external_iface)$/,
	/^upnpd\.@perm_rule\[[01]\]\.(action|ext_ports|int_addr|int_ports|comment)$/,
	/^firewall\.@rule\[1\]\.enabled$/,
];
const fixed = {
	'network.lan.device': 'br-lan', 'network.wan.device': 'eth0.2', 'network.wan.proto': 'dhcp',
	'wireless.default_radio0': 'wifi-iface', 'wireless.default_radio0.device': 'radio0',
	'wireless.default_radio0.network': 'lan', 'wireless.default_radio0.mode': 'ap',
	'wireless.default_radio0.disabled': '0', 'wireless.radio0.htmode': 'HT20',
	'upnpd.config.internal_iface': 'lan', 'upnpd.config.external_iface': 'wan',
	'firewall.@rule[1].enabled': '0',
};
const http_rule = {
	'firewall.mp716_stock_http': 'rule', 'firewall.mp716_stock_http.name': 'Stock-014-HTTP-management',
	'firewall.mp716_stock_http.src': 'wan', 'firewall.mp716_stock_http.proto': 'tcp',
	'firewall.mp716_stock_http.dest_port': '80', 'firewall.mp716_stock_http.target': 'ACCEPT',
	'firewall.mp716_stock_http.family': 'ipv4',
};

function allowed(key) {
	if (http_rule[key] != null)
		return true;
	for (let i = 0; i < length(fields); i++)
		if (match(key, fields[i]))
			return true;
	return false;
}

function validate_plan(doc) {
	if (type(doc) != 'object' || length(keys(doc)) != 2 || doc.version !== 1 ||
	    type(doc.changes) != 'array' || length(doc.changes) > 2048)
		die('invalid migration plan');

	const entries = {};
	for (let i = 0; i < length(doc.changes); i++) {
		let row = doc.changes[i];
		if (type(row) != 'array' || type(row[1]) != 'string')
			die('invalid migration field');
		let op = row[0], key = row[1], value = row[2];
		let list_option = key == 'network.wan.dns' || key == 'system.ntp.server';
		if (op == 'delete' && length(row) == 2 && entries[key] == null &&
		    (list_option || key == 'network.lan.netmask')) {
			entries[key] = list_option ? [] : null;
			continue;
		}
		if (length(row) != 3 || type(value) != 'string' || length(value) > 512 ||
		    index(value, '\x00') >= 0 || match(value, /[[:cntrl:]]/) || !allowed(key))
			die('invalid migration value');
		if (op == 'add_list' && list_option && type(entries[key]) == 'array') {
			push(entries[key], value);
			continue;
		}
		if (op != 'set' || entries[key] != null ||
		    (fixed[key] != null && value != fixed[key]) ||
		    (http_rule[key] != null && value != http_rule[key]) ||
		    (match(key, /^dhcp\.mp716_stock_[0-9]{1,3}$/) && value != 'host'))
			die('invalid migration operation');
		entries[key] = value;
	}
	let ip = entries['network.lan.ipaddr'];
	let ssid = entries['wireless.default_radio0.ssid'];
	let psk = entries['wireless.default_radio0.key'];
	let encryption = entries['wireless.default_radio0.encryption'];
	let open_wifi = encryption == 'none' && !psk;
	let psk_wifi = encryption && match(encryption, /^(psk2|psk-mixed)(\+ccmp)?$/) &&
		psk && length(psk) >= 8 && (length(psk) <= 63 || match(psk, /^[a-fA-F0-9]{64}$/));
	if (!ip || !match(ip, /^([0-9]{1,3}\.){3}[0-9]{1,3}\/24$/) ||
	    !ssid || length(ssid) > 32 || (!open_wifi && !psk_wifi) ||
	    entries['wireless.default_radio0'] != 'wifi-iface' ||
	    entries['wireless.default_radio0.device'] != 'radio0' ||
	    entries['wireless.default_radio0.mode'] != 'ap' ||
	    entries['wireless.default_radio0.network'] != 'lan')
		die('missing or invalid essential migration data');
	let octets = split(split(ip, '/')[0], '.');
	for (let i = 0; i < length(octets); i++)
		if (int(octets[i]) > 255 || (i == 3 && (int(octets[i]) < 1 || int(octets[i]) > 254)))
			die('invalid LAN address');
	let http_keys = keys(http_rule), count = 0;
	for (let i = 0; i < length(http_keys); i++)
		if (entries[http_keys[i]] != null)
			count++;
	if (count && count != length(http_keys))
		die('incomplete WAN HTTP exception');
	return entries;
}

function root_record(shadow) {
	if (!shadow || length(shadow) > 65536)
		die('invalid shadow input');
	const lines = split(shadow, '\n');
	let record = null;
	for (let i = 0; i < length(lines); i++) {
		let parts = split(lines[i], ':');
		if (parts[0] == 'root') {
			if (record || length(parts) != 9)
				die('invalid or duplicate root shadow record');
			record = { lines, line: i, parts };
		}
	}
	if (!record)
		die('missing root shadow record');
	return record;
}

function migrate_shadow(shadow, hash) {
	if (!hash || !(match(hash, /^\$1\$[a-zA-Z0-9./]{1,8}\$[a-zA-Z0-9./]{22}$/) ||
		       match(hash, /^\$5\$(rounds=[0-9]{4,9}\$)?[a-zA-Z0-9./]{1,16}\$[a-zA-Z0-9./]{43}$/) ||
		       match(hash, /^\$6\$(rounds=[0-9]{4,9}\$)?[a-zA-Z0-9./]{1,16}\$[a-zA-Z0-9./]{86}$/)))
		die('invalid password hash');
	const record = root_record(shadow);
	record.parts[1] = hash;
	record.lines[record.line] = join(':', record.parts);
	return join('\n', record.lines);
}

function apply_migration(shadow_tmp, stock_state) {
	let plan, hash;
	if (stock_state) {
		// Only the preinit-filtered data directory is visible to this UCI cursor.
		const source = cursor(stock_directory + 'uci', stock_state);
		const packages = ['network', 'wireless', 'dhcp', 'system', 'upnpd', 'huayi_firewall',
			'ddns', 'ppl2tp', 'pptpd', 'xl2tpd', 'openvpn', 'huayi_qos'];
		for (let i = 0; i < length(packages); i++)
			if ((i < 6 || stat(stock_directory + 'uci/' + packages[i])) && !source.load(packages[i]))
				die('invalid quarantined stock UCI package');
		plan = stock_web_plan(source);
		hash = root_record(readfile(stock_directory + 'shadow', 65537)).parts[1];
	}
	else {
		let input = readfile(directory + 'migration.json', 65537);
		hash = readfile(directory + 'root-password.hash', 257);
		if (!input || length(input) > 65536 || !hash || length(hash) > 256)
			die('invalid migration inputs');
		plan = json(input);
		hash = replace(hash, /\n$/, '');
	}
	const entries = validate_plan(plan);
	const migrated_shadow = migrate_shadow(readfile('/etc/shadow', 65537), hash);
	let c = cursor();
	if (c.get('network', 'lan', 'device') != 'br-lan' ||
	    c.get('network', 'wan', 'device') != 'eth0.2' ||
	    (entries['firewall.@rule[1].enabled'] != null && c.get('firewall', '@rule[1]', 'name') != 'Allow-Ping'))
		die('unexpected board defaults');
	if (!stat('/etc/config/wireless') &&
	    (writefile('/etc/config/wireless', '') == null || !chmod('/etc/config/wireless', 0644)))
		die('could not prepare wireless defaults');
	if (c.get('wireless', 'radio0') != 'wifi-device' &&
	    (!c.set('wireless', 'radio0', 'wifi-device') ||
	     !c.set('wireless', 'radio0', 'type', 'mac80211') ||
	     !c.set('wireless', 'radio0', 'path', 'platform/10300000.wmac') ||
	     !c.set('wireless', 'radio0', 'band', '2g')))
		die('could not prepare MT7628 radio');

	const names = keys(entries), packages = {};
	for (let i = 0; i < length(names); i++) {
		let key = names[i], value = entries[key];
		let parts = split(key, '.'), pkg = parts[0], section = parts[1], option = parts[2];
		packages[pkg] = true;
		if (value == null || (type(value) == 'array' && !length(value))) {
			if (c.get(pkg, section, option) != null && !c.delete(pkg, section, option))
				die('could not clear migrated option');
		}
		else if (!(option == null ? c.set(pkg, section, value) : c.set(pkg, section, option, value))) {
			die('could not set migrated option');
		}
	}
	if (writefile(shadow_tmp, migrated_shadow) != length(migrated_shadow) || !chmod(shadow_tmp, 0600))
		die('could not stage root credentials');
	const updated = keys(packages);
	for (let i = 0; i < length(updated); i++)
		if (!c.commit(updated[i]))
			die('could not commit migrated settings');
	if (!rename(shadow_tmp, '/etc/shadow'))
		die('could not install root credentials');
}

apply_migration(ARGV[0], ARGV[1]);

'use strict';
import { readfile } from 'fs';
import { command } from '/usr/share/mp716/admin-state.uc';
import { cidr4, ipv6_addr, WG_CLIENT_IF } from '/usr/share/mp716/wireguard.uc';

// Only locally originated traffic checks this table, which holds host routes
// for cloud endpoints and DNS. Forwarded LAN packets keep the normal VPN rules.
const TABLE = '316', PRIORITY = '10530', PROTOCOL = '99';

function address_family(address) {
	if (cidr4(address + '/32')) return 4;
	if (index(address, ':') >= 0 && ipv6_addr(address)) return 6;
	return 0;
}

function public_resolver(address) {
	if (address_family(address) == 6) return !!match(address, /^[23][0-9a-f]{0,3}:/i);
	if (address_family(address) != 4) return false;
	let p = map(split(address, '.'), (part) => int(part));
	return p[0] > 0 && p[0] < 224 && index([10, 127], p[0]) < 0 &&
		!(p[0] == 100 && p[1] >= 64 && p[1] <= 127) && !(p[0] == 169 && p[1] == 254) &&
		!(p[0] == 172 && p[1] >= 16 && p[1] <= 31) && !(p[0] == 192 && p[1] == 168);
}

export function recovery_resolvers(raw, tunnel_ready) {
	let interface = '', addresses = [];
	for (let line in split(raw || '', '\n')) {
		let row = match(line, /^# Interface ([A-Za-z0-9_]+)$/);
		if (row) interface = row[1];
		row = match(line, /^nameserver[ \t]+([0-9a-f:.]+)[ \t]*$/i);
		if (!row || !address_family(row[1])) continue;
		if (index(['wan', 'wan6', 'wan_usb'], interface) >= 0 ||
			(!tunnel_ready && interface == WG_CLIENT_IF && public_resolver(row[1])))
			if (index(addresses, row[1]) < 0 && length(addresses) < 8) push(addresses, row[1]);
	}
	return addresses;
};

function wan_default(family, device) {
	if (!match(device || '', /^[A-Za-z0-9_.-]+$/)) return null;
	let ip = 'ip -' + family;
	let row = split(trim(command(ip + ' route show table main default dev ' + device).output || ''), '\n')[0];
	if (!match(row, /^default[ \t]/)) return null;
	let via = match(row, /[ \t]via[ \t]+([0-9a-f:.]+)([ \t]|$)/i);
	if (via && address_family(via[1]) != family) return null;
	return (via ? ' via ' + via[1] : '') + ' dev ' + device + (via ? ' onlink' : '');
}

function mark_local_routes(ip, path, addresses, prune) {
	let row = command(ip + ' rule show').output || '';
	let owned = match(row, /(^|\n)10530:[ \t]+from all iif lo lookup 316[ \t]*(\n|$)/);
	if (!owned && match(row, /(^|\n)10530:/)) return;
	if (!path || !length(addresses)) {
		if (owned) {
			command(ip + ' rule del pref ' + PRIORITY + ' iif lo lookup ' + TABLE);
			command(ip + ' route flush table ' + TABLE + ' proto ' + PROTOCOL);
		}
		return;
	}
	let table = ' table ' + TABLE;
	let tagged = table + ' proto ' + PROTOCOL;
	let current = trim(command(ip + ' route show' + table + ' 2>/dev/null').output || '');
	let managed = trim(command(ip + ' route show' + tagged + ' 2>/dev/null').output || '');
	if (!owned && current != managed) return;
	for (let address in addresses)
		command(ip + ' route replace ' + address + path + tagged);
	if (!owned && command(ip + ' rule add pref ' + PRIORITY + ' iif lo lookup ' + TABLE).code != 0) return;
	if (!prune) return;
	for (let line in split(managed, '\n')) {
		let destination = split(line, /[ \t]+/)[0];
		if (address_family(destination) && index(addresses, destination) < 0)
			command(ip + ' route del ' + destination + tagged);
	}
}

function add_targets(targets, addresses) {
	for (let address in addresses) {
		let list = targets[sprintf('%d', address_family(address))];
		if (list && length(list) < 16 && index(list, address) < 0) push(list, address);
	}
}

function resolve_hosts(targets, hosts) {
	let unresolved = [];
	for (let host in hosts) {
		let result = address_family(host) ? host : command('/usr/bin/resolveip -t 4 ' + host + ' 2>/dev/null').output;
		let addresses = filter(split(trim(result || ''), /[ \t\r\n]+/), address_family);
		if (!length(addresses)) push(unresolved, host);
		add_targets(targets, addresses);
	}
	return unresolved;
}

function prime_resolvers(paths, dns) {
	let targets = { '4': [], '6': [] };
	add_targets(targets, dns);
	for (let family in ['4', '6'])
		if (paths[family] && length(targets[family]))
			mark_local_routes('ip -' + family, paths[family], targets[family], false);
}

export function refresh_cloud_wan_routes(device, device6, client, hosts) {
	let active = client?.enabled == true && client.routeMode == 'global';
	let paths = {
		'4': active ? wan_default(4, device) : null,
		'6': active ? wan_default(6, device6 || device) : null,
	};
	let targets = { '4': [], '6': [] };
	if (paths['4'] || paths['6']) {
		let result = command('/usr/bin/wg show ' + WG_CLIENT_IF + ' latest-handshakes 2>/dev/null');
		let row = match(result.output || '', /\t([0-9]+)[ \t]*(\n|$)/);
		let last = int(row?.[1] || 0);
		let tunnel_ready = last > 0 && last <= time() && time() - last <= 180;
		let resolv = readfile('/tmp/resolv.conf.d/resolv.conf.auto', 4096);
		let dns = recovery_resolvers(resolv, tunnel_ready);
		let visited = [];
		for (let host in hosts) {
			if ((!address_family(host || '') && !match(host || '', /^[A-Za-z0-9][A-Za-z0-9.-]*$/)) ||
				index(visited, host) >= 0) continue;
			push(visited, host);
		}
		prime_resolvers(paths, dns);
		let unresolved = resolve_hosts(targets, visited);
		// A recent handshake shows the peer is reachable, but the resolver may
		// still be unable to reply through the tunnel.
		if (tunnel_ready && length(unresolved)) {
			let recovery = recovery_resolvers(resolv, false);
			let extra = filter(recovery, (address) => paths[sprintf('%d', address_family(address))] && index(dns, address) < 0);
			if (length(extra)) {
				prime_resolvers(paths, extra);
				resolve_hosts(targets, unresolved);
				dns = recovery;
			}
		}
		add_targets(targets, dns);
	}
	for (let family in ['4', '6']) mark_local_routes('ip -' + family, paths[family], targets[family], true);
};

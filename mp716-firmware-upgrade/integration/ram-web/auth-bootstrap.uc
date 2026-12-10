'use strict';
import { ip, number_ip } from '/usr/share/mp716/vpn-config.uc';
import { chmod } from 'fs';

export function root_password_unset(shadow) {
	for (let row in split(shadow || '', '\n')) {
		let fields = split(row, ':');
		if (fields[0] == 'root') return length(fields) == 9 && fields[1] == '';
	}
	return false;
};

// MD5 and SHA-256 hashes arrive from the stock 014 admin account.
export function web_password_hash_valid(hash) {
	return type(hash) == 'string' && (
		!!match(hash, /^\$1\$[.\/0-9A-Za-z]{1,8}\$[.\/0-9A-Za-z]{22}$/) ||
		!!match(hash, /^\$5\$(rounds=[0-9]{4,9}\$)?[.\/0-9A-Za-z]{1,16}\$[.\/0-9A-Za-z]{43}$/) ||
		!!match(hash, /^\$6\$(rounds=[0-9]{4,9}\$)?[.\/0-9A-Za-z]{1,16}\$[.\/0-9A-Za-z]{86}$/));
};

export function web_login_account(c) {
	return c.get('rpcd', 'mp716_web') == 'login' ? 'admin' : 'root';
};

// rpcd accepts any password for an account whose stored hash is empty.
export function web_login_password_set(c, shadow) {
	if (web_login_account(c) == 'admin')
		return web_password_hash_valid(c.get('rpcd', 'mp716_web', 'password'));
	for (let row in split(shadow || '', '\n')) {
		let fields = split(row, ':');
		if (fields[0] == 'root') return length(fields) > 1 && length(fields[1]) > 0;
	}
	return false;
};

export function save_web_password_hash(c, hash) {
	if (!web_password_hash_valid(hash)) die('Web 管理员密码哈希无效');
	if (!c.set('rpcd', 'mp716_web', 'login') ||
	    !c.set('rpcd', 'mp716_web', 'username', 'admin') ||
	    !c.set('rpcd', 'mp716_web', 'password', hash) ||
	    !c.set('rpcd', 'mp716_web', 'read', ['*']) ||
	    !c.set('rpcd', 'mp716_web', 'write', ['*']) ||
	    !c.commit('rpcd') || !chmod('/etc/config/rpcd', 0600))
		die('无法保存 Web 管理员密码');
};

export function setup_lan_client(lan, server, remote) {
	if (!lan?.up || !ip(server) || !ip(remote) || remote == server) return false;
	for (let address in lan['ipv4-address'] || []) {
		let bits = address.mask;
		if (address.address != server || type(bits) != 'int' || bits < 8 || bits > 30) continue;
		let size = 1;
		for (let bit = bits; bit < 32; bit++) size *= 2;
		let client = number_ip(remote), local = number_ip(server);
		let base = int(local / size) * size;
		if (client > base && client < base + size - 1) return true;
	}
	return false;
};

export function setup_password_valid(password) {
	return type(password) == 'string' && length(password) >= 8 &&
		length(password) <= 32 && !match(password, /[[:cntrl:]]/);
};

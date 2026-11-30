'use strict';
import { ip, number_ip } from '/usr/share/mp716/vpn-config.uc';

export function root_password_unset(shadow) {
	for (let row in split(shadow || '', '\n')) {
		let fields = split(row, ':');
		if (fields[0] == 'root') return length(fields) == 9 && fields[1] == '';
	}
	return false;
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

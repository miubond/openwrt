'use strict';
import { stat, writefile } from 'fs';
import { cursor } from 'uci';
import { connect } from 'ubus';
import { WG_CLIENT_IF, wg_models } from '/usr/share/mp716/wireguard.uc';

const BACKOFF = '/tmp/mp716-wg-reconnect.lock';

export function wg_reconnect_tick() {
	let mark = stat(BACKOFF);
	if (mark && time() - mark.mtime < 20) return;
	if (wg_models(cursor()).wgclient?.enabled != true) return;
	let bus = connect();
	if (!bus) return;
	let name = 'network.interface.' + WG_CLIENT_IF;
	if (bus.call(name, 'status')?.up == true) return;
	if (writefile(BACKOFF, '') == null) return;
	// Reuse the configured interface without replacing its firewall or DNS policy.
	bus.call(name, 'up');
};

const CA_BUNDLE = '/etc/ssl/certs/ca-certificates.crt';
const STRICT_TLS_MARKER = '/usr/share/mp716/strict-uclient-tls';

function validate_url(url, scheme) {
	let prefix = scheme + '://';
	if (type(url) != 'string' || index(url, prefix) != 0 ||
		index(url, '\x00') >= 0 || index(url, '\\') >= 0 ||
		match(url, /[[:space:][:cntrl:]#]/))
		die('云端请求地址无效');

	let authority = split(substr(url, length(prefix)), /[\/?]/)[0];
	if (!length(authority) || index(authority, '@') >= 0)
		die('云端请求地址无效');
}

function request_headers(input) {
	let headers = { Connection: 'close' };
	if (input == null)
		return headers;
	if (type(input) != 'object')
		die('云端请求头无效');

	let names = {};
	for (let name in keys(input)) {
		let value = input[name], lower = lc(name);
		if (!match(name, /^[!#$%&'*+.^_`|~0-9A-Za-z-]+$/) ||
			type(value) != 'string' || index(value, '\x00') >= 0 ||
			match(value, /[[:cntrl:]]/) || names[lower] ||
			index(['host', 'connection', 'content-length', 'transfer-encoding', 'expect'], lower) >= 0)
			die('云端请求头无效');

		names[lower] = true;
		headers[name] = value;
	}
	return headers;
}

function exchange(loop, url, tls, method, headers, body, max_bytes, timeout_ms) {
	let uclient = require('uclient');
	let result = '', status_ok = false, complete = false, failed = false;
	let fail = () => {
		failed = true;
		loop.end();
	};
	let client;
	client = uclient.new(url, null, {
		header_done: () => {
			let status = client.status();
			status_ok = status.status >= 200 && status.status < 300;
			if (!status_ok) fail();
		},
		data_read: () => {
			if (failed || !status_ok) return;
			result += client.read(max_bytes + 1 - length(result)) || '';
			if (length(result) > max_bytes) fail();
		},
		data_eof: () => {
			complete = client.status().data_eof;
			loop.end();
		},
		error: fail
	});
	if (!client)
		return null;

	let input = { headers };
	if (method == 'POST')
		input.post_data = body;

	try {
		if ((!tls || client.ssl_init({ ca_files: [CA_BUNDLE], verify: true })) &&
			client.set_timeout(timeout_ms) && client.connect() && client.request(method, input))
			loop.run();
		else
			failed = true;
	} catch (e) {
		failed = true;
	}
	client.disconnect();
	client.free();

	return (!failed && status_ok && complete) ? result : null;
}

function bounded_request(url, tls, method, headers, body, max_bytes, timeout_ms) {
	let loop = require('uloop');
	let worker, deadline, result, timed_out = false, active = true;
	try {
		loop.init();
		// DNS resolution in uclient can block before its callbacks start.
		// Keep the overall deadline in the parent and the request in a fork.
		deadline = loop.timer(timeout_ms, () => {
			timed_out = true;
			worker?.kill();
			loop.end();
		});
		if (deadline) {
			worker = loop.task(() => {
				loop.init();
				return exchange(loop, url, tls, method, headers, body, max_bytes, timeout_ms);
			}, (reply) => {
				if (!active) return;
				result = reply;
				loop.end();
			}, () => null);
		}
		if (worker)
			loop.run();
	} catch (e) {
		result = null;
	}
	active = false;
	deadline?.cancel();
	if (worker && !worker.finished()) {
		worker.kill();
		loop.run(0);
	}

	if (timed_out || type(result) != 'string')
		die('云端请求失败');
	return result;
}

export function request(url, options) {
	validate_url(url, 'https');
	// The stock mbedTLS ustream backend can flush pending writes before a
	// hostname mismatch aborts the connection. Only a build with required
	// handshake verification may enable this transport.
	if (!require('fs').stat(STRICT_TLS_MARKER))
		die('云端请求缺少严格 TLS 校验组件');
	if (options != null && type(options) != 'object')
		die('云端请求选项无效');
	options = options ?? {};
	let method = options.method ?? 'GET';
	let body = options.body ?? '';
	let max_bytes = options.max_bytes ?? 8192;
	let timeout_ms = options.timeout_ms ?? 15000;
	if ((method != 'GET' && method != 'POST') || type(body) != 'string' ||
		(method == 'GET' && length(body)) ||
		type(max_bytes) != 'int' || max_bytes < 0 || max_bytes >= 2147483647 ||
		type(timeout_ms) != 'int' || timeout_ms <= 0 || timeout_ms >= 2147483647)
		die('云端请求选项无效');
	return bounded_request(url, true, method, request_headers(options.headers), body,
		max_bytes, timeout_ms);
};

export function telemetry_request(url, body) {
	validate_url(url, 'http');
	let doc;
	try {
		if (type(body) == 'string')
			doc = json(body);
	} catch (e) {}
	if (type(doc) != 'object')
		die('明文遥测格式无效');
	for (let name in ['key', 'vpn_key', 'vpn_account']) {
		let value = doc[name];
		if (value != null && (type(value) != 'string' || length(value)))
			die('明文遥测不能包含凭据');
		delete doc[name];
	}
	// The caller builds the telemetry allowlist. Re-encode the validated object
	// so a duplicate JSON key cannot bypass the credential check above.
	return bounded_request(url, false, 'POST', {
		Connection: 'close',
		'Content-Type': 'application/json',
		Accept: 'application/json'
	}, sprintf('%J', doc), 65536, 30000);
};

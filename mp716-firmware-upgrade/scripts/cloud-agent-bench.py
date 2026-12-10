#!/usr/bin/env python3
"""Prepare a RAM-only MP716 backend and serve synthetic traffic on host loopback."""

import argparse
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import re
import socketserver
import sys
import threading


REPORT_PORT = 19527
HTTP_PORT = 18080
WG_URL = f'http://127.0.0.1:{HTTP_PORT}/wg.conf'
FRAME_LIMIT = 65536
OBSERVED = ('serial_num', 'amound_start', 'amound_end', 'limitspeed', 'vpn_status')
SYNTHETIC = {
    'IMEI': '490154203237518', 'MAC': '', 'ssid': '', 'key': '',
    'gateway_ipaddr': '', 'vpn_account': '', 'vpn_key': '',
}

LOOPBACK_WG_READER = r"""function download_text(url) {
	if (url != 'http://127.0.0.1:18080/wg.conf') die('invalid bench WireGuard fixture URL');
	let uclient = require('uclient'), loop = require('uloop');
	let raw = '', status = 0, complete = false, failed = false;
	let fail = () => { failed = true; loop.end(); };
	let client;
	client = uclient.new(url, null, {
		header_done: () => { status = client.status().status; if (status != 200) fail(); },
		data_read: () => {
			if (failed || status != 200) return;
			raw += client.read(8193 - length(raw)) || '';
			if (length(raw) > 8192) fail();
		},
		data_eof: () => { complete = client.status().data_eof; loop.end(); },
		error: fail
	});
	if (!client) die('bench request setup failed');
	let deadline;
	try {
		deadline = loop.timer(15000, fail);
		if (!deadline || !client.set_timeout(10000) || !client.connect() ||
			!client.request('GET', { headers: { Connection: 'close' } })) die('bench request failed');
		loop.run();
	} catch (e) { failed = true; }
	deadline?.cancel();
	client.disconnect();
	client.free();
	if (failed || status != 200 || !complete) die('bench download failed');
	return validate_wg_text(raw);
}"""


def prepare(source, output):
    data = source.read_text(encoding='utf-8')
    config = (
        "function cloud_cfg(c) {\n"
        "\treturn { enabled: true, authenticated: false, commands: true, transport: 'tcp', "
        f"server: '127.0.0.1', port: {REPORT_PORT}, report_url: 'tcp://127.0.0.1:{REPORT_PORT}', "
        f"imei: '{SYNTHETIC['IMEI']}' }};\n"
        "}"
    )
    for name, replacement in [('cloud_cfg', config), ('download_text', LOOPBACK_WG_READER)]:
        data, count = re.subn(rf'^function {name}\([^\n]*\) \{{[\s\S]*?^\}}$', lambda _: replacement, data, flags=re.M)
        if count != 1:
            raise ValueError(f'Backend is missing the expected {name} function')
    substitutions = {
        '\t\tMAC: uc(mac),': "\t\tMAC: '',",
        '\t\tssid: wifi.ssid,': "\t\tssid: '',",
        '\t\tkey: wifi.key,': "\t\tkey: '',",
        '\t\tgateway_ipaddr: lan_ip(c),': "\t\tgateway_ipaddr: '',",
        "\t\tvpn_account: cfg.authenticated ? state.vpn_account : '',": "\t\tvpn_account: '',",
        "\t\tvpn_key: cfg.authenticated ? state.vpn_key : '',": "\t\tvpn_key: '',",
    }
    for before, after in substitutions.items():
        if data.count(before) != 1:
            raise ValueError(f'Backend does not match the expected source: {before}')
        data = data.replace(before, after)
    with output.open('x', encoding='utf-8', newline='\n') as file:
        file.write(data)


def log(event, **fields):
    print(json.dumps({'time': datetime.now(timezone.utc).isoformat(), 'event': event, **fields}), flush=True)


def response(path, has_config):
    reply = json.loads(path.read_text(encoding='utf-8'))
    if not isinstance(reply, dict) or set(reply) - {'status', 'nexttime', 'command'}:
        raise ValueError('Reply must contain status, nexttime and optional command')
    status, interval = reply.get('status'), reply.get('nexttime')
    if type(status) is not int or type(interval) is not int or not 0 <= interval <= 86400:
        raise ValueError('Invalid bench status or nexttime')
    command = reply.get('command', {})
    allowed = {'amound_end', 'limitspeed', 'client_max', 'vpn_status', 'vpn_file'}
    if not isinstance(command, dict) or set(command) - allowed:
        raise ValueError('Bench command contains unsupported fields')
    for name in allowed - {'vpn_file'}:
        if name in command and (type(command[name]) is not int or command[name] < 0):
            raise ValueError(f'Invalid integer bench field: {name}')
    if 'vpn_file' in command and (command['vpn_file'] != WG_URL or not has_config):
        raise ValueError(f'Bench config must be served from {WG_URL}')
    return reply


class BenchTCPServer(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


class BenchTCPHandler(socketserver.StreamRequestHandler):
    def handle(self):
        self.request.settimeout(90)
        while True:
            try:
                line = self.rfile.readline(FRAME_LIMIT + 2)
                if not line:
                    return
                if not line.endswith(b'\n') or len(line) > FRAME_LIMIT + 1:
                    log('invalid_frame')
                    return
                report = json.loads(line)
                if not isinstance(report, dict) or any(report.get(k) != v for k, v in SYNTHETIC.items()):
                    log('rejected_non_synthetic_report')
                    return
                if any(type(report.get(key)) is not int or report[key] < 0 for key in OBSERVED):
                    log('invalid_report_counters')
                    return
                log('report', **{key: report[key] for key in OBSERVED})
                with self.server.command_lock:
                    path = self.server.reply_path
                    if path.exists():
                        reply = response(path, self.server.has_config)
                        self.wfile.write(json.dumps(reply).encode('utf-8') + b'\n')
                        path.unlink()
                        log('sent_reply', status=reply['status'], fields=sorted(reply.get('command', {})))
                    else:
                        self.wfile.write(b'{"status":0,"nexttime":5}\n')
            except (OSError, ValueError) as exc:
                log('request_error', error=type(exc).__name__)
                return


class BenchConfigHandler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        body = self.server.config if self.path == '/wg.conf' else None
        if body is None:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header('Content-Type', 'text/plain')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)
        log('served_synthetic_wireguard_config')


def serve(reply_path, config_path):
    config = config_path.read_bytes() if config_path else None
    if config is not None and not 0 < len(config) <= 8192:
        raise ValueError('Bench WireGuard config must contain at most 8192 bytes')
    with ThreadingHTTPServer(('127.0.0.1', HTTP_PORT), BenchConfigHandler) as http:
        http.config = config
        thread = threading.Thread(target=http.serve_forever, daemon=True)
        thread.start()
        try:
            with BenchTCPServer(('127.0.0.1', REPORT_PORT), BenchTCPHandler) as tcp:
                tcp.reply_path = reply_path
                tcp.has_config = config is not None
                tcp.command_lock = threading.Lock()
                log('listening', report_port=REPORT_PORT, config_port=HTTP_PORT)
                tcp.serve_forever()
        finally:
            http.shutdown()
            thread.join()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest='action', required=True)
    generator = actions.add_parser('prepare', help='write a separate bench backend; use source from the candidate image')
    generator.add_argument('source', type=Path)
    generator.add_argument('output', type=Path)
    server = actions.add_parser('serve', help='listen on 127.0.0.1 only')
    server.add_argument('--reply', type=Path, required=True, help='one-shot response JSON file consumed after send')
    server.add_argument('--wg-config', type=Path, help='test WireGuard config, never written to logs')
    args = parser.parse_args()
    try:
        if args.action == 'prepare':
            prepare(args.source, args.output)
        else:
            serve(args.reply, args.wg_config)
    except (OSError, ValueError) as exc:
        print(f'Bench fixture failed: {exc}', file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        return 130
    return 0


if __name__ == '__main__':
    sys.exit(main())

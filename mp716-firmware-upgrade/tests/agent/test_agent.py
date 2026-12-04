"""Exercise the C agent with local TCP connections and a fake HTTP(S) backend."""
from __future__ import annotations
from contextlib import contextmanager
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]


class AgentTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cc = os.environ.get('CC') or shutil.which('clang') or shutil.which('gcc')
        if not cc and os.name == 'nt':
            cc = r'C:\Program Files\LLVM\bin\clang.exe'
        if not cc or not Path(cc).is_file():
            raise RuntimeError('A C compiler is required for the agent tests')
        build = ROOT / 'build' / 'agent'
        build.mkdir(parents=True, exist_ok=True)
        suffix = '.exe' if os.name == 'nt' else ''
        cls.agent = build / ('mp716-cloud-agent' + suffix)
        cls.probe = build / ('tcp-probe' + suffix)
        common = [cc, '-std=c99', '-Wall', '-Wextra', '-Werror', '-I', str(ROOT / 'agent')]
        if os.name == 'nt':
            common += ['-D_CRT_SECURE_NO_WARNINGS']
        libraries = ['-lws2_32'] if os.name == 'nt' else []
        subprocess.run([*common, '-o', str(cls.agent), *map(str, (ROOT / 'agent' / n for n in
                        ('main.c', 'tcp_client.c', 'persist.c', 'imei.c', 'wgenc.c'))), *libraries], check=True)
        subprocess.run([*common, '-o', str(cls.probe), str(ROOT / 'tests/agent/tcp_probe.c'),
                        str(ROOT / 'agent/tcp_client.c'), *libraries], check=True)
        if sys.platform == 'linux':
            cls.imei_probe = build / 'imei-probe'
            subprocess.run([*common, '-o', str(cls.imei_probe), str(ROOT / 'tests/agent/imei_probe.c'),
                            str(ROOT / 'agent/imei.c'), str(ROOT / 'agent/tcp_client.c')], check=True)

    def serial_query(self, exchanges, *, terminate=False):
        import select
        import termios

        master, slave = os.openpty()
        original = termios.tcgetattr(slave)
        process = subprocess.Popen([str(self.imei_probe), os.ttyname(slave)],
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            for command, response in exchanges:
                output = bytearray()
                while len(output) < len(command):
                    ready, _, _ = select.select([master], [], [], 2)
                    self.assertTrue(ready, f'expected modem command {command!r}')
                    output.extend(os.read(master, len(command) - len(output)))
                self.assertEqual(output, command)
                for fragment in response:
                    os.write(master, fragment)
                    time.sleep(.01)
            if terminate:
                process.terminate()
            stdout, stderr = process.communicate(timeout=3)
            self.assertEqual(termios.tcgetattr(slave), original)
            self.assertFalse(select.select([master], [], [], 0)[0], 'unexpected additional modem command')
            return process.returncode, stdout, stderr
        finally:
            if process.poll() is None:
                process.terminate()
                process.communicate(timeout=3)
            os.close(master)
            os.close(slave)

    def run_backend_exchange(self, root, *, endpoint=b'TRANSPORT=https\n', exchange='success'):
        backend = root / 'backend.py'
        backend.write_text('''import json, os, pathlib, sys
root = pathlib.Path(os.environ['AGENT_TEST_RUNTIME'])
response = root / 'response.json'
mode = sys.argv[1]
with (root / 'events').open('a') as events:
    events.write(mode + '\\n')
if mode == 'endpoint':
    sys.stdout.buffer.write((root / 'endpoint').read_bytes())
elif mode == 'prepare':
    (root / 'report.json').write_text('{"IMEI":"BACKEND-TEST"}')
    print('OK')
elif mode == 'exchange':
    assert len(sys.argv) == 2
    assert json.loads((root / 'report.json').read_text()) == {'IMEI': 'BACKEND-TEST'}
    assert not response.exists()
    behavior = os.environ['AGENT_TEST_EXCHANGE']
    if behavior == 'success':
        response.write_text('{"status":0,"nexttime":60}')
    elif behavior == 'failed':
        response.write_text('{"status":1}')
        sys.exit(1)
    elif behavior == 'empty':
        response.touch()
    elif behavior == 'oversized':
        response.write_bytes(b'x' * 65537)
elif mode == 'handle':
    assert len(sys.argv) == 3 and pathlib.Path(sys.argv[2]) == response
    assert json.loads(response.read_text()) == {'status': 0, 'nexttime': 60}
    print('NEXT=60')
''')
        (root / 'endpoint').write_bytes(endpoint)
        (root / 'response.json').write_text('{"status":1,"stale":true}')
        env = {**os.environ, 'AGENT_TEST_RUNTIME': str(root), 'AGENT_TEST_EXCHANGE': exchange}
        result = subprocess.run([str(self.agent), '--once', '--runtime', str(root),
                                 '--backend', sys.executable, str(backend)],
                                env=env, capture_output=True, timeout=10)
        return result, (root / 'events').read_text().splitlines()

    @contextmanager
    def trigger_daemon(self, root, *, failed_attempts=0, hold_first=False):
        backend = root / 'backend.py'
        backend.write_text('''import json, os, pathlib, sys, time
root = pathlib.Path(os.environ['AGENT_TEST_RUNTIME'])
mode = sys.argv[1]

def event(text):
    with (root / 'events').open('a') as log:
        log.write(text + '\\n')

def number(name):
    path = root / name
    return int(path.read_text()) if path.exists() else 0

if mode == 'boot':
    event(mode)
elif mode == 'endpoint':
    print('TRANSPORT=https')
elif mode == 'prepare':
    (root / 'report.json').write_text(json.dumps({'serial_num': number('serial')}))
    print('OK')
elif mode == 'exchange':
    attempt = number('attempts') + 1
    (root / 'attempts').write_text(str(attempt))
    serial = json.loads((root / 'report.json').read_text())['serial_num']
    event(f'exchange:{serial}')
    if attempt == 1 and os.environ['AGENT_TEST_HOLD_FIRST'] == '1':
        deadline = time.monotonic() + 8
        while not (root / 'release').exists():
            if time.monotonic() >= deadline:
                sys.exit(1)
            time.sleep(.02)
    if attempt <= int(os.environ['AGENT_TEST_FAILED_ATTEMPTS']):
        sys.exit(1)
    (root / 'response.json').write_text('{"status":0}')
elif mode == 'handle':
    assert json.loads(pathlib.Path(sys.argv[2]).read_text())['status'] == 0
    serial = number('serial')
    (root / 'serial').write_text(str(serial + 1))
    event(f'handle:{serial}')
    print('NEXT=86400')
''')
        env = {**os.environ, 'AGENT_TEST_RUNTIME': str(root),
               'AGENT_TEST_FAILED_ATTEMPTS': str(failed_attempts), 'AGENT_TEST_HOLD_FIRST': str(int(hold_first))}
        with (root / 'retry.log').open('wb') as log:
            process = subprocess.Popen([str(self.agent), '--runtime', str(root), '--backend',
                                         sys.executable, str(backend)], env=env,
                                       stdout=subprocess.DEVNULL, stderr=log)
            try:
                yield
            finally:
                process.terminate()
                process.wait(timeout=4)

    def report_trigger(self, runtime):
        return subprocess.run([str(self.agent), '--trigger', '--runtime', str(runtime)],
                              capture_output=True, timeout=4)

    @staticmethod
    def trigger_events(root):
        path = root / 'events'
        return path.read_text().splitlines() if path.exists() else []

    def wait_for(self, predicate, label, timeout=6):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if predicate():
                return
            time.sleep(.02)
        self.fail(f'timed out waiting for {label}')

    def exchange(self, serve, *, count=1, timeout=1000, body='{"IMEI":"TEST"}'):
        errors = []
        with socket.socket() as listener:
            listener.bind(('127.0.0.1', 0))
            listener.listen()
            listener.settimeout(5)

            def worker():
                try:
                    conn, _ = listener.accept()
                    with conn:
                        conn.settimeout(3)
                        serve(conn)
                except Exception as e:
                    errors.append(e)

            thread = threading.Thread(target=worker, daemon=True)
            thread.start()
            start = time.monotonic()
            result = subprocess.run([str(self.probe), body, str(listener.getsockname()[1]),
                                     str(count), str(timeout)], capture_output=True, timeout=6)
            elapsed = time.monotonic() - start
            thread.join(4)
            self.assertFalse(thread.is_alive(), 'server did not finish')
            if errors:
                self.fail(f'{errors[0]}: client rc={result.returncode}, stderr={result.stderr!r}')
            return result, elapsed

    def test_fragmented_response_and_report_newline(self):
        def serve(conn):
            self.assertEqual(conn.makefile('rb').readline(), b'{"IMEI":"TEST"}\n')
            for part in (b'{"sta', b'tus":0,', b'"nexttime":60}', b'\r', b'\n'):
                conn.sendall(part)
        result, _ = self.exchange(serve)
        self.assertEqual(result.returncode, 0)
        self.assertEqual(json.loads(result.stdout), {'status': 0, 'nexttime': 60})

    def test_coalesced_lines_survive_next_exchange_on_same_connection(self):
        def serve(conn):
            reader = conn.makefile('rb')
            self.assertTrue(reader.readline().endswith(b'\n'))
            conn.sendall(b'{"status":0}\n{"status":1}\n')
            self.assertTrue(reader.readline().endswith(b'\n'))
        result, _ = self.exchange(serve, count=2)
        self.assertEqual(result.returncode, 0)
        self.assertEqual([json.loads(x)['status'] for x in result.stdout.splitlines()], [0, 1])

    def test_large_report_is_written_completely(self):
        body = '{"pad":"' + 'x' * 24000 + '"}'
        def serve(conn):
            self.assertEqual(conn.makefile('rb').readline(), body.encode() + b'\n')
            conn.sendall(b'{"status":0}\n')
        self.assertEqual(self.exchange(serve, body=body)[0].returncode, 0)

    def test_unterminated_line_at_eof_is_rejected(self):
        def serve(conn):
            conn.recv(1024)
            conn.sendall(b'{"status":0}')
        self.assertNotEqual(self.exchange(serve)[0].returncode, 0)

    def test_embedded_nul_is_rejected(self):
        def serve(conn):
            conn.recv(1024)
            conn.sendall(b'{"status":0}\x00hidden\n')
        self.assertNotEqual(self.exchange(serve)[0].returncode, 0)

    def test_oversized_response_is_rejected(self):
        def serve(conn):
            conn.recv(1024)
            try:
                conn.sendall(b'x' * 66000 + b'\n')
            except (ConnectionResetError, BrokenPipeError):
                pass
        self.assertNotEqual(self.exchange(serve)[0].returncode, 0)

    def test_timeout_is_total_deadline_not_reset_by_each_byte(self):
        def serve(conn):
            conn.recv(1024)
            for _ in range(40):
                try:
                    conn.sendall(b'x')
                except (ConnectionResetError, ConnectionAbortedError, BrokenPipeError):
                    break
                time.sleep(.025)
        result, elapsed = self.exchange(serve, timeout=150)
        self.assertNotEqual(result.returncode, 0)
        self.assertLess(elapsed, .8)

    def test_atomic_store_replaces_and_missing_source_preserves_destination(self):
        with tempfile.TemporaryDirectory(dir=ROOT / 'build') as folder:
            source, target = Path(folder) / 'new', Path(folder) / 'state'
            source.write_text('new state')
            target.write_text('old state')
            subprocess.run([str(self.agent), '--store', str(source), str(target)], check=True)
            self.assertEqual(target.read_text(), 'new state')
            self.assertFalse(source.exists())
            result = subprocess.run([str(self.agent), '--store', str(source), str(target)])
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(target.read_text(), 'new state')
            if os.name != 'nt':
                self.assertEqual(target.stat().st_mode & 0o777, 0o600)

    @unittest.skipUnless(sys.platform == 'linux', 'requires a Linux PTY')
    def test_imei_requires_explicit_usb_modem_device_path(self):
        master, slave = os.openpty()
        try:
            for port in ('/dev/null', '/dev/ttyUSB', '/dev/ttyUSB0/../tty0', os.ttyname(slave)):
                with self.subTest(port=port):
                    result = subprocess.run([str(self.agent), '--read-imei', port],
                                            capture_output=True, timeout=3)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertEqual(result.stdout, b'')
        finally:
            os.close(master)
            os.close(slave)

    @unittest.skipUnless(sys.platform == 'linux', 'requires a Linux PTY')
    def test_imei_reads_only_exact_result_line_with_success_ack(self):
        responses = (b'\r\nAT+CGSN=1\r\n+CG', b'SN: "359762080000001"\r\n', b'OK\r\n')
        rc, stdout, stderr = self.serial_query([(b'AT+CGSN=1\r', responses)])
        self.assertEqual(rc, 0, stderr)
        self.assertEqual(stdout, b'359762080000001\n')

    @unittest.skipUnless(sys.platform == 'linux', 'requires a Linux PTY')
    def test_imei_falls_back_only_for_unsupported_extended_query(self):
        for unsupported in (b'ERROR', b'+CME ERROR: 4', b'+CME ERROR: Operation not supported'):
            with self.subTest(unsupported=unsupported):
                rc, stdout, stderr = self.serial_query([
                    (b'AT+CGSN=1\r', (unsupported + b'\r\n',)),
                    (b'AT+CGSN\r', (b'359762080000001\r\nOK\r\n',)),
                ])
                self.assertEqual(rc, 0, stderr)
                self.assertEqual(stdout, b'359762080000001\n')

    @unittest.skipUnless(sys.platform == 'linux', 'requires a Linux PTY')
    def test_imei_rejects_malformed_ambiguous_and_unsuccessful_results(self):
        for reply in (b'OK', b'noise 359762080000001\r\nOK', b'+CGSN: 359762080000001 trailing\r\nOK',
                      b'3597620800000011\r\nOK', b'359762080000001\x00\r\nOK',
                      b'359762080000001\r\n359762080000002\r\nOK', b'+CME ERROR: 3'):
            with self.subTest(reply=reply):
                rc, stdout, _ = self.serial_query([(b'AT+CGSN=1\r', (reply + b'\r\n',))])
                self.assertNotEqual(rc, 0)
                self.assertEqual(stdout, b'')

    @unittest.skipUnless(sys.platform == 'linux', 'requires a Linux PTY')
    def test_imei_times_out_or_restores_port_on_signal_without_ack(self):
        for terminate in (False, True):
            with self.subTest(terminate=terminate):
                rc, stdout, _ = self.serial_query([(b'AT+CGSN=1\r', (b'359762080000001\r\n',))],
                                                  terminate=terminate)
                self.assertNotEqual(rc, 0)
                self.assertEqual(stdout, b'')

    def test_daemon_calls_backend_in_order_and_exchanges_once(self):
        with tempfile.TemporaryDirectory(dir=ROOT / 'build') as folder:
            root = Path(folder)
            backend = root / 'backend.py'
            backend.write_text('''import json, os, pathlib, sys
r = pathlib.Path(os.environ['AGENT_TEST_RUNTIME'])
mode = sys.argv[1]
with (r/'events').open('a') as f: f.write(mode+'\\n')
if mode == 'endpoint': print('SERVER=127.0.0.1\\nPORT='+os.environ['AGENT_TEST_PORT'])
if mode == 'prepare':
    assert sys.argv[2:] == ['tcp://127.0.0.1:' + os.environ['AGENT_TEST_PORT']]
    (r/'report.json').write_text('{"IMEI":"TEST","serial_num":0}')
    print('OK')
if mode == 'handle':
    assert json.loads(pathlib.Path(sys.argv[2]).read_text())['status'] == 0
    print('NEXT=60')
''')
            with socket.socket() as listener:
                listener.bind(('127.0.0.1', 0))
                listener.listen()
                errors = []
                def serve():
                    try:
                        conn, _ = listener.accept()
                        with conn:
                            self.assertEqual(json.loads(conn.makefile('rb').readline())['serial_num'], 0)
                            conn.sendall(b'{"status":0,"nexttime":60}\n')
                    except Exception as e:
                        errors.append(e)
                thread = threading.Thread(target=serve, daemon=True)
                thread.start()
                env = {**os.environ, 'AGENT_TEST_RUNTIME': str(root),
                       'AGENT_TEST_PORT': str(listener.getsockname()[1])}
                result = subprocess.run([str(self.agent), '--once', '--runtime', str(root),
                                         '--backend', sys.executable, str(backend)],
                                        env=env, capture_output=True, timeout=10)
                thread.join(2)
                self.assertEqual(result.returncode, 0, result.stderr.decode())
                self.assertFalse(errors, errors)
                self.assertEqual((root / 'events').read_text().splitlines(), ['boot', 'endpoint', 'prepare', 'handle'])

    def test_periodic_tcp_reports_follow_nexttime_on_fresh_connections(self):
        with tempfile.TemporaryDirectory(dir=ROOT / 'build') as folder, socket.socket() as listener:
            root = Path(folder)
            backend = root / 'backend.py'
            backend.write_text('''import json, os, pathlib, sys
r = pathlib.Path(os.environ['AGENT_TEST_RUNTIME'])
mode = sys.argv[1]
if mode == 'endpoint': print('SERVER=127.0.0.1\\nPORT='+os.environ['AGENT_TEST_PORT'])
if mode == 'prepare':
    handled = r / 'handled'
    serial = int(handled.read_text()) if handled.exists() else 0
    (r/'report.json').write_text(json.dumps({'IMEI':'490154203237518', 'serial_num':serial}))
    print('OK')
if mode == 'handle':
    response = json.loads(pathlib.Path(sys.argv[2]).read_text())
    assert response['status'] == 0
    handled = r / 'handled'
    serial = int(handled.read_text()) if handled.exists() else 0
    handled.write_text(str(serial + 1))
    print('NEXT='+str(response['nexttime']))
''')
            listener.bind(('127.0.0.1', 0))
            listener.listen()
            listener.settimeout(5)
            errors = []

            def serve():
                try:
                    first_reply = None
                    for serial, nexttime in enumerate((1, 60)):
                        conn, _ = listener.accept()
                        with conn, conn.makefile('rb') as stream:
                            conn.settimeout(4)
                            report = json.loads(stream.readline())
                            self.assertEqual(report['serial_num'], serial)
                            if first_reply is not None:
                                self.assertGreaterEqual(time.monotonic() - first_reply, 0.8)
                            first_reply = time.monotonic()
                            conn.sendall((json.dumps({'status': 0, 'nexttime': nexttime}) + '\n').encode())
                            self.assertEqual(stream.read(1), b'')
                except Exception as exc:
                    errors.append(exc)

            thread = threading.Thread(target=serve, daemon=True)
            thread.start()
            env = {**os.environ, 'AGENT_TEST_RUNTIME': str(root),
                   'AGENT_TEST_PORT': str(listener.getsockname()[1])}
            process = subprocess.Popen([str(self.agent), '--runtime', str(root), '--backend',
                                        sys.executable, str(backend)], env=env)
            try:
                thread.join(7)
                self.assertFalse(thread.is_alive())
                self.assertFalse(errors, errors)
                self.wait_for(lambda: (root / 'handled').is_file() and (root / 'handled').read_text() == '2',
                              'two successful TCP reports')
            finally:
                process.terminate()
                process.wait(timeout=4)

    def test_http_and_https_exchange_through_backend_then_handle_fresh_response(self):
        for endpoint in (b'TRANSPORT=http\n', b'TRANSPORT=https\n'):
            with self.subTest(endpoint=endpoint), tempfile.TemporaryDirectory(dir=ROOT / 'build') as folder:
                result, events = self.run_backend_exchange(Path(folder), endpoint=endpoint)
                self.assertEqual(result.returncode, 0, result.stderr.decode())
                self.assertEqual(events, ['boot', 'endpoint', 'prepare', 'exchange', 'handle'])

    def test_backend_exchange_errors_cannot_handle_stale_or_invalid_response(self):
        for behavior in ('missing', 'failed', 'empty', 'oversized'):
            with self.subTest(behavior=behavior), tempfile.TemporaryDirectory(dir=ROOT / 'build') as folder:
                root = Path(folder)
                result, events = self.run_backend_exchange(root, exchange=behavior)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(events, ['boot', 'endpoint', 'prepare', 'exchange'])
                self.assertFalse((root / 'response.json').exists())

    def test_endpoint_rejects_invalid_or_mixed_transport(self):
        tcp = b'SERVER=127.0.0.1\nPORT=19527\n'
        https = b'TRANSPORT=https\n'
        for endpoint in (b'', b'TRANSPORT=ftp\n', https.rstrip(), https + tcp, tcp + https,
                         https + b'TRANSPORT=http\n', https + b'\0' + tcp, tcp + b'SERVER=127.0.0.1\n'):
            with self.subTest(endpoint=endpoint), tempfile.TemporaryDirectory(dir=ROOT / 'build') as folder:
                result, events = self.run_backend_exchange(Path(folder), endpoint=endpoint)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(events, ['boot', 'endpoint'])

    @unittest.skipUnless(sys.platform == 'linux', 'report trigger is Linux-only')
    def test_report_trigger_queued_before_start_coalesces_then_wakes_normal_wait(self):
        with tempfile.TemporaryDirectory(dir=ROOT / 'build') as folder:
            root = Path(folder) / 'new-runtime'
            self.assertEqual(self.report_trigger(root).returncode, 0)
            self.assertEqual(root.stat().st_mode & 0o777, 0o700)
            self.assertEqual((root / 'report.trigger').stat().st_mode & 0o777, 0o600)
            self.assertEqual(self.report_trigger(root).returncode, 0)
            with self.trigger_daemon(root):
                self.wait_for(lambda: 'handle:0' in self.trigger_events(root), 'initial report')
                self.assertFalse((root / 'report.trigger').exists())
                time.sleep(.2)
                self.assertEqual(self.trigger_events(root), ['boot', 'exchange:0', 'handle:0'])
                self.assertEqual(self.report_trigger(root).returncode, 0)
                self.wait_for(lambda: 'handle:1' in self.trigger_events(root), 'report trigger during normal sleep')
                self.assertEqual(self.trigger_events(root), ['boot', 'exchange:0', 'handle:0', 'exchange:1', 'handle:1'])

    @unittest.skipUnless(sys.platform == 'linux', 'report trigger is Linux-only')
    def test_report_trigger_wakes_backoff_through_normal_dispatch(self):
        with tempfile.TemporaryDirectory(dir=ROOT / 'build') as folder:
            root = Path(folder)
            with self.trigger_daemon(root, failed_attempts=3):
                self.wait_for(lambda: 'retry in 4 seconds' in (root / 'retry.log').read_text(), 'third failure')
                self.assertEqual(self.report_trigger(root).returncode, 0)
                self.wait_for(lambda: 'handle:0' in self.trigger_events(root), 'report trigger during backoff', timeout=2.5)
                self.assertEqual(self.trigger_events(root), ['boot'] + ['exchange:0'] * 4 + ['handle:0'])

    @unittest.skipUnless(sys.platform == 'linux', 'report trigger is Linux-only')
    def test_report_trigger_during_exchange_coalesces_without_interruption(self):
        with tempfile.TemporaryDirectory(dir=ROOT / 'build') as folder:
            root = Path(folder)
            with self.trigger_daemon(root, hold_first=True):
                self.wait_for(lambda: 'exchange:0' in self.trigger_events(root), 'blocked exchange')
                for _ in range(4):
                    self.assertEqual(self.report_trigger(root).returncode, 0)
                self.assertEqual(self.trigger_events(root), ['boot', 'exchange:0'])
                (root / 'release').touch()
                self.wait_for(lambda: 'handle:1' in self.trigger_events(root), 'one extra exchange')
                time.sleep(.2)
                self.assertEqual(self.trigger_events(root), ['boot', 'exchange:0', 'handle:0', 'exchange:1', 'handle:1'])
                self.assertFalse((root / 'report.trigger').exists())

    @unittest.skipUnless(sys.platform == 'linux', 'report trigger is Linux-only')
    def test_report_trigger_rejects_unsafe_runtime_and_marker(self):
        with tempfile.TemporaryDirectory(dir=ROOT / 'build') as folder:
            root = Path(folder) / 'private'
            root.mkdir(mode=0o700)
            link = Path(folder) / 'linked'
            link.symlink_to(root, target_is_directory=True)
            public = Path(folder) / 'public'
            public.mkdir(mode=0o755)
            for path in (link, str(link) + '/', link / 'child', public):
                with self.subTest(path=path):
                    self.assertNotEqual(self.report_trigger(path).returncode, 0)
            self.assertEqual(public.stat().st_mode & 0o777, 0o755)
            self.assertFalse((root / 'child').exists())
            target = root / 'unrelated'
            target.write_text('preserve this')
            marker = root / 'report.trigger'
            marker.symlink_to(target)
            self.assertNotEqual(self.report_trigger(root).returncode, 0)
            self.assertTrue(marker.is_symlink())
            self.assertEqual(target.read_text(), 'preserve this')
            with self.trigger_daemon(public):
                self.wait_for(lambda: 'handle:0' in self.trigger_events(public), 'existing owned runtime')
                self.assertEqual(public.stat().st_mode & 0o777, 0o700)

    def test_endpoint_change_reconnects_without_waiting_nexttime(self):
        with tempfile.TemporaryDirectory(dir=ROOT / 'build') as folder:
            root = Path(folder)
            backend = root / 'backend.py'
            backend.write_text('''import json, os, pathlib, sys
r = pathlib.Path(os.environ['AGENT_TEST_RUNTIME'])
mode = sys.argv[1]
state = json.loads((r/'state').read_text())
if mode == 'endpoint': print('SERVER=127.0.0.1\\nPORT='+str(state['port']))
if mode == 'prepare':
    (r/'report.json').write_text(json.dumps({'IMEI':'TEST','serial_num':state['serial']}))
    print('OK')
if mode == 'handle':
    response = json.loads(pathlib.Path(sys.argv[2]).read_text())
    if 'command' in response:
        state['port'] = response['command']['port']
        print('RECONNECT=1')
    state['serial'] += 1
    (r/'state').write_text(json.dumps(state))
    print('NEXT=86400')
''')
            with socket.socket() as first, socket.socket() as second:
                for listener in (first, second):
                    listener.bind(('127.0.0.1', 0))
                    listener.listen()
                    listener.settimeout(5)
                ports = [s.getsockname()[1] for s in (first, second)]
                (root / 'state').write_text(json.dumps({'port': ports[0], 'serial': 0}))
                requests, errors = [], []

                def serve(listener, reply):
                    try:
                        conn, _ = listener.accept()
                        with conn:
                            conn.settimeout(3)
                            requests.append(json.loads(conn.makefile('rb').readline()))
                            conn.sendall(json.dumps(reply).encode() + b'\n')
                    except Exception as e:
                        errors.append(e)

                threads = [threading.Thread(target=serve, args=(first, {'status': 0, 'nexttime': 86400,
                            'command': {'port': ports[1]}}), daemon=True),
                           threading.Thread(target=serve, args=(second, {'status': 0, 'nexttime': 86400}), daemon=True)]
                for thread in threads:
                    thread.start()
                process = subprocess.Popen([str(self.agent), '--runtime', str(root), '--backend',
                                             sys.executable, str(backend)],
                                            env={**os.environ, 'AGENT_TEST_RUNTIME': str(root)},
                                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                try:
                    deadline = time.monotonic() + 6
                    while time.monotonic() < deadline:
                        if json.loads((root / 'state').read_text())['serial'] == 2:
                            break
                        time.sleep(.02)
                    self.assertEqual(json.loads((root / 'state').read_text())['serial'], 2)
                    self.assertEqual([r['serial_num'] for r in requests], [0, 1])
                    self.assertFalse(errors, errors)
                finally:
                    process.terminate()
                    process.communicate(timeout=4)
                    for thread in threads:
                        thread.join(1)


if __name__ == '__main__':
    unittest.main()

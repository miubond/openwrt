"""Compile and exercise the real C transport/daemon against local TCP servers."""
from __future__ import annotations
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
                        ('main.c', 'tcp_client.c', 'persist.c'))), *libraries], check=True)
        subprocess.run([*common, '-o', str(cls.probe), str(ROOT / 'tests/agent/tcp_probe.c'),
                        str(ROOT / 'agent/tcp_client.c'), *libraries], check=True)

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

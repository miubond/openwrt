"""Test the trust and file selection gates of the RAM compatibility deployment."""

import importlib.util
import io
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch

from packer.mp716_fwpack import pack_file, public_from_seed
from tests.support.images import new_seed, unified_candidate

PROJECT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("bin_compat", PROJECT / "scripts/mp716-bin-compat.py")
COMPAT = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(COMPAT)


def usable_shell():
    shell = shutil.which("sh")
    if shell is None and os.name == "nt" and (git := shutil.which("git")):
        candidate = Path(git).resolve().parent.parent / "bin" / "bash.exe"
        if candidate.is_file():
            shell = str(candidate)
    if shell and subprocess.run([shell, "-c", ":"], capture_output=True, timeout=10).returncode == 0:
        return shell
    return None


def shell_path(path):
    value = path.as_posix()
    if os.name == "nt":
        return f"/{value[0].lower()}{value[2:]}"
    return value


POSIX_SH = usable_shell()


class BinCompatTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.unsigned = self.root / "factory.bin"
        self.unsigned.write_bytes(unified_candidate())
        self.key = self.root / "release.pub"
        private = self.root / "test.priv"
        private.write_bytes(new_seed())
        self.key.write_bytes(public_from_seed(private.read_bytes()))
        self.signed = self.root / "MP716-1.0.20.bin"
        manifest = pack_file(
            self.unsigned, private, self.signed, hardware_revision="mp716-mt7628an-64m-8m", firmware_version="1.0.20",
            base_firmware="014", web_ui="0.2.8", upgrade_engine="1.0.0", build_time="2026-12-01T11:00:00Z",
            allow_downgrade=False, expected_public_key=self.key.read_bytes(), unified=True,
        )
        self.assertTrue(manifest["ok"], manifest)
        self.work = self.root / "work"
        self.work.mkdir()

    def test_unsigned_candidate_cannot_reach_the_extractor(self):
        with patch.object(COMPAT.subprocess, "check_output") as extract:
            with self.assertRaisesRegex(ValueError, "Expected a signed MP716"):
                COMPAT.read_runtime(self.unsigned, self.key, "rdsquashfs", self.work)
            extract.assert_not_called()

    def test_valid_signature_does_not_allow_a_different_embedded_key(self):
        with patch.object(COMPAT.subprocess, "check_output", return_value=bytes(32)) as extract:
            with self.assertRaisesRegex(ValueError, "different upgrade key"):
                COMPAT.read_runtime(self.signed, self.key, "rdsquashfs", self.work)
            self.assertEqual(extract.call_args.args[0][2], "/etc/mp716-upgrade/upgrade.pub")

    def test_signed_image_extracts_only_compatibility_runtime_and_web(self):
        asset = "www/mp716/assets/test-12345678.js"
        index = b'<script src="/mp716/assets/test-12345678.js"></script>'
        files = {
            "etc/mp716-upgrade/upgrade.pub": self.key.read_bytes(),
            "etc/mp716-build.version": b"1.0.20\n",
            COMPAT.FILES[0]: b"\x7fELF\x01\x01\x01" + bytes(11) + b'\x08\x00"unified_bin"',
            COMPAT.FILES[1]: b"#!/bin/sh\n",
            COMPAT.FILES[2]: b"apply_in_place",
            COMPAT.FILES[3]: b"'use strict'",
            "www/mp716/index.html": index,
            "www/index.html": index,
            asset: b"const native = '/cgi-bin/mp716';",
            **{name: b"ABI fixture" for name in COMPAT.ABI_FILES},
        }

        def extract(command, **kwargs):
            if command[1] == "-d":
                return f"file etc/shadow 0600 0 0\nfile www/mp716/index.html 0644 0 0\nfile {asset} 0644 0 0\n"
            return files[command[2].lstrip("/")]

        with patch.object(COMPAT.subprocess, "check_output", side_effect=extract):
            archive, checks, sha256, count = COMPAT.read_runtime(self.signed, self.key, "rdsquashfs", self.work)
        with tarfile.open(fileobj=io.BytesIO(archive), mode="r:") as tar:
            self.assertEqual(set(tar.getnames()), {*COMPAT.FILES, "www/mp716/index.html", asset})
        self.assertEqual(count, 6)
        self.assertEqual(sha256, COMPAT.digest(self.signed.read_bytes()))
        self.assertEqual(checks["etc/mp716-upgrade/upgrade.pub"], COMPAT.digest(self.key.read_bytes()))


@unittest.skipUnless(POSIX_SH, "POSIX sh required for the simulated router")
class BinCompatRemoveTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        root = shell_path(self.root)
        self.work = self.root / "tmp/mp716-bin-compat"
        self.job_id = "0123456789abcdef"
        self.target = f"{root}/www/index.html"
        self.trace = self.root / "unmount.log"
        self.mountinfo = self.root / "proc/self/mountinfo"
        self.write("tmp/sysinfo/board_name", "yunxm,mp716\n")
        self.write("rom/etc/mp716-build.version", f"{COMPAT.BASELINE}\n")
        self.write("etc/mp716-build.version", f"{COMPAT.BASELINE}\n")
        self.write("tmp/mp716-bin-compat/.owned", "")
        self.write("tmp/mp716-upgrade/active-job.json", json.dumps({"job_id": self.job_id}))
        self.write(
            "proc/self/mountinfo",
            f"1 0 0:1 / {root}/tmp rw - tmpfs tmpfs rw\n"
            f"2 1 0:1 /mp716-bin-compat/runtime/www/mp716/index.html {self.target} rw - tmpfs tmpfs rw\n",
        )
        jsonfilter = self.write("jsonfilter.py", """\
import json
import sys

args = iter(sys.argv[1:])
data = None
try:
    for flag, arg in zip(args, args):
        if flag == '-i':
            with open(arg) as source:
                data = json.load(source)
            continue
        if data is None:
            data = json.load(sys.stdin)
        value = data[arg.removeprefix('@.')]
        if flag == '-t':
            print({str: 'string', bool: 'boolean', int: 'int', list: 'array',
                   type(None): 'null', dict: 'object'}[type(value)])
        elif flag == '-e':
            print(value if isinstance(value, str) else json.dumps(value))
        else:
            sys.exit(2)
except (OSError, ValueError, KeyError, TypeError):
    sys.exit(1)
""")
        python = shlex.quote(shell_path(Path(sys.executable)))
        script = (PROJECT / "scripts/mp716-bin-compat.sh").read_text(encoding="ascii")
        # Rewrite absolute system paths before executing, including all mount targets.
        script = re.sub(r"(?<![\w./-])/(?:etc|proc|rom|tmp|usr|www)(?=[/\s\"'}]|$)",
                        lambda match: root + match.group(), script)
        trace = shlex.quote(shell_path(self.trace))
        mountinfo = shlex.quote(shell_path(self.mountinfo))
        tools = (
            "id() { printf '0\\n'; }\n"
            "flock() { return 0; }\n"
            f"jsonfilter() {{ {python} {shlex.quote(shell_path(jsonfilter))} \"$@\"; }}\n"
            f"umount() {{ printf '%s\\n' \"$1\" >> {trace}; "
            f"awk -v target=\"$1\" '$5 != target' {mountinfo} > {mountinfo}.new && mv {mountinfo}.new {mountinfo}; }}\n"
            "mount() { printf 'Unexpected attempt to create a mount\\n' >&2; return 1; }\n"
        )
        self.script = self.write("compat.sh", tools + script)

    def write(self, path, content):
        destination = self.root / path
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_text(content, encoding="utf-8")
        return destination

    def remove(self, phase="applying", report=None):
        self.write(f"tmp/mp716-upgrade/jobs/{self.job_id}.json", json.dumps({"phase": phase}))
        if report is not None:
            self.write("tmp/mp716-upgrade/apply-result.json", json.dumps(report))
        return subprocess.run([POSIX_SH, shell_path(self.script), "remove", COMPAT.BASELINE],
                              capture_output=True, text=True, timeout=10)

    def test_remove_accepts_terminal_apply_failure(self):
        result = self.remove(report={"error": "sysupgrade_test", "flash_write": False})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.trace.read_text(encoding="utf-8"), f"{self.target}\n")
        self.assertFalse(self.work.exists())
        self.assertEqual((self.root / "etc/mp716-build.version").read_text(encoding="utf-8"),
                         f"{COMPAT.BASELINE}\n")

    def test_remove_rejects_nonterminal_or_malformed_apply_result(self):
        for report in (None, {}, {"error": "  "}, {"error": 9}, {"error": ["sysupgrade_test"]}):
            with self.subTest(report=report):
                result = self.remove(phase="submitted", report=report)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertTrue(self.work.is_dir())
                self.assertFalse(self.trace.exists())

    def test_remove_refuses_when_the_staged_file_exists(self):
        self.write("tmp/mp716-firmware-upload-apply.mp716upd", "staged firmware")
        result = self.remove(report={"error": "sysupgrade_test", "flash_write": False})
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertTrue(self.work.is_dir())
        self.assertFalse(self.trace.exists())

    def test_remove_refuses_when_apply_worker_still_has_a_stage_directory(self):
        (self.root / "tmp/mp716-sysupgrade.fixture").mkdir()
        result = self.remove(report={"error": "sysupgrade_test", "flash_write": False})
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn("worker has staged an upgrade", result.stderr)
        self.assertTrue(self.work.is_dir())
        self.assertFalse(self.trace.exists())

    def test_remove_unmounts_known_files_and_retains_unverified_mount(self):
        unknown = shell_path(self.root / "www/mp716")
        self.write("tmp/mp716-bin-compat/.unverified-mount", unknown + "\n")
        with self.mountinfo.open("a", encoding="utf-8") as mounts:
            mounts.write(f"3 1 0:1 /unverified {unknown} rw - tmpfs tmpfs rw\n")
        result = self.remove(report={"error": "sysupgrade_test", "flash_write": False})
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.trace.read_text(encoding="utf-8"), f"{self.target}\n")
        self.assertIn(unknown, self.mountinfo.read_text(encoding="utf-8"))
        self.assertTrue(self.work.is_dir())

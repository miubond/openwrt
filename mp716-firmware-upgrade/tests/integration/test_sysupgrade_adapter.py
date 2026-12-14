from __future__ import annotations

import hashlib
import io
import json
import os
import shutil
import stat
import subprocess
import tarfile
import unittest
from pathlib import Path
from unittest.mock import patch

from packer.image_format import split_sysupgrade_metadata
from packer.mp716_fwpack import pack_file
from packer.sign_factory_recovery import factory_recovery_payload
from tests.support.images import signed_image, uimage_payload, unified_candidate, write_meminfo, write_profile

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "integration" / "openwrt-package" / "files" / "usr" / "sbin" / "mp716-sysupgrade"
ALLOWLIST = ROOT / "integration" / "ram-web" / "mp716-config.allow"
PREINIT = ALLOWLIST.with_name("79_mp716_upgrade_config")
EXE = ROOT / "build" / "host" / ("mp716-upgraded.exe" if os.name == "nt" else "mp716-upgraded")


def bash() -> str | None:
    found = shutil.which("bash") or shutil.which("sh")
    if found:
        return found
    git = shutil.which("git")
    if git:
        candidate = Path(git).resolve().parent.parent / "bin" / "bash.exe"
        if candidate.is_file():
            return str(candidate)
    return None


def posix(path: Path) -> str:
    text = path.resolve().as_posix()
    if len(text) >= 2 and text[1] == ":":
        return f"/{text[0].lower()}{text[2:]}"
    return text


class SysupgradeAdapterTests(unittest.TestCase):
    def setUp(self) -> None:
        self.shell = bash()
        if self.shell is None:
            self.skipTest("bash is required to run the adapter")
        self.root = ROOT / "build" / "sysupgrade-adapter"
        if self.root.exists():
            shutil.rmtree(self.root)
        bindir = self.root / "bin"
        bindir.mkdir(parents=True)
        self.trace = self.root / "trace"
        self.script = self.root / SCRIPT.name
        self.allowlist = self.root / "config.allow"
        self.allowlist.write_bytes(ALLOWLIST.read_bytes().replace(b"\r\n", b"\n"))
        source = SCRIPT.read_text(encoding="utf-8").replace(
            "CONFIG_ALLOWLIST=/lib/upgrade/mp716-config.allow",
            f'CONFIG_ALLOWLIST="{posix(self.allowlist)}"',
        )
        self.recovery_switch = self.root / "allow-factory-recovery"
        source = source.replace("FACTORY_RECOVERY_ALLOW=/etc/mp716/allow-factory-recovery",
                                f'FACTORY_RECOVERY_ALLOW="{posix(self.recovery_switch)}"')
        self.staged_upload = self.root / "mp716-firmware-upload-apply.mp716upd"
        source = source.replace(
            "APPLY_STAGING_PATH=/tmp/mp716-firmware-upload-apply.mp716upd",
            f'APPLY_STAGING_PATH="{posix(self.staged_upload)}"',
        )
        self.script.write_bytes(source.encode("utf-8"))
        for name, body in {
            "mtd": (
                'printf "mtd %s\\n" "$*" >> "$MP716_TRACE"\n'
                '[ "${MP716_MTD_FAIL:-0}" = 0 ] || exit 98\n'
                'exit 0\n'
            ),
            "readlink": (
                'if [ "$*" = /proc/1/exe ]; then printf "/sbin/procd\\n"; exit 0; fi\n'
                'exec /usr/bin/readlink "$@"\n'
            ),
            "ubus": (
                'test "$*" = "-t 2 call system board" || exit 98\n'
                'test "${MP716_HANDOFF_DISCONNECTED:-0}" = 0\n'
            ),
            "jsonfilter": (
                'test "$*" = "-e @.image_type" || exit 98\n'
                "sed -n 's/.*\"image_type\":[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p'\n"
            ),
            "sysupgrade": (
                'printf "sysupgrade %s\\n" "$*" >> "$MP716_TRACE"\n'
                'test_only=0\n[ "$1" != -T ] || { test_only=1; shift; }\n'
                'if [ "$1" = -f ]; then cp "$2" "$MP716_TEST_ROOT/submitted.tgz"; shift 2; fi\n'
                '[ "$1" != -n ] || shift\n'
                'cmp -s "$1" "$MP716_TEST_ROOT/expected.bin" || exit 97\n'
                '[ "$test_only" = 0 ] || exit "${MP716_PREFLIGHT_CODE:-0}"\n'
                'exit 99\n'
            ),
            "mp716-upgraded": (
                'root=$MP716_TEST_ROOT\nexe=$MP716_TEST_EXE\nimage=$3\n'
                'if command -v cygpath >/dev/null 2>&1; then\n'
                '  root=$(cygpath -m "$root"); image=$(cygpath -m "$image")\n'
                'fi\n'
                'downgrade=\n'
                'if [ "$#" -eq 8 ] && [ "$8" = --allow-downgrade ]; then\n'
                '  downgrade=$8; set -- "$1" "$2" "$3" "$4" "$5" "$6" "$7"\n'
                'fi\n'
                'case "$#" in\n'
                '  7) out=$5; pending=$7\n'
                '     if command -v cygpath >/dev/null 2>&1; then out=$(cygpath -m "$out"); pending=$(cygpath -m "$pending"); fi\n'
                '     set -- --extract "$out" --pending-state "$pending" ;;\n'
                '  5) pending=$5\n'
                '     if command -v cygpath >/dev/null 2>&1; then pending=$(cygpath -m "$pending"); fi\n'
                '     set -- --pending-state "$pending" ;;\n'
                '  3) set -- ;;\n'
                '  *) exit 91 ;;\n'
                'esac\n'
                'exec "$exe" check --root "$root" --image "$image" "$@" $downgrade\n'
            ),
        }.items():
            path = bindir / name
            path.write_bytes(("#!/bin/sh\n" + body).encode("utf-8"))
            path.chmod(path.stat().st_mode | stat.S_IEXEC)
        stock_verify_src = ROOT / "integration" / "openwrt-package" / "files" / "usr" / "sbin" / "mp716-stock-014-verify"
        if stock_verify_src.is_file():
            stock_bin = bindir / "mp716-stock-014-verify"
            stock_bin.write_bytes(stock_verify_src.read_bytes().replace(b"\r\n", b"\n"))
            stock_bin.chmod(stock_bin.stat().st_mode | stat.S_IEXEC)
        self.custom = self.root / "demo.mp716upd"
        payload = uimage_payload() + b"test-metadata-placeholder"
        blob, self.seed, self.public = signed_image(payload)
        self.custom.write_bytes(blob)
        (self.root / "expected.bin").write_bytes(payload)
        (self.root / "upgrade.pub").write_bytes(self.public)
        write_profile(self.root / "device.profile")
        write_meminfo(self.root / "meminfo", 40000)
        for name in (
            "etc/config/wireless", "etc/config/network", "etc/config/firewall",
            "etc/mp716-vpn/client.ovpn", "etc/shadow", "etc/sysupgrade.conf",
            "www/index.html", "www/mp716/index.html", "usr/share/mp716/httpd.uc",
        ):
            path = self.root / "old-root" / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("old fixture", encoding="ascii")
        self.vendor = self.root / "vendor.bin"
        self.vendor.write_bytes(b"\x27\x05\x19\x56" + b"\x00" * 8)
        self.unknown = self.root / "notes.txt"
        self.unknown.write_bytes(b"hello")
        self.gate = self.root / "flash-gate"
        self.gate.write_text("closed\n", encoding="utf-8")
        self.platform = self.root / "platform"
        self.platform.write_text("unconfirmed\n", encoding="utf-8")
        self.env = os.environ.copy()
        self.env["PATH"] = str(bindir) + os.pathsep + self.env.get("PATH", "")
        self.env["MP716_TRACE"] = posix(self.trace)
        self.env["MP716_GATE_FILE"] = posix(self.gate)
        self.env["MP716_PLATFORM_FILE"] = posix(self.platform)
        self.env["MP716_TEST_ROOT"] = posix(self.root)
        self.env["MP716_TEST_EXE"] = posix(EXE)

    def run_adapter(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [self.shell, posix(self.script), *args],
            capture_output=True,
            text=True,
            env=self.env,
            check=False,
        )

    def test_identify_keeps_vendor_and_custom_apart(self) -> None:
        custom = json.loads(self.run_adapter("identify", posix(self.custom)).stdout)
        vendor = json.loads(self.run_adapter("identify", posix(self.vendor)).stdout)
        unknown = json.loads(self.run_adapter("identify", posix(self.unknown)).stdout)
        self.assertEqual(custom["kind"], "custom")
        self.assertEqual(vendor["kind"], "vendor")
        self.assertEqual(unknown["kind"], "unknown")
        self.assertFalse(self.trace.exists())

    def test_closed_gate_does_not_call_sysupgrade_or_mtd(self) -> None:
        refused = self.run_adapter("apply", posix(self.custom))
        self.assertEqual(refused.returncode, 12, refused.stdout)
        self.assertIn("platform_unconfirmed", refused.stdout)
        self.assertFalse(self.trace.exists())
        vendor = self.run_adapter("verify", posix(self.vendor))
        self.assertNotEqual(vendor.returncode, 0)
        self.assertFalse(json.loads(vendor.stdout)["signature_checked"])
        forced = self.run_adapter("apply", posix(self.custom), "-F")
        self.assertEqual(forced.returncode, 24)
        self.assertFalse(self.trace.exists())

    def test_plan_can_keep_config_without_force_or_execution(self) -> None:
        default = json.loads(self.run_adapter("plan", posix(self.custom)).stdout)
        kept = json.loads(self.run_adapter("plan", posix(self.custom), "--keep-config").stdout)
        self.assertIn("sysupgrade -n ", default["command"])
        self.assertNotIn("-F", default["command"])
        self.assertNotIn(" -n ", " " + kept["command"])
        self.assertNotIn("-F", kept["command"])
        self.assertFalse(default["flash_write"])
        self.assertFalse(self.trace.exists())

    def test_open_gate_without_platform_confirmation_does_not_flash(self) -> None:
        self.gate.write_text("serial-recovery-verified\n", encoding="utf-8")
        proc = self.run_adapter("apply", posix(self.custom))
        self.assertEqual(proc.returncode, 12, proc.stdout)
        self.assertIn("platform_unconfirmed", proc.stdout)
        self.assertFalse(self.trace.exists())

    def test_open_gate_uses_sysupgrade_not_mtd(self) -> None:
        self.assertEqual(self.run_adapter("verify", posix(self.custom)).returncode, 0)
        self.platform.write_text("confirmed\n", encoding="utf-8")
        self.gate.write_text("serial-recovery-verified\n", encoding="utf-8")
        proc = self.run_adapter("apply", posix(self.custom))
        self.assertEqual(proc.returncode, 99, proc.stderr)
        trace = self.trace.read_text(encoding="utf-8")
        self.assertEqual(len(trace.splitlines()), 2)
        self.assertTrue(trace.splitlines()[0].startswith("sysupgrade -T -n "), trace)
        self.assertTrue(trace.splitlines()[1].startswith("sysupgrade -f "), trace)
        self.assertIn(" -n ", trace.splitlines()[1])
        self.assertNotIn("demo.mp716upd", trace)
        self.assertNotIn("-F", trace)
        self.check_archive_and_boot(keep=False)

    def test_factory_recovery_requires_switch_and_flashes_without_config_archive(self) -> None:
        self.platform.write_text("confirmed\n", encoding="utf-8")
        self.gate.write_text("serial-recovery-verified\n", encoding="utf-8")
        self.env["MP716_FACTORY_RECOVERY"] = "1"
        stock, _, _ = split_sysupgrade_metadata(unified_candidate())
        with patch("packer.sign_factory_recovery.REFERENCE_SHA256", hashlib.sha256(stock).hexdigest()):
            payload = factory_recovery_payload(stock)
        (self.root / "expected.bin").write_bytes(payload)
        blob, _, _ = signed_image(payload, seed=self.seed, image_type="factory-recovery",
                                  firmware_version="0.14.0", allow_downgrade=True)
        recovery = self.root / "recovery.mp716upd"
        recovery.write_bytes(blob)
        disabled = self.run_adapter("apply", posix(recovery))
        self.assertIn("factory_recovery_disabled", disabled.stdout)
        self.assertFalse(self.trace.exists())
        self.recovery_switch.touch()
        keep = self.run_adapter("apply", posix(recovery), "--keep-config")
        self.assertIn("factory_recovery_disabled", keep.stdout)
        self.assertFalse(self.trace.exists())
        ordinary = self.run_adapter("apply", posix(self.custom))
        self.assertIn("factory_recovery_type", ordinary.stdout)
        self.assertFalse(self.trace.exists())
        result = self.run_adapter("apply", posix(recovery))
        self.assertEqual(result.returncode, 99, result.stdout + result.stderr)
        checked, applied = self.trace.read_text(encoding="utf-8").splitlines()
        self.assertTrue(checked.startswith("sysupgrade -T -n "), checked)
        self.assertEqual(applied, checked.replace(" -T", "", 1))
        self.assertFalse((self.root / "submitted.tgz").exists())

    def test_production_flash_gate_allows_factory_recovery_without_switch(self) -> None:
        original = self.script.read_text(encoding="utf-8")
        self.script.write_bytes(original.replace(
            "POLICY_DIR=/etc/mp716-upgrade", f'POLICY_DIR="{posix(self.root)}"'
        ).encode("utf-8"))
        (self.root / "upgrade-policy").write_bytes(b"production\n")
        self.platform.write_bytes(b"confirmed\n")
        self.gate.write_bytes(b"operator-approved\n")
        (self.root / "recovery-policy").write_bytes(b"operator-waived\n")
        pub = self.root / "upgrade.pub"
        pin = self.root / "production-release.sha256"
        pin.write_bytes((hashlib.sha256(pub.read_bytes()).hexdigest() + "\n").encode())
        self.env["MP716_FACTORY_RECOVERY"] = "1"
        stock, _, _ = split_sysupgrade_metadata(unified_candidate())
        with patch("packer.sign_factory_recovery.REFERENCE_SHA256", hashlib.sha256(stock).hexdigest()):
            payload = factory_recovery_payload(stock)
        (self.root / "expected.bin").write_bytes(payload)
        blob, _, _ = signed_image(payload, seed=self.seed, image_type="factory-recovery",
                                  firmware_version="0.14.0", allow_downgrade=True)
        recovery = self.root / "recovery-production.mp716upd"
        recovery.write_bytes(blob)
        self.assertFalse(self.recovery_switch.exists())
        disabled = self.run_adapter("apply", posix(recovery), "--keep-config")
        self.assertIn("factory_recovery_disabled", disabled.stdout)
        result = self.run_adapter("apply", posix(recovery))
        self.assertEqual(result.returncode, 99, result.stdout + result.stderr)
        self.assertTrue(self.trace.exists())

    def test_factory_recovery_measured_stock_bin_uses_mtd(self) -> None:
        self.platform.write_text("confirmed\n", encoding="utf-8")
        self.gate.write_text("serial-recovery-verified\n", encoding="utf-8")
        self.recovery_switch.touch()
        self.env["MP716_FACTORY_RECOVERY"] = "1"
        stock, _, _ = split_sysupgrade_metadata(unified_candidate())
        stock_path = self.root / "stock014.bin"
        stock_path.write_bytes(stock)
        self.env["MP716_STOCK014_SHA256"] = hashlib.sha256(stock).hexdigest()
        result = self.run_adapter("apply", posix(stock_path))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        trace = self.trace.read_text(encoding="utf-8")
        self.assertIn("mtd -r write", trace)
        self.assertNotIn("sysupgrade -T", trace)
        self.assertFalse((self.root / "submitted.tgz").exists())

    def test_factory_recovery_stock_bin_web_upload_metadata_uses_mtd_without_pending(self) -> None:
        self.platform.write_text("confirmed\n", encoding="utf-8")
        self.gate.write_text("serial-recovery-verified\n", encoding="utf-8")
        self.recovery_switch.touch()
        self.env["MP716_FACTORY_RECOVERY"] = "1"
        stock, _, _ = split_sysupgrade_metadata(unified_candidate())
        self.env["MP716_STOCK014_SHA256"] = hashlib.sha256(stock).hexdigest()
        stock_path = self.root / "stock014.bin"
        stock_path.write_bytes(stock)
        shutil.copyfile(stock_path, self.staged_upload)
        self.env["MP716_APPLY_CHILD"] = "1"
        self.env["MP716_UPLOAD_COMPLETED_AT"] = "1796284800"
        self.env["MP716_UPLOAD_JOB_ID"] = "0123456789abcdef"
        result = self.run_adapter("apply", posix(self.staged_upload))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        trace = self.trace.read_text(encoding="utf-8")
        self.assertIn("mtd -r write", trace)
        self.assertNotIn("sysupgrade -T", trace)

    def test_keep_config_carries_the_pending_record_with_existing_settings(self) -> None:
        self.platform.write_text("confirmed\n", encoding="utf-8")
        self.gate.write_text("serial-recovery-verified\n", encoding="utf-8")
        proc = self.run_adapter("apply", posix(self.custom), "--keep-config")
        self.assertEqual(proc.returncode, 99, proc.stderr)
        self.check_archive_and_boot(keep=True)

    def test_web_upload_time_survives_upgrade_archive_filter(self) -> None:
        self.platform.write_text("confirmed\n", encoding="utf-8")
        self.gate.write_text("serial-recovery-verified\n", encoding="utf-8")
        job = "0123456789abcdef"
        self.env["MP716_APPLY_CHILD"] = "1"
        self.env["MP716_UPLOAD_COMPLETED_AT"] = "1796284800"
        self.env["MP716_UPLOAD_JOB_ID"] = job
        archive = self.root / "submitted.tgz"
        hook = PREINIT.read_text(encoding="utf-8").replace("/lib/upgrade/mp716-config.allow", posix(self.allowlist))
        for keep in (False, True):
            with self.subTest(keep=keep):
                shutil.copyfile(self.custom, self.staged_upload)
                options = ["--keep-config"] if keep else []
                proc = self.run_adapter("apply", posix(self.staged_upload), *options)
                self.assertEqual(proc.returncode, 99, proc.stderr)
                proc = subprocess.run(
                    [self.shell, "-c", "boot_hook_add() { :; }\n" + hook + '\nmp716_filter_backup "$1" z',
                     "filter", posix(archive)], capture_output=True, text=True, check=False,
                )
                self.assertEqual(proc.returncode, 0, proc.stderr)
                with tarfile.open(archive) as backup:
                    pending = backup.extractfile("etc/mp716-upgrade/sysupgrade.pending").read().decode("ascii")
                    stamp = backup.extractfile("etc/mp716-upgrade/sysupgrade.upload").read().decode("ascii")
                    self.assertEqual("etc/config/wireless" in backup.getnames(), keep)
                self.assertIn(f"job_id={job}\nuploaded_at=1796284800\n", stamp)
                for key in ("expected_custom_firmware=", "payload_sha256="):
                    self.assertIn(next(line for line in pending.splitlines() if line.startswith(key)), stamp)

    def test_detached_upload_rejects_unmanaged_path_and_reports_failure(self) -> None:
        self.env["MP716_APPLY_CHILD"] = "1"
        self.env["MP716_UPLOAD_COMPLETED_AT"] = "1796284800"
        self.env["MP716_UPLOAD_JOB_ID"] = "0123456789abcdef"
        proc = self.run_adapter("apply", posix(self.custom), "--keep-config")
        self.assertEqual(proc.returncode, 1)
        report = json.loads((self.root / "apply-result.json").read_text(encoding="utf-8"))
        self.assertEqual(report["error"], "apply_arguments")
        self.assertFalse(report["flash_write"])
        self.assertFalse(self.trace.exists())

    def test_production_waiver_requires_same_pinned_key_in_native_adapter(self) -> None:
        original = self.script.read_text(encoding="utf-8")
        self.script.write_bytes(original.replace(
            "POLICY_DIR=/etc/mp716-upgrade", f'POLICY_DIR="{posix(self.root)}"'
        ).encode("utf-8"))
        (self.root / "upgrade-policy").write_bytes(b"production\n")
        self.platform.write_bytes(b"confirmed\n")
        self.gate.write_bytes(b"operator-approved\n")
        pub = self.root / "upgrade.pub"
        pin = self.root / "production-release.sha256"
        pin.write_bytes((hashlib.sha256(pub.read_bytes()).hexdigest() + "\n").encode())
        self.assertEqual(self.run_adapter("apply", posix(self.custom), "--keep-config").returncode, 24)
        (self.root / "recovery-policy").write_bytes(b"operator-waived\n")
        original_pub = pub.read_bytes()
        pub.write_bytes(b"\0" * 32)
        self.assertEqual(self.run_adapter("apply", posix(self.custom), "--keep-config").returncode, 24)
        self.assertFalse(self.trace.exists())
        pub.write_bytes(original_pub)
        result = self.run_adapter("apply", posix(self.custom), "--keep-config")
        self.assertEqual(result.returncode, 99, result.stderr)
        self.check_archive_and_boot(keep=True)

    def check_archive_and_boot(self, *, keep: bool) -> None:
        self.assertFalse((self.root / "sysupgrade.pending").exists())
        with tarfile.open(self.root / "submitted.tgz") as archive:
            names = {name.removeprefix("./") for name in archive.getnames()}
            for name in ("etc/config/wireless", "etc/config/network", "etc/config/firewall",
                         "etc/mp716-vpn/client.ovpn", "etc/shadow"):
                self.assertEqual(name in names, keep, name)
            self.assertTrue(names.isdisjoint({
                "etc/sysupgrade.conf", "www/index.html", "www/mp716/index.html", "usr/share/mp716/httpd.uc",
            }))
            if not keep:
                self.assertEqual(names, {"etc/mp716-upgrade/sysupgrade.pending"})
            pending = archive.extractfile("./etc/mp716-upgrade/sysupgrade.pending")
            self.assertIsNotNone(pending)
            record = pending.read()
        for installed, expected in (("0.9.0", "FAILED"), ("1.0.0", "SUCCESS")):
            with self.subTest(installed=installed):
                write_profile(self.root / "running.profile", installed_custom_firmware=installed)
                # Old writable configuration could falsely claim the target version.
                write_profile(self.root / "device.profile", installed_custom_firmware="1.0.0")
                (self.root / "sysupgrade.pending").write_bytes(record)
                proc = subprocess.run(
                    [str(EXE), "boot-verify", "--root", str(self.root)],
                    capture_output=True, text=True, check=False,
                )
                report = json.loads(proc.stdout)
                self.assertEqual(report["state"], expected, report)
                self.assertEqual(report["upgraded"], expected == "SUCCESS")
                self.assertFalse((self.root / "sysupgrade.pending").exists())

        write_profile(self.root / "device.profile", installed_custom_firmware="0.9.0")
        proc = self.run_adapter("verify", posix(self.custom))
        self.assertEqual(json.loads(proc.stdout)["error"], "downgrade")

    def test_invalid_signature_and_failed_openwrt_check_stop_apply(self) -> None:
        self.platform.write_text("confirmed\n", encoding="utf-8")
        self.gate.write_text("serial-recovery-verified\n", encoding="utf-8")
        bad = self.root / "bad.mp716upd"
        image = bytearray(self.custom.read_bytes())
        image[-1] ^= 1
        bad.write_bytes(image)
        proc = self.run_adapter("apply", posix(bad))
        self.assertEqual(json.loads(proc.stdout)["error"], "signature")
        self.assertFalse(self.trace.exists())
        self.env["MP716_PREFLIGHT_CODE"] = "96"
        proc = self.run_adapter("apply", posix(self.custom), "--keep-config")
        self.assertEqual(proc.returncode, 96, proc.stderr)
        trace = self.trace.read_text(encoding="utf-8").splitlines()
        self.assertEqual(len(trace), 1)
        self.assertTrue(trace[0].startswith("sysupgrade -T /"), trace)
        result = json.loads((self.root / "apply-result.json").read_text(encoding="utf-8"))
        self.assertEqual(result["error"], "sysupgrade_test")
        self.assertFalse(result["flash_write"])

    def test_unified_bin_is_verified_and_passed_in_place_to_sysupgrade(self) -> None:
        self.platform.write_text("confirmed\n", encoding="utf-8")
        self.gate.write_text("serial-recovery-verified\n", encoding="utf-8")
        candidate = self.root / "candidate.bin"
        candidate.write_bytes(unified_candidate())
        key = self.root / "test.priv"
        key.write_bytes(self.seed)
        unified = self.root / "signed.bin"
        packing = pack_file(
            candidate, key, unified, hardware_revision="mp716-r0-test", firmware_version="1.0.20",
            base_firmware="014", web_ui="0.2.8", upgrade_engine="1.0.0", build_time="2026-12-01T11:00:00Z",
            allow_downgrade=False, expected_public_key=self.public, unified=True,
        )
        self.assertTrue(packing["ok"], packing)
        verify = self.run_adapter("verify", posix(unified))
        report = json.loads(verify.stdout)
        self.assertEqual(verify.returncode, 0, report)
        self.assertTrue(report["unified_bin"])
        self.assertTrue(report["signature_checked"])
        self.assertFalse(report["flash_write"])

        rejected = self.run_adapter("apply", posix(candidate))
        self.assertNotEqual(rejected.returncode, 0)
        self.assertFalse(json.loads(rejected.stdout)["flash_write"])
        self.assertFalse(self.trace.exists())

        signed = unified.read_bytes()
        (self.root / "expected.bin").write_bytes(signed)
        proc = self.run_adapter("apply", posix(unified))
        self.assertEqual(proc.returncode, 99, proc.stderr)
        tested, submitted = self.trace.read_text(encoding="utf-8").splitlines()
        self.assertEqual(tested, f"sysupgrade -T -n {posix(unified)}")
        self.assertTrue(submitted.endswith(f" -n {posix(unified)}"), submitted)
        self.assertEqual(unified.read_bytes(), signed)
        with tarfile.open(self.root / "submitted.tgz", "r:gz") as archive:
            state = archive.extractfile("./etc/mp716-upgrade/sysupgrade.pending").read().decode("ascii")
        self.assertIn("expected_custom_firmware=1.0.20", state)
        self.assertIn(f"payload_sha256={report['payload_sha256']}", state)

    def test_legacy_pending_state_requires_extraction(self) -> None:
        pending = self.root / "unextracted.pending"
        proc = subprocess.run(
            [str(EXE), "check", "--root", str(self.root), "--image", str(self.custom), "--pending-state", str(pending)],
            capture_output=True, text=True, check=False,
        )
        self.assertEqual(json.loads(proc.stdout)["error"], "usage")
        self.assertFalse(pending.exists())

    def test_config_backup_failure_reports_terminal_state_without_flash(self) -> None:
        self.platform.write_text("confirmed\n", encoding="utf-8")
        self.gate.write_text("serial-recovery-verified\n", encoding="utf-8")
        self.allowlist.unlink()
        proc = self.run_adapter("apply", posix(self.custom), "--keep-config")
        self.assertEqual(proc.returncode, 1, proc.stderr)
        trace = self.trace.read_text(encoding="utf-8").splitlines()
        self.assertEqual(len(trace), 1)
        self.assertTrue(trace[0].startswith("sysupgrade -T "), trace)
        result = json.loads((self.root / "apply-result.json").read_text(encoding="utf-8"))
        self.assertEqual(result["error"], "prepare_config")

    def test_ubus_disconnect_keeps_image_and_config_for_stage2(self) -> None:
        self.platform.write_text("confirmed\n", encoding="utf-8")
        self.gate.write_text("serial-recovery-verified\n", encoding="utf-8")
        self.env["MP716_HANDOFF_DISCONNECTED"] = "1"
        proc = self.run_adapter("apply", posix(self.custom), "--keep-config")
        self.assertEqual(proc.returncode, 99, proc.stderr)
        self.assertIn("retaining staged firmware and configuration", proc.stderr)
        self.assertFalse((self.root / "apply-result.json").exists())
        _, submitted = self.trace.read_text(encoding="utf-8").splitlines()
        _, _, archive, payload = submitted.split()
        inspect = subprocess.run(
            [self.shell, "-c", 'test -s "$1" && test -s "$2"', "check", archive, payload],
            env=self.env, check=False,
        )
        try:
            self.assertEqual(inspect.returncode, 0, submitted)
        finally:
            subprocess.run([self.shell, "-c", 'rm -f "$1" "$2"; rm -rf -- "${1%/*}"', "clean", archive, payload],
                           env=self.env, check=True)

    def test_preinit_filters_legacy_backups_before_openwrt_restores_them(self) -> None:
        old = self.root / "old-root"
        pending = old / "etc/mp716-upgrade/sysupgrade.pending"
        pending.parent.mkdir(parents=True)
        pending.write_bytes(b"pending record")
        script = self.root / "preinit-filter.sh"
        hook = PREINIT.read_text(encoding="utf-8").replace("/lib/upgrade/mp716-config.allow", posix(self.allowlist))
        script.write_bytes(("boot_hook_add() { :; }\n" + hook + '\nmp716_filter_backup "$1" "$2"\n').encode())
        for mode, flag in (("w:gz", "z"), ("w", "")):
            archive = self.root / "old-backup.tar"
            with tarfile.open(archive, mode) as tar:
                for path in sorted(old.rglob("*")):
                    if path.is_file():
                        tar.add(path, arcname="./" + path.relative_to(old).as_posix())
            result = subprocess.run([self.shell, posix(script), posix(archive), flag],
                                    capture_output=True, text=True, check=False)
            self.assertEqual(result.returncode, 0, result.stderr)
            with tarfile.open(archive) as filtered:
                self.assertEqual(set(filtered.getnames()), {
                    "etc/config/firewall", "etc/config/network", "etc/config/wireless",
                    "etc/mp716-vpn/client.ovpn", "etc/shadow", "etc/mp716-upgrade/sysupgrade.pending",
                    "etc/mp716-upgrade/wireless-restored",
                })
                self.assertEqual(filtered.extractfile("etc/mp716-upgrade/sysupgrade.pending").read(), pending.read_bytes())

    def test_stock_migration_restore_accepts_only_complete_regular_data_pair(self) -> None:
        script = self.root / "stock-preinit-filter.sh"
        hook = PREINIT.read_text(encoding="utf-8").replace("/lib/upgrade/mp716-config.allow", posix(self.allowlist))
        script.write_bytes(("boot_hook_add() { :; }\n" + hook + '\nmp716_filter_backup "$1" z\n').encode())
        keys = ("etc/mp716-migration/migration.json", "etc/mp716-migration/root-password.hash")
        cases = {
            "mixed": (*keys, "etc/uci-defaults/99-mp716-stock-014", "etc/shadow", "etc/config/network"),
            "partial": keys[:1],
            "duplicate": (*keys, "./" + keys[0]),
            "symlink": keys,
        }
        for label, names in cases.items():
            with self.subTest(label=label):
                path = self.root / (label + ".tar.gz")
                with tarfile.open(path, "w:gz") as tar:
                    for name in names:
                        member = tarfile.TarInfo(name)
                        member.mode = 0o777
                        if label == "symlink" and name == keys[1]:
                            member.type, member.linkname = tarfile.SYMTYPE, "/etc/shadow"
                            tar.addfile(member)
                        else:
                            member.size = 1
                            tar.addfile(member, io.BytesIO(b"x"))
                result = subprocess.run([self.shell, posix(script), posix(path)], capture_output=True, check=False)
                self.assertEqual(result.returncode == 0, label == "mixed")
                if label == "mixed":
                    with tarfile.open(path) as filtered:
                        self.assertEqual(set(filtered.getnames()), set(keys))
                        self.assertTrue(all(m.isfile() and m.mode == 0o600 for m in filtered))

    def test_stock_web_backup_stages_only_allowed_private_data(self) -> None:
        script = self.root / "stock-web-preinit-filter.sh"
        hook = PREINIT.read_text(encoding="utf-8").replace("/lib/upgrade/mp716-config.allow", posix(self.allowlist))
        script.write_bytes(("boot_hook_add() { :; }\n" + hook + '\nmp716_filter_backup "$1" "$2"\n').encode())

        source = {
            "etc/config/network": b"network data",
            "etc/config/wireless": b"wireless data",
            "etc/config/dhcp": b"dhcp data",
            "etc/config/system": b"system data",
            "etc/config/upnpd": b"upnpd data",
            "etc/config/huayi_firewall": b"stock marker and policy",
            "etc/shadow": b"shadow data",
            "etc/config/huayi_qos": b"",
        }
        archive_members = source | {
            "etc/config/unsupported": b"unlisted data",
            "etc/uci-defaults/98-mp716-014-migration": b"untrusted code",
            "root/.ssh/authorized_keys": b"untrusted keys",
        }
        expected = {
            "etc/mp716-migration/stock-014/" + ("uci/" + name.rsplit("/", 1)[1] if name.startswith("etc/config/") else "shadow"): body
            for name, body in source.items()
        }
        for mode, flag in (("w", ""), ("w:gz", "z")):
            with self.subTest(mode=mode):
                path = self.root / "stock-original.tar"
                with tarfile.open(path, mode) as tar:
                    for i, (name, body) in enumerate(archive_members.items()):
                        member = tarfile.TarInfo(("./" if i % 2 else "") + name)
                        member.size = len(body)
                        member.mode = 0o777
                        tar.addfile(member, io.BytesIO(body))
                result = subprocess.run([self.shell, posix(script), posix(path), flag], capture_output=True, check=False)
                self.assertEqual(result.returncode, 0, result.stderr)
                with tarfile.open(path) as filtered:
                    self.assertEqual(set(filtered.getnames()), set(expected))
                    for member in filtered:
                        self.assertTrue(member.isfile())
                        self.assertEqual(member.mode, 0o600)
                        self.assertEqual(filtered.extractfile(member).read(), expected[member.name])

    def test_stock_web_backup_refuses_untrusted_or_oversized_inputs(self) -> None:
        script = self.root / "stock-web-reject-filter.sh"
        hook = PREINIT.read_text(encoding="utf-8").replace("/lib/upgrade/mp716-config.allow", posix(self.allowlist))
        script.write_bytes(("boot_hook_add() { :; }\n" + hook + '\nmp716_filter_backup "$1" z\n').encode())
        marker = "etc/config/huayi_firewall"
        required = ("etc/config/network", "etc/config/wireless", "etc/config/dhcp", "etc/config/system",
                    "etc/config/upnpd", marker, "etc/shadow")
        for case in ("symlink", "hardlink", "directory", "missing", "duplicate", "mixed", "oversized", "total"):
            with self.subTest(case=case):
                path = self.root / (case + "-stock.tar.gz")
                names = list(required)
                if case == "missing":
                    names.remove("etc/shadow")
                elif case == "duplicate":
                    names.append("./" + marker)
                elif case == "mixed":
                    names.extend(("etc/mp716-migration/migration.json", "etc/mp716-migration/root-password.hash"))
                with tarfile.open(path, "w:gz") as tar:
                    for index, name in enumerate(names):
                        member = tarfile.TarInfo(name)
                        if case in ("symlink", "hardlink", "directory") and name == marker:
                            member.type = {"symlink": tarfile.SYMTYPE, "hardlink": tarfile.LNKTYPE,
                                           "directory": tarfile.DIRTYPE}[case]
                            if case != "directory":
                                member.linkname = "etc/config/network"
                            tar.addfile(member)
                            continue
                        size = 1
                        if case == "oversized" and name == marker:
                            size = 65537
                        elif case == "total" and index < 5:
                            size = 65536
                        member.size = size
                        tar.addfile(member, io.BytesIO(b"x" * size))
                original = path.read_bytes()
                result = subprocess.run([self.shell, posix(script), posix(path)], capture_output=True, check=False)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(path.read_bytes(), original)

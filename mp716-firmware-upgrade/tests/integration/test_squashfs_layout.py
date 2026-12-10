import importlib.util
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch


PROJECT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location(
    "mp716_squashfs", PROJECT / "openwrt-overlay/scripts/mp716-squashfs.py"
)
layout = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(layout)


class SquashfsLayoutTests(unittest.TestCase):
    def test_choose_smaller_complete_image_and_preserve_mkfs_arguments(self):
        with tempfile.TemporaryDirectory() as temporary:
            work = Path(temporary)
            root = work / "root"
            root.mkdir()
            (root / "module.ko").write_bytes(b"\x7fELF\0")
            (root / "with space").write_text("packed with default priority")
            (root / "script").write_text("#!/bin/sh")
            dest = work / "root.squashfs"
            options = ["-comp", "xz", "-p", "/dev/console c 600 0 0 5 1"]
            for grouped, ordered, expected in [
                (b"ab", b"x", b"x"), (b"a", b"xy", b"a"), (b"ab", b"xy", b"ab"),
                (b"abc", b"xyz", b"old"), (b"abcd", b"wxyz", b"old")
            ]:
                def fake_mkfs(args, check):
                    self.assertTrue(check)
                    self.assertEqual(args[:2], ["mksquashfs4", root])
                    self.assertEqual(args[3:3 + len(options)], options)
                    extra = args[3 + len(options):]
                    if extra:
                        self.assertEqual(extra[0], "-sort")
                        self.assertEqual(extra[2:], ["-Xtry-contexts"])
                        entries = [line.split()[0] for line in extra[1].read_text().splitlines()]
                        self.assertEqual(set(entries), {"module.ko", "script"})
                    args[2].write_bytes({"original": b"old", "grouped": grouped, "ordered": ordered}[args[2].name])
                with self.subTest(grouped=grouped, ordered=ordered), patch.object(subprocess, "run", fake_mkfs):
                    layout.pack("mksquashfs4", root, dest, options)
                    self.assertEqual(dest.read_bytes(), expected)

    def test_order_groups_elf32_flags_then_larger_files_first(self):
        with tempfile.TemporaryDirectory() as temporary:
            work = Path(temporary)
            root = work / "root"
            root.mkdir()
            for name, flags, padding in [("a", 3, 100), ("b", 2, 10), ("c", 2, 50)]:
                header = bytearray(52)
                header[:5] = b"\x7fELF\x01"
                header[36:40] = flags.to_bytes(4, "little")
                (root / name).write_bytes(header + bytes(padding))
            layout.write_priorities(root, work / "groups", work / "order")
            self.assertEqual((work / "order").read_text().splitlines(), ["c 32000", "b 31999", "a 31998"])

    def test_failure_does_not_replace_previous_image(self):
        with tempfile.TemporaryDirectory() as temporary:
            work = Path(temporary)
            root = work / "root"
            root.mkdir()
            dest = work / "root.squashfs"
            dest.write_bytes(b"previous")
            for options, completed in [([], 1), (["-comp", "xz"], 2)]:
                results = [None] * completed + [subprocess.CalledProcessError(1, "mkfs")]
                with self.subTest(options=options), patch.object(subprocess, "run", side_effect=results):
                    with self.assertRaises(subprocess.CalledProcessError):
                        layout.pack("mksquashfs4", root, dest, options)
                    self.assertEqual(dest.read_bytes(), b"previous")

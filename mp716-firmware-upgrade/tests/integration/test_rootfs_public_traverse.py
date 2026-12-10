import os
import tempfile
import unittest
from pathlib import Path

from scripts.rootfs_public_traverse import (
    PUBLIC_TRAVERSE_DIRS,
    assert_extracted_tree,
    audit_mode_listing,
    other_may_traverse,
)


class RootfsPublicTraverseTests(unittest.TestCase):
    def test_other_may_traverse(self):
        self.assertTrue(other_may_traverse("drwxr-xr-x"))
        self.assertFalse(other_may_traverse("drwx------"))

    def test_listing_rejects_umask_077_layout(self):
        with tempfile.TemporaryDirectory() as temp:
            listing = Path(temp) / "modes.txt"
            listing.write_text(
                "drwx------ root/root 4096 squashfs-root\n"
                "drwx------ root/root 4096 squashfs-root/usr\n"
                "drwx------ root/root 4096 squashfs-root/www\n"
                "drwxr-xr-x root/root 4096 squashfs-root/bin\n"
                "drwxr-xr-x root/root 4096 squashfs-root/etc\n"
                "drwxr-xr-x root/root 4096 squashfs-root/etc/config\n"
                "drwxr-xr-x root/root 4096 squashfs-root/lib\n"
                "drwxr-xr-x root/root 4096 squashfs-root/sbin\n"
                "drwxr-xr-x root/root 4096 squashfs-root/var\n"
                "drwxr-xr-x root/root 4096 squashfs-root/www/cgi-bin\n"
                "drwxr-xr-x root/root 4096 squashfs-root/www/mp716\n",
                encoding="ascii",
            )
            with self.assertRaisesRegex(AssertionError, "other\\+execute"):
                audit_mode_listing(listing, prefix="squashfs-root/")

    def test_var_symlink_requires_traversable_tmp_in_image(self):
        directories = [
            f"drwxr-xr-x root/root 0 squashfs-root{('/' + path) if path else ''}\n"
            for path in PUBLIC_TRAVERSE_DIRS if path != "var"
        ]
        with tempfile.TemporaryDirectory() as temp:
            listing = Path(temp) / "modes.txt"
            var = "lrwxrwxrwx root/root 0 squashfs-root/var -> tmp\n"
            listing.write_text("".join(directories) + var + "drwxrwxrwt root/root 0 squashfs-root/tmp\n")
            audit_mode_listing(listing, prefix="squashfs-root/")

            for target in ("", "drwx-----T root/root 0 squashfs-root/tmp\n"):
                with self.subTest(target=target):
                    listing.write_text("".join(directories) + var + target)
                    with self.assertRaisesRegex(AssertionError, "var"):
                        audit_mode_listing(listing, prefix="squashfs-root/")

    @unittest.skipIf(os.name == "nt", "Windows does not honor Unix permission bits on directories")
    def test_extracted_tree_enforces_other_execute(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp) / "root"
            root.mkdir()
            root.chmod(0o755)
            for relative in (
                "bin",
                "etc/config",
                "lib",
                "sbin",
                "usr",
                "var",
                "www/cgi-bin",
                "www/mp716",
            ):
                path = root / relative
                path.mkdir(parents=True)
                path.chmod(0o755)
            (root / "etc").chmod(0o755)
            (root / "www").chmod(0o700)
            with self.assertRaisesRegex(AssertionError, "other\\+execute"):
                assert_extracted_tree(root)


if __name__ == "__main__":
    unittest.main()

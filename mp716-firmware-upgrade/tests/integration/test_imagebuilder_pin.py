"""Check that the Image Builder pin includes the compiled cloud agent."""

import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[2]
PIN = ROOT / "scripts" / "imagebuilder-pin.py"


class ImageBuilderPinTests(unittest.TestCase):
    def test_tracked_agent_source_changes_compiled_input_pin(self):
        spec = importlib.util.spec_from_file_location("imagebuilder_pin", PIN)
        pin = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(pin)

        with tempfile.TemporaryDirectory() as directory:
            project = Path(directory)
            git = ["git", "-C", str(project)]
            subprocess.run([*git, "init", "-q"], check=True)
            source = project / "agent" / "tcp_client.c"
            source.parent.mkdir()
            source.write_text("int agent_retry_limit = 2;\n", encoding="ascii")
            subprocess.run([*git, "add", "--", "agent/tcp_client.c"], check=True)

            with patch.object(pin, "PROJECT", project):
                before = pin.base_digest()
                source.with_name("mp716-cloud-agent").write_bytes(b"untracked build output")
                self.assertEqual(pin.base_digest(), before)
                source.write_text("int agent_retry_limit = 3;\n", encoding="ascii")
                self.assertNotEqual(pin.base_digest(), before)

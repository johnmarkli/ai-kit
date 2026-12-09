"""install.sh links run-agent and pi's run-agent-context extension, and uninstalls
only the extension link that belongs to this checkout."""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
INSTALL = ROOT / "scripts/install.sh"
EXTENSION = ROOT / "extensions/pi/run-agent-context.ts"


class InstallTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="install-tests-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.bin = self.root / "bin"
        self.agent = self.root / "agent"
        self.link = self.agent / "extensions/run-agent-context.ts"
        self.env = dict(os.environ, PI_CODING_AGENT_DIR=str(self.agent))

    def install(self, *args):
        r = subprocess.run(["bash", str(INSTALL), "--bin-dir", str(self.bin), *args],
                           env=self.env, text=True, capture_output=True, check=False)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_install_links_the_extension_and_only_an_explicit_request_removes_it(self):
        self.install()
        self.assertEqual(Path(os.readlink(self.link)), EXTENSION)
        self.install("--uninstall")
        self.assertFalse((self.bin / "run-agent").exists())
        self.assertTrue(self.link.is_symlink())
        self.install("--uninstall-pi-extension")
        self.assertFalse(self.link.is_symlink())

    def test_uninstalling_an_alias_keeps_the_extension(self):
        self.install()
        self.install("--name", "ra")
        for name in ("ra", "never-installed"):
            with self.subTest(name=name):
                self.install("--name", name, "--uninstall")
                self.assertTrue(self.link.is_symlink())
        self.assertTrue((self.bin / "run-agent").is_symlink())

    def test_uninstall_pi_extension_leaves_another_checkouts_link(self):
        self.install()
        self.link.unlink()
        self.link.symlink_to(self.root / "other-checkout/run-agent-context.ts")
        self.install("--uninstall-pi-extension")
        self.assertTrue(self.link.is_symlink())


if __name__ == "__main__":
    unittest.main()

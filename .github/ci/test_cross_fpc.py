"""Exercise cold input verification and cache relocation without a download."""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parent


class CrossCompiler(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name).resolve()
        self.prefix = self.root / "fpc-cross"
        self.path_file = self.root / "github-path"
        self.cfg = self.prefix / "lib/fpc/etc/fpc.cfg"
        self.cfg.parent.mkdir(parents=True)
        self.cfg.write_text("old checkout\n")
        self.tool("xcrun", "echo /selected/SDK")
        self.tool("fpc-cross/bin/fpc", 'test "$1" = -iV\necho 3.2.2')

    def tool(self, name, script):
        path = self.root / name
        path.parent.mkdir(exist_ok=True, parents=True)
        path.write_text("#!/bin/bash\nset -eu\n" + script + "\n")
        path.chmod(0o755)

    def invoke(self, name, version="3.2.2"):
        env = dict(os.environ, PATH=f"{self.root}:{os.environ['PATH']}",
                   FPC_VERSION=version, BINUTILS_VERSION="2.44",
                   GITHUB_PATH=str(self.path_file))
        return subprocess.run([SCRIPTS / name], cwd=self.root, env=env, timeout=10,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)

    def test_verified_before_unpack(self):
        self.tool("curl", 'printf corrupt > "${!#}"')
        self.tool("tar", "touch unpacked")
        result = self.invoke("fetch-cross-inputs.sh")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("source.tar.gz: FAILED", result.stdout)
        self.assertFalse((self.root / "unpacked").exists())

    def test_restored_paths(self):
        result = self.invoke("configure-cross-fpc.sh")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.path_file.read_text().splitlines(), [str(self.prefix / "bin")])
        config = self.cfg.read_text()
        self.assertIn(f"-Fu{self.prefix}/lib/fpc/$fpcversion/units/$fpctarget/*", config)
        self.assertIn("-Fl/selected/SDK/usr/lib", config)
        self.assertNotIn("old checkout", config)

    def test_incompatible_cache_stays_off_path(self):
        result = self.invoke("configure-cross-fpc.sh", "3.2.0")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Expected FPC 3.2.0", result.stdout)
        self.assertFalse(self.path_file.exists())

    def test_no_sdk(self):
        self.tool("xcrun", "exit 1")
        self.assertNotEqual(self.invoke("configure-cross-fpc.sh").returncode, 0)
        self.assertFalse(self.path_file.exists())


if __name__ == "__main__":
    unittest.main()

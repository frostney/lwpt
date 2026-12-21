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
        self.tool("fpc-cross/bin/instantfpc", "exit 0")
        self.tool("xcrun", "echo /selected/SDK")
        self.tool("fpc-cross/bin/fpc", 'test "$1" = -iV\necho 3.2.2')

    def tool(self, name, script):
        path = self.root / name
        path.parent.mkdir(exist_ok=True, parents=True)
        path.write_text("#!/bin/bash\nset -eu\n" + script + "\n")
        path.chmod(0o755)

    def invoke(self, name, version="3.2.2", args=()):
        env = dict(os.environ, PATH=f"{self.root}:{os.environ['PATH']}",
                   FPC_VERSION=version, BINUTILS_VERSION="2.44",
                   GITHUB_PATH=str(self.path_file))
        return subprocess.run([SCRIPTS / name, *args], cwd=self.root, env=env, timeout=10,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)

    def test_verified_before_unpack(self):
        self.tool("curl", 'printf corrupt > "${!#}"')
        self.tool("tar", "touch unpacked")
        result = self.invoke("fetch-cross-inputs.sh")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("source.tar.gz: FAILED", result.stdout)
        self.assertFalse((self.root / "unpacked").exists())

    def test_every_input_has_to_pass_download_and_checksum_before_use(self):
        inputs = ["source.tar.gz", "linux-arm64.diff", "binutils.tar.bz2",
                  "linux-x64.zip", "linux-arm64.zip"]
        consumed = self.root / "consumed"
        source = self.root / "fpc-source"
        self.tool("tar", 'echo "$2" >> consumed')
        self.tool("unzip", 'echo "$2" >> consumed')
        self.tool("patch", "cat >> consumed")
        self.tool("curl", """file=${!#}
printf '%s\\n' "$file" > "$file"
[[ "curl:$file" != "$(cat reject)" ]]""")
        self.tool("shasum", """read -r hash file
[[ $1 == -a && $2 == 256 && $3 == -c && $4 == - ]]
[[ ${#hash} == 64 && -f $file ]]
[[ "checksum:$file" != "$(cat reject)" ]]""")
        for stage in ("curl", "checksum"):
            for filename in inputs:
                with self.subTest(stage=stage, filename=filename):
                    (self.root / "reject").write_text(f"{stage}:{filename}")
                    consumed.write_text("")
                    if source.exists():
                        source.rmdir()
                    result = self.invoke("fetch-cross-inputs.sh")
                    self.assertNotEqual(result.returncode, 0, result.stdout)
                    self.assertNotIn(filename, consumed.read_text().splitlines())
        (self.root / "reject").write_text("none")
        consumed.write_text("")
        if source.exists():
            source.rmdir()
        result = self.invoke("fetch-cross-inputs.sh")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(consumed.read_text().splitlines(), inputs)

    def test_incomplete_restore_never_uses_a_matching_host_compiler(self):
        for name in ("fpc", "instantfpc"):
            self.tool(name, "touch host-tool\necho 3.2.2")
            cached = self.prefix / "bin" / name
            contents = cached.read_bytes()
            for missing in (False, True):
                with self.subTest(name=name, missing=missing):
                    if missing:
                        cached.unlink()
                    else:
                        cached.chmod(0o644)
                    try:
                        result = self.invoke("configure-cross-fpc.sh")
                        self.assertNotEqual(result.returncode, 0, result.stdout)
                        self.assertIn(f"missing executable {name}", result.stdout)
                        self.assertFalse(self.path_file.exists())
                        self.assertFalse((self.root / "host-tool").exists())
                    finally:
                        cached.write_bytes(contents)
                        cached.chmod(0o755)

    def test_ci_and_release_compile_through_one_script(self):
        workflows = SCRIPTS.parent / "workflows"
        invocation = '.github/ci/compile-target.sh "${{ matrix.cpu }}" "${{ matrix.os }}"'
        for name in ("ci.yml", "release.yml"):
            self.assertIn(invocation, (workflows / name).read_text())

        sdk = "/selected/SDK with spaces"
        self.tool("xcrun", f'echo "{sdk}"')
        for package in ("fcl-base", "fcl-passrc", "fcl-net", "openssl"):
            (self.prefix / "share/fpcsrc/packages" / package / "src").mkdir(parents=True)
        for cpu, system, compiler in [
            ("aarch64", "darwin", "ppca64"),
            ("x86_64", "darwin", "ppcrossx64"),
            ("i386", "win32", "ppcross386"),
            ("x86_64", "win64", "ppcrossx64"),
            ("aarch64", "linux", "ppca64"),
            ("x86_64", "linux", "ppcrossx64"),
        ]:
            with self.subTest(cpu=cpu, system=system):
                target = f"{cpu}-{system}"
                units = self.prefix / "lib/fpc/3.2.2/units" / target
                for group, names in {
                    "rtl": ["winsock2" if system.startswith("win") else "sockets"],
                    "rtl-objpas": ["strutils", "dateutils", "variants"],
                    "rtl-generics": ["generics.collections", "generics.defaults"],
                    "fcl-process": ["process", "pipes"],
                    "paszlib": ["zstream", "zdeflate", "zinflate", "crc"],
                }.items():
                    (units / group).mkdir(parents=True)
                    for name in names:
                        (units / group / f"{name}.ppu").touch()
                libdir = self.root / "cross-libs" / target / "lib dir"
                if system == "linux":
                    libdir.mkdir(parents=True)
                    (libdir / "libc.so").touch()
                self.tool(f"fpc-cross/lib/fpc/3.2.2/{compiler}",
                          'printf "%s\\\\n" "$0" "$@" > args')
                result = self.invoke("compile-target.sh", args=[cpu, system])
                self.assertEqual(result.returncode, 0, result.stdout)
                args = (self.root / "args").read_text().splitlines()
                self.assertEqual(Path(args[0]).name, compiler)
                self.assertEqual(args[1], f"-T{system}")
                self.assertIn("-dPRODUCTION", args)
                self.assertIn(f"-Fu{units}/rtl", args)
                parser = self.prefix / "share/fpcsrc/packages/fcl-passrc/src"
                self.assertIn(f"-Fu{parser}", args)
                self.assertIn(f"-Fi{parser}", args)
                self.assertEqual(args[-1], "source/lwpt.pas")
                if system == "darwin":
                    self.assertIn(f"-Fl{sdk}/usr/lib", args)
                    self.assertIn(f"-k-F{sdk}/System/Library/Frameworks", args)
                elif system == "linux":
                    self.assertIn(f"-Fl{libdir}", args)
                    self.assertIn(f"-XP{cpu}-linux-", args)
                else:
                    self.assertIn("-Xm", args)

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

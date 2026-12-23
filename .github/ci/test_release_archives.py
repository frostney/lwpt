"""Exercise the release boundary with tiny platform-specific fixtures."""

import gzip
import hashlib
import io
import os
import subprocess
from pathlib import Path
import struct
import tarfile
import tempfile
import unittest
import warnings
import zipfile

import packaged_starter
import release_archives as release
import release_links as links
from targets import TARGETS, matrices


VERSION = "1.2.3-rc.1+build.7"
REVISION = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=release.ROOT, text=True).strip()
EXPECTED = {
    "aarch64-darwin": "macos-arm64.tar.gz",
    "x86_64-darwin": "macos-x64.tar.gz",
    "x86_64-linux": "linux-x64.tar.gz",
    "aarch64-linux": "linux-arm64.tar.gz",
    "x86_64-win64": "windows-x64.zip",
    "i386-win32": "windows-x86.zip",
}


SYSTEM = b"/usr/lib/libSystem.B.dylib"


def dylib(name, command=0xC):
    size = (24 + len(name) + 1 + 7) & ~7
    return struct.pack("<6I", command, size, 24, 0, 0, 0) + name.ljust(size - 24, b"\0")


def stub(name, imports=(dylib(SYSTEM),)):
    """An in-bounds entry point and one executable, file-backed segment."""
    cpu, system = name.split("-")
    if system == "linux":
        machine = 62 if cpu == "x86_64" else 183
        ident = b"\x7fELF\x02\x01\x01" + bytes(9)
        header = struct.pack("<HHIQQQI6H", 2, machine, 1, 0x1000, 64, 0,
                             0, 64, 56, 1, 0, 0, 0)
        load = struct.pack("<II6Q", 1, 5, 120, 0x1000, 0, 4, 4, 1)
        return ident + header + load + bytes(4)
    if system == "darwin":
        machine = 0x01000007 if cpu == "x86_64" else 0x0100000C
        commands = b"".join(imports)
        entry = 128 + len(commands)
        header = struct.pack("<8I", 0xFEEDFACF, machine, 0, 2, 2 + len(imports), entry - 32, 0, 0)
        load = struct.pack("<II16s4Q4I", 0x19, 72, b"__TEXT", 0, entry + 4, 0, entry + 4, 5, 5, 0, 0)
        return header + load + commands + struct.pack("<IIQQ", 0x80000028, 24, entry, 0) + bytes(4)
    machine, magic, size = (0x8664, 0x20B, 240) if cpu == "x86_64" else (0x14C, 0x10B, 224)
    header = (b"MZ" + bytes(58) + struct.pack("<I", 64) + b"PE\0\0"
              + struct.pack("<HHIIIHH", machine, 1, 0, 0, 0, size, 2))
    optional = struct.pack("<H14xI", magic, 0x1000) + bytes(size - 20)
    section = struct.pack("<8sIIII12xI", b".text", 4, 0x1000, 4, 128 + size, 0x60000020)
    return header + optional + section + bytes(4)


class Archives(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.dist = self.root / "dist"
        self.artifacts = self.root / "artifacts"
        for name in EXPECTED:
            binary = self.binary(name)
            binary.parent.mkdir(parents=True)
            binary.write_bytes(stub(name))

    def binary(self, name):
        return (self.artifacts / f"lwpt-release-{name}"
                / ("lwpt.exe" if name.endswith(("win32", "win64")) else "lwpt"))

    def package(self):
        release.package(self.artifacts, self.dist, VERSION, REVISION)

    def test_published_starter_uses_tag_instead_of_manifest_stamp(self):
        stamp = self.root / "source/Version.inc"
        stamp.parent.mkdir()
        stamp.write_text("  PROGRAM_VERSION = '1.2.2';\n", encoding="utf-8")
        self.assertEqual(packaged_starter.expected_version(self.root, None), "1.2.2")
        for tag in (VERSION, "v" + VERSION):
            with self.subTest(tag=tag):
                self.assertEqual(packaged_starter.expected_version(self.root, tag), VERSION)
        with self.assertRaisesRegex(ValueError, "bad version"):
            packaged_starter.expected_version(self.root, "vv" + VERSION)

    def test_matrices(self):
        self.assertEqual({t.name: release.archive_name(t, VERSION).split(VERSION + "-")[1]
                          for t in TARGETS}, EXPECTED)
        full = matrices()
        self.assertFalse(full["diagnostic"])
        for key in ("build-matrix", "test-matrix"):
            self.assertCountEqual([job["target"] for job in full[key]["include"]], EXPECTED)
            one = matrices("x86_64-win64")[key]["include"]
            self.assertEqual([job["target"] for job in one], ["x86_64-win64"])
            self.assertNotIn("bootstrap-check", one[0])
        with self.assertRaises(ValueError):
            matrices("unknown")

    def test_complete_release_and_checksums(self):
        self.package()
        prefix = f"lwpt-{VERSION}-"
        sums = (self.dist / (prefix + "checksums.txt")).read_text().splitlines()
        self.assertEqual(len(sums), 6)
        self.assertCountEqual([line.split()[1] for line in sums],
                              [prefix + suffix for suffix in EXPECTED.values()])
        for line in sums:
            digest, name = line.split("  ")
            self.assertEqual(digest, hashlib.sha256((self.dist / name).read_bytes()).hexdigest())
        with tarfile.open(self.dist / (prefix + EXPECTED["x86_64-linux"])) as tar:
            folder = prefix + "linux-x64/"
            self.assertEqual(tar.getmember(folder + "lwpt").mode, 0o755)
            text = tar.extractfile(folder + "README.md").read().decode()
            self.assertIn("docs/user/consumer-guide.md", text)
            self.assertIn(REVISION, text)
            self.assertIn("fpc @lwpt.cfg source/hello.pas", text)
            index = tar.extractfile(folder + "llms.txt").read().decode()
            for link in ("docs/user/consumer-guide.md", "README.md",
                         "docs/contributor/quick-start.md#common-errors",
                         "docs/user/build-system.md", "docs/contributor/quick-start.md", "AGENTS.md"):
                self.assertIn(f"]({link})", index)
            self.assertIn(f"/{REVISION}/docs/README.md", index)

    def test_archive_contents_independent_of_production_inventory(self):
        self.package()
        docs = {"README.md", "CONTEXT.md", "CONTRIBUTING.md", "AGENTS.md", "llms.txt",
                "docs/contributor/quick-start.md", "docs/contributor/architecture.md",
                "docs/user/build-system.md", "docs/user/consumer-guide.md"}
        for name, suffix in EXPECTED.items():
            prefix = f"lwpt-{VERSION}-"
            path = self.dist / (prefix + suffix)
            if suffix.endswith(".zip"):
                folder = prefix + suffix[:-4] + "/"
                program = "lwpt.exe"
                with zipfile.ZipFile(path) as archive:
                    members = archive.namelist()
                    data = archive.read(folder + program)
            else:
                folder = prefix + suffix[:-7] + "/"
                program = "lwpt"
                with tarfile.open(path) as archive:
                    members = archive.getnames()
                    data = archive.extractfile(folder + program).read()
            self.assertCountEqual(members, [folder + entry for entry in docs | {program}])
            self.assertEqual(data, stub(name))

    def test_concatenated_archives(self):
        target = next(t for t in TARGETS if t.name == "x86_64-linux")
        path = self.root / "fixture.tar.gz"
        members = {"lwpt": stub(target.name)}
        release.write_archive(path, members, "lwpt")
        original = path.read_bytes()
        path.write_bytes(original + original)
        with self.assertRaisesRegex(ValueError, "after tar members"):
            release.verify_archive(path, members, "lwpt", target)

    def test_corrupt_gzip_trailer(self):
        target = next(t for t in TARGETS if t.name == "x86_64-linux")
        path = self.root / "fixture.tar.gz"
        members = {"lwpt": stub(target.name)}
        release.write_archive(path, members, "lwpt")
        original = path.read_bytes()
        for corrupt in (original[:-8], original[:-8] + bytes(8)):
            path.write_bytes(corrupt)
            with self.assertRaises((EOFError, gzip.BadGzipFile)):
                release.verify_archive(path, members, "lwpt", target)

    def test_invalid_checksums_and_stray_publication_files(self):
        self.package()
        path = self.dist / f"lwpt-{VERSION}-checksums.txt"
        original = path.read_text()
        first, rest = original.split("\n", 1)
        for message, data in (("missing", rest), ("duplicate", original + first),
                              ("incorrect", "0" * 64 + original[64:])):
            with self.subTest(message=message):
                path.write_text(data)
                with self.assertRaisesRegex(ValueError, message):
                    release.verify_distribution(self.dist, VERSION)
        path.write_text(original)
        (self.dist / "lwpt-unexpected.zip").touch()
        with self.assertRaisesRegex(ValueError, "unexpected"):
            release.verify_distribution(self.dist, VERSION)

    def test_macos_linkage(self):
        for name in ("x86_64-darwin", "aarch64-darwin"):
            with self.subTest(target=name):
                # An unused string is not a dependency. A parser finding no
                # imports must still fail even with libSystem in the payload.
                self.assertEqual(release.identify(stub(name) + b"libssl.dylib"), name)
                unrelated = stub(name, (dylib(SYSTEM), dylib(b"@rpath/libsslx.dylib")))
                self.assertEqual(release.identify(unrelated), name)
                with self.assertRaisesRegex(ValueError, "libSystem"):
                    release.identify(stub(name, ()) + SYSTEM)
                for command in (0xC, 0x80000018, 0x8000001F, 0x20, 0x80000023):
                    for path in (b"@rpath/libssl.3.dylib", b"/usr/local/lib/libcrypto.dylib",
                                 b"@loader_path/LibSSL-1_1.dylib", b"@rpath/OpenSSL",
                                 b"@rpath/OpenSSL.framework/Versions/A/OpenSSL",
                                 b"@rpath/OpenSSL.framework/Versions/A/Crypto"):
                        with self.subTest(command=command, path=path):
                            image = stub(name, (dylib(SYSTEM), dylib(path, command)))
                            with self.assertRaisesRegex(ValueError, "prohibited direct dependency"):
                                release.identify(image)
                for bad in (struct.pack("<II", 0xC, 8), dylib(b""),
                            struct.pack("<6I", 0xC, 32, 8, 0, 0, 0) + b"corrupt\0",
                            struct.pack("<6I", 0xC, 32, 32, 0, 0, 0) + b"outside\0",
                            struct.pack("<6I", 0xC, 32, 24, 0, 0, 0) + b"no-null!"):
                    self.assertIsNone(release.identify(stub(name, (dylib(SYSTEM), bad))))

    def test_macos_linkage_in_archive(self):
        name = "aarch64-darwin"
        self.binary(name).write_bytes(stub(name, (dylib(b"libcrypto.3.dylib"), dylib(SYSTEM))))
        with self.assertRaisesRegex(ValueError, "prohibited direct dependency"):
            self.package()

    def test_truncated_headers_and_non_executables(self):
        for name in EXPECTED:
            header = stub(name)
            with self.subTest(name=name):
                self.assertEqual(release.identify(header), name)
                for limit in (1, 32, 64, 90, len(header) - 1):
                    self.assertIsNone(release.identify(header[:limit]))
                changed = bytearray(header)
                if name.endswith("linux"):
                    changed[16] = 3  # Shared object without a program interpreter.
                    self.assertIsNone(release.identify(changed))
                    changed[16] = 1  # relocatable object
                elif name.endswith("darwin"):
                    changed[12] = 1  # Mach-O object
                else:
                    changed[87] = 0x20  # DLL
                self.assertIsNone(release.identify(changed))

    def test_empty_binary(self):
        self.binary("aarch64-darwin").write_bytes(b"")
        with self.assertRaisesRegex(ValueError, "wrong architecture"):
            self.package()

    def test_missing_win32(self):
        missing = self.binary("i386-win32")
        missing.unlink()
        missing.parent.rmdir()
        with self.assertRaisesRegex(ValueError, "i386-win32"):
            self.package()

    def test_wrong_architecture(self):
        self.binary("x86_64-linux").write_bytes(stub("aarch64-linux"))
        with self.assertRaisesRegex(ValueError, "wrong architecture"):
            self.package()

    def test_extra_binary(self):
        self.binary("x86_64-win64").with_name("lwpt").write_bytes(b"unexpected")
        with self.assertRaisesRegex(ValueError, "expected only"):
            self.package()

    def test_duplicate_or_missing_zip_entry(self):
        target = next(t for t in TARGETS if t.name == "i386-win32")
        path = self.root / "fixture.zip"
        members = {"lwpt.exe": stub(target.name), "README.md": b""}
        with zipfile.ZipFile(path, "w") as archive:
            archive.writestr("lwpt.exe", members["lwpt.exe"])
        with self.assertRaisesRegex(ValueError, "missing"):
            release.verify_archive(path, members, "lwpt.exe", target)
        with warnings.catch_warnings(), zipfile.ZipFile(path, "a") as archive:
            warnings.simplefilter("ignore", UserWarning)
            archive.writestr("lwpt.exe", members["lwpt.exe"])
        with self.assertRaisesRegex(ValueError, "duplicate"):
            release.verify_archive(path, members, "lwpt.exe", target)

    def test_missing_local_link_or_heading(self):
        for name in links.DOCUMENTS:
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("# Present\n")
        readme = self.root / "README.md"
        for link in ("missing.md", "CONTEXT.md#absent",
                     links.RAW + "/main/missing.md",
                     links.REPO + "/blob/main/CONTEXT.md#absent"):
            readme.write_text(f"[broken]({link})")
            with self.assertRaisesRegex(ValueError, "missing"):
                links.documents(self.root, REVISION)

    def test_titles_external_urls_and_fenced_headings(self):
        for name in links.DOCUMENTS:
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text('# Present\n```sh\n# Fake\n```\n`<a id="code">`\n')
        readme = self.root / "README.md"
        for line in ('[broken](missing.md "Guide")', '[broken](<missing.md>)',
                     '[reference]:missing.md "Guide"', '[guide](CONTEXT.md#fake)',
                     '[broken](https://:443/help)', '[broken](https://example.org:bad/)',
                     '[broken](https://example.org:99999/)', '<http://example.org/>',
                     '<a href=missing.md>Guide</a>', '<img src=missing.png>',
                     'default: http://localhost:8080.example.org', 'See http://example.org/docs', f'See {links.REPO}/blob/main/missing.md',
                     '> [text]: missing.md', '[example](CONTEXT.md#code)',
                     '[bad](https://a|b/docs)', '[bad](https://%/bad)',
                     '[bad](https://example.org/path%ZZ)', '<a href="missing.md">link</a>',
                     f'[bad]({links.RAW}/refs/heads/main/missing.md)',
                     f'[bad]({links.REPO}/blob/{REVISION}/missing.md)'):
            with self.subTest(line=line):
                readme.write_text(line)
                with self.assertRaises(ValueError):
                    links.documents(self.root, REVISION)
        example = '`[example](missing.md)` '
        readme.write_text(example + f'[guide]({links.RAW}/refs/heads/main/AGENTS.md)')
        self.assertEqual(links.documents(self.root, REVISION)["README.md"],
                         (example + '[guide](AGENTS.md)').encode())
        readme.write_text(f'[guide]({links.RAW}/main/CONTEXT.md?x=1#present "Guide")')
        self.assertEqual(links.documents(self.root, REVISION)["README.md"],
                         b'[guide](CONTEXT.md?x=1#present "Guide")')

    def test_bare_links_and_html(self):
        for name in links.DOCUMENTS:
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("# Guide")
        url = f"{links.REPO}/blob/main/AGENTS.md"
        example = "`http://example.org/`\n(default: http://localhost:8080)\n"
        (self.root / "README.md").write_text(example + f"See ({url}). <a href={url}>Usage</a>")
        self.assertEqual(links.documents(self.root, REVISION)["README.md"].decode(),
                         example + f"See ([{url}](AGENTS.md)). <a href=AGENTS.md>Usage</a>")

    def test_release_links_must_exist_in_revision(self):
        for name in links.DOCUMENTS:
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("# Guide")

        def git(*args):
            return subprocess.check_output(["git", *args], cwd=self.root, text=True).strip()

        git("init", "-q")
        (self.root / "extra").mkdir()
        (self.root / "extra/guide.md").write_text("# Tracked")
        git("add", "extra/guide.md")
        revision = git("write-tree")
        readme = self.root / "README.md"
        readme.write_text("[more](extra/) [guide](extra/guide.md)")
        result = links.documents(self.root, revision)["README.md"].decode()
        self.assertIn(f"/tree/{revision}/extra", result)
        self.assertIn(f"/blob/{revision}/extra/guide.md", result)
        (self.root / "extra/download.md").write_text("# Local")
        git("add", "extra/download.md")
        for path in ("extra/download.md", "artifacts/", ".git"):
            readme.write_text(f"[local]({path})")
            with self.assertRaisesRegex(ValueError, "missing from release commit"):
                links.documents(self.root, revision)

    def test_starter_requires_success_as_well_as_output(self):
        script = Path(__file__).with_name("release-starter.sh").resolve()
        self.dist.mkdir()
        folder = f"lwpt-{VERSION}-linux-x64"
        with tarfile.open(self.dist / (folder + ".tar.gz"), "w:gz") as tar:
            text = (f'#!/bin/sh\nif [ "$1" = --version ]; then echo "lwpt {VERSION}"; '
                    'exit "$VERSION_EXIT"; fi\n'
                    'if [ "$1" = build ]; then mkdir build; cp source/hello build/hello; fi\n').encode()
            member = tarfile.TarInfo(folder + "/lwpt")
            member.mode, member.size = 0o755, len(text)
            tar.addfile(member, io.BytesIO(text))
        compiler = self.root / "fpc"
        compiler.write_text("""#!/bin/sh
mkdir source
cat > source/hello <<'END'
#!/bin/sh
echo 'hello from hello'
exit "$PROGRAM_EXIT"
END
chmod +x source/hello
""")
        compiler.chmod(0o755)
        for version, program in ((0, 0), (8, 0), (0, 9)):
            env = dict(os.environ, PATH=str(self.root) + os.pathsep + os.environ["PATH"],
                       VERSION_EXIT=str(version), PROGRAM_EXIT=str(program))
            result = subprocess.run(["bash", script, VERSION], cwd=self.root, env=env,
                                    timeout=15, capture_output=True)
            self.assertEqual(result.returncode, version or program)
            if version or program:
                self.assertIn(b"Starter check failed", result.stderr)


if __name__ == "__main__":
    unittest.main()

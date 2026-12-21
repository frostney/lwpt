"""Exercise a CI candidate or a verified download on its native target."""

import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

from release_archives import ROOT, binary_name, package_target, validate_version
from release_images import identify
from release_links import documents, require
from targets import TARGETS


def constant(source, name):
    value, = re.findall(rf"^\s*{name}\s*=\s*'([^']+)';", source, re.MULTILINE)
    return value


CORE = (ROOT / "source/LWPT.Core.pas").read_text(encoding="utf-8")
PROGRAM = constant(CORE, "PROGRAM_NAME")
PROJECT = constant(CORE, "PROJECT_NAME")


def expected_version(root, tag):
    if tag is None:
        stamp = (root / "source/Version.inc").read_text(encoding="utf-8")
        version = constant(stamp, "PROGRAM_VERSION")
    else:
        # The release workflow stamps the tag even when the manifest differs.
        version = tag.removeprefix("v")
    validate_version(version)
    return version


def starter(target, exe, version, project):
    def run(*command):
        result = subprocess.run(command, cwd=project, stdout=subprocess.PIPE,
                                timeout=90, text=True)
        print(result.stdout, end="")
        result.check_returncode()
        return result.stdout.strip()

    def check_hello(directory):
        path = project / directory / ("hello.exe" if target.windows else "hello")
        require(identify(path.read_bytes()) == target.name, f"{path}: wrong target")
        require(run(path) == "hello from hello", f"{path}: wrong starter output")

    require(identify(exe.read_bytes()) == target.name, f"{exe}: wrong target")
    project.mkdir()
    require(run(exe, "--version") == f"{PROGRAM} {version}", "unexpected packaged version")
    run(exe, "init", "--yes")
    run(exe, "install")
    # The win64 test runner selects ppcrossx64. Its host fpc produces win32.
    compiler = os.environ.get(f"{PROJECT}_FPC") or os.environ.get("FPC") or "fpc"
    run(compiler, f"@{PROGRAM}.cfg", "source/hello.pas")
    check_hello("source")
    run(exe, "build", "--no-cache")
    check_hello("build")


def candidate(target, work, version):
    revision = subprocess.check_output(
        ["git", "rev-parse", "HEAD"], cwd=ROOT, text=True, timeout=30,
    ).strip()
    binary = ROOT / "build" / binary_name(target)
    archive, executable = package_target(binary, work, target, version, documents(ROOT, revision))
    shutil.unpack_archive(archive, work)
    print(f"Packaged {archive.name} at {revision}")
    return work / executable


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("target", choices=[t.name for t in TARGETS])
    parser.add_argument("--executable", type=Path,
                        help="extracted binary from a checksum-verified release archive")
    parser.add_argument("--tag", help="release tag for the supplied executable")
    args = parser.parse_args()
    if (args.executable is None) != (args.tag is None):
        parser.error("supply --executable and --tag together")
    selected, = (t for t in TARGETS if t.name == args.target)
    version = expected_version(ROOT, args.tag)
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory).resolve()
        exe = (args.executable.resolve(strict=True) if args.executable
               else candidate(selected, work, version))
        starter(selected, exe, version, work / "hello")
        print(f"Verified {exe.name} {version} on {selected.name} with FPC and {PROJECT}")

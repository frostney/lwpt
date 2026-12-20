"""Exercise a CI candidate or a verified download on its native target."""

import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

from release_archives import (
    ROOT, archive_name, base_name, binary_name, verify_archive, write_archive,
)
from release_images import identify
from release_links import documents, require
from targets import TARGETS


def constant(source, name):
    value, = re.findall(rf"^\s*{name}\s*=\s*'([^']+)';", source, re.MULTILINE)
    return value


CORE = (ROOT / "source/LWPT.Core.pas").read_text(encoding="utf-8")
PROGRAM = constant(CORE, "PROGRAM_NAME")
PROJECT = constant(CORE, "PROJECT_NAME")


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
    run(exe, "build")
    check_hello("build")


def candidate(target, work, version):
    revision = subprocess.check_output(
        ["git", "rev-parse", "HEAD"], cwd=ROOT, text=True, timeout=30,
    ).strip()
    binary = ROOT / "build" / binary_name(target)
    prefix = base_name(target, version) + "/"
    executable = prefix + binary.name
    members = {executable: binary.read_bytes()}
    members.update({prefix + name: data for name, data in documents(ROOT, revision).items()})
    archive = work / archive_name(target, version)
    write_archive(archive, members, executable)
    verify_archive(archive, members, executable, target)
    shutil.unpack_archive(archive, work)
    print(f"Packaged {archive.name} at {revision}")
    return work / executable


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("target", choices=[t.name for t in TARGETS])
    parser.add_argument("--executable", type=Path,
                        help="extracted binary from a checksum-verified release archive")
    args = parser.parse_args()
    selected, = (t for t in TARGETS if t.name == args.target)
    stamp = (ROOT / "source/Version.inc").read_text(encoding="utf-8")
    version = constant(stamp, "PROGRAM_VERSION")
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory).resolve()
        exe = (args.executable.resolve(strict=True) if args.executable
               else candidate(selected, work, version))
        starter(selected, exe, version, work / "hello")
        print(f"Verified {exe.name} {version} on {selected.name} with FPC and {PROJECT}")

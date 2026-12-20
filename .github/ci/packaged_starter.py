"""Exercise a release-shaped archive on its target, using the CI binary."""

import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

from release_archives import (
    ROOT, archive_name, base_name, binary_name, verify_archive, write_archive,
)
from release_images import identify
from release_links import documents, require
from targets import TARGETS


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

    project.mkdir()
    require(run(exe, "--version") == f"lwpt {version}", "unexpected packaged version")
    run(exe, "init", "--yes")
    run(exe, "install")
    # The win64 test runner selects ppcrossx64. Its host fpc produces win32.
    run(os.environ.get("LWPT_FPC") or "fpc", "@lwpt.cfg", "source/hello.pas")
    check_hello("source")
    run(exe, "build")
    check_hello("build")


def check(target, work):
    revision = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
    stamp = (ROOT / "source/Version.inc").read_text(encoding="utf-8")
    version, = re.findall(r"PROGRAM_VERSION\s*=\s*'([^']+)'", stamp)
    binary = ROOT / "build" / binary_name(target)
    prefix = base_name(target, version) + "/"
    executable = prefix + binary.name
    members = {executable: binary.read_bytes()}
    members.update({prefix + name: data for name, data in documents(ROOT, revision).items()})
    archive = work / archive_name(target, version)
    write_archive(archive, members, executable)
    verify_archive(archive, members, executable, target)
    shutil.unpack_archive(archive, work)
    starter(target, work / executable, version, work / "hello")
    print(f"Verified {archive.name} at {revision} with FPC and LWPT")


if __name__ == "__main__":
    name, = sys.argv[1:]
    selected, = (t for t in TARGETS if t.name == name)
    with tempfile.TemporaryDirectory() as directory:
        check(selected, Path(directory).resolve())

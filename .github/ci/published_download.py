"""Download one archive of a published release, verify it and try it here."""

import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

from packaged_starter import expected_version, starter
from release_archives import ROOT, archive_name, base_name, binary_name, checksums_name
from release_links import REPO, require
from targets import TARGETS


def download(base, name, directory):
    path = directory / name
    subprocess.run(["curl", "--fail", "--silent", "--show-error", "--location",
                    "--retry", "3", "--connect-timeout", "30", "--max-time", "120",
                    "--output", str(path), f"{base}/{name}"], check=True)
    return path


def verified_archive(base, target, version, directory):
    """The archive for target, once it matches the release's checksums file."""
    name = archive_name(target, version)
    manifest = download(base, checksums_name(version), directory)
    digests = [digest for digest, _, entry in
               (line.partition("  ") for line in manifest.read_text(encoding="ascii").splitlines())
               if entry == name]
    require(len(digests) == 1, f"{manifest.name}: expected one checksum for {name}")
    path = download(base, name, directory)
    actual = hashlib.sha256(path.read_bytes()).hexdigest()
    require(actual == digests[0], f"incorrect checksum: {name}")
    print(f"{actual}  {name}: matches {manifest.name}")
    return path


def check(base, target, tag):
    version = expected_version(ROOT, tag)
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory).resolve()
        archive = verified_archive(f"{base}/{tag}", target, version, work)
        shutil.unpack_archive(archive, work)
        exe = work / base_name(target, version) / binary_name(target)
        starter(target, exe, version, work / "hello")
        print(f"Verified the published {archive.name} on {target.name}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("target", choices=[t.name for t in TARGETS])
    parser.add_argument("tag", help="tag of a published release")
    args = parser.parse_args()
    # A fork's run checks the fork's own release.
    name = os.environ.get("GITHUB_REPOSITORY")
    repository = f"{os.environ['GITHUB_SERVER_URL']}/{name}" if name else REPO
    selected, = (t for t in TARGETS if t.name == args.target)
    check(f"{repository}/releases/download", selected, args.tag)

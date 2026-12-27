"""Build and independently inspect the six archives before uploading them."""

import argparse
import gzip
import hashlib
import io
from pathlib import Path
import re
import tarfile
import zipfile

from release_images import identify
from release_links import documents, require
from targets import TARGETS, matrices


ROOT = Path(__file__).resolve().parents[2]


def binary_name(target):
    return "lwpt.exe" if target.windows else "lwpt"


def base_name(target, version):
    return f"lwpt-{version}-{target.display}"


def archive_name(target, version):
    return base_name(target, version) + (".zip" if target.windows else ".tar.gz")


def checksums_name(version):
    return f"lwpt-{version}-checksums.txt"


def write_archive(path, members, executable):
    if path.suffix == ".zip":
        with zipfile.ZipFile(path, "x", zipfile.ZIP_DEFLATED) as archive:
            for name, data in members.items():
                archive.writestr(name, data)
    else:
        with tarfile.open(path, "x:gz") as archive:
            for name, data in members.items():
                info = tarfile.TarInfo(name)
                info.mode = 0o755 if name == executable else 0o644
                info.size = len(data)
                archive.addfile(info, io.BytesIO(data))


def verify_archive(path, members, executable, target):
    """Check the bytes which will ship, including duplicates and file types."""
    seen = set()

    def verify(name, data):
        require(name not in seen, f"{path}: duplicate {name}")
        seen.add(name)
        require(name in members, f"{path}: unexpected {name}")
        if name == executable:
            require(identify(data) == target.name, f"{path}: wrong architecture")
        require(data == members[name], f"{path}: changed bytes in {name}")

    if target.windows:
        with zipfile.ZipFile(path) as archive:
            for item in archive.infolist():
                require(not item.is_dir() and (item.external_attr >> 28) in (0, 8),
                        f"{path}: non-file member {item.filename}")
                verify(item.filename, archive.read(item))
    else:
        # tarfile stops at the first end marker. Read all the way through
        # gzip's trailer to verify the CRC and uncompressed byte count.
        data = gzip.decompress(path.read_bytes())
        require(len(data) % 512 == 0 and data.endswith(bytes(1024)), f"{path}: incomplete tar")
        end = 0
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:") as archive:
            for item in archive:
                require(item.isfile(), f"{path}: non-file member {item.name}")
                if item.name == executable:
                    require(item.mode & 0o111 == 0o111, f"{path}: not executable")
                verify(item.name, archive.extractfile(item).read())
                end = item.offset_data + (item.size + 511) // 512 * 512
        require(len(data) - end >= 1024 and not any(data[end:]),
                f"{path}: unexpected data after tar members")
    require(seen == members.keys(), f"{path}: missing {sorted(members.keys() - seen)}")


def checksums(dist, version):
    return "".join(
        f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.name}\n"
        for path in sorted(dist / archive_name(t, version) for t in TARGETS)
    )


def verify_distribution(dist, version):
    manifest = dist / checksums_name(version)
    names = {archive_name(t, version) for t in TARGETS}
    require({p.name for p in dist.iterdir()} == names | {manifest.name},
            "unexpected or missing release file")
    for line in manifest.read_text(encoding="ascii").splitlines():
        digest, _, name = line.partition("  ")
        require(name in names, f"unexpected or duplicate checksum: {name}")
        names.remove(name)
        require(hashlib.sha256((dist / name).read_bytes()).hexdigest() == digest,
                f"incorrect checksum: {name}")
    require(not names, f"missing checksums: {sorted(names)}")


def package_target(binary, dist, target, version, docs):
    """Build one candidate or release archive and verify its complete contents."""
    prefix = base_name(target, version) + "/"
    executable = prefix + binary.name
    members = {executable: binary.read_bytes()}
    members.update({prefix + name: data for name, data in docs.items()})
    path = dist / archive_name(target, version)
    write_archive(path, members, executable)
    verify_archive(path, members, executable, target)
    print(f"Verified {path.name}")
    return path, executable


def validate_version(version):
    number = r"(?:0|[1-9][0-9]*)"
    identifier = r"[0-9A-Za-z-]+"
    prerelease = rf"(?:{number}|[0-9]*[A-Za-z-][0-9A-Za-z-]*)"
    require(re.fullmatch(rf"{number}\.{number}\.{number}(?:-{prerelease}(?:\.{prerelease})*)?"
                         rf"(?:\+{identifier}(?:\.{identifier})*)?", version), "bad version")


def package(artifacts, dist, version, revision, root=ROOT):
    matrices()
    validate_version(version)
    expected = {f"lwpt-release-{t.name}" for t in TARGETS}
    actual = {p.name for p in artifacts.iterdir()}
    require(actual == expected, f"artifact set mismatch: {sorted(expected ^ actual)}")
    docs = documents(root, revision)
    dist.mkdir()
    for target in TARGETS:
        directory = artifacts / f"lwpt-release-{target.name}"
        binary = directory / binary_name(target)
        require(list(directory.iterdir()) == [binary] and binary.is_file(),
                f"{directory}: expected only {binary.name}")
        package_target(binary, dist, target, version, docs)
    (dist / checksums_name(version)).write_text(checksums(dist, version), encoding="ascii")
    verify_distribution(dist, version)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version")
    parser.add_argument("revision")
    args = parser.parse_args()
    package(Path("artifacts"), Path("dist"), args.version, args.revision)

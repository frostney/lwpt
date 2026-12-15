"""Build and independently inspect the six archives before uploading them."""

import argparse
import hashlib
import io
from pathlib import Path
import re
import struct
import tarfile
from urllib.parse import quote, unquote, urlsplit
import zipfile

from targets import TARGETS, matrices


ROOT = Path(__file__).resolve().parents[2]
DOCUMENTS = (
    "README.md", "CONTEXT.md", "CONTRIBUTING.md", "AGENTS.md", "llms.txt",
    "docs/contributor/quick-start.md", "docs/contributor/architecture.md",
    "docs/user/build-system.md", "docs/user/consumer-guide.md",
)
LINK = re.compile(r"(?<=\]\()[^()\s]+(?=\))|(?<=\]: )\S+")
REPO = "https://github.com/frostney/lwpt"
RAW = "https://raw.githubusercontent.com/frostney/lwpt"


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def documents(root, revision):
    """Keep bundled links local. Pin other project links to the release commit."""
    require(re.fullmatch(r"[a-f0-9]{40}", revision), "expected the release commit SHA")
    root = root.resolve()
    result = {}

    def resolve(match):
        link = match.group()
        parts = urlsplit(link)
        project_link = False
        if parts.scheme or parts.netloc:
            for prefix in (f"{RAW}/main/", f"{REPO}/blob/main/", f"{REPO}/tree/main/"):
                if link.startswith(prefix):
                    dest = (root / unquote(urlsplit(link[len(prefix):]).path)).resolve()
                    project_link = True
                    break
            else:
                require(parts.scheme == "https" and parts.netloc,
                        f"{name}: unsupported external URL {link}")
                return link
        else:
            dest = (source.parent / unquote(parts.path)).resolve() if parts.path else source
        path = dest.relative_to(root).as_posix()
        require(dest.exists(), f"{name}: missing target {link}")
        if parts.fragment:
            anchors = set(re.findall(r'<a (?:id|name)="([^"]+)"', dest.read_text(encoding="utf-8")))
            for h in re.findall(r"^#{1,6} (.+)$", dest.read_text(encoding="utf-8"), re.M):
                anchors.add(re.sub(r"[^\w -]", "", h.lower()).replace(" ", "-"))
            require(unquote(parts.fragment) in anchors, f"{name}: missing anchor {link}")
        if project_link:
            return link.replace("/main/", f"/{revision}/", 1)
        if path in DOCUMENTS:
            return link
        kind = "tree" if dest.is_dir() else "blob"
        return f"{REPO}/{kind}/{revision}/{quote(path)}" + link[len(parts.path):]

    for name in DOCUMENTS:
        source = root / name
        text = source.read_text(encoding="utf-8")
        require(text.strip(), f"empty document: {name}")
        result[name] = LINK.sub(resolve, text).encode("utf-8")
    return result


def identify(binary):
    """Reject truncated headers, objects and mismatched CPU/format pairs."""
    if len(binary) >= 64 and binary.startswith(b"\x7fELF\x02\x01"):
        kind, cpu = struct.unpack_from("<HH", binary, 16)
        if kind in (2, 3):  # ET_EXEC or a position-independent image
            return {62: "x86_64-linux", 183: "aarch64-linux"}.get(cpu)
    if len(binary) >= 32 and binary.startswith(b"\xcf\xfa\xed\xfe"):
        cpu, _, kind = struct.unpack_from("<III", binary, 4)
        if kind == 2:  # MH_EXECUTE
            return {0x01000007: "x86_64-darwin", 0x0100000C: "aarch64-darwin"}.get(cpu)
    if len(binary) >= 64 and binary.startswith(b"MZ"):
        offset = struct.unpack_from("<I", binary, 60)[0]
        if offset + 26 <= len(binary) and binary[offset:offset + 4] == b"PE\0\0":
            cpu, sections = struct.unpack_from("<HH", binary, offset + 4)
            size, flags, magic = struct.unpack_from("<HHH", binary, offset + 20)
            if (sections and flags & 2 and not flags & 0x2000
                    and size >= 2 and offset + 24 + size <= len(binary)):
                return {(0x8664, 0x20B): "x86_64-win64", (0x14C, 0x10B): "i386-win32"}.get((cpu, magic))
    return None


def binary_name(target):
    return "lwpt.exe" if target.windows else "lwpt"


def base_name(target, version):
    return f"lwpt-{version}-{target.display}"


def archive_name(target, version):
    return base_name(target, version) + (".zip" if target.windows else ".tar.gz")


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
        with tarfile.open(path, "r:gz") as archive:
            for item in archive:
                require(item.isfile(), f"{path}: non-file member {item.name}")
                if item.name == executable:
                    require(item.mode & 0o111 == 0o111, f"{path}: not executable")
                verify(item.name, archive.extractfile(item).read())
    require(seen == members.keys(), f"{path}: missing {sorted(members.keys() - seen)}")


def checksums(dist, version):
    return "".join(
        f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.name}\n"
        for path in sorted(dist / archive_name(t, version) for t in TARGETS)
    )


def verify_distribution(dist, version):
    manifest = dist / f"lwpt-{version}-checksums.txt"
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


def package(artifacts, dist, version, revision, root=ROOT):
    matrices()
    require(re.fullmatch(r"\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?", version), "bad version")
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
        prefix = base_name(target, version) + "/"
        executable = prefix + binary.name
        members = {executable: binary.read_bytes()}
        members.update({prefix + name: data for name, data in docs.items()})
        path = dist / archive_name(target, version)
        write_archive(path, members, executable)
        verify_archive(path, members, executable, target)
        print(f"Verified {path.name}")
    (dist / f"lwpt-{version}-checksums.txt").write_text(checksums(dist, version), encoding="ascii")
    verify_distribution(dist, version)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version")
    parser.add_argument("revision")
    args = parser.parse_args()
    package(Path("artifacts"), Path("dist"), args.version, args.revision)

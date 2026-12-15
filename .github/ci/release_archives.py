"""Build and independently inspect the six archives before uploading them."""

import argparse
import hashlib
import io
from pathlib import Path
import re
import posixpath
import tarfile
from urllib.parse import quote, unquote, urlsplit
import zipfile

from release_images import identify
from targets import TARGETS, matrices


ROOT = Path(__file__).resolve().parents[2]
DOCUMENTS = (
    "README.md", "CONTEXT.md", "CONTRIBUTING.md", "AGENTS.md", "llms.txt",
    "docs/contributor/quick-start.md", "docs/contributor/architecture.md",
    "docs/user/build-system.md", "docs/user/consumer-guide.md",
)
# Recognise single-line inline links (including titles) and reference
# definitions. Fail on unsupported destinations instead of skipping them.
START = re.compile(r"\]\(|^ {0,3}\[[^]\n]+\]:[ \t]*", re.M)
DESTINATION = re.compile(r"""[ \t]*(?:<([^<>\n]+)>|((?:[^\s()<>]|\([^()\n]*\))+))"""
                         r"""(?:[ \t]+(?:"[^"]*"|'[^']*'|\([^()]*\)))?[ \t]*""")
REPO = "https://github.com/frostney/lwpt"
RAW = "https://raw.githubusercontent.com/frostney/lwpt"


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def lines(text):
    """Yield each source line and whether it belongs to a fenced code block."""
    fence = None
    for line in text.splitlines(keepends=True):
        if fence:
            if fence.fullmatch(line.strip()):
                fence = None
            yield line, True
        else:
            match = re.match(r"^ {0,3}(`{3,}|~{3,})", line)
            if match:
                marker = match[1]
                fence = re.compile(marker[0] + "{%d,}" % len(marker))
            yield line, bool(match)


def anchors(path):
    result = set()
    for line, code in lines(path.read_text(encoding="utf-8")):
        if code:
            continue
        result.update(re.findall(r'<a (?:id|name)="([^"]+)"', line))
        match = re.match(r"^ {0,3}#{1,6}\s+(.+?)\s*$", line)
        if match:
            heading = re.sub(r"\[([^]]+)\]\([^)]+\)", r"\1", match[1])
            base = re.sub(r"[^\w -]", "", heading.lower()).strip().replace(" ", "-")
            slug = base
            suffix = 0
            while slug in result:
                suffix += 1
                slug = f"{base}-{suffix}"
            result.add(slug)
    return result


def rewrite(text, name, resolve):
    result = []
    for line, code in lines(text):
        start = 0
        if not code:
            for marker in START.finditer(line):
                match = DESTINATION.match(line, marker.end())
                require(match and (line[match.end():].startswith(")") if marker[0] == "]("
                                   else not line[match.end():].strip()),
                        f"{name}: unsupported Markdown destination: {line.strip()}")
                left, right = match.span(1 if match[1] else 2)
                result.extend([line[start:left], resolve(line[left:right])])
                start = right
        result.append(line[start:])
    return "".join(result)


def documents(root, revision):
    """Keep bundled links local. Pin other project links to the release commit."""
    require(re.fullmatch(r"[a-f0-9]{40}", revision), "expected the release commit SHA")
    root = root.resolve()
    result = {}

    def resolve(link):
        parts = urlsplit(link)
        if parts.scheme or parts.netloc:
            for prefix in (f"{RAW}/main/", f"{REPO}/blob/main/", f"{REPO}/tree/main/"):
                if link.startswith(prefix):
                    dest = (root / unquote(urlsplit(link[len(prefix):]).path)).resolve()
                    break
            else:
                require(parts.scheme == "https" and parts.hostname
                        and not any(char.isspace() for char in link) and parts.port != 0,
                        f"{name}: unsupported external URL {link}")
                return link
        else:
            dest = (source.parent / unquote(parts.path)).resolve() if parts.path else source
        path = dest.relative_to(root).as_posix()
        require(dest.exists(), f"{name}: missing target {link}")
        if parts.fragment:
            require(dest.is_file() and unquote(parts.fragment) in anchors(dest),
                    f"{name}: missing anchor {link}")
        suffix = parts._replace(scheme="", netloc="", path="").geturl()
        if path in DOCUMENTS:
            if not parts.path:
                return link
            return quote(posixpath.relpath(path, posixpath.dirname(name))) + suffix
        if link.startswith(f"{RAW}/main/"):
            return f"{RAW}/{revision}/{quote(path)}" + suffix
        kind = "tree" if dest.is_dir() else "blob"
        return f"{REPO}/{kind}/{revision}/{quote(path)}" + suffix

    for name in DOCUMENTS:
        source = root / name
        text = source.read_text(encoding="utf-8")
        require(text.strip(), f"empty document: {name}")
        result[name] = rewrite(text, name, resolve).encode("utf-8")
    return result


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

"""Verify the links used by the bundled Markdown and pin project links."""

from pathlib import Path
import posixpath
import re
import subprocess
from urllib.parse import quote, unquote, urlsplit


DOCUMENTS = (
    "README.md", "CONTEXT.md", "CONTRIBUTING.md", "AGENTS.md", "llms.txt",
    "docs/contributor/quick-start.md", "docs/contributor/architecture.md",
    "docs/user/build-system.md", "docs/user/consumer-guide.md",
)
# Single-line links and reference definitions in our documentation. Refuse
# unreadable destinations so a new syntax cannot skip the local file check.
START = re.compile(r"\]\(|^(?: {0,3}>[ \t]?)* {0,3}\[[^]\n]+\]:[ \t]*"
                   r"|<(?P<auto>[a-zA-Z][a-zA-Z0-9+.-]*://[^>\s]+)>"
                   r"""|(?:href|src)\s*=\s*(?:["'](?P<html>[^"']+)["']|(?P<unquoted>[^\s"'`<>]+))"""
                   r"""|(?P<bare>\bhttps?://[^\s<>"'`]*)""", re.I)
CODE = re.compile(r"(?<!`)(`+)(?!`).*?(?<!`)\1(?!`)")
DESTINATION = re.compile(r"""[ \t]*(?:<([^<>\n]+)>|((?:[^\s()<>]|\([^()\n]*\))+))"""
                         r"""(?:[ \t]+(?:"[^"]*"|'[^']*'|\([^()]*\)))?[ \t]*""")
REPO = "https://github.com/frostney/lwpt"
RAW = "https://raw.githubusercontent.com/frostney/lwpt"


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def lines(text):
    """Preserve offsets for rewriting links outside code examples."""
    fence = None
    for line in text.splitlines(keepends=True):
        content = re.sub(r"^(?: {0,3}>[ \t]?)+", "", line)
        if fence:
            if fence.fullmatch(content.strip()):
                fence = None
            yield line, ""
        else:
            match = re.match(r"^ {0,3}(`{3,}|~{3,})", content)
            if match:
                marker = match[1]
                fence = re.compile(marker[0] + "{%d,}" % len(marker))
            yield line, "" if match else CODE.sub(lambda m: " " * len(m[0]), line)


def anchors(path):
    result = set()
    for line, visible in lines(path.read_text(encoding="utf-8")):
        if not visible.strip():
            continue
        result.update(re.findall(r'<a (?:id|name)="([^"]+)"', visible))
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
    for line, visible in lines(text):
        start = 0
        for marker in START.finditer(visible):
            if marker.start() < start:
                continue
            if marker["auto"] or marker["bare"]:
                link = marker["auto"] or marker["bare"]
                end = marker.end()
                if marker["bare"]:
                    link = link.rstrip(".,:;!?")
                    for left, right in (("(", ")"), ("[", "]")):
                        while link.endswith(right) and link.count(right) > link.count(left):
                            link = link[:-1]
                    end = marker.start() + len(link)
                    # Generated CLI help prints the registry's local default.
                    # This value is an example, not an external destination.
                    if link == "http://localhost:8080" and line[:marker.start()].endswith("default: "):
                        continue
                dest = resolve(link)
                if dest != link:
                    result.extend([line[start:marker.start()], f"[{link}]({dest})"])
                    start = end
                continue
            if marker["html"] or marker["unquoted"]:
                left, right = marker.span("html" if marker["html"] else "unquoted")
            else:
                match = DESTINATION.match(line, marker.end())
                require(match and (line[match.end():].startswith(")") if marker[0] == "]("
                                   else not line[match.end():].strip()),
                        f"{name}: unsupported Markdown destination: {line.strip()}")
                left, right = match.span(1 if match[1] else 2)
            result.extend([line[start:left], resolve(line[left:right])])
            start = right
        result.append(line[start:])
    return "".join(result)


def project_path(parts, revision):
    """Separate repository file links from issues and release pages."""
    raw = parts.hostname == "raw.githubusercontent.com"
    if not raw and parts.hostname != "github.com":
        return None
    path = unquote(parts.path).lstrip("/")
    if not path.lower().startswith("frostney/lwpt/"):
        return None
    tail = path.split("/", 2)[2]
    if not raw:
        route, _, tail = tail.partition("/")
        if route not in ("blob", "tree", "raw"):
            return None
    for ref in ("main", "refs/heads/main", revision):
        if tail.startswith(ref + "/"):
            return tail[len(ref) + 1:]
    raise ValueError(f"unverified project revision: {parts.path}")


def validate_url(parts, name, link):
    host = parts.hostname or ""
    label = r"[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?"
    require(parts.scheme == "https" and parts.username is None
            and not parts.netloc.endswith(":") and parts.port != 0
            and (":" in host or all(re.fullmatch(label, item)
                                    for item in host.removesuffix(".").split(".")))
            and not re.search(r'[\s\x00-\x1f<>"\\`{}|^]', link),
            f"{name}: unsupported external URL {link}")


def documents(root: Path, revision):
    """Keep bundled links local. Pin other project links to the release commit."""
    require(re.fullmatch(r"[a-f0-9]{40}", revision), "expected the release commit SHA")
    root = root.resolve()
    result = {}
    tracked = None

    def resolve(link):
        nonlocal tracked
        require(not re.search(r"%(?![a-fA-F0-9]{2})", link),
                f"{name}: invalid percent escape in {link}")
        parts = urlsplit(link)
        if parts.scheme or parts.netloc:
            validate_url(parts, name, link)
            repository_path = project_path(parts, revision)
            if repository_path is None:
                return link
            dest = (root / repository_path).resolve()
        else:
            dest = (source.parent / unquote(parts.path)).resolve() if parts.path else source
        path = dest.relative_to(root).as_posix()
        require(dest.exists(), f"{name}: missing target {link}")
        if path not in DOCUMENTS:
            if tracked is None:
                # Include trees so links to directories work. The release
                # checkout also contains downloads and generated files.
                paths = subprocess.check_output(
                    ["git", "ls-tree", "--name-only", "--full-tree", "-rtz", revision],
                    cwd=root, timeout=30,
                )
                tracked = set(paths.decode("utf-8", "surrogateescape").split("\0"))
                tracked.add(".")
            require(path in tracked, f"{name}: missing from release commit: {link}")
        if parts.fragment:
            require(dest.is_file() and unquote(parts.fragment) in anchors(dest),
                    f"{name}: missing anchor {link}")
        suffix = parts._replace(scheme="", netloc="", path="").geturl()
        if path in DOCUMENTS:
            if not parts.path:
                return link
            return quote(posixpath.relpath(path, posixpath.dirname(name))) + suffix
        if parts.hostname == "raw.githubusercontent.com":
            return f"{RAW}/{revision}/{quote(path)}" + suffix
        kind = "tree" if dest.is_dir() else "blob"
        return f"{REPO}/{kind}/{revision}/{quote(path)}" + suffix

    for name in DOCUMENTS:
        source = root / name
        text = source.read_text(encoding="utf-8")
        require(text.strip(), f"empty document: {name}")
        result[name] = rewrite(text, name, resolve).encode("utf-8")
    return result

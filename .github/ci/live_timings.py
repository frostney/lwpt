"""Summarize live operations in the Intel job without replaying test output."""

import json
from pathlib import Path
import re
import sys


INSTALLS = {
    f"tests/e2e/Install{name}.E2E.Test.pas": name
    for name in ("GitHub", "GitLab", "Bitbucket", "Script")
}
TLS = "packages/httpclient/tests/e2e/TransportSecurityClientOptions.E2E.Test.pas"
SPAN = re.compile(rb"^TIMING live_ms=(\d{1,12})\s*$")
# This case alone in the mixed TLS suite uses the public network.
TLS_CASE = re.compile(
    rb"TransportSecurity: client options E2E .*? live: anchors-only "
    rb"ignores the system store, system-plus-anchors keeps it \((\d{1,12}) ms\)"
)
TLS_DISABLED = b"[skip] LWPT_ENABLE_NETWORK=1 not set; live trust-mode check skipped"


def live_operations(report):
    if report.get("schema") != "lwpt.test-report" or report.get("version") != 1:
        raise ValueError("expected a v1 test report")
    session = report.get("session")
    if not isinstance(session, str) or not re.fullmatch(r"s-[a-z0-9-]+", session):
        raise ValueError("unexpected test session")
    directory = Path(".lwpt/sessions") / session / "logs"
    cwd = Path.cwd().resolve()
    for job in report["jobs"]:
        source = job["path"]
        if source not in INSTALLS and source != TLS:
            continue
        name = INSTALLS.get(source, "TLS")
        samples = []
        if job.get("log"):
            path = Path(job["log"])
            # Custom session roots produce absolute references. Never use the
            # report to choose a directory outside the CI session tree.
            if (path.is_absolute() and path.suffix == ".log"
                    and path.parent.parts[-2:] == (session, "logs")):
                yield name, samples
                continue
            if (path.parent != directory or path.suffix != ".log"
                    or path.resolve() != cwd / path or not path.is_file()):
                raise ValueError(f"invalid session log for {name}")
            pattern = TLS_CASE if source == TLS else SPAN
            disabled = False
            with path.open("rb") as stream:
                for line in stream:
                    if source == TLS and TLS_DISABLED in line:
                        disabled = True
                    match = pattern.search(line)
                    if match:
                        samples.append(int(match[1]))
            if disabled:
                samples.clear()
        yield name, samples


def main(path):
    report = json.loads(Path(path).read_text(encoding="utf-8"))
    for name, samples in live_operations(report):
        total = sum(samples) if samples else "unavailable"
        print(f"TIMING live {name} operations={len(samples)} elapsed_ms={total}")


if __name__ == "__main__":
    main(sys.argv[1])

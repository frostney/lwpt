"""Require each discovered test to belong to exactly one execution group."""

import json
import subprocess
import sys


def select(binary, selectors, expected_count=None):
    output = subprocess.check_output(
        [binary, "test", "--list", "--json", *selectors], timeout=60
    )
    response = json.loads(output)
    if (not isinstance(response, dict)
            or response.get("schema") != "lwpt.selection"
            or type(response.get("version")) is not int
            or response["version"] != 1
            or response.get("kind") != "test"):
        raise ValueError("expected a version 1 test selection")
    paths = response["programs"]
    if (not isinstance(paths, list) or not all(isinstance(p, str) and p for p in paths)
            or len(paths) != len(set(paths))):
        raise ValueError("expected a list of distinct test paths")
    total = response["discovered"]
    if type(total) is not int or total < len(paths):
        raise ValueError("invalid discovery count")
    if not selectors and total != len(paths):
        raise ValueError("incomplete unfiltered test listing")
    if expected_count is not None and total != expected_count:
        raise ValueError("discovery count changed between test listings")
    return set(paths)


def check(all_tests, ordinary, e2e):
    problems = []
    for reason, paths in (
        ("missing from both groups", all_tests - ordinary - e2e),
        ("selected by both groups", ordinary & e2e),
        ("absent from discovery", (ordinary | e2e) - all_tests),
    ):
        for path in sorted(paths):
            problems.append(f"{reason}: {path!r}")
    if problems:
        raise ValueError("\n".join(problems))
    if not ordinary or not e2e:
        raise ValueError("expected at least one program in each CI group")
    print(f"Covered {len(all_tests)} tests exactly once "
          f"({len(ordinary)} ordinary, {len(e2e)} E2E)")


def main(binary, *selectors):
    split = selectors.index("--")
    if not split or split == len(selectors) - 1:
        raise ValueError("each CI group needs a selector")
    discovered = select(binary, [])
    ordinary = select(binary, selectors[:split], len(discovered))
    end = selectors.index("--priority") if "--priority" in selectors else len(selectors)
    hints = selectors[end:]
    if end <= split + 1 or len(hints) % 2 or any(flag != "--priority" for flag in hints[::2]):
        raise ValueError("expected E2E selectors followed by priority paths")
    e2e = select(binary, selectors[split + 1:end], len(discovered))
    check(discovered, ordinary, e2e)
    for path in hints[1::2]:
        if path not in e2e:
            raise ValueError(f"priority path absent from E2E selection: {path!r}")


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except (ValueError, KeyError, OSError, subprocess.SubprocessError) as error:
        sys.exit(f"Test group check failed: {error}")

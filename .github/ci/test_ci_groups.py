"""Exercise the commands CI uses for discovery, execution and diagnosis."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import check_groups


CI = Path(__file__).resolve().parent
FUTURE = "tests/flat/Future.Test.pas"
SUITE = "source/A.Test.pas"
LIVE = "tests/e2e/B.Test.pas"


class GroupCheckTest(unittest.TestCase):
    def test_reports_all_partition_errors_with_paths(self):
        with self.assertRaises(ValueError) as error:
            check_groups.check({SUITE, LIVE, FUTURE}, {SUITE, LIVE}, {LIVE, "unknown"})
        self.assertEqual(str(error.exception).splitlines(), [
            f"missing from both groups: {FUTURE!r}",
            f"selected by both groups: {LIVE!r}",
            "absent from discovery: 'unknown'",
        ])

    def test_rejects_empty_job(self):
        with self.assertRaisesRegex(ValueError, "each CI group"):
            check_groups.check({SUITE}, {SUITE}, set())

    def test_rejects_different_inputs_between_queries(self):
        changed = dict(schema="lwpt.selection", version=1, kind="test",
                       programs=[SUITE], discovered=3)
        with patch("subprocess.check_output", return_value=json.dumps(changed)):
            with self.assertRaisesRegex(ValueError, "count changed"):
                check_groups.select("unused", ["source/*"], 2)
        with self.assertRaisesRegex(ValueError, "needs a selector"):
            check_groups.main("unused", "--", "tests/*")

    def test_rejects_invalid_listings(self):
        valid = dict(schema="lwpt.selection", version=1, kind="test",
                     programs=[SUITE, LIVE], discovered=2)
        for change in (dict(schema="unknown"), dict(kind="build"), dict(version=2),
                       dict(version=True), dict(programs=[SUITE, SUITE]),
                       dict(programs=[None]), dict(programs="path"),
                       dict(discovered=3), dict(discovered=-1)):
            with self.subTest(change=change), patch(
                "subprocess.check_output", return_value=json.dumps({**valid, **change})
            ):
                with self.assertRaises(ValueError):
                    check_groups.select("unused", [])


class GroupScriptTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        folder = self.root / ".github/ci"
        folder.mkdir(parents=True)
        for name in ("check_groups.py", "test-groups.sh", "scheduling-diagnostic.sh"):
            shutil.copy2(CI / name, folder)
        (self.root / "build").mkdir()
        # A literal glob must reach the toolkit, even with matching files.
        for path in (SUITE, LIVE):
            (self.root / path).parent.mkdir(parents=True)
            (self.root / path).touch()
        for name in ("lwpt", "lwpt.exe"):
            binary = self.root / "build" / name
            binary.write_text(r'''#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
with open("commands", "a") as log:
    print(json.dumps([os.path.basename(sys.argv[0]), *args]), file=log)
if "--list" in args:
    paths = ["source/A.Test.pas", "tests/e2e/B.Test.pas",
             "tests/e2e/RegistryMirror.E2E.Test.pas",
             "tests/e2e/RegistryPublishHostile.E2E.Test.pas"]
    if os.getenv("RENAME_TEST"):
        paths[-1] = "tests/e2e/Renamed.Test.pas"
    if os.getenv("UNCOVERED_PATH"):
        paths.append(os.environ["UNCOVERED_PATH"])
    total = len(paths)
    if len(args) > 3:
        paths = paths[1:4] if any("/e2e/" in pattern for pattern in args) else paths[:1]
    print(json.dumps(dict(schema="lwpt.selection", version=1, kind="test",
                          programs=paths, discovered=total)))
sys.exit(int(os.getenv("FAIL_GROUP", "0")))
''', encoding="utf-8")
            binary.chmod(0o755)

    def invoke(self, group, system="Linux", expected=0):
        command = ["bash", ".github/ci/test-groups.sh", group]
        env = {**os.environ, "RUNNER_OS": system, "FAIL_GROUP": str(expected)}
        if group == "diagnostic":
            command = [".github/ci/scheduling-diagnostic.sh"]
            env.update({
                "RUNNER_TEMP": str(self.root),
                "LWPT_SCHEDULING_DIAGNOSTIC_SCOPE": "default",
                "LWPT_SCHEDULING_DIAGNOSTIC_POLL_SECONDS": "0.1",
                "LWPT_SCHEDULING_DIAGNOSTIC_POLL_COUNT": "100",
            })
        result = subprocess.run(
            command, cwd=self.root, env=env,
            text=True, capture_output=True, timeout=15,
        )
        self.assertEqual(result.returncode, expected, result.stderr)
        log = self.root / "commands"
        lines = log.read_text(encoding="utf-8").splitlines()
        log.unlink()
        return [json.loads(line) for line in lines]

    def test_missing_program_fails_the_check_command(self):
        result = subprocess.run(
            ["bash", ".github/ci/test-groups.sh", "check"], cwd=self.root,
            env={**os.environ, "RUNNER_OS": "Linux", "UNCOVERED_PATH": FUTURE},
            text=True, capture_output=True, timeout=15,
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn(f"missing from both groups: {FUTURE!r}", result.stderr)

    def test_renamed_priority_fails_the_check_command(self):
        result = subprocess.run(
            ["bash", ".github/ci/test-groups.sh", "check"], cwd=self.root,
            env={**os.environ, "RUNNER_OS": "Linux", "RENAME_TEST": "1"},
            text=True, capture_output=True, timeout=15,
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("priority path absent from E2E selection", result.stderr)
        self.assertIn("RegistryPublishHostile.E2E.Test.pas", result.stderr)

    def test_checked_selectors_are_executed_verbatim(self):
        all_tests, ordinary, e2e = self.invoke("check")
        self.assertEqual(all_tests, ["lwpt", "test", "--list", "--json"])
        self.assertEqual(ordinary[4:], [
            "source/*.Test.pas", "packages/*/source/*.Test.pas",
            "tests/integration/*.Test.pas",
        ])
        self.assertEqual(e2e[4:], [
            "tests/e2e/*.Test.pas", "packages/*/tests/e2e/*.Test.pas",
        ])
        for name, listing in (("ordinary", ordinary), ("e2e", e2e)):
            self.assertEqual(listing[:4], all_tests)
            for system, tool in (("Linux", "lwpt"), ("Windows", "lwpt.exe")):
                command, = self.invoke(name, system)
                expected = [tool, "test", *listing[4:], "--bail=0"]
                self.assertEqual(command[:len(expected)], expected)
                hints = command[len(expected):]
                if name == "ordinary":
                    self.assertEqual(hints, [])
                    continue
                self.assertEqual(hints, [
                    "--priority", "tests/e2e/RegistryMirror.E2E.Test.pas",
                    "--priority", "tests/e2e/RegistryPublishHostile.E2E.Test.pas",
                ])

    def test_diagnostic_runs_the_ordinary_group_then_two_repetitions(self):
        ordinary, = self.invoke("ordinary")
        flags = ["--jobs=1", "--bail=1", "--verbose"]
        focused = ["lwpt", "test", "tests/integration/TestScheduling.Test.pas", *flags]
        full = [*ordinary[:-1], *flags]
        self.assertEqual(self.invoke("diagnostic"), [full, focused, focused])
        self.assertEqual(self.invoke("diagnostic", expected=17), [full])

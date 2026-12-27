"""Exercise the check of published downloads against a local release."""

from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock

import published_download as published
from release_archives import (archive_name, base_name, binary_name, checksums, checksums_name,
                              write_archive)
from targets import TARGETS


TAG = "1.2.3"


class PublishedDownload(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        self.release = self.root / TAG
        self.release.mkdir()
        for target in TARGETS:
            name = f"{base_name(target, TAG)}/{binary_name(target)}"
            write_archive(self.release / archive_name(target, TAG),
                          {name: target.name.encode()}, name)
        self.manifest = self.release / checksums_name(TAG)
        self.manifest.write_text(checksums(self.release, TAG), encoding="ascii")

    def check(self, target, tag=TAG):
        """Run the check and return the bytes of the program it would try."""
        tried = []
        with mock.patch.object(published, "starter", side_effect=lambda *args:
                               tried.append((args[0], args[1].read_bytes(), args[2]))):
            published.check(self.root.as_uri(), target, tag)
        return tried

    def test_tries_the_program_of_each_archive(self):
        for target in TARGETS:
            with self.subTest(target.name):
                self.assertEqual(self.check(target), [(target, target.name.encode(), TAG)])

    def test_a_tag_with_a_leading_v_keeps_it_only_in_the_address(self):
        self.release.rename(self.root / f"v{TAG}")
        target = TARGETS[0]
        self.assertEqual(self.check(target, f"v{TAG}"), [(target, target.name.encode(), TAG)])

    def test_refuses_an_archive_that_does_not_match_its_checksum(self):
        target = TARGETS[0]
        path = self.release / archive_name(target, TAG)
        path.write_bytes(path.read_bytes() + b"\0")
        with self.assertRaisesRegex(Exception, f"incorrect checksum: {path.name}"):
            self.check(target)

    def test_refuses_a_missing_or_repeated_checksum(self):
        target = TARGETS[0]
        lines = self.manifest.read_text(encoding="ascii").splitlines(keepends=True)
        own = [line for line in lines if archive_name(target, TAG) in line]
        for content in ([line for line in lines if line not in own], lines + own):
            self.manifest.write_text("".join(content), encoding="ascii")
            with self.assertRaisesRegex(Exception, "expected one checksum"):
                self.check(target)

    def test_fails_when_the_release_has_no_such_archive(self):
        target = TARGETS[0]
        (self.release / archive_name(target, TAG)).unlink()
        with self.assertRaises(subprocess.CalledProcessError):
            self.check(target)


if __name__ == "__main__":
    unittest.main()

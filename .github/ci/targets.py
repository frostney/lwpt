"""The release matrix and its matching native test jobs."""

from dataclasses import dataclass
import json
import os


@dataclass(frozen=True)
class Target:
    name: str
    display: str
    runner: str
    installer: str
    bootstrap: bool = False

    @property
    def windows(self):
        return self.name.split("-")[1] in ("win32", "win64")

    def build_job(self):
        cpu, system = self.name.split("-")
        job = dict(target=self.name, cpu=cpu, os=system, display=self.display)
        if self.name == "aarch64-darwin":
            job["native"] = True
        return job

    def test_job(self, diagnostic):
        job = {"target": self.name, "runner": self.runner, "fpc-install": self.installer}
        if self.bootstrap and not diagnostic:
            job["bootstrap-check"] = True
        return job


TARGETS = (
    Target("aarch64-darwin", "macos-arm64", "macos-latest", "macos", True),
    Target("x86_64-darwin", "macos-x64", "macos-15-intel", "macos"),
    Target("x86_64-linux", "linux-x64", "ubuntu-latest", "apt"),
    Target("aarch64-linux", "linux-arm64", "ubuntu-24.04-arm", "apt"),
    Target("x86_64-win64", "windows-x64", "windows-latest", "official", True),
    Target("i386-win32", "windows-x86", "windows-latest", "official"),
)


def matrices(diagnostic=""):
    if len(TARGETS) != 6 or len({t.name for t in TARGETS}) != 6 or len({t.display for t in TARGETS}) != 6:
        raise ValueError("expected six distinct build targets and archive names")
    selected = [t for t in TARGETS if not diagnostic or t.name == diagnostic]
    if not selected:
        raise ValueError(f"unsupported diagnostic target: {diagnostic}")
    return {
        "build-matrix": {"include": [t.build_job() for t in selected]},
        "test-matrix": {"include": [t.test_job(diagnostic) for t in selected]},
        "diagnostic": bool(diagnostic),
    }


if __name__ == "__main__":
    for key, value in matrices(os.environ.get("DIAGNOSTIC_TARGET", "")).items():
        print(f"{key}={json.dumps(value, separators=(',', ':'))}")

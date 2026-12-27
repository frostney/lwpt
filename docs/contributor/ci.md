# CI

Nine GitHub Actions workflows build and test the toolkit, publish releases
and documentation, update dependencies and refresh skills. Workflows that
execute pull-request code have read-only permissions. Delivery itself (waiting
for CI, converging review, merging, and verifying integration) belongs to the
known-good-route skills under [`ORCHESTRATION.md`](../../ORCHESTRATION.md), per
[ADR-0046](../adr/0046-skill-owned-delivery.md).

| Workflow | Trigger | Purpose |
|----------|---------|---------|
| `pages.yml` | All PRs, pushes to `main` that change site inputs, manual dispatch | Check repository links on every PR. Changes to the website, docs, README, toolkit constants or workflow build the [static site](tooling.md#documentation-site). Only `main` deploys it. |
| `toolchain.yml` | `workflow_call` (reusable), `workflow_dispatch`, weekly `schedule` | Build + cache the cross-FPC toolchain |
| `ci.yml` | `pull_request`, `push` to `main`, `workflow_dispatch`, `workflow_call` | Full native matrix on every PR and every `main` commit, or on any dispatched ref; `diagnostic.yml` calls it for one slice |
| `diagnostic.yml` | `workflow_dispatch` | One allow-listed `ci.yml` target/selector slice for remediation; never evidence |
| `release.yml` | tag push (`v?N.N.N`, `v?N.N.N-*`) | Cross-build → protected approval → package → publish GitHub Release |
| `published-downloads.yml` | `workflow_call`, `workflow_dispatch` | Try each archive of a published release on its own system; `release.yml` calls it after publishing |
| `delphi-native.yml` | `workflow_dispatch` | Optional Delphi 12+ Win64 smoke on a licensed self-hosted runner; never a required gate |
| `lwpt-update.yml` | `workflow_call`, manual | Update git-host dependencies and open or refresh one bot-owned pull request |
| `update-project-skills.yml` | weekly `schedule`, `workflow_dispatch` | Refresh every locked project skill and open or update one draft pull request; never merges |

Trigger split:

- **Every PR runs the full matrix.** `ci.yml` runs on every PR, including
  native stacked PRs whose base is another branch, and its
  `delivery-admission` job is the merge gate. A superseded push cancels the
  older run.
- **A push to `main` runs it again** on the squash commit, as the delivery's
  integration evidence. Rapid main pushes cancel older integrated-main runs.
- **Dispatch** runs the same full matrix on any ref and is never cancelled.
  `diagnostic.yml` runs one allow-listed native target and test scope.
- **`release.yml` owns tag pushes** — `ci.yml` does not trigger on tags, so a tagged commit goes through a single cross-build pipeline (the release one) rather than two.

Repository rules make these contracts enforceable. The desired main ruleset is
versioned at `.github/rulesets/protect-main.json`: it allows only squash merges,
requires resolved review threads, and requires the `delivery-admission` job
from GitHub Actions integration ID `15368`. It does not require branches to be
up to date with `main`. The integration binding means a same-named status or check from
another user or app cannot satisfy the rule:

```sh
gh api --method PUT repos/frostney/lwpt/rulesets/18086289 \
  --input .github/rulesets/protect-main.json
```

A separate release-tag ruleset (`Protect Release Tags`) applies its creation,
update, and deletion rules to SemVer tags; the maintainer (user `554648`) is
its only bypass actor, with `bypass_mode: always` on all three rules, so the
maintainer can create, move, or delete a release tag and nobody else can. The
protected `release` environment owns the approval gate between successful
builds and publication: it requires review by `frostney`, and repository
admins can bypass it (`can_admins_bypass: true`).

## Workflows

### LWPT dependency updater

Consumers can schedule ADR-0039's Dependabot-equivalent without copying its
update and pull-request logic:

```yaml
name: lwpt-update

on:
  schedule:
    - cron: '17 6 * * 1'
  workflow_dispatch:

jobs:
  update:
    uses: frostney/lwpt/.github/workflows/lwpt-update.yml@main
    permissions:
      contents: write
      pull-requests: write
```

The job tries `build/lwpt` first, then `lwpt` on `PATH`. It selects the
first executable for which `outdated --help` succeeds. Only if neither
passes that check does it bootstrap `lwpt-ref` from source.

Without an LWPT binary on the runner, the updater installs FPC and builds one.
That gives an install hook the RTL, FCL and OpenSSL units and InstantFPC. A hook
that needs another FPC package, such as `fp-units-db`, has to install it
itself.

The updater checks the [`outdated --json` report header](../user/consumer-guide.md#check-for-newer-dependencies-in-automation).
A missing, partial or unknown header stops
the job before it edits the manifest. It does not try a second executable.
Check the local binary first if setting `lwpt-ref` appears to have no effect.
The job exits without a branch when everything is current and runs
`lwpt update` when it finds a `newer` or `major` entry.

The updater stages `lwpt.toml`, `lwpt.lock`, the compiler response file,
its active `.lwpt/variants/` generation and the modules and archives
directories. It respects `[lwpt]` overrides for `cfg-file`, `modules-dir`
and `archives-dir`. The updater and its tests use Python 3.15.3 to read
TOML 1.1 manifests, including multiline inline tables. Use dedicated
project-relative paths without links, home expansion or parent traversal.
After staging, the updater exports the Git index to a new directory and
runs `lwpt install --frozen` there with an empty home and cache. Install
hooks also run in that copy. A missing generation, ignored dependency
file or unsupported layout stops publication.

The fixed `lwpt/update-dependencies` branch is bot-owned and replaced with
`--force-with-lease`; do not put manual commits on it.

The pull-request body records the constraint, locked version, latest tag, and
status for every update. GitHub release titles are escaped and the first 40
lines of release notes are placed in a dynamically sized plain-text fence, so
upstream Markdown, HTML, issue-closing text, and mentions remain inert. GitLab,
Bitbucket, and custom-host entries are named but direct the reader to that host
for release notes.

By default the job authenticates with the caller's `GITHUB_TOKEN`. GitHub puts
the resulting pull-request checks in an approval-required state. Consumers that
want CI to start without that approval can pass a GitHub App installation token
or personal access token:

```yaml
jobs:
  update:
    uses: frostney/lwpt/.github/workflows/lwpt-update.yml@main
    permissions:
      contents: write
      pull-requests: write
    secrets:
      update_token: ${{ secrets.LWPT_UPDATE_TOKEN }}
```

Optional inputs change `working-directory`, the bot `branch-name`, `pr-title`,
or the bootstrapped `lwpt-ref`. Concurrent runs targeting the same repository
and branch serialize rather than racing the fixed update branch.

### Dispatch and diagnostics

Both workflows accept `workflow_dispatch` on any ref; dispatch already requires
write access. Every job checks out the run's own head SHA, so a run is
evidence for exactly that commit.

```sh
gh workflow run ci.yml --ref <ref>
gh workflow run diagnostic.yml --ref <ref> \
  -f diagnostic_target=<target> -f diagnostic_selector=<selector>
```

A `ci.yml` dispatch runs the full six-target build and native test matrix,
exactly as on a PR or a push to `main`, and concurrent pushes never cancel it.
This is how
[`git-workflow`'s coverage sampler](../../.agents/skills/git-workflow/SKILL.md#coverage-sampler)
fills in `main` commits whose push runs were superseded. The run name shows
the event and ref (`CI / workflow_dispatch / <ref>`).

`diagnostic.yml` calls `ci.yml` for one slice. Its runs belong to the
Diagnostic workflow and its checks are named `diagnose / <job>`, so a slice can
never satisfy the required `delivery-admission` check or count as a `ci.yml`
run on `main`.
A diagnostic runs one allow-listed native remediation slice and is never
merge evidence. The surface covers Windows x86_64/i386 ordinary, E2E, and TLS
slices, plus ARM- and Intel-Darwin scheduling slices that run only
`TestScheduling.Test.pas` with a 150-second ceiling. ARM-Darwin captures the
active case and process state for
[issue #278](https://github.com/frostney/lwpt/issues/278). The focused Intel
inventory remained healthy past the earlier 90-second boundary in
[issue #260](https://github.com/frostney/lwpt/issues/260).
The x86_64 Linux scheduling slice runs the same test with a 90-second ceiling.
When isolation changes the Intel-Darwin symptom, that target can run its
ordinary project paths with a seven-minute ceiling. Both Darwin targets capture
a native process sample on timeout; Linux records the active test case and
captures `/proc` process and thread status, wait channels, syscalls, stacks, and
file descriptors. Target and selector combinations are allow-listed as pairs:
Windows-only selectors cannot silently run on Darwin or Linux, and the
scheduling probe cannot run on Windows. A diagnostic accepts no shell command,
its run name is `Diagnostic / <ref> / <target>/<selector>`, and a later
diagnostic on the same ref cancels the prior run. The scheduling probe lives at
`.github/ci/scheduling-diagnostic.sh`.

### `toolchain.yml` — cross-FPC toolchain build

Runs on `macos-latest`. Seeds native `aarch64-darwin` from the pinned FPC 3.2.2 bottle, then builds the cross-compilation toolchain and FPC packages slice needed for the non-native build targets:

| Target | CPU | OS |
| --- | --- | --- |
| `aarch64-darwin` | `aarch64` | `darwin` (native Homebrew-seeded units on macos-arm64) |
| `x86_64-darwin` | `x86_64` | `darwin` |
| `x86_64-linux` | `x86_64` | `linux` |
| `aarch64-linux` | `aarch64` | `linux` |
| `x86_64-win64` | `x86_64` | `win64` |
| `i386-win32` | `i386` | `win32` |

The build steps:

1. Install and exercise the same verified FPC bottle as the native macOS test job. Verify the matching source, Linux startup patch, binutils and cross libraries against the SHA-256 values in [fetch-cross-inputs.sh](../../.github/ci/fetch-cross-inputs.sh) before extracting them.
2. Build GNU binutils 2.44 for the two Linux targets (`x86_64-linux`, `aarch64-linux`).
3. Seed the native units and host tools in the cache prefix. The verified cross libraries supply Ubuntu 22.04 amd64 and Ubuntu 18.04 aarch64 link inputs.
4. Compile soft-float units (`softfpu`, `ufloatx80`, `sfpux80`) for the native RTL.
5. Build cross-compilers `ppcrossx64` (x86_64 → for x86_64-darwin and x86_64-linux) and `ppcross386` (i386 → for i386-win32) by compiling `pp.pas` directly with the native `ppca64`.
6. Build the per-target RTL and package units for cross-compilation, including `rtl-objpas`, `rtl-generics`, `fcl-process`, `paszlib` and the platform socket units. The [cross build](../../.github/ci/compile-target.sh) also uses matching source trees for `fcl-passrc` (the lint parser), `fcl-base`, `fcl-net` and `openssl`. Native `aarch64-darwin` uses Homebrew's package layout, including `hash/crc.ppu` and `rtl-extra/sockets.ppu`.
7. Save the lot — `fpc-cross/`, `cross-binutils/`, `cross-libs/` — under the cache key `lwpt-fpc-cross-<fpc>-macos-arm64-<sdk>-<recipe>`.

The whole job is `if: steps.cache-check.outputs.cache-hit != 'true'`-gated. On a cache hit, the workflow exits in seconds with `Toolchain already cached — nothing to build.`.

### `ci.yml` — build + test

The [test group script](../../.github/ci/test-groups.sh) owns both sets
of selectors. Run `bash .github/ci/test-groups.sh check` after adding a
test. This uses `lwpt test --list --json` to compare both groups with
unfiltered discovery and reports each missing or overlapping path. The
native job checks that partition before executing the groups. The existing
inventory pass checks the compiled suite and case registrations separately.

The same script supplies `--priority` hints only for the parallel E2E
group. The mirror and publication failure tests took longest in recent
runs. Giving many long tests priority also delayed the first failure in
a short test. Keep the list short and compare runs of the same selection
with and without hints. Check time to first failure, total runner time
and time to the last required check. Remove the hints if the timing
benefit disappears. The ordinary group, inventory, single-worker
diagnostics and worker limits are unchanged.

**Build stage** (`macos-latest`, six-target matrix): restores the cached toolchain via the `toolchain.outputs.cache-key` value, invokes the matched cross-FPC against `source/lwpt.pas` with the `-Fu` / `-Fi` paths LWPT needs (`source/`, `packages/httpclient/source/`, `packages/cli/source/`, `packages/semver/source/`, `packages/toml/source/`, `packages/testing/source/`, plus the target's FPC packages slice, including `paszlib` for `ZStream`). Release flags `-O4 -dPRODUCTION -Xs -CX -XX -B` mirror `TLWPTFPCCompilerDriver.BuildArguments`' release translation. The resulting `lwpt` binary (or `lwpt.exe` for Windows targets) is `llvm-strip`-ped and uploaded as `lwpt-<target>`.

**Test stage** (per-platform native runners, six-target matrix → five runners):

| Target | Runner |
| --- | --- |
| `aarch64-darwin` | `macos-latest` |
| `x86_64-darwin` | `macos-15-intel` |
| `x86_64-linux` | `ubuntu-latest` |
| `aarch64-linux` | `ubuntu-24.04-arm` |
| `x86_64-win64` | `windows-latest` |
| `i386-win32` | `windows-latest` |

The two macOS jobs run [install-macos-fpc.sh](../../.github/ci/install-macos-fpc.sh).
It downloads a pinned Homebrew bottle for the requested CPU, verifies its SHA-256
before extraction, regenerates the configuration in a private prefix and checks
the compiler version and target. Both FPC and InstantFPC must compile and run a
native program before the job puts the compiler on the path. To update the pins,
use the bottle digests in the [pinned Homebrew formula](https://github.com/Homebrew/homebrew-core/blob/94c30bd1ad2d70aee21702e42d84ec7519a277c8/Formula/f/fpc.rb)
as a guide and run both macOS jobs with the new digests.

The [Intel macOS test budget](#intel-macos-test-budget) is 40 minutes and the
[Windows test budget](#windows-test-budget) is 30. Other target jobs retain
20 minutes. Every target runs the same ordinary
and end-to-end groups.

Each runner installs FPC natively (the pinned macOS bottle, `apt`, or the pinned official Windows distribution through `.github/ci/install-windows-fpc.sh <target>`), then the `aarch64-darwin` leg runs a cold `bootstrap.sh` build with native FPC and the `x86_64-win64` leg runs a one-off `bootstrap.bat` cold-build smoke through both the direct-`fpc` fallback and the InstantFPC path, rebuilds LWPT twice with the InstantFPC-bootstrapped `build\lwpt.exe` (each rebuild replaces the running image), and deletes `build/` again so the rest of the stage still validates the downloaded cross-built artefact. The Windows installer verifies the download's SHA-256 and retries only the download. Tests themselves are never retried. After setup, every runner downloads the cross-built `lwpt` binary and runs the full pipeline:

1. **Check the CLI and its archive.** Run `lwpt --help`. In the full matrix, [package the candidate](../../.github/ci/packaged_starter.py) using the release writer, verify the executable and documents, then extract it on its target. Check the version, scaffold and install `hello`, then compile it with plain FPC and with the extracted LWPT. Each starter must have the target architecture and print `hello from hello`. The diagnostic route skips packaging.
2. **`lwpt install --frozen`** — the committed lockfile matches the committed trees, and every local and workspace module still matches the snapshot re-derived from its source. It runs *before* the plain install, so regeneration cannot mask lock drift. On Windows this verifies a POSIX-written lockfile on a CRLF-defaulting, word-sorting host.
3. **`lwpt install`** — workspace discovery and installation of filtered module snapshots
4. **`lwpt test <ordinary paths> --bail=0`** — the repository's co-located and integration programs; compiles them via the runner's FPC (on Windows, the leg's compiler from the table below), runs them concurrently, and runs the full queue so one run reports every failing program (a first-failure bail hid independent intermittent failures behind separate reruns, #299)
5. **`lwpt test <E2E paths> --bail=0`** — with `LWPT_ENABLE_NETWORK=1` set in that step's environment, the repository's E2E programs run on every platform (Q23 decision: surface platform-specific HTTP / TLS / wire-format regressions that offline mocking misses)

The official FPC 3.2.2 Windows distribution's native compiler is i386, so both Windows legs install its `i386-win32` base and differ in the compiler that `LWPT_FPC` publishes for test programs:

| Leg | Test-program compiler (`LWPT_FPC`) | Units (`LWPT_FPC_UNIT_PATHS`) | Test programs run as |
| --- | --- | --- | --- |
| `x86_64-win64` | `ppcrossx64.exe` from the official `x86_64-win64` cross add-on | `units/x86_64-win64/` | 64-bit (`Target OS: Win64 for x64`) |
| `i386-win32` | the native i386 `fpc.exe` | `units/i386-win32/` | 32-bit (`Target OS: Win32 for i386`) |

Both installers are SHA-256-pinned. The setup script fails unless the selected compiler reports the leg's `-iTO -iTP` target, then compiles and runs a probe, so the setup log shows the compiler banner and the probe's pointer width. On the `x86_64-win64` leg the `bootstrap.bat` smoke uses the same `LWPT_FPC` and therefore builds a 64-bit `lwpt.exe`. The `fpc` and `instantfpc` on `PATH` remain the i386 host tools on both legs; they run host-side scripts, not test programs.

Per [Q22=b](../adr/0014-packages-extraction.md), the runner side compiles tests at runtime via `lwpt test` rather than pre-compiling them on the cross-build stage. This exercises the full LWPT pipeline natively — including the resolver, the per-target cfg emitter, FPC's per-platform `{$IFDEF}` paths, and installation of workspace snapshots on the runner's filesystem.

When a test step fails, the job uploads `registry-matrix-<target>`: the
scratch directory that [`RegistryMatrix.E2E.Test.pas`](../../tests/e2e/RegistryMatrix.E2E.Test.pas)
keeps for a failing case, holding its data directories, consumer projects,
and command log. The registries in it are loopback-only test registries with
throwaway keys.

**Registry container stage** (`registry-container`, `ubuntu-latest`, 20-minute
ceiling, full matrix only, skipped in diagnostic mode): downloads the
`lwpt-x86_64-linux` artefact and runs
[`.github/ci/registry-container/smoke.sh`](../../.github/ci/registry-container/smoke.sh)
`--binary build/lwpt`. The script packages the binary exactly like a release
archive, serves it on loopback, and builds the unchanged example image from
[`docs/examples/registry/`](../examples/registry/). It first proves that a
wrong SHA-256 pin fails the build. It then runs the registry as UID 10001 on
a read-only root file system with `registry.toml` exported and mounted
read-only, checks that the service account can modify neither the binary nor
the configuration, and waits for the image's health check. A token is issued
in the serving container, a `registry publish` from the runner commits while
the server runs, the record and archive are read back, and a graceful stop is
checked for exit status 0 within the stop timeout. The documented
reconfiguration procedure runs, a replacement container on the same volume
serves the same head, a key rotation in the serving container is followed by
a root-pinned publication, and the reverse-proxy example (nginx re-encrypting
to the registry) serves the same protocol. Every engine call goes through one
helper bounded by `timeout --foreground`, and the script itself runs under a
600-second `timeout` inside an 11-minute step. A separate bounded step,
`smoke.sh --collect`, then writes container logs, `docker inspect` output
including health history, and data-volume listings (never signing seeds or
tokens) even when the smoke was killed, and the job uploads them as
`registry-container-smoke` when a step failed. [`registry-deployment.md`](../user/registry-deployment.md) is the operator
guide.

**Native stage** (`native`, `ubuntu-latest`, 20-minute ceiling, skipped in
diagnostic mode) runs the repository-level checks that need only one platform,
then tests the bootstrapped dev-mode binary, which is built with range, stack
and assertion checks (`-Ct -Cr -Sa`) that the test legs' release binary lacks.
It deliberately uses the distro FPC, so a regression that only shows up with the
system FPC's slightly older RTL gets caught, and `bootstrap.sh` gets a cold
build:

1. Install FPC via `apt`, only the packages the job uses: the compiler, the FCL
   and OpenSSL units, and InstantFPC
2. `./bootstrap.sh` — cold build of `build/lwpt` from a fresh clone
3. `instantfpc -Fu./source -Fi./source scripts/update-test-inventory.pas --check` (the generated test-inventory documentation is current)
4. `./build/lwpt install --frozen`, then `./build/lwpt install`
5. `git status --porcelain` over `lwpt.lock`, `lwpt.cfg`, `.lwpt/modules/`, and `.lwpt/archives/` (the plain install changed no committed toolkit state; defense in depth for [#370](https://github.com/frostney/lwpt/issues/370))
6. `./build/lwpt format --check`
7. `./build/lwpt build` (manifest build-entry compile)
8. `bash .github/ci/test-groups.sh check` verifies complete, disjoint coverage. After setup succeeds, a failed check still leaves both test passes and the inventory check enabled.
9. `./build/lwpt test <ordinary paths> --bail=0`, then `./build/lwpt test <E2E paths> --bail=0` with `LWPT_ENABLE_NETWORK=1`, both spawning the checked binary
10. `./build/lwpt test --inventory` — both test passes verify registrations in report mode, which runs test bodies. Inventory-only mode exits before them, so per [issue #381](https://github.com/frostney/lwpt/issues/381) this pass lists every discovered program from the executables the earlier passes cached, compares each record with `tests/test-inventory.tsv`, and checks that the published JSON parses. It never touches the network.

**Docs stage** (`docs`, skipped in diagnostic mode) runs `markdownlint-cli2`
against the Markdown corpus, then the unit tests of the CI tooling under
`.github/ci/` and the workflow fixtures under `.github/tests/`.

**Admission** (`delivery-admission`) runs even when a dependency fails or is
skipped, and passes only when every other job succeeded. It is the ruleset's
single required check, so the ruleset names one stable context. In a
diagnostic slice it is skipped, and its check is named
`diagnose / delivery-admission`, which the ruleset does not accept.

Cache economics: the toolchain cache key (`lwpt-fpc-cross-<fpc>-macos-arm64-<sdk>-<recipe>`) has no branch component, and GitHub Actions lets PR runs restore caches created on the base branch — so PR runs hit the toolchain that `ci.yml` pushes to `main` keep warm, and the `toolchain` job is a seconds-long cache lookup. On eviction, the PR run rebuilds the toolchain (~30 min) into its own cache scope (not shared across PRs); a weekly `schedule` cron on `toolchain.yml` re-warms the default-branch copy so that window is bounded even when `main` is quiet.

#### Intel macOS test budget

The Intel job allows for a slow runner. In [#498](https://github.com/frostney/lwpt/issues/498),
standalone FPC was already slow before the tests started. The
[timed-out job](https://github.com/frostney/lwpt/actions/runs/49620653628/job/152816333507)
spent 80 seconds outside the ordinary step, from GitHub's job and step
timestamps. Its 101 completed programs took a median 3.40 times as long
as the same programs in a [full run](https://github.com/frostney/lwpt/actions/runs/49620653628/job/152832646824)
on the same revision and runner image.

For 150 programs (118 ordinary, 32 E2E), two complete
four-worker Intel jobs took
[375 + 218 seconds](https://github.com/frostney/lwpt/actions/runs/50687558634/job/156407756785)
and [448 + 212 seconds](https://github.com/frostney/lwpt/actions/runs/50700351561/job/156448066914)
in those groups. Use the longer pair to size the limit. A sustained slowdown
of the same magnitude would take about `80 + 3.40 × (448 + 212) = 2,324`
seconds. Round up to the next five minutes for a **40-minute** ceiling.
This is a planning estimate. Keep four workers, the selectors, individual
deadlines and a single attempt. Revisit the estimate when the suite grows.

To compare two full Intel jobs on one commit, check the runner image,
the load averages around each group, the FPC smoke time, the pretest
build and the effective worker count. Match [program timings](../user/build-system.md#time-test-programs)
by path within each group. A rise in `worker_ms` or `unit_wait_ms` with
steady compiler time points to queued work. A slower smoke and longer
`compiler_ms` across many paths suggest looking beyond the scheduler.
The job flushes one line per completed program, so a timeout leaves a
partial comparison. Treat unfinished programs as missing.

After the E2E step publishes its report, `TIMING live` lines separate the
hosted package installs, release lookup and installation, and the TLS
trust case from local test work. They measure whole operations including
local processing. They overlap the executable times. A sample can include
a local repair or an unsuccessful attempt that the test later skips.
Check the test log for the outcome. The summary reports `unavailable`
when it finds no sample or the logs live in a custom session directory.
It reads only the current session under `.lwpt/sessions`. If a passing
group leaves no report or supplies an invalid log reference, the summary
fails the step. A failing group keeps its original exit code.

#### Windows test budget

The two Windows jobs allow for a slow runner too. On one revision, the
32-bit job took [642](https://github.com/frostney/lwpt/actions/runs/51811773453/job/160211739951) and
[919 seconds](https://github.com/frostney/lwpt/actions/runs/51811733943/job/160243641522) in two runs, and
[1,117 seconds](https://github.com/frostney/lwpt/actions/runs/51857097341/job/160386053410) on another. A
[job that reached the former 20-minute limit](https://github.com/frostney/lwpt/actions/runs/51905417764/job/160503786970)
had passed 166 programs and was running its last one. Its programs took
about as long as the same programs in the 1,117-second job. With its last
program it would have needed about 1,230 seconds.

A slow runner slows every test, not a single one. Compared with a
[fast job](https://github.com/frostney/lwpt/actions/runs/51863244340/job/160412236422),
the programs in the 1,117-second job took a median 1.7 times as long, and
nine in ten took at least 1.2 times as long (programs over 3 seconds).

Add a quarter to the 1,230 seconds for growth of the suite, which gives
about 1,540. Round up to the next five minutes for a **30-minute** ceiling.
Revisit it when a passing job takes more than 25 minutes.

#### Why the full matrix on every PR?

Until October 2026 a cheaper `pr.yml` gate (Ubuntu, aarch64-darwin, and an
offline win64 leg) ran on every push, and delivery policy asked for one manual
full-matrix run on each PR's final head. The cheap gate alone had repeatedly
let Intel-Darwin, i386 and cross-toolchain breaks reach `main`, and the manual
run was a second, hand-enforced gate on every PR. Running the full matrix on
every PR push makes the ruleset enforce it. A run takes about 16–28 minutes
instead of 9–19, and costs nothing in minutes on a public repository; the
practical limit is GitHub's concurrent macOS jobs when several PRs push at
once.

### `release.yml` — tag-triggered release pipeline

Triggers on tags matching `v?N.N.N` or `v?N.N.N-*` (e.g. `0.1.0`, `0.1.0-rc.1` — the canonical form per [ADR-0009](../adr/0009-source-syntax-and-tag-resolution.md), which adopts SemVer 2.0.0; the `v`-prefixed form `v0.1.0` is also accepted as a courtesy but not the recommended shape). Pre-release detection: any version containing a hyphen is published as `prerelease: true`.

The pipeline runs:

1. **`toolchain`** — reuses `toolchain.yml` via `workflow_call`. Cache hit ⇒ instant; cold ⇒ ~30 min rebuild on `macos-latest`.
2. **`targets` and `build`** use [the same six targets](../../.github/ci/targets.py)
   and compiler script as CI. Release builds stamp the tag's version.
3. **`publish`** waits for approval through the protected `release`
   environment. The [packaging script](../../.github/ci/release_archives.py)
   requires one binary for each target. It reopens each archive to check
   every member, the executable header and architecture, and Unix execute
   permissions. It then checks the exact archive names and one SHA-256
   digest per archive. The job extracts the Linux x64 build and runs the
   starter from the consumer guide. Only then does it publish the archives,
   checksums and release notes from `CHANGELOG.md`.
4. **`install-smoke`** — runs `scripts/install.sh` against the published
   release and checks the reported version.
5. **`published-downloads`** — calls the workflow of that name for the new tag.
   For each target, a [script](../../.github/ci/published_download.py) downloads
   the archive on a runner of that system, compares its SHA-256 with the
   release's checksums file, and builds and runs the starter with it.
6. **`registry-container-smoke`** — builds the example registry image from
   the published `linux-x64` archive, pinned to the digest in the release's
   checksums file, and runs the same container smoke as `ci.yml` with the
   released client.

#### Release artefact naming

| Target | Archive | Asset name (`<version>` = the tag value; if a `v` prefix was used, it's stripped) |
|--------|---------|--------------------------------------------------|
| `aarch64-darwin` | tar.gz | `lwpt-<version>-macos-arm64.tar.gz` |
| `x86_64-darwin` | tar.gz | `lwpt-<version>-macos-x64.tar.gz` |
| `x86_64-linux` | tar.gz | `lwpt-<version>-linux-x64.tar.gz` |
| `aarch64-linux` | tar.gz | `lwpt-<version>-linux-arm64.tar.gz` |
| `x86_64-win64` | zip | `lwpt-<version>-windows-x64.zip` |
| `i386-win32` | zip | `lwpt-<version>-windows-x86.zip` |
| — | text | `lwpt-<version>-checksums.txt` |

Each archive contains a single top-level directory `lwpt-<version>-<display>/` with:

- The `lwpt` binary (or `lwpt.exe` on Windows)
- `README.md`, `CONTEXT.md`, `CONTRIBUTING.md`, `AGENTS.md` and `llms.txt`
- `docs/contributor/quick-start.md` and `docs/contributor/architecture.md`
- `docs/user/build-system.md` and `docs/user/consumer-guide.md`

The packager checks relative links and heading anchors against the checkout.
Links within that set of files stay local. Other project files and directories
must exist in the release commit. The packager pins those links to that commit.
Third-party links must use HTTPS. The offline package checks
do not depend on third-party site availability.

Run `python3 -m unittest discover -s .github/ci -p test_release_archives.py`
to exercise the archive fixtures. To inspect a local release, place the six
build outputs under `artifacts/lwpt-release-<target>/` and run
`python3 .github/ci/release_archives.py 0.10.1 "$(git rev-parse HEAD)"`
from a clean checkout without a `dist/` directory. This writes local
archives and checksums without publishing a release.

#### Install scripts

The release ships matching install scripts at `scripts/install.sh` (macOS + Linux) and `scripts/install.ps1` (Windows). Both can be served via `raw.githubusercontent.com` and consumed with the one-liner idiom popularised by `rustup`, `brew`, and `bun`:

```sh
# macOS / Linux
curl -fsSL https://raw.githubusercontent.com/frostney/lwpt/main/scripts/install.sh | sh

# Windows (PowerShell)
irm https://raw.githubusercontent.com/frostney/lwpt/main/scripts/install.ps1 | iex
```

Honoured environment variables:

| Variable | Default | Purpose |
|----------|---------|---------|
| `INSTALL_DIR` / `LWPT_INSTALL_DIR` | `/usr/local/bin` / `$env:USERPROFILE\bin` | Where the binary lands |
| `LWPT_VERSION` | latest release | Specific tag to install |
| `LWPT_REPO` | `frostney/lwpt` | Override the source repo (fork) |

Both scripts download the per-platform archive + the checksums file, verify SHA-256, extract, and move the binary into the install dir. The Windows variant additionally appends the install dir to the user `Path` if it isn't already there.

The scripts mirror the shape of [GocciaScript's installers](https://gocciascript.dev/install.sh), adapted for LWPT's single-binary distribution.

## Triggers (summary)

- `ci.yml`: `pull_request`, `push` to `main`, `workflow_dispatch`, and `workflow_call` (from `diagnostic.yml` only)
- `release.yml`: `push` of a `v?N.N.N` or `v?N.N.N-*` tag
- `published-downloads.yml`: `workflow_call` (from `release.yml`) and `workflow_dispatch`, both with the release's tag
- `toolchain.yml`: invoked by `ci.yml` and `release.yml` via `workflow_call`; also `workflow_dispatch` for manual cache warming and a weekly `schedule` cron (Mondays 05:00 UTC) that keeps the default-branch cache warm

Each PR push and each merge triggers one heavyweight cross-build pipeline
through `ci.yml`. A release commit later triggers `release.yml` again when
tagged: that second cross-build stamps the tag version and produces the
permanent release artifacts, but does not repeat the native test matrix.

### `delphi-native.yml` — licensed backend smoke

The Delphi driver is covered in ordinary CI by deterministic translation,
probing, target-matrix, diagnostic, and artifact-publication fixtures. A real
compiler invocation needs a licensed installation, so native execution is a
manual, non-required workflow on a maintainer-provisioned runner carrying the
`self-hosted`, `windows`, and `delphi` labels. The dispatcher supplies the
absolute `dcc64.exe` path. The workflow verifies FPC 3.2.2 for LWPT's own
bootstrap, builds a scratch Win64 console project through the `delphi` profile,
and runs the resulting executable. It does not run on pull requests, pushes,
tags, or schedules and cannot consume hosted-runner minutes while no licensed
runner is available.

## Updating the cross compiler

Both workflows invoke [compile-target.sh](../../.github/ci/compile-target.sh)
with the target CPU and OS. It owns the compiler flags, unit
search paths and target-specific linker options. The release job also
verifies the version on the native binary.

The key includes the FPC version, SDK build and a digest of the workflow
and its three installation scripts. Changes to pins, patches or build flags
in those files force a cold build. Ordinary project changes reuse the cache.
Update the source, patch and matching native bottle pins together. Compare
hashes with the publisher's records before updating.

On every restore, [configure-cross-fpc.sh](../../.github/ci/configure-cross-fpc.sh)
regenerates the unit and SDK paths and checks that both executables are
ready and the compiler version matches. The
release version stamp and Windows TLS checks use InstantFPC from that same
installation. Verify a new recipe in a full six-target CI run, then dispatch
CI again on the same ref and confirm the cache hit and six native test jobs.

## Adding a new target

1. Add the target to `toolchain.yml`'s `build_target` invocations.
2. Add its build and test settings, installer and archive name to
   [targets.py](../../.github/ci/targets.py). Adjust the target count and
   extend the architecture checks and release fixtures.
3. Update the diagnostic allowlist in `ci.yml` and `diagnostic.yml` if the
   target supports a diagnostic slice. Check both install scripts.
4. Check that the changed toolchain recipe builds cold and restores on a second run.
5. Update the targets table above.

## Live-network E2E exercise

The explicit E2E-path step runs these live-network programs on every platform (per Q23=c) unless noted:

- `InstallGitHub.E2E`, `InstallGitLab.E2E`, and `InstallBitbucket.E2E` install one commit-pinned dependency each through the real binary: `octocat/Hello-World @ 7fd1a60b…` from GitHub, `gitlab-examples/ci-debug-trace @ dd648b2e48ce6518303b0bb580b2ee32fadaf045` from GitLab, and `atlassian/atlaskit @ d7ac1acad54e…` from Bitbucket. Each install lists refs, proves the commit pin's reachability with git smart-HTTP upload-pack requests ([ADR-0047](../adr/0047-commit-pins-must-be-reachable.md)), and downloads the archive.
- `InstallScript.E2E` runs the real `install.sh`, which queries the GitHub API for the latest release and downloads the release archive.
- `InstallDirectArchivesWindows.E2E` (Windows only) fetches the GitHub and GitLab archives above as direct `https://` URLs, exercising the SChannel archive-body read path.
- `TransportSecurityClientOptions.E2E` (in `packages/httpclient/`) has one live case. It sends a request to `https://github.com/` in each of two trust modes, to show which one uses the platform trust store. Its other cases use loopback servers.

The test programs require the repository-owned `LWPT_ENABLE_NETWORK=1` opt-in; omitting it keeps live access disabled. The unit program `LWPT.GitProtocol.Test` also carries a live reachability suite behind the same opt-in, but the ordinary pass that runs it does not set the variable.

### Transient host downtime skips, it does not fail

A live-network E2E test validates LWPT's fetch → extract → lockfile pipeline against a real host. When the *host* is unreachable — a TCP connect failure or DNS resolution failure to `github.com` / `gitlab.com` / `bitbucket.org` — that is third-party infrastructure flakiness, **not** an LWPT defect, so the affected suite **skips** rather than fails. The detection (`IsNetworkUnavailable` in `tests/support/Tests.LwptSubprocess.pas`) is deliberately narrow: it matches only HTTPClient's two clean pre-transfer errors — `Failed to connect to <host>:<port>` and `Failed to resolve host: <host>` — both of which fire before any byte is fetched or parsed.

The live case of `TransportSecurityClientOptions.E2E` calls HTTPClient itself and also allows for a deadline that passes. It skips only when a plain request to the same host fails too, so a trust mode that hangs still fails the case.

Crucially, this is **not** a blanket "ignore e2e failures". An install that *connects* but then produces wrong output — a truncated chunked body, a missing header terminator, a hash mismatch, a missing extracted file — leaves the skip flag unset, so the assertions run and fail hard. That split is the whole point: third-party downtime is noise; an LWPT regression in the fetch/extract/verify path is a real failure that must turn the build red. (The `0.1.0-rc.1` cycle surfaced exactly this: an `i386-win32` runner intermittently failed to reach `bitbucket.org:443`, reddening an otherwise-green main for a reason that had nothing to do with LWPT.)

## What CI does NOT cover

- **`lwpt build` doesn't rebuild `lwpt` on the test runner** — doing so would rebuild `lwpt` with the runner's native FPC, defeating the cross-build verification. The one exception is the root `[pretest]` hook, which runs `build/lwpt build lwpt-testing` to produce the test-seam binary ([ADR-0044](../adr/0044-test-seams-only-in-test-builds.md)) that the subprocess tests need. The pipeline tests the cross-built binary's *behavior* (install / format / test); the cross-build *itself* is verified by the build-stage compile.
- **No artefact retention beyond 7 days** — set in `upload-artifact`. CI artefacts are debugging aids, not release artefacts. The release artefacts published by `release.yml` are permanent (GitHub Releases).
- **Project lint policy is opt-in.** CI checks formatting with `lwpt format --check` and tests the [lint command](../user/lint.md). Projects choose rules in `[lint]`. Running the command without configured rules checks no policy.
- **No post-tag changelog PR** — `CHANGELOG.md` is generated on the release branch before the tag exists, so the tag points at a commit that already contains its own changelog. `release.yml` publishes artifacts from that tag after protected-environment approval; it does not commit back to `main`.
- **No automatic version bump** — tagging is a manual maintainer step. The version embedded in archive names is the tag with any leading `v` stripped (the canonical form per [ADR-0009](../adr/0009-source-syntax-and-tag-resolution.md) has no `v`; the strip handles the courtesy-accepted prefixed form).

## Release version stamping

The binary prints `PROGRAM_VERSION` from `source/Version.inc`. The choice
of version still follows [ADR-0026](../adr/0026-release-version-stamp-from-tag.md).
The native generator replaces the local prebuild hook described there.

- A local build reads `[package].version` from `lwpt.toml`. The bootstrap
  writes the declaration before the CLI exists. Then `lwpt build` uses
  [the native version generator](../user/build-system.md#generate-a-version-include).
  The native CI job compares the bootstrap, generator and release script
  output against the committed include.
- The release workflow calls FPC directly. It sets `LWPT_VERSION_OVERRIDE`
  to the tag without the leading `v` and runs `scripts/stamp-version.pas`
  first. For example, tag `v0.1.0-rc.3` produces `lwpt 0.1.0-rc.3`. Without
  an override the script emits the same declaration as the bootstrap.

The standalone script uses a unique file in `.lwpt/tmp/` and replaces
the destination atomically ([#361](https://github.com/frostney/lwpt/issues/361)).
A failed replacement leaves the previous include intact. The script
honors no project overrides for its temporary directory because it runs
before it can depend on the manifest parser. `StampVersion.Test.pas`
covers concurrent writers and failure paths. `Version.Test.pas` compares
the local binary with the manifest.

Four independent layers keep the tag, archive name, and binary self-report in agreement — each catches what the others can't:

1. **Build-job native check (pre-publish gate).** `release.yml` runs the freshly cross-built native (`aarch64-darwin`) binary and asserts `lwpt --version == lwpt <tag>`. `Version.inc` is shared across all six targets, so a correct native stamp proves it for the whole matrix. Runs before publish — a stamping failure ships nothing.
2. **Post-publish install-smoke job.** Runs the real `install.sh` against the just-published tag (explicit `LWPT_VERSION`, so it covers prerelease-flagged `rc.x`) and asserts the *installed* binary reports the tag. Validates the uploaded assets are downloadable, correctly named (the macOS `.zip`-vs-`.tar.gz` class, PR #8), and checksum-valid.
3. **Post-publish published-downloads job.** Downloads each of the six archives on its own system, compares it with the checksums file and asserts that its binary reports the tag. The install script in layer 2 runs on one system only.
4. **Everyday install-script e2e test.** `tests/e2e/InstallScript.E2E.Test.pas` resolves non-prerelease "latest" and derives the expected version from it (no pinned constant), catching `install.sh` regressions between releases.

> Historical note: `0.1.0-rc.1` and `0.1.0-rc.2` were built before this stamping landed, so their binaries report `lwpt 0.1.0` (the manifest version at the time) rather than the tag. They are prerelease-flagged, so the everyday install-script test (which resolves non-prerelease "latest") never installs them; the per-release install-smoke job is what validated them at tag-cut time.

# LWPT 1.x compatibility contract

## Executive Summary

- The compatibility promise starts with 1.0.0. A supported project can
  move to a later 1.x CLI and keep its dependency choices, build
  configuration and automation. There is no migration from 0.x.
- Commit the inputs and generated state needed for a fresh clone. Pin the
  CLI and compiler in CI. Use versioned reports for automation.
- This document follows `main`. Check the [release notes](https://github.com/frostney/lwpt/releases)
  for the features available in a particular binary.

## What the promise covers

The documented commands, options, manifest declarations, supported input
forms and machine interfaces below are the 1.x public surface. A patch
can correct behavior that contradicts the contract. A minor release can
add optional features. Neither may silently change the meaning of a
supported input or require an existing project to adopt a new feature.
A breaking change requires a new major with migration instructions.
Deprecations remain usable through 1.x.

A change to the generated representation can require an explicit refresh.
Release notes must describe how to regenerate and check it. Keep existing
projects readable on upgrade. Verify the old and refreshed states before
shipping the change. A project using a new feature may require the first
CLI that supports it. No downgrade or mixed-writer guarantee applies.

## Starting with 1.x

1.0 uses one set of formats. A checkout that already meets the contract
needs no conversion. The CLI checks the files themselves, regardless of
which version wrote them. Keep the CLI and compiler pinned locally and
in CI. [ADR-0070](../adr/0070-one-x-baseline.md) records the boundary.

- Declare identity in `[package]`. Use `command` and `args` for runnable
  tables. Reserve built-in names for the CLI, including in workspaces.
- Commit a [schema-v4 lock and its matching inputs](#reading-and-restoring-generated-state).
  Verify a fresh clone with `lwpt install --frozen`.
- Run `lwpt build` and check the resulting program. A plain FPC project
  can also use `fpc @lwpt.cfg main.pas` with the same compiler, target
  and flags. Check the winners when directories contain duplicate names.
- `lwpt test --list` shows which programs a bare `lwpt test` runs,
  including E2E programs. Use the [current inventory](./testing.md#maintain-this-repositorys-inventory)
  and [versioned reports](#machine-readable-results) in automation.

## What a project owns

### Manifest and dependency graph

The root `lwpt.toml` describes the project. `lwpt agents --schema` prints the
supported tables, fields, types, defaults, root-only scope and handling of
invalid values and unknown keys. [Manifest validation](./architecture.md#manifest-model)
also checks declarations together. Use the documented TOML subset, including
the named or single-entry `[build]` forms. Use a single table for each
built-in section. For example, LWPT refuses `[[workspaces]]` and `[[lwpt]]`
instead of silently skipping workspace discovery or storage overrides.
An unknown key in one of these tables is an [error in the root
manifest](./architecture.md#manifest-model), so remove or correct it before
you update. In the root manifest an unknown table with a `command` is a [run
task](../adr/0013-run-subcommand-and-build-rename.md) and one with a `script` is
an error. LWPT ignores any other unknown table there and prints a warning.
A strict validation error stays an error. A field ignored under a permissive
policy is a poor place to store private data. Undocumented names and
malformed values have no reserved meaning.

Built-in aliases take precedence in `lwpt run`. Their names are reserved
case-insensitively. A 1.x extension must preserve the dispatch of previously
valid run tasks. Root commands, hooks and compiler profiles execute only
as documented. When loading dependencies, LWPT ignores their run tasks and hooks,
including hooks attached to individual build entries. Opening the same
manifest as a project still validates its commands.

Resolve one compatible source and version per package name for the whole
graph. Incompatible constraints fail. `[dependencies]` travels to consumers.
`[dev-dependencies]` applies to the root and the selected workspace members,
without pulling development tools into downstream projects. If an explicit
dependency displaces a discovered member, its development tools stay out.
See [dependency scope](../user/consumer-guide.md#choose-who-needs-a-package)
and [file selection](../adr/0058-package-file-selection.md).

Project-owned [patches](../user/consumer-guide.md#patch-an-installed-dependency)
apply to a direct dependency after file selection. Commit the patch,
declaration and resulting install together. Keep the project sources and
path dependencies available. A private edit under `.lwpt/edits/` is scratch
until captured. The [supported text diff](../adr/0064-dependency-patches.md)
excludes arbitrary Git metadata and mode changes.

### Compiler paths and source order

Declare unit roots in `[package].units`. For explicit configured paths,
the first matching directory wins for units and includes. Project roots
precede installed package paths. Automatic workspace discovery orders
slash-separated relative paths by ordinal comparison. For
[platform-specific units](../user/build-system.md#platform-specific-units)
the generated forwarding directory takes priority.

FPC prepends paths from a response file. LWPT writes ordinary paths in
reverse so the first configured directory wins. Use `@lwpt.cfg` directly.
Flattening its lines into command-line options can reverse the result.
Keep program directories, include locations and stale compiler output
clear of competing files. Explicit compiler options, wildcard expansion,
overlapping paths and custom cfg files affect the comparison. See
[compiler search order](../adr/0068-compiler-search-order.md).

The response file supplies search paths. Plain FPC runs no LWPT hooks
and needs any build-specific flags separately. Preserve source ordering
when Pascal initialization or name resolution depends on it. See
[import grouping](../adr/0066-uses-origins.md) before enabling sorting
or grouping.

## Reading and restoring generated state

Commit `lwpt.lock`, the generated response file, module snapshots,
archives and locked registry proofs at their configured paths. Defaults
include `lwpt.cfg`, `.lwpt/modules/` and `.lwpt/archives/`. Also commit
any referenced generation under `.lwpt/variants/`. A fresh clone includes
the installed sources and compiler paths without a network fetch or a
populated user cache. Keep hand-written instructions outside the region
managed by `lwpt agents`.

The supported writer format is [lock schema v4](./architecture.md#lockfile-schema-v4).
Keep the v4 reader throughout 1.x. Only add metadata to v4 when readers
of the earlier form can safely ignore it and read/write cycles preserve
all required meaning. New semantics for identity, selection or digests
need a new schema, an explicit tested migration and continued support
for existing 1.x projects.

| State | Action and guarantee |
| --- | --- |
| v4, complete checkout | `install --frozen` verifies the committed state without selecting new versions or regenerating stale files. |
| v4, missing installed files or stale cfg | Restore the exact local inputs, archives and proofs. `install --offline` can rebuild from those inputs. An extracted tree alone cannot establish archive identity. |
| Unsupported schema or damaged lock | Lock readers stop. Restore a matching checkout or use a CLI that reads the original format. |
| v4 with missing source identity, constraints or Git commit | An older writer could emit an incomplete entry. Restore a complete lock from the same project revision. The schema number alone cannot establish the missing data. |

If no complete lock exists and you accept a fresh resolution, save the
checkout, move `lwpt.lock` aside and run `lwpt install`. This can **select
different versions**. Review the changes and verify the new checkout
with `lwpt install --frozen`.

`lwpt repair` recovers interrupted writes and cleans caches. It never
converts locks or selects dependencies. Recovery checks the destinations,
retained copies and saved lock before it restores the first entry.
If a check fails, save the entire checkout, including ignored files and
the transaction directory named in the error. Check any custom storage
paths in `lwpt.toml` before copying or restoring files.

Restore a complete, known-good revision in a separate directory with its
own storage paths. Run `lwpt install --frozen` there. Once it passes, use
that checkout. To reuse the original location, first stop all installs
and repairs that share it. With the backup safe, move the failed
`install-transaction.*` directory outside the configured temporary
directory (by default `.lwpt/tmp/`). Restore the verified revision and its
generated files together, then repeat `lwpt install --frozen` there.

[ADR-0052](../adr/0052-lockfile-schema-v4-framed-tree-digest.md) defines
the tree digest. For patched dependencies `patchHash` identifies the
normalized diff and `computedHash` covers the installed patched tree.
Frozen verification compares generated cfg lines in order, including the
header, `-Fu` and `-Fi`. LF and CRLF checkouts are accepted. Extra lines
and embedded NULs fail. These checks also cover the header of a
custom `cfg-file`.

### Publication and concurrent work

The installer serializes changes with a project lock. A competing
installer can report a busy error. Retry when the owner has finished.
Install stages generated files and records recovery data before changing
committed state. A staged replacement publishes complete file contents.
On Windows a [concurrent reader](./tooling.md#windows-paths-past-max_path)
can briefly find the path absent.
Directories copied across filesystems can be visible during the copy.
The journal supports recovery across files. If you need a consistent set,
wait for installation to finish before reading it. Follow
[install recovery](./tooling.md#install-lock--crash-recovery) after
interruption.

See [install hooks and lock boundaries](./tooling.md#install-lock--crash-recovery)
before retrying an install after a hook failure. Source edits by the
formatter, scaffolding and scripts have separate write behavior.
See [atomic writes](./tooling.md#atomic-writes--exdev-rename-fallback).

Compiler jobs use [private sessions](../user/build-system.md#session-staging-and-public-outputs).
A failed compile leaves the previous published executable usable. A
successful entry may publish even if another entry fails. Session names,
temporary files, logs, cache keys and compiled units are disposable.
A compatible [FPC unit set](../adr/0065-private-fpc-unit-reuse.md) can
accelerate a compile. Use `build --clean` for a forced FPC rebuild.
[External profiles](../adr/0030-root-compiler-profiles.md) reject that
request. Use `--no-cache` on build or test to bypass LWPT's own cache
independently of the compiler. Reusing a test executable still runs
the test.

## Interfaces for automation

`lwpt --help` and `lwpt <command> --help` list the supported commands and
options of the installed binary. Command names, documented flags, selector
behavior, exit meanings and the reports below are public. Pass globs as single
arguments so the shell does not expand them.

- Successful checks return 0. `format --check` and `agents --check` use 1
  for drift. `outdated` uses 1 for an available update. Health and
  duplication use 1 for a failed threshold. Lint uses 1 for error findings.
  Configuration or execution errors can also return 1. Check that a
  complete report exists and inspect diagnostics before acting on findings.
- `test` reports an aggregate status. Read job records for child exit codes,
  cancellations and input changes. A failing hook can fail the run even
  if all programs passed. Use a fresh report path for each invocation.
- A run task can return its child's exit code. A successful
  `build <entry> --run` that starts the executable can also propagate its
  exit code. Failure to start a program is a command error.
- When watch mode handles an interrupt it returns 130. See the
  [watch lifecycle](./deployment.md#watch-process-lifecycle).

### Stable text results

- `lwpt --version` prints the single line `lwpt <version>`.
- For a [registry failure](../adr/0043-self-hosted-registry-origin.md)
  carrying a reason code, branch on the lowercase code. The explanatory
  text after the code can change. Argument errors can precede the operation.
- [Registry publication](../adr/0049-registry-remote-publication.md#decision)
  returns one result line starting with `published` or `already published`
  in the documented format. `registry issue-token` prints the issued
  credential once on its own line. Keep that output out of logs.
- For a [full restore check](../user/registry-deployment.md#backup-and-restore)
  require exit 0 and `archives_verified = true` from `registry verify --full`.
  With `--silent` the marker is suppressed. Check the exit code.

### Machine-readable results

Check `schema` and `version` before reading a report. Analysis reports use
`schemaVersion` at two levels. Allow extra object fields. Within a version,
required fields retain their types and meanings. A test report's job `status`
can gain values: treat an unknown one as a failure. Incompatible changes
require a new version and a transition that keeps 1.x clients working.
A command error can precede any JSON output.

Omit [`--silent`](./tooling.md#command-completion-timing) when reading
JSON on stdout. It conflicts with `--list`, `--preview`, `--schema` and
`--verbose`. For other
stdout reports, a successful silent invocation can emit only a completion
line, even with `--json` or `--inventory`. A file requested with
`test --report <file>` still receives its JSON report.

| Interface | Schema and current version |
| --- | --- |
| [`build --list --json`, `test --list --json`](../user/build-system.md#inspect-a-project-before-setup) | `lwpt.selection` 1 |
| [`test --inventory`](./testing.md#test-inventory) | `lwpt.test-inventory` 2 |
| [`test --report <file>`](../user/build-system.md#save-test-results) | `lwpt.test-report` 1 |
| [`install --preview <name> --json`](../user/consumer-guide.md#choose-the-files-a-package-installs) | `lwpt.package-files` 1 |
| [`outdated --json`](../user/consumer-guide.md#check-for-newer-dependencies-in-automation) | `lwpt.outdated` 1 |
| [`deps --json`](../user/build-system.md#trace-units-and-includes) | `lwpt.deps` 1 |
| [`affected --json`](../user/build-system.md#inspect-the-impact-of-a-change) | `lwpt.affected` 1 |
| [`health --json`](../user/health.md#json-contract), [`lint --json`](../user/lint.md#run-in-ci-and-debug-a-failure), [`duplication --json`](./tooling.md#duplication-analysis) | `lwpt.analysis`, `schemaVersion` 1 and a separate `command.schemaVersion` 1 per payload |

Check the required version fields before interpreting each report.
`affected` is advisory. When `runtimeCoverage` is `unknown`, a compiler
trace cannot justify skipping runtime checks.

[External compiler profiles](../adr/0030-root-compiler-profiles.md)
exchange versioned TOML. Probe requests and capabilities use schema 1,
build requests use schema 2 and build results use schema 1. Respect each
driver's advertised capabilities. A driver that advertises the `library`
output kind must record the request's `outputs.linked_name` in the library
or report a failure. A request for Windows has no such name.

LWPT runs the profile's `command` with its `args` and then `probe` or
`compile`. The driver reads one document from standard input and writes its
answer to standard output. It exits with 0, or with another code when the
probe fails or the build result has `success = false`.

- **Probe:** `compiler_id` repeats the request's `id`, and `version_identity` is
  a SemVer version. A request with an empty target asks for the default, which
  is the first `[[targets]]` entry.
- **Build result:** a successful one lists `outputs.artifact` with the request's
  `output_kind` as its `kind`. Every other artifact lies in one of the request's
  output directories.
- **Values LWPT does not have:** it sends an empty string or array. In 1.0
  `resources` and `resource_directory` are always empty.
- **Values a driver must fill:** every field of the capabilities, except a
  target's `abi` and `environment`. In a build result, `schema` and `success`,
  a diagnostic's `severity` and `message`, an artifact's `kind` and `path`, and
  a dependency's `name`. The rest is optional, and LWPT does not check
  `digest`.

| Document | Fields |
| --- | --- |
| Probe request | `schema`; `[compiler]` with `id`, `version_constraint`, `version_identity`; `[target]` with `os`, `architecture`, `abi`, `environment` |
| Capabilities | `schema`, `compiler_id`, `version_identity`, `output_kinds` (`executable`, `library`, `unit`), `modes` (`dev`, `release`); one `[[targets]]` per target with the four target fields |
| Build request | The fields of a probe request, `output_kind`, `mode`; `[inputs]` with `entry_point`, `sources`, `defines`, `extra_arguments`, `unit_paths`, `include_paths`, `resources`; `[outputs]` with `artifact`, `linked_name` for a library outside Windows, `executable_directory`, `unit_directory`, `object_directory`, `resource_directory` |
| Build result | `schema`, `success`; `[[diagnostics]]` with `severity` (`info`, `warning`, `error`), `code`, `message`, `path`, `line`, `column`; `[[artifacts]]` with `kind`, `path`, `digest`; `[[dependencies]]` with `name`, `version`, `source` |

[Registry protocol 1](../user/registry-spec.md)
defines its own identity, wire format, verification and evolution rules.
Follow its field and encoding rules even when a CLI report would allow
extra fields.

### What can change

Other human output, help wording, diagnostic prose, progress, colors, timing,
terminal layout and log locations can change. Pin the CLI when exact
formatting matters. Formatter layout, analysis heuristics and the count
of findings can evolve. [Local lint rules](../adr/0067-interpreted-lint-rules.md)
version the rule language and syntax model separately from the report.
Model 1 describes syntax. It provides no general symbol binding or
automatic rewriting.

Internal Pascal units, cache records, registry storage internals and
session layouts are outside the CLI contract. Use the documented commands
to generate and verify state. Follow the release and version policies of
the individual packages when consuming their Pascal APIs.

## Installation, platforms and release checks

FPC 3.2.2 is the baseline. The [six supported targets](./deployment.md#platform-tier-matrix)
are Linux and macOS on x86-64 and AArch64, plus Windows on x86-64 and
i386. Other targets have no release guarantee. Use the matching
[platform prerequisites](./deployment.md#tls-backends-per-platform).
Windows and macOS supply TLS through the OS. Linux uses system OpenSSL.

Install the matching [release archive](./ci.md#release-artefact-naming)
and verify its SHA-256 against the published checksum file. Put the
executable on `PATH` and check `lwpt --version`. Each archive includes the
platform executable and documentation. Releases use ZIP on Windows and
gzip-compressed tar on Linux and macOS. For
[GitHub Actions](../user/consumer-guide.md#run-the-same-checks-in-github-actions),
pin both the action revision and the CLI version. See the
[security support window](../../SECURITY.md#supported-versions) for
maintenance coverage.

Every supported target must run the starter from its own package. Full
CI builds a candidate archive from each target's binary, verifies it and
extracts it on the matching runner. Plain FPC and the packaged CLI must
both build a working starter of the expected architecture. Native CI also
runs ordinary and live end-to-end tests.

For a release, confirm the archives and checksums against the tagged
revision. Repeat the starter check with each actual package on its target.
The tag workflow verifies all six archives before it publishes them, then
downloads each one on its target and repeats the starter check. The
[release procedure](./deployment.md#release-process) describes it. A
candidate build alone does not verify a release.

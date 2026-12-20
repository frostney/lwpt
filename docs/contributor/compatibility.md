# LWPT compatibility contract (draft)

## Executive Summary

- LWPT is pre-1.0. The current source checks compiler search paths during frozen verification.
- Projects with v3 locks can migrate offline to v4 while preserving locked versions.
- [Sign-off](#sign-off-still-required) still requires release-candidate evidence for [#248](https://github.com/frostney/lwpt/issues/248).

## What a project owns

- Keep the root `lwpt.toml`, sources, declared workspaces and local path
  dependencies together. The supported syntax is the documented TOML
  subset, with the types, relative paths and validation rules of the
  [consumer guide](../user/consumer-guide.md) and
  [build system](../user/build-system.md). A rejected manifest should
  identify the offending declaration. Acceptance of an undocumented key
  does not reserve its meaning.
- `[package].units` lists the project's unit roots in order.
  `[dependencies]` supplies consumers. `[dev-dependencies]` supplies the
  declaring project's development tools. The root and its selected
  workspace members install both sections. If an explicit dependency
  replaces a discovered member with another directory, that member's
  development tools stay out of the graph. See
  [dependency scope](../user/consumer-guide.md#choose-who-needs-a-package).
  The resolver needs
  one compatible resolution per package name. A local path still needs
  its source tree. See [ADR-0056](../adr/0056-development-dependencies.md)
  and [file selection](../adr/0058-package-file-selection.md).
- Commit `lwpt.lock`, `lwpt.cfg`, `.lwpt/modules/` and `.lwpt/archives/`
  (including locked registry proofs) at the configured paths. For
  [platform-specific units](../user/build-system.md#platform-specific-units)
  also commit the generation under `.lwpt/variants/` named in the response
  file. Follow the linked layout rules when using plain FPC. If you keep
  a generated `AGENTS.md` region, regenerate it with `lwpt agents` and
  review the change. Keep hand-written instructions outside that region.
- [ADR-0052](../adr/0052-lockfile-schema-v4-framed-tree-digest.md#6-zero-install)
  describes what changes in the lock schema alone. The same repair also
  regenerates compiler paths with the installed LWPT version. Old writers
  put `@lwpt.cfg` in the header even for a custom `cfg-file`. Commit the
  updated response file even when only that comment changes. Frozen
  verification checks it and the referenced variant generation.
- The first matching configured directory wins. Keep the source beside
  the program, compiler output directory and other implicit search
  locations clear of competing providers. See
  [compiler search order](../adr/0068-compiler-search-order.md) and
  [target-qualified units](../adr/0059-target-qualified-units.md).
  A response file supplies search paths. It does not run hooks, apply
  a build entry's flags or provision a compiler.

## Reading and restoring generated state

The current lock schema is **v4**. Preserve locked identities, revisions,
archive hashes and registry proofs when upgrading. `computedHash` covers the
installed tree with the framed v4 digest. The
[lockfile description](./architecture.md#lockfile-schema-v4) and
[ADR-0052](../adr/0052-lockfile-schema-v4-framed-tree-digest.md) describe
which bytes the two hashes cover.

Frozen verification does not regenerate stale paths or select newer
versions. It requires the installed tree to match the committed state.
An extracted tree alone cannot establish archive identity. The consumer
guide explains [restoring compiler paths](../user/consumer-guide.md#restore-the-compiler-search-paths)
and [upgrading a v3 lock](../user/consumer-guide.md#upgrade-from-lwpt-070-or-earlier).
An unknown newer schema requires a CLI that understands it.

Frozen verification compares the generated lines in order, including the
header, unit paths (`-Fu`) and include paths (`-Fi`). It accepts LF and CRLF
checkouts. Extra paths and embedded NUL bytes fail verification.
Automatic workspace discovery sorts relative paths in ordinal order
with slash separators. User-declared unit order remains significant. Use the
configured response file path when it differs from `lwpt.cfg`.

The install transaction owns the lock, staged dependency state and
generated configuration. A concurrent installer must wait for the owner
to finish or retry after a busy error. After an interrupted install follow
[crash recovery](./tooling.md#install-lock--crash-recovery). Project
`preinstall` and `postinstall` hooks run outside this transaction, including
in frozen mode. A hook can write files and a postinstall failure can follow
a successful commit. Check the working tree before retrying.

**Proposed 1.x rule.** Keep a v4 reader for existing projects. Allow new
metadata in v4 only when older readers can safely ignore it and a
read/write round trip preserves the required meaning. An incompatible
identity, digest or selection rule needs a new schema and a tested,
explicit migration. Do not promise a downgrade path for v3.

## Interfaces for automation

Use the [generated command reference](../../AGENTS.md#lwpt-command-reference)
for the command and option inventory, and `lwpt <command> --help` for the
installed binary. Pin the CLI version in automation. Treat a nonzero exit
as failure unless you handle that command's documented result.

- Successful checks return 0. `format --check` and `agents --check` return
  1 for drift. `outdated` returns 1 for a non-current dependency. Health
  and duplication return 1 for a failed threshold. Lint returns 1 for
  error findings. An error can also return 1. Check the report for
  diagnostics before interpreting a threshold or findings.
- `test` reports the aggregate outcome. Use job records for child exit
  codes. `run` and a successful `build <entry> --run` that launches the
  program can return its exit code. A launch failure is a command error.
- Parse the documented JSON stream or report file. Check the schema name
  and supported version before consuming fields. Keep tolerating additional
  fields within that version. Do not parse terminal progress, human tables,
  log paths, colour, timing or diagnostic wording as stable protocol.

| Interface | Schema and current version |
| --- | --- |
| `build --list --json`, `test --list --json` | `lwpt.selection` 1 |
| [`test --inventory`](./testing.md#test-inventory) | `lwpt.test-inventory` 2 |
| `test --report <file>` | `lwpt.test-report` 1 |
| `install --preview <name> --json` | `lwpt.package-files` 1 |
| [`outdated --json`](../user/consumer-guide.md#check-for-newer-dependencies-in-automation) | `lwpt.outdated` 1 |
| [`deps --json`](../user/build-system.md#trace-units-and-includes) | `lwpt.deps` 1 |
| [`affected --json`](../user/build-system.md#inspect-the-impact-of-a-change) | `lwpt.affected` 1 |
| `health --json`, [`lint --json`](../user/lint.md#run-in-ci-and-debug-a-failure), [`duplication --json`](./tooling.md#duplication-analysis) | `lwpt.analysis`, `schemaVersion` 1 and separate `command.schemaVersion` 1 for each payload |

`affected` distinguishes compiler inputs from the work a developer should
run. The response is advisory. With `runtimeCoverage` set to `unknown`,
a compiler trace alone cannot justify skipping a test. Keep the full test
run as the CI check.

See [build and test](../user/build-system.md), the
[package preview](../user/consumer-guide.md#choose-the-files-a-package-installs)
and [analysis](../user/health.md) for field semantics. For released clients through 0.12.1, the legacy
`outdated` object has neither `schema` nor `version`.

## Compiler, installation and releases

Use FPC 3.2.2 for the baseline. Compiler jobs own private unit and output
directories. A failed compile must leave the last published executable
usable. Working files, logs, cache entries and session names are disposable
implementation details. See [project state](./architecture.md#lwpt-layout).

Test Linux and macOS on x86-64 and AArch64, and Windows on x86-64 and i386.
Use the [platform matrix](./deployment.md#platform-tier-matrix) for exact
target names and requirements. Install the matching release archive,
verify its checksum, put the executable on `PATH` and check `lwpt --version`.
For [Actions setup](../user/consumer-guide.md#run-the-same-checks-in-github-actions)
pin both the action revision and CLI version. Each published archive must
pass the starter exercise on its target. A successful cross-build alone
does not exercise the installed binary.

## Sign-off still required

1. Repeat the clone, v3 migration, frozen verification and offline restore
   with an empty user cache. Compare the resolved versions, generated
   paths, installed bytes and generated guidance. Compile a simple
   unambiguous program with `fpc @lwpt.cfg main.pas` before invoking LWPT,
   then run the corresponding LWPT build and tests.
2. Check the migration, frozen-source, registry restore and unit-variant
   suites listed in the [test inventory](./testing.md#test-inventory). Exercise failed
   writes and interrupted publication as well as the successful path.
3. Audit the command inventory, manifest validation, machine reports and
   [decisions](../README.md#decision-records) against the release candidate. Check path
   precedence and the legacy dependency scan reader. Record exclusions
   or resolve incompatible plans before promising 1.x support.
4. Run release readiness on the exact candidate commit on `main`, including
   all six targets, installed starter checks, the documentation site and
   pinned setup in consumer CI. Record the evidence and resolve or
   explicitly waive findings before changing the pre-1.0 status.

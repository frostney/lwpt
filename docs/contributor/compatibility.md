# LWPT compatibility contract (draft)

LWPT is pre-1.0. This is the proposal for
[#248](https://github.com/frostney/lwpt/issues/248). It describes the
interfaces a project can test now and the decisions still needed for 1.0.
Use the documentation shipped with your CLI version.

A useful compatibility test starts with a project that already works. Can
someone clone it on a supported target, compile the same program, verify
the committed dependency state without changing it, and restore it offline?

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
  declaring project's development tools. Installing a package as a
  dependency does not import its development graph. The resolver needs
  one compatible resolution per package name. A local path still needs
  its source tree. See [ADR-0056](../adr/0056-development-dependencies.md)
  and [file selection](../adr/0058-package-file-selection.md).
- Commit `lwpt.lock`, `lwpt.cfg`, `.lwpt/modules/` and `.lwpt/archives/`
  (including locked registry proofs) at the configured paths. If you keep
  a generated `AGENTS.md` region, regenerate it with `lwpt agents` and
  review the change. Keep hand-written instructions outside that region.
- Keep a single visible provider for each unit and include name on the
  chosen target. Plain FPC and the LWPT build driver can resolve duplicate
  project units in different orders. Use the
  [target-qualified layout](../adr/0059-target-qualified-units.md) for
  platform alternatives. The response file supplies search paths. It
  does not run hooks, apply a build entry's flags or provision a compiler.

## Reading and restoring generated state

The current lock schema is **v4**. Preserve locked identities, revisions,
archive hashes and registry proofs when upgrading. `computedHash` covers the
installed tree with the framed v4 digest. The
[lockfile description](./architecture.md) and
[ADR-0052](../adr/0052-lockfile-schema-v4-framed-tree-digest.md) describe
which bytes the two hashes cover.

| Starting point | Action and expected result |
| --- | --- |
| Committed v4 tree | Run `lwpt install --frozen`. The verifier checks installed state, including the generated response file. It neither regenerates stale paths nor resolves newer versions. |
| Missing or stale `lwpt.cfg` | Check the manifest and lock first. Run `lwpt install --offline` with matching sources, archives and proofs. Review the result and repeat frozen verification. |
| Missing archive or registry proof | Restore the exact committed bytes before trying offline recovery. An extracted tree alone cannot establish the archive identity. |
| Schema v3 | Use `lwpt repair` with the original manifest and committed inputs before changing dependencies. Review the v4 lock and refresh generated guidance. Follow the [upgrade steps](../user/consumer-guide.md#upgrade-from-lwpt-070-or-earlier). |
| Unknown newer schema | Stop and use a CLI that understands the schema. Do not edit the version number or discard the lock to make the check pass. |

Frozen verification compares the generated lines in order, including the
header, unit paths (`-Fu`) and include paths (`-Fi`). It accepts LF and CRLF
checkouts. Hand edits and embedded NUL bytes fail verification. Use the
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
  and duplication return 1 for a failed threshold. An error can also
  return 1. Require a valid report before interpreting a threshold.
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
| `test --inventory` | `lwpt.test-inventory` 2 |
| `test --report <file>` | `lwpt.test-report` 1 |
| `install --preview <name> --json` | `lwpt.package-files` 1 |
| `deps --json` | `lwpt.deps` 1 |
| `health --json`, `duplication --json` | `lwpt.analysis`, `schemaVersion` 1 and separate `command.schemaVersion` 1 for each payload |

See [build and test](../user/build-system.md), the
[package preview](../user/consumer-guide.md#choose-the-files-a-package-installs)
and [analysis](../user/health.md) for field semantics. The unversioned
`outdated --json` shape needs a decision before 1.0. Keep it pinned to the
CLI version until then.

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
   suites listed in the [test inventory](./testing.md). Exercise failed
   writes and interrupted publication as well as the successful path.
3. Audit the command inventory, manifest validation, machine reports and
   [decisions](../README.md) against the release candidate. Decide how to
   handle duplicate unit providers and unversioned JSON. Record exclusions
   or resolve incompatible plans before promising 1.x support.
4. Run release readiness on the exact candidate commit on `main`, including
   all six targets, installed starter checks, the documentation site and
   pinned setup in consumer CI. Record the evidence and resolve or
   explicitly waive findings before changing the pre-1.0 status.

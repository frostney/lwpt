# Carry a project edit across dependency installs

## Executive Summary

- A root project can keep a [dependency patch](../user/consumer-guide.md#patch-an-installed-dependency) in source control.
- The install transaction applies it to a private, filtered tree before hashing and publication.
- A separate lock digest identifies the patch. A clone still builds with plain FPC.

## Status

Implemented for [#169](https://github.com/frostney/lwpt/issues/169).
This extends [dependency edits](./0019-add-remove-subcommands.md) and
[package selection](./0058-package-file-selection.md). The retired
inline comments in ADR-0017 have no role in this feature.

## Context

A local fix can be necessary while a package author prepares a release.
Direct edits to the committed module fail verification. A later install
would discard the fix. Keeping an entire fork makes the difference harder
to review. Requiring an external patch program would add a runtime
dependency whose behaviour varies by platform.

## Decision

1. `lwpt patch <name>` verifies the installed project and copies the
   selected module to `.lwpt/edits/<name>/files/`. The private edit records
   the manifest, lock and installed tree it starts from. A local workspace
   member already has editable sources and cannot be patched, even under
   a different dependency name. Reserve the entire edits directory before
   the first install. Generated storage cannot alias a declared patch.
2. `lwpt patch <name> --commit` captures a deterministic, project-owned
   unified diff against the filtered local source or verified archive.
   A further commit replaces the full patch. The selected source plus
   that delta must reproduce the edited tree before publication. Capture
   and application need no external tools.
3. A root dependency's optional `patch` field names one project-relative
   file outside toolkit storage. A downloaded package cannot supply
   instructions for the root project. Patches can add, change or remove
   text files. Package manifests, ignore files, links, binary changes and
   paths outside the tree are refused.
4. The resolver keeps the original archive and its digest. It applies the
   delta after the dependency graph stabilizes and before computing
   `computedHash`. It accepts an exact match at the expected offset or a
   unique exact match elsewhere. It never drops context to force a match.
   Preview uses the same operation and identifies affected paths.
5. The optional v4 `patchHash` identifies the LF-normalized patch bytes.
   Unpatched dependencies need no new field. Frozen verification checks
   the patch identity and installed tree. Offline restoration checks the
   result against the lock. An older binary that does not understand
   patches cannot reliably reinstall such a project.
6. Capture includes the patch file in the install journal under the same
   writer lock as the manifest. Failure and crash recovery restore a
   replaced patch or remove a newly created one only while its content
   still matches the proposed publication. Retain the user's editable
   copy, including any save during installation. Recheck local and
   workspace snapshots while rollback remains possible. A file link can
   start resolving, or see new bytes, when the patch appears.

## Consequences

Review and commit the manifest, patch and generated state together.
The [zero-install contract](./0002-lwpt-namespace-zero-install.md)
continues to hold. A conflict identifies the dependency, target and hunk.
Removing a dependency prunes generated state as usual. It leaves authored
patches and uncommitted edits in place for the project to keep or delete.

The command name reserves `patch` for dispatch. Rename a run task with
that name before upgrading. Only the declared text-diff subset is supported.
Files and patch input are bounded to 16 MiB and 250,000 lines each.
Repeated context can make relocation expensive. Each target has its
own limit of four million line comparisons. Refresh the patch against
current sources if matching exceeds that limit. An installed module
must retain at least one file so version control can reproduce it.
A patch destination inside a selected local package must be excluded
by that package's filters.
Renames are represented by removal and addition. File modes, empty-file
creation or deletion, and arbitrary Git patch metadata are outside this
format.

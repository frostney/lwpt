# Every install prunes the archives its lock replaces

> **Amended by [ADR-0070](./0070-one-x-baseline.md) for 1.x.**
> The archive pruning rules still apply to installs. Repair no longer
> performs the schema upgrade described below.

## Status

Accepted on 2026-11-29 by the maintainer. Issue
[#476](https://github.com/frostney/lwpt/issues/476). Amends
[ADR-0019](0019-add-remove-subcommands.md), which kept lockfile-diff pruning
out of plain `lwpt install`, and the
[ADR-0039](0039-outdated-update-subcommands.md) clarification that repeated
that rule.

## Executive Summary

- Every install transaction that resolves online, plain `lwpt install`
  included, deletes the archive of a package that stays in the lock when the
  new lock no longer refers to the archive the previous lock referenced.
  A hand-edited version bump followed by `lwpt install` therefore removes
  the bumped package's old archive, as `lwpt add <source@new-version>` does.
  Unlike `add`, it keeps the module and archive of any package the bump
  drops from the lock, such as a transitive dependency no longer required.
- Plain `install` deletes nothing else. It never removes a module tree, never
  removes anything of a package that left the lock, and never removes an
  archive that no lock diff names.
- The deletion uses `add`'s path: it runs under the install lock, after the
  lockfile and cfg are written and before the transaction commits, and each
  deleted archive is first retained in the transaction's crash journal. A
  failure rolls it back; after a crash, `lwpt repair` restores it.

## Context

[ADR-0019](0019-add-remove-subcommands.md) introduced lockfile-diff pruning
for `add` and `remove`, and [ADR-0039](0039-outdated-update-subcommands.md)
extended it to `update`. It deferred pruning in plain `install`: "an install
after a hand-edit would silently delete committed state", which deserved its
own decision.

Meanwhile a hand-edited version bump plus `lwpt install`, the path ADR-0039
names as the documented alternative to `add`, left the replaced archive in
the committed `.lwpt/archives/` (#476). `install --frozen` still passed, so
nothing reported it, and every later hand bump added another obsolete
committed archive. `lwpt add` with the new version removed it; the only
difference between the two paths was whether the transaction also wrote the
manifest.

The archive a version bump replaces is not user state. Its path is derived
from the package name and the locked ref (`<name>-<safe-ref>.tar.gz`), only
the install transaction writes it, and once the lock stops referring to it
nothing reads it: `--frozen` and `--offline` verify and restore from the
archives the current lock names.

## Decision

### What plain install prunes

The install transaction compares the lock it loaded at the start
(`OldLock`) with the graph it is about to commit (`Resolved`), as the
mutation transaction does. For plain `install`, a path is pruned only when
all of these hold:

1. The package is in both locks (names compared case-insensitively, as the
   rest of the diff does).
2. The path is the archive the previous lock entry referenced, and it exists
   (a link counts and is never followed). Local-path and workspace entries
   have no archive and contribute nothing.
3. No entry of the new lock refers to that path. A path that a new entry
   names under a different spelling on a case-insensitive filesystem, or
   that another package's new entry reuses, is kept, exactly as in
   `CollectOrphanedPackagePaths` for `add`.

This covers a bumped version or tag, a different commit pin, and a package
whose source moved to a local path. A URL source keeps its archive path
(`<name>-url.tar.gz`) and is replaced in place, so it never needs pruning.
Registry proof documents are unaffected: every install already publishes
exactly the proofs its lock references
([ADR-0051](0051-registry-dependency-sources.md)).

### What plain install keeps

- **Module trees.** A package that stays in the lock has its module tree
  replaced in place by the resolution publication. Plain `install` never
  deletes a module tree.
- **Packages that left the lock.** A dependency deleted from `lwpt.toml` by
  hand, or a transitive dependency no longer required, keeps its module tree
  and archive under plain `install`. Removing them is `lwpt remove`'s job;
  `add`, `remove` and `update` keep the full lockfile diff of ADR-0019.
- **Archives no lock diff names.** An archive stranded by an earlier install,
  or one the previous lock never referenced, stays. An unchanged re-install
  has an empty diff and deletes nothing.

### Crash protection

Plain `install` reuses the mutation transaction's pruning step
(`RetainOrphanedPackagePaths`), restricted by a prune scope:

- It runs inside the cross-process install lock, after `lwpt.lock` and
  `lwpt.cfg` are written and before the transaction writes its commit
  marker.
- Each archive is copied into the transaction's rollback root under
  `.lwpt/tmp/` and validated before it is deleted, and a `.rollback` marker
  records where it came from.
- Paths are collected once per directory entry: two lock keys that differ
  only in case can name one archive on a case-insensitive filesystem, and
  journaling it twice, once with its bytes and once as absent, would let
  recovery restore it and then delete it again. A case variant counts as a
  separate path only when its directory lists both names. The listing
  never follows links, so a dangling archive link is deduplicated too, and
  an absent case variant is never collected, so it cannot hide the real
  archive on a case-sensitive filesystem.
- A failure later in the transaction restores the archive with the lockfile,
  cfg and modules. A crash leaves the rollback root uncommitted and the
  install lock file behind. A later install refuses that lock; `lwpt repair`
  takes it over once its owner is provably dead
  ([ADR-0053](0053-install-lock-ownership-and-reclamation.md)) and restores
  every journaled path, the pruned archive included.

### Modes

- **`--frozen`** prunes nothing. Frozen verification takes no rollback
  snapshot, runs no recovery and writes nothing; its contract is unchanged.
- **`--offline`** prunes nothing. It restores the locked selection from
  committed archives and leaves `lwpt.lock` unchanged, and it fails before
  publication when the manifest no longer matches the lock, so its lock diff
  is empty.
- **`lwpt repair`'s schema upgrade** prunes nothing: it re-derives every
  locked module without changing a version
  ([ADR-0052](0052-lockfile-schema-v4-framed-tree-digest.md)).
- **`add`, `remove` and `update`** keep the full lockfile diff.

## Non-goals

- Reaping archives that are already stranded, by an install before this
  decision or otherwise. That needs a rule for which `.lwpt/archives/` files
  the toolkit may claim without a lock diff to name them; a later issue can
  take it up.
- Pruning everything orphaned by a hand edit (module trees and archives of
  dependencies that left the lock). Plain `install` keeps those.

## Considered options

- **Keep plain `install` non-pruning and document `lwpt add` as the way to
  bump.** Rejected: the documented hand-edit path silently accumulates
  committed archives that `--frozen` never reports.
- **Every install prunes everything the lock diff orphans, as `add` does.**
  Rejected: an install after an accidental or in-progress manifest edit
  would delete committed module trees of dependencies that left the lock.
  ADR-0019's concern applies to that state; it does not apply to an archive
  that only the replaced lock entry referenced.
- **Delete the replaced archive without journaling it.** Rejected: a crash
  between the lockfile write and the commit would leave the previous lock
  restorable but its committed archive gone, so `--frozen` would fail on the
  restored state.

## Consequences

- AGENTS.md's install-lock and committed-state rules name plain `install`'s
  replaced-archive pruning beside `add` and `remove`'s lockfile-diff pruning.
- `TOrphanPruneScope` in `LWPT.Install` selects the full diff, replaced
  archives only, or nothing. The test build's
  `LWPT_TEST_HALT_AFTER_ORPHAN_PRUNE` seam ends the process right after
  pruning, before the commit marker, so a test can prove that `lwpt repair`
  restores the pruned archive
  ([ADR-0044](0044-test-seams-only-in-test-builds.md)). The seam is listed
  in `tests/test-seam-markers.txt`.
- A project that relied on plain `install` keeping a replaced archive must
  restore it from version control; nothing in LWPT reads it.

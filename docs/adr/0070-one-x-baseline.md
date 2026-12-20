# Start 1.x with the current project formats

## Executive Summary

- Compatibility starts with 1.0. A matching project needs no conversion.
  The CLI does not migrate 0.x state.
- Read lock schema v4 with complete dependency identities. Preserve a
  checkout when its lock cannot be read. Repair recovers interrupted
  installs and cleans caches.

## Status

Implemented in [the installer](../../source/LWPT.Install.pas) and
[transaction recovery](../../source/LWPT.InstallJournal.pas). The
[lockfile tests](../../tests/integration/LockSchema.Test.pas) cover
interrupted installations and unsupported saved locks.

This decision supersedes the conversion and older lock reader
rules of [ADR-0052](./0052-lockfile-schema-v4-framed-tree-digest.md),
the upgrade after recovery in
[ADR-0053](./0053-install-lock-ownership-and-reclamation.md) and
the old forwarding list exception in
[ADR-0068](./0068-compiler-search-order.md). It also supersedes the
migration instructions in
[ADR-0008](./0008-lockfile-schema-v2-archive-hash.md),
[ADR-0009](./0009-source-syntax-and-tag-resolution.md) and
[ADR-0054](./0054-install-prunes-replaced-archives.md). It sets the
starting point for the [1.x contract](../contributor/compatibility.md).

## Context

A conversion from v3 had to reconstruct every dependency using the
original sources, archives and registry proofs. It could produce a v4
entry that lacked the information the current resolver records. Every
subsequent install then had to decide which evidence it could infer.
A similar exception let a directory name at the end of a compiler
response file change how LWPT selected a platform-specific unit.

The 1.x promise starts with the formats that the 1.0 tools read and
write. The version of the CLI that produced a particular file cannot
establish that its contents are valid.

## Decision

Check the inputs directly. Require a v4 lock, a framed tree digest,
the source and its identity, and the fingerprint of the constraints
on each package. Require the full resolved commit for Git sources.
Keep the selection and verification rules for current packages,
including the registry proof checks. Refuse locks that lack the required
evidence. A new resolution could pick different versions.

Keep the current transaction journal. Before restoring the first entry,
verify every retained copy and check each destination against the
project's install outputs, including configured storage and authored
patches. A saved lock must pass the current lock reader. A first
install can record that the lock was absent. A pending journal needs
its transaction state and the earlier records implied by its write
order. Restoration has its own state because a successful restore
consumes a record. Check the remaining records again on a retry.
Reject an unsupported tree digest and preserve failed recovery evidence.
Repair has no dependency selection or conversion step.

Use the package table for project identity. Use single tables for
built-in sections. An array of tables must not silently remove a
workspace, redirect an install to default paths or drop dependencies
or targets. Named dependencies and build entries are strings or tables.

Use one search order for platform families and ordinary units in a given
response file. The installer writes generated search paths in FPC order.
Pass hand-written files to FPC as response files for tests too. Moving
the same paths to the command line reverses their priority. Keep the
forwarding directory last and preserve explicit compiler overrides.

Use the documented, versioned machine interfaces. The dependency updater
requires an integer version and the expected schema before it considers
an edit. Test selectors and the version 2 inventory describe test scope.

The [registry protocol](../user/registry-spec.md) has its own version.
This decision leaves accepted registry state, including the clock rules
for [mirrors](./0045-verified-registry-mirror.md), unchanged.

## Consequences

The CLI has no project converters for older releases. A project with
current files can verify them directly using `lwpt install --frozen`.
A damaged checkout needs its matching files or a tool that understands
them. Future changes must preserve the
[1.x compatibility contract](../contributor/compatibility.md).

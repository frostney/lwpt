# Let package authors omit files from installed copies

## Executive Summary

- A root `.lwptignore` opts a package into author exclusions.
- Consumers must retain the rules file and the package manifest.
- Preview explains each selected or omitted path without publishing state.

## Status

Implemented. Extends [ADR-0009](./0009-source-syntax-and-tag-resolution.md).

## Context

Consumers repeat exclusions for unit tests and fixtures. Some also select
a subdirectory of a repository to omit the root manifest and its dependency
graph. Inserting that manifest without warning can change resolution.

## Decision

A root `.lwptignore` opts the package into the
[author rules](../user/consumer-guide.md#choose-the-files-a-package-installs).
Retain it and the root `lwpt.toml`. Require the consumer to resolve a
conflicting manifest filter explicitly. Leave consumer-only packages alone.

Validate each source before applying the same selection policy to the staged
tree. Leave archive extraction and deferred links intact. A package author
cannot use exclusions to bypass source validation. Match files relative to
the source root and prune empty directories. A consumer can narrow the set.
It cannot restore a file the author omitted.

Preview selects one direct source from the working copy or the existing lock
and archive. It performs the same filtering and tree digest calculation in
temporary storage outside the project, configured state directories
and local source. It does not resolve a new revision or run install hooks.
Preview and verification reject ambiguous case variants in the lock.
Online installation can still clean up old lock entries.

## Consequences

No lock schema change is needed. The consumer globs still participate in
source identity. The original archive digest covers the author's exact bytes.
The filtered tree digest includes the rules file itself, even with no
patterns. Committing smaller module trees saves checkout and review work
but leaves download and committed archive sizes unchanged.

A single-repository package set needs one rule file at the archive root.
Keep the manifest and files needed by every exposed package there. Review
the preview, unit search paths and dependency graph before switching existing
consumers.

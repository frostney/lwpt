# Count a project-root file only when the compile can read it

## Executive Summary

- A file in the project root is a compiler input when a source, an option or
  the linker can name it. No other root file changes a cache key, blocks a
  publication or voids a test run.
- Where LWPT cannot tell what the compile reads, every root file counts, as
  before.

## Status

Implemented for [#595](https://github.com/frostney/lwpt/issues/595). This
extends [ADR-0077](0077-per-unit-input-records.md).

## Context

FPC searches its working directory for includes and units before the search
directories. LWPT runs FPC in the project root, so it hashed every file there
for each executable, for the shared units, for the check before publication
and for the input record of a test run. The rule was safe, but an edit to
`README.md` compiled every unit again, and a changelog written during
`lwpt test` voided the run.

## Decision

1. Collect every file name that FPC can look for: each include and unit that a
   source reached by the dependency graph names, with each extension that FPC
   tries, and the units that FPC imports by itself. A Pascal file with the name
   of a precompiled unit in the unit directories counts too, because another
   precompiled unit can import it.
2. A root file counts when it has one of these names, when the text of an
   option or option file contains its name, when it is an input of the
   compiler command, when a source links it, or when it is a linker file. Names compare without case.
3. A name counts also when another directory supplies the file now. A new root
   file that would win the search is therefore a change.
4. Every root file counts when the graph is uncertain, as ADR-0077 defines it,
   and when an option names a file only in part (`-Fm`, `-t`), names a place for
   tools by a relative path (`-FD`, `-e`, `-XP`) or can make the linker open further files
   (`-k`).
5. `lwpt test` applies the rule to each program with that program's own graph.
   The manifest, the cfg file and the lockfile always count.
6. Take only the source that the graph selected into the shared identity of
   the units. When a stored unit's source is gone, or another file now takes
   its place, recompile that unit and keep the others.

## Consequences

- An unrelated root file can be edited, added or deleted without a compile.
- An option that merely contains the name of a root file makes that file
  count. This can cost a compile, never a wrong result.
- A tool that reads a root file outside FPC, such as a hook, still has to
  declare it as an input.

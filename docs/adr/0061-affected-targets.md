# Explain which targets a change can affect

## Executive Summary

- Report the programs that may compile a changed source file.
- Also list the targets to run, including dependent builds and tests with unknown runtime reads.
- Inspect the working tree. Keep the full checks authoritative.

## Status

Implemented for [#490](https://github.com/frostney/lwpt/issues/490).
The [build guide](../user/build-system.md#inspect-the-impact-of-a-change)
shows the input formats. Before upgrading, rename any existing `[affected]`
task and update its callers. Command names are reserved regardless of case
when the manifest loads, including for unrelated commands.

## Context

A project can have a test that reads a second test's source and compares
it with an example in a manual. Changing one comment can leave the test
that compiled it green while the comparison fails. A compiler trace alone
cannot tell us which tests can detect a regression.

Likewise, a new file can change what a program compiles even when yesterday's
trace contains no reference to the file. A local `SysUtils.pas` could
override a system unit. A deletion or rename can expose a different file
in the same directory or later in the search.

## Decision

Start with the current [source observations](0060-source-dependencies.md).
Retain separate lists of direct or transitive compiler readers and suggested
targets. Include selected downstream build entries when a prerequisite is
affected. Keep every selected test for any change, even documentation. Keep
[ADR-0041](0041-verified-test-executable-cache.md) intact. No part of this
query runs a compiler, hook or test, records a verdict or changes execution.

Accept explicit events independently of version control. Check the old and
new path of a rename. Compare file names with the search locations for
units and includes, including unresolved names, inferred suffixes and
platform variants. Consider a possible change in search order, a declared
extra input, shared configuration, an unbounded input or a missing revision
reason to keep the full selected scope. An empty explicit input has no
targets. An empty Git comparison also has no targets when the query
can bound its inputs within the diff. A failed trace or an external input
retains the selected scope. A changed submodule or untracked nested
repository hides individual paths and requires the same fallback.

### Local Git

Only `--base` asks Git for the project-local diff. Resolve revisions to
commits first. Use local reads with optional locks, network protocols,
lazy fetching and interactive prompts disabled. Read NUL-delimited names,
include untracked files that Git exposes, and keep stderr separate. Use a
bounded wait. A failed lookup, unsupported diff record or incomplete read
keeps the whole selected scope. Dependency resolution and fetching remain
independent of the Git executable.

The compiler model describes the checkout on disk. A requested `--head`
must identify the checked-out commit with no visible changes under the
project. A Git query cannot prove the state of ignored files, generated
inputs, external tools or other projects. Supply those changes explicitly
or use full verification.

## Output and limits

`--json` emits one versioned `lwpt.affected` object. `changes` gives the
events. `readers` names entries whose observed source files intersect the
events. `targets` gives the suggested run, in selection order. A record has
a kind, name, source, reason, triggering path and a `via` chain where one
is known. `fallback` is null or an object with the reason and path for full
selection. `runtimeCoverage` is `unknown`. The path can be empty for a
failed revision lookup.

Analysis concerns current targets. A removed test is no longer runnable.
A changed manifest or lock cannot be evaluated against the previous build
graph. Inspect both checkouts separately to compare their readers. Invalid
input or an unreadable project can prevent target discovery altogether.
Treat command failure as a reason to keep the original checks.

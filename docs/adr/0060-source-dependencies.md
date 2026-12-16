# Inspect Pascal sources before choosing work

## Executive Summary

- Ask which source files a program or test can read and why.
- Keep search priority, unresolved names and uncertainty in the result.
- Build and test retain their existing validation and execution rules.

## Status

Implemented for [#489](https://github.com/frostney/lwpt/issues/489).
The [build guide](../user/build-system.md#trace-units-and-includes) has
examples. The new command reserves `deps` as a task name. Rename an existing
`[deps]` run task and its callers before upgrading.

## Context

Two programs can use different units in the same directory. Hashing the
entire directory protects the build, but it does not tell a developer which
program reads a changed include. Looking only at yesterday's paths also misses
a new unit earlier in the search order. A compiler trace answers this for
one concrete compilation, after setup and generation have already run.

## Decision

`lwpt deps` takes at least one build entry, test selector or Pascal source.
A build name wins over a filename. A test selector follows the runner's
discovery and ignore rules. Explicit `.pas`, `.pp`, `.p`, `.dpr` and `.lpr`
files use the project's default build paths, or local paths in a directory
without a manifest. Select builds in manifest order with their prerequisites,
then discovered tests, then sorted, distinct explicit files. Check the full
request before output. Invalid selectors, unreadable required files and
malformed options fail with a nonzero exit.

Reuse the driver's target, profile inputs, argument translation, configuration
reader and [unit selection](0059-target-qualified-units.md). Inspect the
development build. Omitted target components fall back to the host when a
driver would have to probe. Report that assumption. Tests use their own
support directories and options. The command neither probes tools nor
creates a build session. A compiler adapter without a static search model
reports a partial result. Generated files reflect the working tree at the
time of the query.

Use the translated FPC search operands once. When an entry moves to a
private directory, account for the original unit and include roots without
creating that directory. A generated forwarding unit follows the selected
family's priority. Ordinary units and includes follow FPC's response-file
order, even when the same configuration also supplied a forwarding view.

Scan both `uses` sections and recursive includes with the shared tokenizer.
A queue permits cycles. Cache token references within this command, keeping
uses fragments and ordinary files separate. Resolve names again for each
entry. Keep explicit `in` paths and the first matching source in search order.
Record directories examined through each match, including unsuccessful
lookups. A missing reference can belong to the RTL, an inactive branch or a
generator. It does not diagnose a failed compilation.

Union Pascal conditional branches by default. A repeated `--define NAME`
can restrict simple positive and negative symbol guards. It makes no claim
about unknown symbols, complex expressions, definitions changed by an
include or the compiler's own configuration. File fragments and unsupported
directives can require a wider search.

## Output and limits

The human report lists paths by target. `--json` writes one versioned
`lwpt.deps` object. `defines` records explicit assumptions. Each item in
`targets` identifies the kind, name, source, profile, target and prerequisite
names. `configurations`, `compilerInputs` and `generated` distinguish declared
or searched inputs from sorted source `files`. Every edge in `references`
records its kind, origin, line, spelling, optional explicit path, selected
path or null and searched directories. `uncertainties` explains limitations.
Report paths use forward slashes between components. External directories
can produce parent-relative paths or an absolute path on another drive.

These are source-level observations. A precompiled unit, system configuration,
macro-generated path, changed generator or runtime file can alter the actual
reads. An empty uncertainty list is no certificate of completeness. Compare
the result with the compiler and retain broad invalidation whenever a reader
can be missing. This command cannot skip builds or tests, change a cache key,
read Git history or store a test verdict. [ADR-0041](0041-verified-test-executable-cache.md)
continues to apply.

# Preserve manifest priority in generated compiler paths

> [ADR-0070](./0070-one-x-baseline.md) updates this decision for 1.x.
> The forwarding directory no longer changes how the CLI interprets the rest of the file.

## Executive Summary

- Choose the first matching configured unit or include directory.
- Emit generated paths in the order FPC needs when reading a response file.
- When upgrading from 0.12.1 or earlier, refresh generated paths offline
  and use the same CLI locally and in CI.

## Status

Accepted for [#248](https://github.com/frostney/lwpt/issues/248). This
clarifies [ADR-0059](./0059-target-qualified-units.md) for ordinary
files alongside target-qualified units.

## Context

Take two directories `one` and `two`, each containing `Greeting.pas`
and `choice.inc`, and place the program in a third directory. With
`units = ["one", "two"]`, an old `fpc @lwpt.cfg` build could compile the
second implementation while `lwpt build` compiled the first. Both
programs could pass their builds and behave differently. Swapping the
directories also swapped the disagreement.

FPC 3.2.2 [handles unit and include options](https://github.com/fpc/FPCSource/blob/release_3_2_2/compiler/options.pas)
in two ways. A command-line `-Fu` or `-Fi` appends to a list that takes
priority over file options. The same option in a response file
[prepends its directory](https://github.com/fpc/FPCSource/blob/release_3_2_2/compiler/cfileutl.pas)
as the compiler reads it.

## Decision

Resolve the project's unit roots in manifest order, followed by resolved
package paths. Retain the resolver's deterministic workspace order and
the order of unit roots within each package. Select qualified families
using that same order. Keep the generated forwarding directory at the
end of the response file so FPC reaches it first.

For multiple paths, install writes a comment identifying response order
and reverses the ordinary search lines. Build and test both pass the
generated response file to FPC. Keep a root already supplied there off
the command line, so an explicit path can override it. Other drivers
that need individual paths restore the logical declaration order.

FPC expands a wildcard inside a response file in a different order
from a command-line wildcard. For installed forwarding units and
dependency inspection, match the native response expansion on this
filesystem. When a wildcard reaches a directory already listed by an
earlier response line, FPC skips that match. A repeated literal path
moves back to the front. Capture the enumeration order for each
potential wildcard, including ones guarded by compiler-defined symbols.
Use explicit directories to specify a portable priority.

A legacy generated list with forwarding units uses the old declaration
order. Recognize that format within its own file. When a hand-written
response includes a generated file, each keeps its own ordering rules.
Never reverse arbitrary compiler options or conditional directives.
Use the driver's defines when following includes. Before publishing,
verify the generated paths used to remove duplicate manifest options
against the current active configuration.

Rejecting duplicates would break projects that deliberately shadow a
package unit. Changing the manifest convention would reverse the existing
build and target-variant precedence. Expressing that convention in the
response file keeps direct FPC use possible without another tool.

## Consequences

The response file is generated state. A frozen check on an older file
can require `lwpt install --offline` even when no package or v4 lock
entry changed. Review and commit the regenerated file and any referenced
variant generation. Keep authors and CI on the same writer version.
A project that relied on a later directory winning in plain FPC should
move that directory earlier and verify the resulting program.

The guarantee covers configured paths. FPC still has implicit search
locations beside a program or including source. Keep competing files
out of those locations and use a clean compiler output directory.
Additional command-line paths, manually flattened options and custom
configuration files can change the result. Apply the same explicit
options to each invocation when comparing results.

The [unit-variant tests](../../tests/e2e/UnitVariants.E2E.Test.pas)
compile both directory orders, check ordinary installed workspace
providers and target-qualified siblings, run the resulting executables,
and compare the compiler inputs reported by `lwpt deps`.

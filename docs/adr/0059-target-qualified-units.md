# Select Pascal unit implementations by the requested target

## Executive Summary

- Keep a common unit and optional Darwin, Unix or Windows siblings.
- Use the requested target and preserve search priority across directories.
- Stage selected sources privately for each compile and verify the choice before publication.
- Commit relative, conditional includes for checkouts that use FPC alone.

## Status

Implemented for [#284](https://github.com/frostney/lwpt/issues/284).
See the [user guide](../user/build-system.md#platform-specific-units)
for the selection table and checkout instructions.
[ADR-0068](./0068-compiler-search-order.md) defines how the same
priority applies to generated response files and inline options.

## Context

A large platform implementation is hard to maintain inside nested
compiler directives. Today an ordinary unit search for `Greeting` has no
reason to look for `Greeting.Windows.pas`. A checkout also needs to work
with FPC alone, including when a dependency supplies the implementation.
Selecting once on the machine that installed it would bind cross-builds
to the wrong platform.

## Decision

`LWPT.UnitVariants` inspects unit directories in lookup order. A family
needs a common unit and at least one qualified sibling. Validate all
members, including those for other platforms. Reject duplicate names,
conflicting spellings, unclear headers and mismatched declarations.
An ordinary unit in an earlier directory takes precedence over a family
in a later one. Namespaces remain meaningful when there is no common
file. An explicit program continues to use its own source path.

For a build or test, select on the OS in the neutral build request.
Give the driver a directory of canonical unit names whose includes
point to the live sources. Drivers receive the prepared request,
including its search paths. Delphi places installed directories before
the project's explicit paths. Blaise and Lakon place them after.
Resolve these paths before translating them to compiler-specific flags.
FPC searches the process and entry
directories first. When either would shadow the selected unit, stage
an entry include or relocate the compiler process and resolve paths
from the original root. Restore the root and entry directory in that
order. Never change the parent process directory. This keeps concurrent
targets independent and avoids preloading units, which could change
initialization order.

When a compiler uses a staged response file, include its ordered
contents in the selection identity. A preprocessor flag can change the
program even if it leaves the selected filenames unchanged. Resolve
target macros in configuration includes using the same concrete OS
name that FPC receives for a neutral Windows target.

Input fingerprinting and ordered lookup share the response-file bytes
and option grammar. The fingerprint watches all candidate paths. Lookup
selects the first active include in its configuration context. A test
keeps configuration directives in a response file, since flattening
them into arguments would also enable inactive options. Generated paths
use the order recorded at installation for both builds and tests.
Keep the first unit when a later path adds a qualified sibling.

The cache request includes the target and selected relative paths.
The ordinary input snapshot still covers source and include contents,
so an edit to another implementation may conservatively invalidate a
result. Invocation paths belong to staging and stay out of cache keys.
The resolver accepts `.pas`, `.pp` and `.p`. Selection never removes a
source from a tool's existing scope. The formatter visits `.pas` files.
Analysis includes `.pas` and `.pp`. Use `.pas` for full tooling coverage.

## Compiler-only checkouts

Installation builds conditional forwarding units with paths relative
to their generated directory. FPC evaluates its target defines at
compile time. The response file places this directory last because FPC
prepends the paths it reads from a response file. LWPT uses the live
selection instead, even after the last variant disappears.

Publish a complete, content-addressed directory under `.lwpt/variants/`
before replacing `lwpt.cfg`. Check existing contents before reuse and
verify the configured generation during frozen installation. An
interrupted install can leave an unreferenced directory. Readers of
an older response file may still need it, so installation leaves prior
generations in place. A checkout only needs the referenced generation.
Keep compiler outputs elsewhere.

FPC alone retains its own lookup rules. A generic unit in the working
directory or beside the main source takes priority over `-Fu`. Place
families under a separate unit directory to use the compiler directly.
Rewriting the generic file, copying into installed modules or injecting
an implicit unit into every program would change existing source or
runtime behavior.

## Verification

The unit tests cover target precedence, missing fallbacks, namespaces,
declaration errors and search order. End-to-end tests execute programs
before and after edits, move a checkout with two kinds of dependencies,
compile with FPC alone, reject a changed forwarding unit and rebuild the
missing generation offline.

# Group uses clauses by origin on request

## Executive Summary

- Keep author order by default. Let projects [choose grouping and sorting](../contributor/code-style.md#uses-clauses) independently.
- Use the manifest and host compiler installation to classify units.
- Keep the order of annotated clauses. Treat unknown names as packages.

## Status

Implemented for [#317](https://github.com/frostney/lwpt/issues/317).
The [formatter scope decision](./0007-formatter-scope-manifest-declared.md)
still determines which files the formatter may change.

## Context

Last-listed units can shadow earlier declarations. Moving a unit can also
move its initializer. A project prefix or a static list of library names
cannot tell where a unit came from. A selected file can import units that
are outside the selected files, including excluded sources.

## Decision

An omitted pair of settings preserves the original order and grouping. Setting one of
`group-uses` and `sort-uses` supplies the other's default. Specifying both
makes their effects independent. Grouping retains the input sequence within
each group unless sorting is enabled. Comments and compiler directives pin
a clause even when both settings are enabled.

Build one origin map per invocation, only when grouping. Index direct unit
filenames in `[package].units`, workspace members' unit roots and installed
package directories on the generated `-Fu` path. Prefer a project filename
over a package and a package over the host library. An explicit `in` path
selects a project unit if its parent is a declared project unit directory.
Interpret that path from the project root, the compiler's working directory.
Leave other explicit paths with packages.

For remaining names, ask the host FPC for its expanded unit paths once.
Run the probe in an empty temporary directory with an absent source, no
linker or assembler, a three-second timeout and at most 1 MiB of output.
Never invoke a project's compiler profile or build hooks. Use the target
tree containing `system.ppu` to identify shipped libraries.

Some compiler packages put both low-level platform units and `SysUtils`
in the same directory. In that directory, use the largest set of units
whose dependencies stay within it after removing `SysUtils`. Those units
form group one. The rest of the shipped units form group two. Read only
the dependency entries of FPC's PPU formats 207 and 208. Bound input to
16 MiB per unit, 64 MiB in all and 1,024 imports per unit. The
[entry definitions](https://github.com/fpc/FPCSource/blob/release_3_2_2/compiler/entfile.pas)
and [unit writer](https://github.com/fpc/FPCSource/blob/release_3_2_2/compiler/fppu.pas)
describe these records.

## Consequences

This is a formatting convention. It cannot prove which declaration the
compiler will bind. Other targets, aliases, search options, or incomplete
installations can yield different groups. An unknown PPU format leaves
compiler units in the library group. If the metadata budget is exceeded,
all compiler units stay in the library group. With no compiler, unclassified names
stay with packages. The formatter can still run. Pin the host toolchain and
restore packages in CI when enforcing grouped output.

Sorting alone and the default policy require no compiler probe. The index
is discarded after each invocation. No search paths or intermediate files
are added to the project.

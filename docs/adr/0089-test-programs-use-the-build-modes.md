# Test programs use the build modes

## Executive Summary

- `lwpt test --mode dev|release` compiles test programs with the flags that
  `lwpt build` has for that mode. The default is `dev`.
- `[test] flags` come after the flags of the mode and can undo them.
- Release mode leaves out `-B` for test programs, so that they share units.

## Status

Implemented in the [FPC driver](../../source/LWPT.CompilerDriver.FPC.pas) and
the [test command](../../source/LWPT.Command.Testing.pas) for
[#676](https://github.com/frostney/lwpt/issues/676), and pinned by the
[flag tests](../../tests/integration/TestFlags.Test.pas) and the
[unit cache tests](../../tests/e2e/UnitCache.E2E.Test.pas).

## Context

`lwpt test` passed the flags of neither mode to FPC. A test program had no
range checks, stack checks or assertions unless the project listed the flags,
while the Delphi and Blaise drivers used their development settings and hooks
were told that the mode was `dev`
([ADR-0076](./0076-hook-build-context.md)). A project could not test both with
checks and as it ships, because `[test] flags` is one fixed list.

## Decision

Use the two modes of a build, with the same names, flags and default. Tell
test hooks the mode of the command. The mode reaches the compiler arguments,
so each mode has its own cached programs and its own unit sets.

A release build passes `-B`, which compiles every unit again. Test programs
omit it. The unit cache verifies each unit it provides against its sources and
the compiler arguments, and `-B` would discard that unit for every program.

## Alternatives

- **Keep a plain `lwpt test` without mode flags.** It would leave a third mode
  without a name, which hooks could not be told about.
- **Flags for each mode in the manifest.** A project would have to copy the
  flags of the build modes and keep them equal.

## Consequences

A plain `lwpt test` can find range errors, stack overflows and failed
assertions that it did not report before. A project that does not want a check
turns it off with `-Cr-`, `-Ct-` or `-Sa-` in `[test] flags`. Programs run
without optimization by default. `lwpt deps` and `lwpt affected` keep
describing the development mode.

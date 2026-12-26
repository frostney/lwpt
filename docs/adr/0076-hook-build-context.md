# Tell hooks the build mode and target

> **Amended by [ADR-0089](./0089-test-programs-use-the-build-modes.md):** test hooks get the mode of the command, not always `dev`. An entry whose `target` uses `{platform.os}` or `{platform.arch}` passes the names those give, such as `windows`, not the compiler's.

## Executive Summary

- Build and test hooks receive the mode and the target as environment
  variables.
- A hook with declared inputs and output runs again when either changes.
- `lwpt build` writes the version include before the first prebuild hook.

## Status

Implemented in the [hook runner](../../source/LWPT.Command.Common.pas) and the
[build command](../../source/LWPT.Command.Build.pas) for
[#600](https://github.com/frostney/lwpt/issues/600), and pinned by the
[hook tests](../../tests/integration/Hooks.Test.pas). This extends the
execution model of [ADR-0011](./0011-build-lifecycle-hooks.md). The current
contract is in the
[build guide](../user/build-system.md#what-a-hook-knows-about-the-build).

## Context

Only the per-entry postbuild hook knew anything about its build. A generator
that writes other code for a release, or a step that applies to one target,
had to guess from its caller. The version include was generated after the
global prebuild hooks, so on a fresh checkout such a hook could not read it.

## Decision

Pass `LWPT_BUILD_MODE` and four `LWPT_BUILD_TARGET_*` variables, one for each
field of an entry's `target`. Placeholders were the alternative. They are
expanded when the manifest loads, before the mode of an invocation, the
compiler's default target or `FPC_TARGET_*` is known.

Always set all five. A variable is empty when nothing applies: a whole-build
hook covers entries with different targets. An inherited value from an
enclosing LWPT command therefore never reaches a build or test hook.

Name the target as the build request does, in the compiler's vocabulary
(`win32`, `i386`), not that of `{platform.os}` and `{platform.arch}`, which
describe the host.

Ask the compiler for its default target before an entry's prebuild hooks run.
Such a hook may still create or replace the compiler, so the question goes to
a separate driver. The entry's compile asks again. When the compiler cannot
answer yet, the variables it would have filled stay empty.

Include the five values in the declaration that a gated hook's run record is
made for. Session-private values such as `LWPT_BUILD_OUTPUT` stay out of it.

Generate the version include first, and again after the global prebuild hooks,
so that a hook which clears generated files still cannot remove it from the
compile.

## Consequences

An entry with prebuild hooks and no explicit target asks its compiler once
more. A gated hook whose output does not depend on the mode is still run again
when a project alternates between modes. One output has one run record, so
sections that declare a generator for the same output but have different
targets, such as `[prebuild]` with none and `[pretest]`, also run it again when
they alternate. A gated entry prebuild hook that creates its own compiler runs
once more on the next build, which can name the target. Gated build and test
hooks run once after upgrading, because their earlier records name no mode.

# Declare shared libraries in the manifest and name them for their platform

## Executive Summary

- `kind = "library"` marks a build entry as a shared library.
- LWPT derives the file name from the output base, the target and an optional
  interface version. An output with an extension names the file itself.
- The library records its published name, never the staging path.

## Status

Implemented in [`LWPT.BuildOutput`](../../source/LWPT.BuildOutput.pas), the
[manifest](../../source/LWPT.Manifest.pas) and the
[build command](../../source/LWPT.Command.Build.pas) for
[#633](https://github.com/frostney/lwpt/issues/633), and pinned by the
[library tests](../../tests/e2e/SharedLibrary.E2E.Test.pas). The current
contract is in the [build guide](../user/build-system.md#build-a-shared-library).

Extends the build entries of [0013](./0013-run-subcommand-and-build-rename.md),
the private staging of [0020](./0020-isolated-build-sessions.md) and the build
request of [0022](./0022-compiler-neutral-build-request.md).

## Context

LWPT compiled a `library` source as if it were a program. The compiler wrote it
to a private staging path, and LWPT then published the file under the declared
output, without the prefix and ending that a platform's linker looks for. On
macOS the linker had recorded the staging path as the library's install name,
so a program linked with the library looked for a file that no longer existed.

## Decision

State the kind in the manifest. Commands that never open the source, such as
`build --list`, and an entry whose source does not exist before its prebuild
hook still need it. The build compares the kind with the source's header and
refuses a mismatch, so a missing key cannot publish a badly named library. Only
a header inside a conditional block, or one that an include may hold, is left
to the compiler.

Derive the name instead of asking for one per target. Linux and the BSDs put
the version after `.so`, macOS puts it before `.dylib`, and Windows has only a
convention, for which LWPT uses `name-1.dll`. An output that already has an
extension names the file, which covers plug-ins such as `engine.node`.

Carry the recorded name in the versioned build request as
`outputs.linked_name`. It is written only for libraries, so the request schema
and the cache keys of programs stay as they are. A driver that cannot record
the name has to fail:

- On macOS, FPC's linker takes the name as `-install_name`. The entry's own
  flags come later and can still replace it.
- On Linux and the BSDs, FPC passes the staged file's name as the soname after
  every other linker option, so LWPT names the staged file after the soname.
  FPC keeps `-soname` and the name within 80 characters; LWPT refuses a name
  above 72.
- Windows programs find a DLL by the name in their import library. LWPT records
  nothing there, and a postbuild hook makes the import library.
- Delphi builds libraries for Windows only, and Blaise and Lakon none.

Making import libraries inside LWPT was rejected. It would need a tool from
Microsoft or LLVM on every Windows machine, for a file that only C and C++
projects use.

## Consequences

A project that built a `library` source as a program entry has to add the key,
and its published file changes its name unless `output` has an extension.

The staged file and the published file can have different names. Hooks that
expand `{item.output}` or read `LWPT_BUILD_OUTPUT` get the right one.

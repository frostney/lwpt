# Share units between test programs when the compiler command is pinned

## Executive Summary

- LWPT reads the file behind a configured compiler command. When it is FPC
  itself, test programs share compiled units as they do with the default
  command.
- A profile can state with `program-independent = true` that its wrapper
  compiles every program with the same options.
- Any other wrapper keeps one unit set for each test program.

## Status

Implemented for [#598](https://github.com/frostney/lwpt/issues/598). This
replaces the sentence of [ADR-0065](0065-private-fpc-unit-reuse.md) that keeps
the units of each program apart for every configured compiler command.

## Context

A configured command can be a wrapper that looks at the program name and adds
options that LWPT never sees. LWPT therefore kept a unit set for each test
program as soon as a profile named a command. It also refused to reuse units
for a command with a name other than `fpc` or `ppc*`. A project that pins its
compiler by path paid for both limits, although its command was FPC itself.

## Decision

1. Recognise FPC by the content of the resolved file. The file has to be a
   native program that carries the message text of the `ppc*` compilers, or
   the two error texts of the `fpc` driver. These texts are the same from FPC
   3.0.4 up to the development version. The file name does not count.
2. Treat a recognised command like the default one everywhere: its options are
   known, it reads no undeclared file, and its test programs share units.
3. Treat every other file as a wrapper, an unreadable one and a compressed
   compiler included. The error is then a slower build, never a wrong result.
4. Add the key `program-independent` to a compiler profile. It allows sharing
   between test programs and lifts the check of the name. It does not make the
   options of the wrapper known, so the other precautions for wrappers stay.

## Alternatives

- **Compile the options of every program through the wrapper and compare
  them.** LWPT cannot see what a wrapper passes on.
- **Trust the name `fpc`.** Many machines have a script of that name.
- **Ask the command for its version.** A wrapper passes the question on and
  gives the answer of the compiler.

## Consequences

- A project can pin a compiler by path and keep all reuse.
- A wrong `program-independent` statement can give a test program units that
  were compiled for another one. The user guide says so beside the key.

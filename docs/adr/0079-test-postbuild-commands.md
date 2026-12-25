# Run a command on each linked test program

## Executive Summary

- `[test.postbuild]` names commands that `lwpt test` runs on test programs
  after linking and before their run.
- `programs` narrows a command to some programs, and `link-files` gives it the
  linker map and object files.
- The command runs every time, on a compiled and on a reused program alike.

## Status

Implemented in the [test runner](../../source/LWPT.Command.Testing.pas) for
[#602](https://github.com/frostney/lwpt/issues/602), and pinned by the
[postbuild tests](../../tests/integration/TestPostbuild.Test.pas). This extends
[ADR-0011](./0011-build-lifecycle-hooks.md) and
[ADR-0077](./0077-link-files-for-postbuild-hooks.md), and amends the rule in
[ADR-0035](./0035-runtime-test-registration-inventory.md) that an inventory
runs no hooks. The current contract is in the [testing guide](../contributor/testing.md#change-a-test-program-before-its-run).

## Context

An entry's postbuild hook can finish a program that the compiler cannot
finish, such as one that needs a SafeSEH table on 32-bit Windows. Test programs
had no such step. `[pretest]` runs before they exist and `[posttest]` after
they ran, so they ran without what the released program has.

## Decision

Use the hook entry as it is and put it where the test programs are configured.
`[test.postbuild]` is to a test program what an entry's `postbuild` is to that
entry, with the same environment variables. A new kind of step would need its
own command, argument and environment rules.

Select programs with globs, all of them by default. A test program has no
entry of its own to carry the hook. A glob that matches no discovered program
is an error, since a renamed program would otherwise run without its step.

Store the program in the cache before the command changes it, and run the
command on every run. The cache then never holds a changed program, so another
command or another input of it takes effect at once. The alternative was to
store the changed program and to declare all inputs of the command. A
forgotten one would then keep an outdated program. `inputs` and `output` are
therefore not accepted here.

Fail the program, not the run, when its command fails. The program is not run
in that state. `[test] timeout-seconds` limits the command too, because one
that never ends would stop the run just as a program would. Each command has
the full limit to itself.

Run the command for `lwpt test --inventory` as well. That query starts each
program, and a program may not start without its command. It still suppresses
all other hooks ([ADR-0035](./0035-runtime-test-registration-inventory.md)).

## Consequences

The command's time is added to every program it runs on, also when nothing was
compiled. Commands for different programs run at the same time, so they must
not share files that they write. Programs whose command asks for link files
have their own cache entries and compile with a map. `lwpt affected` selects
every target in a project with such a command when its query includes test
programs, as for every hook that declares no inputs
([ADR-0061](./0061-affected-targets.md)): the command may read any file.

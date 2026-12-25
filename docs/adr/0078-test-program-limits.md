# Limit test programs and give each its own temporary directory

## Executive Summary

- `[test] timeout-seconds` limits the run of each test program.
- Every test program gets an empty temporary directory that LWPT removes.
- `[test] fail-on-leftovers` turns anything left there into a failure.

## Status

Implemented in the [test runner](../../source/LWPT.Command.Testing.pas) and
[`LWPT.TestTemporary`](../../source/LWPT.TestTemporary.pas) for
[#601](https://github.com/frostney/lwpt/issues/601), and pinned by the
[limit tests](../../tests/integration/TestLimits.Test.pas). The current
contract is in the [testing guide](../contributor/testing.md).

## Context

A test program that never ended kept `lwpt test` running until the surrounding
job was cancelled. The result then named no program. Programs also shared the
system's temporary directory, so parallel programs could meet each other's
files, and a program that never cleaned up went unnoticed.

## Decision

Set the limit in the manifest, in seconds, with none by default. A project
knows how long its programs may take, and LWPT cannot choose a value that is
right for all of them. The limit covers the program's run, not its compile,
which has [a limit of its own](../contributor/tooling.md#environment-variables). The runner ends the
process group on Unix and the job on Windows, as it does for a cancelled run. A
Unix process that starts a group of its own is outside that. A group or job that
it could not end is an internal error, not a time-out, because something is
still running.

Report a time-out as a state of its own, `timed-out`, in version 1 of the test
report. The state only appears in projects that set a limit. A reader treats a
state that it does not know as a failure. An older LWPT does not replace a
report with this state.

Always provide the temporary directory. It needs no setting, because a program
that uses the usual variables notices only that the directory is empty. Set
`TMPDIR`, `TMP` and `TEMP`, because platforms and runtimes read different ones.

Create it in the system's temporary directory, not in the build session. A
test often puts a Unix socket, a compiler's output or a scratch project there.
A session path is long enough to break the path limits of the first two, and a
scratch project below the project root would find the outer project's files. The
session is used, with a warning, only when the system's directory is not
[safe to use](./0036-per-user-dependency-archive-cas.md).

Leave the check for leftovers off by default, since many existing suites rely
on the system to clean up. It looks at a program that passed. A failing program
often stops before its own cleanup, and its real failure should stay visible.

## Consequences

Test programs that exchanged files through the system's temporary directory
need another place for them. A run that is killed outright can leave one
directory per running program in the system's temporary directory.

# Confirm process group exit on macOS

## Executive Summary

- On macOS, a signal can fail with `EPERM` after the last child exits.
- The process owner still collects the child's exit status.
- Only a missing group proves cleanup succeeded. A persistent permission
  error is a failure.

## Status

Implemented in [process tree cancellation](../../source/LWPT.ProcessTree.pas)
for [#547](https://github.com/frostney/lwpt/issues/547). This qualifies
the permission error rule in [ADR-0025](./0025-cascading-process-tree-cancellation.md)
on macOS.

## Context

When a compiler exceeds the trace output limit, LWPT ends its process
tree before trying the build without tracing. If the compiler has already
exited but its parent has yet to collect the status, macOS can still
report the group as present and reject a signal. Treating that rejection
as final loses the output limit diagnostic and prevents the fallback.

## Decision

After `EPERM` on macOS, use the existing bounded membership check in
ordinary and forwarded cancellation. An `ESRCH` result confirms that the
group has gone. A probe that returns `EPERM` still counts as a present
group. When it persists to the end of the wait, report both the remaining
group and the permission error.

## Consequences

The parent keeps exclusive ownership of the child exit status. The
acknowledgement deadlines and escalation bounds stay unchanged. A lasting
permission denial may take the full cleanup interval to report. Other
signal errors keep their previous handling.

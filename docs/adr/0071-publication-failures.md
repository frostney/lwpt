# Permanent registry publication failures

## Executive Summary

A publisher stops when the proposed checkpoint exceeds the history budget
or the origin cannot verify its stored state. Both need operator action.
The response distinguishes history capacity from space for pending uploads.

## Status

Implemented in [publication](../../source/LWPT.Registry.Publication.pas)
and the [client](../../source/LWPT.Registry.Publish.pas) for
[#385](https://github.com/frostney/lwpt/issues/385). This extends the error
table in [ADR-0049](./0049-registry-remote-publication.md) and the
[registry protocol](../user/registry-spec.md#errors-and-http-behavior).

## Context

A busy lease can become available between requests. Repeating a change
that already exceeded the verifier's budget only repeats the work. The
same applies to a damaged record or an unreadable activation pointer.
Previously each of these cases could consume all five client attempts.

## Decision

| HTTP status | Code | Meaning during a publish, yank or restore |
| --- | --- | --- |
| 507 | `history_budget_exceeded` | The proposed checkpoint would exceed a proof verification limit. |
| 500 | `state_corrupt` | Stored state or a referenced record failed verification. |

Return `retryable = false`, omit `Retry-After` and stop after the failed
mutation. Use fixed response text, the same public code in the response
and the audit record, and their shared request ID. Keep file names and
underlying diagnostics local.

The separate 507 `storage_budget_exceeded` covers unreferenced uploads.
A busy lease, full body concurrency or a clock behind the current checkpoint
still returns 503. An interrupted write can leave either head active, so an
idempotent retry can still resolve an uncertain outcome.

## Consequences

Operators can distinguish capacity planning from a restore. Older clients
can still stop on the HTTP status, even if their list of known codes
predates this decision. The origin's storage and proof formats stay the same.

# Permanent registry publication failures

## Executive Summary

- A publisher stops when the proposed checkpoint exceeds the history budget.
- It also stops when the origin cannot verify its stored state.
- Operators can distinguish history limits from the space for pending uploads.

## Status

Implemented in [publication](../../source/LWPT.Registry.Publication.pas)
and the [client](../../source/LWPT.Registry.Publish.pas) for
[#385](https://github.com/frostney/lwpt/issues/385). This extends the error
table in [ADR-0049](./0049-registry-remote-publication.md) and the
[registry protocol](../user/registry-spec.md#errors-and-http-behavior).

## Context

A busy lease can become available between requests. Repeating a change
that already exceeded the verifier's budget only repeats the work. The
same applies to a damaged record or a malformed activation pointer.
Previously each of these cases could consume all five client attempts.

## Decision

| HTTP status | Code | Meaning during a publish, yank or restore |
| --- | --- | --- |
| 507 | `history_budget_exceeded` | The proposed checkpoint would exceed a proof verification limit. |
| 500 | `state_corrupt` | Stored state or a referenced record failed verification. |

Return `retryable = false`, omit `Retry-After` and stop after the failed
mutation. Use fixed response text, the same public code in the response
and the audit record, and their shared request ID. The origin logs the
request ID and failed check or budget on standard error. For an immutable
file conflict the log includes the generated address relative to the data
directory. Keep host paths and document contents out of these diagnostics.

A missing required file, a rejected file type or conflicting bytes at a
content address establish a storage problem. A failed open due to access
permissions, resource pressure or a component changing during the open
does not. Report `state_unavailable` locally and keep that case retryable.
A conflict in stored history or an incomplete key rotation chain is a
verification failure. A publisher trying to replace the contents of an
existing version still receives 409.

The separate 507 `storage_budget_exceeded` covers unreferenced uploads.
A busy lease, full body concurrency or a clock behind the current checkpoint
still returns 503. A checkpoint lifetime beyond the protocol ceiling is
invalid regardless of the clock. An interrupted write can leave either
head active, so an idempotent retry can still resolve an uncertain outcome.

## Consequences

Operators can distinguish capacity planning from a restore. Older clients
can still stop on the HTTP status, even if their list of known codes
predates this decision. The origin's storage and proof formats stay the same.

# Schedule compatible FPC compiles around the units they share

## Executive Summary

- One test compiler extends a compatible unit set at a time. Other workers
  can compile programs that already have the units they need or need only
  additions private to that program among the waiting jobs.
- A dependency graph predicts work. Every compiler still verifies its own
  copy, and every selected test still runs.

## Status

Implemented in [the FPC unit cache](../../source/LWPT.UnitCache.pas).
Refines the scheduling decision in
[ADR-0065](./0065-private-fpc-unit-reuse.md).

## Context

The old group lock spanned compilation. A worker could check for coverage
only after acquiring that lock, and any uncertainty in a source query
discarded all coverage hints. With conditional imports, four workers
could compile six programs in sequence. Starting every remaining program
after the first compile instead let several compilers repeat the same work
and left a small set for the next edit.

## Decision

Let the first producer start immediately. While it runs, waiting programs
register their expected source paths and content digests. When the producer
finishes, choose the waiting program with the most missing units to grow
the set. Break ties by arrival order. A program that shares a missing unit
with another waiting program waits for a producer. If a verified set has
already provided units, independent programs can start alongside the next
producer. Those compilers can add units to their private directories only.

If the cache refuses a set, release all waiters and let the rest of that
group compile privately for this invocation. The failed store provides no
coverage. A compile failure by itself leaves another producer eligible.

Conditional branches can overestimate the work. An incomplete prediction
can also cost an extra compile. Keep the conservative producer path when
a namespace, alias or uncertain search path can hide the selected file.
A failed source trace still prevents a complete cache hit. Always release
the group when a producer exits, including on cancellation or failure.

A source directive that adds unit or include directories can select a
file outside the recorded roots. One program can also give another a
compiled unit that wins before FPC searches the added directory.
Bypass both caches for that program, including directives found in
includes. Advance the executable fingerprint to version 8 and the
private unit identity to version 2. Either cache could already contain
the wrong choice, even for a program without the directive.

Coverage predictions change no compiler flag, cache key or artifact check.
The compiler still checks the interfaces it actually loads. An edit with
a preserved timestamp still removes the affected PPU and object. A
follower cannot replace the producer's set with its private additions.

## Consequences

Programs that add different units can finish sooner. A private addition
may have to compile again after another edit. A single worker can still
grow the set one program at a time. The [scheduling tests](../../tests/integration/TestScheduling.Test.pas)
check the decisions without a timing threshold. The
[compiler tests](../../tests/e2e/UnitCache.E2E.Test.pas) check what FPC
actually compiled and what ran.

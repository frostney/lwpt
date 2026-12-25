# Keep no test total in the documentation

## Executive Summary

- The [testing guide](../contributor/testing.md#test-inventory) keeps a
  generated count for each test program and no total of all of them.
- `tests/test-inventory.tsv` stays the one source of the counts, with the same
  checks as before.

## Status

Implemented in the [test inventory](../../source/LWPT.TestInventory.pas). This
amends [ADR-0035](./0035-runtime-test-registration-inventory.md), which also
had an aggregate table rendered from the inventory. The rest of it stands.

## Context

The aggregate table was one line with the number of programs and cases per
platform. Every change that adds a test changed that line, so two open pull
requests with a new test always conflicted. After each merge, every other one
needed a merge of `main`, a regenerated line and another complete CI run.

Nothing read the line. It repeated what the inventory already holds.

## Decision

Remove the table, its markers and the code that renders and checks it. The
count cell in each program's row stays generated, because two changes meet
there only when both change the same program.

A merge driver that regenerates the line would keep it, but GitHub does not run
one when it decides whether a pull request can merge.

## Consequences

Pull requests that add tests to different programs no longer conflict here,
unless they add rows next to each other. The total for the current platform is
the sum of the `cases` values that `lwpt test --inventory` prints. Adding up the rows
of `tests/test-inventory.tsv` does not give it: a program can have several rows
that match one platform, and only the most specific one counts.

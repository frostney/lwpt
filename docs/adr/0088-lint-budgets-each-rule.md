# Lint gives each rule its own budget

## Executive Summary

- Each lint rule has 50 million work units and 64 MiB of generated string
  bytes. Before, all rules of a run shared them.
- A run has 16 times that for all of its rules together, and 64 MiB for the
  text in their variables.
- A runaway rule still stops at the same point, and the message names it.

## Status

Accepted for [#670](https://github.com/frostney/lwpt/issues/670). Refines the
budgets of [ADR-0067](./0067-interpreted-lint-rules.md), which counted work and
string bytes across the invocation.

## Context

A rule that looks at every node once costs work in proportion to the project.
For GocciaScript that is about 9 million units, so five or six such rules used
up the budget of the whole run. The message named the rule that ran last, not
an expensive one. Each new rule and each new source brought a project closer to
that point.

## Decision

Count work units and generated string bytes for each rule, with the limits that
the run had. Below the limits for all rules, another rule can then not make a
cheap rule fail.

Keep a limit for all rules together, because a ruleset can hold 128 rules and a
repository supplies them. It is 16 times the budget of one rule: 800 million
units, which took about 80 seconds. It is checked between two statements of a
rule or two files, so one rule can take the run over it by its own budget. The
error names no rule, because the one that crosses the limit need not be an
expensive one.

The variables of all rules together hold at most 64 MiB of text. The shared
string budget had that effect before, and without it 128 rules could fill 1 GiB
of memory.

A project cannot change these limits. The limit of 1,000 findings still counts
all rules, because it bounds the report and not the work.

## Consequences

About 80 simple rules fit on a project of GocciaScript's size. A project that
reaches the limit of the run enables fewer rules or selects fewer files.

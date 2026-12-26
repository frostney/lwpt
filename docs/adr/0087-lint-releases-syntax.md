# Lint releases the syntax it does not need

## Executive Summary

- `lwpt lint` keeps at most 3,000,000 tokens and tree entries in memory. It
  releases the ones that no rule reads, and builds them again when a rule asks
  for them.
- The size of a project no longer ends a run. Only one module that is too large
  together with its includes does.
- The rules go through the files together, so the number of rules does not
  change how often a file is built.
- Rules, findings and their order stay as they are.

## Status

Accepted for [#668](https://github.com/frostney/lwpt/issues/668). Refines the
snapshot and the budgets of [ADR-0067](./0067-interpreted-lint-rules.md).

## Context

ADR-0067 gives each rule a snapshot of all selected files. The first version
built every tree before the first rule and kept all of them. Three million
entries was the limit for the whole run, and it took about 0.8 GB. A project
with 17 MB of source needs more, although the limit for source text is 32 MiB.

Three ways out were compared.

- **A higher number** costs about 280 bytes for each entry. The largest project
  that the source limit allows would take 3 GB or more, and a growing project
  reaches any number again.
- **Smaller entries** save a part of that, once.
- **Releasing entries** makes the need for memory depend on the largest module.

Releasing is possible because of what language version 1 can express. A rule
stores integers, strings and booleans. Only a loop variable holds a file, node
or token, and it ends with its loop. A rule that counts over all files keeps
the count, not the nodes. A rule can loop over `files` again, or inside another
loop, so entries that were released must be able to come back.

## Decision

The unit that is built and released is the tree of one module, or the tokens of
one file. No link leads from one unit to another. The nodes of an include file
belong to the trees of the modules that include it, so its `nodes` is the
sequence of those parts.

A run reads and parses every selected file before the first rule. A syntax
error still ends the run with no findings, whatever the rules read. The source
text stays in memory, so building a unit again gives the same entries. The
length of each collection is known without building it.

A unit stays in memory while a loop over it runs. When the limit is reached,
the unit built last goes first. Rules mostly read the files in order, and the
units built first then serve the next round. A run that fits the limit builds
everything once, as before.

All rules advance together. Each runs up to its next loop over `files` in the
body of the rule, and then each file is given to all of them in turn. Rules
share no state and findings are sorted, so this changes no result. When a run
fails, the message can come from another rule than before.

Two limits remain for hostile input, and a project cannot change them. The
entries in use at one time may not exceed 3,000,000. One run may build 20 times
that, which ends a rule that makes the same files come and go inside another
loop.

## Consequences

A project above the limit is parsed again in part for each round of loops over
the files. GocciaScript without its generated sources has 3.7 million entries
in 471 files. The run takes 0.84 GB instead of 1.0 GB and 8.5 instead of 7.5
seconds.

A lower limit would save memory and parse more often. With one million entries
the same run took 0.35 GB and 14 seconds. Three million keeps every run that
worked before at the same speed.

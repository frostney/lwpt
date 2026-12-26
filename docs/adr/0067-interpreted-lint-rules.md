# Run local diagnostic rules against selected Pascal syntax

> **Refined by [ADR-0087](./0087-lint-releases-syntax.md) (2026-12-26):** a run
> releases syntax that no rule reads and builds it again, and the entry budget
> covers what is in memory instead of the whole project.
>
> **Refined by [ADR-0088](./0088-lint-budgets-each-rule.md) (2026-12-26):** work
> and generated string bytes count for each rule, with a limit for all rules
> together.

## Executive Summary

- This decision approves `lwpt lint [selector...] [--json]`. No rules run by default.
- Version 1 interprets local rules over a read-only snapshot of the selected files. Each rule can examine the whole snapshot once.
- [Authoring and operation](../user/lint.md) define the public language, syntax model, limits and failure behavior.

## Status

Accepted for [#285](https://github.com/frostney/lwpt/issues/285). This adds a
subcommand to the analysis family introduced by
[ADR-0006](./0006-stack-contracts-deferred-from-v1.md).

## Context

A team may want a filename policy, a check on the shape of a declaration,
or a diagnostic that depends on several units. Hardcoding every such rule
would tie changes in project policy to releases of LWPT. Compiling plugins
would introduce a second build and execution path into analysis.

## Decision

### Selection and ownership

Resolve the existing analysis scope and deepest workspace ownership first.
Share the formatter's strict union of exact paths, recursive directories
and globs. Validate every selector, even with no active rules. A selector
can only reduce the effective scope.

`[lint]` loads versioned local text files and the explicitly named bundled
ruleset. Inherit the root policy by default. A member can decline it, add
local rules or change severity, including `off`. Interpret an active rule
once, even when several workspaces inherit it. A rule sees every selected
file. The owner of the reported location determines whether the finding
appears and at which severity. `applies` lets a rule restrict an aggregate
to its own effective policy.

### AST 1

Combine LWPT's original tokens and directives with the syntax tree from
Free Pascal's bundled `fcl-passrc`. The latter is linked into the CLI.
It reads through an in-memory resolver with a fixed conditional profile.
Only eligible include fragments can supply additional syntax context.
Unselected files never acquire entries in the rule collection. Resource
directives stay lexical. The parser neither executes a compiler profile nor
resolves symbols.

Project the tree onto a small vocabulary of modules, sections, declarations,
type syntax, statements and expressions, linked to source files, parents and
children. Source coordinates refer to the original tokens. An adapter covers
specific FPC grammar differences in single-character external library names,
`Operator` used as an identifier, qualified generic names and assembler
modifiers. Its private input preserves offsets. It never writes source.
Unrecognised input that the parser cannot represent fails analysis.
Inactive arms remain available as tokens, without fabricated syntax trees.

### Language 1

A ruleset declares its ID, language version and AST version. Parse and type
check every rule before execution. The interpreter implements only literals,
scalar state, bounded iteration, conditions, enumerated expression functions,
read-only properties and `report`. It has no native extension point. Loading a
ruleset gives it no filesystem, environment, network, subprocess or compiler
capability. A project cannot change these capabilities or increase the limits.

The interpreter counts work, call depth, created string bytes and diagnostics
across the invocation. Parsing has independent source, expansion, nesting and
node limits. Evaluation creates fresh slots for each rule and invocation.
Reject unsupported versions, invalid configurations, parser failures, type
errors and exhausted budgets. Discard partial findings on failure.

### Output and evolution

The command owns payload version 1 inside the shared analysis envelope.
Sort findings by path, byte location, ruleset, rule and message. Errors fail
the command. Warnings and informational findings remain visible on success.
The language, syntax model and report have independent version numbers.
A future edit proposal would require a separate contract for changes,
validation and publication. No operation in version 1 applies a change.

## Consequences

The release binary carries a parser. Source builds and the cross compiler
must supply the corresponding FPC units. Installed users need neither a
separate runtime nor a compiler to run the command. A fixed syntax profile
makes the same binary independent of host compiler configuration, at the cost
of representing only one active branch of conditional source. Type-sensitive
or target-specific checks still belong in the project's compiler matrix.

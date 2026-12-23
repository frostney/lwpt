# Point agents at the installed help instead of copying it

## Executive Summary

- The `lwpt agents` block is a constant: three lines that name `lwpt --help`,
  `lwpt run` and `lwpt agents --schema`.
- `lwpt agents --schema` prints the manifest schema, the one part of the old
  block that no other command printed.
- `lwpt agents --check` reports a block from an earlier release as stale. One
  `lwpt agents` run replaces it, and later releases leave it alone.

## Status

Implemented in [the command](../../source/LWPT.Command.Agents.pas) and pinned
by [its tests](../../tests/integration/Agents.Test.pas). This supersedes the
contents of the block in [ADR-0027](./0027-agents-subcommand.md), and its
freshness checks in LWPT's own hook and CI. The markers, the splice rules and
`--check` stay as that decision defines them.

## Context

ADR-0027 copied every command, option, run task and manifest field into
`AGENTS.md`, so that an agent needed no tool call to read them. On 23 December
2026 the block, marker lines included, took 292,514 bytes on the default
branches of the twelve projects that carry it, 16 to 39 KB each: 26,425 here, 25,668 in
[duetto](https://github.com/frostney/duetto) and 15,965 in
[knips](https://github.com/frostney/knips). Ten of those files exceeded the
32,768 bytes of project instructions that Codex reads by default. Without the
block, none does.

ADR-0027 also expected that upgrading the binary would not invalidate a
committed block. In practice any release that adds a flag or rewords its help
does. Upgrades to 0.10.1 and 0.12.1 stopped the pre-push hooks of projects
whose code had not changed.

## Decision

Write the same text in every project and for every release. A change to it
makes every committed block stale, so it needs a new ADR.

Print the manifest schema from the registry that validates manifests. The
command needs no manifest and writes nothing.

Treat an older block as stale. It describes the commands of another release,
and accepting it would leave the copy in place without anyone noticing. A
project that pins LWPT meets the failure in the change that moves the pin,
where the replacement belongs. A project that runs whichever release is
installed meets it once.

Drop LWPT's own pre-commit refresh and CI step. No source or manifest change
can alter the block. The integration test checks this repository's copy.

## Consequences

An agent runs a command to see an option or a field. The answer comes from the
binary that will run, not from the release that last wrote the file.

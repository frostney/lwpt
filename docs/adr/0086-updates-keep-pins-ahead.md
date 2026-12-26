# Updates never move a pin back

## Executive Summary

- `outdated` and `update` never propose an older revision than the pinned one.
  A pin that is newer than the latest tag stays, and `outdated` shows it as
  `ahead`.
- Versions compare as SemVer. Commits, and tags or branches whose name is not
  a version, compare by commit history.
- When the history gives no order, the pin stays, `outdated` shows it as
  `unknown`, and the output says why.
- Neither state is an update: `outdated` still exits 0.

## Status

Implemented in [the comparison](../../source/LWPT.DependencyUpdate.pas) and
[the Git protocol unit](../../source/LWPT.GitProtocol.pas), and pinned by
[the pin tests](../../tests/integration/InstallCommitPin.Test.pas). This
refines the subcommand contracts in
[ADR-0039](./0039-outdated-update-subcommands.md), which moved every commit
and literal-tag pin to the latest tag. It also adds one use to the Git
protocol scope that [ADR-0047](./0047-commit-pins-must-be-reachable.md) sets.

## Context

A project pins a commit or a nightly tag when it needs code that no release
has yet. ADR-0039 did not consider that case, so `update` rewrote such a pin
to the latest release and a weekly update job went back to older code
([#606](https://github.com/frostney/lwpt/issues/606)).

A tag listing does not say which of two commits is newer. The dates in the
commits do not either: clocks differ, and a backport has a later date than
the release it lacks. Only the history shows whether one commit contains the
other.

## Decision

The latest tag stays the highest advertised SemVer tag, prereleases included.
A dependency is compared with it as follows.

- **A version request** (a range, an exact version, or a tag such as
  `v1.2.0`) compares as SemVer. It is ahead when the locked version is higher
  than the latest tag, or when the latest tag is below everything the request
  accepts. The request counts on its own because a missing or stale lock must
  not move it back.
- **A commit, or a ref whose name is not a version** compares by history. A
  commit pin stands for itself. A branch or tag stands for the commit the host
  lists for it, because the pin follows it and a nightly tag moves. That is the
  commit an install would select. A ref the host no longer lists stands for its
  locked commit.

| History | `outdated` | `update` |
| --- | --- | --- |
| The pin contains the latest tag's commit | `ahead` | Keeps the pin |
| Both are the same commit | `current` | Keeps the pin |
| The latest tag contains the pin | `newer` or `major`, as before | Moves to the tag |
| Neither contains the other | `unknown` | Keeps the pin |
| The host cannot show it | `unknown` | Keeps the pin |

`update` prints one `keeping` line with the reason for every `ahead` or
`unknown` pin. `outdated` adds a line with the reason for each `unknown` one.

**The order is proven as ADR-0047 proves reachability.** One capability
request and at most two protocol v2 fetches with `filter tree:0` transfer
the commits that one side has and the other lacks, first from the tag, then
from the pin. Commit and tag object ids are recomputed from the received
bytes, and a peel claim for the latest tag is never used. The proof's
deadline, byte budget and limits apply to each comparison, and so does the
dependency's destination policy. No tree or blob is requested. A failure is
the reason of an `unknown` row, not an error.

**The JSON report stays at version 1.** Its `status` tells a client whether an
update is due, and shipped clients, LWPT's own update workflow among them,
refuse a value they do not know. A pin that stays therefore has the status
`current`. The new `kept` field holds `ahead` or `unknown`, and `reason` says
why the order is unknown. Both are empty strings otherwise.

## Considered options

- **Never touch commit and nightly pins.** Needs no request. Rejected because
  a pin that the next release has overtaken would stay forever, and the issue
  asks for it to move.
- **Compare commit dates.** One small request. Rejected because a skewed clock
  or a backport gives the wrong order.
- **Host APIs such as GitHub's compare endpoint.** Rejected for the reasons in
  [ADR-0009](./0009-source-syntax-and-tag-resolution.md): they differ by host
  and are rate-limited.
- **Exit 1 for an unknown order.** Rejected because no command could clear it.
  A pin on a maintenance branch would fail every scheduled scan.

## Consequences

- `outdated` and `update` make up to three more requests for each commit or
  non-version pin. For a pin close to the latest tag they carry a few
  kilobytes.
- A project that wants the release instead of a newer pin changes the version
  itself, or runs `lwpt add <source@version>`.
- A branch pin such as `owner/repo@main` follows the same rule, so `update`
  no longer replaces it while the branch is ahead of the latest release.
- A repository that releases from commits outside the pinned branch gives
  `unknown`. The pin stays until someone moves it.

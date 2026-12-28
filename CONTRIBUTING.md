# Contributing to LWPT

This file is the authoritative contract for human contributors. AI assistants follow [`AGENTS.md`](./AGENTS.md), which carries the same Hard Constraints; nothing should live in both files — pick the right home and link from the other.

## Before you start

- Read [`AGENTS.md`](./AGENTS.md). The "Hard Constraints" section enumerates the rules a PR may not violate; the rest of the file is the operating manual for the toolkit.
- Skim the ADRs in [`docs/adr/`](./docs/adr/) — the decision records behind the current shape of the code; the [documentation index](./docs/README.md) summarises each in one line. If your change challenges one of these, raise it before writing code.
- Make sure your environment matches [`docs/contributor/tooling.md`](./docs/contributor/tooling.md): FPC 3.2.2 (verified live, never assumed), InstantFPC (bundled with FPC), Lefthook for the pre-commit hook.

## Setup

[`docs/contributor/quick-start.md`](./docs/contributor/quick-start.md) is the canonical setup walkthrough. Short version:

```sh
./bootstrap.sh                  # one-time per fresh clone
./build/lwpt format --check     # verify your environment
./build/lwpt build              # self-host build
./build/lwpt test               # run the self-test suite
```

Install Lefthook hooks once: `lefthook install`.

## Pull request gate

The pre-commit hook runs `lwpt format` locally (with `stage_fixed: true`, so any rewrites are auto-staged into the same commit). The heavyweight gates — `lwpt format --check`, `lwpt build`, `lwpt test` — run on the PR workflow in CI. A PR is mergeable when:

1. All three CI gate commands exit zero on the proposed branch.
2. CI is green on every Tier 1 platform from [`docs/contributor/deployment.md`](./docs/contributor/deployment.md).
3. The change has tests where tests are the right answer (see [`docs/contributor/testing.md`](./docs/contributor/testing.md) for LWPT's repository-owned test groups and CI routes).
4. Documentation that mentions the changed surface has been updated. The no-duplication rule from [`docs/`](./docs/) applies: edit the *one* canonical document, not five.

If any check fails on a hook autofix you didn't expect, do not commit with `--no-verify`. Investigate, then fix.

### Merging

Every PR runs `ci.yml` automatically, whatever its base branch: the full
six-target build and native test matrix. `main` accepts a squash merge once
its `delivery-admission` check passes on the exact head and every review
thread is resolved; the branch need not be up to date with `main`. Review evidence is an independent
review of the exact head, with its report recorded on the PR, as
[`ORCHESTRATION.md`](./ORCHESTRATION.md) describes. CodeRabbit reviews
non-draft PRs automatically as an advisory reviewer.

Merge with `gh pr merge --squash --match-head-commit <sha>` so a later push
cannot slip past the review evidence. A failed push run of `ci.yml` on `main`
stops merges until `main` is fixed. A diagnostic slice (`gh workflow run
diagnostic.yml --ref <branch> -f diagnostic_target=<target> -f
diagnostic_selector=<selector>`) helps with remediation but never counts as
merge evidence. Agent-led delivery follows
[`ORCHESTRATION.md`](./ORCHESTRATION.md).

## Commit messages

Use [conventional commits](https://www.conventionalcommits.org/) (`feat:`, `fix:`, `chore:`, `docs:`, `refactor:`, `test:`, `perf:`, `build:`, `ci:`, `style:`, `revert:`). Release preparation uses the committed `cliff.toml` to preview the unreleased changelog without writing `CHANGELOG.md`; `/create-release` performs the later generation step. Clear commit messages determine the published categorization.

## When to write an ADR

[`docs/adr/`](./docs/adr/) records decisions, not designs. Add an ADR when **all three** are true:

1. **Hard to reverse** — the cost of changing your mind later is meaningful.
2. **Surprising without context** — a future reader will wonder "why did they do it this way?"
3. **The result of a real trade-off** — there were genuine alternatives and you picked one for specific reasons.

If any are missing, skip it. Most PRs do not produce an ADR. Format is in `.agents/skills/domain-modeling/ADR-FORMAT.md` (or the inline pattern in the existing ADRs — one paragraph plus optional sections).

## Workspace packages

LWPT ships five workspace packages under `packages/<name>/` — `httpclient`, `cli`, `semver`, `toml`, `testing`. Each is a standalone Object Pascal project (own `lwpt.toml`, own `source/`, own tests, own version). Per [ADR-0017](./docs/adr/0017-packages-lwpt-canonical.md), **LWPT is the canonical source** for every package (no upstream to defer to; GocciaScript is a sister project that consumes them, not an authority).

The Hard Constraint is **"Packages own their contents"** — the root LWPT manifest discovers each package via `[workspaces]` and consumes its published API; each package owns its versioning, lifecycle hooks, test policy, and public surface. **Format scope follows the root-owns-by-default rule**: the root's `[format]` walks workspace packages too (the LWPT root's `[format].include` covers `packages/**/*.pas` + `packages/**/*.inc`), and the root leaves a package out through its own `[format].exclude`. A package's own `[format]` section applies only when `lwpt format` runs inside that package.

If you need to change a package:

1. Edit the file at its canonical path under `packages/<name>/source/`.
2. **Do not add patch markers.** No `{ [gpm patch] }` / `{ [LWPT patch] }` syntax. Git history is the canonical record; inline Pascal comments explain non-obvious *why*.
3. Bump the package's `[package].version` in its `lwpt.toml` per semver 2.0.0 if the change is consumer-visible.
4. Update the package's own `*.Test.pas` files in the same change if the public surface shifts.
5. If you change a unit GocciaScript keeps its own copy of, update [the comparison in `docs/contributor/packages.md`](./docs/contributor/packages.md#units-gocciascript-keeps-its-own-copy-of).

Per the graduation roadmap in ADR-0017, individual packages will graduate to standalone repos when warranted. If your change touches HTTPClient or CLI substantially, mention the graduation context in the PR description.

## Planned work

[`VISION.md`](./VISION.md) owns product direction; GitHub issues and milestones own planned scope and scheduling. Coordinate registry work through [issue #29](https://github.com/frostney/lwpt/issues/29) rather than a drive-by PR. Duplication changes follow the shipped contract in [`docs/contributor/tooling.md`](./docs/contributor/tooling.md#duplication-analysis), and codebase-health changes follow [`docs/user/health.md`](./docs/user/health.md). [`DEFINITION_OF_DONE.md`](./DEFINITION_OF_DONE.md) owns the project-local release and architecture-conformance gate.

## Reporting issues

A good issue includes: the LWPT version (`./build/lwpt --version`), the host platform (`uname -a`, `fpc -iV`), the manifest snippet (if relevant), and the exact command + observed output. For crashes mid-install, run `./build/lwpt repair` first and report whether the recovery worked.

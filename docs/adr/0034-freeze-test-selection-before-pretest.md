# Freeze test selection before `pretest`

## Status

Accepted for LWPT 0.6.0. The tier-policy consequence was superseded by
[ADR-0042](./0042-keep-test-grouping-in-userland.md). Amended in place: the
discovered inventory excludes Git-ignored paths, and a selector naming one is
refused. Amended in place again: the discovered inventory stops at nested Git
repositories, and a selector inside one is refused.

## Context

`lwpt test` resolves its complete discovered inventory and any positional test selectors before running `[pretest]`. This deliberately supersedes ADR-0011's `pretest` → discovery ordering: a test invocation must have a stable, reviewable scope before lifecycle commands can mutate the project, so `pretest` may prepare inputs for the frozen programs but cannot add programs to that invocation.

## Decision

Freeze the complete discovered test inventory and resolve all positional selectors before invoking `[pretest]`.

The discovered inventory is every `*.Test.pas` below the manifest's unit roots and the project root, except under `.lwpt/`, `build/`, and `.git/`, except nested Git repositories, and except paths that the project's Git ignore rules ignore. A nested Git repository is a directory, other than the project root and the directories above it, that holds its own `.git` directory or `.git` file: a nested checkout, a submodule, or a linked worktree. LWPT reads those rules from the ignore files itself (every `.gitignore` from the enclosing worktree root down, plus that worktree's `info/exclude`) and never runs `git`, so discovery behaves the same in a project that is not a checkout. Selectors narrow this inventory and never widen it.

## Consequences

- `lwpt test [selector...]` accepts project-root-relative `*.Test.pas` files, directories (recursive), and LWPT globs (`*`, `?`, and `**`). Multiple selectors form a deduplicated union.
- Every selector is strict. Absolute paths, project escapes, non-test files, missing literals, empty directories, and globs matching no discovered test fail before a build session or hook starts.
- Every selected program runs regardless of its path; the runner has no test-group taxonomy.
- With no selectors, LWPT still selects the complete discovered inventory; only the lifecycle ordering changes.
- Scratch programs in ignored folders, such as reproductions under `.agent/`, are not discovered, so they cannot fail a run or make a committed test inventory stale. A test program that a generator writes into an ignored directory is not discovered either; it must live in a path that is not ignored or be re-included with a negated pattern.
- A file or directory selector that names an ignored path is refused before a build session or hook starts, and the error names the ignore file, line, and pattern. Allowing it would let a selector add a program the complete inventory does not hold, which breaks the rule that every selector constrains the frozen inventory, and the explicit run would then disagree with the committed test inventory. Refusing it with the deciding pattern also tells the user how to re-include the program.
- A nested Git repository is a boundary, as it is for Git, which does not descend into one and applies none of the enclosing repository's ignore rules inside it. A scratch checkout under the project, such as a `git init` copy of another branch that no ignore rule hides, therefore cannot fail a bare run or make a committed test inventory stale. Its tests belong to that repository and run from its own root.
- The project root and the directories above it are never nested repositories, so a project whose root is a checkout, a submodule or a linked worktree, and a project in a subdirectory of a larger repository (a workspace member under `packages/<name>/`), discover their own tests unchanged. A workspace member that is itself a Git submodule is a nested repository of the root project: the root's bare run no longer includes its tests, which run from the member's own root. A unit root inside a nested repository of the project's worktree is not walked; a unit root outside that worktree is walked, but not into nested repositories below it.
- A `.git` directory or any `.git` file counts, whether or not it names a valid Git directory. This is the test that already finds the project's own worktree top, and LWPT never runs `git` to confirm one; Git itself would descend into a directory whose `.git` file is broken.
- A file or directory selector inside a nested repository is refused before a build session or hook starts and names the outermost nested repository, for the same reason an ignored selector is refused: the complete inventory does not hold the program. The boundary is checked before any ignore rule, so it is the reason reported even when an ignore file inside the nested repository also matches, and no ignore file below the boundary is read.
- Discovery reads ignore files, not Git's index, so a tracked file that matches an ignore pattern is skipped too. Per-user configuration (`core.excludesFile`, `core.ignorecase`) is not read, so the result depends only on the project's own files, and matching is case-sensitive.
- The project root and the directories above it are never judged: a project kept in an ignored folder still discovers its own tests, while the patterns of the `.gitignore` files above the project root still apply to its contents. A unit root beside the project in the same worktree (`../shared`) is filtered like any other path; a path outside the worktree has no rules. An ignore file that exists but cannot be read or inspected stops the command, where Git only warns, so a missing rule never lets ignored programs run.
- Projects that generated test programs in `[pretest]` must generate them earlier or invoke the generator before `lwpt test`. Existing `[pretest]` commands may continue generating fixtures, units, and other inputs consumed by already-discovered programs.

Path selectors were chosen over name-substring filtering because filesystem paths identify one stable test program, while the existing LWPT glob dialect provides recursive grouping without introducing another pattern language. Shell expansion is not involved: selectors arrive as ordinary process arguments and LWPT performs matching consistently on every platform.

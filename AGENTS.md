# Agent Instructions

Using LWPT to scaffold another project? Start with the [consumer guide](docs/user/consumer-guide.md)
and [llms.txt](llms.txt). The constraints below govern changes to LWPT itself.

LWPT is a single-binary Pascal toolkit driven by a single `lwpt.toml` manifest. The commands (`init`, `install`, `add`, `remove`, `patch`, `outdated`, `update`, `build`, `deps`, `affected`, `format`, `lint`, `duplication`, `test`, `repair`, `registry`, `run`, `health`, `agents`) sit on top of a shared core that emits FPC response fragments the rest of the toolkit consumes.

This file is the operating manual for AI assistants and the canonical contract for what agents may not violate. Detailed how-to material lives under [`docs/`](./docs/); when this file mentions a topic in a sentence or two, the canonical home is one link away.

Product direction and delivery quality are defined separately in [`VISION.md`](./VISION.md), [`DEFINITION_OF_READY.md`](./DEFINITION_OF_READY.md), and [`DEFINITION_OF_DONE.md`](./DEFINITION_OF_DONE.md). Do not duplicate those documents here.

## Hard Constraints

These would silently corrupt the project if violated.

- **FreePascal only.** Do not introduce another compiled language. InstantFPC for one-off scripts (matches the `native-nostalgia-stack` scripts rule). Verify `fpc -iV` live before any change that depends on FPC behavior — memory is not an acceptable source.
- **LWPT builds LWPT.** Canonical build entry point is `./build/lwpt build`. Bootstrap once per fresh clone via `./bootstrap.sh` / `bootstrap.bat`. Do not introduce a Makefile, Justfile, or external build wrapper. See [ADR-0005](./docs/adr/0005-self-host-build.md).
- **The project name is a constant.** `PROGRAM_NAME = 'lwpt'` + `PROJECT_NAME = 'LWPT'` in `LWPT.Core`. Every literal use of the name in code derives from one of these. Never hardcode `'lwpt'` or `'LWPT'`. See [ADR-0001](./docs/adr/0001-program-name-as-constant.md).
- **Prose uppercases LWPT.** Industry-standard acronym treatment. Unit prefix `LWPT.<Subsys>.pas`; type prefix `TLWPT...`; exception prefix `ELWPT...`; environment variables uppercase (`LWPT_CACHE_DIR`). Binary, filenames, commands stay lowercase (`lwpt`, `lwpt.toml`).
- **Packages own their contents.** Per [ADR-0017](./docs/adr/0017-packages-lwpt-canonical.md), the root LWPT manifest discovers `packages/<name>/` via `[workspaces]` and consumes each package's published API. Each package owns its versioning (semver 2.0.0), lifecycle hooks, test policy, and public surface. **Format scope follows the root-owns-by-default rule**: the root formats a workspace package only through its own `[format].include` globs and leaves one out through its own `[format].exclude`; `lwpt format` run inside a package uses that package's manifest. Cross-package edits go through the package's own contract (its `lwpt.toml`, its tests, its review process) even when the package happens to live in the same git repo. LWPT is the canonical source for the packages it ships; changes propagate to consumers (LWPT itself, GocciaScript via Path A adoption, third parties post-Phase-2 graduation) via `lwpt install`, not via side-channel edits. See [`docs/contributor/packages.md`](./docs/contributor/packages.md).
- **No inline patch markers.** Per ADR-0017 there is no upstream to mark deltas against; LWPT and GocciaScript are sister projects co-owned, with LWPT canonical. The `{ [gpm patch] }` and `{ [LWPT patch] }` markers are retired (their explanations were preserved as plain Pascal comments; git history carries the rest). New code does not get them. A [dependency patch](./docs/adr/0064-dependency-patches.md) is a separate consumer-owned file.
- **HTTPS goes through the `HTTPClient` package** (raw sockets + per-platform client TLS per [ADR-0016](./docs/adr/0016-tls-backend-per-platform.md): SChannel on Windows, SecureTransport on macOS, system OpenSSL on Unix-not-Darwin). Server accept follows [ADR-0024](./docs/adr/0024-openssl-server-tls-accept.md) on Unix-not-Darwin, [ADR-0033](./docs/adr/0033-schannel-server-tls-accept-on-windows.md) (native SChannel) on Windows, and native Secure Transport at the package seam on every macOS. Only the registry's HTTPS listener uses Network.framework, by default on macOS 26 and newer; on macOS 15 and older it uses the shared portable listener plus Secure Transport; the registry HTTPS listener's dispatch uses the public runtime Darwin kernel release (24 and older, that is below 25, for Secure Transport; 25 and newer for Network.framework), never a synthesized marketing version or CPU architecture, and the compatibility listener accepts only `localhost` or canonical IPv4. Do not switch to `fphttpclient`. The byte-safe `AppendRawBytes` accumulator that fixes the `Copy(PAnsiChar)` truncation bug is non-negotiable.
- **Git sources use HTTP archive endpoints for content**; dependency resolution and fetching never run `git`. Local `git` is limited to project history queries. `lwpt health` uses `rev-parse` and `log` for `--hotspots` or a configured `max-hotspot-score`. `lwpt affected --base` reads local revisions, status, diffs and untracked names under [ADR-0061](./docs/adr/0061-affected-targets.md). Explicit paths require no Git. Git smart-HTTP upload-pack serves only ref listing (`info/refs?service=git-upload-pack`: host-uniform, no JSON, no auth tokens for public repos) and commits-only reachability proofs: a commit-SHA pin must be a full 40-character SHA reachable from an advertised `refs/heads/*` or `refs/tags/*` tip, proven with protocol v2 `fetch` and `filter tree:0` (never trees or blobs, never peel claims) within named size, count, and time budgets; the lock records the proof as `reachableFrom`. See [ADR-0047](./docs/adr/0047-commit-pins-must-be-reachable.md). Source kinds: `skGitHost` (default `github`; `gitlab:` / `bitbucket:` prefixes for the others), `skURL` (any `https://...` tarball), `skLocal` (path or `local:` prefix), `skWorkspace` (`workspace:*` or `workspace:^X.Y.Z`, naming a member discovered through `[workspaces]`), and `skRegistry` (`registry:<package>` or `registry:<alias>/<package>`, resolved through the root `[registries]` table's pinned origins and selected from the registry snapshot named by the origin's signed checkpoint; see [ADR-0051](./docs/adr/0051-registry-dependency-sources.md)). The bare-string shorthand `name = "<source>@<version>"` is the canonical form; the inline-table form is for advanced cases (`include` / `exclude` globs). The legacy `source = "github|gitlab|..." + repo/ref/tag/asset/path` shape is hard-errored. See [ADR-0009](./docs/adr/0009-source-syntax-and-tag-resolution.md).
- **Zero-install by default.** `.lwpt/modules/` and `.lwpt/archives/` are committed (extracted + verification archives), including `<archives-dir>/registry-proofs/`, the signed registry documents that prove each locked registry selection, which is a set derived from the lock ([ADR-0051](./docs/adr/0051-registry-dependency-sources.md)); `.lwpt/tmp/` is gitignored (install workspace). After `git clone`, `fpc @lwpt.cfg <program>.pas` builds the project without `lwpt install`. See [ADR-0002](./docs/adr/0002-lwpt-namespace-zero-install.md). See the [starter program](docs/user/consumer-guide.md#scaffold-a-cli-with-a-native-test) for a runnable example.
- **All multi-step file writes go through `.lwpt/tmp/`** with atomic rename to the committed path. The helpers `AtomicWriteText`, `AtomicWriteBytes`, `AtomicMoveFile`, `AtomicMoveDir` (in `LWPT.Core`) are the canonical entry points; every write to a dependency patch, `.lwpt/modules/`, `.lwpt/archives/` (including its `registry-proofs/` documents), `lwpt.lock`, or `lwpt.cfg` must go through them. Per-user registry consumer state is replaced atomically inside its own state directory under a producer lease; its document store evicts least-recently-used documents outside every stored accepted history beyond `LWPT_REGISTRY_STATE_MAX_BYTES`, and no command removes its state files. EXDEV-rename fallback is automatic (copy-then-delete). Adding a new write to toolkit-owned committed state (`.lwpt/**`, `lwpt.lock`, `lwpt.cfg`, the generated `AGENTS.md` block) means using these helpers, not raw `TFileStream` or `SaveToFile`; commands that intentionally rewrite user project files in place (`lwpt format`, `lwpt init` scaffolding) and the standalone release generator (`scripts/stamp-version.pas`) sit outside this rule.
- **Compiler outputs are invocation-private.** `lwpt build` and `lwpt test` write executables, units, objects, and resources only below their unique project-owned build session (`.lwpt/sessions/<session-id>/` by default, or an identity-verified relocated root). A build may mutate its public manifest output only through fingerprint revalidation plus `AtomicReplaceExecutable` (`AtomicReplaceFile` that, on Windows, retires a still-running old image as residue for the next build or `lwpt repair`); `--clean` forces recompilation and never sweeps shared paths. See [ADR-0020](./docs/adr/0020-isolated-build-sessions.md).
- **`lwpt install` takes a cross-process lock** at `.lwpt/install.lock` (exclusion: `O_CREAT|O_EXCL` on Unix, `CREATE_NEW` on Windows; liveness: a kernel record lock, `fcntl` on Unix and `LockFileEx` on Windows). Two concurrent installs in the same project fail fast with `EConcurrencyError` naming the holder's PID. A crashed install leaves the lock file behind. `lwpt repair` holds the same lock while it recovers and sweeps tmp, and takes a left-behind lock over only when a kernel record lock (`fcntl`; `LockFileEx`) proves its owner dead; a held lock, a filesystem without record locks, a record without `lock=record` (LWPT 0.7.0 and earlier), or a file without an owner record make it fail without changes ([ADR-0053](./docs/adr/0053-install-lock-ownership-and-reclamation.md)). The lock encompasses the full pipeline: crash-recovery cleanup, resolve, fetch, extract, lockfile + cfg write, pruning of the archive the new lock replaces for a package that stays in it ([ADR-0054](./docs/adr/0054-install-prunes-replaced-archives.md)) — and, for the `add`, `remove` and `update` mutation flows ([ADR-0019](./docs/adr/0019-add-remove-subcommands.md), [ADR-0039](./docs/adr/0039-outdated-update-subcommands.md)), full orphan pruning and any `lwpt.toml` commit.
- **`lwpt.lock` is machine-written, schema v4.** Never hand-edit. For patched dependencies, `patchHash` covers the normalized diff and `computedHash` covers the patched tree. The schema records the verbatim manifest source string, the resolver's chosen ref (tag/SHA), the actual archive URL, the extracted tree's framed digest (`computedHash = "sha256-tree2:<hex>"`: per file, a length-prefixed, strictly validated UTF-8 path (malformed UTF-16 names on Windows are rejected, never replaced), the normalized content length, and the normalized content's SHA-256, in the cross-platform `TreeHashPathCompare` order, with CRLF→LF normalization for NUL-free files), and the cached-archive sha256. Registry entries add `registryOrigin` and `registryRecord`, and one `[registry."<identity>"]` table per origin records the pinned key id, the selection proof's checkpoint, and the recorded accepted state and clock floor; a byte-identical lock is never rewritten ([ADR-0051](./docs/adr/0051-registry-dependency-sources.md)). `--frozen` re-hashes the archive + tree, compares both to the stored hashes, and refuses any link inside an installed module; for registry entries, `--frozen` and `--offline` also verify the committed selection proof from the manifest pin, and `--frozen` re-derives the module tree from the proof-authenticated archive, because `computedHash` is unsigned. For local and workspace entries, `--frozen` re-derives the module tree from its source path under the dependency's include/exclude policy, because a stale committed copy and a stale `computedHash` agree with each other; a missing source fails. v1 and v2 lockfiles fail to load with a clear migration hint. A v3 lockfile is a hard error too: every command that reads the lock (`install`, `add`, `remove`, `update`, `outdated`, `--frozen`, `--offline`) refuses it and changes nothing, pointing to `lwpt repair`, the only command that upgrades v3 to v4 — without network and without changing dependency versions, by re-deriving every module from its archive or source and never trusting the v3 tree hash. Corrupt lockfile → delete + re-run `lwpt install` to regenerate. See [ADR-0008](./docs/adr/0008-lockfile-schema-v2-archive-hash.md) (v1→v2 archiveHash split), [ADR-0009](./docs/adr/0009-source-syntax-and-tag-resolution.md) (v2→v3 source-syntax refactor), and [ADR-0052](./docs/adr/0052-lockfile-schema-v4-framed-tree-digest.md) (v3→v4 framed tree digest). Any further schema break requires an ADR that ships a machine migration from the previous schema; "delete the lockfile and reinstall" is not a migration.
- **Subcommand surface is frozen.** Adding a new subcommand requires an ADR. Current set: `install`, `patch` ([ADR-0064](./docs/adr/0064-dependency-patches.md)), `add` + `remove` ([ADR-0019](./docs/adr/0019-add-remove-subcommands.md) — manifest-editing frontends to the install transaction; install-before-write ordering and lockfile-diff pruning are part of their contract), `outdated` + `update` ([ADR-0039](./docs/adr/0039-outdated-update-subcommands.md) — Dependabot-equivalent for git-host deps; `update` rewrites constraints then runs the install transaction), `deps` ([ADR-0060](./docs/adr/0060-source-dependencies.md)), `affected` ([ADR-0061](./docs/adr/0061-affected-targets.md)), `build`, `format`, `lint` ([ADR-0067](./docs/adr/0067-interpreted-lint-rules.md)), `duplication` and `health` ([ADR-0006](./docs/adr/0006-stack-contracts-deferred-from-v1.md), with health's shipped contract in [`docs/user/health.md`](./docs/user/health.md)), `test`, `repair`, `init` ([ADR-0010](./docs/adr/0010-init-subcommand.md)), the `registry init|sync|verify|rotate-key|publish|issue-token|revoke-token|serve` family ([ADR-0043](./docs/adr/0043-self-hosted-registry-origin.md), [ADR-0045](./docs/adr/0045-verified-registry-mirror.md), [ADR-0049](./docs/adr/0049-registry-remote-publication.md)), `run` ([ADR-0013](./docs/adr/0013-run-subcommand-and-build-rename.md)), and `agents` ([ADR-0027](./docs/adr/0027-agents-subcommand.md) — writes/verifies the marker-fenced command reference in `AGENTS.md`; the generated block below is its dogfooded output). An earlier `export` subcommand was retired per [ADR-0015](./docs/adr/0015-drop-export-testing-becomes-workspace-package.md) when the testing framework graduated to `packages/testing/`.
- **No new external dependencies** in the LWPT binary distribution. Contributor / CI tooling (when those workstreams land) is separate; documented in [`docs/contributor/tooling.md`](./docs/contributor/tooling.md).
- **ADRs are append-only.** When a decision changes, write a new ADR that references the old one and keep the old one (`docs/README.md`, "Decision records"). This overrides the installed `domain-modeling` skill's "delete the old ADR".

## Runtime / Commands

Daily-driver commands are in the [Quick Reference](#quick-reference) table below. The walkthrough lives in [`docs/contributor/quick-start.md`](./docs/contributor/quick-start.md); the build contract + flag sets + bootstrap pattern in [`docs/user/build-system.md`](./docs/user/build-system.md).

Pre-commit gate (`lefthook.yml`): `lwpt format` + `lwpt agents` (both with `stage_fixed`). The heavyweight checks (`lwpt build` + `lwpt agents --check` + `lwpt test`) run on the PR workflow rather than every local commit. Do not bypass with `--no-verify` unless explicitly asked.

## Agent Workflows

The known-good-route skills own delivery: `/deliver` merges and verifies
integration, `/address-feedback` converges review, and `delivery-wait` awaits
GitHub state. [`ORCHESTRATION.md`](./ORCHESTRATION.md) holds the policy they
consume from LWPT: capability routing, context packets, token interventions,
the worktree path budget, the integration destination, and the merge
gate. Orchestrators do not infer or install LWPT-specific
infrastructure ([ADR-0046](./docs/adr/0046-skill-owned-delivery.md)).

Use the project-local [`/prepare-release`](./.agents/skills/prepare-release/SKILL.md) workflow before cutting a release. It reuses exact-main project and E2E CI evidence, runs release-specific checks, audits LWPT's architecture conformance, and previews the changelog. It stops before version selection, changelog generation, tagging, and publishing.

## Code Organization

[`docs/contributor/architecture.md`](./docs/contributor/architecture.md) is the canonical layout reference. Quick version:

- **`source/`** — Pascal sources. Project-owned units are `LWPT.<Subsys>.pas` (dotted, acronym uppercase); plus a handful of LWPT-internal utility units (`Platform.pas`, `Shared.inc`) that aren't (yet) extracted into `packages/`.
- **`packages/<name>/`** — LWPT-canonical workspace packages per [ADR-0017](./docs/adr/0017-packages-lwpt-canonical.md). Each is a standalone Object Pascal project (own `lwpt.toml`, own `source/`, own tests, own version). Auto-discovered via `[workspaces]` glob in the root manifest.
- **`scripts/`** — InstantFPC scripts (`bootstrap.pas`).
- **`tests/`** — `integration/`, `e2e/`, `fixtures/`, `support/`. Unit tests are co-located in `source/` as `*.Test.pas`. See [`docs/contributor/testing.md`](./docs/contributor/testing.md).
- **`docs/`** — Authoritative documentation; one home per topic.
- **`.lwpt/`** — Toolkit state. `modules/` + `archives/` committed; `tmp/`, `edits/` (private dependency edits), `sessions/`, `session-roots`, `workers/` (worker-budget fallback), `registry/` (the registry server's default data directory), and `install.lock` gitignored.
- **`build/`** — FPC output; never committed.

Unit-naming, formatter rules, package formatting policy, and line-ending conventions live in [`docs/contributor/code-style.md`](./docs/contributor/code-style.md).

## Testing

[`docs/contributor/testing.md`](./docs/contributor/testing.md) is the canonical policy. Short version:

- Test groups are repository policy, not runner semantics: co-located unit programs, `tests/integration/`, and `tests/e2e/` plus package-owned E2E paths. `lwpt test` runs all discovered programs or exactly the supplied selectors.
- The single most important test is the **HTTPClient binary-fetch regression** that pins the byte-safe `AppendRawBytes` accumulator's contract via a mock HTTP server. Lives in `packages/httpclient/source/HTTPClient.Test.pas`.
- Root CLI E2E tests do **not** `uses LWPT.Core` — they spawn the binary and check exit codes, stdout/stderr, and on-disk side effects. Package E2E tests exercise only that package's published surface against real operating-system resources.

## Safety / Boundaries

- **`.lwpt/modules/` and `.lwpt/archives/` are committed state.** Use `lwpt patch <name>` to edit a private copy and `lwpt patch <name> --commit` to capture the change ([ADR-0064](./docs/adr/0064-dependency-patches.md)). Only `lwpt install` and its `add`, `remove`, `update` and `patch --commit` frontends can publish dependencies. Never edit installed files directly. Lockfile-diff pruning is the sanctioned cleanup path: `add`, `remove` and `update` prune what the diff orphans ([ADR-0019](./docs/adr/0019-add-remove-subcommands.md), [ADR-0039](./docs/adr/0039-outdated-update-subcommands.md)), and every online install prunes the archive its new lock replaces for a package that stays in the lock, never a module tree or a package that left the lock ([ADR-0054](./docs/adr/0054-install-prunes-replaced-archives.md)). The install transaction is the only writer of `<archives-dir>/registry-proofs/`: it publishes exactly the documents the lock references and removes unreferenced ones in the same transaction. `lwpt repair` writes this state in exactly two cases, and never resolves or fetches. First, it restores an interrupted install's validated rollback snapshot (the install crash journal below `.lwpt/tmp/`) on any lockfile schema, returning every journaled committed path to its pre-transaction state. Second, it upgrades a schema-v3 lockfile to v4 ([ADR-0052](./docs/adr/0052-lockfile-schema-v4-framed-tree-digest.md)): through the install transaction, under the install lock, it re-derives each locked module from its verified archive, proof, or source and republishes the modules, archives, proofs, cfg, and lockfile; the upgrade never runs on a v4 lockfile. Use `lwpt install --frozen` to verify against the lockfile.
- **`lwpt.lock` is machine-only.** Hand-editing produces undefined behavior.
- **Formatter scope is manifest-declared, with toolkit state protected by default** per [ADR-0007](./docs/adr/0007-formatter-scope-manifest-declared.md) and [ADR-0028](./docs/adr/0028-default-toolkit-state-format-exclusion.md): `[package].units` seeds + `[format].include` adds + toolkit-state default exclusion (root `.lwpt/**`, redirected toolkit paths, and only the project-owned `p-<hash>` namespace below a shared `sessions-dir` base) unless explicitly included + `[format].exclude` final subtraction, all glob-aware, no implicit `tests/` walk. Root LWPT's `[format].include` covers tests + every workspace package (`packages/**/*.{pas,inc}`) so the canonical style applies across the monorepo by default. The formatter loads only the manifest it is invoked on: the root leaves a package out through its own `[format].exclude`, and `lwpt format` run inside a package uses that package's manifest.
- **TLS is platform-native on Windows and macOS in both directions; Unix-not-Darwin uses OpenSSL.** Per [ADR-0016](./docs/adr/0016-tls-backend-per-platform.md), outbound `TransportSecurity.pas` clients use **SChannel on Windows**, **SecureTransport on macOS**, and runtime-loaded **OpenSSL** elsewhere. Per [ADR-0024](./docs/adr/0024-openssl-server-tls-accept.md), server contexts take size-capped caller-supplied **PKCS#12 bytes** as the primary input, strictly validate certificate policy and bundled-chain coherence by default without platform trust, and publish reloads as immutable reference-counted snapshots. The convenience path overload opens once without following links; permissive self-signed development is explicit. Server accept is **native SChannel** on Windows per [ADR-0033](./docs/adr/0033-schannel-server-tls-accept-on-windows.md) — no OpenSSL is linked or loaded anywhere on Windows, and `i386-win32` is supported — **Secure Transport** on macOS at the HTTPClient seam, and **OpenSSL 3 or newer** on Unix-not-Darwin. The registry keeps Network.framework as the macOS 26-and-newer default and selects the shared portable listener plus HTTPClient Secure Transport on macOS 15 and older, using the public runtime Darwin kernel release (24 versus 25 and newer) rather than a synthesized marketing version or architecture. The Secure Transport identity is imported into an isolated temporary keychain without changing the default keychain or search list, is removed when its last immutable snapshot is released, and is recovered after a hard kill only when its filename is exact, its file is same-user regular storage, and its owner PID is definitely dead; recovery is scan-capped. `Active` means the server handshake is authenticated, retained ciphertext must drain before another protocol operation, and consumers must enforce a handshake deadline and byte budget. Encrypted input and output capacities are independently configured per context (each 64 KiB by default, each valid from 17–256 KiB); input uses accepted-prefix feeds, cumulative counters, and high/low-watermark backpressure, while output exposes exact pending and remaining capacity. OpenSSL is never import-linked, statically linked, or shipped in LWPT release archives, and Windows and macOS binaries contain no OpenSSL relationship at all. The guards in `ci.yml` and `release.yml` inspect PE imports, imported OpenSSL symbol families, and link inputs, with positive parser canaries. Full per-platform story in [`docs/contributor/deployment.md`](./docs/contributor/deployment.md).
- **No secrets in fixtures.** Test artefacts pin specific tagged releases of small public repos; never include credentials, tokens, or anything touching a private endpoint.
- **Network operations are explicit.** Outbound toolkit network access is limited to `lwpt install` and its manifest-editing frontends `lwpt add` / `lwpt remove` (both run the install transaction per [ADR-0019](./docs/adr/0019-add-remove-subcommands.md)) plus `lwpt patch --commit` ([ADR-0064](./docs/adr/0064-dependency-patches.md)) and `lwpt outdated` / `lwpt update` ([ADR-0039](./docs/adr/0039-outdated-update-subcommands.md) — tag listing; `update` may also fetch archives). `install`, `add`, `remove`, and `update` also reach the registry contacts that `registry:` dependencies declare ([ADR-0051](./docs/adr/0051-registry-dependency-sources.md)); `--frozen` and `--offline` never do. `lwpt registry sync` explicitly pulls signed origin content into a configured mirror ([ADR-0045](./docs/adr/0045-verified-registry-mirror.md)). `lwpt registry serve` is the only toolkit-owned inbound listener and serves its configured origin or mirror until stopped without request-time upstream reads. `lwpt registry publish` uploads to the origin named on its command line and is the only toolkit command that sends credentials ([ADR-0049](./docs/adr/0049-registry-remote-publication.md)). `lwpt registry serve` also accepts authenticated publication on origins with an active token. Test programs own their own network policy; LWPT's live-network programs require `LWPT_ENABLE_NETWORK=1`.

## Product and Roadmap Boundaries

[`VISION.md`](./VISION.md) is the canonical product direction. GitHub issues and milestones are the roadmap source of truth; do not duplicate their planned scope or scheduling in repository documentation. Current documentation describes shipped behavior and links to investigated issues where a known gap matters.

## Quick Reference

Workflow knowledge that is not derivable from the command surface. The generated command reference below (the `lwpt agents` block) is canonical for subcommands, usage, and options.

| Want to... | Run |
| --- | --- |
| First-time setup after clone | `./bootstrap.sh` then `./build/lwpt install` |
| Run LWPT's E2E paths offline | `./build/lwpt test 'tests/e2e/*.Test.pas' 'packages/*/tests/e2e/*.Test.pas'` |
| Add a dependency without `lwpt add` | edit `lwpt.toml`, then `./build/lwpt install` |
| See which git-host deps have newer tags | `./build/lwpt outdated` (`--json` for the machine report) |
| Initialize or run a self-hosted registry origin | `./build/lwpt registry init` then `./build/lwpt registry serve` |
| Update outdated git-host deps | `./build/lwpt update` or `./build/lwpt update <name>` |
| Update a dependency's version spec by hand | edit the spec in `lwpt.toml`, then `./build/lwpt install`, or `./build/lwpt add <source@new-version>` for an unpatched entry of the same name. Either path prunes the replaced archive |
| Drop a dependency and its committed state | `./build/lwpt remove <name>` (deleting the entry by hand and running `install` keeps its module and archive) |
| Show the version | `./build/lwpt --version` |
| Apply local diagnostic rules | `./build/lwpt lint` ([write rules](./docs/user/lint.md)) |
| Report Pascal token clones | `./build/lwpt duplication` (`--json` for the machine envelope) |

<!-- lwpt:agents:begin -->

## `lwpt` command reference

Generated by `lwpt agents` from the toolkit's command registry and this project's manifest. Everything between the `lwpt:agents` markers is machine-written: edit outside the markers only, regenerate with `lwpt agents`, verify with `lwpt agents --check`. Run `lwpt <command> --help` for the same reference in a terminal.

### Subcommands

- `lwpt install [--preview <name> [--json] | [--frozen | --offline | --accept-moved-tags] [--silent]]` — Resolve and fetch dependencies
  - `--frozen` — Verify the lockfile, installed packages and generated compiler paths offline without updating them
  - `--offline` — Restore locked dependency state without network access
  - `--accept-moved-tags` — Re-pin locked tags that now point at a different commit (after review)
  - `--preview=<value>` — Show files selected from a direct dependency or workspace without installing
  - `--json` — Emit the file preview as a machine-readable document
  - `--silent` — Suppress progress and print the result of each command or watch cycle
- `lwpt add <source[@version]> [--name <name>] [--dev] [--silent]` — Add a dependency to the manifest and install it
  - `--name=<value>` — Dependency name in the manifest (default: the source's last path segment)
  - `--dev` — Install a development dependency for this project and keep it out of consumers
  - `--silent` — Suppress progress and print the result of each command or watch cycle
- `lwpt patch <name> [--commit] [--silent]` — Edit a private copy of an installed direct dependency
  - `--commit` — Capture the editable copy as a unified diff and install the patched dependency
  - `--silent` — Suppress progress and print the result of each command or watch cycle
- `lwpt remove <name> [<name>...] [--silent]` — Remove dependencies from the manifest and prune their modules
  - `--silent` — Suppress progress and print the result of each command or watch cycle
- `lwpt outdated [--json] [--silent]` — Compare locked git-host dependencies to advertised tags
  - `--json` — Emit a machine-readable report of each compared dependency
  - `--silent` — Suppress progress and print the result of each command or watch cycle
- `lwpt update [name ...] [--silent]` — Bump constraints and reinstall newer git-host dependencies
  - `--silent` — Suppress progress and print the result of each command or watch cycle
- `lwpt build [entry...] [--list [--json] | [--mode dev|release] [--clean] [--jobs N] [--verbose] [--no-cache] [--watch] [--silent] [--run [-- args...]]]` — Compile manifest build entries
  - `--mode=<value>` — Build mode: dev (default) or release
  - `--clean` — Force a full rebuild in fresh private staging
  - `--jobs=<N>` — Maximum concurrent build entries (default: machine budget)
  - `--verbose` — Replay successful build-entry logs
  - `--no-cache` — Compile without reading or writing reusable build results
  - `--list` — List entries and prerequisites without setup. Accepts entry names and --json only
  - `--json` — With --list, print one versioned JSON object
  - `--run` — Run one host executable after publication. Pass program arguments after --
  - `--watch` — Build immediately and rebuild affected entries after saves
  - `--silent` — Suppress progress and print the result of each command or watch cycle
- `lwpt deps <entry|test|file>... [--define NAME] [--json] [--silent]` — Explain Pascal unit and include dependencies without compiling
  - `--define <value>` — Assume this symbol for simple conditional guards. Repeat for more symbols
  - `--json` — Print one versioned JSON object
  - `--silent` — Suppress progress and print the result of each command or watch cycle
- `lwpt affected [entry|test|file...] (--changed PATH | --added PATH | --deleted PATH | --renamed OLD=NEW | --stdin | --base REF [--head REF]) [--extra-inputs GLOB] [--json] [--silent]` — Explain compiler readers and suggest targets for changed paths
  - `--changed <value>` — A modified file. Repeat for more files
  - `--added <value>` — A new file
  - `--deleted <value>` — A removed file
  - `--renamed <value>` — A rename written as OLD=NEW
  - `--extra-inputs <value>` — Select the full scope when a path matches this glob
  - `--stdin` — Read paths or tab-separated M/A/D/R records
  - `--base=<value>` — Compare a local Git revision to the checkout
  - `--head=<value>` — Require a clean checkout at this revision
  - `--json` — Print one versioned JSON object
  - `--silent` — Suppress progress and print the result of each command or watch cycle
- `lwpt format [selector...] [--check] [--silent]` — Format code (opt into unit ordering with format.group-uses or format.sort-uses)
  - `--check` — Report files needing formatting without rewriting; exit 1 if any
  - `--silent` — Suppress progress and print the result of each command or watch cycle
- `lwpt lint [selector...] [--json] [--silent]` — Run configured Pascal lint rules over the analysis scope
  - `--json` — Emit the deterministic machine-readable analysis envelope
  - `--silent` — Suppress progress and print the result of each command or watch cycle
- `lwpt duplication [--json] [--silent]` — Report manifest-scoped Pascal token clones
  - `--json` — Emit the deterministic machine-readable analysis envelope
  - `--silent` — Suppress progress and print the result of each command or watch cycle
- `lwpt test [selector...] [--list [--json] | [--jobs N] [--bail N] [--verbose] [--inventory | [--report <file>] [--watch]] [--no-cache] [--priority PATH] [--silent]]` — Discover and run *.Test.pas files
  - `--jobs=<N>` — Maximum concurrent test programs (default: shared machine budget)
  - `--bail=<N>` — Stop after N compile or runtime failures; 0 runs the full queue
  - `--verbose` — Replay successful test logs
  - `--inventory` — Emit registered suites and cases as deterministic JSON without running tests
  - `--no-cache` — Compile without reading or writing reusable test executables
  - `--list` — List matching files without setup. Accepts selectors and --json only
  - `--json` — With --list, print one versioned JSON object
  - `--report=<value>` — Write test results and failed paths as JSON after hooks and cleanup
  - `--priority <value>` — Claim this selected path early on parallel runs with bail disabled. Repeat for more paths
  - `--watch` — Run immediately and rerun the selection after saves
  - `--silent` — Suppress progress and print the result of each command or watch cycle
- `lwpt repair [--silent]` — Recover project and shared-cache residue and upgrade a v3 lockfile to v4
  - `--silent` — Suppress progress and print the result of each command or watch cycle
- `lwpt registry <init|sync|verify|rotate-key|publish|issue-token|revoke-token|serve> [<archive>] [--data-dir <path>] [configuration options] [--silent]` — Initialize, synchronize, verify, rotate keys, publish, manage publication tokens or serve a self-hosted registry
  - `--data-dir=<value>` — Registry data directory (default: .lwpt/registry)
  - `--identity=<value>` — Stable canonical HTTPS origin identity (init only)
  - `--base-url=<value>` — Canonical public base URL (init only; default: http://localhost:8080)
  - `--listen=<value>` — Listen address (init only; default: localhost)
  - `--port=<N>` — Listen port (init only; default: 8080)
  - `--tls-pkcs12=<value>` — PKCS#12 identity path required by HTTPS (init only)
  - `--tls-password-env=<value>` — Environment variable containing the PKCS#12 password (init only)
  - `--role=<value>` — Registry role: origin (default) or mirror (init only)
  - `--upstream=<value>` — Canonical upstream base URL (required for mirror init)
  - `--key-id=<value>` — Pinned origin root Ed25519 key ID (required for mirror init and publish)
  - `--public-key=<value>` — Pinned origin root public key in hex: encoding (required for mirror init and publish)
  - `--from-key=<value>` — Expected current signing key ID (required for rotate-key; guards retries)
  - `--max-store-bytes=<value>` — Mirror data-directory byte budget (mirror init only; default: 34359738368)
  - `--max-sync-bytes=<value>` — Bytes one mirror synchronization may add (mirror init only; default: 8589934592)
  - `--packages=<value>` — Comma-separated package names, `name*` prefixes, or `*` the token may use (issue-token only)
  - `--actions=<value>` — Token actions: publish, yank, or publish,yank (issue-token only; default: publish)
  - `--expires-days=<value>` — Token lifetime in days, 1 to 365 (issue-token only; default: 90)
  - `--label=<value>` — Printable token label shown by verify (issue-token only)
  - `--token-id=<value>` — ID of the token to revoke (revoke-token only)
  - `--origin=<value>` — Origin contact base URL to publish to (publish only; the archive path follows publish)
  - `--token-env=<value>` — Environment variable holding the publication token (publish only; default: LWPT_REGISTRY_TOKEN)
  - `--full` — Verify the client proof and read every referenced archive (verify only)
  - `--silent` — Suppress progress and print the result of each command or watch cycle
- `lwpt init [--yes] [--force | --adopt | --from <program>] [--silent]` — Start a LWPT project or adopt a manifest or Pascal program
  - `--yes` — Skip prompts and use defaults derived from the directory name
  - `--force` — Overwrite the manifest and starter program without asking
  - `--adopt` — Fill in missing scaffold around an existing manifest without modifying it
  - `--from=<value>` — Create a manifest for an existing project-relative Pascal program
  - `--silent` — Suppress progress and print the result of each command or watch cycle
- `lwpt run [<task-name> | <subcommand> [subcommand-args...]] [--silent]` — List tasks and aliases with no arguments, or run one by name
  - `--silent` — Suppress progress and print the result of each command or watch cycle
- `lwpt health [--json] [--hotspots] [--silent]` — Report Pascal complexity and optional Git hotspots
  - `--json` — Write the deterministic machine-readable report
  - `--hotspots` — Enrich complexity with the latest 100 commits of local Git churn
  - `--silent` — Suppress progress and print the result of each command or watch cycle
- `lwpt agents [--check] [--silent]` — Write or verify the agent-facing command reference in AGENTS.md
  - `--check` — Verify the AGENTS.md block matches the current command surface; exit 1 when stale
  - `--silent` — Suppress progress and print the result of each command or watch cycle

### Run tasks

No run tasks declared in `lwpt.toml`.

### Manifest schema

Generated from the same immutable structural registry used by manifest validation. Domain-specific syntax and cross-field rules remain in the parser; see the project documentation for those details.

- `[package]` — table; all manifests; invalid values are ignored as absent; unknown keys are ignored. Package identity and Pascal unit roots.
  - `name`: string; optional; default: `unnamed`; invalid values are ignored as absent. Package name; the legacy root name fallback still warns.
  - `version`: string; optional; default: `0.0.0`; invalid values are ignored as absent. Package version.
  - `units`: array of strings; optional; default: `empty`; invalid values and items are skipped. Pascal unit-root paths.
- `[dependencies]` — table; all manifests; invalid values are ignored as absent; unknown keys are ignored. Named dependency declarations.
  - `<name>`: string or table; optional; other values retain legacy handling. Bare `<source>@<version>` shorthand or an inline table.
- `[dev-dependencies]` — table; all manifests; invalid values are errors; unknown keys are ignored. Like [dependencies], included for the current project and its discovered workspaces only. Tools contribute regular dependencies.
  - `<name>`: string or table; optional; invalid values are errors. Development source or an inline dependency table.
- `[dependencies].<name>` — string or inline table; all manifests; other values retain legacy handling; unknown keys are ignored. A source shorthand or expanded dependency declaration.
  - `source`: string; required; invalid values are errors. `owner/repo` (GitHub), `<host>:owner/repo` (built-in or custom host), an HTTPS tarball, a local path, `workspace:<version>`, or `registry:[<alias>/]<package>`.
  - `version`: string; optional; default: `none`; invalid values are ignored as absent. Version range, exact version, SHA, or tag.
  - `include`: array of strings; optional; default: `all files`; invalid values and items are skipped. Post-extraction include globs.
  - `exclude`: array of strings; optional; default: `none`; invalid values and items are skipped. Post-extraction exclude globs.
  - `patch`: string; optional; default: `none`; root manifest only; invalid values are errors. Project-relative unified diff applied after filtering, before hashing.
  - `repo`: retired; optional; invalid values are errors. Retired; any declaration is an error.
  - `ref`: retired; optional; invalid values are errors. Retired; any declaration is an error.
  - `tag`: retired; optional; invalid values are errors. Retired; any declaration is an error.
  - `asset`: retired; optional; invalid values are errors. Retired; any declaration is an error.
  - `path`: retired; optional; invalid values are errors. Retired; any declaration is an error.
  - `subdir`: retired; optional; invalid values are errors. Retired; use include globs.
- `[sources]` — table; all manifests; invalid values are ignored as absent; unknown keys are ignored. Named custom Git-host URL templates.
  - `<name>`: table; optional; invalid values are ignored as absent. One custom source declaration.
- `[sources].<name>` — inline table; all manifests; invalid values are ignored as absent; unknown keys are ignored. One custom Git-host source.
  - `archive`: string; required; invalid values are errors. HTTPS archive template containing {user}, {repository}, and {ref}.
  - `git`: string; required; invalid values are errors. HTTPS smart-HTTP template containing {user} and {repository}.
- `[registries]` — table; root manifest only; invalid values are errors; unknown keys are ignored. Registry origins that `registry:` dependencies resolve through (ADR-0051).
  - `default`: string; optional; default: `the only declared registry`; invalid values are errors. Alias used by `registry:<package>`; the alias `default` is reserved.
  - `<alias>`: table; optional; invalid values are errors. One registry declaration.
- `[registries].<alias>` — table; root manifest only; invalid values are errors; unknown keys are errors. One registry origin: identity, pinned root key, and ordered contacts.
  - `identity`: string; optional; default: `advertised by the contacts, then locked`; invalid values are errors. Canonical HTTPS origin identity.
  - `key-id`: string; required; invalid values are errors. Pinned Ed25519 root key ID (`ed25519:<sha256 of the key>`).
  - `public-key`: string; required; invalid values are errors. Pinned Ed25519 root public key (`hex:<64 hex digits>`).
  - `origin`: string; conditional; default: `identity`; invalid values are errors. Origin contact URL; required when identity is omitted.
  - `mirrors`: array of strings; optional; default: `empty`; invalid values are errors. Mirror contact URLs, tried in order before the origin.
- `[workspaces]` — table; all manifests; invalid values are ignored as absent; unknown keys are ignored. Workspace discovery globs.
  - `include`: array of strings; optional; default: `empty`; invalid values and items are skipped. Workspace discovery globs.
  - `exclude`: array of strings; optional; default: `empty`; invalid values and items are skipped. Workspace exclusion globs.
- `[build]` — table; all manifests; invalid values are ignored as absent; unknown keys are ignored. Single-entry shorthand or named build entries.
  - `<name>`: string or table; optional; other values retain legacy handling. Named entry; build.source enables single-entry shorthand.
- `[build].<name>` — string or table; all manifests; other values retain legacy handling; unknown keys are ignored. One compiler-neutral build entry.
  - `source`: string; conditional; invalid values are ignored as absent. Compiler entry-point path.
  - `output`: string; optional; default: `source path without extension; shorthand: build/<package name>`; invalid values are ignored as absent. Published executable path.
  - `depends`: array of strings; optional; default: `empty`; invalid values are errors. Prerequisite build-entry names.
  - `flags`: array of strings; optional; default: `empty`; root manifest only; invalid values are errors. Ordered compiler-driver arguments.
  - `compiler`: string; optional; default: `[compiler].default`; root manifest only; invalid values are errors. Named compiler-profile override.
  - `target`: table; optional; default: `compiler native target`; root manifest only; invalid values are errors. Explicit target tuple.
  - `prebuild`: table; optional; default: `empty`; root manifest only; invalid values are ignored as absent. Per-entry prebuild command map.
  - `postbuild`: table; optional; default: `empty`; root manifest only; invalid values are ignored as absent. Per-entry postbuild command map.
- `[build].<name>.target` — table; root manifest only; invalid values are errors; unknown keys are errors. An explicit complete compiler target tuple.
  - `os`: string; required; invalid values are errors. Target operating system.
  - `architecture`: string; required; invalid values are errors. Target architecture.
  - `abi`: string; optional; default: `empty`; invalid values are errors. Optional target ABI.
  - `environment`: string; optional; default: `empty`; invalid values are errors. Optional target execution environment.
- `[compiler]` — table; root manifest only; invalid values are errors; unknown keys are ignored. Root-owned compiler profile selection.
  - `default`: string; optional; default: `host default`; invalid values are errors. Default profile name.
  - `profiles`: table; optional; default: `empty`; invalid values are errors. Named compiler-profile map.
- `[compiler.profiles].<name>` — table; root manifest only; invalid values are errors; unknown keys are ignored. One built-in or external compiler profile.
  - `driver`: string; required; invalid values are errors. Built-in or external driver identity.
  - `command`: string; optional; default: `driver default`; invalid values are errors. Direct compiler command.
  - `args`: array of strings; optional; default: `empty`; invalid values are errors. Ordered command arguments.
  - `version`: string; optional; default: `*`; invalid values are errors. Compiler version constraint.
  - `inputs`: array of strings; optional; default: `empty`; invalid values are errors. Files and directories the command reads that the reusable-result fingerprint must cover.
  - `executable`: retired; optional; invalid values are errors. Retired; use command and args.
  - `script`: retired; optional; invalid values are errors. Retired; use command and args.
- `[version]` — table; all manifests; invalid values are ignored as absent; unknown keys are ignored. Generated version-include settings.
  - `output`: string; optional; default: `empty`; invalid values are ignored as absent. Generated include path.
  - `prefix`: string; optional; default: `BAKED`; invalid values are ignored as absent. Generated constant prefix.
  - `constant-only`: boolean; optional; default: `false`; invalid values are errors. Write only the version declaration inside an existing const section, without a build date.
- `[lwpt]` — table; all manifests; invalid values are ignored as absent; unknown keys are ignored. Toolkit-state path overrides.
  - `modules-dir`: string; optional; default: `toolkit default`; invalid values are ignored as absent. Installed-module directory override.
  - `archives-dir`: string; optional; default: `toolkit default`; invalid values are ignored as absent. Archive-cache directory override.
  - `tmp-dir`: string; optional; default: `toolkit default`; invalid values are ignored as absent. Private temporary directory override.
  - `sessions-dir`: string; optional; default: `toolkit default`; invalid values are ignored as absent. Private compiler-session directory override.
  - `cfg-file`: string; optional; default: `toolkit default`; invalid values are ignored as absent. Compiler response-file override.
- `[format]` — table; all manifests; invalid values are ignored as absent; unknown keys are ignored. Formatter scope and uses-clause policy.
  - `include`: array of strings; optional; default: `empty`; invalid values and items are skipped. Formatter-scope additions.
  - `exclude`: array of strings; optional; default: `empty`; invalid values and items are skipped. Formatter-scope subtraction.
  - `sort-uses`: boolean; optional; default: `same as group-uses, otherwise false`; invalid values are errors. Alphabetise eligible uses clauses within each group. Changing unit order can change program behavior.
  - `group-uses`: boolean; optional; default: `same as sort-uses, otherwise false`; invalid values are errors. Group platform, compiler library, package and project units. Comments or directives preserve order.
- `[analysis]` — table; all manifests; invalid values are errors; unknown keys are ignored. Shared Pascal analysis source scope.
  - `include`: array of strings; optional; default: `empty`; invalid values are errors. Analysis-scope additions.
  - `exclude`: array of strings; optional; default: `empty`; invalid values are errors. Analysis-scope subtraction.
- `[lint]` — table; root manifest only; invalid values are errors; unknown keys are errors. Explicit interpreted lint rules and workspace policy.
  - `rulesets`: array of strings; optional; default: `empty`; invalid values are errors. Local ruleset paths or builtin:recommended. No implicit rules.
  - `inherit`: boolean; optional; default: `true`; invalid values are errors. Apply root lint policy to this workspace.
  - `severity`: table; optional; default: `empty`; invalid values are errors. Map quoted ruleset.rule identifiers to info, warning, error or off.
- `[health]` — table; all manifests; invalid values are errors; unknown keys are errors. Optional complexity and hotspot limits.
  - `paths`: table; optional; default: `unset`; invalid values are errors. Patterns start at the declaring manifest. The last match per field wins among folders and globs.
  - `max-routine-cyclomatic`: integer; optional; default: `unset`; invalid values are errors. Non-negative routine cyclomatic limit.
  - `max-routine-cognitive`: integer; optional; default: `unset`; invalid values are errors. Non-negative routine cognitive limit.
  - `max-file-cyclomatic`: integer; optional; default: `unset`; invalid values are errors. Non-negative file cyclomatic limit.
  - `max-file-cognitive`: integer; optional; default: `unset`; invalid values are errors. Non-negative file cognitive limit.
  - `max-hotspot-score`: integer; optional; default: `unset`; invalid values are errors. Integer hotspot limit from 0 to 100.
- `[health.paths."<pattern>"]` — table; all manifests; invalid values are errors; unknown keys are errors. Per-file overrides for health. A literal file wins over a matching folder or glob.
  - `max-routine-cyclomatic`: integer; optional; default: `inherit`; invalid values are errors. Non-negative routine cyclomatic limit.
  - `max-routine-cognitive`: integer; optional; default: `inherit`; invalid values are errors. Non-negative routine cognitive limit.
  - `max-file-cyclomatic`: integer; optional; default: `inherit`; invalid values are errors. Non-negative file cyclomatic limit.
  - `max-file-cognitive`: integer; optional; default: `inherit`; invalid values are errors. Non-negative file cognitive limit.
  - `max-hotspot-score`: integer; optional; default: `inherit`; invalid values are errors. Integer hotspot limit from 0 to 100.
  - `exclude`: boolean; optional; default: `inherit`; invalid values are errors. Omit matching files from this command only.
- `[duplication]` — table; all manifests; invalid values are errors; unknown keys are ignored. Token-clone floor and optional percentage limit.
  - `paths`: table; optional; default: `unset`; invalid values are errors. Patterns start at the declaring manifest. The last match per field wins among folders and globs.
  - `maximum-percent`: integer; optional; default: `unset`; invalid values are errors. Integer duplication limit from 0 to 100.
  - `minimum-tokens`: integer; optional; default: `100`; invalid values are errors. Clone floor; minimum accepted value is 25.
- `[duplication.paths."<pattern>"]` — table; all manifests; invalid values are errors; unknown keys are errors. Per-file clone floor and exclusion. The percentage remains project-wide.
  - `minimum-tokens`: integer; optional; default: `inherit`; invalid values are errors. Clone floor; minimum accepted value is 25.
  - `exclude`: boolean; optional; default: `inherit`; invalid values are errors. Omit matching files from this command only.
- `[test]` — table; all manifests; invalid values are ignored as absent; unknown keys are ignored. Test compiler and scheduler policy.
  - `bail`: integer; optional; default: `0`; invalid values are errors. Non-negative failure count; zero runs the full queue.
  - `flags`: array of strings; optional; default: `empty`; root manifest only; invalid values are errors. Ordered test compiler arguments.
- `[preinstall] / [postinstall] / [prebuild] / [postbuild] / [pretest] / [posttest]` — table; root manifest only; invalid values are ignored as absent; unknown keys are ignored. Root lifecycle command maps.
  - `<name>`: string or table; optional; invalid values are errors. One lifecycle hook.
- `<hook entry>` — string or inline table; root manifest only; invalid values are errors; unknown keys are errors. A direct command with optional staleness gating.
  - `command`: string; required; invalid values are errors. Direct child-process command.
  - `args`: array of strings; optional; default: `empty`; invalid values are errors. Ordered command arguments.
  - `inputs`: array of strings; conditional; default: `empty`; invalid values are errors. Non-empty staleness input globs.
  - `output`: string; conditional; default: `empty`; invalid values are errors. Staleness output, paired with inputs.
  - `script`: retired; optional; invalid values are errors. Retired; use command and args.
- `[<task-name>]` — table; root manifest only; invalid values are errors; unknown keys are errors. An otherwise-unknown top-level section carrying command.
  - `command`: string; required; invalid values are errors. Direct child-process command.
  - `args`: array of strings; optional; default: `empty`; invalid values are errors. Ordered command arguments.
  - `inputs`: array of strings; conditional; default: `empty`; invalid values are errors. Non-empty staleness input globs.
  - `output`: string; conditional; default: `empty`; invalid values are errors. Staleness output, paired with inputs.
  - `script`: retired; optional; invalid values are errors. Retired; use command and args.

<!-- lwpt:agents:end -->

<!-- known-good-route:agents:begin -->

## Agent skills

Generated from the `metadata.agents-role` and `metadata.agents-text` of the skills installed in `.agents/skills`. Edit outside the `known-good-route:agents` markers only.

Delivery (`ORCHESTRATION.md`): entry points that develop, review, test or publish a change continue through `/deliver` to the `merged` endpoint. A defaulted setting gives way to a default stated in the person's standing global agent instructions.

- Always apply `agent-writing`: Write replies, reports, PR and issue text, and docs that give the answer first, in plain words, define or drop any label the reader has not seen, and keep the evidence; a correction re-runs its check first.
- Start with `/code-review`: Review a PR, branch, or worktree for evidence-backed findings.
- Start with `/create-issue`: File a project-aligned GitHub issue from a short description.
- Start with `/create-pr`: Publish the current change as a pull request and bring it to ready for review.
- Start with `/create-release`: Prepare or publish a release through the repository's release workflow.
- Start with `/deliver`: Carry one feature, bug, issue, branch, or PR to its verified delivery endpoint.
- Start with `/implement`: Develop an issue or idea until its requirements are verified.
- Start with `/milestone-rush`: Complete one confirmed milestone, from its work items to its release.
- Start with `/roadmap-review`: Turn current project evidence into a verified version plan.
- Start with `/run-retro`: Review a workstream and agree process improvements.
- Start with `/test-against-spec`: Test a change against its requirements through the real interface.
- Start with `/update-pr`: Push new changes to an existing pull request and refresh its metadata.

<!-- known-good-route:agents:end -->

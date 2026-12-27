# LWPT documentation

**Using LWPT:** start with the [consumer guide](user/consumer-guide.md) for installation,
a working project, and capability selection. **Contributing to LWPT:** follow the
[contributor quick start](contributor/quick-start.md). [llms.txt](../llms.txt) provides a compact
index linking to the same canonical Markdown sources.

Index of the [`docs/`](.) folder. The root-level [`README.md`](../README.md), [`AGENTS.md`](../AGENTS.md), [`CONTRIBUTING.md`](../CONTRIBUTING.md), and [`CONTEXT.md`](../CONTEXT.md) are the entry points; everything below is the deep dive.

## User guide

Using LWPT in your own project or running a registry. Landing page: [`user/`](./user/README.md).

| File | Covers |
| --- | --- |
| [`consumer-guide.md`](./user/consumer-guide.md) | Released-tool installation, CLI and testing dependencies, runnable consumer example, tasks, and capability references |
| [`cli-package.md`](./user/cli-package.md) | Building a program's command line on the `cli` package: host description, option kinds, parse rules, top-level flags, argument pass-through, the end-of-options marker, subcommand aliasing, usage errors, and in-process tests |
| [`http-client.md`](./user/http-client.md) | Making HTTP requests with the `httpclient` package: limits and errors, where a request may go, cancellation, exchange events, compressed bodies, connections kept open, your own URL rules, and the package's build variants |
| [`build-system.md`](./user/build-system.md) | Bootstrap pattern, `lwpt build` contract, `[build]` section + lifecycle hooks (`[prebuild]` / `[postbuild]` / `[pretest]` / etc.), `build/` output rules, cross-compile |
| [`lint.md`](./user/lint.md) | Write diagnostic rules for selected Pascal files and configure workspace severities |
| [`health.md`](./user/health.md) | `lwpt health` scope, Pascal complexity scoring, thresholds, Git hotspot formula, and JSON schema |
| [`registry-spec.md`](./user/registry-spec.md) | Open origin-and-mirror HTTP registry protocol: stable identity, immutable records/objects, signed snapshots, publication, synchronization, and conformance fixtures |
| [`registry-deployment.md`](./user/registry-deployment.md) | Running a registry origin or mirror: the example container image in [`examples/registry/`](./examples/registry/), TLS and reverse-proxy shapes, secrets and tokens, graceful shutdown, backup and restore, upgrades, operational limits, portability assumptions, and the CI evidence |

## Contributor guide

Building, testing, and releasing LWPT itself. Landing page: [`contributor/`](./contributor/README.md).

| File | Covers |
| --- | --- |
| [`compatibility.md`](./contributor/compatibility.md) | 1.x compatibility, supported project formats, machine reports and release checks. |
| [`architecture.md`](./contributor/architecture.md) | Tech stack, the package-manager-is-the-foundation through-line, manifest model, resolver shape, fetch/extract/build/test pipeline, `.lwpt/` layout, error/idempotency model, deferred-contracts note |
| [`quick-start.md`](./contributor/quick-start.md) | Contributor setup: install FPC + InstantFPC + Lefthook, bootstrap LWPT itself, build, test, and common errors |
| [`tooling.md`](./contributor/tooling.md) | Pinned tool versions, environment variables, lint/format/test commands, per-platform TLS backend (SChannel / SecureTransport / OpenSSL), EXDEV fallback, where each deferred contract lives |
| [`code-style.md`](./contributor/code-style.md) | Naming, file layout, formatter rules, manifest scope with protected toolkit state, line-endings, design tokens |
| [`deployment.md`](./contributor/deployment.md) | Platform tier matrix, release process, per-platform TLS backend (SChannel / SecureTransport / OpenSSL), macOS quarantine, codesigning policy |
| [`ci.md`](./contributor/ci.md) | CI workflow shape (`ci.yml` / `release.yml` / `toolchain.yml`), trigger split, cross-build toolchain cache, install scripts |
| [`testing.md`](./contributor/testing.md) | Repository-owned test groups, selector policy, fixture strategy, mock HTTP server, the binary-fetch regression, test inventory |
| [`packages.md`](./contributor/packages.md) | The package set, divergence vs GocciaScript-older-copies, bootstrap chicken-and-egg, graduation roadmap (per [ADR-0017](./adr/0017-packages-lwpt-canonical.md)) |

## Decision records

[`adr/`](./adr/) holds Architectural Decision Records — short notes documenting non-obvious choices that future readers will wonder about. They're append-only: superseded decisions get new ADRs that reference the old, never edits-in-place.

| ADR | Topic |
| --- | --- |
| [0001](./adr/0001-program-name-as-constant.md) | Project name expressed as a single constant, never hardcoded |
| [0002](./adr/0002-lwpt-namespace-zero-install.md) | `.lwpt/` namespace, zero-install by default (modules + archives committed) |
| [0003](./adr/0003-vendored-permanent-fork-graduation.md) | (Superseded by [0017](./adr/0017-packages-lwpt-canonical.md).) Vendored code is a permanent fork, with a graduation roadmap — kept as historical record |
| [0004](./adr/0004-http-registry-deferred-to-v2.md) | (Completed by [0051](./adr/0051-registry-dependency-sources.md).) HTTP registry source kind deferred to v2 — kept as historical record |
| [0005](./adr/0005-self-host-build.md) | LWPT builds LWPT (self-host) with a one-time bootstrap script |
| [0006](./adr/0006-stack-contracts-deferred-from-v1.md) | Four stack contracts (link, duplication, codebase-health, architectural-drift) deferred from v1 |
| [0007](./adr/0007-formatter-scope-manifest-declared.md) | Formatter scope is manifest-declared (`[package].units` + `[format].include` minus `[format].exclude`, globs + explicit recursion); toolkit-state exception added by ADR-0028 |
| [0008](./adr/0008-lockfile-schema-v2-archive-hash.md) | Lockfile schema v2 splits `archiveHash` from `computedHash` for two-hash `--frozen` verification |
| [0009](./adr/0009-source-syntax-and-tag-resolution.md) | Source syntax (`<source>@<spec>` shorthand; git-host / URL / local kinds) + git smart-HTTP tag resolution; lockfile schema v3 |
| [0010](./adr/0010-init-subcommand.md) | `lwpt init` interactive scaffold + npm-init-y semantics with `--yes` |
| [0011](./adr/0011-build-lifecycle-hooks.md) | Direct-command lifecycle hooks (`[preinstall]` / `[postinstall]` / `[prebuild]` / `[postbuild]` / `[pretest]` / `[posttest]` + per-build-entry inline hooks) with shared strict staleness evaluation |
| [0012](./adr/0012-manifest-placeholder-interpolation.md) | Manifest placeholder interpolation (`{package.*}`, `{item.*}`, `{platform.*}`) with two-pass resolution and strict unknown-name errors |
| [0013](./adr/0013-run-subcommand-and-build-rename.md) | `lwpt run` for user-declared run tasks + subcommand aliasing; `[build]` entries with optional independent target tuples |
| [0014](./adr/0014-packages-extraction.md) | Workspace packages under `packages/<name>/` for HTTPClient / CLI / Semver / TOML (extended by ADR-0015 to add `testing`); `[workspaces]` auto-discovery; monorepo symlink/junction install |
| [0015](./adr/0015-drop-export-testing-becomes-workspace-package.md) | `lwpt export` retired; `TestingPascalLibrary` graduates to the `testing` workspace package; subcommand surface 8 → 7 |
| [0016](./adr/0016-tls-backend-per-platform.md) | TLS backend is platform-native (SChannel on Windows, SecureTransport on macOS, OpenSSL on Linux); CI guard prevents OpenSSL DLL dependency on Windows |
| [0017](./adr/0017-packages-lwpt-canonical.md) | Packages are LWPT-canonical workspace projects; GocciaScript is the first named adopter committed to Path A (full toolchain adoption); supersedes [0003](./adr/0003-vendored-permanent-fork-graduation.md) |
| [0018](./adr/0018-install-transaction-module.md) | Install transaction moves behind a dedicated `LWPT.Install` module; hooks stay outside, frozen remains verification-only, and lockfile/cfg commits are owned by the transaction seam; the install lock is shared with `lwpt repair` since [0053](./adr/0053-install-lock-ownership-and-reclamation.md) |
| [0019](./adr/0019-add-remove-subcommands.md) | `lwpt add` + `lwpt remove` as manifest-editing frontends to the install transaction; install-before-write ordering; lockfile-diff pruning of orphaned modules + archives (plain `install` prunes replaced archives since [0054](./adr/0054-install-prunes-replaced-archives.md)); subcommand surface 7 → 9 |
| [0020](./adr/0020-isolated-build-sessions.md) | Invocation-private compiler staging, revalidated short-lock publication, session-safe clean, and repair reclamation |
| [0021](./adr/0021-machine-wide-worker-budget.md) | Per-user machine worker capacity coordinated through fair, reclaimable filesystem leases |
| [0022](./adr/0022-compiler-neutral-build-request.md) | Compiler-neutral versioned build requests, target tuples, capabilities, and normalized results; FPC was the only adapter at acceptance (Delphi, Blaise, and Lakon drivers have since shipped) |
| [0023](./adr/0023-parallel-build-target-scheduler.md) | Dependency-aware, bounded parallel target scheduling with deterministic reporting and publication |
| [0024](./adr/0024-openssl-server-tls-accept.md) | Server-side TLS accept via nonblocking memory-BIO OpenSSL 3 with PKCS#12 identities on Unix-not-Darwin (originally also Windows, superseded there by [0033](./adr/0033-schannel-server-tls-accept-on-windows.md)); on macOS the HTTPClient server context uses Secure Transport, and only the registry's HTTPS listener uses Network.framework, on Darwin kernel 25 and newer ([0043](./adr/0043-self-hosted-registry-origin.md)) |
| [0025](./adr/0025-cascading-process-tree-cancellation.md) | Cascading process-tree cancellation via Unix signal-forwarding and Windows nested Job Objects. On macOS, [0071](./adr/0071-darwin-process-group-exit.md) requires checking group exit after `EPERM`. |
| [0026](./adr/0026-release-version-stamp-from-tag.md) | Release binaries stamp the version from the git tag; dev builds stamp from the manifest |
| [0027](./adr/0027-agents-subcommand.md) | `lwpt agents` writes/verifies a marker-fenced AGENTS.md block; subcommand surface 9 → 10. [0075](./adr/0075-agents-block-points-at-help.md) replaces the block's contents. |
| [0028](./adr/0028-default-toolkit-state-format-exclusion.md) | Formatter excludes root `.lwpt/**` by default while explicit includes opt matching files back in |
| [0029](./adr/0029-fpc-compiler-driver.md) | Neutral compiler-driver seam with on-demand FPC target probes, unified argument translation, failure classification, and normalized diagnostics |
| [0030](./adr/0030-root-compiler-profiles.md) | Root-owned named compiler commands, out-of-process host registration, deterministic selection precedence, and the short-lived external-driver TOML protocol |
| [0031](./adr/0031-fixed-point-single-version-resolution.md) | Deterministic fixed-point dependency discovery, authoritative Git ref identity, graph-wide highest-version selection, and publish-after-validation |
| [0032](./adr/0032-managed-delivery-state-and-proof.md) | (Superseded by [0046](./adr/0046-skill-owned-delivery.md).) Managed delivery through an explicit transition endpoint, phase labels, and exact native-topology full-CI proofs — kept as historical record |
| [0033](./adr/0033-schannel-server-tls-accept-on-windows.md) | Windows server TLS accept moves to native SChannel + crypt32, removing OpenSSL from Windows entirely and giving `i386-win32` server accept; supersedes the Windows half of [0024](./adr/0024-openssl-server-tls-accept.md) |
| [0034](./adr/0034-freeze-test-selection-before-pretest.md) | Test discovery and file/directory/glob selection freeze before `pretest`; hooks may prepare inputs but cannot add programs to the invocation |
| [0035](./adr/0035-runtime-test-registration-inventory.md) | Runtime test-registration inventory: `lwpt test --inventory` reports registered suites and cases as deterministic JSON without running test bodies, and the committed `tests/test-inventory.tsv` verifies counts per platform and renders the count cells in `docs/contributor/testing.md`; [0084](./adr/0084-no-test-total-in-documentation.md) removes the aggregate table |
| [0036](./adr/0036-per-user-dependency-archive-cas.md) | Verified dependency archives reuse one per-user immutable SHA-256 object while project-owned archives and frozen verification remain authoritative; amended by [#479](https://github.com/frostney/lwpt/issues/479) so a cache root another user can change is treated as unavailable |
| [0037](./adr/0037-verified-build-result-cache.md) | Verified compiler-neutral build-result reuse through per-user immutable manifests and artifacts, with explicit bypass |
| [0038](./adr/0038-local-producer-leases.md) | Local producer leases: one producer per cache object key, held by a non-inherited operating-system file lock, coalesces concurrent cache misses; waiters recheck before work, and a crashed producer's released guard is reclaimable |
| [0039](./adr/0039-outdated-update-subcommands.md) | `lwpt outdated` + `lwpt update` as the Dependabot-equivalent for git-host dependencies over smart-HTTP tag listing; `update` rewrites constraints in place and runs the install transaction; subcommand surface 12 → 14. [0086](./adr/0086-updates-keep-pins-ahead.md) keeps pins that are ahead. |
| [0040](./adr/0040-bounded-shared-cache-lifecycle.md) | One aggregate per-user shared-cache byte budget (default 10 GiB, `LWPT_CACHE_MAX_BYTES`) with deterministic least-recently-used eviction, per-object guards, and `lwpt repair` as the only maintenance path; amended by [#405](https://github.com/frostney/lwpt/issues/405) so admissions judge the budget from a guarded usage ledger and eviction goes to a low-water mark a tenth below it |
| [0041](./adr/0041-verified-test-executable-cache.md) | Verified test executables are reused through the build-result cache under a distinct `test-program` identity; every hit still runs, and test results are never cached |
| [0042](./adr/0042-keep-test-grouping-in-userland.md) | Test grouping stays in userland: `lwpt test` runs every discovered program or exactly the selected ones, with no path-inferred tiers or `--tier`; inventory schema v2 drops the tier field |
| [0043](./adr/0043-self-hosted-registry-origin.md) | Self-hosted registry origin command family, content-addressed storage, atomic signed state, recovery, and native TLS lifecycle |
| [0044](./adr/0044-test-seams-only-in-test-builds.md) | `LWPT_TEST_*` fetch and fault seams compile only into the `lwpt-testing` build (`INSTALL_TESTING`); release binaries ignore them |
| [0045](./adr/0045-verified-registry-mirror.md) | Verified registry mirror: `registry init --role mirror`, `registry sync` as the mirror's only network operation, `registry verify`, local `registry rotate-key`, hash-bound accepted state, transfer and disk budgets, and the checkpoint lifetime ceiling and clock-rollback floor; extends [0043](./adr/0043-self-hosted-registry-origin.md). Registry writes are superseded by [0074](./adr/0074-registry-directory-handles.md). |
| [0046](./adr/0046-skill-owned-delivery.md) | Delivery is skill-owned: the repository keeps the `delivery-admission` PR gate, manual and diagnostic `ci.yml` dispatch, and a full-CI run on every PR's exact head; supersedes [0032](./adr/0032-managed-delivery-state-and-proof.md). (`pr.yml` and the manual full-CI rule have since retired; `ci.yml` is now the PR gate, see [`ci.md`](./contributor/ci.md).) |
| [0047](./adr/0047-commit-pins-must-be-reachable.md) | Commit-SHA pins must be full SHAs reachable from an advertised branch or tag, proven with a commits-only protocol v2 fetch; amends [0009](./adr/0009-source-syntax-and-tag-resolution.md); extended by [0086](./adr/0086-updates-keep-pins-ahead.md) |
| [0048](./adr/0048-git-host-fetch-trust.md) | Dependency fetches require HTTPS and declared hosts on every hop, refuse every non-globally-reachable address (classified in binary against the IANA registries), and treat locked tags and archives as immutable unless `--accept-moved-tags` |
| [0049](./adr/0049-registry-remote-publication.md) | Remote registry publication: `registry publish` (tar.gz, or zip normalized to one deterministic tar.gz), `issue-token`, and `revoke-token`, expiring Bearer-scoped tokens, content-identity idempotency, lease-serialized commits, audit records, and post-publish inclusion and consistency verification; amends [0043](./adr/0043-self-hosted-registry-origin.md). [0072](./adr/0072-publication-failures.md) defines permanent publication errors. |
| [0050](./adr/0050-outbound-tls-client-options.md) | Outbound TLS client options: per-backend trust-anchor semantics (anchors-only or system plus anchors), PKCS#12 client identities, an explicit `InsecureSkipVerify`, peer-certificate DER, and HTTPClient options confined to the request's origin; amends [0016](./adr/0016-tls-backend-per-platform.md). [0073](./adr/0073-tls-peer-identity.md) updates peer identity verification. |
| [0051](./adr/0051-registry-dependency-sources.md) | Registry dependency sources: `registry:` source syntax and root-only `[registries]` declarations, default-origin precedence, manifest trust pins without trust on first use, contact failover under one origin pin, additive lock fields in schema v3 (since amended to v4 by [0052](./adr/0052-lockfile-schema-v4-framed-tree-digest.md), which leaves them unchanged) with committed selection proofs for network-free `--frozen` and `--offline`, and per-user accepted state; amends [0009](./adr/0009-source-syntax-and-tag-resolution.md), [0048](./adr/0048-git-host-fetch-trust.md), and [0049](./adr/0049-registry-remote-publication.md) |
| [0052](./adr/0052-lockfile-schema-v4-framed-tree-digest.md) | Lock schema v4 and the framed `sha256-tree2` digest. [0070](./adr/0070-one-x-baseline.md) supersedes the conversion and older reader rules. |
| [0053](./adr/0053-install-lock-ownership-and-reclamation.md) | Install and repair share `.lwpt/install.lock`. Repair can take over only when the kernel lock proves the owner has gone. A record without the kernel lock marker needs manual recovery. Amends [0018](./adr/0018-install-transaction-module.md). [0070](./adr/0070-one-x-baseline.md) removes the upgrade after recovery. |
| [0054](./adr/0054-install-prunes-replaced-archives.md) | Every online install, plain `install` included, prunes the archive its new lock replaces for a package that stays in the lock, through `add`'s rollback retention and crash journal; plain `install` never removes a module tree, a package that left the lock, or an archive no lock diff names; amends [0019](./adr/0019-add-remove-subcommands.md) and [0039](./adr/0039-outdated-update-subcommands.md) |
| [0055](./adr/0055-private-task-arguments.md) | Task argument diagnostics identify positions without echoing private values. |
| [0056](./adr/0056-development-dependencies.md) | Root and workspace test tools share the local graph and stay out of dependent projects. |
| [0057](./adr/0057-static-documentation-site.md) | Render the canonical Markdown and a local search index on GitHub Pages. |
| [0058](./adr/0058-package-file-selection.md) | Package authors can exclude files from installed trees. |
| [0059](./adr/0059-target-qualified-units.md) | Choose Pascal unit siblings by target and preserve compiler-only checkouts. |
| [0060](./adr/0060-source-dependencies.md) | Inspect the source files and search paths behind a build or test. |
| [0061](./adr/0061-affected-targets.md) | Separate compiler readers from the targets to run after a change. |
| [0062](./adr/0062-origin-restore.md) | Check client metadata limits before origin activation and verify archive bytes on restore. |
| [0063](./adr/0063-watch-cycles.md) | Coalesce saves, cancel obsolete work and rerun builds and tests. |
| [0064](./adr/0064-dependency-patches.md) | Carry a project edit across dependency installs. |
| [0065](./adr/0065-private-fpc-unit-reuse.md) | Reuse verified FPC units in private build and test directories. The rules for includes and linked files are superseded by [0080](./adr/0080-per-unit-input-records.md). [0082](./adr/0082-shared-units-for-a-pinned-compiler.md) amends sharing under a configured compiler command. |
| [0066](./adr/0066-uses-origins.md) | Group uses clauses by compiler and manifest origin on request. |
| [0067](./adr/0067-interpreted-lint-rules.md) | Interpret diagnostic rules over selected Pascal syntax. [0087](./adr/0087-lint-releases-syntax.md) and [0088](./adr/0088-lint-budgets-each-rule.md) refine the snapshot and budgets. |
| [0068](./adr/0068-compiler-search-order.md) | Preserve manifest priority in generated compiler paths. [0070](./adr/0070-one-x-baseline.md) removes the exception for old forwarding lists. |
| [0069](./adr/0069-scheduling-private-unit-reuse.md) | Schedule independent test compiles while one worker extends the shared set. |
| [0070](./adr/0070-one-x-baseline.md) | Start the 1.x compatibility promise with current project formats. |
| [0071](./adr/0071-darwin-process-group-exit.md) | Confirm group exit after a macOS signal error under [0025](./adr/0025-cascading-process-tree-cancellation.md). |
| [0072](./adr/0072-publication-failures.md) | Distinguish permanent registry commit errors from retryable requests under [0049](./adr/0049-registry-remote-publication.md). |
| [0073](./adr/0073-tls-peer-identity.md) | Verify a TLS peer by its DNS name or IP address and omit the server name for IP connections. |
| [0074](./adr/0074-registry-directory-handles.md) | Check registry directory ownership and publish files through verified directory handles. Extends [0043](./adr/0043-self-hosted-registry-origin.md) and [0049](./adr/0049-registry-remote-publication.md), and supersedes the write policy in [0045](./adr/0045-verified-registry-mirror.md). |
| [0075](./adr/0075-agents-block-points-at-help.md) | The `lwpt agents` block is a constant that points at the installed binary's help, and `lwpt agents --schema` prints the manifest schema. Supersedes the block contents in [0027](./adr/0027-agents-subcommand.md). |
| [0076](./adr/0076-hook-build-context.md) | Build and test hooks receive the mode and target, gated hooks run again when either changes, and the version include precedes prebuild hooks. Extends [0011](./adr/0011-build-lifecycle-hooks.md). |
| [0077](./adr/0077-link-files-for-postbuild-hooks.md) | An entry's postbuild hook can ask for the linker map and object files, which a cached result then carries. Extends [0011](./adr/0011-build-lifecycle-hooks.md) and [0076](./adr/0076-hook-build-context.md). |
| [0078](./adr/0078-test-program-limits.md) | Each test program runs in its own temporary directory; a project can limit its run time and fail it for leftovers. |
| [0079](./adr/0079-test-postbuild-commands.md) | `[test.postbuild]` commands run on each linked test program before it runs, compiled or reused. Extends [0011](./adr/0011-build-lifecycle-hooks.md) and [0077](./adr/0077-link-files-for-postbuild-hooks.md), and amends the inventory rule of [0035](./adr/0035-runtime-test-registration-inventory.md). |
| [0080](./adr/0080-per-unit-input-records.md) | A stored FPC unit records the includes and resources it reads, so a change to one recompiles only its readers. Supersedes two rules in [0065](./adr/0065-private-fpc-unit-reuse.md). |
| [0081](./adr/0081-root-files-count-by-name.md) | A file in the project root is a compiler input only when the compile can read it by name. |
| [0082](./adr/0082-shared-units-for-a-pinned-compiler.md) | Test programs share compiled units when the configured command is FPC itself, or when its profile states `program-independent`. Amends [0065](./adr/0065-private-fpc-unit-reuse.md). |
| [0083](./adr/0083-shared-library-entries.md) | A build entry can be a shared library: its file and recorded names follow the platform and an optional interface version. Extends [0013](./adr/0013-run-subcommand-and-build-rename.md), [0020](./adr/0020-isolated-build-sessions.md) and [0022](./adr/0022-compiler-neutral-build-request.md). |
| [0084](./adr/0084-no-test-total-in-documentation.md) | The testing guide keeps a generated count per test program and no total. Amends [0035](./adr/0035-runtime-test-registration-inventory.md). |
| [0085](./adr/0085-one-http-client.md) | The `httpclient` package is the one client of LWPT and GocciaScript: per-request options, parts named by class, a replaceable URL parser, nonblocking sockets, IPv6, body decoding, and a connection pool with HTTP/2. Refines the address rule of [0048](./adr/0048-git-host-fetch-trust.md). |
| [0086](./adr/0086-updates-keep-pins-ahead.md) | `outdated` and `update` keep a pin that is ahead of the latest tag, or whose order against it is unknown, and order commits and non-version refs by commit history. Refines [0039](./adr/0039-outdated-update-subcommands.md) and extends the Git protocol scope in [0047](./adr/0047-commit-pins-must-be-reachable.md). |
| [0087](./adr/0087-lint-releases-syntax.md) | `lwpt lint` keeps at most 3,000,000 syntax entries in memory, releases the trees no rule reads and builds them again on demand within a second limit; the rules go through the files together. Refines the snapshot and budgets of [0067](./adr/0067-interpreted-lint-rules.md). |
| [0088](./adr/0088-lint-budgets-each-rule.md) | Each lint rule has its own work and string budget, and all rules together have 16 times that. Refines the budgets of [0067](./adr/0067-interpreted-lint-rules.md). |
| [0089](./adr/0089-test-programs-use-the-build-modes.md) | `lwpt test --mode dev\|release` compiles test programs with the flags of a build, `dev` by default, and leaves out `-B` in release mode so that they share units. |
| [0090](./adr/0090-unknown-manifest-keys-are-errors.md) | An unknown key in a known table of the root manifest is an error; in a dependency's manifest it stays ignored. Extends [0051](./adr/0051-registry-dependency-sources.md). |
| [0091](./adr/0091-downloaded-packages-stay-inside-their-files.md) | A downloaded package may only use files it contains, and the lockfile identifies such a source by the package that contains it and the path there. Refines [0051](./adr/0051-registry-dependency-sources.md) and [0090](./adr/0090-unknown-manifest-keys-are-errors.md). |

## Spikes

[`spikes/`](./spikes/) holds point-in-time investigation snapshots — written once, not updated. New decisions land as ADRs or as edits to the appropriate canonical document.

| Spike | Topic |
| --- | --- |
| [`http-registry-spike.md`](./spikes/http-registry-spike.md) | The removed spike consumer, preserved as prior art for the self-hosted registry that shipped under [issue #29](https://github.com/frostney/lwpt/issues/29) ([ADR-0043](./adr/0043-self-hosted-registry-origin.md), [ADR-0051](./adr/0051-registry-dependency-sources.md)) |
| [`unit-reuse.md`](./spikes/unit-reuse.md) | Test-only FPC unit reuse, correctness checks and the measured cost of tracing compiler reads. |

## Conventions

- **Each topic has one home.** If a topic appears in two files, one of them must be a one-liner link to the canonical.
- **Every `docs/` file (except `README.md`) opens with an `## Executive Summary`** of 3-6 bulleted key points.
- **ADRs are immutable** once accepted. Cross-links to other docs may be edited when a target is renamed, but the substance does not change.
- **Spikes are snapshots** — not updated after creation. A new investigation produces a new file.

## Planned documentation

- `docs/decision-log.md` — the optional append-only decision log; not needed yet
  (ADRs cover what we need).

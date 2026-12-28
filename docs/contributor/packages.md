# Packages

The table of LWPT's canonical packages, their consumers (including LWPT,
GocciaScript, and Lakon), the units GocciaScript keeps copies of, and the
bootstrap chicken-and-egg story.

> An earlier version of this file lived at `docs/vendored.md` and treated GocciaScript as an upstream that LWPT vendored from. Per [ADR-0017](../adr/0017-packages-lwpt-canonical.md) that framing was wrong: LWPT and GocciaScript are sister projects under the same owner, with LWPT's `packages/<name>/` already canonical for every shared utility. This file is the renamed + rewritten version under the corrected model.

## Executive Summary

- **Five packages** live in LWPT's monorepo today under `packages/<name>/`: `httpclient`, `cli`, `semver`, `toml`, `testing`. Each is a standalone Object Pascal project — own `lwpt.toml`, own `source/`, own tests, own version (semver 2.0.0). LWPT itself consumes them via the root manifest's `[workspaces] include = ["packages/*"]` glob; `lwpt install` publishes each validated workspace snapshot into `.lwpt/modules/<name>/`.
- **Plus a remainder in `source/`**: `Platform.pas` (still LWPT-internal — extraction candidate for `packages/platform/`) and `Shared.inc` (the FPC mode + switches include — kept as a project-root utility, with each package bundling its own copy under `packages/<name>/source/Shared.inc` for self-containment).
- **LWPT is the canonical source** for every package's content. Per [ADR-0017](../adr/0017-packages-lwpt-canonical.md) there is no upstream to defer to: LWPT and GocciaScript are sister projects co-owned; LWPT's packages came from GocciaScript historically but have evolved past those original copies (byte-safety fixes in HTTPClient; prefix-strip + dead-code removal in CLI; rename + inlined deps in Semver; rename + parser-class refactor in TOML; etc.).
- **GocciaScript consumes LWPT.** Since [frostney/GocciaScript#3671](https://github.com/frostney/GocciaScript/pull/3671) it builds, tests and formats with `lwpt` and takes `semver`, `cli`, `httpclient` and, for its tests, `testing` from `frostney/lwpt` 1.0.0. Its own copies of those packages are deleted. It keeps its TOML parser and a few shared units, which [the comparison below](#units-gocciascript-keeps-its-own-copy-of) lists.
- **Lakon consumes the CLI package as a byte-verbatim dual-compile corpus.**
  Consumer synchronization after CLI changes is tracked in
  [frostney/lakon#6](https://github.com/frostney/lakon/issues/6); re-syncing and
  running Lakon's gate happens in that consumer repository, not by editing a
  second copy in this PR.
- **A change to a package reaches GocciaScript through a release.** GocciaScript names the LWPT release it uses in its `lwpt.toml`, so a fix made here arrives when it moves to a release that has the fix. Never make such a change in GocciaScript too. Only [the units it keeps its own copy of](#units-gocciascript-keeps-its-own-copy-of) can need a second change there.
- **`lwpt install --frozen`** verifies committed state against `lwpt.lock` without any network access and never writes the lockfile. It does not mean "install, but leave the lockfile alone".
- **Bootstrap chicken-and-egg**: LWPT cannot fetch its own deps without HTTPClient existing. Today this is satisfied by `packages/httpclient/source/` being on the bootstrap fpc invocation's `-Fu` path; once `build/lwpt` exists, the full package system works.
- **No patch markers** in source. Per ADR-0017's "No patch markers" Hard Constraint, the codebase has no `{ [gpm patch] }` or `{ [LWPT patch] }` syntax — git history is the canonical record of every change. The historical explanations of *why* the code looks the way it does survive as plain Pascal comments.
- **No drift-check infrastructure.** With packages canonical-at-LWPT (not vendored from elsewhere), there's nothing external to drift against. The units GocciaScript keeps are compared below as a known state, not a defect to actively monitor.

## Consumer help navigation

See [package file selection](../user/consumer-guide.md#choose-the-files-a-package-installs) for `.lwptignore`, consumer filters and `lwpt install --preview`.

The CLI package appends a program-wide `--help` link to every subcommand help
page, including commands without options. The link uses the consumer-supplied
program name. This shared renderer keeps LWPT commands and aliases consistent.

## Host programs other than LWPT

`CLI.Subcommands` carries no host's identity or policy. LWPT sets its own
description, registers `--version` / `-v` / `version` as a top-level flag, and
opts its `run` command in to subcommand aliasing; it keeps the registry's
defaults for usage errors and a bare invocation. What any host can set is
documented once in [Build a command line on the `cli` package](../user/cli-package.md).

## The package set

The Location column lists every file in each package's `source/` directory.
Package-owned `tests/` and `scripts/` directories (for example `packages/httpclient/tests/e2e/`)
and each package's `lwpt.toml` are not listed.

| Package | Location | Origin |
|---------|----------|--------|
| `httpclient` | `packages/httpclient/source/HTTPClient.pas`, `HTTPClient.Types.pas`, `HTTPClient.Cancellation.pas`, `HTTPClient.Limits.pas`, `HTTPClient.Clock.pas`, `HTTPClient.Recorder.pas`, `HTTPClient.NetworkAddress.pas`, `HTTPClient.Addresses.pas`, `HTTPClient.Connection.pas`, `HTTPClient.ResponseReader.pas`, `HTTPClient.Framing.pas`, `HTTPClient.SocketSupport.pas`, `HTTPClient.Hop.pas`, `HTTPClient.Connections.pas`, `HTTPClient.HTTP2Connection.pas`, `HTTPClient.HTTP2Session.pas`, `HTTPClient.HPACK.pas`, `HTTPClient.ContentCodings.pas`, `HTTPClient.CompressedData.pas`, `HTTPClient.Inflate.pas`, `HTTPClient.BrotliDecoder.pas`, `HTTPClient.BrotliData.pas` (generated), `HTTPClient.Test.pas`, `HTTPClient.ContentCodings.Test.pas`, `HTTPClient.Connections.Test.pas`, `HTTPClient.HPACK.Test.pas`, `HTTPClient.HTTP2Session.Test.pas`, `HTTPClient.Requests.Test.pas`, `HTTPClient.URLs.Test.pas`, `HTTPClient.NetworkAddress.Test.pas`, `TransportSecurity.pas`, `TransportSecurity.Options.pas`, `TransportSecurity.Test.pas`, `FileUtils.pas`, `Tests.HTTPScriptedServer.pas`, `Tests.HTTPMockServer.pas`, `Tests.RetrievalRecorder.pas`, `Shared.inc` (bundled copy), `fixtures/` | Co-developed with GocciaScript; one client for both since [ADR-0085](../adr/0085-one-http-client.md), which took cancellation, IPv6, host checks and exchange events from GocciaScript's; TransportSecurity owns the server-accept (memory-BIO OpenSSL on Unix-not-Darwin, native SChannel on Windows), bounded-flow, strict-identity, and safe-reload contracts; FileUtils was bundled from GocciaScript's copy |
| `cli` | `packages/cli/source/CLI.Help.pas`, `CLI.Help.Test.pas`, `CLI.Options.pas`, `CLI.Options.Test.pas`, `CLI.Parser.pas`, `CLI.Parser.Test.pas`, `CLI.Units.pas`, `CLI.Units.Test.pas`, `CLI.Subcommands.pas` (LWPT-original), `CLI.Subcommands.Test.pas`, `CLI.Events.pas` (LWPT-original), `CLI.Events.Test.pas`, `CLI.Prompts.pas` (LWPT-original), `StringBuffer.pas` (bundled copy), `Shared.inc` (bundled copy) | `CLI.*` family co-developed; LWPT canonicalised the namespace (stripped `TGoccia*` prefix from public types, dropped GocciaScript-engine-specific options as dead code, widened `CLI.Parser` to support separated long values, separated valued short options, opt-in attached short values, the `--` end-of-options marker, and stop-at-first-positional parsing). The option kinds with units, scope lists, removed options, usage errors and parse rules, and all of `CLI.Units`, came from GocciaScript ([#629](https://github.com/frostney/lwpt/issues/629)). Events, Subcommands, and Prompts are LWPT-original; Events is the output-neutral sequenced delivery boundary. |
| `semver` | `packages/semver/source/Semver.pas`, `Semver.Test.pas`, `Shared.inc` (bundled copy) | Renamed from GocciaScript's `Goccia.Semver.pas`. The single needed constant (`MAX_SAFE_INTEGER`) was inlined from the deleted `Goccia.Constants.NumericLimits` dependency. |
| `toml` | `packages/toml/source/TOML.pas`, `TOML.Test.pas`, `OrderedStringMap.pas`, `BaseMap.pas`, `Shared.inc` (bundled copy) | TOML refactored in LWPT (parser-class shape; renamed from `Goccia.TOML.pas`; structural depth and node limits for untrusted documents). `OrderedStringMap` + `BaseMap` co-developed. |
| `testing` | `packages/testing/source/TestingPascalLibrary.pas`, `TestingPascalLibrary.FileSystem.pas`, `TestingPascalLibrary.Protocol.pas`, `TestingPascalLibrary.Test.pas` (canary), `TestingPascalLibrary.FileSystem.Test.pas`, `TestingPascalLibrary.Runner.Test.pas`, `Shared.inc` (bundled copy) | Co-developed assertion + suite + runner framework. Was previously an embedded blob inside the LWPT binary served via the (now-retired) `lwpt export testing` subcommand; became a regular workspace package per [ADR-0015](../adr/0015-drop-export-testing-becomes-workspace-package.md). LWPT adds Darwin test-thread names and an opt-in, consumed active-case marker for native diagnostics. |
| `source/Platform.pas` | `source/Platform.pas` (LWPT-internal; extraction candidate) | Renamed from GocciaScript's `Goccia.Platform.pas`. `{$I Goccia.inc}` swapped for `{$I Shared.inc}`. **Value vocabulary** (`darwin` / `linux` / `windows` etc.) is mirrored verbatim with GocciaScript's `Goccia.build.os` global per the [ADR-0012](../adr/0012-manifest-placeholder-interpolation.md) platform-placeholder design; the access path diverges (TOML `{platform.os}` ↔ JS `Goccia.build.os`). |
| `source/Shared.inc` | `source/Shared.inc` | Co-developed; each `packages/<name>/source/` also bundles its own copy for self-containment per [ADR-0014](../adr/0014-packages-extraction.md)'s bundled-shared-utils decision. Overflow, range, stack, object and assertion checks are on unless `PRODUCTION` is defined. |

## HTTP and TLS clients

`HTTPClient.NetworkAddress` parses IPv4 and IPv6 literals for both the destination
policy and [TLS peer verification](../adr/0073-tls-peer-identity.md#ip-address-verification).
It uses no sockets, and neither do `HTTPClient.Types` and
`TransportSecurity.Options`, so a unit that only describes a request links no
socket code. `HTTPClientBuilds.Test` holds them to that. `HTTPClient.Addresses`
uses none either: it knows the hosts whose addresses need no lookup. With it, a
build with `HTTPCLIENT_NO_SOCKETS` refuses a host as every other build does when
refusing it needs no lookup.

`HTTPClient.SocketSupport` has the waits both clients share. They use `poll` on
Unix, so a socket numbered 1024 or higher keeps its original deadline, and end
at the deadline or once the request is cancelled.
[ADR-0085](../adr/0085-one-http-client.md) records why.

`HTTPClient.Connections` keeps connections open between requests. It performs a
hop (`HTTPClient.Hop`) that a request hands it and is the only unit to use
HTTP/2: `HTTPClient.HTTP2Connection` shares a connection between threads,
`HTTPClient.HTTP2Session` reads and writes its frames without a socket, and
`HTTPClient.HPACK` compresses the headers.

On Linux and macOS the client sets `MSG_NOSIGNAL` on individual HTTP and
TLS sends. That includes handshake, application and shutdown records. A TLS write
to a reset connection reports `ETransportSecurityError`. The caller keeps
ownership of the socket and its process-wide `SIGPIPE` policy.

`HTTPClient.BrotliData` holds the dictionary and word transforms of
[RFC 7932](https://www.rfc-editor.org/rfc/rfc7932), generated from
[google/brotli](https://github.com/google/brotli) and used under its MIT
license, which the unit repeats. The format fixes both, so the unit only
changes with
[`generate-brotli-data.pas`](../../packages/httpclient/scripts/generate-brotli-data.pas),
whose header has the commands.

## node-semver compatibility

`Semver` reads versions and ranges by node-semver 7.8.6's grammar, and
`IsSubset`, `Increment`, `Coerce` and `SimplifyRange` give node-semver's
results. These differences stay, all on unusual input:

- In loose mode a range with a version part of about 21 digits or more is
  refused, where JavaScript writes the number as `1e+21` and node-semver reads
  another range from that.
- A version that passes 256 characters or the safe integer range only once it is
  normalised or raised keeps working, where node-semver raises a `TypeError`
  from some functions with some options.
- `Increment` takes an identifier such as `1e5`, `0x1f`, `-1` or `Infinity` as
  text, where JavaScript sees a number.
- Lengths count UTF-8 bytes, for the 256-character limit of a version and in
  `SimplifyRange`.
- `Coerce` can read less from a prerelease identifier of over 250 characters,
  and from the right it takes a version that ends before an emoji.
- `IsSubset` says that `1.0.0 2.0.0 || 1.1.0 2.1.0`, which no version matches, is
  a subset of `1.0.0 2.0.0 || 3.x`. node-semver says no: both ranges have the
  alternative `1.0.0 2.0.0`, and its cache then treats that one as if a version
  could match it.

## Units GocciaScript keeps its own copy of

[GocciaScript's ADR 0355](https://github.com/frostney/GocciaScript/blob/main/docs/adr/0355-gocciascript-is-an-lwpt-package.md)
records why its TOML parser stays: it builds the engine's own data tree. It also
records why the shared units carry the prefix `Goccia.`: LWPT's packages bundle
units of the same names. [ADR-0017](../adr/0017-packages-lwpt-canonical.md) had
expected LWPT's units to replace all of these. Neither side has to follow the
other, except in the platform names. Compared with GocciaScript `main` at
[`09c4f5ae`](https://github.com/frostney/GocciaScript/tree/09c4f5ae) (2026-12-28):

| GocciaScript path | LWPT path | How they differ |
|------|---------------------|-------|
| `source/shared/Goccia.FileUtils.pas` | `packages/httpclient/source/FileUtils.pas` | GocciaScript's has far more: host paths, symbolic links, reads and writes of whole files, and `ReplaceHostFile`, an atomic replace. LWPT's finds files by extension, handles UTF-8 paths and reads UTF-8 text. |
| `source/shared/Goccia.StringBuffer.pas` | `packages/cli/source/StringBuffer.pas` | GocciaScript's stores `UnicodeString` and also has `ReplaceChar` and `AppendLine`. LWPT's stores the build's `string`, which is `UnicodeString` under `CLI_UNICODE_STRINGS`. |
| `source/shared/Goccia.OrderedStringMap.pas` | `packages/toml/source/OrderedStringMap.pas` | GocciaScript's reports the storage it is about to take, compares keys as UTF-16 and hashes them with a seed each process chooses. LWPT's compares native strings and has a fixed hash. |
| `source/shared/Goccia.BaseMap.pas` | `packages/toml/source/BaseMap.pas` | Only the unit's name, its include and the `{$IFDEF FPC}` around `inline`. |
| `source/units/Goccia.Platform.pas` | `source/Platform.pas` | The same names for systems and processors, which `Goccia.build.os` and `Goccia.build.arch` share with `{platform.os}` and `{platform.arch}`. A new platform goes into both. |
| `source/units/Goccia.TOML.pas` | `packages/toml/source/TOML.pas` | GocciaScript's builds the engine's data tree. LWPT's returns its own nodes. GocciaScript's limits how deep arrays and inline tables nest. LWPT's also limits the parts of dotted keys and table headers, and can limit the number of nodes. |
| `source/shared/Goccia.inc` | `source/Shared.inc` and each package's copy | GocciaScript's selects `delphiunicode` and defines `GOCCIA_CPU_*` symbols. LWPT's selects `delphi` (the `cli` package's selects `delphiunicode` under `CLI_UNICODE_STRINGS`, the `httpclient` package's under `HTTPCLIENT_UNICODE_STRINGS`). |

## Bootstrap chicken-and-egg

LWPT cannot fetch its own deps without HTTPClient existing. The resolution: HTTPClient lives in `packages/httpclient/source/` as part of LWPT's own monorepo, and the bootstrap (`bootstrap.sh` / `bootstrap.bat` / `scripts/bootstrap.pas`) compiles `source/lwpt.pas` directly with `-Fu packages/httpclient/source` alongside every other package's source dir. No separate "slim embedded" copy is needed; the full HTTPClient package is the bootstrap's HTTPClient.

```sh
# Cold bootstrap on a fresh clone (no network needed):
./bootstrap.sh
# → fpc -Mdelphi -Sh ... -Fusource -Fipackages/httpclient/source -Fi... source/lwpt.pas
# → build/lwpt exists; lwpt install + everything else works
```

Once `packages/httpclient/` graduates to its own standalone repo (Phase 2), the chicken-and-egg returns and LWPT will need to keep a bootstrap copy in its repo — either by continuing to maintain `packages/httpclient/` alongside the standalone (slightly wasteful), or by snapshotting the standalone at a fixed commit under `bootstrap/` (more disciplined). The mechanism is a Phase-2 decision that gets its own follow-on ADR at graduation time; today's `packages/httpclient/` setup is correct for the monorepo era.

## Graduation roadmap

Per [ADR-0017](../adr/0017-packages-lwpt-canonical.md), graduation is a **relocation event**: a package leaves LWPT's monorepo for its own standalone repo. The package's content + identity stays the same before and after; only its filesystem location + the consumer's manifest entry change.

### Phase 1: In-monorepo `packages/<name>/` — DONE

The five current packages (`httpclient`, `cli`, `semver`, `toml`, `testing`) have all reached Phase 1. LWPT's root `lwpt.toml` auto-discovers them via `[workspaces] include = ["packages/*"]`. `Platform.pas` and `Shared.inc` are the remaining `source/`-resident extraction candidates; they'd move into `packages/platform/` + a bundled-only `Shared.inc` policy when warranted.

### Phase 2 onwards: Standalone repo

A package leaves LWPT's monorepo for its own standalone repo when warranted by signals like:

- An external (non-`frostney/*`) contributor base develops.
- The package's release cadence diverges meaningfully from LWPT's (e.g. weekly bug fixes while LWPT is monthly).
- The package's CI / docs / tests warrant a dedicated GitHub Actions workflow rather than sharing LWPT's.
- A third-party consumer beyond `frostney/*` materialises.

Any one signal is enough to *consider* graduation; none alone *forces* it. Each graduation gets its own ADR documenting the trigger + the transition plan. After graduation, the LWPT root manifest flips the `[workspaces]` entry for that package to a `[dependencies]` git-host entry (e.g. `httpclient = "frostney/lwpt-httpclient@^1.0.0"`), and LWPT keeps a bootstrap copy if the package is bootstrap-critical (HTTPClient is the only known case today).

## When you modify a package

1. Edit the file at its LWPT-canonical path under `packages/<name>/source/` (or `source/` for `Platform.pas` / `Shared.inc`).
2. **Do not add patch markers.** No `{ [gpm patch] }` / `{ [LWPT patch] }` syntax. The commit message + the inline Pascal comment (explaining *why* the code looks the way it does, when non-obvious) is the record.
3. **Bump the package's version** in `packages/<name>/lwpt.toml`'s `[package].version` per semver 2.0.0 if the change is consumer-visible.
4. **Update tests in the same commit** if a public-surface change. The package's `*.Test.pas` files are the package's own contract; the root pre-merge gate (`lwpt format --check` + `lwpt build` + `lwpt test`) catches regressions.
5. **Update [the comparison with GocciaScript's copies](#units-gocciascript-keeps-its-own-copy-of)** if you change one of the units it lists, after checking the current GocciaScript source. Remove a row when GocciaScript deletes its copy.

## When a package graduates (in-monorepo → standalone repo)

1. Create the new repo with `packages/<name>/`'s structure as the root (the package's `lwpt.toml` becomes the new repo's root manifest; the `source/` tree moves up).
2. Move the canonical source there (verbatim — the package's identity is unchanged).
3. Update LWPT's root `lwpt.toml`: drop the package from the auto-discovery glob (or add it to the `[workspaces].exclude` list); add a `[dependencies]` entry pointing at the standalone repo (`<package> = "frostney/lwpt-<name>@^X.Y.Z"`).
4. Remove the `packages/<name>/` directory from LWPT's repo, EXCEPT for bootstrap-critical packages where LWPT keeps a copy per the Phase-2 ADR's decision.
5. Write the graduation ADR documenting the trigger + the version pin chosen + the bootstrap-copy decision (if applicable).
6. Mark the row in "the package set" table above as "Graduated to `<repo-url>`".

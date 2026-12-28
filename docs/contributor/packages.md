# Packages

The table of LWPT's canonical packages, their consumers (including LWPT,
GocciaScript, and Lakon), the divergence policy for the GocciaScript-adoption
transition window, and the bootstrap chicken-and-egg story.

> An earlier version of this file lived at `docs/vendored.md` and treated GocciaScript as an upstream that LWPT vendored from. Per [ADR-0017](../adr/0017-packages-lwpt-canonical.md) that framing was wrong: LWPT and GocciaScript are sister projects under the same owner, with LWPT's `packages/<name>/` already canonical for every shared utility. This file is the renamed + rewritten version under the corrected model.

## Executive Summary

- **Five packages** live in LWPT's monorepo today under `packages/<name>/`: `httpclient`, `cli`, `semver`, `toml`, `testing`. Each is a standalone Object Pascal project — own `lwpt.toml`, own `source/`, own tests, own version (semver 2.0.0). LWPT itself consumes them via the root manifest's `[workspaces] include = ["packages/*"]` glob; `lwpt install` publishes each validated workspace snapshot into `.lwpt/modules/<name>/`.
- **Plus a remainder in `source/`**: `Platform.pas` (still LWPT-internal — extraction candidate for `packages/platform/`) and `Shared.inc` (the FPC mode + switches include — kept as a project-root utility, with each package bundling its own copy under `packages/<name>/source/Shared.inc` for self-containment).
- **LWPT is the canonical source** for every package's content. Per [ADR-0017](../adr/0017-packages-lwpt-canonical.md) there is no upstream to defer to: LWPT and GocciaScript are sister projects co-owned; LWPT's packages came from GocciaScript historically but have evolved past those original copies (byte-safety fixes in HTTPClient; prefix-strip + dead-code removal in CLI; rename + inlined deps in Semver; rename + parser-class refactor in TOML; etc.).
- **GocciaScript is the first named consumer**, committed to Path A adoption (full toolchain migration to `lwpt build / install / test / format`). The migration is GocciaScript-side multi-wave work; ADR-0017 commits to the direction, not the timeline.
- **Lakon consumes the CLI package as a byte-verbatim dual-compile corpus.**
  Consumer synchronization after CLI changes is tracked in
  [frostney/lakon#6](https://github.com/frostney/lakon/issues/6); re-syncing and
  running Lakon's gate happens in that consumer repository, not by editing a
  second copy in this PR.
- **Divergence policy during the transition**: GocciaScript's older copies of the LWPT-canonical units are **frozen** pending adoption. All future improvements land in LWPT-canonical only. Backports happen only on demand for P0 bugs, with the LWPT-canonical version always landing first. Observed state: as verified against GocciaScript `main` at `f4eae9a` (2026-09-27), several of GocciaScript's copies have nevertheless changed since the freeze, so some rows below record GocciaScript-ahead divergence. [#303](https://github.com/frostney/lwpt/issues/303) ported GocciaScript's per-hop host allowlist and private-address deny into `packages/httpclient`.
- **`--frozen` is unrelated to this policy.** `lwpt install --frozen` verifies committed state against `lwpt.lock` without any network access and never writes the lockfile. It does not mean "install, but leave the lockfile alone".
- **Bootstrap chicken-and-egg**: LWPT cannot fetch its own deps without HTTPClient existing. Today this is satisfied by `packages/httpclient/source/` being on the bootstrap fpc invocation's `-Fu` path; once `build/lwpt` exists, the full package system works.
- **No patch markers** in source. Per ADR-0017's "No patch markers" Hard Constraint, the codebase has no `{ [gpm patch] }` or `{ [LWPT patch] }` syntax — git history is the canonical record of every change. The historical explanations of *why* the code looks the way it does survive as plain Pascal comments.
- **No drift-check infrastructure.** With packages canonical-at-LWPT (not vendored from elsewhere), there's nothing external to drift against. The transition-window divergence with GocciaScript is documented here as a known state, not a defect to actively monitor.

## Consumer help navigation

See [package file selection](../user/consumer-guide.md#choose-the-files-a-package-installs) for `.lwptignore`, consumer filters and `lwpt install --preview`.

The CLI package appends a program-wide `--help` link to every subcommand help
page, including commands without options. The link uses the consumer-supplied
program name. This shared renderer keeps LWPT commands and aliases consistent;
GocciaScript’s older CLI copy does not include this addition.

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

| Package | Location | Origin | LWPT-canonical state vs GocciaScript's older copy |
|---------|----------|--------|---------------------------------------------------|
| `httpclient` | `packages/httpclient/source/HTTPClient.pas`, `HTTPClient.Types.pas`, `HTTPClient.Cancellation.pas`, `HTTPClient.Limits.pas`, `HTTPClient.Clock.pas`, `HTTPClient.Recorder.pas`, `HTTPClient.NetworkAddress.pas`, `HTTPClient.Addresses.pas`, `HTTPClient.Connection.pas`, `HTTPClient.ResponseReader.pas`, `HTTPClient.Framing.pas`, `HTTPClient.SocketSupport.pas`, `HTTPClient.Hop.pas`, `HTTPClient.Connections.pas`, `HTTPClient.HTTP2Connection.pas`, `HTTPClient.HTTP2Session.pas`, `HTTPClient.HPACK.pas`, `HTTPClient.ContentCodings.pas`, `HTTPClient.CompressedData.pas`, `HTTPClient.Inflate.pas`, `HTTPClient.BrotliDecoder.pas`, `HTTPClient.BrotliData.pas` (generated), `HTTPClient.Test.pas`, `HTTPClient.ContentCodings.Test.pas`, `HTTPClient.Connections.Test.pas`, `HTTPClient.HPACK.Test.pas`, `HTTPClient.HTTP2Session.Test.pas`, `HTTPClient.Requests.Test.pas`, `HTTPClient.URLs.Test.pas`, `HTTPClient.NetworkAddress.Test.pas`, `TransportSecurity.pas`, `TransportSecurity.Options.pas`, `TransportSecurity.Test.pas`, `FileUtils.pas`, `Tests.HTTPScriptedServer.pas`, `Tests.HTTPMockServer.pas`, `Tests.RetrievalRecorder.pas`, `Shared.inc` (bundled copy), `fixtures/` | Co-developed with GocciaScript; one client for both since [ADR-0085](../adr/0085-one-http-client.md), which took cancellation, IPv6, host checks and exchange events from GocciaScript's; TransportSecurity owns the server-accept (memory-BIO OpenSSL on Unix-not-Darwin, native SChannel on Windows), bounded-flow, strict-identity, and safe-reload contracts; FileUtils was bundled from GocciaScript's copy | `HTTPClient.pas` diverged (LWPT ahead — see below); `TransportSecurity.pas` diverged in both directions (see below); `Tests.HTTPMockServer.pas` and `HTTPClient.Test.pas` diverged (LWPT ahead — native Windows, complete request-capture, and POST redirect regression coverage); `FileUtils.pas` diverged (GocciaScript ahead — see below) |
| `cli` | `packages/cli/source/CLI.Help.pas`, `CLI.Help.Test.pas`, `CLI.Options.pas`, `CLI.Options.Test.pas`, `CLI.Parser.pas`, `CLI.Parser.Test.pas`, `CLI.Units.pas`, `CLI.Units.Test.pas`, `CLI.Subcommands.pas` (LWPT-original), `CLI.Subcommands.Test.pas`, `CLI.Events.pas` (LWPT-original), `CLI.Events.Test.pas`, `CLI.Prompts.pas` (LWPT-original), `StringBuffer.pas` (bundled copy), `Shared.inc` (bundled copy) | `CLI.*` family co-developed; LWPT canonicalised the namespace (stripped `TGoccia*` prefix from public types, dropped GocciaScript-engine-specific options as dead code, widened `CLI.Parser` to support separated long values, separated valued short options, opt-in attached short values, the `--` end-of-options marker, and stop-at-first-positional parsing). The option kinds with units, scope lists, removed options, usage errors and parse rules, and all of `CLI.Units`, came from GocciaScript ([#629](https://github.com/frostney/lwpt/issues/629)). Events, Subcommands, and Prompts are LWPT-original; Events is the output-neutral sequenced delivery boundary. | `CLI.Options.pas` + `CLI.Parser.pas` diverged in both directions (see below); `CLI.Help.pas` diverged in both directions (see below); `CLI.Units.pas` has the same functions; Events + Subcommands + Prompts absent in GocciaScript |
| `semver` | `packages/semver/source/Semver.pas`, `Semver.Test.pas`, `Shared.inc` (bundled copy) | Renamed from GocciaScript's `Goccia.Semver.pas`. The single needed constant (`MAX_SAFE_INTEGER`) was inlined from the deleted `Goccia.Constants.NumericLimits` dependency. | Diverged (LWPT ahead — rename + prefix-strip + inlined constant + range reading + node-semver function results, see below) |
| `toml` | `packages/toml/source/TOML.pas`, `TOML.Test.pas`, `OrderedStringMap.pas`, `BaseMap.pas`, `Shared.inc` (bundled copy) | TOML refactored in LWPT (parser-class shape; renamed from `Goccia.TOML.pas`; structural depth and node limits for untrusted documents). `OrderedStringMap` + `BaseMap` co-developed. | `TOML.pas` diverged (LWPT ahead — rename + parser refactor); `OrderedStringMap.pas` + `BaseMap.pas` diverged (GocciaScript ahead — see below) |
| `testing` | `packages/testing/source/TestingPascalLibrary.pas`, `TestingPascalLibrary.FileSystem.pas`, `TestingPascalLibrary.Protocol.pas`, `TestingPascalLibrary.Test.pas` (canary), `TestingPascalLibrary.FileSystem.Test.pas`, `TestingPascalLibrary.Runner.Test.pas`, `Shared.inc` (bundled copy) | Co-developed assertion + suite + runner framework. Was previously an embedded blob inside the LWPT binary served via the (now-retired) `lwpt export testing` subcommand; became a regular workspace package per [ADR-0015](../adr/0015-drop-export-testing-becomes-workspace-package.md). LWPT adds Darwin test-thread names and an opt-in, consumed active-case marker for native diagnostics. | Diverged (native diagnostic hooks and [fixture cleanup](./testing.md#fixture-cleanup) in LWPT) |
| `source/Platform.pas` | `source/Platform.pas` (LWPT-internal; extraction candidate) | Renamed from GocciaScript's `Goccia.Platform.pas`. `{$I Goccia.inc}` swapped for `{$I Shared.inc}`. **Value vocabulary** (`darwin` / `linux` / `windows` etc.) is mirrored verbatim with GocciaScript's `Goccia.build.os` global per the [ADR-0012](../adr/0012-manifest-placeholder-interpolation.md) platform-placeholder design; the access path diverges (TOML `{platform.os}` ↔ JS `Goccia.build.os`). | Diverged (LWPT ahead — rename + include swap); GocciaScript still has `source/units/Goccia.Platform.pas` |
| `source/Shared.inc` | `source/Shared.inc` | Co-developed; each `packages/<name>/source/` also bundles its own copy for self-containment per [ADR-0014](../adr/0014-packages-extraction.md)'s bundled-shared-utils decision. | Diverged (GocciaScript's copy selects `delphiunicode` and normalizes CPU symbols; LWPT's selects `delphi` with build-mode checks) |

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

On Unix the client sets `MSG_NOSIGNAL` on individual HTTP and TLS sends. That includes handshake, application and shutdown records. A TLS write
to a reset connection reports `ETransportSecurityError`. The caller keeps
ownership of the socket and its process-wide `SIGPIPE` policy.

`HTTPClient.BrotliData` holds the dictionary and word transforms of
[RFC 7932](https://www.rfc-editor.org/rfc/rfc7932), generated from
[google/brotli](https://github.com/google/brotli) and used under its MIT
license, which the unit repeats. The format fixes both, so the unit only
changes with
[`generate-brotli-data.pas`](../../packages/httpclient/scripts/generate-brotli-data.pas),
whose header has the commands.

## Divergence between the LWPT and GocciaScript copies

Per the freeze policy (ADR-0017): **all the below are LWPT-canonical; GocciaScript will pick them up via Path A adoption**. New improvements only land in LWPT. The status column records the observed state, including GocciaScript copies that changed after the freeze.

| GocciaScript path | LWPT-canonical path | Status | Notes |
|------|---------------------|--------|-------|
| `source/shared/HTTPClient.pas`, `HTTPTypes.pas`, `HTTPConnection.pas`, `NetworkAddress.pas`, `NetworkCancellation.pas` | `packages/httpclient/source/HTTPClient.pas`, `HTTPClient.Types.pas`, `HTTPClient.Connection.pas`, `HTTPClient.Addresses.pas`, `HTTPClient.NetworkAddress.pas`, `HTTPClient.Cancellation.pas` | **Diverged** (LWPT ahead) | The package covers GocciaScript's requests ([ADR-0085](../adr/0085-one-http-client.md)). It tells errors apart by class, classifies addresses against the IANA special-purpose registries, and replaces GocciaScript's connect threads with nonblocking sockets. GocciaScript keeps its URL parser and names it in `THTTPRequestOptions.URLParser`. Without a `User-Agent` of the program's, the package sends `lwpt-httpclient` and GocciaScript's client `GocciaScript/1.0`, so GocciaScript sets that header itself when it moves. |
| `source/shared/HTTPConnections.pas`, `HTTP2Connection.pas`, `HTTP2Session.pas`, `HPACK.pas` | `packages/httpclient/source/HTTPClient.Connections.pas`, `HTTPClient.HTTP2Connection.pas`, `HTTPClient.HTTP2Session.pas`, `HTTPClient.HPACK.pas` | **Diverged** | GocciaScript also keeps connections between the hops of one request without a pool. The package's pool opens the connections itself, and a request reaches it through `THTTPRequestOptions.Connections`. |
| `source/shared/ContentCoding.pas`, `CompressedData.pas`, `Inflate.pas`, `BrotliDecoder.pas` | `packages/httpclient/source/HTTPClient.ContentCodings.pas`, `HTTPClient.CompressedData.pas`, `HTTPClient.Inflate.pas`, `HTTPClient.BrotliDecoder.pas` | Diverged (cosmetic) | Units renamed; the package reaches them through `THTTPContentDecoder`. |
| `source/shared/TransportSecurity.pas` | `packages/httpclient/source/TransportSecurity.pas` | **Diverged** (both directions) | LWPT offers a temporary client deadline and per-read bounded client reads (`TransportSecurityReadBounded`, including zero-timeout polls over buffered plaintext and ciphertext) that restore blocking I/O and retry interrupted Unix calls. Both can cancel a client's waits; GocciaScript's deadlines count nanoseconds. LWPT omits SNI for IP addresses and verifies the IP entry. GocciaScript at [`c9dbd1e`](https://github.com/frostney/GocciaScript/blob/c9dbd1eb225f78b74cd4d5f8e50860beaa882af4/source/shared/TransportSecurity.pas) passes the host to OpenSSL for both SNI and name verification. On Unix other than macOS, LWPT sets the send flag in the OpenSSL write callback. GocciaScript guards each OpenSSL call that can write. Server accept, independently bounded encrypted-input/output flow, input counters, watermark admission, strict identity validation, and atomic snapshot reload live only in the LWPT-canonical package pending GocciaScript Path A adoption; the Duetto companion update is tracked separately. |
| `source/shared/FileUtils.pas` | `packages/httpclient/source/FileUtils.pas` | **Diverged** (GocciaScript ahead) | GocciaScript added host-path helpers (`IsAbsoluteHostPath`, `HostPathIsSymlink`, `CanonicalHostPath`), `FindAllFilesExcludingDirectories`, `WriteUTF8FileText`, `ReadFileBytes`, and `ReplaceHostFile`, an atomic replace whose exclusively created temporary refuses a planted symlink. Symlinks are detected with `lstat` (`HostPathIsSymlink`); `source/shared/FileUtils.pas` at `f4eae9a` contains no `O_NOFOLLOW`. LWPT's copy keeps the earlier `FindAllFiles`, UTF-8 path, and `ReadUTF8FileText` helpers. |
| `source/shared/StringBuffer.pas` | `packages/cli/source/StringBuffer.pas` | **Diverged** | GocciaScript's buffer stores `UnicodeString`/`WideChar` and guards `inline` with `{$IFDEF FPC}`; LWPT's bundled copy (per ADR-0014) stores the build's `string`, which is `UnicodeString` under `CLI_UNICODE_STRINGS`. It lacks GocciaScript's `ReplaceChar` and `AppendLine`. |
| `source/shared/CLI.Options.pas` | `packages/cli/source/CLI.Options.pas` | **Diverged** (both directions) | LWPT: `TGoccia*` prefix stripped from every public type; GocciaScript-engine-specific option groups (`TGocciaEngineOptions` / `TGocciaCoverageOptions` / `TGocciaProfilerOptions` and their enums) removed as dead code; options can opt in to attached short values; `HelpLabel` and `FormatHelpLabel` give the label every help surface lists an option or flag with, its short name before its long form; `ApplyExplicit` tells `--x=` from `--x` (a value given to a flag stays accepted), `ConsumesSeparateValue` is True unless an option declines a separated value, and `TOptionalStringOption` has `HasValue`; `TOptionList` keeps its options in a plain array, so the unit uses no `Generics.*` unit and `TOptionBaseList` is gone ([#419](https://github.com/frostney/lwpt/issues/419)). From GocciaScript since 0.15.0: `TCLIUsageError` and `EOptionValueError` under `TParseError`, `EXIT_CODE_USAGE`, `CheckValue`, `Hidden`, `CommandLineOnly`, `Maximum` and `Parse` on `TInt64Option`, `TByteSizeOption`, `TDurationOption`, `TCountOption`, `TScopeListOption` and `TRemovedOption`. GocciaScript, as checked at `df23468` (2026-12-25): traits that only its config files use (`ConfigHint`, `RequiresTrust`, `WritesHostFile`, `AcceptsOutputModes`, `ConfigIgnored`, `AcceptsObject`), which LWPT's `Extension` leaves to the program; an `ApplyExplicit` that makes a value given to a flag a usage error, LWPT's `prFlagsTakeNoValue`; a `ConsumesSeparateValue` that is False by default; and a `CheckValue` that only its 64-bit integer kinds override, where LWPT's also refuses a wrong integer, enum value or scope and a removed option. LWPT's scope list also takes a scope from an attached short value. |
| `source/shared/CLI.Parser.pas` | `packages/cli/source/CLI.Parser.pas` | **Diverged** (both directions) | LWPT: space-separated long-option parsing widened from repeatable-only to every valued option; short options support separated values (including values beginning with `-`) plus opt-in attached values and multi-character names; unmatched multi-character single-dash tokens remain positional; `TGoccia` prefix stripped; the `--` end-of-options marker and `ArgumentsAfterMarker` on parsed positionals; stop-at-first-positional parsing for commands that pass the rest of the line through; opt-in strict single-dash parsing that rejects every unknown single-dash argument except a negative number; `LeadingFlagGiven`, `FlagGiven` and `EndOfOptionsIndex`; an `AStartArg` position on `ParseCommandLine` and `GetCommandLineArguments`. Both copies have `ParseArguments` over an argument array and `GetCommandLineArguments`. GocciaScript, as checked at `df23468` (2026-12-25): refuses a value given to a flag, refuses a separated value that is itself an option, and accepts `-j2` and `-j=2` for every single-character valued short option. LWPT has these as `TParseRules` and `AllowAttachedShortValue`, off by default; for `-j=2` LWPT's `ApplyExplicit` gets `AHasEquals` True, GocciaScript's False. GocciaScript also reads Windows arguments through `CommandLineToArgvW` and decodes Unix arguments by the locale, and has no end-of-options marker. |
| `source/app/Goccia.CLI.Help.pas` | `packages/cli/source/CLI.Help.pas` | **Diverged** (both directions) | LWPT: unit renamed from `Goccia.CLI.Help`; `{$I Goccia.inc}` swapped for `{$I Shared.inc}`; options are listed by `HelpLabel`, so an option with a short name shows it (`-o, --output=<value>`). GocciaScript, as checked at `9ae43da` (2026-11-09): the unit lives in `source/app/`, and lists options by `FormatForHelp`. Both leave out options marked `Hidden`. |
| `source/units/Goccia.Semver.pas` | `packages/semver/source/Semver.pas` | **Diverged** (LWPT ahead) | Unit renamed; type prefix stripped (`TGocciaSemver*` → `TSemver*`, `EGocciaSemver*` → `ESemver*`); `MAX_SAFE_INTEGER` inlined from the deleted `Goccia.Constants.NumericLimits` dependency. LWPT, but not GocciaScript as checked at `196df6bc` (2026-12-25): caret and tilde ranges keep the prerelease of their version, `LessThanRange` compares towards lower versions, `MinVersion` keeps the highest lower bound, numeric prerelease identifiers beyond the safe integer range are valid, loose prerelease identifiers may have leading zeros, versions and ranges are read by node-semver 7.8.6's grammar (a space after an operator, malformed text, loose mode, `>*`, `IncludePrerelease` bounds, hyphen range sides with a wildcard), and `IsSubset`, `Increment`, `Coerce` and `SimplifyRange` give node-semver's results. Some differences stay, all on unusual input. In loose mode a range with a version part of about 21 digits or more is refused, where JavaScript writes the number as `1e+21` and node-semver reads another range from that. A version that passes 256 characters or the safe integer range only once it is normalised or raised keeps working, where node-semver raises a `TypeError` from some functions with some options. `Increment` takes an identifier such as `1e5`, `0x1f`, `-1` or `Infinity` as text, where JavaScript sees a number. Lengths count UTF-8 bytes, for the 256-character limit of a version and in `SimplifyRange`. `Coerce` can read less from a prerelease identifier of over 250 characters, and from the right it takes a version that ends before an emoji. A range alternative without versions is a subset of every range, also when node-semver's cache holds the same alternative twice. |
| `source/shared/CLI.Units.pas` | `packages/cli/source/CLI.Units.pas` | In sync | The same functions and messages; LWPT's header comment does not name GocciaScript's option classes. |
| `source/units/Goccia.Platform.pas` | `source/Platform.pas` | **Diverged** (LWPT ahead) | Unit renamed; `{$I Goccia.inc}` swapped for `{$I Shared.inc}`. Value vocabulary unchanged (mirrors `Goccia.build.os` etc.) |
| `source/units/Goccia.TOML.pas` | `packages/toml/source/TOML.pas` | **Diverged** (LWPT ahead) | Unit renamed; parser refactored to the class-based AST shape |
| `source/shared/OrderedStringMap.pas` | `packages/toml/source/OrderedStringMap.pas` | **Diverged** (GocciaScript ahead) | GocciaScript added storage-growth reporting (`RequireStorageBytes`) and UTF-16 string equality; LWPT's copy uses native string equality. |
| `source/shared/BaseMap.pas` | `packages/toml/source/BaseMap.pas` | Diverged (cosmetic) | GocciaScript guards `inline` directives with `{$IFDEF FPC}`. |
| `source/shared/TestingPascalLibrary.pas` | `packages/testing/source/TestingPascalLibrary.pas` | **Diverged** (LWPT ahead) | Darwin test-thread names and the opt-in active-case marker improve native diagnostics; the marker path is consumed before test bodies so nested programs cannot overwrite the outer case. Since testing 0.5.0, LWPT runs `AfterEach` once after a successful setup even if the test fails, and never retries a failed `AfterAll`. Testing 0.6.0 has GocciaScript's helpers for [temporary files and code pages](./testing.md#temporary-files-and-code-pages), failure details and silent runners. When `AfterEach` fails after a failed test, LWPT adds its message to the test's; GocciaScript's copy leaves it out. |
| `source/shared/Shared.inc` | `source/Shared.inc` (+ each `packages/<name>/source/Shared.inc`) | **Diverged** | GocciaScript's include selects `delphiunicode` and defines normalized `GOCCIA_CPU_*` symbols; LWPT's selects `delphi` (the `cli` package's selects `delphiunicode` under `CLI_UNICODE_STRINGS`, the `httpclient` package's under `HTTPCLIENT_UNICODE_STRINGS`) and toggles runtime checks by `PRODUCTION`. |

**GocciaScript-only utilities not in LWPT** (will need GocciaScript-side packaging when GocciaScript adopts Path A): `BCP47.pas`, `BOM.pas`, `BigInteger.pas`, `EmbeddedResourceReader.pas`, `HashMap.pas`, `ICU.pas`, `IntlICU.pas`, `IntlLocaleResolver.pas`, `IntlTypes.pas`, `JSONParser.pas`, `MemoryDetection.pas`, `OrderedMap.pas`, `TextSemantics.pas`, `TimeZoneInformationFile.pas`, `TimingUtils.pas`, `UnicodeICU.pas`. These extract into GocciaScript's own `packages/<name>/` tree as part of Path A — LWPT is consumer-agnostic and doesn't dictate their layout.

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
5. **Update the divergence table above** if the change widens or narrows the LWPT-canonical-vs-GocciaScript-copy delta, after checking the current GocciaScript source. (When GocciaScript adopts Path A and deletes its local copy, the table row gets removed.)

## When a package graduates (in-monorepo → standalone repo)

1. Create the new repo with `packages/<name>/`'s structure as the root (the package's `lwpt.toml` becomes the new repo's root manifest; the `source/` tree moves up).
2. Move the canonical source there (verbatim — the package's identity is unchanged).
3. Update LWPT's root `lwpt.toml`: drop the package from the auto-discovery glob (or add it to the `[workspaces].exclude` list); add a `[dependencies]` entry pointing at the standalone repo (`<package> = "frostney/lwpt-<name>@^X.Y.Z"`).
4. Remove the `packages/<name>/` directory from LWPT's repo, EXCEPT for bootstrap-critical packages where LWPT keeps a copy per the Phase-2 ADR's decision.
5. Write the graduation ADR documenting the trigger + the version pin chosen + the bootstrap-copy decision (if applicable).
6. Mark the row in "the package set" table above as "Graduated to `<repo-url>`".

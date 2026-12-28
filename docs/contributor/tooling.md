# Tooling

Pinned tool versions, environment variables, lint/format/test commands, OpenSSL stories per platform, EXDEV fallback, and current stack-contract status.

## Executive Summary

- **FPC 3.2.2 is pinned for v1.** Verify live with `fpc -iV` before any change that depends on FPC behavior — memory and prior conversation are not acceptable sources.
- **Lefthook 2.x runs the pre-commit hook.** Local pre-commit runs `lwpt format` with `stage_fixed: true`; the heavyweight gates (`lwpt format --check` + `lwpt build` + `lwpt test`) run on the PR workflow in CI. Install with `lefthook install`.
- **Build configuration uses the worker-budget environment too.** Alongside
  `LWPT_CACHE_DIR`, `FPC_TARGET_CPU`, and `PATH`, builds consume the
  `LWPT_WORKER_*` settings below. `--jobs=<n>` is the invocation ceiling; the
  machine budget remains authoritative across processes and worktrees.
- **Worker capacity is coordinated across worktrees.** The internal worker-budget module uses per-user, reclaimable filesystem leases. Its default budget is the host's logical processor count; `LWPT_WORKER_BUDGET` overrides it.
- **TLS is platform-native on Windows and macOS in both directions.** Clients use SChannel on Windows, SecureTransport on macOS, and system OpenSSL on other Unix. Server accept is native SChannel on Windows, Secure Transport on macOS, and requires runtime-loaded OpenSSL 3 or newer on Unix-not-Darwin. Only the registry's HTTPS listener uses Network.framework, and only on Darwin kernel 25 and newer (macOS 26 and newer); on kernel 24 and older it uses the portable listener with Secure Transport. Per [ADR-0016](../adr/0016-tls-backend-per-platform.md), [ADR-0024](../adr/0024-openssl-server-tls-accept.md), [ADR-0033](../adr/0033-schannel-server-tls-accept-on-windows.md), and [ADR-0043](../adr/0043-self-hosted-registry-origin.md); see [`deployment.md`](./deployment.md#tls-backends-per-platform).
- **EXDEV-rename failures fall back safely.** When `.lwpt/tmp/` and a file destination end up on different filesystems, `AtomicMoveFile` stages a complete sibling on the destination filesystem and replaces the destination before deleting the source. A Windows reader can briefly see a missing path. Directory moves retain their recursive copy-then-delete fallback.
- **Compiler outputs are session-private.** Build and test invocations write
  below the resolved project-owned build-session root; only a successful,
  revalidated build
  result is published to its manifest output.
- **One-shot commands report completion.** A status-aware elapsed-time
  line is written to stderr after ordinary success or failure diagnostics.
  Every command also inherits long-only `--silent` for final-result-only use;
  silent success writes its sole completion line to stdout (or, for
  `registry publish` and `registry issue-token`, their one outcome line
  instead). Watch mode reports each cycle. Neither output mode changes the
  command's exit code.
- **Local Win32 iteration is cached.** On the maintainer Mac,
  [`.github/ci/windows-wine/run.sh`](../../.github/ci/windows-wine/run.sh)
  uses OrbStack's Docker engine to cross-compile i386-win32 and run bounded
  Wine-compatible smoke checks. Wine does not replace the final native Windows
  console-control proof.
- **Duplication analysis is Pascal-native and offline.** `lwpt duplication`
  reports deterministic Type-2 token clones in manifest-owned root and
  workspace sources. The remaining deferred stack contracts stay tracked
  separately. Architecture drift is a project-local release-preparation check
  for LWPT itself; it is not a customer feature.
- **Codebase health is shipped.** `lwpt health` is an offline Pascal complexity report with opt-in local Git hotspots; [`health.md`](../user/health.md) owns the scoring and configuration contract.

## Pinned versions

| Tool | Pinned for v1 | Verify with |
| --- | --- | --- |
| Node.js for the website | 24.18.0 | `node --version` in `website/` |
| FreePascal | 3.2.2 | `fpc -iV` |
| InstantFPC | bundled with FPC | `instantfpc --help` |
| Lefthook | 2.x | `lefthook version` |
| git-cliff | Verify the installed release live | `git-cliff --version` |
| Docker Engine with BuildKit | Not pinned; CI uses the GitHub-hosted `ubuntu-latest` engine and logs `docker version` | `docker version`. Used by the registry container smoke in CI ([`registry-deployment.md`](../user/registry-deployment.md)) and the local Win32 Wine helper. Building, testing, and using LWPT never require Docker. |
| OpenSSL (Unix-not-Darwin only) | 3.x | `openssl version` on Unix. Windows and macOS never load it: both directions are SChannel / SecureTransport (per [ADR-0033](../adr/0033-schannel-server-tls-accept-on-windows.md) and [ADR-0016](../adr/0016-tls-backend-per-platform.md)). The CI PE-import guard keeps Windows free of any OpenSSL linkage. |

When you touch code that depends on the version, **verify it live, not from memory.** The Hard Constraint in `AGENTS.md` is explicit about this. If you bump a version, the new pin lives in this file and in the relevant CI workflow.

## Documentation site

The [website](https://frostney.github.io/lwpt/) renders the checked-out
documentation. Edit guides in `docs/` and web presentation in `website/`.
Use the Node version in [the version file](../../website/.node-version).
From a Git checkout, run the following commands.

```sh
cd website
npm ci
npm test
npm run build
```

The build writes `website/out/` for deployment under `/lwpt/`. It checks
links against tracked files, so add new guides and link destinations to
the Git index before building. Search uses the generated local index.
The site workflow builds on pull requests and deploys from `main`.
See [ADR-0057](../adr/0057-static-documentation-site.md) for the content
and deployment decisions.

## Command completion timing

[Watch mode](../user/build-system.md#watch-a-project) reports each cycle on
stdout and skips the final timing line. With `--silent` it retains one
result per cycle on stdout, including failures and cancellations, and
replays bounded failure diagnostics on stderr.

Each one-shot subcommand invocation ends with one status-aware line.
Ordinary successful and failed completion are written to stderr, with failure
following its diagnostics:

```text
lwpt build: completed in 1.24s
lwpt build: failed after 0.03s
```

The duration uses an increasing millisecond clock and is rendered in seconds to
two decimal places. Existing diagnostics and exit codes are unchanged.
`lwpt run <subcommand>` reports the resolved subcommand name, so
`lwpt run build` ends with `lwpt build: ...`. Top-level help, version output,
and unknown command names are not resolved subcommand executions and do not get
a completion line. The output-neutral sequenced event envelope and LWPT's typed
payload ownership are documented in the
[architecture guide](./architecture.md#output-and-observability-boundary).

Every registered subcommand also inherits the long-only `--silent` flag after
the command name. For one-shot commands, silent success suppresses progress, summaries and successful
child output and writes exactly the final completion line to stdout. The
exception is a command whose result is a single outcome line: silent
`registry publish` writes only its `published ...` or `already published ...`
line, and silent `registry issue-token` only the token, each instead of the
completion line ([ADR-0049](../adr/0049-registry-remote-publication.md)). Silent
failure suppresses ordinary progress, replays retained diagnostics and failed
child output in event order, and ends with exactly one failed completion line
on stderr. `--silent` cannot be combined with `--verbose`, `--list`,
`--preview` or `--schema`, whose output it would hide. `init --silent` also requires `--yes`, `--adopt` or
`--from <program>` so an invisible prompt cannot block the invocation. Aliases follow the resolved identity, so
`lwpt run build --silent` finishes as `lwpt build: ...`; there is deliberately
no `lwpt --silent build`, short alias, or silent top-level help/version mode.

The host retains silent events in a 64 MiB temporary journal while a
preallocated 1 MiB emergency ring continuously mirrors protected diagnostics
and recent output. Child output is grouped by invocation and promoted to
protected evidence only when that child exits unsuccessfully, so a successful
hook cannot leak into a later compiler failure. Journal creation, write,
capacity, or replay failure degrades
to that ring without changing the command's exit code or stopping child-pipe
drainage. A failed degraded invocation says so before replaying the surviving
tail. If the emergency reserve cannot be allocated, LWPT fails before invoking
the selected command.

## Pre-commit hook

Lefthook config (`lefthook.yml`):

```yaml
pre-commit:
  commands:
    format:
      glob: "*.{pas,inc,dpr,toml}"
      run: ./build/lwpt format
      stage_fixed: true
```

The local hook refreshes formatting and re-stages its changes. The heavyweight checks — `lwpt format --check` + `lwpt build` + `lwpt test` — run on the PR workflow rather than every local commit, keeping local commits fast and the pre-merge gate strict.

Install once per fresh clone: `lefthook install`.

Do **not** use `--no-verify` unless a maintainer explicitly authorises it on the PR.

## Environment variables

LWPT reads the project and process settings below. Compiler inputs and
variables reserved for release and test tooling follow the table.

| Variable | Effect | Default |
| --- | --- | --- |
| `LWPT_CACHE_DIR` | Absolute or working-directory-relative root for per-user immutable cache namespaces. Dependency archives use `dependency-archives/`; paths never enter committed project state. On Unix a root another user owns or can change is not used; on Windows an override must be writable only by the user, SYSTEM and Administrators, which is not checked ([ADR-0036](../adr/0036-per-user-dependency-archive-cas.md) amendment). | `%LOCALAPPDATA%\lwpt\cache` on Windows, `~/Library/Caches/lwpt` on macOS, `$XDG_CACHE_HOME/lwpt` or `~/.cache/lwpt` on other Unix systems |
| `LWPT_CACHE_MAX_BYTES` | Aggregate regular-file byte budget for the complete per-user shared cache, including objects, references, control files, producer metadata, staging, and quarantine. This is user-owned process configuration, not a project manifest setting. `0` disables new admissions and lets repair evict all unleased objects. | `10737418240` (10 GiB) |
| `LWPT_REGISTRY_STATE_DIR` | Root of per-user registry consumer state: accepted-state files under `origins/` and the authenticated document store under `documents/`. | the platform application-config directory's `registry/` subdirectory |
| `LWPT_REGISTRY_STATE_MAX_BYTES` | Byte budget for evictable documents in the per-user registry document store. Documents in a stored origin state's accepted history are never evicted and never counted; beyond the budget, installs evict the least recently used of the rest. `0` keeps only accepted histories. An integer from 0 through 9223372036854775807; anything else fails registry acquisition (before any request) and `lwpt repair` with `registry_state_budget_invalid`. | `67108864` (64 MiB) |
| `LWPT_REGISTRY_TOKEN` | Publication token read by `lwpt registry publish` when `--token-env` is not given; `--token-env=<name>` reads a different variable instead. Never written to disk or printed. | unset |
| `LWPT_SESSION_DIR` | Build/test session base; relative values resolve from the invocation working directory and override `[lwpt].sessions-dir` | unset |
| `LWPT_WORKER_BUDGET` | Maximum aggregate LWPT workers for this user and machine | logical processor count |
| `LWPT_WORKER_STATE_DIR` | Override the worker coordinator state root; an explicit unwritable path fails rather than falling back | the platform application-config directory's `workers/` subdirectory, with automatic fallback to the repository's `.lwpt/workers/` when that default is unwritable |
| `LWPT_WORKER_LEASE_STALE_SECONDS` | Mark heartbeat diagnostics stale after this interval; values below 3 are rejected. Heartbeat age never authorises reclamation by itself. | `30` |
| `LWPT_HOOK_RUN_ANCESTORS` | Comma-separated IDs of the staleness-gated runs a hook or run-task command is nested in, added by LWPT to that command's environment. A nested LWPT run for the same output does not count as overlapping them ([#442](https://github.com/frostney/lwpt/issues/442)); do not configure manually | unset |
| `LWPT_WORKER_LEASE_TOKEN` | One-shot opaque delegation token added to one nested LWPT subprocess by the worker-budget API; do not configure, reuse, or persist manually | unset |
| `LWPT_PRODUCER_LEASE_STALE_SECONDS` | Mark producer heartbeat diagnostics stale after this interval; values below 3 are rejected. Heartbeat age never authorises reclamation while the OS-held owner guard exists. | `30` |
| `FPC_TARGET_CPU` | Requested compiler target processor. A non-host value is probed and passed as `-P<value>`; unavailable dispatch fails without fallback. | unset (host CPU) |
| `FPC_TARGET_OS` | Requested compiler target operating system. A non-host value is probed and passed as `-T<value>`; unavailable targets fail without fallback. | unset (host OS) |
| `LWPT_FPC` | Path to the FPC binary; overrides `PATH` lookup. The bare `FPC` variable is honoured as a fallback. | unset (`fpc` on `PATH`) |
| `LWPT_INSTANTFPC` | See [Windows InstantFPC lookup](../user/build-system.md#hook-commands-and-freshness). | unset |
| `LWPT_FPC_UNIT_PATHS` | Path-separator-delimited unit directories appended as `-Fu`/`-Fi` to every compile ([CI uses it](./ci.md) for non-standard FPC installs). It can change the [search order](../user/build-system.md#trace-units-and-includes) | unset |
| `LWPT_COMPILER_TIMEOUT_MS` | Positive per-process compiler timeout in milliseconds, for each compile and each capability probe | 30 minutes |
| `LWPT_TIMING_TESTS` | Set to `1` for [per-program test timings](../user/build-system.md#time-test-programs). The Intel macOS CI job enables them. | off |
| `LWPT_HEARTBEAT_INTERVAL_MS` | Diagnostic tuning knob: build/test heartbeat interval; values are clamped to the default ceiling | `30000` |
| `PATH` | Keep `fpc` available for ordinary FPC builds. The bootstrap wrappers fall back to `fpc` without `instantfpc`. The release workflow and inventory script use `instantfpc`. Contributors use `lefthook` for local commit checks. Git supplies health hotspots and `affected --base`. Explicit paths and `--stdin` work without Git. | system default |
| `GIT_GLOB_PATHSPECS`, `GIT_ICASE_PATHSPECS` | A nonempty value for either disables the batched Git history query for hotspots. LWPT uses per-file `git log --follow` so Git can report incompatible pathspec settings. | unset |
| `LWPT_BUILD_MODE`, `LWPT_BUILD_TARGET_OS`, `LWPT_BUILD_TARGET_ARCHITECTURE`, `LWPT_BUILD_TARGET_ABI`, `LWPT_BUILD_TARGET_ENVIRONMENT` | Build and test hook context: [mode and target](../user/build-system.md#what-a-hook-knows-about-the-build) | supplied by LWPT |
| `LWPT_BUILD_ENTRY` | Context of per-entry and `[test.postbuild]` hooks: build-entry name, or test program source | supplied by LWPT |
| `LWPT_BUILD_LINK_MAP`, `LWPT_BUILD_OBJECT_DIR` | Context of per-entry and `[test.postbuild]` hooks: [linker map and object files](../user/build-system.md#give-a-postbuild-hook-the-linker-map-and-object-files) when any postbuild hook of the entry or program sets `link-files`, otherwise empty | supplied by LWPT |
| `LWPT_BUILD_OUTPUT` | Context of per-entry and `[test.postbuild]` hooks: session-private candidate path; transform this file before publication or the test run | supplied by LWPT |
| `LWPT_BUILD_PUBLIC_OUTPUT` | Context of per-entry and `[test.postbuild]` hooks: requested manifest output path, empty for a test program | supplied by LWPT |
| `LWPT_PROCESS_TREE_PARENT`, `LWPT_PROCESS_TREE_STATUS_HANDLE`, `LWPT_PROCESS_TREE_CONTROL_HANDLE`, `LWPT_PROCESS_TREE_CHANNEL_TOKEN` | Internal: set by LWPT on managed child processes for cascading process-tree cancellation ([ADR-0025](../adr/0025-cascading-process-tree-cancellation.md)); do not configure | set by LWPT |
| `TESTING_PASCAL_LIBRARY_INVENTORY`, `TESTING_PASCAL_LIBRARY_INVENTORY_EXECUTABLE`, `TESTING_PASCAL_LIBRARY_ACTIVE_CASE_FILE` | Internal: set by `lwpt test` on test programs for inventory-only listing and active-case diagnostics, read by the `testing` package; do not configure | set by `lwpt test` |

### Compiler and user directories

The compiler inherits its environment. These values can affect
[build and test reuse](../user/build-system.md#what-changes-the-cache-key).

| Input | Where it matters |
| --- | --- |
| `HOME`, `USERPROFILE` | LWPT uses `HOME` for local paths beginning with `~/` and for cache discovery. On Windows, cache discovery falls back to `USERPROFILE` if `HOME` is unset. Paths beginning with `~/` use only `HOME`. |
| `PPC_CONFIG_PATH`, `PPC_EXEC_PATH`, `HOME`, `USERPROFILE`, `ALLUSERSPROFILE` | The [FPC configuration search](../user/build-system.md#what-changes-the-cache-key) uses `HOME` on Unix and the profile directories on Windows. `PPC_EXEC_PATH` overrides the compiler directory used for relative lookup. |
| `FPCDIR`, `FPCTARGET`, `APPDATA`, `LANG`, `LC_ALL` | Together with `PATH` and the directory variables above, these values separate private compiled unit sets. A change to one of them alone need not invalidate a complete executable. |
| `BDSBIN`, `BDS` | [Delphi discovery](../user/build-system.md#delphi-compiler-profiles) looks for `dcc32.exe` under `BDSBIN`, then under `BDS/bin`, before falling back to `dcc32`. |

See [compiler input paths](../user/build-system.md#test-compiler-inputs)
for environment and platform-specific macros.

### Release and test tooling

The release workflow passes `LWPT_VERSION_OVERRIDE` to the
[version stamping script](./ci.md#release-version-stamping). Only the
[test-flavoured binary](./testing.md#test-flavoured-binary) enables
the `LWPT_TEST_*` test controls.

## Per-user dependency archive cache

Normal materializing installs admit each downloaded archive into an immutable
SHA-256 object store below the per-user cache root. A later project whose
existing machine-written lockfile proves the same source selection and archive
hash can reuse that object without downloading the bytes. If Git ref discovery
is unavailable, the recorded authoritative ref/commit may also be reused when
it still satisfies the complete manifest constraint set. This is the offline
materialization path; `lwpt install --frozen` remains verification-only and
never repairs missing project state.

Every hit is hashed before use, copied through the destination project's
`.lwpt/tmp/`, hashed again, and atomically published to its ordinary committed
`.lwpt/archives/` name. Cache filenames are not trusted, project archives are
not hardlinked, and no cache path is written to `lwpt.lock`. Corrupt objects are
moved to the store's `quarantine/` namespace and treated as misses. Incomplete
writes remain unaddressed below `tmp/`; same-key concurrent writers can publish
only complete bytes proving the same digest. Cache read/write failures emit a
warning and fall back to the source because the disposable cache is never
required for correctness. See
[ADR-0036](../adr/0036-per-user-dependency-archive-cas.md).

## Shared cache lifecycle

The dependency and build namespaces share one user-owned size budget. The
budget counts all regular-file bytes below the shared cache root, including
immutable objects, build-result references, lifecycle control files, producer
metadata, and incomplete or quarantined state pending repair. Every verified
hit advances a monotonic access sequence, so admission evicts the
least-recently-used object with the object identity as the deterministic tie
break. Admission never completes above the effective budget as measured or
accounted: an oversized object, or one that cannot fit without deleting live
state, is simply not cached. The project-owned archive or freshly built output
remains authoritative.

Admissions judge the budget from a usage ledger (`lifecycle/usage`) rather than
a walk of the tree. The ledger holds the total the last walk measured plus
every change a guarded writer made since. It is trusted only while the index
it was written against is unchanged (same sequence, size and last-write time),
so an older LWPT sharing the cache, or a crash between the two writes, makes
the next admission measure. Ledger accounting counts a file the way the walk
does: links, and anything below a linked directory, count as zero. Between
walks the ledger only grows; removals leave it when the next walk measures. A walk also
runs when the ledger has no room for the admission, or has grown by more than
one band (a tenth of the budget) since the last walk. When that walk finds the
cache over budget, eviction continues down to a low-water mark one band below
the budget. Each eviction batch collects build-reference edges in one walk of
the references, not one walk per evicted object. Bytes that no guarded writer
reports, such as crash residue, are counted at the next walk, within one band
of growth.

Object admission and materialization hold per-object operating-system guards.
Eviction skips those guards and therefore preserves objects still being
produced, verified, or copied into a private project/session path. A short
cache-root mutation guard serializes index publication and eviction across
processes; it does not serialize independent downloads or compiles. Build
references are invalidated under that guard before their result manifest or
transitively named artifact is removed, so new readers see a miss while a
reader already holding the artifact guard may finish safely.

`lwpt repair` is the only maintenance command. It removes incomplete staging
and quarantined corruption, reclaims producer metadata only when its OS guard
is no longer held, atomically detaches the guarded key directory before
recursive removal so a concurrent link substitution cannot redirect cleanup,
using the directory rename itself as the final producer race check on Windows,
verifies content-addressed bytes, rebuilds a corrupt LRU index from verified
object manifests, removes malformed or incomplete transitive build references,
and enforces the current budget, evicting down to the low-water mark when the
cache is over it. Several repairs and producers may run at once on one
machine. A lock counts only while the key still names the guard file it was
taken on (Unix compares the open guard's device and inode with the path), and
a key that another process detached after it was listed is skipped. The guard
of a detached directory is deleted last, so a held guard marks a removal in
progress, and the next repair reclaims a directory whose removal stopped. One
left by an older version, with content but no guard, is reclaimed once it has
not changed for a day. Repair drops the usage ledger after reclaiming producer
leases and lifecycle temporary files but before it repairs objects,
references, or the index, and, when the cache then fits, writes a fresh one
from its final measurement, so the next admission trusts a measured total. Its
report names bytes reclaimed, corrupt objects removed, and live objects and
leases preserved. Live producer metadata and guarded object bytes may keep a
repair result above budget; the report makes that preservation explicit and a
later repair can reclaim the released state. Repeating repair on the repaired
state is safe and reports zero further reclamation. Shared-cache repair never
deletes the invoking project's committed `.lwpt/archives/` or `.lwpt/modules/`
state. See [ADR-0040](../adr/0040-bounded-shared-cache-lifecycle.md).

## Machine-wide worker budget

`LWPT.WorkerBudget` provides the capacity seam used by parallel schedulers.
`lwpt build` acquires one lease per actively compiling build entry, while `lwpt test`
requests up to one worker per runnable test. Both are capped by the effective
machine budget, and `--jobs=N` sets a smaller invocation request.

Each invocation registers a session request in a per-user state root shared by
all worktrees. LWPT resolves that root once per process. When the default
application-config path cannot create and remove a unique sentinel file, LWPT
applies the same probe to the current repository's `.lwpt/workers/` directory.
It prints the fallback notice only after that probe passes. If neither root is
writable, LWPT fails with an error directing the user to
`LWPT_WORKER_STATE_DIR`. A valid fallback keeps write-restricted sandboxes
working but forfeits cross-worktree budget sharing. An explicit
`LWPT_WORKER_STATE_DIR` remains authoritative and fails if unwritable. The
effective budget is the first invocation's configured `LWPT_WORKER_BUDGET`, or
the logical processor count when unset. Free Pascal 3.2.2 can report only one
processor through `TThread.ProcessorCount`, so LWPT asks the OS directly: on
macOS it reads `hw.logicalcpu`, and on Linux and the BSDs
`sysconf(_SC_NPROCESSORS_ONLN)`.
If the OS query fails, LWPT falls back to the runtime count with a minimum of
one. Later invocations adopt that active
budget until all current requests finish. A request cannot hold more than its
own requested worker count or the effective machine budget.

Short state transactions use `fcntl` on Unix and `LockFileEx` on Windows. Each
active request has a lifetime owner guard held by the operating system and
records its diagnostic PID, requested and granted workers, FIFO wait ticket,
lease-token hashes, pending delegation verifiers, start time, lease start, and
heartbeat. Each acquisition gets a new ticket, so releasing and reacquiring
never jumps ahead of an existing waiter. Owner death releases the guard and
allows immediate reclamation without relying on the PID, so PID reuse cannot
preserve a dead request. A stale heartbeat is reported but never authorises
reclamation while the owner guard remains held. Unreadable, malformed, and
unknown-schema requests with a live owner guard reserve capacity
conservatively rather than being deleted.

Nested LWPT subprocesses inherit capacity explicitly with
`AppendWorkerLeaseEnvironment`. It adds a cryptographically random,
one-shot `LWPT_WORKER_LEASE_TOKEN` to one child environment. The coordinator
stores only its verifier and atomically consumes it by transferring one grant
from the parent request to the child's own owner-guarded request. The parent
lease becomes locally unavailable and the parent reacquires through the FIFO
after the child finishes. Reuse and fan-out from one lease fail. The raw token
is never persisted or logged. The child clears the consumed token from its
process environment before running work, so unrelated descendants do not
inherit a dead delegation. The child remains counted independently if the
parent exits. Tokens are not command-line arguments, diagnostics, or project
configuration.

Session-local lease lists and counters are protected for concurrent scheduler
threads. Acquisitions join the FIFO queue serially and releases update durable
coordinator state before changing local state, so an explicit release can be
retried after a lock or atomic-write failure. Scheduler threads must join before
destroying their shared session.

`lwpt repair` now reclaims abandoned worker requests and prints diagnostics for
the remaining coordinator state. The report identifies session IDs, PIDs,
granted capacity, waiting state, lease age, heartbeat age, effective budget,
and state-root path.

## TLS backend per platform

Per [ADR-0016](../adr/0016-tls-backend-per-platform.md), the `TransportSecurity` unit (in `packages/httpclient/source/`) selects the TLS implementation by FPC conditional — each platform uses what ships with the OS:

- **Windows.** **SChannel** via `secur32.dll` (Windows API; built into every Windows install since Windows 2000) for both the client path and, per [ADR-0033](../adr/0033-schannel-server-tls-accept-on-windows.md), server accept — with `crypt32.dll` importing the PKCS#12 identity into a snapshot-owned, persisted user CNG key container that is deleted on ordinary teardown. No DLLs to install, no DLLs in the release archive, no OpenSSL in either direction. CI rejects normal, delay-loaded, renamed, legacy, and static OpenSSL linkage while permitting runtime-loader strings.
- **macOS.** **SecureTransport** via Apple's framework (built into every macOS install). No Homebrew dependency, no `DYLD_LIBRARY_PATH` setup.
- **Linux** (and other Unix-not-Darwin). **System OpenSSL** loaded at runtime via `DynLibs.LoadLibrary`. Install the distro's libssl package: `apt install libssl3` / `dnf install openssl-libs` / `apk add openssl3-libs` / equivalent. No special configuration beyond that — the library is usually already present (every distro pulls it in transitively via `curl`, `git`, `wget`, etc.).

The per-platform selection above is the **client** (outbound) story. The **server accept** path added per [ADR-0024](../adr/0024-openssl-server-tls-accept.md) is nonblocking memory-BIO OpenSSL on Unix-not-Darwin, per [ADR-0033](../adr/0033-schannel-server-tls-accept-on-windows.md) nonblocking native SChannel on Windows, and native Secure Transport on macOS, each with an identical observable contract. Its primary input is a maximum 16 MiB caller-supplied PKCS#12 byte array; it privately copies and wipes those bytes, while the path overload opens once without following links and delegates. Strict validation of validity, explicit server purpose, leaf/CA constraints, and bundled chain coherence is the default; conformant leaves may omit basic constraints, while bundled issuers must carry them. `tsivPermissive` is an explicit self-signed development option and neither mode consults platform system trust. Atomic reload publishes a fully built immutable snapshot, existing connections retain their original reference, and a failed reload preserves the active snapshot. Listeners stop and join `Begin` and `Reload` callers before closing the holder; established connections can outlive it through retained snapshots. The API converts passphrases to UTF-8 and wipes temporary copies, installs intermediate certificates, and exposes WANT states plus `tssPeerClosed`. `Active` becomes true only after authentication. Retained ciphertext drains before another protocol operation, its returned span stays stable until consumed, and WANT-write plaintext is retained internally for a nil, zero-length resume call. Consumers must enforce a handshake deadline and byte budget. Network.framework is used only by the registry's HTTPS listener on Darwin kernel 25 and newer, which bypasses this server context ([ADR-0043](../adr/0043-self-hosted-registry-origin.md); see [`deployment.md`](./deployment.md#tls-backends-per-platform)).

If `lwpt install` fails on Linux with `HTTPS requires OpenSSL but it could not be loaded`, install the distro's libssl package. Windows + macOS never hit this path on the client side. Documented in [`quick-start.md`](./quick-start.md).

## Atomic writes + EXDEV rename fallback

Install stages changes below the configured temporary root (`.lwpt/tmp/`
by default). It records a journal so an interrupted publication can be
recovered. Individual file replacements use the helpers below. The complete
install may involve several replacements. See [recovery](#install-lock--crash-recovery).

Source edits have their own rules. `lwpt format` can rewrite a source file in
place. Use `--check` to inspect drift without writing. Project hooks and
scaffolding commands can also write directly to project files.

| Helper | Used by |
| --- | --- |
| `AtomicWriteText(Dst, TmpRoot, StringList)` | `WriteLock`, `ConfigureUnitPaths` |
| `AtomicWriteBytes(Dst, TmpRoot, Bytes)` | `FetchToCache` (network archive download) |
| `AtomicMoveFile(Src, Dst)` | Same-filesystem replacement or a copy to a destination sibling followed by replacement |
| `AtomicMoveDir(Src, Dst)` | fixed-point resolver plan publication |

On a cross-filesystem move (`EXDEV`), LWPT first copies the file to a
temporary sibling of the destination. It replaces the destination from
the same filesystem and removes the source last. A crash can leave a
temporary sibling or the original source.

On Unix the replacement rename leaves the name continuously available.
On Windows `ReplaceFileW` can move the original to a backup before the
new file takes its place. Readers may briefly see a missing path. Wait
for the writer to finish before deciding a file has been removed. See
[Windows reader coordination](#windows-paths-past-max_path) for the
registry's approach.

FreeBSD, OpenBSD, NetBSD and DragonFly cannot swap two names, so there
`lwpt patch` moves your previous patch file aside before the new one takes
its place, and the path is missing for a moment. If the process stops then,
the next `lwpt install` gives the file its name back, or names the file that
holds its last content.

For directories the cross-filesystem fallback copies recursively and
then deletes the source. Readers can see a partial directory.

If EXDEV failures are persistent and the fallback is too slow, ensure `.lwpt/` lives on the same filesystem as the project root (don't bind-mount it).

### Windows paths past MAX_PATH

Toolkit state nests 64-character hash names: committed registry proofs, and rollback copies of proofs and modules below the journaled `.lwpt/tmp/install-transaction.*` root. In a deep checkout those paths pass the 260-character Win32 `MAX_PATH`, which the plain-path Win32 APIs and the FPC RTL file routines built on them enforce ([#347](https://github.com/frostney/lwpt/issues/347)). On Windows, `LWPT.Core`'s `LongPath*` primitives, `ListDirectoryEntries` and `OpenProtectedFileStream` therefore address every path by its extended-length spelling (`\\?\C:\...`, or `\\?\UNC\server\share\...`). `WindowsExtendedPath` builds that spelling from Win32's own parse of the ordinary path (`GetFullPathNameW`), so it names exactly what the ordinary path named: relative and root-relative paths resolve against the current drive or UNC directory, trailing dots and spaces fold, a reserved device name stays a device, and a trailing separator still names only a directory. On Unix the primitives delegate to the SysUtils routines of the same name.

These paths use them:

- the atomic helpers and everything they call: directory creation, enumeration and deletion, file open and copy, the EXDEV fallback, tree hashing, rollback retention and restore, and atomic replacement;
- the install transaction (shared by `add`, `remove`, `update` and `patch --commit`): the install lock, the rollback journal and its crash recovery, resolver plan staging, archive staging and verification, registry proof publication and committed proof and lockfile reads, dependency manifest reads from staging, and object-store materialization into the project;
- `lwpt repair`: the install lock, `.lwpt/tmp/`, abandoned build sessions (state, age, owner guard, root identity and ledger), and the retired-image sweep beside build outputs.

Three limits remain by design. Archive extraction keeps the legacy budget (259 characters for a file, 247 for a directory) and fails before writing when an entry would exceed it, because an extracted module tree must stay usable by the compiler and by tools that are not long-path aware. Builds and tests stay bound by the compiler's own 255-character path limit ([#309](https://github.com/frostney/lwpt/issues/309)), so build-input fingerprinting and compilation use ordinary paths, and a project root that deep cannot build anyway. Per-user stores (the shared dependency cache, producer leases, registry consumer state, registry server data) and user files outside toolkit state (`lwpt format`, `lwpt init`, workspace discovery) are not covered.

Toolkit-state streams take no `flock()` on Unix: `OpenProtectedFileStream` and the `AtomicWrite*` helpers open without FPC's share-mode lock, because an inherited flock wedged producer leases on Darwin (#312), and readers coordinate with writers through the install lock, producer leases and atomic rename rather than through advisory locks.

On Windows, a shared read through `OpenProtectedFileStream` (`fmOpenRead or fmShareDenyNone`) shares read, write and delete access, as a Unix descriptor does ([#372](https://github.com/frostney/lwpt/issues/372)). FPC's `fmShareDenyNone` shares only read and write, and that conflicts with an atomic replacement in both directions. The write-through rename keeps its handle, with delete access, open while the renamed file is already visible, so such a reader failed with a sharing violation. `ReplaceFileW` refuses to replace a file that a reader holds without delete sharing, so the publication failed. A shared read also retries `ERROR_SHARING_VIOLATION` and delete-pending `ERROR_ACCESS_DENIED` (`STATUS_DELETE_PENDING`) for up to one second (`PROTECTED_READ_SHARING_RETRY_MILLISECONDS`), because a handle without read sharing, such as a scanner's, or a closing `FILE_SHARE_DELETE` handle after a concurrent delete or replace can hold a path briefly. Ordinary ACL denials (`STATUS_ACCESS_DENIED`) and missing-path errors fail immediately without retry. Other share modes keep FPC's meaning. The case that needs this most is the registry consumer, which reads per-user state and documents without the producer lease while another project's install publishes them. `ReplaceFileW` moves the replaced file to its backup name before it moves the replacement in: its `ERROR_UNABLE_TO_MOVE_REPLACEMENT_2` contract describes a failure of the second step after the first has completed, and Wine's implementation does both renames on every successful call. A reader can therefore find the path briefly absent during a replacement. Per-user documents are never replaced, only published once and evicted, so this does not affect them. Per-user state is replaced, and a reader that took that moment for a fresh state directory would lose the per-user sequence prior and clock floor and could accept an older, still valid checkpoint. `LoadRegistryConsumerStateAt` therefore reads an absent state file, or one it cannot open, again under the per-origin producer lease that every merge holds while it replaces the file, so the read waits for a replacement in progress and then sees its result. A merge, which already holds that lease, and an eviction pass, which holds the store lease that every merge also holds while it writes, read the file directly.

## Install lock + crash recovery

`lwpt install` checks the lockfile schema before running a configured
`preinstall` hook. The transaction then checks the schema and patch layout
before taking the lock. After the transaction succeeds and releases the lock,
LWPT runs `postinstall`. Both hooks can write files, even with `--frozen`.
A failed `postinstall` can leave a successful install in place. Inspect the
worktree before retrying.

The transaction holds a cross-process lock at `.lwpt/install.lock` (`LWPT.InstallLock`, [ADR-0053](../adr/0053-install-lock-ownership-and-reclamation.md)). The file's existence is the mutual exclusion: it is created with `O_CREAT|O_EXCL` on Unix and `CREATE_NEW` on Windows, so only one process wins the create. A second concurrent `lwpt install` fails fast with `EConcurrencyError` naming the lock holder's command and PID. The normally-completing owner deletes the file; a crashed one leaves it behind.

Liveness is an operating-system record lock on the same file: `fcntl` `F_SETLK` on byte 0 on Unix, an exclusive `LockFileEx` on byte 1024 on Windows. After creating the file, the owner takes the record lock, checks that the path still names the file it created (an owner whose file was taken over, removed, or replaced meanwhile fails without touching it), and only then writes its owner record: the PID on the first line (the only line older binaries wrote), `holder=install` or `holder=repair`, and `lock=record`. It deletes the file before it releases the record lock. The kernel releases the record lock when the owner dies; it is not inherited by child processes and does not depend on PIDs. On a filesystem that keeps no record locks, the owner proceeds but writes no `lock=record` line.

`lwpt repair` takes the same lock before it recovers an interrupted install and sweeps `.lwpt/tmp/`. When the file exists, repair takes it over only when the owner is provably dead: it holds the record lock, its open file is still the one at the path, and the owner record carries `lock=record`. That owner held the record lock when it wrote the record and holds it no more, so it has exited, whatever process its PID names now (repair's own included). Repair adopts the file in place, rewriting the owner record while it holds the record lock, so the path never disappears and no install can create a lock meanwhile. Otherwise repair fails with `EConcurrencyError` and changes nothing:

- the record lock is held: the owner runs, and the error names it; a second repair, or an install, finds a running repair the same way;
- the filesystem keeps no record locks: nothing proves the owner dead or keeps a second repair out;
- the record has no `lock=record` line. A PID cannot prove such an owner dead, because it may run in another PID namespace or on another host sharing the project;
- the file has no owner record: its creator is still starting, or died between creating the file and writing the record. No age proves which.

Any other locking error is reported with its code. In the refused cases that name it, recover by hand: once no `lwpt install` or `lwpt repair` runs for the project anywhere, other hosts and containers sharing it included, delete `.lwpt/install.lock` and run `lwpt repair`.

Within one process, `fcntl` record locks are released when any descriptor of the file is closed. A process therefore registers an install-lock path before opening it, refuses a second acquisition of a path it holds, and reads and writes the owner record only through the locked descriptor; a failing contender reads the holder's record through a read-only open.

Before publication, old committed paths are copied and content-validated below one pending transaction directory in `.lwpt/tmp/`; they are not removed merely to create a backup. Paths the transaction prunes, such as an archive the new lock replaces ([ADR-0054](../adr/0054-install-prunes-replaced-archives.md)), are retained there the same way before they are removed. Retention preserves the exact object type, including raw symlink or junction target data instead of copying through links. Successful publication writes a committed marker before discarding those copies.

After a crash, `lwpt repair` holds the install lock while it checks every destination and saved copy in a transaction, including the contents of a saved lockfile. Install records the lock first, then the compiler configuration, even when either file was absent. Recovery refuses a pending set missing one of those earlier records. It also refuses a journal that has rollback records but no transaction state.

Recovery records that restoration has started before consuming any records. On a retry, it checks the remaining entries again. If a check fails, it keeps the transaction and restores none of its entries. If a write fails during restoration, recovery still attempts the remaining entries, reports all failures and keeps the transaction for another attempt. Recovery runs before the ordinary tmp sweep. Frozen verification neither performs recovery nor cleans tmp, keeping failure paths read-only for lockfile, cfg, and modules state.

## Repeated builds and tests

Use [watch mode](../user/build-system.md#watch-a-project) during editing.
Each cycle owns an ordinary build or test invocation. Worker limits still
apply. A cancelled cycle drains its workers and releases their leases
before starting the next invocation. The watcher keeps its snapshots in
memory. Repeated runs can leave the same session logs as one-shot runs.
Stop the watch before using `lwpt repair` to clear old diagnostics.

## Build sessions and publication

Build and test sessions are project-owned and process-owned. They use
`LWPT_SESSION_DIR`, then `[lwpt].sessions-dir`, then the project-local default.
Configured bases receive an identity-verified project-hash namespace; absolute
shallow bases are recommended for dependable FPC path-budget relief. Each
compiler
invocation receives private executable and unit-output directories. A build
captures a schema-versioned, compiler-neutral publication fingerprint covering
the selected compiler identity, executable, live version, and reported build; the requested
build-entry source/output/mode plus target-tuple dimensions; the previous public-output content; and
the manifest, cfg, lockfile, implicit source directory,
source/include/resource paths, installed modules, the profile's command file
and declared `inputs`, and the search directories and response files that the
compile's arguments name. The exact lists are in
[`build-system.md`](../user/build-system.md).

After compilation succeeds, LWPT acquires a short lock derived from the public
output path. A keyed in-process critical section complements the OS-held
advisory byte-range lock on a stable file, so threads and processes both
serialize publication and process exit still releases OS ownership without a
stale-file unlink race. LWPT captures the fingerprint again and refuses
publication if any declared input changed. Search-root hashing excludes
the resolved build-session root and declared build outputs, follows workspace directory
links with physical cycle detection, and content-hashes directories from
`LWPT_FPC_UNIT_PATHS`; explicit file inputs remain hashed even if also listed
as outputs. A current candidate is replaced with one same-filesystem
atomic rename. Failed and stale candidates never become public. They remain
below the session for diagnosis until a later build or test of the same entry
or program supersedes them (`PruneSupersededJobs`; see
[`build-system.md`](../user/build-system.md)). `--clean` means fresh session staging plus a
forced compiler rebuild; it does not sweep `build/`, delete the running LWPT
executable, or remove another process's output.

Build reuse is a separate per-user namespace over `LWPT.ObjectStore`. Its
schema-versioned fingerprint excludes session paths and the previous public
artifact while covering the neutral request, effective driver invocation,
source/resource/workspace/dependency content, target, hooks, and relevant
environment. A hit is hash-verified into the new session and still crosses the
ordinary postbuild and publication boundary. A miss reports a stable reason;
`--no-cache` reports `disabled` and performs neither lookup nor admission.
Only a successfully published candidate is stored, so failures, cancellation,
staleness, and hook failures cannot seed later hits.

Per-entry postbuild hooks run before publication with the private candidate
in `LWPT_BUILD_OUTPUT`, the requested path in `LWPT_BUILD_PUBLIC_OUTPUT`, and
the entry name in `LWPT_BUILD_ENTRY`. Runtime retargeting also maps existing
`{item.output}`-expanded hook fields to the private candidate. Hook failure
keeps the candidate private, and hook definitions, commands, arguments, and
declared inputs are revalidated before publication. For dependency-free manifests, the
whole-build postbuild hook runs against all staged outputs and gates batch
publication. A declared build-entry graph publishes prerequisites progressively;
its whole-build postbuild runs once after all selected outputs publish.
Lifecycle hooks are never compiled: each runs its declared `command` with its
`args` directly as a child process. Compiler directories use
bounded readable prefixes plus hashes of their full source identities, so
different paths cannot collide after sanitisation.

Each session holds an OS owner guard from before it becomes visible until final
state is written. Successful completion removes compiler jobs but retains stable job logs; `lwpt repair` removes only unlocked sessions and
conservatively retains live guards even when their state file is malformed.
Repair also recovers the shared cache, and deletes retired executable images (`.lwpt-retired-*.tmp`) that a
Windows build publication left beside a declared build output because the
replaced image was still running; images still in use stay and are reported.
It never follows or removes links and skips, with a message, any output
directory outside the project or reached through a symlink or junction.
Relocated roots are atomically recorded in `.lwpt/session-roots`; repair reads
only exact historical entries whose full project identity matches.

## Lint rules

`lwpt lint [selector...] [--json]` runs local diagnostic rules. Source builds
need the FPC distribution's `fcl-passrc` and `fcl-base` units. The official
cross build supplies those packages from the matching FPC source tree.
The [lint guide](../user/lint.md) covers configuration, authoring, limits
and CI output.

## Duplication analysis

`lwpt duplication [--json]` scans only the Pascal files resolved from the
manifest-owned analysis scope. It compares typed regions so a match never spans
a routine or unit-section boundary; executable regions compare only with other
executable regions, and declaration regions only with declarations. Whitespace,
comments, and Pascal letter case are ignored. Identifiers and literals may be
renamed when their token kinds and equality pattern remain consistent, which
makes the detector Type-2 rather than text-only.

Candidates are selected by descending normalized length and stable source
coordinates of the first two eligible occurrences. When a longer group
occupies part of a match, any remaining qualifying prefix competes at its
new length and coordinates. The report retains maximal non-overlapping occurrences, including
same-file and cross-file groups, and every reported occurrence is compared with
its group token by token. Large generated data tables need no exclusion for
speed ([why](architecture.md#shared-analysis-foundation)).
Aggregate duplication is duplicate
tokens beyond each group's first occurrence divided by all analyzed region tokens.
The default minimum is 100 normalized tokens:

```toml
[duplication]
minimum-tokens = 100
# maximum-percent = 5
```

`minimum-tokens` may be lowered to 25, but not below it. `maximum-percent` is
an optional integer from 0 through 100; the command fails only when the observed
percentage is strictly greater than that value. Without a maximum it is
report-only. Root settings are inherited by workspaces; a workspace's own
`[duplication]` table replaces them. The root maximum gates the complete scope,
while workspace maxima also gate duplication internal to that package.
The two commands first select the same files using `[analysis]`. Then
each command applies its own path rules.

```toml
[duplication.paths."src/adapters"]
minimum-tokens = 50

[duplication.paths."src/generated/**"]
exclude = true
```

Paths follow the [health matching and inheritance rules](../user/health.md#limits-for-a-file-or-folder).
Each occurrence has to reach its own `minimum-tokens`, including occurrences
in different folders. LWPT compares all included files together. It shows a
matching path rule and its minimum beside the occurrence. In JSON, each
occurrence has `minimumTokens` and `rule`, which is empty for a project default.
For projects with rules, `duplication.paths.base` gives the declaring directory
relative to the root. Inherited rules use `.`.
The envelope lists the included files and the ordered rules in `configuration`.
Each configuration entry names the project directory in `owner` relative to
the root (`.`). This distinguishes projects with the same package name, even
when both inherit rules from the same manifest. Each project summary also
includes `owner` and `gateScope`. The `aggregate` gate uses totals over the
whole analyzed tree. A `workspace` gate uses the member’s totals.

An excluded file contributes neither duplicate nor total tokens. Raising a
minimum leaves all tokens in the denominator while removing matches below
that minimum from the numerator. A failing diagnostic reports both counts.
`maximum-percent` is a project setting. Putting it inside a path rule is an
error. Duplication exclusions leave `lwpt health` unchanged.

Human output is the default. `--json` writes the versioned shared analysis
envelope plus a duplication-owned payload containing effective project policy,
token totals, clone groups, stable locations, and the threshold outcome. Both
forms are deterministic and the command performs no network operations.

## Analysis command status

ADR-0006 originally deferred several customer-facing stack contracts beyond the
build system and formatter. Duplication analysis and codebase health now ship:

| Contract | Workstream | Notes |
| --- | --- | --- |
| **Codebase-health** (`lwpt health`) | Delivered; see [`health.md`](../user/health.md) | Deterministic routine/file complexity, optional local Git hotspots, stable JSON, and strict opt-in thresholds. |
| **Duplication** (`lwpt duplication`) | Delivered from [issue #32](https://github.com/frostney/lwpt/issues/32) | Deterministic Type-2 clone reporting across manifest-owned source scope. |

The v1 pre-commit gate excludes these analysis commands; they run on demand or
through an explicit consumer gate. ADR-0006 records the original deferral.
Architecture drift is checked across LWPT's source, tests, manifests,
workflows, documentation, ADRs, and domain context during release preparation;
it is not exposed to consumer projects.

## Other deferrals

| Item | Status | Comes back in |
| --- | --- | --- |
| Markdown linting (`markdownlint-cli2` + `.markdownlint-cli2.jsonc`) | Wired in `ci.yml` docs job | Keep blocking; fix Markdown drift rather than making the job advisory |

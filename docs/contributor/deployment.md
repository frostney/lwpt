# Deployment

Platform support tiers, the per-platform TLS backend story, the release process, the macOS quarantine workaround, and the codesigning policy for v1.

## Executive Summary

- **Six release targets** map to the matrix in [`docs/contributor/ci.md`](./ci.md): `aarch64-darwin` + `x86_64-darwin` + `x86_64-linux` + `aarch64-linux` + `x86_64-win64` + `i386-win32`. All six tested natively on every pull request and every push to `main` (per `ci.yml`); all six published per release tag (per `release.yml`).
- **TLS is platform-native in both directions on Windows and macOS.** Clients use SChannel on Windows, Secure Transport on macOS, and OpenSSL on Linux per [ADR-0016](../adr/0016-tls-backend-per-platform.md). Server accept uses native SChannel on Windows per [ADR-0033](../adr/0033-schannel-server-tls-accept-on-windows.md), runtime-loaded OpenSSL on Unix-not-Darwin per [ADR-0024](../adr/0024-openssl-server-tls-accept.md), and two native Apple implementations on macOS: Network.framework by default on macOS 26 and newer, and the HTTPClient Secure Transport backend on macOS 15 and older per [ADR-0043](../adr/0043-self-hosted-registry-origin.md).
- **Windows has no OpenSSL relationship at all.** Neither direction links, loads, or requires OpenSSL, so Windows server consumers have no DLL prerequisite and `i386-win32` supports server accept like every other target.
- **The Windows linkage guard fails closed on OpenSSL linkage.** One step, in both `ci.yml` and `release.yml`, runs for each Windows target (`x86_64-win64` and `i386-win32`). It inspects normal and delay imports, imported symbol families regardless of DLL name, and static-link inputs; canaries prove the parser sees both a prohibited fixture and real system imports.
- **The macOS linkage guard rejects direct OpenSSL dependencies.** CI and release builds inspect the Mach-O load commands of both Mac targets before upload and again inside the archive.
- **No codesigning for v1.** macOS users see the "unidentified developer" warning; the workaround (described below) is `xattr -d com.apple.quarantine ./lwpt`. Promote to Apple Developer ID + notarisation only on demonstrated demand.
- **Release artefacts come from CI.** Tag → `release.yml` → cross-build on macos-latest → package → GitHub Releases. No hand-built releases; ever.

## Platform tier matrix

| Tier | Targets | What "supported" means |
|------|---------|------------------------|
| **Tier 1** | `x86_64-linux`, `aarch64-linux`, `x86_64-win64`, `aarch64-darwin`, `x86_64-darwin` | Full LWPT self-test on every pull request and every push to `main` (`ci.yml` runs the repository's ordinary and E2E path selectors natively on each without repeating programs). Pre-built binaries published per release tag. |
| **Tier 1 (32-bit Windows)** | `i386-win32` | Cross-built and then tested natively on a `windows-latest` runner alongside `x86_64-win64`: `ci.yml` runs the same ordinary and E2E path selectors as the other Tier 1 targets. The 32-bit binary is published per release. |
| **Tier 2** | Other Win64 SKUs (server, arm64) | CI is x86_64 only at the Windows runner level; arm64-windows would need separate runners. |
| **Tier 3** | FreeBSD, OpenBSD, NetBSD, DragonFly, 32-bit Linux, others | No automation. What is known to work was checked by hand, as described below. Issues accepted but not blocking. No published binaries. PRs to elevate to Tier 1 welcome. |

The Tier 1 set matches the six-target cross-build matrix in `toolchain.yml` + `ci.yml` + `release.yml`. If a real user need elevates a Tier 2 / Tier 3 platform, follow [Adding a new target](./ci.md#adding-a-new-target).

No CI job covers the BSDs. They were checked by hand on x86-64:

| System | Free Pascal | Result |
|--------|-------------|--------|
| FreeBSD 14.4 | 3.2.3, from packages | `lwpt` works. The unit, integration and end-to-end tests pass, except the ones for `install.sh`, since no FreeBSD download is published, and for shared libraries, which Free Pascal 3.2.3 builds without symbols that a C program needs to link them. |
| OpenBSD 8.0 snapshot | 3.2.4, from packages | `lwpt` works. With a UTF-8 locale the tests pass, except those for `install.sh` and those that need OpenSSL functions that OpenBSD's own LibreSSL lacks or IPv6. So `lwpt` cannot serve a registry over HTTPS or use its own trust anchors or client identity there. IPv6 fails because Free Pascal's `Sockets` unit has the wrong number for it. The 64-bit x86 releases of OpenBSD, unlike its snapshots, have no Free Pascal package. |
| DragonFly 6.4 | 3.2.3, from packages | `lwpt` builds itself and creates and builds a new project, and the process-tree tests pass. It is not reliable: after files are deleted from a directory, Free Pascal's directory listing leaves out files that are still there. Nothing that uses the network works, because its `Sockets` unit leaves the length byte out of a socket address. |
| NetBSD 10.2 | 3.2.2, from packages | `lwpt` compiles but does not work. Free Pascal's `FpPipe` returns no descriptors there, so no child process can be started. Its file status record is also older than the one the C library fills, so the sizes and other fields that `lwpt` reads through a directory are wrong. |

On the systems where the tests run, `LWPT.TestInventory.Test.pas` fails and `lwpt test` ends with an error after the results, because the test inventory declares only the platforms that CI tests.

No CI job covers 32-bit Linux. It was checked by hand with FPC 3.2.2: the source, package, integration and registry end-to-end tests on x86, and the `LWPT.Core`, `init` and registry tests on emulated ARM. All passed, except on x86:

- `LWPT.SHA1.Test.pas` and `LWPT.GitPack.Test.pas` compare with Free Pascal's own `sha1` unit, whose 3.2.2 assembler version gives wrong digests there. `lwpt` does not use that unit.
- `LWPT.TestInventory.Test.pas` fails because the test inventory lists no 32-bit Linux platform. For the same reason `lwpt test` reports each program's result and then ends with an error there.

## TLS backends per platform

Per [ADR-0016](../adr/0016-tls-backend-per-platform.md), [ADR-0024](../adr/0024-openssl-server-tls-accept.md), and [ADR-0033](../adr/0033-schannel-server-tls-accept-on-windows.md), `TransportSecurity.pas` ([`packages/httpclient/source/TransportSecurity.pas`](../../packages/httpclient/source/TransportSecurity.pas)) deliberately selects different backends for peer-verifying clients and certificate-presenting servers:

| Platform | Outbound client | Server accept | Runtime prerequisite |
|----------|-----------------|---------------|----------------------|
| **Windows** | SChannel | SChannel (SSPI + crypt32), built in | None |
| **macOS** | Secure Transport | Secure Transport at the HTTPClient seam; the registry selects Network.framework on macOS 26+ and Secure Transport on macOS 15 and older | None |
| **Linux + other Unix** | OpenSSL, runtime-loaded | OpenSSL 3+, runtime-loaded | Distro's libssl package — see "Linux" below |

`HTTPClient` consumes the blocking `StartTransportSecurity` surface for outbound connections. Per [ADR-0050](../adr/0050-outbound-tls-client-options.md), an overload takes `TTransportSecurityClientOptions`: PEM or DER trust anchors used alone (`tstmAnchorsOnly`) or with the platform store (`tstmSystemAndAnchors`), a PKCS#12 client identity for servers that require one, and an explicit `InsecureSkipVerify` that skips chain and host-name checks and cannot be combined with anchors. The zero-valued record is exactly the option-less path. OpenSSL adds anchors to the context store, Secure Transport evaluates the peer `SecTrust` with the anchors after `kSSLSessionOptionBreakOnServerAuth`, and SChannel uses manual validation with an exclusive-anchor chain engine. Anchor evaluation is offline on every backend: it never fetches an issuer (AIA), OCSP or CRL response, or root update, so a private CA never waits on the network. On Windows and macOS the anchors are evaluated first, and system-plus-anchors falls back to the platform's normal system-store evaluation only when the anchors do not accept the server. OpenSSL, which never fetches, makes one evaluation against a single store holding the default verify paths (system-plus-anchors only) and the anchors. LWPT adds no revocation policy of its own; macOS may still apply revocation information it already holds. Client identities reuse each platform's server importer, so on Windows each connection with an identity owns a persisted CNG key container that it deletes on close, and publishes the bundle's intermediates for its lifetime, and on macOS a temporary keychain. Windows rejects a PKCS#12 bundle with more than one keyed certificate, for servers and clients alike, after deleting every container the import persisted. `ValidateTransportSecurityClientOptions` parses the anchors and opens the identity natively without persisting anything, and HTTPClient runs it before dialing. `TransportSecurityPeerCertificate` returns the peer leaf as DER. `THTTPRequestOptions.TLS` carries the same record and applies it only to hops with the initial URL's scheme, host, and port; other origins get the default client. Fd-owning servers create one `TTransportSecurityServerContext` from caller-supplied PKCS#12 bytes plus a passphrase; the byte input is copied, parsed synchronously, and wiped. The convenience path overload walks every component without following symbolic links or reparse points, retains the validated parent handles until the final file is open, reads through that final handle, then delegates to the byte API. Strict validation is the default: the leaf and bundled chain must be currently valid, the leaf must explicitly support server authentication and must not assert `CA:TRUE` (basic constraints may be absent), every bundled issuer must assert `CA:TRUE`, permit certificate signing when key usage is present, and satisfy its path-length constraint, and every bundled link must have coherent names and signatures. The `issuer-no-certsign` fixture is rejected because its key-usage extension omits `keyCertSign`. This policy validates the supplied identity, not platform system trust. Self-signed development identities require explicit `tsivPermissive` validation.

A client opening a long-lived connection on a **blocking** TCP socket
can call `StartBoundedTransportSecurity(Connection, Socket, Host, Options,
TimeoutMilliseconds)`. The positive timeout starts at that call. The
client switches the socket to nonblocking mode and bounds its TLS waits
until `TransportSecurityClearDeadline(Connection)`. Clear the deadline
after TLS negotiation or keep it through the opening exchange, such as
an HTTP upgrade. The socket must belong exclusively to that connection.
Clearing the deadline, closing the session or failing the handshake
restores blocking mode. A socket timeout raises `ETransportSecurityTimeout`.
Local certificate operations cannot be interrupted by a socket deadline.
The existing `StartTransportSecurity` overloads keep the caller's socket
mode and whole-request deadline. On Unix, interrupted socket calls retry
within the original budget.

Once an established blocking client connection has no session deadline armed
(after `TransportSecurityClearDeadline` or after an unbounded
`StartTransportSecurity`), `TransportSecurityReadBounded(Connection, Buffer,
Length, TimeoutMilliseconds, TimedOut)` bounds one read to a monotonic timeout
(`0` for a nonblocking poll). It drains buffered plaintext and buffered complete
ciphertext records before waiting on the socket, preserves partial TLS record
and session state when `TimedOut` is `True`, distinguishes authenticated peer
close (`0` bytes with `TimedOut = False`) from timeout (`0` bytes with
`TimedOut = True`) and unauthenticated EOF, truncated records, or transport
errors (`ETransportSecurityError`). Negative timeouts and active session
deadlines are rejected on every platform without changing socket mode; Unix also
rejects an already-nonblocking socket without changing its mode, while Windows
WinSock2 exposes no `FIONBIO` query so the caller must supply a blocking socket
as with `StartBoundedTransportSecurity`. Every return path after mode
acquisition restores blocking mode and clears the per-read deadline.

Contexts expose the same byte and path inputs through `Reload`. A replacement is completely parsed and validated before an atomic swap. Each accepted connection retains an immutable reference-counted snapshot, so an old identity remains alive until its last connection closes; a failed reload leaves the current snapshot active. The listener must stop and join all paths that can call `BeginTransportSecurityServer` or `Reload` before closing the context holder; established connections may continue through their retained snapshots. `BeginTransportSecurityServer` gives each connection a capacity-gated read memory BIO and bounded write-side memory BIO pair. Encrypted-input and encrypted-output capacities are independent: each defaults to 64 KiB and is configurable from 17–256 KiB; input also uses a configurable low watermark that defaults to half. `TransportSecurityFeedCiphertext` accepts only the prefix that fits, while `TransportSecurityServerInputFlow` exposes buffered, accepted, and consumed counts plus hysteretic backpressure. `TransportSecurityServerOutputFlow` exposes exact capacity, pending bytes, and remaining bytes across retained output and the BIO. `Active` remains false until the handshake authenticates. The transport feeds receive completions, steps one operation at a time, and drains the retained ciphertext queue before any later protocol operation. Returned ciphertext spans remain stable until consumed, and WANT-write plaintext is retained inside the connection for a nil, zero-length resume call. Reads distinguish peer `close_notify` as `tssPeerClosed`. Graceful close queues `close_notify`; abortive or fatal close discards TLS state. Neither path owns or closes the transport socket. The socket owner **must** start a monotonic handshake deadline after `BeginTransportSecurityServer` and count every socket-read ciphertext byte against its handshake budget before feeding the accepted prefix. Per [ADR-0017](../adr/0017-packages-lwpt-canonical.md), LWPT is the canonical source for this package.

On 64-bit Linux, Android and macOS, loading an identity from a path checks each part of the path with `fstatat` before opening it and compares the two, as [ADR-0024](../adr/0024-openssl-server-tls-accept.md) describes. On the BSDs and 32-bit Linux, Free Pascal's file status record differs from the C library's, so there `openat` alone refuses a link (`O_NOFOLLOW`) or anything but a directory on the way (`O_DIRECTORY`). The opened file is then checked to be a regular one, as everywhere.

### Outbound HTTP resource policy

The general-purpose `HTTPClient` API applies conservative defaults to every
request: a 64 MiB response-body limit, a 64 KiB response-header limit, and a
120-second whole-request deadline. `THTTPRequestOptions` lets an embedding
application select tighter or larger positive bounds without replacing the
default overloads. Fixed-length, chunked, and close-delimited bodies all use
the same body budget. A fixed-length response is accumulated only as bytes
arrive; its remote `Content-Length` is validated before any body allocation,
and negative, overflowing, conflicting, over-limit, or truncated lengths fail
with `EHTTPError`.

The deadline is monotonic and shared by connect, TLS handshake, request send,
response headers, response body, and redirects. It is independent of per-read
idleness, so periodic slow bytes do not reset it. The deadline and an optional
cancellation cover
[socket readiness waits](./packages.md#http-and-tls-clients). System DNS
resolution remains synchronous. If it returns after the deadline, the
request fails immediately before connecting. The
[HTTP client guide](../user/http-client.md) describes every option.

See [TLS peer identity](../adr/0073-tls-peer-identity.md) for how Secure
Transport, OpenSSL and SChannel verify DNS names, IP addresses and pinned
connections.

LWPT's archive fetcher deliberately opts into a 256 MiB body budget and a
300-second deadline because dependency archives are larger and slower than a
typical general-purpose HTTP response. Header limits retain the package
default. HTTP-layer failures are wrapped as `EFetchError` with the requested
URL, preserving install transaction cleanup and diagnostics.

`THTTPRequestOptions.Destination` limits the hosts a request and its redirects
may contact. The guide describes [its fields](../user/http-client.md#limit-where-a-request-may-go).

Whatever the policy, a redirect to another origin leaves out the caller's
credentials, and header text and URLs are checked before the client connects.
The guide has the rules for [redirects](../user/http-client.md#redirects) and
[URLs](../user/http-client.md#use-your-own-url-rules).

The address check parses the host as an address literal, or resolves it once,
into binary addresses. It rewrites IPv4-mapped, IPv4-compatible, and NAT64
well-known-prefix IPv6 spellings to their IPv4 address. It then classifies
the bytes against named blocks from the IANA IPv4 and IPv6 Special-Purpose
Address Registries, plus multicast and reserved space. The client dials
only the addresses that passed, and TLS still verifies the certificate
against the host name. IPv4 and IPv6 follow the same rule
([ADR-0085](../adr/0085-one-http-client.md)). [ADR-0048](../adr/0048-git-host-fetch-trust.md)
lists the blocks and the globally reachable exceptions.

LWPT derives each dependency's policy in `LWPT.FetchPolicy` and applies it to
ref listing (install, `outdated`, `update`), commit-pin reachability and
order proof requests (git smart-HTTP upload-pack,
[ADR-0047](../adr/0047-commit-pins-must-be-reachable.md) and
[ADR-0086](../adr/0086-updates-keep-pins-ahead.md)),
and archive download. Every dependency request requires HTTPS, and every hop
must resolve to a globally reachable address:

| Source | Allowed hosts |
| --- | --- |
| `owner/repo`, `github:` | `github.com`, `codeload.github.com` |
| `gitlab:` | `gitlab.com` |
| `bitbucket:` | `bitbucket.org` |
| `[sources.<name>]` custom host | The hosts named by its `archive` and `git` templates |
| Direct `https://` archive URL | Any host |
| `registry:` | The contact's own host only (each mirror or origin contact URL from `[registries.<alias>]`); registry requests follow no redirects ([ADR-0051](../adr/0051-registry-dependency-sources.md)) |

The address rule has no exception. Private, loopback, link-local, and other
non-globally-reachable destinations are refused for every dependency fetch,
whether the root manifest or a fetched dependency's manifest declares the
source, on the initial request and on every redirect. Self-hosted forges and
archive hosts on private networks are therefore currently unsupported; an
opt-in through user-level configuration is tracked in
[#313](https://github.com/frostney/lwpt/issues/313). A Git-host fetch never leaves its forge's hosts, and a custom-source template
may not use `{ref}` in its host. A refused hop fails the command with one of
these errors:

- `fetch scheme not allowed: <scheme>://<host> (https is required)`
- `fetch host not allowed: <host>`
- `fetch destination not allowed: <host> resolves to <block> address <address>`

### Windows: SChannel clients and SChannel servers

Outbound HTTPS calls into Windows' Security Service Provider Interface (SSPI) directly via the `Windows` unit and the SChannel constants in `TransportSecurity.pas`. Running LWPT as a client therefore has no third-party DLL prerequisite. The Windows archives contain `lwpt.exe` and the [shared documentation set](./ci.md#release-artefact-naming).

Server accept has the same story per [ADR-0033](../adr/0033-schannel-server-tls-accept-on-windows.md): `AcceptSecurityContext` from `secur32.dll` terminates TLS and `crypt32.dll` imports the PKCS#12 identity, both operating-system components. The private key is imported into the invoking user's CNG key-storage provider (`PKCS12_ALWAYS_CNG_KSP | CRYPT_USER_KEYSET`) because SChannel runs server key operations in lsass and cannot use an ephemeral in-process key; each identity snapshot owns its container and deletes it via `NCryptDeleteKey` when its last reference is released. The bundle's intermediates are published into the current user's Intermediate Certification Authorities store for as long as the snapshot lives and withdrawn when it is released, because SChannel builds the outgoing certificate flight from the Windows stores rather than from an in-process one. Each snapshot adds and owns an exact duplicate store entry, so retiring one snapshot cannot withdraw another snapshot's issuer or a user-installed entry. Nothing is ever written to a root store, and the credential is built from the caller's bundle alone rather than from the Windows trust store. A hard kill can leave the snapshot's CNG key container and non-root issuer entries behind; ordinary teardown and reload remove them. On Windows 10 version 1809 / Server 2019 and newer, `SCH_CREDENTIALS` version 5 disables protocols below TLS 1.2 while leaving the ceiling to SChannel, so Windows 11 / Server 2022 and newer can negotiate TLS 1.3. Older supported hosts use `SCHANNEL_CRED` version 4 pinned to TLS 1.2. LWPT no longer import-links, runtime-loads, or requires OpenSSL anywhere on Windows.

#### CI guard

`ci.yml` and `release.yml` each parse the normal and delay PE import directories, reject imported OpenSSL symbol families regardless of the DLL filename, and inspect linker-map/archive inputs for static OpenSSL. Matching happens inside the checker, so a missing or failing `grep` cannot be interpreted as clean. A small PE fixture with a prohibited import is the positive detection canary. The real binary must expose at least one known system import, so a parser regression that returns zero imports also fails. Runtime-loader strings remain allowed because they are not linkage.

### macOS: Secure Transport and Network.framework (no Homebrew dependency)

The `Darwin` client branch of `TransportSecurity.pas` calls into Apple's SecureTransport framework, which is built into every macOS install. No `brew install openssl@3`, no `DYLD_LIBRARY_PATH` shenanigans, no library version pinning. macOS archives contain `lwpt` and the [shared documentation set](./ci.md#release-artefact-naming). They bundle no libraries.

Before upload, both CI and release builds run a detection test and inspect
the staged Intel and Apple silicon executables. The [Mach-O reader](../../.github/ci/release_images.py)
requires the system `libSystem.B.dylib` dependency and rejects direct loads
of `libssl`, `libcrypto` and `OpenSSL`, including framework paths,
versioned names and weak imports.
The archive check repeats this on the bytes inside the package. The check
covers dynamic library load commands. It cannot detect static linkage,
transitive dependencies or libraries opened at runtime.

Darwin implements `TTransportSecurityServerContext` with the public Secure
Transport server API and the same feed/drain state-machine contract used by
the other native backends. The size-bounded PKCS#12 identity is imported into
an isolated 0600 temporary keychain, validated against its bundled private
anchor with Apple's SSL server policy, and retained by immutable connection
snapshots. The import never changes the current user's default keychain or
search list; ordinary abort, close, reload retirement, and context teardown
delete the temporary keychain. A later context creation performs a bounded
scan and recovers an exact same-user regular-file residue only after its owner
PID is definitely dead; links, foreign files, and live-owner files are left
untouched.

The self-hosted registry keeps its Network.framework listener as the default
on macOS 26 and newer. On macOS 15 and older it selects the portable registry
socket listener, which delegates TLS to the HTTPClient Secure Transport server
backend and therefore shares the same request parsing, routing, resource, and
shutdown behavior as Windows and Unix. The selector reads the public runtime
Darwin kernel release returned by `uname`: kernel 24 and older (below 25)
uses Secure Transport, while kernel 25 and newer uses Network.framework. The
dispatch applies only to the registry's HTTPS listener. It does not synthesize a
macOS marketing version, depend on compatibility-sensitive Foundation
reporting, or inspect CPU architecture. On the Secure Transport compatibility
path, initialization accepts only `localhost` or a canonical IPv4 address so
an IPv6 configuration cannot be persisted for a listener that cannot serve
it. Neither Darwin path links or loads OpenSSL.

#### Quarantine workaround

macOS marks downloads from GitHub Releases with the `com.apple.quarantine` extended attribute. On first run, Gatekeeper blocks execution. The fix:

```sh
xattr -d com.apple.quarantine ./lwpt
```

…then run normally. Neither [`quick-start.md`](./quick-start.md) nor the release notes mention it yet.

#### Codesigning policy (v1)

**Not signed.** v1 ships with the quarantine workaround documented. The arguments for and against:

- **Pro:** professional signed binary; no quarantine; Gatekeeper-friendly.
- **Con:** Apple Developer ID ($99/yr), notarisation roundtrip per release (10-30 min CI extension), key management.

The judgement is that the user base in v1 is small enough that the quarantine workaround is acceptable. Revisit when a real user explicitly asks. The workaround is one line; codesigning is a permanent operational obligation.

### Linux: system OpenSSL

Archive, tree and cache verification hash with SHA-256 through the platform's
own facility, and every path produces the same hashes:

- Linux on ARM64 and Unix-not-Darwin on x86-64 use CPU SHA-256 instructions
  when the CPU exposes them (ARM64 SHA2, or x86-64 SHA-NI, SSSE3 and SSE4.1).
  Other CPUs use the portable Pascal implementation.
- macOS uses `CC_SHA256` from CommonCrypto, which is part of libSystem.
- Windows uses the bcrypt (CNG) hash API.

None of them needs a cryptographic library to be installed for hashing.

The `Unix`-and-not-`Darwin` branch of `TransportSecurity.pas` loads the system shared object at runtime via `DynLibs.LoadLibrary` against standard names (`libssl.so.3` / `libcrypto.so.3` and client-compatible fallbacks). The same loaded interface serves outbound clients and the socket-independent memory-BIO server API, but server context construction rejects a runtime older than OpenSSL 3. Users need their distro's libssl package:

- Debian / Ubuntu: `apt install libssl3`
- Fedora / RHEL: `dnf install openssl-libs`
- Alpine: `apk add openssl3-libs`
- Arch: `pacman -S openssl`

The library is almost always already installed (most distros pull it in transitively via `curl`, `git`, `wget`, etc.). When packaging for a specific distro (`.deb`, `.rpm`), declare the libssl package as a runtime dependency. The release archive for Linux is a plain `.tar.gz` of the binary + docs; distro packages are a separate, non-v1 workstream.

If `lwpt install` fails with `HTTPS requires OpenSSL but it could not be loaded`, the distro's libssl package is missing or the binary's `dlopen` could not find it. Install the package; LWPT does not bundle a fallback.

## Watch process lifecycle

[Watch mode](../user/build-system.md#watch-a-project) remains active
without a terminal. A supervisor should send Ctrl-C to the foreground
command and wait for it to exit. A save invalidates the current cycle,
stops new child launches and requests bounded termination of the current
managed trees. The foreground joins workers and the observer before
admitting another cycle. Interrupting the watcher exits with 130.
An unrecoverable observation or cleanup failure ends the invocation.

A supervised `build --watch --run` child is stopped before recompilation.
Its exit code belongs to its cycle. When a launcher exits, remaining
members of its process group or Job Object are stopped. On Unix, LWPT
keeps the terminal for Ctrl-C and gives foreground programs and hooks
end of input when stdin is a terminal. Use the ordinary one-shot commands
for CI and release jobs that require a final pass or fail status.
[ADR-0063](../adr/0063-watch-cycles.md) explains these boundaries.

## Release process

1. **Release PR.** Create `release/<version>` from green `main`. Write the release's upgrade notes, if it has any, to a file outside the repository (`<notes-file>` below, given as its path) as bullet lines without a heading; the template renders a message only when it spans two or more lines. Prepend only the new section, so published sections stay byte-identical: `git-cliff --unreleased --tag <version> --with-tag-message="$(cat <notes-file>)" --prepend CHANGELOG.md` (the `=` form, because the notes start with `-`; omit `--with-tag-message` when there are no notes). Bump `[package].version`, regenerate `source/Version.inc`, validate, and open a draft PR titled `chore(release): <version>`. `cliff.toml` documents the template.
2. **Squash-merge the PR.** The merge commit on `main` must already contain the changelog and version bump. Use the squash message `chore(release): <version>`.
3. **Tag the merge commit.** `git tag -a <version> <sha> -F <notes-file>` on the post-merge `main` commit (no `v` prefix — SemVer 2.0.0 canonical form per [ADR-0009](../adr/0009-source-syntax-and-tag-resolution.md); `v0.1.0` is also accepted by `release.yml` as a courtesy). Pre-release tags use the `0.1.0-rc.1` form (auto-detected by `release.yml` and published as `prerelease: true`). The tag message is the same `<notes-file>` the changelog section was generated from, because a release's upgrade notes are its annotated tag message; a release without notes uses `-m <version>`.
4. **`release.yml` triggers.** Mirrors `ci.yml`'s cross-build matrix exactly
   (same flag set, same toolchain cache key). The publish job then waits at the
   protected `release` environment for explicit approval: the environment
   requires review by `frostney`, and repository admins can bypass it
   (`can_admins_bypass: true`).
5. **GitHub Release published by CI.** After approval, the workflow packages
   each target as `tar.gz` (Unix) / `zip` (Windows), generates a SHA-256
   checksums file, and extracts release notes from the committed `CHANGELOG.md`
   section for the tag. Never create the GitHub Release manually. Archive
   naming:

   ```text
   lwpt-<version>-macos-arm64.tar.gz
   lwpt-<version>-macos-x64.tar.gz
   lwpt-<version>-linux-x64.tar.gz
   lwpt-<version>-linux-arm64.tar.gz
   lwpt-<version>-windows-x64.zip
   lwpt-<version>-windows-x86.zip
   lwpt-<version>-checksums.txt
   ```

6. **Install scripts** at `scripts/install.sh` (Linux/macOS) + `scripts/install.ps1` (Windows) point at the GitHub Releases asset URLs; both download the per-platform archive + checksums file and verify SHA-256 before installing.

7. **Each published download is exercised** on its target, as the
   [compatibility contract](./compatibility.md#installation-platforms-and-release-checks)
   requires. The release run calls
   [`published-downloads.yml`](../../.github/workflows/published-downloads.yml)
   after publishing. For each target in the
   [platform matrix](#platform-tier-matrix) it compares the archive's SHA-256
   with the release checksum file and extracts it to a fresh directory. It
   then checks the executable's target and version, creates a fresh starter
   and installs its dependencies. The programs built by
   `fpc @lwpt.cfg source/hello.pas` and by the extracted CLI's
   `build --no-cache` must match the target and print `hello from hello`. The release is complete only when all six jobs pass.

   To repeat the check for a release that is already out, start the workflow
   with its tag, or run its script on one machine from a checkout:

   ```sh
   gh workflow run published-downloads.yml -f tag=<version>
   python3 .github/ci/published_download.py x86_64-linux <version>
   ```

   On Windows, use `python` and set `LWPT_FPC` if the default compiler
   targets a different architecture.

8. **Move the documented version** to the release, in one pull request. The
   package `version` lines are in [`README.md`](../../README.md), the
   [contributor quick start](./quick-start.md) and the
   [consumer guide](../user/consumer-guide.md), which also names the version in
   its introduction and in its GitHub Actions example. The
   [`cli` guide](../user/cli-package.md) gains the `cli` version that the
   release ships. The
   [registry image](../examples/registry/Dockerfile) names the version and its
   two Linux digests, copied from `lwpt-<version>-checksums.txt`; the
   [registry deployment guide](../user/registry-deployment.md#the-example-image)
   names the same version. The version and digests in the
   [Homebrew formula](https://github.com/frostney/homebrew-tap/blob/main/Formula/lwpt.rb)
   move in that repository. A prerelease leaves all of them unchanged.

There are no hand-built release artefacts. If `ci.yml` is broken at tag time, fix it first (the `ci.yml` push-to-main run validates the same flag set + matrix that `release.yml` uses).

## Hotfix releases

For an urgent CVE in an LWPT-canonical package or in a system TLS backend on Linux:

1. Patch on `main` with the fix + a `*.Test.pas` proving the fix.
2. Cut the patch version with the [release process](#release-process): `release.yml` fails without the changelog section that its PR adds, but it does not check the PR's version bump. Go straight from `1.0.0` to `1.0.1`, with no pre-release.
3. The release notes name the CVE explicitly so downstream users can audit.

TLS on Windows (SChannel, both directions) and macOS (SecureTransport) is updated by the OS vendor. Linux OpenSSL CVE responses belong to the runtime provider; LWPT loads that library but does not ship it.

## Registry service deployment

Registry clients (`registry publish`, mirror `sync` and `verify`, and
registry-backed installs) run on every Tier 1 target. Operating `lwpt registry
serve` as a service is Linux-container-first: [`registry-deployment.md`](../user/registry-deployment.md)
owns the example image, TLS and proxy shapes, secrets, backup and restore,
upgrades, operational limits, and portability assumptions. After each
release, `release.yml` builds that image from the published linux-x64 asset
and runs the container smoke.

## Self-hosted runners (Tier 3 path)

Tier 1 / Tier 2 use GitHub-hosted runners (free for public repos; the platforms above are all supported on hosted runners as of 2025). Promoting a Tier 3 platform (FreeBSD, NetBSD, 32-bit Linux) to Tier 1 requires a self-hosted runner — practical but a permanent operational cost. Not in scope for v1.

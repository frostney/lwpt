# Route FPC compilation through a neutral compiler-driver seam

> **Amended 2026-11-25:** the 30-second probe deadline below is superseded.
> Each probe process now gets the compile's per-process deadline; see
> [the amendment](#amendment--2026-11-25).
>
> **Amended 2026-12-07:** the probe also asks for `-iW -iD`, the compiler's
> build; see [the amendment](#amendment--2026-12-07).

ADR-0022 established `TLWPTBuildRequest`, compiler capabilities, and
`TLWPTBuildResult`, but deliberately left FPC argument construction and output
interpretation in the build and test commands. That split produced two
different FPC argument builders, kept capability matching out of production,
and left FPC-specific failure heuristics in the build scheduler. This ADR
completes the deferred driver workstream from
[issue #43](https://github.com/frostney/lwpt/issues/43).

`TLWPTCompilerDriver` owns six operations: `DefaultTarget`,
`ProbeCapabilities`, `BuildArguments`, `ExecutableName`, `ClassifyFailure`,
and `NormalizeResult`.
`TLWPTFPCCompilerDriver` is the only implementation. Both manifest-target and
test/Windows-hook compilation construct a neutral request, probe and validate
it with `BuildRequestIsCompatible`, then ask the driver for the executable and
arguments. The execution-only invocation options alongside the request select
either the manifest-build or standalone-Pascal-source argument profile plus an
incremental or forced-rebuild policy; they do not add FPC fields to the
versioned request.

Capability discovery is probe-driven for the requested target. When neither
`FPC_TARGET_OS` nor `FPC_TARGET_CPU` is set, request construction obtains its
target from the compiler driver's bare `-iV -iTO -iTP` probe. If only one
environment override is set, the other dimension comes from that default
tuple. Any explicitly overridden dimension remains a strict request: if the
bare tuple does not satisfy the completed request, a second probe supplies
explicit FPC `-P` and `-T` dispatch switches. The successful probe records
whether dispatch was required, and argument construction reuses that
per-target decision rather than comparing the request with LWPT's own
compile-time platform. The default-target result plus requested-target results
and failures are cached for the lifetime of the driver shared by one build or
test invocation. The driver interface requires
implementations to support concurrent worker calls, and the FPC driver's cache
serializes probes and returns defensive capability copies. Publication deliberately
bypasses that cache and repeats the probe, preserving ADR-0020's protection
against a compiler change while a target is building. A missing executable,
missing cross compiler, unexpected target, or incompatible version fails with
a compiler-and-requirement error; there is no fallback.

Every real probe runs in a `TLWPTProcessTree` with a 30-second deadline. A
timeout terminates and reaps the isolated process tree before it becomes a
probe failure, so one stalled compiler cannot hold the shared driver lock
indefinitely.

FPC output normalization produces `TLWPTBuildResult` diagnostics with severity,
message, and source path/line/column when FPC supplies an origin. The caller
retains the original byte-for-byte output for ordered log replay. Failure
classification owns the FPC exit summary and stale-artifact retry heuristic.
`TLWPTCompilerProcess` retains process-tree execution/cancellation
responsibility and now receives the driver-selected executable. Unix
InstantFPC script execution remains outside the driver; Windows hook
compilation uses the ordinary FPC driver path before the compiled script runs.

## Considered Options

- **Move only capability probing and leave both argument builders in place.**
  Rejected because the seam would not own compilation and the two flag sets
  would keep drifting.
- **Defer result normalization.** Rejected because a driver that returns only
  raw text does not implement ADR-0022's normalized-result half.
- **Route lifecycle script execution through the compiler driver.** Rejected:
  the driver compiles Pascal, while InstantFPC cache/execution behavior is a
  script-runner concern.
- **Enumerate installed `ppcross*` binaries.** Rejected because names and
  installation layouts are platform-specific; FPC's own `-P` dispatch is the
  authoritative availability check.

## Consequences

- FPC remains LWPT's implementation compiler and only compiler driver. There
  is no manifest compiler-selection surface, registry, fallback driver, or
  cross-compiler installer.
- FPC capabilities advertise executable and library outputs. Unit output is
  not advertised because FPC's `-o` switch names a program or library artifact,
  not a compiled unit output.
- Native publication fingerprints keep the same serialized inputs and
  compiler executable. The version identity now comes from the target-dispatch
  probe rather than a separate host-only `fpc -iV`; cross builds therefore
  fingerprint the compiler that actually handled their target.
- With both target environment variables unset, the recorded target now comes
  from the compiler's bare probe instead of LWPT's compile-time platform. This
  preserves the pre-driver rule that a bare compile produces the installed
  compiler's default target. On native toolchains where those tuples coincide,
  as they do for the currently supported native compiler layouts, the
  publication fingerprint remains unchanged; split host/compiler layouts now
  record the tuple that actually produces the artifact.
- `FPC_TARGET_OS` participates in FPC dispatch through `-T` when the bare
  compiler probe cannot satisfy it instead of changing fingerprint metadata
  alone.
- Configuration-fragment handling remains intentionally different at the
  invocation-option level: builds pass `@lwpt.cfg`, while test and Windows hook
  compilation expand it for cross-platform response-file compatibility. The
  FPC driver owns both translations.

## Amendment — 2026-11-25

The fixed 30-second probe deadline is withdrawn. A probe is a compiler process
like a compile and runs under the same machine load. On a heavily loaded
development machine a healthy `-iV -iTO -iTP` probe exceeded 30 seconds, and
the build failed before it compiled anything, while the compile itself would
have had 30 minutes. Every driver's probe process now gets the compile's
per-process deadline: 30 minutes by default, or `LWPT_COMPILER_TIMEOUT_MS`
when set. The deadline still limits each process separately. A timed-out
probe counts as a failed probe with the consequences any failed probe has.
Default-target discovery and a dispatched probe fail the request. A bare
probe that validates a concrete target, whether requested or the default
target refreshed before compiling or publishing, falls through to the
dispatched probe. The probe work timed under the driver's probe lock is
therefore at most two deadlines; terminating and reaping the timed-out process
tree, and draining its pipe, come on top. Because a probe can now run far
longer, its retained output is capped at the shared 16 MiB capture budget, and
output past it fails the probe. The longer deadline mitigates the stalls;
their cause is not established and is tracked in
[#440](https://github.com/frostney/lwpt/issues/440).

## Amendment — 2026-12-07

The probe also asks for `-iW` and `-iD`: the full version with its build
suffix, and the date the compiler was built. `-iV` names only the release, so
two builds of one release, such as 3.2.4-rc2+1 and 3.2.4-rc2+3, gave the same
answer, and a shim that moved to the newer build behind the same command name
reused results the older one compiled. The two fields arrive in the same
process as the others and become the capabilities' build identity, which the
build and test cache fingerprints and the publication fingerprint include and
which publication compares with the identity probed before compiling. The
version identity stays `-iV`, because version constraints match it. A compiler
or wrapper that answers only the first three fields still probes, with an
empty build identity; a fourth field counts only when it starts with the `-iV`
version, as FPC's full version does, so a notice such a wrapper prints after
its answers never becomes a build identity. The build identity is not part of
any versioned request or capabilities document. FPC 3.0.4 and 3.2.2 both
answer `-iW` and `-iD` (`compiler/options.pas`); a stock release has an empty
`minorpatch`, so its `-iW` is the same as its `-iV`.

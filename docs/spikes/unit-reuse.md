# Can a private FPC build reuse verified units?

## Executive Summary

- A clean build and a build with restored units produced the same failing program after an edit that kept the original timestamp.
- The larger example saved time, but the smaller one usually ran faster from an empty directory.
- This [experiment for #399](https://github.com/frostney/lwpt/issues/399) runs only in the test suite. [ADR-0065](../adr/0065-private-fpc-unit-reuse.md) describes the implementation used by `build` and `test`.

## What to run

From a bootstrapped checkout with a working FPC toolchain, run
`./build/lwpt test tests/integration/UnitReuse.Test.pas`. The test makes
a project in scratch space. One branch of the program calls a function
through an intermediate unit. The other reads an include. Change the
function, restore its timestamp and run both builds. A stale program
would succeed. Both new executables exit 17. Changing only an include
inside that function recompiles both its unit and the intermediate unit.
Editing the independent branch's include leaves the first branch reusable.

The suite also exercises different flags and response files, missing and
corrupt objects, refusal under a zero-byte budget, an unexplained
compiler read, and one simulated internal
compiler error. The timing samples below are separate from the suite.
A timing threshold would make a busy runner decide correctness.

## How the experiment works

1. Use a fixed checkout, working directory, environment and host compiler.
   Produce the dependency graph for one program. Record the driver and
   backend bytes, compiler and target identification, ordered flags,
   profile, environment, configuration, file paths and resolution edges.
   Keep the index in memory. No environment values go into a shared key
   file. Hash source and include contents separately. A directly selected
   backend supplies both executable identities. Only the driver uses
   `-PB` to identify a separate backend.
2. Compile into a fresh private directory with `-vu -vt`. Check the
   compiler's observed local files against the graph. Record external
   configuration and unit reads for rechecking. Require actual external
   unit reads. Only an unsuccessful configuration search may record a
   missing file. Require a pair for every resolved local unit, including
   units absent from the output listing. Admit a successful seed
   only when its inputs still agree. Save complete `.ppu` and `.o` pairs
   in a disposable instance of the existing immutable object store.
   A constant-only unit can produce no object file. Reject that seed.
3. Recompute the graph. If an identity check fails, compile from empty.
   Otherwise invalidate changed inputs and all their reverse dependencies.
   Copy the remaining verified pairs into a new private `-FU` directory.
   The compiler can overwrite those copies without touching the store.
   If a required object is missing or damaged, use a separate empty
   directory for the entire compilation.
4. Skip admission and restoration for a forced rebuild (direct `-B` or
   an active response-file `-B`), a clean run or a disabled cache.
   Retry only a reported internal compiler error or internal exception
   after restoration, exactly once in an empty directory. Never add a
   warm result or a failed attempt to the seed. Run the program even when
   it reused units.

## What the timing control changed

Two local measurements on ARM64 macOS used FPC 3.2.2 and two existing test programs.
Every trial edited one implementation, preserved its timestamp and used
new output directories. Each block ran all three modes. The six possible
orders were balanced. The plain control ran the compiler from empty
without compiler tracing or graph construction. The second empty build
paid for both. The warm build also paid for checking and copying units.
Times include planning where applicable, compilation and program execution.
The initial seed is outside these repeated-edit samples. The table shows
the second measurement, after requiring every unit pair and every positive
compiler read to have verifiable contents.

| Compiled sources in a clean run | Trials | Pairs restored | Plain median | Traced empty median | Warm median | Warm wins against plain |
| --- | --- | --- | --- | --- | --- | --- |
| 4 | 12 | 2 | 1,062 ms | 1,350 ms | 1,222 ms | 2 of 12 |
| 23 | 6 | 21 | 4,584 ms | 4,953 ms | 4,029 ms | 6 of 6 |

Comparing each warm build with its own plain control, the median cost was
177 ms on the small program and the median saving was 556 ms on the larger
one. The earlier measurement showed a 73 ms cost and a 515 ms saving,
respectively. Comparing only against traced compilations would have made both look
faster. The two programs cannot establish a general size threshold.
A separate edit replaced the small program's clock implementation with
a constant result. Its elapsed-time assertion failed in both builds with
exit status 1.

## What remains open

The experiment assumes a stable, trusted workspace between checks. It uses
a controlled compiler invocation and FPC's diagnostic text. It cannot
establish complete input coverage for arbitrary flags, compiler versions,
files that appear during a build, generated inputs or external tools.
It shares no state across test programs or live processes.

A production design would need a durable, bounded index, coordinated
publication and eviction, recovery through `lwpt repair`, and evidence
from concurrent Windows and Unix builds. Compare that design with both
clean compilation and FPC's own incremental build before exposing it.
The current [build cache](../adr/0037-verified-build-result-cache.md) and test
execution rules stay in force.

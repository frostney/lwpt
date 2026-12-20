# Reuse compiled FPC units after an edit

## Executive Summary

- The verified executable remains the first choice. On a miss, FPC can start
  with private copies of previously compiled units.
- Content changes remove a unit even if the source timestamp stays fixed.
  FPC checks interface compatibility and recompiles affected callers.
- Every test program still runs. Programs with compatible compiler inputs
  can share the work of compiling a common unit during a run.

## Status

Implemented for [#399](https://github.com/frostney/lwpt/issues/399).
Extends the [build](0037-verified-build-result-cache.md) and
[test](0041-verified-test-executable-cache.md) result caches.

## Context

A single implementation edit used to discard the compiler's work for the
entire program. Keeping a writable compiler directory across builds would
give concurrent compilers access to incomplete files. Relying on the
modification time also misses edits made by generators, checkouts or editors
that preserve timestamps. The [initial experiment](../spikes/unit-reuse.md)
tested both native incremental compilation and isolated copies.

## Decision

1. Capture the unit inventory during the same file reads that identify the
   complete result. Advance the executable cache fingerprint to version 7.
   Older objects are disposable. Separate unit sets by project
   location, build entry or compatible test group, compiler executable and
   reported build, target, options, environment, search paths and source
   names. The program directory counts as a search path. A change to a
   dependency tree or a non-source input such as an include starts a new set.
   Include the ordered, expanded search options. A declared compiler input
   always contributes its digest, including one with a Pascal extension.
   Bind expanded search options to complete executable hits and publication
   too. A single directory can serve multiple search kinds. Include options
   in conditional branches whose symbols a wrapper can define. Include
   the candidates and resolved content of explicit unit and include paths,
   even when they fall outside the inventoried directories.
2. Observe FPC's actual inputs with `-vt` when producing a set. Record the
   backend, configuration files, missing configuration probes, includes
   and external PPUs. Test compiles read a private configuration copy.
   Check its digest against the original and record the original path.
   Check these inputs again before restoration. Record the
   selected source of each compiled unit by path. The checkout and an
   installed copy can have the same filename.
3. Store the index, PPUs and their objects as one verified artifact in
   `build-results`. A constant-only unit can have no object. Each writer
   constructs a complete object before publishing its reference. Concurrent
   writers may replace one another's reference. A reader verifies the
   selected object and never assembles parts from different publications.
   [Cache budgets and repair](0040-bounded-shared-cache-lifecycle.md) apply.
4. Unpack into scratch space. Check the inventory, input digests and files
   before moving any unit into an empty, session-private `-FU` directory.
   Withhold both files of each changed source. FPC checks the remaining
   PPUs against the interfaces it loads. The compiler can change its own
   copies freely. A partial restore must be discarded before compilation.
5. Within a test invocation, let one program extend a compatible set at a
   time. Only sources FPC has checked since the last change count as
   covered. A complete source trace lets covered programs verify their
   copies and link in parallel. A configured compiler command keeps each
   program's identity because it can choose options based on its operand.
   The result cache
   still checks each test executable independently and each selected test
   still executes.
6. Retry a warm compiler internal error once from an empty directory.
   Preserve driver diagnostics even when the filename starts with a trace
   prefix. An ordinary compiler error gets no retry. Publish a build set only after
   the entry passes its publication checks. Test compilation must succeed
   and its inputs must still agree before admitting a set. Discard failed
   compiler output, including any executable from a failed link or wrapper.
   If adding the file trace exceeds the compiler's output
   limit, start again from empty units without tracing. The normal output
   limit still applies. An input or compiler change across a retry cancels
   publication.

## Consequences

- No shared directory becomes writable compiler output. Missing, damaged,
  over-budget or unrecognised sets fall back to ordinary compilation.
  `--no-cache`, `build --clean`, forced rebuilds and FPC release-unit
  mode (`-Ur`) skip restoration.
- A native incremental build can still be faster. The cost of verifying and
  copying units can exceed compilation time in very small programs.
  `--verbose` shows the restored count and FPC's actual compilations.
- This implementation is specific to FPC. Custom drivers and target-specific
  generated unit views keep their existing behaviour. Explicit unit or include paths,
  custom diagnostic verbosity, an incomplete read trace, unsupported compiler
  output, more than 500 units or an index over 2 MiB can prevent reuse.
- The index contains local paths. It is disposable per-user cache state.
  Unit sets do not travel with the project or its published packages.

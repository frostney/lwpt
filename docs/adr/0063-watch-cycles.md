# Run a new build or test cycle after a save

## Executive Summary

- [Watch mode](../user/build-system.md#watch-a-project) runs a build or test immediately and repeats it when inputs change.
- Only the foreground starts commands. The observer can cancel obsolete work and must exit before the next cycle.
- Builds can narrow a known change. Tests rerun the original selection because runtime inputs can extend beyond compiler reads.

## Status

Implemented for [#214](https://github.com/frostney/lwpt/issues/214).
The [impact decision](./0061-affected-targets.md) sets the boundary
between compiler dependencies and test execution.

## Context

A save can replace a file atomically and preserve its modification time.
It can arrive during a compile, a hook, a test, a running program, or the
transition to idle. A fast compiler cache helps only after we have a
reason to run the command again. Starting a second build while the first
can still publish would make the public result depend on timing.

## Decision

1. Snapshot the selected inputs by path and content. Include project
   configuration, discovered source and search paths and project files
   that a test can open at runtime. Exclude generated state. Use portable
   polling, with a delay that grows with scan time, and wait for a quiet
   interval after a change. Follow linked compiler input directories once
   per physical identity. Keep explicit path candidates in the snapshot
   even after deletion so restoring a missing input can restart a build.
   Include adjacent lookups with inferred extensions. Use the command's
   active hooks and the ordinary glob matcher. Recheck discovery eligibility
   on each scan, including when no test is currently selected.
2. Let the one-shot command own its scheduler, worker budget, hooks,
   sessions, cache decisions and publication. An observer may invalidate
   a cycle and stop its registered child trees. It cannot start a command.
   Close admission to new children before sweeping existing ones. Use the
   same guard at the final executable replacement and cache reference write.
   Wait for output locks and prepare objects outside that guard. Cancellation
   while waiting leaves the previous executable and reference in place.
   Disable cache reuse on a failed trace or an explicit file path in a
   reference. The ordinary fingerprint can omit those paths. A deleted
   external include must cause a compile failure even after a cache hit.
3. Join the foreground work and the observer before selecting a replacement.
   Compare with the pre-run baseline again. A save during cleanup must
   reach the next cycle. A cancellation followed by a reversion still
   needs a replacement because the previous command may never have finished.
4. Use the previous graph to narrow a build when its impact is known.
   Preserve entry prerequisites. Re-read configuration and rediscover
   the original selectors every cycle. Repeat the whole selection after
   cancellation, a failed build, failed discovery or uncertain impact.
   Check each build and test graph against observations on both sides of
   discovery. Trace again after a generator runs, before admitting a compile.
   If the generator exposed new inputs, verify the expanded graph and the
   old inputs before extending the baseline. Reconsider cache use as well.
   Generated inputs and a compiler default that differs from the traced
   host target require the original selection.
5. Run every selected test on each relevant change. A program can inspect
   another test's source or read a guide without importing either of them.
   The compiler graph cannot rule that out. Keep executable reuse separate
   from execution. A narrower runtime contract would need independent
   evidence that it retains failing tests.
6. Stop a running program before rebuilding. Launch only after a successful
   publication. A compile failure leaves the last published file in place
   and the program stopped. Its next launch requires a successful build.
   Stop any helpers left behind by a successful launcher. On Unix keep
   the terminal with the watcher and give its foreground children end
   of input in place of terminal stdin. This lets Ctrl-C reach the
   watcher even if a program ignores it.

## Consequences

The implementation works through pipes on every supported host. It does
not require filesystem notifications or an interactive terminal. Scanning
cost grows with the bytes in scope. Keep generated data and large unrelated
trees out of the watched inputs. Files outside the declared roots and
changes that leave no difference between polls need an explicit rerun.
A one-shot build and full test run remain the release checks.

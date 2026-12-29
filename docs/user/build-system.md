# Build system

The contract LWPT's build system satisfies, the self-host pattern that makes `lwpt` build `lwpt`, the bootstrap that breaks the chicken-and-egg, and the `[build]` manifest shape that downstream consumers use.

## Executive Summary

- **The contract:** single entry point from repo root (`./build/lwpt build`), a development build of every entry without `default = false` by default, named build entries as positional args, `--mode dev` (default) / `--mode release`, verified reusable results by default, `--clean` and `--no-cache` controls, and one public `build/` output directory.
- **Self-host.** LWPT's own `lwpt.toml` declares `lwpt` as a `[build]` entry; `lwpt build` rebuilds the binary that just ran. See [ADR-0005](../adr/0005-self-host-build.md).
- **Bootstrap once per fresh clone.** `scripts/bootstrap.pas` (via `bootstrap.sh` / `bootstrap.bat`) produces the first `build/lwpt`. The script's `fpc` flags must stay in sync with the dev translation in `TLWPTFPCCompilerDriver.BuildArguments`.
- **Compiler output is invocation-private.** FPC executables and intermediates
  first land under the resolved project-owned build-session root. A completed
  executable is
  atomically published to its manifest `output` only after its declared inputs
  are revalidated.
- **Completed builds are reused by verified identity.** A compiler-neutral
  fingerprint selects immutable result manifests and artifact objects below
  the per-user cache root. Every hit re-hashes the artifact before placing it
  in a private session; `--no-cache` bypasses both lookup and storage, while
  `--clean` forces compilation for that invocation.
- **Compiler-default target unless the build entry selects one.** An optional
  build-entry `target` table carries OS, architecture, ABI, and environment
  independently from the compiler profile. Omission uses the driver's first
  advertised target; explicit tuples are probed unchanged and never fall back.
- **Compiler-neutral request first.** Build and test select a root-owned named
  compiler profile, validate a versioned request against on-demand compiler
  capabilities, and normalize the result through the selected driver. FPC is
  the implicit built-in fallback; Delphi, Blaise, and Lakon are explicit
  built-in profiles; external drivers exchange canonical TOML over short-lived
  child processes.
  Unsupported combinations are hard errors, with no compiler or target
  fallback. See ADR-0029 and ADR-0030.
- **Compiler processes are bounded duplex operations.** A shared runner writes
  request stdin while draining stdout and stderr, retains at most 16 MiB from
  each stream and discards later bytes while drainage continues, owns the
  complete process tree, and terminates it on timeout or capture failure.
  Stdin pumping and writer cleanup remain deadline-bounded when an escaped
  descendant retains the pipe.
  Every compiler process, compile or capability probe, gets the same
  per-process deadline: 30 minutes by default; `LWPT_COMPILER_TIMEOUT_MS` sets
  a positive millisecond override for unusually short or long toolchains.
  Probes have no separate, shorter deadline for a loaded machine to reach
  before the compile's.
- **Dependency-aware parallel builds.** Independent ready build entries run in
  parallel by default, bounded by `--jobs=<n>` and the machine-wide
  `LWPT.WorkerBudget`. `--jobs=1` is the sequential escape hatch. See
  [ADR-0023](../adr/0023-parallel-build-target-scheduler.md).
- **Generator hooks** are declared in `[prebuild]` / `[postbuild]` / `[pretest]` per [ADR-0011](../adr/0011-build-lifecycle-hooks.md). Each entry directly executes its declared `command` and ordered `args`; paired literal/glob `inputs` and `output` apply shared strict staleness evaluation by modification time and by the content recorded at the last successful run. The earlier `[generated]` shape is no longer parsed.

## Inspect a project before setup

From the project root, run `lwpt run` to see named tasks and aliases.
For tasks launched through InstantFPC the listing also shows the script
filename when it is the first argument. Other arguments stay private.

```sh
lwpt build --list
lwpt build --list app --json
lwpt test --list
lwpt test --list 'tests/unit/*.Test.pas' --json
```

These queries read the current manifest. Test selection also scans the
filesystem. They work before installation, without a compiler, cache,
build session or project hooks. A listing cannot validate a compiler,
confirm a source will compile or predict what a hook might generate.

`--json` writes one `lwpt.selection` object, version 1, to stdout. The
`kind` identifies these two forms.

- `build` includes `prebuild`, `postbuild` and `entries` in manifest order.
  Each entry shows its name, source, kind (`program` or `library`), declared
  output base, compiler profile, target, hook names and direct dependencies. Entries selected only as
  prerequisites have `requested: false`. Output suffixes, library
  names and defaults can depend on the compiler and remain unresolved. An unresolved
  `compilerProfile` or `target` is `null`. An explicit target is an object
  with `os`, `architecture`, `abi` and `environment` strings. An empty
  ABI or environment means that qualifier is unspecified.
- `test` includes `pretest`, `postbuild` (the `[test.postbuild]` commands),
  `posttest`, the full `discovered` count and
  the selected `programs` as unique project-relative paths. An empty
  unfiltered project returns an empty array. Use `test --inventory` to
  compile the programs and inspect registered suites and cases.

Use `--list` with positional selectors and optional `--json` only.
Unknown targets, dependency cycles, unmatched selectors, a `programs` glob in
`[test.postbuild]` that matches no program and incompatible options fail with diagnostics on stderr and leave stdout empty.

## Start longer tests early

To give long tests priority, use the paths in `programs` from
`lwpt test --list --json`. Decode each JSON string to preserve the exact
filename. For example, run the whole suite with two long tests first
in the queue.

```sh
lwpt test --bail=0 --priority tests/Database.Test.pas --priority tests/Import.Test.pas
```

Each `--priority` names one selected path, relative to the project with
forward slashes. For a path that starts with a dash, attach the value to
the option with `--priority="$path"`. The first occurrence wins. Unknown
paths are ignored.
Workers claim the other tests in the usual sorted order. Compilation and
worker availability can change when each executable starts. A priority never
adds or drops a test, and the final summary and JSON report keep their
normal order. A single worker, a positive bail threshold and `--inventory`
ignore priorities. Use `--list` separately.

## Trace units and includes

When one target finds the wrong copy of a unit, start with its name.
The second command also inspects a test selection. The third accepts a
Pascal source file even in a directory without a manifest.

```sh
lwpt deps app
lwpt deps app 'tests/*.Test.pas' --json
lwpt deps src/main.lpr --define TRACING
```

The text report lists paths for each target. A `?` marks a name the local
search did not resolve. An RTL unit such as `SysUtils` often appears here.
A `!` explains uncertainty, for example a missing generated include. Run
your normal build to generate inputs, then repeat the query. The query
itself never installs packages, runs hooks or launches the compiler.

For generated paths, the first matching project directory in `units`
wins, followed by installed packages. With `units = ["one", "two"]`,
put the program outside both and look for `one/Greeting.pas` and
`one/choice.inc` when both directories supply those names. A generated
[response file](../adr/0068-compiler-search-order.md) lists the paths
in reverse because FPC prepends each one. Pass `@lwpt.cfg` directly.
Pasting its lines onto the command line changes the search order.
Both `lwpt build` and `lwpt test` keep response-file order for hand-written
configs too. Keep the forwarding directory last so FPC searches it first.
An explicit `-Fu` or `-Fi` option, including a path in `LWPT_FPC_UNIT_PATHS`,
can override the generated list. Keep overrides consistent across build
and test. A wildcard follows FPC's filesystem enumeration, which can
vary across checkouts. In a response file, a wildcard skips directories
FPC has already seen. Avoid overlapping wildcards and explicit roots.
List each directory separately to pin the order.
If frozen verification reports a stale response file,
[restore the compiler search paths](./consumer-guide.md#restore-the-compiler-search-paths).

Use `--json` to diagnose shadowing. In the single `lwpt.deps` version 1
object, find the entry in `targets` and look up the unit in `references`.
Each reference records the source in `from`, its one-based `line`, the
requested `name` and the selected `path`, or `null` for an unresolved
name. Read `searched` in order. If `src` precedes `vendor` there, adding
`src/Clock.pp` can change a reference currently resolved to
`vendor/Clock.pas`. Follow the same edges backwards to trace a chain.
The sorted `files` list contains the root and all resolved source files.
Paths are relative to the working directory where possible.

The default includes both sides of Pascal conditionals. Repeat `--define`
to select known `IFDEF` and `IFNDEF` arms. Unknown symbols and complex
conditions keep both arms. An include can change definitions, so later
guards can widen again. The option applies to source inspection only.
Check `target.assumed` for a host default and `uncertainties` for search
inputs the query cannot reproduce. An include that opens or continues a
`uses` clause can hide names across that boundary. The query flags these
fragments and limits a single name to 256 conditional alternatives.
Runtime files, system compiler
configuration and precompiled units can change what a build or test
actually reads. Keep running the full checks. See
[ADR-0060](../adr/0060-source-dependencies.md) for the contract.

## Inspect the impact of a change

**Before upgrading**, rename any existing `[affected]` task and update its
callers. Use a name such as `[check-changes]`. The new command reserves
every spelling of that name, including `[Affected]`, when any command
loads the manifest.

`lwpt affected` reports which programs may read a changed source file
and which targets to run. Without selectors it inspects the entries of a
plain `lwpt build` and runnable tests. Give it the same build names, test selectors or
explicit files as `lwpt deps` to limit the question.

```sh
lwpt affected --changed src/Parser.pas --changed src/flags.inc
lwpt affected app --added src/Parser.Unix.pas --deleted src/old.pp
lwpt affected --renamed src/Old.pas=src/New.pas --extra-inputs 'docs/**'
lwpt affected --base main --head HEAD --json
printf 'M\tsrc/Parser.pas\nR\ta.inc\tb.inc\n' | lwpt affected --stdin --json
```

Repeat path options as needed. Use paths relative to the project directory.
With `--stdin`, pass one path per line or a tab-separated record. Start
with `M`, `A` or `D` and one path, or `R` followed by the old and new paths.
Use the latter form when an old path contains `=`. Empty input reports
no changes. An extra input glob selects the whole scope on a match.

Use `--base` separately from explicit changes. It compares a local Git
revision with staged, unstaged and non-ignored untracked files under the
project. Add `--head` to require that exact clean checkout. Missing
history, a changed submodule or a mismatched checkout keeps the full
scope. Even an empty Git diff can require the full run if a source lies
outside the project or a failed trace leaves its inputs unknown. For
ignored or generated files, supply explicit changes instead.

The JSON `readers` list identifies possible compiler reads. The `targets`
list includes dependent builds and every selected test on a change.
A test can open a source file, fixture or manual at runtime. Inspect
`fallback` for the reason a query widened to the whole selection. Use
the report to investigate a change and keep the full verification run.
See [ADR-0061](../adr/0061-affected-targets.md) for fields and limits.

## Time test programs

Set `LWPT_TIMING_TESTS=1` to print a `TIMING test` line when each started
program finishes. For example, run `LWPT_TIMING_TESTS=1 lwpt test --jobs=4`.
Each line gives milliseconds and the program path.

| Field | Interval |
| --- | --- |
| `worker_ms` | Acquiring worker capacity, including any reacquisition |
| `unit_wait_ms` | Waiting for a turn in the shared unit group |
| `compiler_ms` | Running the compiler, including a retry. Zero on a complete cache hit |
| `execute_ms` | Running the [`[test.postbuild]`](../contributor/testing.md#change-a-test-program-before-its-run) commands and the test executable, including children they wait for |
| `elapsed_ms` | From the worker claiming the program to reporting its result |

The remaining time includes setup, cache lookup, waiting for another process
to build the same program, artifact handling and reporting delay. Queue time
before a worker claims a program falls outside these intervals. Programs can
run together, so their durations overlap. Use the group's elapsed time to
compare wall clocks.

With timing enabled, a worker that fails to stop a child reports its error
and final timing together when the child process runner returns. A job
timeout can leave that program without a final line. Inventory and test
report formats stay the same.

## Save test results

Run `lwpt test --report build/results.json --bail=0` to record the complete
queue. Selectors, `--jobs`, `--bail`, `--no-cache` and output options work as
usual. The report is separate from terminal output. Use `--list` and
`--inventory` in separate invocations. Keep the report under `build/`
or another directory outside compiler inputs. A file in a unit directory can
force recompilation on the next run. Publishing it there during a concurrent
run can also invalidate that run's input snapshot.

Read the command status first. A posttest hook can fail after every test
passed. Inspect `commandError` and the terminal diagnostic in that case.
When inputs changed, run the whole selection again. For an ordinary test
failure, pass each ordinary path in `failedPaths` as a separate argument to
`lwpt test`. Selectors interpret glob characters and reject some names,
including parent directory components. Check the selection with `--list`.
If a path contains a glob or cannot be selected literally, repeat the
original selection. A cancelled or unstarted program still needs a run.

For example, a run stopped by a program returning 17 can produce this file.

```json
{
  "schema": "lwpt.test-report",
  "version": 1,
  "session": "s-example",
  "status": "failed",
  "exitCode": 1,
  "commandError": null,
  "voidedInput": null,
  "jobs": [
    {"path":"src/A.Test.pas","status":"run-failed","exitCode":17,"log":".lwpt/sessions/s-example/logs/A.log"},
    {"path":"src/B.Test.pas","status":"cancelled","exitCode":null,"log":null}
  ],
  "failedPaths": ["src/A.Test.pas"]
}
```

- `status` is `passed`, `failed` or `void`. `exitCode` is the command result.
  `voidedInput` names the input that invalidated a run, otherwise it is null.
  Unix names keep literal backslashes. For a name with invalid UTF-8, the
  diagnostic spells non-printable bytes and backslashes as `\xhh`.
  `commandError` identifies a failed phase such as `manifest`, `selection`,
  `pretest`, `inventory` or `posttest`. It is null for ordinary test failures.
  `session` is null if execution stopped before session creation.
- `jobs` follows discovery order. Each entry has a project-relative path,
  status, process result when available and the retained log path, if any.
  A relative log path starts at the project root. Relocated sessions can
  supply an absolute path. A missing process result is null. An executable
  that exits zero but omits a required inventory record still fails its job.
  Job states are `not-run`, `passed`, `compile-failed`, `run-failed`,
  `timed-out`, `cancelled`, `worker-error` and `void`. The report omits test
  output. A program past the project's
  [time limit](../contributor/testing.md#limit-a-test-program) is `timed-out`
  and has no process result. One that failed the check for leftover temporary
  files is `run-failed` with exit code 0. Later versions can add states: treat
  an unknown one as a failure.
- `failedPaths` contains only compilation and execution failures, time-outs
  included. It is empty when the run is void. An empty list alone never proves
  success.

Choose a new file or an unchanged report written by this version. Keep
reports outside toolkit state, including redirected package, archive,
temporary and session directories, the lockfile and compiler response file.
LWPT publishes a single UTF-8 document atomically after the run, including handled
setup failures. Invalid arguments and destination errors can leave an old
report in place. Use a fresh path per invocation when collecting CI artifacts.

## The contract

Every project on this stack satisfies the build-system contract from `native-nostalgia-stack`:

| Contract item | How LWPT satisfies it |
| --- | --- |
| Single entry point from repo root | `./build/lwpt build` |
| Default development build | `lwpt build` selects all entries without `default = false` in dev mode and can reuse verified results or compiled FPC units. |
| Named build entries as positional args | `lwpt build cli` builds only `cli`; multiple entries are selected by passing more positionals |
| Bounded parallelism | Ready entries overlap by default; `--jobs=<n>` sets the invocation ceiling and the machine worker budget may lower it |
| Dev / prod distinction | `--mode dev` (default) / `--mode release` |
| Clean selection | `--clean` flag; combined: `lwpt build --clean cli` forces a full compile in fresh private staging |
| Cache bypass | `--no-cache` forces compilation without reading or writing reusable results or unit sets |
| Single public output directory | Completed binaries land at the selected entry's `output`, conventionally under `build/`; compiler intermediates remain session-private |

### Build output

Routine `lwpt build` output names the selected entries and the exact `dev` or
`release` mode, then reports each entry through `START`, `PASS`, `FAIL`, or
`SKIP`. A passing entry names its published output, long-running work emits a
bounded heartbeat naming active or queued entries, and the command finishes
with a deterministic `RESULT PASS` or `RESULT FAIL` count line.

`--verbose` adds execution diagnostics: the session identifier and path,
worker allocation, successful log references, elapsed timings, cache and
compiler details, and captured output from successful compiler processes.
Failures always replay their actionable compiler diagnostics and name the
retained entry log, so diagnosing a failed routine build does not require a
second verbose run. When Free Pascal cannot link a program, the error shows
the linker's own message, or the first and last 10 lines of a long one. Cache
wait progress remains visible in routine output but omits fingerprints, process
identities, and producer descriptions unless verbose. `--silent` retains the
shared one-result-line contract described by `lwpt build --help`.

## Build and run

Use `--run` to launch one host executable as soon as a build succeeds.

```bash
lwpt build --list
lwpt build server --run -- --port 8080
lwpt run build server --run -- --help
```

Name one build entry. You can omit its name when exactly one entry is without
`default = false`; its prerequisites do not count. Names must identify a single entry even when case is ignored.
LWPT checks explicit targets before setup. When a compiler needs a generated
wrapper, LWPT lets its prerequisites and setup run before probing the actual
target. Only host executables with no extra ABI or environment requirement
can run. LWPT rejects units, packages and libraries before compiling the
selected entry. Place the program header before any included text and
outside conditional directives so LWPT can determine the program kind
before compiling. The compiler checks headerless programs. Only the selected entry
starts, after publication and all
required hooks. A failed build leaves any older executable unlaunched.
If another build replaces the output before launch, rerun the command.

Put the program's arguments after `--`. The example's `--help` reaches
the server. The program runs from the project root with the inherited
environment and terminal streams. LWPT returns its exit code. For
noninteractive runs, `--silent` suppresses successful output and replays
bounded diagnostics on failure. The `run build` alias accepts the same
arguments and keeps ordinary task lookup intact.

## Watch a project

Run the first cycle immediately and wait for edits, even through a pipe.

```sh
lwpt build app --watch
lwpt build app --watch --run -- --port 8080
lwpt test tests --watch --jobs 4 --bail=0
lwpt test --watch --silent --report build/latest.json
```

Replace `app` and `tests` with your entry and selectors. Leave them out
to watch the whole command. Use `--list` or `--inventory` separately.
The ordinary cache, job, mode, clean, bail and verbosity settings apply
to each cycle where the command supports them. Watch skips the result
cache when tracing fails or a source reference names an explicit path
such as `{$I ../../shared/version.inc}`. These files can lie outside
the directories in a one-shot fingerprint. Use `--verbose` to see this
decision.

**On a save.** LWPT compares file content, so replacing a file with the
same timestamp still works. A burst of edits settles for 160 ms. The
observer normally waits 400 ms between scans and up to 1.6 seconds for
more expensive scans. These are implementation defaults. A file changed
and restored between scans can go unnoticed.

- A build uses the [impact graph](#inspect-the-impact-of-a-change) to
  select affected entries and their selected dependents. The ordinary
  build command still includes their prerequisites. Configuration
  changes, generated inputs, an unexpected default compiler target and
  uncertain impact repeat the original selection. So does the next save
  after a cancelled or failed build. One failed entry may have prevented
  publication of other entries in the batch.
- A test cycle rediscovers the original selectors, including added and
  removed programs. It reruns every selected test because another
  program may read an edited source file or fixture at runtime.
  Verified executables may skip compilation. Execution stays fresh.
- With `--run`, select one host-runnable entry. A relevant change stops
  the running process tree before the next build. A broken build leaves
  it stopped. The next successful build publishes and launches the new
  program with the same arguments. A program exit, even a nonzero exit,
  ends that cycle and leaves the watcher available for another save.
  Keep the launcher running for as long as its helpers are needed.
  LWPT stops remaining child processes when the launcher exits.
  On Unix the watcher keeps control of the terminal for Ctrl-C. Programs
  and hooks that would read from that terminal get end of input. Use
  a one-shot `build --run` for an interactive program.

**What to expect.** Normal output appends the cycle number, trigger,
command output and result, followed by the idle scope. `--silent` keeps
one result line per cycle on stdout and bounded failure diagnostics on
stderr. Watch mode skips the final command timing line. For example,
a save during a slow test and a subsequent passing run can produce

```text
lwpt test watch #1 cancelled
lwpt test watch #2 passed
```

A report path holds the latest published test report. Wait for the
cycle result before reading it. A cancelled cycle can be superseded.
Invalid initial arguments, manifest, selectors or compiler setup end the
command. After startup a temporary syntax error, failed compile or failed
test can be fixed on the next save. Press Ctrl-C to end the watch (exit
130). A failure to observe inputs or stop work safely ends the watch.

**Keep outputs separate.** Put scratch data under `build/` or outside
the project. Declare hook outputs and keep report files outside source
directories. LWPT watches the project and declared input roots, including
installed modules, local dependencies, compiler configuration and search
paths. The project scan skips Git-ignored paths, private tool state and
the top-level `build/` directory. Explicit input roots can still bring
ignored sources into scope. A hook that reads `build/*.txt` watches matching
files only when that hook belongs to the current command or one of its
selected entries or prerequisites. Writing `build/run.log` leaves that glob
unchanged. Published binaries, hook outputs, session directories, caches and
the report itself are excluded.

LWPT checks the sources again after generators run. If a generated include
itself includes `../shared/value.inc`, editing that file can wake the next
cycle. Restoring a missing nested include can also recover a failed compile.
Test watch rechecks which sibling directories are eligible for discovery
when repository markers or ignore rules change.

A test that writes into an input can keep triggering new cycles. Run a fresh command for
changes outside the observed paths, including environment changes.

## Self-host

LWPT's own `lwpt.toml` registers itself with two build entries (excerpt):

```toml
[package]
name = "lwpt"
units = ["source"]

[build]
lwpt = { source = "source/{item.name}.pas", output = "build/{item.name}" }
lwpt-testing = { source = "source/lwpt.pas",
                 output = "build/lwpt-testing",
                 flags = ["-dINSTALL_TESTING"] }
```

The `lwpt-testing` entry compiles the test-seam binary
([ADR-0044](../adr/0044-test-seams-only-in-test-builds.md)); the manifest's
[`[version]` settings](#generate-a-version-include) generate
`source/Version.inc`. The `[pretest]` hook rebuilds `lwpt-testing` before
test execution. Listing generates no files and runs no hooks.

`./build/lwpt build` first probes and validates the requested target, then the
FPC driver produces:

- `-Sh` (Delphi-compatible string handling; objfpc/delphi-safe)
- `-FE .lwpt/sessions/<session>/jobs/lwpt-<mode>-<12 hex>/bin`
- `-FU .lwpt/sessions/<session>/jobs/lwpt-<mode>-<12 hex>/units`
- `@lwpt.cfg` from `lwpt install`. The generated file supplies `-Fusource`
  and `-Fisource`. Repeating them on the command line would give them
  priority over other paths in the response file.
- The driver's dev-mode flags (or release flags when `--mode release`)
- `-o .lwpt/sessions/<session>/jobs/lwpt-<mode>-<12 hex>/bin/lwpt`
- `source/lwpt.pas`

After FPC exits successfully, LWPT revalidates the build publication
fingerprint under a short output-specific lock and atomically replaces
`build/lwpt` (`build\lwpt.exe` on Windows).

On Windows that destination is the image the rebuilding process is running
from. `ReplaceFileW` swaps the path atomically, but Windows refuses to delete
the old image while it runs. Build publication therefore renames the old
image to a retired sibling (`build\.lwpt-retired-<pid>-<stamp>-<n>.tmp`) and
reports success; the destination is never missing. Every later publication
into that directory deletes retired images whose process has exited, and
`lwpt repair` does the same for every declared build output directory. Both
sweeps delete by name only in directories inside the project that are reached
without a symlink or junction on any component, and never follow or remove a
link; `lwpt repair` reports a skipped redirected or external directory. Only
build publication tolerates an in-use old image: other atomic replacements
of toolkit state still fail when their backup cannot be removed. Unix renames
over the running executable and leaves nothing behind.

The full mode-flag sets are in
`TLWPTFPCCompilerDriver.BuildArguments`:

| Mode | Flags |
| --- | --- |
| `dev` (default) | `-O- -gw -godwarfsets -gl -Ct -Cr -Sa` |
| `release` (`--mode release`) | `-O4 -dPRODUCTION -Xs -CX -XX -B` |

`lwpt test` takes the same `--mode` and gives a test program the same flags,
then [`[test] flags`](../contributor/testing.md). Only `-B` is left out in
release mode, so that test programs share compiled units in both modes. A flag
in `[test] flags` can undo one of the mode: `-Cr-` turns range checks off,
`-Ct-` stack checks and `-Sa-` assertions.

FPC has no `-XX-`: it reads it as `-XX` followed by `-X-`, which clears
stripping, the link map and `-Xt`, and restores the default link type. A
release build therefore refuses `[build]` or `[test]` flags that leave `-X-`
as the last word on stripping.
Write `-XS` to link without smart linking, alongside `-CX-` to leave out
smart-linkable units, and `-Xs-` to keep the symbol table.

`--clean` does not delete shared paths. Every invocation already begins with
empty private staging; clean additionally passes `-B` for dev mode (release
already includes it) to force recompilation. The last successful executable,
another live session, legacy `build/targets/` directories, source-adjacent
artefacts, and the currently running LWPT executable remain untouched.

### Files in the project root

FPC also looks for includes, units and option files in the project root. LWPT
checks the files there before compilation and again before publishing, even
with `--no-cache`. A root file counts only when the compile can read it:

- an include or a unit that a source names has its file name, also when
  another directory supplies the file now;
- it has the name of a precompiled unit in the unit directories, which another
  precompiled unit can import, such as `types.pas`;
- a compiler option or option file names it;
- its extension is one that the linker reads, such as `.o`, `.a` or `.res`.

A readme, a changelog or a program that nothing imports therefore changes
neither cache. Every root file counts when LWPT cannot tell what the compile
reads: with a wrapper as the compiler command, a `-k` option that passes the linker
a script or response file, `-Fm`, `-t`, a relative path in `-FD`, `-e` or `-XP`, or a
source trace that is incomplete. In such a project, put logs and postbuild markers in a separate directory. See
[ADR-0081](../adr/0081-root-files-count-by-name.md).

This implicit search excludes declared outputs whose
final paths are known. LWPT uses explicit targets, already resolved jobs and
the active profile's default target when available. It never runs a blocked
or unselected compiler to guess a suffix. When the suffix remains unknown,
both possible names remain inputs. A named input still counts when it is
also an output.

### What changes the cache key

Without `--clean` or `--no-cache`, LWPT first captures a versioned neutral
cache fingerprint. It covers source and resource content, resolved lockfile and
module state, workspace inputs, the compiler driver identity, executable,
live version and the build of the compiler that reports it (for FPC, the
full version with its build suffix and the build date, from `-iW -iD`, so
3.2.4-rc2+1 and 3.2.4-rc2+3 differ although both report 3.2.4), the target
tuple, effective translated arguments, hooks, and
compiler-relevant environment. It also covers the content of every search
directory the compile receives: the manifest's units and includes, and the
unit, include, object, and library directories (`-Fu`, `-Fi`, `-Fo`, `-Fl`,
`-I`) that the cfg file, `[build]` or `[test]` flags, and the selected compiler
profile's `args` name, together with any response file (`@file`) among those
arguments and the files it reads with `#INCLUDE`, whose lines count as
arguments. These options and files are read as FPC 3.2 reads them, the same
way the test run's input record below reads them. A response file's
`#INCLUDE` looks in its `#CFGDIR` directories first, under the name as
written, in lower case and in upper case, as FPC does on a case-sensitive
system; every place it may be found is an input, and each one there is
read, so a file that appears earlier in that order is seen. A file included
again after a `#CFGDIR` is read again under the new directories, as FPC
reads it. When no fixed directory is known to hold what an entry resolves to
(a `..` after a `*` wildcard or an `$FPC*` macro, an option file named
through an `$FPC*` macro, a `#CFGDIR` entry with a wildcard or such a macro,
a chain of more than 64 environment-variable expansions, or option files
nested past FPC's limit of 16), the compile does not use the cache: a test
program reports `cache bypass: unavailable`, and a build entry reports
`cache miss: unbounded-inputs` and stores nothing. `--verbose` adds every
reason LWPT found, with the file and line where a source is the cause, for
example `src/Page.pas:12: unverified linker input images.rc`. Lines that start
with `unit cache` say the same about private units, and `watch: skipping cache`
about a whole `--watch` run. A fingerprint whose option
file changes between the read that names its directories and the hash steps
aside the same way, because those directories and the hash would describe
different versions. Every input is read without blocking, and only a regular file is hashed: a file of another
kind, such as a FIFO, is recorded by its type and mode, so it can neither hang
the fingerprint nor make it change from run to run. An input that cannot be
read makes the cache step aside for that compile. A root file that cannot
be opened contributes its metadata to the publication check. An incomplete listing of
implicit project-root inputs stops publication. The cache key and publication check
share one input capture and the latter runs again before replacement.
A verified hit is copied into
the invocation's private session and follows the same postbuild, live-probe,
fingerprint revalidation, and atomic-publication path as a newly compiled
artifact.

LWPT checks the default FPC configuration before reusing an executable
or compiled units. Unless the command line disables it with `-n`, FPC
looks for `fpc.cfg` in the working directory first.

- On Unix, the remaining order is `$HOME/.fpc.cfg`, then `fpc.cfg` under
  `PPC_CONFIG_PATH` (or `../etc` relative to the compiler when unset),
  then `/etc/fpc.cfg`.
- On Windows, FPC checks `PPC_CONFIG_PATH`, `USERPROFILE`,
  `ALLUSERSPROFILE` and the compiler directory in that order.

The key covers the selected file, its nested configuration files and
missing earlier candidates. Adding a project configuration therefore
invalidates a result built with the user configuration. LWPT checks
the files directly. It does not start FPC again to locate them.
If a unit or include comes from a directory listed only in the default
configuration, LWPT follows matching sources across conditional branches.
An unchanged executable can still be reused. A fresh compile starts with
empty private units in this case.

For both default and explicit compiler paths, LWPT lets FPC compile
without either kind of reuse when it cannot resolve a search path,
list an existing directory or read a candidate in a conditional branch.
With `-Fd`, FPC can open a known filename in a directory it cannot list.
An unreadable file elsewhere in a project search directory can prevent
reuse even when the compiler never needs that file.

A source substitution such as `{$I %BUILD_LABEL%}` also affects both
caches, including when it occurs in an include or a dependency.
FPC uppercases the name. LWPT fingerprints that value without storing
it in cache metadata. The compiler can still embed the value in the
executable. Clock substitutions such as `%DATE%` and `%TIME%` disable
reuse for that program. Compiler constants such as `%FPCVERSION%`
remain cacheable. For a macro that substitutes a single unit name, LWPT
checks both spellings, including definitions in an include, a `-d`
argument or a configuration file. A decimal number, a quoted string
or a type alias outside the imports can still allow reuse. LWPT also
checks units added by `-Fa` and possible namespace matches from `-FN` or
`{$NAMESPACES ...}`. If a macro
can introduce a list of units, a chain of aliases or part of a dotted
name, LWPT compiles the affected program without reuse. Unresolved
includes and incomplete source traces also disable reuse. So does a
`{$IF FILEEXISTS(...)}` condition, because FPC does not report which file it
looked for.

Whether block comments nest depends on the compiler mode. The trace takes the
mode from the options, the source and the includes it reads, in the order that
FPC does, so a shared include can set it. The trace is incomplete when LWPT
cannot tell the mode and a comment could then end in two places, for example
because it holds a second opening brace. LWPT cannot tell the mode when:

- a condition other than `FPC` decides it, in the source, in a configuration
  file or around the module header;
- a mode directive follows the module header, where FPC ignores it;
- an include is missing, repeats itself or sits only in a directory that FPC
  searches by default;
- the compiler command is configured, so a wrapper could add an option.

The error names the comment. Set the mode without a condition in that source,
or write the comment without the second delimiter, to allow reuse.

On a complete-result miss, the FPC driver can
[reuse compiled units](../adr/0065-private-fpc-unit-reuse.md). Try a
development build with `lwpt build --verbose`, edit a function body and
build again. The log reports how many private units LWPT restored. FPC's
`Compiling` lines show the actual work. Even an edit with an unchanged
file timestamp discards that unit. An interface change can recompile
callers. A changed include recompiles the units that read it, directly or
through another include, and an edit to the program's own file recompiles
no unit. Changes to dependencies, search paths, flags or the compiler can
require a fresh set.

LWPT takes the includes of each unit from its source trace. When the trace is
uncertain, a changed include or an edit to a program file without a Pascal
source ending, such as `.dpr`, requires a fresh set too. That is the case
when a source or a directory has a second name through a link, when a search
option depends on a condition that LWPT cannot evaluate, when an `-Fw` option
names a file for whole-program optimisation, and for a wrapper as the
compiler command.

The fingerprint includes the outputs of `depends` entries and the declared
outputs of prebuild or pretest hooks after they run. A changed output
relinks the program, but recompiles only the units that read it, for example
as an include in a search directory. A generator can
therefore change without recompiling units while the files it writes stay
the same. FPC compares timestamps too and recompiles the units that read a
rewritten include, so let the generator leave an unchanged file alone. A
prebuild hook with `inputs` and that file as its `output` then runs again on
each build, because its output is not newer than its inputs. With a wrapper as
the compiler command, any changed output still discards the units, because the
command itself may read it.

The fingerprint also covers literal compiled resources (`{$R ...}` or
`{$RESOURCE ...}`) and object files (`{$L ...}` or `{$LINK ...}`) named
in Pascal sources and includes, even outside the search directories.
For example, editing `../build/page/page.res` beside a source directory
invalidates an executable that embeds it. For `{$R *.res}` the name comes
from the module that includes the directive. A missing resource in an
inactive branch does not prevent a hit. If the file appears, the
fingerprint changes.

Compiled units stay reusable when some of them link such files. FPC copies
the resources of a unit and its `resourcestring` table (`.rsj`) beside the
compiled unit, and LWPT stores and restores them with it. A changed resource
recompiles only the units that name it. Two kinds of unit compile again on
each miss, because FPC looks for their files relative to the source: a unit
that names an object file, and a unit that names a resource but holds only
constants. LWPT does not reuse units when two of them link resources
with the same file name from different directories, or when FPC leaves any
other file beside the units.

A library named by `{$LINKLIB ...}` never affects which compiled units can be
reused, because every compile links again. For the executable, LWPT looks for
the library in the `-Fl` directories, in the project root, in the library
directories of the default FPC configuration and, on Unix, in the usual system
directories such as `/usr/lib` and `/usr/local/lib`. The content of each file that
could supply it is part of the fingerprint, so changing one or adding one that
now wins links again. A library found in none of them belongs to the platform
toolchain, like a framework named by its SDK name alone, and allows reuse.
LWPT does not follow a library that pulls in further files, such as a linker
script or a shared library with its own dependencies.

LWPT skips reuse for an object it cannot locate, a resource script, an
unsupported wildcard or a framework specified by path. It also skips it when a
program links a library and an option such as `-k-L...`, `-k-T...`, `-XLA...` or `-XR...`
changes where the linker looks. On macOS, `-XR/path/to/SDK` keeps reuse: LWPT
also looks for the library in the directories below the SDK.

A source file or include can also add search directories with `{$UNITPATH ...}`,
`{$INCLUDEPATH ...}`, `{$OBJECTPATH ...}`, `{$LIBRARYPATH ...}` or
`{$LINKLIBPATH ...}`. If the source
trace finds one of these, LWPT compiles that program without reusing or storing
units or executables. An extra directory can change which source wins
or introduce a file outside the recorded inputs. Other programs can
still use the cache.

Test programs that use the same compiler options and the same implicit source
directory can share this work. That holds for the default FPC executable and
for a [profile command](#a-pinned-compiler-command) that is FPC itself.
One compiler extends the set. Programs waiting for the same missing
unit can use that compiler's work, while
[independent programs can compile together](../adr/0069-scheduling-private-unit-reuse.md).
A unit compiled only in a private copy may compile again on the next edit.
If the cache cannot store the set, the remaining programs in that group
compile privately without waiting for another attempt. The next test
invocation can try again.
Each compiler still owns a private copy and each selected test still runs. An internal compiler error after restoration gets
one retry from empty units. `build --clean` and `--no-cache` skip restoration.
Unit sets count against the existing shared cache limit and `lwpt repair`
checks them with other build results.

#### A pinned compiler command

A profile's `command` can name one exact compiler:

```toml
[compiler.profiles.pinned]
driver = "fpc"
command = "/opt/fpc-3.3.1/bin/fpc"
```

LWPT reads the file behind the command. When it is the `fpc` driver or a
`ppc*` compiler, under any file name, it is used like the default compiler.
LWPT recognises them by texts in the program. A program of your own that
contains the source of the compiler or the driver, as the `fp` editor does,
counts as FPC too. Do not name one as the command when it changes options.
Every other command is a wrapper. A wrapper can add options that LWPT does not
see and choose them by the program it compiles, so each test program keeps its
own unit set. A wrapper with a name other than `fpc` or `ppc*` reuses no
compiled units.

When a wrapper compiles every program with the same options, say so in its
profile. Its test programs then share compiled units, whatever its name is:

```toml
[compiler.profiles.wrapped]
driver = "fpc"
command = "tools/pinned-compiler"
program-independent = true
```

Do not set the key for a wrapper that looks at the program name. Its test
programs could then run with units that were compiled for another program. The
key changes nothing else: LWPT still treats the options of a wrapper as
unknown, and the wrapper's files belong in `inputs`.

#### Files that a compiler command reads

A compiler profile's command can read files that no argument names, such as
a wrapper script that adds a linker option naming an order file. LWPT cannot
see those reads, so the profile declares them in `inputs`, and the build and
test fingerprints hash each one, as does the test run's input record below.
The command itself counts too when it names a file inside the project, whether
the profile's `command` or, for a profile without one, the command an
embedding host registered for its driver. A program found on `PATH`, or a
compiler installed outside the project, is covered by its live version and
the build it reports instead. For a wrapper script outside the project, only
the live version and reported build are covered, not the script's content: list
it in `inputs` by its absolute path.

For a wrapper that runs `fpc` from `PATH`, LWPT follows that driver's
configuration lookup. If the wrapper selects another compiler or supplies
extra configuration files, declare those files in `inputs` too.

```toml
[compiler.profiles.pinned]
driver = "fpc"
command = "tools/fpc"           # hashed: a file inside the project
inputs = ["tools/app.order", "toolchain.lock"]
```

Each entry is a project-relative or absolute path to a file or directory, and
a directory covers everything below it except known output paths and build
sessions. An entry with `*`, `?`, `[` or `{` is refused as a pattern, even
where a file's name holds that character: name each path. A path that does not exist is
recorded as missing, so creating it later changes the fingerprint too. Name
only what the command reads: a broad directory such as the project root (`.`)
also covers `.git/` and LWPT's own working state, which change on their own,
so builds stop reusing results and a test run is voided whenever Git or LWPT
writes there. A
change to any of them makes the next build or test compile again instead of
reusing an older result, without `--no-cache` or `--clean`. An undeclared
read stays invisible, so list everything the command reads that its arguments
do not name. That includes the script of a profile whose `command` is
`instantfpc` and whose first argument is the script.

Successful, current builds publish an immutable artifact object and result
manifest only after public-output publication succeeds. Failed, cancelled,
stale, or postbuild-failed candidates never enter the reusable store. Corrupt
references, manifests, and artifact objects count as cache misses.

When concurrent commands miss the same result, one process holds the local
producer lease. Both `lwpt build` and `lwpt test` check the cache again when
they acquire the lease, even on the first attempt. Another process may have
published the result since the initial miss. A waiting command rechecks the
result and can stop waiting independently. The wait message names the build
entry or test program. It includes the fingerprint for `lwpt test` and for
`lwpt build --verbose`. A crashed producer releases its OS-held guard for
safe takeover. Heartbeat age alone cannot displace a live long-running compile.

The default root is the platform cache location documented in
[ADR-0036](../adr/0036-per-user-dependency-archive-cas.md), and
`LWPT_CACHE_DIR` relocates the shared root for both dependency and build
namespaces. LWPT uses a root only when no other user can change it. On Unix
the root, with any links resolved, must be your own directory, writable by no
other user, and the directories above it must belong to you or root, and
others must not be able to write them unless they are sticky, as `/tmp` is.
Group write counts only for a group other than your own private group. When
others can enter the root, as they can a `0755` root an earlier LWPT release
created, everything in it must be yours and closed to them, and LWPT then
makes the root `0700`; in an owner-only root, the entries directly in it must
be yours. Otherwise `build`, `test` and `install` warn with the root and the
reason and run without the cache, and `repair` leaves the root unchanged.
Fix the path the warning names and empty the root, or point `LWPT_CACHE_DIR`
at a fresh private directory: the cache is disposable, and what others could
change in it cannot be vouched for. On Unix, a root LWPT creates is
owner-only (`0700`). Windows runs no such check: an override there must
allow writes only to you, SYSTEM and Administrators, as the default location
does. `build` and `test` warn, with the reason, whenever the cache cannot be
opened. `LWPT_CACHE_MAX_BYTES` sets one aggregate per-user byte budget for
all regular files in that shared cache tree (10 GiB by default); projects
cannot raise or partition it through `lwpt.toml`. Normal admission applies
deterministic least-recently-used eviction and skips caching when an object
cannot fit without removing live state. When eviction is needed, it goes on
until the cache and the incoming object fit under a low-water mark a tenth of
the budget below it, so it frees at least that tenth at once. Unless live
objects hold it higher, the cache then sits between 90% and 100% of the budget,
and the cost of eviction is paid about once per tenth of the budget admitted,
not on every admission. See
[ADR-0037](../adr/0037-verified-build-result-cache.md),
[ADR-0038](../adr/0038-local-producer-leases.md), and
[ADR-0040](../adr/0040-bounded-shared-cache-lifecycle.md).

The fingerprint reference, result manifest, and artifact form one logical
cache result. Eviction invalidates the fingerprint before removing either
object, and repair rejects references whose manifest is missing or malformed,
binds another fingerprint, or names a missing/corrupt artifact. A reader
already copying a guarded artifact may finish, while later readers see
`no-result`. Verbose cache diagnostics retain the failing object and stage
(missing, verification, copy, or staged-hash) when a filesystem fault occurs
outside ordinary eviction.

When a build fails with output matching a stale-artefact signature (internal
compiler exception, resource-compile errors, missing `.reslst`), `lwpt build`
prints a hint to retry with `--clean`. Failure classification and exit-message
shaping belong to `TLWPTFPCCompilerDriver.ClassifyFailure`.

### The current executable

Clean never deletes the current executable. Publication uses the platform's
atomic replacement operation (`rename(2)` on Unix and `ReplaceFileW` on Windows, falling back to
`MoveFileExW` with write-through only when the destination does not exist), after the replacement candidate has
finished compiling in its session. If the operating system refuses the
replacement, LWPT reports publication failure and retains the completed
candidate for diagnosis rather than deleting the last successful executable.

## Bootstrap

The chicken-and-egg: `lwpt build` requires `build/lwpt` to already exist, but `build/lwpt` is produced by `lwpt build`. The resolution is a one-time bootstrap step:

```sh
./bootstrap.sh         # Unix
bootstrap.bat          # Windows
```

Both wrappers:

1. Check whether `instantfpc` is on `PATH`.
2. If yes, run `scripts/bootstrap.pas`, which invokes `fpc -Mdelphi -Sh <dev-flags> -FE build -Fu source -Fi source -Fu packages/<name>/source -Fi packages/<name>/source ... -o build/lwpt source/lwpt.pas` (one `-Fu` / `-Fi` pair per workspace package: `httpclient`, `cli`, `semver`, `toml`, `testing`) to produce the binary. On Windows the output is `build/lwpt.exe`, the same name the fallback and `lwpt build` publish.
3. If `instantfpc` is not found, the wrapper falls back to a direct `fpc` invocation with the same flag set.

Both code paths are dev-mode only; release builds always go through `./build/lwpt build --mode release`.

An earlier bootstrap script also regenerated `source/LWPT.Embedded.TestingLibrary.inc` when `TestingPascalLibrary.pas` or `Shared.inc` were newer than the embedded blob. [ADR-0015](../adr/0015-drop-export-testing-becomes-workspace-package.md) deleted the embed model — the testing framework now lives in `packages/testing/` and is consumed via workspace auto-discovery like every other dep, so the staleness check is gone and the bootstrap script does one thing.

### Why a Pascal bootstrap and not pure shell

Both code paths produce the same binary; the InstantFPC wrapper exists so the bootstrap stays in the project's primary language (per the scripts rule in `project-structure`). The shell + batch fallbacks are duplicates of the same `fpc` invocation, kept as a defensive measure for environments where InstantFPC is unavailable.

### Flag synchronisation

The dev-mode flags in `scripts/bootstrap.pas` are the same set as the dev
translation in `TLWPTFPCCompilerDriver.BuildArguments`. They must stay in sync:
when one changes, the other changes in the same commit. A future small refactor
may lift them into a shared `scripts/bootstrap-flags.inc` `{$I}`-included from
both sites; for now, a comment in `scripts/bootstrap.pas` names the requirement.

## `[build]` shape

```toml
[build]
mybin = { source = "src/app.pas",     output = "build/mybin" }
cli   = { source = "src/cli/main.pas" }           # output defaults to source path without ext
app   = { source = "src/app/main.pas", depends = ["mybin", "cli"] }
objc  = { source = "src/objc.pas", flags = ["-k-ld_classic"] }
shortform = "src/quicktool.pas"                   # bare-string shorthand
extra = { source = "src/extra.pas", default = false } # built only when asked for
```

- `source` (required): the program/`.dpr`/`.pas` file FPC compiles.
- `output` (optional): the binary path; defaults to the source path without its extension, or to `build/<package name>` for the single-entry form `[build] source = "src/app.pas"`. For a Windows target, `.exe` is added to a name without an extension. `app-1.0.0` counts as having one, so write `app-1.0.0.exe` there. A library takes its [platform's name](#build-a-shared-library).
- `kind` (optional): `program` (the default) or `library`. `interface-version`,
  `install-name` and `soname` apply to a [library](#build-a-shared-library).
- `depends` (optional): entries that must publish successfully before this
  entry starts. Named builds include transitive prerequisites; unknown names
  and cycles fail before build work.
- `default` (optional): `false` leaves the entry out of a build that names no
  entries. Naming it builds it, and so does a selected entry that lists it in
  `depends`. The same selection holds for `--list`, `--watch` and `--run`, and
  for `lwpt affected` without selectors. When every entry has
  `default = false`, a build has to name one. The value is a boolean, and only
  the root manifest's counts.
- `flags` (optional): ordered compiler-driver arguments for this root-manifest
  entry. Each TOML string is passed as exactly one argument, so values are not
  shell-split and duplicates remain significant. The field must be an array of
  non-empty strings. FPC accepts option-shaped values such as
  `-dISSUE95_FLAG` and `-k-ld_classic`; positional/response-file arguments and
  options that replace the selected compiler, request target, or
  session-private output paths are rejected. Build entries discovered in
  dependency manifests never contribute flags.
- Build-entry names become job-directory path segments inside a session, so the
  names `""`, `"."`, and `".."` are rejected at manifest load. Each segment
  combines a bounded readable prefix with a hash of the full entry identity,
  preventing sanitisation collisions without creating unbounded paths.

LWPT's own `lwpt.toml` is the reference: two build entries, `lwpt` and `lwpt-testing`.

### Placeholders

| Placeholder | Stands for | Valid in |
| --- | --- | --- |
| `{package.name}`, `{package.version}` | `[package]` | Every field below |
| `{platform.os}`, `{platform.arch}` | [The build machine](#cross-compile) | Every field below |
| `{item.name}` | The build entry's name | The entry's own fields and hooks |
| `{item.source}`, `{item.output}` | The entry's `source` and its `output` or the default for it. In a `postbuild` hook, `{item.output}` is the [private file that is published afterwards](#session-staging-and-public-outputs) | The entry's hooks |

A build entry takes them in `source`, `output`, `interface-version`,
`install-name`, `soname` and `target`. Hooks and run tasks take them in
`command`, `args`, `inputs` and `output`. Every other field of an entry, hook
or task, such as `flags`, is used as written. An unknown name is an error. Write `{{` and `}}` for
literal braces.

## Build a shared library

Set `kind = "library"` on an entry whose source starts with `library`:

```toml
[build.engine]
source = "src/Engine.lpr"
output = "build/engine"
kind = "library"
interface-version = "1"
```

LWPT gives the file the name its platform expects:

| Target | Without `interface-version` | With `interface-version = "1"` |
| --- | --- | --- |
| Linux, BSD | `build/libengine.so` | `build/libengine.so.1` |
| macOS | `build/libengine.dylib` | `build/libengine.1.dylib` |
| Windows | `build/engine.dll` | `build/engine-1.dll` |

An `output` whose name has an extension, such as `build/engine.node`, is used
as written on every target. The version then belongs in that name.

A C compiler's `-lengine` looks for the name without a version. Give it the
path of a versioned library instead, or link the short name to the file in a
postbuild hook.

A library also records a name for itself. A program linked with the library
stores that name and asks the system for it at start-up. LWPT records the
published file name, on macOS with `@rpath/` in front. Set `install-name`
(macOS) or `soname` (Linux and BSD) to record another one, for example
`soname = "libengine.so.1"` for a file named `libengine.so.1.4`. Each key is
ignored on the other systems. Windows has no such setting: a program asks for
the DLL named in its import library.

None of these names can contain spaces, quotes or `$`. A `soname` is a file name
without a directory. With FPC it has at most 72 characters.

The declared kind has to match the source. LWPT stops before compiling a
`library` source in an entry without the key, or another source in an entry
with it. The compiler decides when the header is inside a conditional block or
may come from an include. FPC builds libraries for every target and Delphi for Windows. Blaise
and Lakon refuse them. `--run` needs a program.

A development build checks the stack. In a library those checks end a loading
program that is not written in Pascal with runtime error 202, because of a
[Free Pascal defect](https://github.com/frostney/fpc-toolchain/issues/129).
Build such a library with `--mode release`, or use FPC 3.3.1+21 or later,
which has the fix for Linux and macOS.

### Generate code before a library and an import library after it

Hooks work as they do for a program, also when the library comes from the
cache. A library cannot run itself, so let another entry build the program
that prepares it. This project generates an include with its own `steps`
program and makes the import library that Microsoft's linker needs:

```toml
[build.steps]
source = "src/Steps.pas"
output = "build/steps"

[build.engine]
source = "src/Engine.lpr"
output = "build/engine"
kind = "library"
interface-version = "1"
depends = ["steps"]
prebuild = { tables = { command = "build/steps", args = ["tables", "src/Tables.inc"], inputs = ["src/Steps.pas"], output = "src/Tables.inc" } }
postbuild = { import-library = { command = "build/steps", args = ["import-library", "src/Engine.def"] } }
```

`src/Engine.def` lists the exported functions:

```text
EXPORTS
  engine_create
  engine_free
```

The `import-library` step runs on every target and returns early where there is
nothing to do:

```pascal
procedure MakeImportLibrary(const ADefinition: string);
var
  Machine, Output, Published: string;
begin
  Published := GetEnvironmentVariable('LWPT_BUILD_PUBLIC_OUTPUT');
  if ExtractFileExt(Published) <> '.dll' then Exit;
  Machine := 'x64';
  if GetEnvironmentVariable('LWPT_BUILD_TARGET_ARCHITECTURE') = 'i386' then
    Machine := 'x86';
  if not RunCommand('lib', ['/def:' + ADefinition,
    '/name:' + ExtractFileName(Published), '/machine:' + Machine,
    '/out:' + ChangeFileExt(Published, '.lib')], Output) then Halt(1);
end;
```

`/name` puts the published name, `engine-1.dll`, in the import library. Do not
take it from the DLL: Free Pascal writes the name of the `library` declaration
there. LLVM's `llvm-lib` has no `/name`; put `LIBRARY engine-1.dll` on the
first line of the definition file instead.

## Session staging and public outputs

Each build or test execution creates a unique build-session
directory. The storage root is selected in this order: `LWPT_SESSION_DIR`,
`[lwpt].sessions-dir`, then `.lwpt/sessions/`. The default remains
`.lwpt/sessions/s-<pid>-<timestamp>-<counter>-<n>/` (PID and
timestamp base36-encoded — the slug prefixes every compiler staging path,
and FPC's file API silently truncates paths over 255 characters, so each
component stays short). Build-entry job directories contain separate `bin/` and
`units/` children used for `-FE`, `-FU`, and `-o`. No two processes share
writable compiler paths, even when they build the same entry and mode in
the same worktree. Before compiling, LWPT verifies the staging path plus
the longest reachable unit name fits the 255-character budget and refuses
the compile with an explanatory error when it cannot.

Configured roots are treated as shared bases. Each project uses a short
`p-<project-hash>` child with a full identity marker. Manifest-relative paths
resolve from the project root; environment-relative paths resolve from the
invocation working directory. Prefer an absolute shallow root for reliable
path-budget relief. LWPT atomically records exact historical project roots in
`.lwpt/session-roots`; repair visits only those identity-matched entries and
the project-local default, never arbitrary siblings under a shared base.

Before compiling, LWPT creates a schema-versioned `TLWPTBuildRequest` covering
the source set and entry point, output kind, mode, defines, search paths,
resources, ordered extra arguments, private output locations, the complete
target OS/architecture/ABI/environment tuple, and requested compiler
identity/version. Build-request schema
v2 adds the `extra_arguments` array. A library's request also carries
`linked_name` in `[outputs]`; the driver records that name in the library or
reports a failure. The canonical TOML serialization is
embedded in a separate publication fingerprint. That fingerprint also covers
the selected compiler command, configured prefix arguments, live version, and
the build the compiler reports,
the profile's command file and declared `inputs`, the previous public-output content, the implicit source directory, declared
unit/include/resource inputs, linked objects and resources, declared
prebuild outputs, the search directories and response files that
the compile's arguments name (as the cache fingerprint above reads them),
manifest, cfg, lockfile, and installed module contents. After compilation it
reacquires machine-wide worker capacity and retains it through per-entry
postbuild, live compiler refresh, fingerprint revalidation, and atomic
publication. Publication takes a short output-specific lock, combining an
in-process critical section with an OS-held lock, and captures the same
fingerprint again. Search-root
hashing excludes the resolved build-session root and known build output
paths, so a project
that declares `units = ["."]` tracks compiler inputs without treating private
staging or another entry's publication as an input. Explicit file inputs are
still hashed when they are also declared outputs. Workspace-package
symlinks and junctions are followed, with physical-directory cycle detection.
`LWPT_FPC_UNIT_PATHS` directories are content-hashed as both unit and include
inputs. Changed input, compiler version, or the requested public-output
generation means the result is stale: publication is refused and the candidate
stays private. Per-entry postbuild hooks receive `LWPT_BUILD_OUTPUT` for the
private candidate, `LWPT_BUILD_PUBLIC_OUTPUT` for the path it is published to,
and `LWPT_BUILD_ENTRY` for the entry name. They can also ask for
[the linker map and object files](#give-a-postbuild-hook-the-linker-map-and-object-files).
Existing `{item.output}`
references in their command, arguments, inputs, and staleness output are
retargeted to the private candidate at execution time when the expanded path
is a complete path token. The published path counts as such a reference too,
with the ending or library name that the target adds. Related paths such as `build/app.json` are not
rewritten. Hook definitions, commands, arguments, and declared inputs
participate in publication revalidation. A hook
failure prevents publication. Dependency-free builds retain whole-build
postbuild as the final gate before batch publication. A declared graph
publishes prerequisites progressively so dependants start only after successful
publication; its whole-build postbuild consequently runs once after all
selected outputs publish. Artifact transformations therefore belong in the
per-entry hook. See ADR-0023.

Build and test sessions record each FPC capability probe under
`logs/probes/`. Each record includes the child PID, the UTC spawn start, and
the clock readings in milliseconds before spawn, after spawn returns, at the
first observed output byte, and when the child exits. A timeout records the
deadline observation as well as the exit after cleanup. A dash marks an
unobserved stage or unavailable exit code. Subtract the readings to compare
stages within a record. On macOS the readings use the monotonic clock, so you
can compare them with the UTC timestamp and system logs when investigating a
slow probe.

Successful sessions remove compiler jobs but retain stable
job logs and completed state for diagnosis. Failed, stale, or interrupted
sessions retain their private diagnostics until a later `lwpt build` or
`lwpt test` stages the same build entry or test program: when that later
session finishes, pass or fail, it removes that entry's or program's staging
(executables, units and candidates) from every inactive session in its
resolved sessions root and keeps their logs, `failure.txt` and state. So the
only executable left in session staging for an entry or program is the latest
run's, and only when that run failed; an executable copied by hand from an
older session can no longer be a silently superseded build. A session counts as
inactive by the same rule `lwpt repair` uses, and a session whose owner guard
is held is never touched. Each session records its project's identity, and
only the same project's sessions are swept, even when a linked `.lwpt` or
`.lwpt/sessions` makes several projects share one directory. Retention
follows the order in which sessions take the build-coordination lock to
finish: a failing session records its result and releases its guard before
it releases that lock, so of overlapping runs, the last to take the lock keeps
its staging if it failed, even if it compiled earlier. When the sweep cannot
take the lock, cannot remove a superseded directory (on Windows, for example,
an executable that is still running), or finds matching staging in a session
it cannot verify as this project's (an unreadable record, or one written by
an LWPT that did not record session identities), it leaves that staging and
the command prints a warning naming it, without changing its result. Staging is matched by job
keys derived from the entry name or the program's absolute path, so staging
retained from before a project moved or was renamed is not matched; `lwpt
repair` reclaims it. `lwpt repair` removes inactive
sessions only after their OS-held owner guard is absent; malformed state fails
closed while its guard remains held. Reusable artifacts remain separate from
session ownership and are admitted only after successful publication.

## Generate a version include

To use your package version inside an existing Pascal `const` section,
add this to the manifest and put `{$I Version.inc}` inside that section.

```toml
[version]
output = "source/Version.inc"
prefix = "APP"
constant-only = true
```

For version `1.2.3` the include declares `APP_VERSION = '1.2.3';`.
It contains no `const` keyword or build date. LWPT itself uses this mode
to avoid compiling a separate generator.

Leave out `constant-only` or set it to `false` to start a new `const`
section that also declares `APP_BUILD_DATE` as the local date in
`yyyy-mm-dd` format. The default prefix is `BAKED`.

The generator runs before the first prebuild hook, so hooks can read the
include, and before LWPT fingerprints the compiler inputs. It runs again after
the `[prebuild]` hooks, in case one of them removed the include. It
leaves matching content untouched and stages updates beside the include
for atomic replacement, so concurrent builds see a complete file.

## Cross-compile

```sh
FPC_TARGET_CPU=aarch64 ./build/lwpt build --mode release
```

With neither target environment variable set, the request uses the target
reported by the compiler's bare `-iV -iTO -iTP -iW -iD` probe and compilation
stays
bare. `FPC_TARGET_CPU` and `FPC_TARGET_OS` replace their corresponding default
dimensions; the completed explicit request is validated strictly. The driver
adds `-P<value>` and `-T<value>` only when the bare compiler target does not
satisfy that request. The standard FPC target values apply
(`x86_64`, `aarch64`, `i386`, `arm`, `darwin`, `linux`, and the values reported
by `fpc -h`). Before compiling, the driver runs the requested dispatch with
`-iV -iTO -iTP -iW -iD`, validates the returned version and target through
`BuildRequestIsCompatible`, records the build it reports, and caches that
result for the invocation. A
missing `ppcross*` compiler or unsupported target fails with a message naming
FPC and the requested tuple; LWPT never falls back to the host compiler. The
publish step refreshes the probe and repeats the complete compatibility check;
a changed compiler identity/version, compiler build (`-iW -iD`), target,
output kind, or mode during compilation withholds the candidate.

An entry with a `target` ignores both variables. A program that has to run on
the build machine, such as a generator for another entry, names the host:

```toml
[build.recorder]
source = "source/recorder.pas"
target = { os = "{platform.os}", architecture = "{platform.arch}" }
```

Every string in `target` takes the [placeholders](#placeholders) of `source` and `output`.
`{platform.os}` gives `darwin`, `linux`, `windows`, `freebsd`, `netbsd`,
`openbsd`, `dragonfly`, `android`, `aix` or `solaris`, and `{platform.arch}` gives `x86_64`,
`aarch64`, `x86`, `arm`, `powerpc64` or `powerpc`. The FPC driver reads
`windows` with `x86` as `win32` and `i386`, `windows` with `x86_64` or
`aarch64` as `win64`, and `x86` as `i386` on every system. The Delphi, Blaise
and Lakon drivers compare the names with their own target list without
translating them. Delphi therefore accepts these placeholders on Linux and
macOS and needs `win32` and `i386`, or `win64` and `x86_64`, for Windows. An
external driver receives the names as they are.

`lwpt test` compiles for the same target and runs the programs it builds. It
stops before compiling when the host cannot run that target, and names both.

## Platform-specific units

Keep the shared implementation in `src/Greeting.pas`. Add a sibling for
each platform that needs a different implementation. Each file declares
`unit Greeting;`. Callers use `uses Greeting;` everywhere.

| Requested target | First existing implementation |
|---|---|
| Darwin | `Greeting.Darwin.pas`, `Greeting.Unix.pas`, `Greeting.pas` |
| Linux and other recognized Unix targets | `Greeting.Unix.pas`, `Greeting.pas` |
| Windows | `Greeting.Windows.pas`, `Greeting.pas` |
| Other targets | `Greeting.pas` |

Use the spelling in the table, the same base name and extension, and
a plain unit declaration. A file such as `Net.Windows.pas` without a
`Net.pas` sibling remains a dotted unit. Program, test and include paths
still name individual files. Use `.pas` if every implementation should
be available to both formatting and analysis. Selection also supports
`.pp` and `.p`, which retain the tools' existing extension limits.

Ship the common file, each supported variant and its includes. A package
filter that removes a variant changes the available choices. Removing the
common file stops the remaining files from being recognized as variants.
The convention applies to project unit paths, workspace packages and
installed dependencies.

LWPT follows explicit unit paths, target macros such as `$FPCTARGET`,
environment paths and nested `#INCLUDE` files. Prefer explicit paths
when a custom profile depends on symbols defined only inside the
compiler. If LWPT cannot determine which directory supplies a variant,
it reports the unresolved option or condition. Move the family to a
declared unit directory in that case.

Run `lwpt install` after adding, renaming or removing variants. Commit
`lwpt.cfg` and the directory under `.lwpt/variants/` named in it. The
generated units contain relative includes. From a fresh checkout with
the main program at the root and units under `src/`, run

```sh
mkdir -p build/units
fpc @lwpt.cfg -FUbuild/units -FEbuild main.pas
```

Use a clean output directory when changing targets. FPC checks its
current directory and the main program's directory before configured
paths. For builds with FPC alone, place the unit family in a separate
unit directory. `lwpt build` and `lwpt test` also handle families beside
the program or at the project root through private compiler staging.
See [ADR-0059](../adr/0059-target-qualified-units.md) for selection and
publication details.

## Lakon compiler profile

The opt-in `lakon` driver targets the released
[`frostney/lakon` 0.1.0 CLI](https://github.com/frostney/lakon/releases/tag/0.1.0)
or newer. The executable defaults to `lakon` on `PATH`; a root profile can
pin a project-relative or absolute executable:

```toml
[compiler]
default = "wasm"

[compiler.profiles.wasm]
driver = "lakon"
command = "tools/lakon"
version = ">=0.1.0"
```

Every selection and concrete build operation launches both `lakon --version`
and `lakon --help` again. The adapter requires the `lakon <semver>` identity,
enforces the 0.1.0 floor, and confirms the released compile/options surface
before translating the request. It advertises only the released
`wasi/wasm32` target with the `wasip1` environment, executable WebAssembly
output, and dev mode. Lakon's native lane and a release-mode switch are not
released, so LWPT does not advertise or infer them.

The adapter translates the entry source, output path, unit paths, defines,
and the three verified diagnostic options. It always passes `--no-cache`:
Lakon 0.1.0 roots its `.lku` cache at `build/cache`, outside the neutral
request's private output roots, so disabling that cache preserves LWPT's
session-isolation contract and also implements `--clean`. Multiple explicit
sources, resources, include-only paths, release mode, and unverified extra
arguments fail with a driver diagnostic. LWPT never installs Lakon and never
falls back to FPC when a Lakon profile is selected.

The generic `lwpt test` runner executes compiled test artifacts as native
processes. A Lakon artifact is a WASI module, so the external adapter rejects
that path explicitly instead of handing a WebAssembly file to the operating
system. A Lakon-branded embedding host that exposes `test` must own its WASI
execution path outside the generic native runner; no Node or wasmtime
dependency is added to the LWPT binary.

An embedding host uses `TLWPTCompilerHost.RegisterCommand` to register a driver
identity, direct command, ordered prefix arguments, version constraint, and
optional host-default binding. Registration never returns an in-process driver
object: every probe and compile remains a bounded short-lived protocol process.
Explicit project and build-entry profiles remain authoritative, and failures
never select another compiler.

## Delphi compiler profiles

Delphi support is opt-in and applies only to consumer projects; LWPT itself
remains built and tested with FreePascal. A root profile selects the built-in
`delphi` driver and one command-line compiler executable:

```toml
[compiler]
default = "delphi-win64"

[compiler.profiles.delphi-win64]
driver = "delphi"
command = "C:/path/to/dcc64.exe"
version = ">=36.0.0"
```

Replace the placeholder with the installed compiler path; Embarcadero's
installation directory differs by product version. An explicit `command`
may be absolute or project-relative. When it is omitted, the driver looks for
`dcc32.exe` under `BDSBIN`, then `BDS/bin`, then uses `dcc32` from `PATH`.
Embarcadero's `rsvars.bat` initializes the normal command-line environment.
Discovery never selects a different target on the user's behalf: configure
another profile and executable for each target.

The minimum supported backend is Delphi 12 Athens (compiler `36.0.0`). Every
concrete build or test operation launches the selected executable with `-h`,
parses its Embarcadero identity/version/target header, and checks it against
both the executable name and neutral request. The deterministic contract
matrix is:

| Executable | Advertised target tuple | LWPT release-platform coverage |
| --- | --- | --- |
| `dcc32(.exe)` | `win32/i386` | `i386-win32` |
| `dcc64(.exe)` | `win64/x86_64` | `x86_64-win64` |
| `dcclinux64(.exe)` | `linux/x86_64` | `x86_64-linux` |
| `dccosx64(.exe)` | `darwin/x86_64` | `x86_64-darwin` |
| `dccosxarm64(.exe)` | `darwin/aarch64` | `aarch64-darwin` |

The version floor, executable names, and target claims follow Embarcadero's
[compiler-version table](https://docwiki.embarcadero.com/RADStudio/Florence/en/Compiler_Versions_Table),
[Delphi compiler reference](https://docwiki.embarcadero.com/RADStudio/Florence/en/Delphi_Compiler),
and [supported-platform table](https://docwiki.embarcadero.com/RADStudio/Florence/en/Supported_Target_Platforms).
The `BDS`/`BDSBIN` discovery inputs are the vendor's documented
[environment variables](https://docwiki.embarcadero.com/RADStudio/Florence/en/Defined_Environment_Variables).

Delphi has no advertised `linux/aarch64` compiler in this contract, so
`aarch64-linux` fails before compilation with the supported and requested
tuples. Other installed Delphi toolchains are deliberately not inferred or
advertised until their tuple and translation contract have dedicated
coverage.

The driver translates neutral defines, unit/include/resource search paths,
development/release switches, clean rebuilds, private executable/unit/object
directories, output extension, and ordered extra options. Resource files
remain source-declared through Delphi's `{$R ...}` directive; neutral resource
inputs add their containing directories to the command-line resource search
path. On success the compiler's source-derived output basename is atomically
moved inside private session staging to the exact requested artifact name
before normal publication. Delphi diagnostics such as
`Unit.pas(12,7) Error: E2003 ...` retain path, line, column, code, severity,
and message in the normalized result.

The ordinary FPC CI lane runs translation, probe-parser, version-floor,
target-matrix, diagnostic, artifact, and no-fallback fixtures without needing
a Delphi license. The manual `delphi-native.yml` workflow provides an opt-in,
non-gating Win64 smoke on a licensed self-hosted runner; it is not a release
requirement.

## Blaise compiler profile

The opt-in `blaise` driver targets the released
[`graemeg/blaise` v0.13.0 CLI](https://github.com/graemeg/blaise/releases/tag/v0.13.0)
or newer. The executable defaults to `blaise` on `PATH`; a root profile can
pin a project-relative or absolute executable explicitly:

```toml
[compiler]
default = "modern"

[compiler.profiles.modern]
driver = "blaise"
command = "tools/blaise"
version = ">=0.13.0"
```

Profile selection constructs and caches the driver; each concrete build or
test operation launches `blaise --help`. The driver requires the
`Blaise Compiler v<semver>` identity, enforces the v0.13.0 floor, and confirms
the supported target names are still present before translating the request.
It advertises only `linux/x86_64` and
`freebsd/x86_64`: those are the two targets Blaise v0.13.0 documents as
self-hosted, bidirectionally cross-compiled, and shipped as release binaries.
The CLI also parses names for planned targets, but LWPT does not advertise
those until upstream proves and releases them.

The adapter invokes Blaise's native backend explicitly and translates the
entry source, artifact, target, unit paths, defines, and private unit/object
cache. Installed dependency unit paths are extracted from LWPT's generated
`lwpt.cfg` and translated to repeated `--unit-path` arguments rather than
passing Blaise an FPC response file. Dev mode adds Blaise's `--debug` runtime
leak reporting; release mode does not. `--clean` adds
`--no-incremental`. The current upstream contract produces executables only.
Additional explicit source inputs, resources, distinct unit/object cache
directories, and include-only search paths fail with a driver diagnostic.
Test compilation currently repeats unit paths in the neutral include-path
field; exact duplicates are accepted because they do not request an additional
Blaise feature. Profile or entry arguments cannot override the driver-owned
source, output, target, backend, mode, defines, cache, or RTL selection.
LWPT never installs Blaise and never falls back to FPC when a Blaise profile
is selected.

## Generator hooks (formerly `[generated]`)

An earlier `[generated]` section was replaced by the lifecycle-hook model in [ADR-0011](../adr/0011-build-lifecycle-hooks.md). Each entry is a named direct command in `[prebuild]` / `[postbuild]` / `[pretest]` / etc. with optional ordered `args` and paired `inputs` / `output` staleness fields:

```toml
[prebuild]
build-foo = { command = "instantfpc",
              args = ["scripts/bar.pas"],
              inputs = ["a.pas", "b.pas"],
              output = "source/Foo.inc" }
```

### What a hook knows about the build

Hooks of `lwpt build` and `lwpt test` receive these environment variables:

| Variable | Value |
| --- | --- |
| `LWPT_BUILD_MODE` | `dev` or `release`, the `--mode` of the command |
| `LWPT_BUILD_TARGET_OS` | Target operating system |
| `LWPT_BUILD_TARGET_ARCHITECTURE` | Target architecture |
| `LWPT_BUILD_TARGET_ABI` | Target ABI, empty unless set |
| `LWPT_BUILD_TARGET_ENVIRONMENT` | Target environment, empty unless set |

Per-entry hooks get their entry's target. `[pretest]`, `[posttest]` and
[`[test.postbuild]`](../contributor/testing.md#change-a-test-program-before-its-run)
hooks get the target of the test programs. A target that the manifest declares
is passed as written, after its placeholders are replaced: on 32-bit Windows,
`{platform.os}` and `{platform.arch}` arrive as `windows` and `x86`. Without a
declared target the names are the compiler's, there `win32` and `i386`. The target variables are empty in `[prebuild]` and `[postbuild]`, which
cover every entry. A per-entry prebuild hook can run before its compiler
exists. Each target variable that only that compiler could name is then empty.
Per-entry postbuild hooks receive the entry's
[name and output paths](#session-staging-and-public-outputs) as well, and
[the linker map and object files](#give-a-postbuild-hook-the-linker-map-and-object-files)
when they ask.

A hook with `inputs` and `output` runs again when its mode or target differs
from its last run. LWPT remembers one run for each output. A generator that
`[prebuild]` and `[pretest]` both declare for the same output therefore runs
again on each change between `lwpt build` and `lwpt test`. See
[ADR-0076](../adr/0076-hook-build-context.md).

### Give a postbuild hook the linker map and object files

A step that edits the linked program, such as one that writes a SafeSEH table,
can need the linker map and the object files behind it. Set `link-files` on
the entry's postbuild hook, or on a
[`[test.postbuild]` command](../contributor/testing.md#change-a-test-program-before-its-run):

```toml
[build.app]
source = "source/app.pas"
postbuild = { safeseh = { command = "instantfpc", args = ["scripts/safeseh.pas"], link-files = true } }
```

| Variable | Value |
| --- | --- |
| `LWPT_BUILD_LINK_MAP` | The linker map of `LWPT_BUILD_OUTPUT` |
| `LWPT_BUILD_OBJECT_DIR` | The directory of the entry's object files. Other files in it, such as `.ppu` units, are there only after a compile |

LWPT asks the compiler for the map (`-Xm`), keeps it and the object files with
the cached result, and restores them on a cache hit. The paths inside the map
name the restored files, also when another checkout built the program. Object
files that lie elsewhere, such as the compiler's runtime units, stay where they
are and are not copied.

Both variables are empty for an entry whose postbuild hooks do not ask, and
its cached result stays as small as before. `link-files` is an error on any
other hook and with a compiler driver other than `fpc`. See
[ADR-0077](../adr/0077-link-files-for-postbuild-hooks.md).

### Hook commands and freshness

InstantFPC normally shares a cache by script filename. LWPT gives each
InstantFPC hook, run task and FPC profile invocation its own temporary
`INSTANTFPCCACHE`, then removes it when the process finishes. Two projects
can run different `scripts/stamp.pas` files concurrently. Output freshness
still follows the hook's declared inputs and output. Builds and tests put
these caches under the active session, including a relocated session.
Commands outside a session use a private directory under the system's
temporary directory. Leave `--set-cache` out of the InstantFPC options.
Pass options and the script path as separate arguments without literal
quotes or control characters on Windows. Arguments after the script name
go to the script unchanged. The first argument cannot contain a space, because
`instantfpc` splits it there. On Windows, neither can the path of a script after
options, nor an option of `instantfpc` itself such as `--compiler=`. LWPT passes
the compiler's options in `INSTANTFPCOPTIONS` there, which the script inherits.

On Windows, a hook or task naming `instantfpc` or `instantfpc.exe` uses
`LWPT_INSTANTFPC` when set. Set it to the executable path without quoting
the value. Otherwise LWPT searches `PATH`. Explicit paths and compiler
profile commands keep their own lookup rules. See the [environment variable
reference](../contributor/tooling.md).

`lwpt build` (and `lwpt test`, for `[pretest]`) walks each hook before the phase runs. Every input expression is a project-relative literal or LWPT glob and must match at least one file. A missing output, any match that is not older than the output, or inputs or an output whose content differs from the record of the last successful run runs the command; otherwise it skips. Run tasks with `inputs` and `output` use the same gate. Commands containing a path resolve from the project root, bare names follow the host lookup rules described above (on Unix, the current directory first and then `PATH`), and arguments are passed directly without shell or interpreter inference. Pascal hooks therefore select `instantfpc` explicitly, as LWPT's own stamping hook does on every supported platform.

The gate compares last-write times at the filesystem's full resolution: `stat`'s nanosecond field on Linux and macOS, and the raw UTC `FILETIME` (100-nanosecond ticks) on Windows. It does not use `FileAge`'s whole-second (Unix) or 2-second local DOS (Windows) times, which made an input edited in the same tick as the output's last write look as old as the output, so the edit was skipped ([#367](https://github.com/frostney/lwpt/issues/367)). An input whose time equals the output's counts as stale. At full resolution equal times are rare. On filesystems that keep coarse timestamps (FAT, some network filesystems, and HFS+ at one second), a later edit can carry the output's exact time. Running in that case means an edit is never missed. The cost is that the command re-runs until its output is strictly newer than every input. That is usually one extra run, but it repeats while the equality persists: for example, when several invocations land in one coarse tick, or when a generator skips rewriting an unchanged output or preserves its time.

Times alone cannot tell whether an output was generated from the inputs that are there now. A version-control checkout, a merge-conflict resolution or a copy can write an output from another generation after the inputs, so it is newer than every input and still stale. After each successful run, LWPT therefore records the command's declaration, the SHA-256 of every matched input and the SHA-256 of the output, in `.lwpt/sessions/hook-runs/`, one small record per gated output. The record is staged through the project's temporary directory (`.lwpt/tmp/`, or `[lwpt].tmp-dir`) like other toolkit-state writes, and `lwpt repair` leaves it alone. `lwpt init` adds `.lwpt/sessions/` to `.gitignore`; a project set up by hand should ignore it too. The command runs again when there is no record, or when the declaration, an input's content or the output's content differs from it. Making an input newer than the output (`touch`) still forces a run.

A missing record runs the command; a successful run then records it, so the next invocation can skip. That happens after a fresh clone or the upgrade to this behavior. Some runs leave no record and therefore run every time: the run of a postbuild output that is retargeted to the session's private candidate (per-entry postbuild, and whole-build postbuild in builds without dependency edges), whose path changes with every build; a run during which an input changed; and a run whose output or inputs could not be read, such as a matched FIFO, which is never opened in a way that blocks. "An input changed" means its digest after the command differs from the one taken before it, so a change reverted while the command ran is not seen. Two invocations in one checkout can run the same gated output at the same time. Neither waits for the other, but a run that overlapped another run of the same output keeps no record: the output it found after its command may be the other run's, generated from other inputs. The output then stays stale, and the next invocation runs the command again. Each gated run registers a marker in `.lwpt/sessions/hook-runs/` while it runs, held under an operating-system lock so that a crashed run's marker counts as gone; registering and finishing take a short per-output lock that is never held while a command runs, and LWPT removes a crashed run's marker the next time that output runs. A command that runs a nested LWPT command for the same output, such as a hook that calls `lwpt run`, does not overlap it: LWPT passes the IDs of the enclosing runs to the command in `LWPT_HOOK_RUN_ANCESTORS`. The nested run keeps no record of its own while the enclosing run is still going, because the enclosing command may write the output after it; the enclosing run's record covers both. Each run registers under the output's normalised path, the file's identity and the path with every link resolved, and runs that share any of them see each other: hooks that spell one output differently (`out.inc`, `./out.inc`) meet even while a command deletes and recreates the output's directory, a path through a linked directory meets the real path even after a command replaces the directory it reaches, and on Unix an output that is a symbolic link shares runs with the file it names. A gated output that is a link is refused on Windows. An output file with more than one name (a hard link) keeps no record, both when it has one at the end of the run and when it had one as the run started. A gated hook or run task fails when LWPT cannot register its run.

With `--silent`, LWPT runs a hook or run-task command as its own process tree (its own process group on Unix, a Job Object on Windows). When LWPT receives SIGINT or SIGTERM, or Ctrl-C or Ctrl-Break on Windows, it ends that tree before it exits, whichever command started it ([#478](https://github.com/frostney/lwpt/issues/478), [ADR-0025](../adr/0025-cascading-process-tree-cancellation.md)). [Watch mode](#watch-a-project) also manages the command tree in normal output mode so it can retire a cycle before starting its replacement. In a one-shot invocation without `--silent`, the command runs in LWPT's own process group and console: a terminal Ctrl-C reaches it directly, and it ends unless it handles the interrupt, but a signal sent to LWPT's process alone does not reach it. LWPT forwards nothing else. When it ends any other way, for example by SIGKILL, by SIGHUP when its terminal closes, by SIGQUIT, by `TerminateProcess`, or by a console close, logoff or shutdown on Windows, a `--silent` command can keep running.

### When test discovery runs

Test discovery is the exception to the general `pre*` naming intuition:
`lwpt test` freezes its discovered inventory and positional file, directory,
or glob selection before `[pretest]` runs. The hook may generate fixtures,
units, or other inputs for those programs, but a test program generated by the
hook is not part of that invocation. With no selector every discovered program
runs; with selectors every match runs, without path-derived groups or skips. See
[ADR-0034](../adr/0034-freeze-test-selection-before-pretest.md).

Discovery walks the manifest's unit roots and the project root for
`*.Test.pas` files. It skips every `.lwpt/`, `build/` and `.git/` directory,
every nested Git repository, and every path that the project's Git ignore
rules ignore, such as scratch reproductions under an ignored `.agent/`. LWPT reads those rules itself and
never runs `git`, so they apply in a project that is not a Git checkout too:

- every `.gitignore` from the enclosing worktree root down to the path's own
  directory, each applying to its own subtree. The worktree root is the
  nearest directory at or above the project root that holds a `.git`
  directory or `.git` file. Without one, the project root is the top.
- that worktree's `info/exclude`. For a linked worktree or a submodule, LWPT
  finds it through the `.git` file and the Git directory's `commondir`.

Patterns follow [gitignore(5)](https://git-scm.com/docs/gitignore) and Git's
wildmatch: blank lines and `#` comments; unescaped trailing spaces are dropped;
`\` escapes the next character; `!` negates; a trailing `/` matches
directories only; a leading or middle `/` anchors the pattern to its file's
directory; and `*`, `?`, `[...]` and `**` work as in Git. The last matching
pattern wins, deeper `.gitignore` files win over shallower ones, and
`info/exclude` loses to all of them. A file cannot be re-included once a
directory above it is excluded, and `.gitignore` files inside an excluded
directory are never read. As in Git, an in-tree `.gitignore` that is a symlink
or a directory, and a pattern file larger than 100 MiB, contribute nothing.

Discovery reads ignore files, not Git's index, so a tracked test program that
matches an ignore pattern is skipped too. Per-user Git configuration is not
read, so `core.excludesFile` does not apply and matching is case-sensitive
whatever `core.ignorecase` says. The project root itself, and every directory
above it, is never ignored: a project kept in an ignored folder still
discovers its own tests, while patterns from the `.gitignore` files above it
still apply to its contents. A unit root outside the project root but inside
its worktree, such as `units = ["../shared"]`, is filtered by the same rules;
a path outside the worktree (or, without one, outside the project root) has
no rules. An ignore file that exists but cannot be read or inspected stops
`lwpt test` before anything compiles, where Git would only warn, so ignored
programs never start running because a rule went missing.

Selectors narrow discovery and never widen it. A file or directory selector
that names an ignored path fails before `[pretest]` and names the pattern:

```text
lwpt test: test selector ".agent/scratch/probe/tests/Ignored.Test.pas" is ignored by .gitignore:28 (.agent/); test discovery skips Git-ignored paths
```

To run such a program, re-include it with a negated pattern
(`!scratch/Repro.Test.pas`, with `scratch/*` rather than `scratch/` above it)
or move it. A test program that a generator writes into an ignored directory is
not discovered either.

Discovery also stops at a nested Git repository, as Git does: a directory,
other than the project root and the directories above it, that holds its own
`.git` directory or `.git` file. That covers a nested checkout (a scratch
clone, a copy someone ran `git init` in), a submodule, and a linked worktree
placed inside the project. Their tests belong to that repository and run from
its own root. The project's own worktree is unaffected: a project whose root
is a checkout, a submodule or a linked worktree, and a project in a
subdirectory of a larger repository (such as a workspace member under
`packages/<name>/`), discover their own tests as before. A unit root inside a
nested repository of the project's worktree is not walked; a unit root outside
that worktree is walked, but not into nested repositories below it. A file or
directory selector inside a nested repository fails before `[pretest]` and
names the outermost one, ahead of any ignore rule that also matches:

```text
lwpt test: test selector "scratch/main/tests/Probe.Test.pas" is in the nested Git repository "scratch/main"; test discovery skips nested repositories, submodules and linked worktrees
```

### Test compiler inputs

Once `[pretest]` has finished, the invocation's compiler inputs must hold
still. Before any program compiles or reuses a cached executable, `lwpt test`
records the content of a fixed set of compiler inputs: the paths the test
cache fingerprint covers (manifest, cfg, lockfile, installed modules, unit,
include, and workspace paths, `LWPT_FPC_UNIT_PATHS`, project-root files, and
each selected program's source file and directory), including the unit,
include, object, and library directories and the response files that the cfg
file, `[test]` flags, or the selected compiler profile's `args` name. It also
records the profile's command file and declared `inputs`. Unless disabled by
`-n`, the record includes the default FPC configuration, earlier candidates
that were absent and the option files it includes. This check still applies
with `--no-cache` or when reuse is unavailable. It does not walk entire
toolchain directories named by the default configuration. The options in the
cfg file, flags and `args` are read as FPC 3.2 reads them: entries split at `;`, and outside
Windows also at `:`; Pascal quotes removed; and a leading `=` read against an empty sysroot, except in
`-Fl`, whose `=` entries are watched below every `-XR` sysroot those options
set and below none. Before that, FPC's macros are replaced: an environment
variable written `$NAME$` that is set, even to nothing, becomes its value, which
may name a directory outside the project, and on Windows `$APPDATA` and the
other special-folder macros become those folders. On OpenBSD,
`$OPENBSD_LOCALBASE` and `$OPENBSD_X11BASE` use `LOCALBASE` and `X11BASE`,
defaulting to `/usr/local` and `/usr/X11R6`. An entry with a `*`
wildcard or a `$FPC*` macro such as `$FPCTARGET`, whose value only the
compiler knows, is watched through its fixed leading directory, also where
a `..` after it can climb above that directory, which the record does not
follow. Response files are read as FPC reads them: one option per line, `;`
comments, and `#INCLUDE` and `#CFGDIR` followed, with every `#IFDEF` branch
counted and every `#CFGDIR` candidate read. Each option file, and each
candidate's absence, must still hold when the record is taken, or the record
is taken again. A file a program reads
from outside this set, such as `{$I ../elsewhere/Value.inc}`, is not watched.
Session staging and known build outputs, including outputs at the project
root, are excluded, and each path is hashed once. A file that appears at the
project root also counts as a change. For a program that is about to run, a
root file counts under the same rule as for
[the build](#files-in-the-project-root), so an edited readme does not
void the run. The manifest, the cfg file and the lockfile always count. The cfg file is read once for the
record, without blocking, and must be a regular file; otherwise the command
stops before any program starts. When compilation is needed, FPC uses the run's private copy of
the cfg. Editing, replacing or removing the original during the run can
invalidate a reused executable as well as a fresh compile.

Every program checks that record again after its executable exists, compiled
or reused, and before it runs, and also when its compile or compile
preparation fails. If anything changed, that program is reported as `VOID`
with the first changed file, every other program still running or not yet
started is cancelled (a program whose compiler the void terminated counts as
cancelled, whatever that compiler printed), and the command exits 1 with
`run void: compiler inputs changed after it started (<path>)` in its summary.
A program whose cached-compile fingerprint moved while it compiled voids the
run in the same way, even if the inputs moved back before the check. A
compile that read a half-edited file is therefore reported as void rather
than as a compile failure, and no run reports programs compiled from
different contents of the watched inputs that were visible at the checks. Content decides, not
timestamps: rewriting a file with identical bytes does not void the run, and
an edit that is undone before the next check is not seen. A file LWPT cannot
read is recorded by its size and modification time, and a file that is not a
regular file, such as a FIFO, is recorded by its type without being opened.

Nothing that runs during the invocation may write into those inputs: not a
test program (into its own source directory, for example), and not the
compiler or an external profile's driver (into an include in the project
root, for example). Write scratch and state files to a temporary directory or a
subdirectory that is not an input. `lwpt build` has no such check, because
its prebuild hooks may generate inputs between entries.

LWPT's own root manifest previously carried a paired `[prebuild]` + `[pretest]` `embed-testing-library` hook that regenerated `source/LWPT.Embedded.TestingLibrary.inc`. [ADR-0015](../adr/0015-drop-export-testing-becomes-workspace-package.md) removed that embedded-blob hook. The root manifest now [generates the version include](#generate-a-version-include) from `[package].version`. Its `[pretest]` `lwpt-testing` hook runs `./build/lwpt build lwpt-testing` so the test-flavoured binary is current before any test program spawns it ([ADR-0044](../adr/0044-test-seams-only-in-test-builds.md)).

## Pre-commit hook (Lefthook)

The pre-commit gate at the repo root in `lefthook.yml` runs one command:

| Command | Glob | Fires on |
| --- | --- | --- |
| `format` | `*.{pas,inc,dpr,toml}` | Any staged Pascal source or manifest |

It uses `stage_fixed: true`, so formatter rewrites are staged back into the same commit. A missing bootstrap binary remains an actionable failure.

Install once per fresh clone:

```sh
lefthook install
```

The heavyweight gates — `lwpt format --check` + `lwpt build` + `lwpt test` — run on the PR workflow in CI (`.github/workflows/ci.yml`) rather than every local commit. This keeps local commits fast and the pre-merge gate strict.

Do **not** bypass with `git commit --no-verify` unless a maintainer explicitly authorises it on the PR.

The analysis commands remain outside the v1 pre-commit gate per
[ADR-0006](../adr/0006-stack-contracts-deferred-from-v1.md). Duplication and
[`lwpt health`](./health.md) are user-invoked reports and do not widen that
gate. Architecture drift is checked for LWPT itself during release preparation
and is not a consumer command. [Issue #28](https://github.com/frostney/lwpt/issues/28)
delivered parallel, process-safe, observable builds and tests through private
sessions and the shared worker budget.

## Machine-wide worker capacity

The build scheduler acquires capacity from `LWPT.WorkerBudget` before starting
each compiler process and releases it when that process finishes. Before each
per-entry or whole-build postbuild path and before revalidation/publication it
reacquires a lease, so compiler and hook work never runs outside the machine
budget. Finalization retains its lease until the candidate is either published
or rejected. The
coordinator bounds aggregate work from several LWPT invocations and worktrees,
not just the `--jobs` value of one process.

The module uses reclaimable filesystem leases with a heartbeat rather than a
permanent counter. A crashed owner therefore cannot leak capacity
indefinitely. Heartbeat age is diagnostic only, so a healthy compiler that
runs longer than the stale threshold keeps its lease while its OS-held owner
guard remains live. FIFO acquisition tickets prevent release/reacquire loops
from jumping existing waiters, and nested LWPT subprocesses consume a one-shot
delegation that transfers one grant to their own guarded request instead of
consuming a second slot. The parent reacquires through the FIFO after the child
finishes. See
[`tooling.md`](../contributor/tooling.md#machine-wide-worker-budget) for configuration and
[ADR-0021](../adr/0021-machine-wide-worker-budget.md) for the decision.

The build scheduler uses nonblocking `PollAcquire` calls to retain its FIFO
ticket while it continues collecting completed jobs. A successful acquisition
consumes that ticket; `CancelPendingAcquire` withdraws it when no ready entry
needs capacity. Ordinary `Acquire(timeout)` calls still withdraw on timeout,
unless they share an already pending scheduler request in the same session.

# Use LWPT in your project

LWPT provides dependency management, builds, testing, CLI libraries, formatting,
lint, health and duplication checks, run tasks, lifecycle hooks, and agent reference
synchronization through one `lwpt.toml`. Start with `lwpt --help` to see the
installed commands, then `lwpt <command> --help` for their options. Subcommand
help links back to the complete command list.

This guide is for projects that **use** LWPT. To change LWPT itself, follow the
[contributor quick start](../contributor/quick-start.md). Consumer projects use the installed
`lwpt` executable; LWPT's `bootstrap.sh` builds the toolkit from its source.

## Install the released toolkit

On macOS, install FreePascal and LWPT through Homebrew:

```sh
brew install fpc frostney/tap/lwpt
fpc -iV
lwpt --version
lwpt --help
```

The [Homebrew formula](https://github.com/frostney/homebrew-tap/blob/main/Formula/lwpt.rb)
installs the released binary. On other platforms, install FreePascal and use
the matching archive from [LWPT releases](https://github.com/frostney/lwpt/releases),
placing its executable on `PATH`. See the [platform support](../contributor/deployment.md)
reference for supported targets.

[The CLI and native test example](#scaffold-a-cli-with-a-native-test) uses
released **0.8.0** packages. Documentation on `main` can
describe newer commands; installed help and release tags identify the version
you are using. Update dependency pins deliberately and regenerate the lockfile.

## Run the same checks in GitHub Actions

After checkout and Free Pascal installation, add these steps to a job.
A fresh runner needs the committed lockfile, generated configuration,
installed modules and verification archives described in the
[dependency state contract](../contributor/architecture.md#lwpt-layout).

```yaml
- uses: frostney/setup-lwpt@7db1bcf0bea3964a19208bc980344cc20bf74359
  with:
    version: '0.12.1'
- run: lwpt --version
- run: lwpt install --frozen
- run: lwpt build
- run: lwpt test
```

[Setup](https://github.com/frostney/setup-lwpt/tree/7db1bcf0bea3964a19208bc980344cc20bf74359)
fetches the runner's release archive, compares its SHA-256 with the matching
entry in the release checksums and checks the binary's version before adding
it to `PATH`. Keep the action commit, the CLI release and any `testing`
dependency in your manifest pinned independently. Choose a CLI that
understands both the lockfile version and every manifest feature in use.
The example release supports [development dependencies](#choose-who-needs-a-package).
With an older release, check for `--dev` in `lwpt add --help` first.
Run project commands in separate steps to see which operation failed.

On Windows, a job with Free Pascal 3.2.2 already installed can also set
`windows-fpc-root` to its installation directory and `windows-target` to
`i386-win32` or `x86_64-win64`. Install the matching compiler and units
first. The [Windows example](https://github.com/frostney/setup-lwpt/blob/7db1bcf0bea3964a19208bc980344cc20bf74359/README.md#windows-with-free-pascal)
lists the required tools and the variables setup exports.

## Use an existing Pascal program

From the project root, point LWPT at the program you already run.

```sh
lwpt init --from src/main.pas
lwpt install
lwpt build main
./build/main
```

On Windows, run `.\build\main.exe`. The first command only adds a manifest
and missing ignore rules. It needs no compiler and never runs your program.
Use a project-relative `.pas`, `.pp`, `.lpr` or `.dpr` file with an explicit
`program` declaration. Keep it outside `build/`, `.git/` and `.lwpt/`.
Use a literal source directory. For example, `src;extras` names two
compiler search paths. LWPT refuses such directories, linked paths and
parent traversal. Existing `build/` and `.lwpt/` must be ordinary directories.

The new package uses the directory name when valid. The source directory
becomes the unit search path. The filename stem names the build entry and
its output under `build/`. For a stem starting with `-` or outside
the package-name grammar, LWPT uses `app`. Edit the manifest to add other unit paths, GUI settings
or compiler-specific flags. Initialization only checks the declaration.
The first build checks the rest of the source.

If you already have a manifest, use `lwpt init --adopt`. The `--from`
option cannot be combined with `--adopt` or `--force`.

## Scaffold a CLI with a native test

```sh
mkdir hello
cd hello
lwpt init --yes
lwpt install
fpc @lwpt.cfg source/hello.pas
./source/hello
```

The program prints `hello from hello`. On Windows, run `source\hello.exe`.
Initialization creates a minimal program, manifest, and ignore rules.
If the manifest or starter program already exists, initialization stops before
changing the project. Use `init --adopt` to keep an existing manifest. Use
`init --force` only if you intend to replace both the manifest and starter program.
Existing ignore rules are kept. Forced initialization reads the previous
manifest to protect configured module and archive directories. If it cannot
parse the manifest, repair it or save a copy elsewhere before starting over.

Install a CLI whose `lwpt add --help` lists `--dev` before using the example.
The example adds a regular CLI package, a local testing package and a smoke
task. [Dependency roles](#choose-who-needs-a-package) explains what a
consumer installs.

Replace `lwpt.toml` with:

```toml
[package]
name = "hello"
version = "0.1.0"
units = ["source"]

[dependencies]
cli = { source = "frostney/lwpt", version = "0.8.0", include = ["packages/cli/**"] }

[dev-dependencies]
testing = { source = "frostney/lwpt", version = "0.8.0", include = ["packages/testing/**"] }

[build]
hello = { source = "source/hello.pas", output = "build/hello" }

[smoke]
command = "build/hello"
args = ["greet", "--name", "LWPT"]
```

Both libraries ship inside the LWPT repository. The include filters select
their package trees; `lwpt install` resolves their unit paths automatically.
There is no need to copy library sources or add manual compiler search paths.

Create `source/Shared.inc`:

```pascal
{$mode delphi}{$H+}
```

Create `source/Greeting.pas`:

```pascal
unit Greeting;

{$I Shared.inc}

interface

function Greet(const AName: string): string;

implementation

uses
  SysUtils;

function Greet(const AName: string): string;
begin
  if Trim(AName) = '' then
    raise EArgumentException.Create('name must not be empty');
  Result := 'Hello, ' + Trim(AName) + '!';
end;

end.
```

Replace the generated `source/hello.pas`:

```pascal
program Hello;

{$I Shared.inc}

uses
  Classes,
  SysUtils,

  CLI.Options,
  CLI.Subcommands,
  Greeting;

function HandleGreet(const APositionals: TStringList;
  const AOptions: TOptionArray): Integer;
begin
  if APositionals.Count > 0 then
  begin
    WriteLn(ErrOutput, 'greet takes --name, not positional arguments');
    Exit(1);
  end;
  try
    WriteLn(Greet(TStringOption(AOptions[0]).ValueOr('world')));
    Result := 0;
  except
    on E: EArgumentException do
    begin
      WriteLn(ErrOutput, E.Message);
      Result := 1;
    end;
  end;
end;

var
  Registry: TSubcommandRegistry;
  Options: TOptionArray;
begin
  Registry := TSubcommandRegistry.Create;
  try
    SetLength(Options, 1);
    Options[0] := TStringOption.Create('name', 'Name to greet');
    Registry.Add(TSubcommand.Create('greet', 'Print a greeting',
      '[--name <name>]', @HandleGreet, Options));
    ExitCode := Registry.Run('hello');
  finally
    Registry.Free;
  end;
end.
```

Create `source/Greeting.Test.pas`:

```pascal
program Greeting.Test;

{$I Shared.inc}

uses
  SysUtils,

  Greeting,
  TestingPascalLibrary;

type
  TGreetingTests = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestTrimsName;
    procedure TestRejectsBlankName;
  end;

procedure TGreetingTests.TestTrimsName;
begin
  Expect<string>(Greet('  Pascal  ')).ToBe('Hello, Pascal!');
end;

procedure TGreetingTests.TestRejectsBlankName;
var
  Raised: Boolean;
begin
  Raised := False;
  try
    Greet('   ');
  except
    on E: EArgumentException do
      Raised := True;
  end;
  Expect<Boolean>(Raised).ToBe(True);
end;

procedure TGreetingTests.SetupTests;
begin
  Test('trim surrounding whitespace', TestTrimsName);
  Test('reject a blank name', TestRejectsBlankName);
end;

begin
  TestRunnerProgram.AddSuite(TGreetingTests.Create('Greeting'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.
```

Install dependencies, build, and exercise the example:

```sh
lwpt install
lwpt build
lwpt test source/Greeting.Test.pas
lwpt run smoke
lwpt format
lwpt format --check
lwpt health
lwpt duplication
lwpt agents
lwpt agents --check
```

The smoke task prints `Hello, LWPT!`; both native tests pass. `build/hello greet
--help` displays the application's options. `build/hello greet --name " "`
exits nonzero with `name must not be empty`.

Commit the manifest, generated lockfile/configuration, and dependency snapshots
according to the [dependency state contract](../contributor/architecture.md#lwpt-layout).
Generated state belongs to `lwpt install`; do not hand-edit its contents.

See [how to group units without sorting them](../contributor/code-style.md#uses-clauses).

## Choose who needs a package

Put a dependency in `[dependencies]` if another project needs it to compile
your library. Use `[dev-dependencies]` for a test library, generator or other
tool used only when developing the project. Both sections accept the same
sources, version constraints and file filters. Each name can occur only
once across them, even with different capitalization.

A local install includes both sections of the root and each selected
workspace member. An explicit dependency on a different directory under
the same name replaces the discovered member and leaves its development
tools out. Every package brings its regular dependencies, even
when that package is a test tool. A package you consume does not bring its
own test tools. Two local packages that require incompatible versions still
conflict. The project has one version per name and one `lwpt.cfg`.

Before moving a declaration, upgrade the CLI locally and in CI. Check that
`lwpt add --help` lists `--dev`. Choose the CLI version independently of
the testing library. Older tools can ignore the section, even in a frozen
check. Existing regular dependencies keep their behavior.

```sh
lwpt add ../checks --dev
lwpt add ../checks
lwpt remove checks
```

The second command moves `checks` into the regular section. Adding `--dev`
moves it back. LWPT changes the source and section in one install
transaction. For a declaration with comments, filters or a separate table,
move the declaration manually, keep those details and run `lwpt install`.
Removal keeps any module another dependency still needs.

`lwpt outdated` and `lwpt update` read both sections of the current
manifest. An update preserves the section. Run them in a workspace to
inspect or edit its declarations. Commit the manifest, v4 lockfile,
generated configuration, modules and archives together. A clean checkout
uses the same `fpc @lwpt.cfg` command. Check it with `lwpt install --frozen`.
See [ADR-0056](../adr/0056-development-dependencies.md) for the resolution
and recovery rules.

## Check for newer dependencies in automation

Run `lwpt outdated --json` to compare direct git-host dependencies in
both sections against their highest advertised SemVer tag. A package
without such a tag has no row. Local, URL and registry dependencies are
outside this comparison. Check for a valid report before interpreting
exit 1, which can also mean the scan failed.

```json
{"schema":"lwpt.outdated","version":1,"packages":[]}
```

The `packages` array lists regular dependencies first, then development
dependencies. Each section retains its declaration order. Each field
below is a string.

| Fields | Meaning |
| --- | --- |
| `name`, `source`, `locator`, `constraint` | Package name, declared source, repository locator and version request |
| `locked` | Locked version or ref, empty when absent |
| `latest`, `latestRef` | Normalized latest version and the original tag |
| `status` | `current`, `newer` or `major` |

A complete scan exits 0 if every row is current and 1 when an update
is available. A higher major or a higher minor within major zero counts
as `major`. A missing lock entry with an available version also counts
as `major`. A changed non-version ref counts as `newer`.

Releases through 0.12.1 return the same array without `schema` and
`version`. Support that legacy form only if both fields are absent.
Otherwise check the schema and integer version before reading the rows.
Allow additional fields within a supported version.

## Choose the files a package installs

As a package author, add a file named exactly `.lwptignore` at the root of
the package. For Git dependencies this is the archive root. For a local
dependency or workspace member it is the directory being copied. For example,
this file omits native tests and the fixtures under `tests/`.

```text
# Consumers don't need the test suite.
**/*.Test.pas
tests/fixtures/**
```

Save the file as UTF-8. Use one case-sensitive LWPT glob per line, relative to that root. A `*`
matches within one path segment, `?` matches one byte and a segment of
`**` spans zero or more segments. Write `docs/**` to omit all files under
`docs/`. LWPT trims surrounding whitespace, skips empty lines and lines
starting with `#`, and rejects leading `!`. Nested ignore files have no
effect. Exclusions do not change the author's own builds or test discovery.

With an author file present, LWPT keeps the root `.lwptignore` and
`lwpt.toml`. For other files, it applies the author's exclusions, then
the consumer's `include` list if present, then the consumer's `exclude`
list. An include cannot bring back an ignored file. The root manifest
is the file the filesystem resolves as `lwpt.toml`. The rules filename
itself must match exactly. Author patterns match UTF-8 bytes. Consumer
patterns retain native byte matching, including on Windows, whether or
not the author supplies rules.

For local dependencies and workspace members, LWPT checks the paths
and opens each file even when it can skip copying excluded contents.
Keep excluded files readable. If the rules change during the copy and
would bring a skipped file back, retry the install with a stable source.

### Preview a dependency

For a direct dependency or workspace member named `kit`, run

```sh
lwpt install --preview kit
lwpt install --preview kit --json
```

Preview reads the current local source or a matching locked archive. It
uses temporary storage outside the project, skips hooks, performs no network
requests and leaves the project untouched. For a remote dependency, check
`resolvedRef` before interpreting the result. Even after a version edit,
preview describes the committed archive under today's filters. Run a normal
install to resolve a new revision. Preview does not validate the entire graph.

The `lwpt.package-files` version 1 JSON object contains `name`,
`resolvedRef`, `archiveHash` (empty for local sources), `computedHash`,
`hasAuthorRules`, `requiresMigration` and a path-sorted `files` array.
Each item gives `path`, `included`, `reason` and the matching `pattern`
or an empty string. Reasons are `protected`, `author-ignore`,
`outside-include`, `consumer-exclude`, `consumer-include`, `default` and
`patch`. For `patch`, `pattern` names the root project's patch file.
A deletion has `included: false`.

On Unix an excluded legacy filename can contain invalid UTF-8. Its
item adds `"pathEncoding":"escaped-bytes"`. In that item only, `path`
encodes every non-printable or non-ASCII byte and every backslash as
`\xhh` with two lowercase hex digits. A literal backslash is `\x5c`.
An invalid name that reaches the selected tree still fails verification.

When `requiresMigration` is true, the preview includes the protected
manifest. Install stops until you remove a conflicting exclusion or
add `lwpt.toml` to your include list. Review the dependencies and unit paths
that the manifest introduces before accepting it. A monorepo consumer that
needs to omit the root manifest should stay on a compatible revision.
Repeat the preview, run `lwpt install` and `lwpt install --frozen`, then
build and test. Commit the updated generated state with the manifest.

The lock records the selected tree in `computedHash`. Filtering leaves the
download and its `archiveHash` intact. See
[ADR-0058](../adr/0058-package-file-selection.md) for the selection policy.

## Patch an installed dependency

Use a CLI that lists `lwpt patch` in its help. If you have a `[patch]`
run task, rename it before upgrading. Start from a verified install.
For a direct dependency named `parser`, run the following commands.

```sh
lwpt patch parser
# Edit the copy under .lwpt/edits/parser/files/
lwpt patch parser --commit
lwpt install --preview parser --json
lwpt install --frozen
```

The first commit writes `patches/parser.patch` and records it on the
existing dependency. For example, a project with a local package can
end up with this declaration.

```toml
[dependencies]
parser = { source = "./vendor/parser", patch = "patches/parser.patch" }
```

Review the diff, then commit the patch, `lwpt.toml`, `lwpt.lock`,
`lwpt.cfg`, changed modules and archives, and the
[variant generation](build-system.md#platform-specific-units) referenced
by the configuration. Ignore `.lwpt/edits/` in older projects and keep it
separate from generated configuration, modules, archives, sessions and
temporary storage. A fresh checkout can compile the patched source before
installing anything. As with unpatched sources, a local path outside the
project binds the lock to its absolute location.

A second `--commit` from the same copy replaces the complete diff.
If the manifest, lock or installed source changed, move the editable
directory aside, start again and port your changes. When an upgrade
conflicts, the error identifies the dependency and failed hunk. The
previous install stays usable. To drop a patch, remove its `patch` field
and run `lwpt install`. Both this and `lwpt remove parser` leave the
patch file and edits for you to keep or delete.

The root project's regular and development dependencies support text
changes after filtering. Edit workspace members directly. Keep package
metadata, links and binary changes out of the patch. The original archive
keeps its digest. The lock records the normalized diff in `patchHash` and
the patched tree in `computedHash`. Preview marks touched files with
`"reason":"patch"`. See [ADR-0064](../adr/0064-dependency-patches.md)
for the format limits and recovery rules.

## Restore the compiler search paths

Use the same CLI locally and in CI. The 0.12.1 Actions example checks
generated paths but still writes older multi-directory response files.
On that release keep a single visible provider for each unit and include.
When upgrading both environments to the new
[search order](./build-system.md#trace-units-and-includes), refresh
generated paths once. Check which provider wins if duplicates exist.
Move the intended directory earlier in `units` where necessary.

Run `lwpt install --frozen` in CI. If it reports a missing or stale
response file, review the manifest and lock. Restore any missing archives
and proofs from version control, then run `lwpt install --offline` with
the local sources available. Review the generated file, repeat the check
and commit it. Include any referenced
[platform-specific units](./build-system.md#platform-specific-units).
Project install hooks run even in frozen mode.

With the default filename, a program with no build-specific flags or
hooks can use `fpc @lwpt.cfg main.pas` directly. For
`cfg-file = "custom.cfg"`, run `fpc @custom.cfg main.pas` instead.
Older custom files may need a one-time offline refresh of their header.
See the [comparison rules](../contributor/compatibility.md#reading-and-restoring-generated-state)
and the [limits on duplicate unit names](../contributor/compatibility.md#what-a-project-owns).

## Upgrade from LWPT 0.7.0 or earlier

A project from these releases can have a schema-v3 `lwpt.lock`. Modern
installers require v4. [Repair](../adr/0052-lockfile-schema-v4-framed-tree-digest.md)
can upgrade v3 offline with the original dependency declarations, local
sources, archives and any registry proofs. Keep a clean copy of the project.
Migrate and verify it before upgrading any dependency.

1. Install the new CLI. Keep `lwpt.lock` and `.lwpt/` intact. Check old
   hooks and commands in the root and each workspace manifest. Convert
   [legacy commands](#convert-a-legacy-command) before running any hooks.
2. Run `lwpt repair`. It upgrades the lock, then maintains the per-user
   cache. The second step can take minutes for a large cache.
3. Review the diff. Check the locked versions and sources. Compare installed
   files with their workspace sources. Older workspace links become
   snapshots and stale copies can change. Check the generated compiler
   paths and the generation under `.lwpt/variants/` if the file names one.
4. Run `lwpt install --frozen`. A successful `repair` alone does not verify
   the lock. Run `lwpt agents` if the project keeps a generated block.
   Review [test selection](../contributor/testing.md#upgrade-from-test-tiers)
   and inventory readers before running tests. Check for `--tier` even
   without an inventory file. Apply the
   [column change](../contributor/testing.md#upgrade-a-v1-test-inventory)
   if the project has a v1 inventory. Build and test the project.
5. Commit the manifest edits, `lwpt.lock`, the configured response file
   (normally `lwpt.cfg`), installed state and any updated inventory and
   agent references together.

### Convert a legacy command

Before 0.6.0 a bare path such as `touch = "scripts/touch-pre.pas"`
ran a Pascal hook through InstantFPC. The same string still parses but
now names an executable directly. A frozen install can pass before a
later build fails to run the script. Check both project hooks and hooks
inside individual build entries. Keep each hook in its original scope
and convert the value to an explicit command.

```toml
[prebuild]
touch = { command = "instantfpc", args = ["scripts/touch-pre.pas"] }
```

LWPT parses the manifest before repair. For a Pascal hook that used
`script = "scripts/stamp-version.pas"`, put the script first in `args`
and keep the existing inputs and output. For example, the earlier LWPT
self-build hook becomes

```toml
[prebuild]
stamp-version = { command = "instantfpc",
                  args = ["scripts/stamp-version.pas"],
                  inputs = ["lwpt.toml"],
                  output = "source/Version.inc" }
```

Keep any original arguments after the script. Use the same command form
for Pascal run tasks. In a [compiler profile](../adr/0030-root-compiler-profiles.md),
replace `executable` with `command` or convert a Pascal `script` as above.
Rename tasks that [collide with built-ins](../contributor/compatibility.md#upgrade-an-existing-project).
Leave locked dependency archives intact. When consumed as dependencies,
their project and per-entry hooks are ignored, including legacy scripts.
If you build a package itself, convert its own hooks in its source project.
These edits leave the dependency declarations alone.

### Recover missing inputs

If dependency declarations already changed or an archive is missing, repair
can stop before cache maintenance. Restore the locked declarations and any
files named in the diagnostic from the same revision. Reapply any syntax
fixes and retry. A constraint change can matter even if the locked version
still satisfies it. Do not discard a lock to work around missing inputs.

After verifying the migration, use `lwpt update <name>` to move a git-host
dependency to its newest tag. It keeps an exact pin exact and preserves
inline `include` and `exclude`. It leaves `lwpt.toml` unchanged when the
new tag already satisfies the constraint.

To choose a specific version, edit it in the existing entry and run
`lwpt install`. Keep the package key, section and any file selection.
For example, change `parser = "owner/lib@1.0.0"` to
`parser = "owner/lib@2.0.0"` in the same section. Plain `lwpt add`
derives the name `lib` and targets regular dependencies. It can create a
second entry or move a development dependency into the runtime graph.

Changing the resolved version replaces the installed module
and [prunes superseded archives](../adr/0054-install-prunes-replaced-archives.md).
Verify the resulting install again.

## Retry a dependency edit

If `lwpt add`, `lwpt remove` or `lwpt update` reports that a file changed
while planning the edit, inspect `lwpt.toml` and `lwpt.lock`. A second
command, an editor or a preinstall hook may have changed them. An early
conflict stops the edit before publication. If the manifest changes while
packages or paths are being published, the command rolls back its own changes
and preserves the newer edit. If rollback fails, follow the recovery message
before retrying. Keep the changes you want, then rerun the command. If a hook
rewrites one of these files on every run, move that edit to a separate step first.

## Choose the existing capability

| Need | LWPT capability | Reference |
| --- | --- | --- |
| Initialize or adopt a project | `lwpt init`, `lwpt init --adopt`, `lwpt init --from src/main.pas` | `lwpt init --help` |
| Trace the units and includes a program reads | `lwpt deps` | [Source dependencies](build-system.md#trace-units-and-includes) |
| Explain which targets a change can affect | `lwpt affected` | [Inspect the impact of a change](build-system.md#inspect-the-impact-of-a-change) |
| Resolve, add, or remove dependencies | `lwpt install`, `lwpt add`, `lwpt remove` | [Manifest and packages](../../README.md#manifest) |
| Find and apply newer git-host dependency versions | `lwpt outdated`, `lwpt update` | [Outdated and update](../adr/0039-outdated-update-subcommands.md) |
| Consume packages from a self-hosted registry | `registry:` dependencies and a root `[registries]` table | [Registry dependencies](../adr/0051-registry-dependency-sources.md) |
| Run a registry origin or mirror, or publish to one | `lwpt registry` | [Registry deployment](registry-deployment.md) |
| Recover from an interrupted install or upgrade a v3 lockfile | `lwpt repair` | `lwpt repair --help` |
| Parse application arguments and provide help | `cli` package | [Build a command line on the `cli` package](cli-package.md), [CLI public types](../../packages/cli/source/CLI.Options.pas), [subcommands](../../packages/cli/source/CLI.Subcommands.pas) |
| Build selected binaries | `lwpt build` | [Build system](build-system.md) |
| Run native tests | `testing` package and `lwpt test` | [Testing](../contributor/testing.md) |
| Run a project-specific tool or oracle adapter | A manifest task and `lwpt run <task>` | [Run tasks](../adr/0013-run-subcommand-and-build-rename.md) |
| Generate inputs or perform lifecycle actions | Manifest lifecycle hooks | [Hooks](../adr/0011-build-lifecycle-hooks.md) |
| Format Pascal source | `lwpt format`, `lwpt format src/ --check` | [Formatting scope and rules](../contributor/code-style.md) |
| Check project-specific Pascal rules | `lwpt lint`, `lwpt lint src/ --json` | [Write rules and choose severities](lint.md) |
| Check complexity and duplication | `lwpt health`, `lwpt duplication` | [Health thresholds](health.md), [duplication](../contributor/tooling.md#duplication-analysis) |
| Keep agent commands current | `lwpt agents`, `lwpt agents --check` | [Generated reference](../adr/0027-agents-subcommand.md) |

The formatter preserves unit order by default. Review the [uses clause
rules](../contributor/code-style.md#uses-clauses) before opting into sorting.

Write readable Pascal and configure health/duplication limits
appropriate to the project. Run the selected checks through your existing hooks
and CI. Keep focused tests available during development and use the full suite
at your project's acceptance points. Custom domain logic belongs behind these
entry points when the toolkit does not supply that behavior.

For larger consumer configurations, see [Wasmlight's manifest](https://github.com/frostney/wasmlight/blob/main/lwpt.toml)
and [Duetto's manifest](https://github.com/frostney/duetto/blob/main/lwpt.toml).
For a compact Markdown documentation index, see [llms.txt](../../llms.txt).

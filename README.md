# LWPT — lightweight Pascal toolkit

A small, dependency-light toolkit for FreePascal / Delphi projects.
One executable reads a single `lwpt.toml` manifest. After cloning a project with committed dependencies, give FPC
the response file and your entry point. For the [starter](docs/user/consumer-guide.md#scaffold-a-cli-with-a-native-test),
`fpc @lwpt.cfg source/hello.pas` builds the program without an install step.

```text
lwpt init      start a project or adopt a manifest or program         [--adopt | --from <program>]
lwpt install   resolve + fetch dependencies, write lwpt.lock + lwpt.cfg
lwpt add       add a dependency and install it   [--name <name>] [--dev]
lwpt patch     edit a dependency and capture a project-owned diff   <name> [--commit]
lwpt remove    remove dependencies from lwpt.toml + prune their modules
lwpt outdated  compare locked git-host deps to advertised tags   [--json]
lwpt update    bump constraints + reinstall newer git-host deps   [name ...]
lwpt build     compile manifest build entries   [--mode dev|release] [--clean] [--jobs N]
lwpt build --list   inspect entries and prerequisites before setup   [--json]
lwpt deps      trace Pascal units and includes   <entry|test|file>... [--define NAME] [--json]
lwpt affected  explain compiler readers and suggested targets   --changed src/main.pas [--json]
lwpt build app --run -- --port 8080    build and run one host executable
lwpt build app --watch       rebuild the selected graph after a save
lwpt format    format identifiers and whitespace   [--check]
lwpt lint      run configured Pascal rules   [selector...] [--json]
lwpt duplication report manifest-scoped Pascal token clones   [--json]
lwpt test      discover, compile and run *.Test.pas files   [--mode dev|release] [--jobs N] [--bail N]
lwpt test --watch            run the selection again after a save
lwpt test --list    inspect selected test programs before setup   [--json]
lwpt test --report <file>    save command status, jobs and failed paths as JSON
lwpt repair    recover interrupted installs and clean up project and shared caches
lwpt registry  run a self-hosted registry origin or verified mirror, or publish to one   <init|sync|verify|rotate-key|publish|issue-token|revoke-token|serve>
lwpt run       list tasks and aliases, or invoke one by name
lwpt health    report Pascal complexity and optional Git hotspots   [--json] [--hotspots]
lwpt registry verify --full   check a restored proof and every referenced archive   --data-dir <dir>
lwpt agents    point agents at this help from AGENTS.md, or print the manifest schema   [--check | --schema]
```

## Status

The [1.x compatibility contract](./docs/contributor/compatibility.md)
defines what projects and automation can rely on starting with 1.0.0.
This branch can include changes newer than the
[latest release](https://github.com/frostney/lwpt/releases/latest).
Pin the same CLI locally and in CI. The [1.0 baseline](./docs/contributor/compatibility.md#starting-with-1x)
uses the current manifest, lockfile and report formats. It provides no
migration from 0.x.

Start with the [consumer guide](./docs/user/consumer-guide.md). For work on
LWPT itself see [AGENTS.md](./AGENTS.md) and the
[architecture decisions](./docs/adr/).

The project's durable direction and delivery gates live in
[`VISION.md`](./VISION.md),
[`DEFINITION_OF_READY.md`](./DEFINITION_OF_READY.md), and
[`DEFINITION_OF_DONE.md`](./DEFINITION_OF_DONE.md).

## Quick start

Install the released toolkit on macOS, then scaffold in your own project:

```sh
brew install fpc frostney/tap/lwpt
mkdir my-project
cd my-project
lwpt --help
lwpt init --yes
lwpt build
```

Continue with **[Use LWPT in your project](docs/user/consumer-guide.md)** for a
complete CLI, native test, dependency manifest, run task, and quality commands.
It also covers release installation on other platforms. Each subcommand's help
links back to `lwpt --help` so its other capabilities remain discoverable.

**Contributing to LWPT itself?** Follow the [contributor quick start](docs/contributor/quick-start.md)
for the source bootstrap and self-host build. The bootstrap belongs to the
LWPT repository; a consumer uses the installed executable.

**Documentation for agents:** [llms.txt](llms.txt) links directly to the same
canonical Markdown guides and references.

## Architecture

The manifest describes the project. `lwpt install` resolves its dependencies
and writes unit (`-Fu`) and include (`-Fi`) paths to `lwpt.cfg`. Plain FPC,
`lwpt build` and `lwpt test` can use those same paths from a fresh clone.
See [zero-install](./docs/adr/0002-lwpt-namespace-zero-install.md).
Lint, health and duplication select sources from manifests and can run
before installation.

| File | Origin | Role |
|------|--------|------|
| `source/lwpt.pas` | new | program entry: registers subcommands |
| `source/LWPT.Core.pas` | new | project identity, error hierarchy, and shared low-level helpers |
| `source/LWPT.Manifest.pas` | new | manifest model, intake, source/version parsing, and manifest path context |
| `source/LWPT.Install.pas` | new | install transaction: resolve, fetch or restore, extract, lockfile/cfg, frozen verification |
| `source/LWPT.Command.*.pas` | new | command-level behavior for each subcommand |
| `source/LWPT.Formatter.pas` | converted from GocciaScript `format.pas` | formatter engine used by `LWPT.Command.Format` |
| `source/LWPT.GitProtocol.pas` | new | git smart-HTTP tag listing for `<source>@<spec>` resolution |
| `source/Platform.pas` | LWPT-canonical | host OS / CPU detection for `{platform.*}` placeholders (extraction candidate for `packages/platform/`) |
| `source/Shared.inc` | LWPT-canonical | include file (`{$mode delphi} {$H+}` baseline; each `packages/<name>/source/` has its own bundled copy) |
| `packages/httpclient/` | LWPT-canonical workspace package | HTTP and HTTPS client ([guide](./docs/user/http-client.md)) |
| `packages/cli/` | LWPT-canonical workspace package | option parser + subcommand dispatch + interactive prompts |
| `packages/semver/` | LWPT-canonical workspace package | full node-semver port |
| `packages/toml/` | LWPT-canonical workspace package | TOML 1.1 parser |
| `packages/testing/` | LWPT-canonical workspace package | `TestingPascalLibrary` — assertion + suite + runner framework for `*.Test.pas` files |

The five workspace packages live under `packages/<name>/` (per
[ADR-0014](./docs/adr/0014-packages-extraction.md) +
[ADR-0015](./docs/adr/0015-drop-export-testing-becomes-workspace-package.md));
the root manifest auto-discovers them via `[workspaces]
include = ["packages/*"]`. Per
[ADR-0017](./docs/adr/0017-packages-lwpt-canonical.md), LWPT is the
canonical source for every package — and GocciaScript (a sister project
under the same owner) is the first named consumer, committed to Path A
adoption (full toolchain migration to `lwpt build / install / test /
format`). Phase 2 graduates individual packages to standalone repos
when warranted; the per-package roadmap lives in
[`docs/contributor/packages.md`](./docs/contributor/packages.md).

Use [`.lwptignore` and `lwpt install --preview`](./docs/user/consumer-guide.md#choose-the-files-a-package-installs)
to see which files a dependency installs and why.

## On-disk layout

```text
my-project/
├── lwpt.toml                # manifest (single source of truth)
├── lwpt.lock                # lockfile (committed)
├── lwpt.cfg                 # FPC response fragment (committed)
├── .lwpt/                   # toolkit state
│   ├── modules/             # extracted deps — COMMITTED, source of truth
│   │   ├── horse/
│   │   └── jhonson/
│   ├── archives/            # *.tar.gz per dep — COMMITTED (verification)
│   ├── variants/            # commit the generation referenced by lwpt.cfg, if any
│   ├── tmp/                 # install workspace — GITIGNORED
│   ├── sessions/            # default private build-session staging
│   └── session-roots        # relocated-root ledger — GITIGNORED
├── build/                   # FPC output — GITIGNORED
└── src/
    └── main.pas
```

## Manifest

```toml
[package]
name = "myapp"
version = "1.4.2"
units = ["src"]

[dependencies]
# Bare-string shorthand: "<source>@<spec>" — see ADR-0009.
horse        = "HashLoad/horse@^4.0.0"                  # GitHub by default, SemVer range
hello        = "octocat/Hello-World@1.0.0"              # exact SemVer (matches tag `1.0.0` or `v1.0.0`)
ci-debug     = "gitlab:gitlab-examples/ci-debug-trace@dd648b2e48ce6518303b0bb580b2ee32fadaf045" # GitLab via prefix, commit SHA
atlaskit     = "bitbucket:atlassian/atlaskit@d7ac1acad54ed82e3fc244398cd29044f9bf1775" # Bitbucket via prefix, full commit SHA (must be on a branch or tag)
custom       = "https://example.com/custom-1.0.0.tar.gz" # arbitrary HTTPS tarball
leaf         = "../leaf"                                # local sibling path
# Inline-table form for advanced options (include / exclude filters,
# formatter-mirror semantics — see ADR-0009):
horse-mw     = { source = "HashLoad/horse", version = "^4.0.0", include = ["src/middleware/**"] }
horse-no-tests = { source = "HashLoad/horse", version = "^4.0.0", exclude = ["tests/**", "examples/**"] }
# Custom hosts via [sources.<name>] — gitea/forgejo/self-hosted/etc.
mylib        = "gitea:team/mylib@^1.0.0"                # uses the [sources.gitea] entry below
json         = "registry:json@^1.2.0"                   # signed registry record (ADR-0051); see [registries] below

[dev-dependencies]
# The library author needs this package for tests. Consumers can choose their own.
testing = { source = "frostney/lwpt", version = "1.0.0", include = ["packages/testing/**"] }

[sources]
# Per-project custom prefix definitions. Each entry is an inline
# table with `archive` + `git` URL templates. Placeholders are
# {user} / {repository} / {ref}. The smart-HTTP tag listing uses
# the `git` URL; the archive download uses `archive`.
# See ADR-0009 §"Custom hosts".
gitea = { archive = "https://git.example.com/{user}/{repository}/archive/{ref}.tar.gz", git = "https://git.example.com/{user}/{repository}.git" }

[registries]
# Registry origins that `registry:` dependencies resolve through (ADR-0051).
# Root manifest only. `default` is optional with exactly one registry.
default = "corp"

[registries.corp]
identity   = "https://packages.example.com"        # optional; advertised by the contacts, then locked
# The trust pin: the origin's root key. EXAMPLE VALUES ONLY: a valid,
# throwaway pair whose private key was discarded. Replace both with your
# origin's root pin, its `keys/ed25519-*.toml` record's key_id and public_key
# (see docs/user/registry-deployment.md); key-id is "ed25519:" + the SHA-256 of
# the raw 32-byte public key.
key-id     = "ed25519:77790c39520108490b51dd825c9c84dc009f92ac5d1b94d68f19c9d11cca3675"
public-key = "hex:fd49e4bc086e9b5203d162066dc459ca66478324dc3b39d4e202460c0bc3e724"
origin     = "https://packages.example.com"        # origin contact; defaults to identity
mirrors    = ["https://mirror.example.net/lwpt"]   # optional; tried first, in this order

[build]
# Single-binary shorthand: `[build] source = "..."` defaults the
# entry name to [package].name and the output to build/<entry-name>.
# Multi-binary form (used here): one inline table per entry.
cli  = { source = "src/cli.pas", output = "bin/cli",
         target = { os = "linux", architecture = "aarch64",
                    abi = "", environment = "" } }
tool = { source = "src/tool.pas", output = "bin/tool", compiler = "custom" }
delphi-tool = { source = "src/tool.dpr", output = "bin/tool.exe", compiler = "delphi-win64" }

[prebuild]
generate = { command = "tools/generate", args = ["--output", "src/Generated.inc"], inputs = ["schemas/**/*.json"], output = "src/Generated.inc" }

[deploy]
command = "tools/deploy"
args = ["--environment", "staging"]

[compiler]
# Optional root-owned policy. Without it, build and test use built-in FPC.
default = "native"

[compiler.profiles.native]
driver = "fpc"
version = "^3.2.0"

[compiler.profiles.wasm]
# Opt-in adapter for the released frostney/lakon compiler.
driver = "lakon"
command = "tools/lakon" # optional; otherwise resolved from PATH
version = ">=0.1.0"

[compiler.profiles.blaise]
# Built-in opt-in adapter for graemeg/blaise v0.13.0 or newer.
driver = "blaise"
command = "tools/blaise" # optional; otherwise resolved from PATH
version = ">=0.13.0"

[compiler.profiles.custom]
# External drivers receive versioned canonical TOML on stdin/stdout.
driver = "my-compiler"
command = "tools/my-compiler-driver"
args = ["--protocol=lwpt"]
version = "^1.0.0"

[compiler.profiles.delphi-win64]
# Built-in, opt-in consumer driver; LWPT itself remains FPC-built.
driver = "delphi"
# Replace this placeholder with the installed compiler path.
command = "C:/path/to/dcc64.exe"
version = ">=36.0.0"

[version]
output = "src/Version.Generated.inc"
prefix = "APP"   # generates APP_VERSION, APP_BUILD_DATE

[lwpt]
# Toolkit-state overrides. Defaults shown; you almost never need these.
# modules-dir  = ".lwpt/modules"
# archives-dir = ".lwpt/archives"
# tmp-dir      = ".lwpt/tmp"
# sessions-dir = ".lwpt/sessions" # LWPT_SESSION_DIR overrides this
# cfg-file     = "lwpt.cfg"

[format]
# Keep authored uses order. Set sort-uses to true for grouping and sorting.
# To group without sorting, keep false and add group-uses = true.
sort-uses = false
# include = additive glob list on top of [package].units;
# exclude = glob list subtracted from the resolved set.
# Plain dir names are top-level shorthand; recursion via ** is explicit.
# See ADR-0007 + docs/contributor/code-style.md for the full algorithm.
include = ["tests/**/*.pas"]
exclude = ["src/legacy/Vendored.pas"]
```

Before enabling `group-uses` or `sort-uses`, check how [unit order affects initialization
and name resolution](docs/contributor/code-style.md#uses-clauses).

Source kinds: `skGitHost` (default `github`, with `gitlab:` / `bitbucket:` / any user-declared `[sources.<name>]` prefix), `skURL` (any `https://...`), `skLocal` (any path or `local:` prefix; a downloaded package can only name a directory it contains), `skWorkspace` (`workspace:*` or `workspace:^X.Y.Z`, naming a member discovered through `[workspaces]`), and `skRegistry` (`registry:[<alias>/]<package>`, selected from the registry snapshot named by the signed checkpoint of an origin declared in the root `[registries]` table; see [ADR-0051](./docs/adr/0051-registry-dependency-sources.md)). Version specs go through the LWPT-canonical `Semver` unit (a node-semver port adapted from GocciaScript's earlier copy) for ranges + exact matches, then fall through to literal Git tag / commit-SHA lookup. Tag listing uses git smart-HTTP `info/refs?service=git-upload-pack` — works against any git host with one URL pattern, no JSON, no auth tokens. Custom hosts (Gitea, Forgejo, self-hosted GitHub Enterprise / GitLab / Bitbucket Server) plug in via the `[sources]` table — no code change needed. See [ADR-0009](./docs/adr/0009-source-syntax-and-tag-resolution.md).

## Run a built program

See [build and run](docs/user/build-system.md#build-and-run) for program arguments and exit codes.

## Writing tests

For a consumer dependency manifest and a runnable example, start with the
[consumer guide](docs/user/consumer-guide.md#scaffold-a-cli-with-a-native-test).
Declare test tools under [`[dev-dependencies]`](docs/user/consumer-guide.md#choose-who-needs-a-package)
to keep them out of a library consumer's install. The workspace example
below describes LWPT’s own monorepo.

`TestingPascalLibrary` lives in the `testing` workspace package and is
auto-discovered via `[workspaces] include = ["packages/*"]` in the
root manifest — `lwpt install` publishes its validated snapshot into
`.lwpt/modules/testing/`, and the cfg emitter wires the `-Fu` / `-Fi` paths so
every `*.Test.pas` file resolves `uses TestingPascalLibrary;` with no
further setup.

Then a `*.Test.pas` file is a self-contained program:

```pascal
program Math.Test;
{$mode delphi}{$H+}
uses TestingPascalLibrary;
type
  TMathTests = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestAddition;
  end;
procedure TMathTests.TestAddition;
begin
  Expect<Integer>(2 + 2).ToBe(4);
end;
procedure TMathTests.SetupTests;
begin
  Test('addition works', TestAddition);
end;
begin
  TestRunnerProgram.AddSuite(TMathTests.Create('Math'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.
```

`lwpt test` discovers `*.Test.pas` files and compiles/runs independent
programs concurrently within the shared machine worker budget. `--jobs=N`
sets a lower per-invocation ceiling. `--bail=N` stops after N compile or
runtime failures, terminates and reaps active children, and leaves later
programs unstarted; zero runs the complete queue. The project default is
configured with `[test] bail = N` and defaults to zero. Results are printed
in source-path order, and the command exits 1 if any test or compile fails.
Each program gets a private, empty temporary directory in `TMPDIR`, `TMP` and
`TEMP`, which LWPT removes afterwards. A project can also
[limit how long a program runs and check what it leaves there](docs/contributor/testing.md#limit-a-test-program).
Use `lwpt test --report build/results.json` to keep a [machine-readable
result](docs/user/build-system.md#save-test-results) alongside terminal output.

Every subcommand accepts a long-only `--silent` option after the command name.
In [watch mode](docs/user/build-system.md#watch-a-project) it prints one result
per cycle on stdout and sends retained failure diagnostics to stderr. Watch
mode skips the final timing line. For one-shot commands, silent success
suppresses progress and child output and prints only the final
`lwpt <command>: completed in ...` line on stdout. The exception is a command
whose result is a single outcome line: silent `registry publish` writes only its
`published ...` or `already published ...` line, and silent `registry
issue-token` only the token. On failure it replays the
retained diagnostic and failed child output before one final failure line on
stderr. `--silent` cannot be combined with `--verbose`, `--list`, `--preview`
or `--schema`; aliases such as
`lwpt run build --silent` report the resolved `build` identity. See the [non-interactive initialization
rules](docs/contributor/tooling.md#command-completion-timing) for `lwpt init --silent`.

## Notable canonical-version choices

Per [ADR-0017](./docs/adr/0017-packages-lwpt-canonical.md), LWPT is
the canonical source for every workspace package; the older
GocciaScript copies of these units are frozen pending Path A
adoption. The places where the LWPT-canonical version meaningfully
differs from GocciaScript's older copy:

- **`packages/httpclient/source/HTTPClient.ResponseReader.pas`** — collects
  a response in a byte buffer. `Copy(PAnsiChar(...))` truncates
  response bytes at the first `#0`, corrupting binary downloads.
  One client serves both projects since
  [ADR-0085](./docs/adr/0085-one-http-client.md).
- **`packages/cli/source/CLI.Parser.pas`** — valued short options support
  separated values (`-o output`, including values beginning with `-`) and
  opt-in attached values (`-Fusource`, `-dDEBUG`) with longest-prefix
  matching. Space-separated long values (`--mode release`) work for plain
  string/integer options, not only repeatable ones. `--` ends option
  parsing, and a caller can stop it at the first positional to pass the
  rest of the line through. `ParseCommandLine` takes an `AStartArg`
  position. GocciaScript's stricter readings are opt-in `TParseRules`.
- **`packages/cli/source/CLI.Options.pas`** — `TGoccia*` type-prefix
  stripped from every public type; GocciaScript-engine-specific
  option groups removed as dead code.
- **`packages/semver/source/Semver.pas`** — renamed from
  `Goccia.Semver`; `MAX_SAFE_INTEGER` inlined.
- **`packages/toml/source/TOML.pas`** — renamed from `Goccia.TOML`;
  parser refactored to a class-based AST shape.
- **`source/Platform.pas`** — renamed from `Goccia.Platform`.

See [`docs/contributor/packages.md`](./docs/contributor/packages.md) for the complete
package set + per-file divergence table + bootstrap chicken-and-egg
story.

## Documentation

- [Consumer guide](docs/user/consumer-guide.md) — install LWPT and use its capabilities in your project.
- [Documentation index](docs/README.md) — topic-by-topic navigation.
- [llms.txt](llms.txt) — compact index with direct Markdown links for agents.
- [`AGENTS.md`](./AGENTS.md) — contributor instructions for AI assistants changing LWPT itself.
- [`docs/adr/`](./docs/adr/) — architectural decision records.
- [`docs/spikes/`](./docs/spikes/) — point-in-time snapshots of
  investigations (e.g. the archived HTTP registry spike, prior art for the
  self-hosted registry that shipped under
  [issue #29](https://github.com/frostney/lwpt/issues/29)).

- [User guide](docs/user/README.md) — using LWPT in a project: the
  consumer guide, build system, [lint](./docs/user/lint.md), health, and registry use and deployment.
- [Contributor guide](docs/contributor/README.md) — changing LWPT itself:
  architecture, quick start, tooling, code style, deployment, testing,
  packages, and CI.

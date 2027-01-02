# Changelog

All notable changes to LWPT are documented in this file. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the GitHub Release notes are published from the matching section below.
## [1.2.0] - 2027-01-02

### Upgrade notes

- **Moving the `lwpt` program from 1.1.0 needs no change in a project, apart from two cases.** Your manifest, `lwpt.lock` and `lwpt.cfg` stay as they are. The two cases follow here.
- **A release build refuses flags that would keep its symbol table by accident.** Free Pascal reads a `-` at the end of a flag such as `-XX-` as the flag `-X-`, which undoes the stripping. If `-X-`, alone or at the end of another flag, is the last word on stripping in the flags of a `[build]` entry or of `[test]`, `lwpt build --mode release` and `lwpt test --mode release` now stop. Write `-XS` to link without smart linking, `-Xs-` to keep the symbol table, or both for the program that 1.1.0 built. Development builds are unchanged (#731).
- **On Windows, `lwpt` reads its arguments as Windows gives them.** A quoted path that ends in a backslash now needs two: write `"C:\my dir\\"`, because in `"C:\my dir\"` Windows reads `\"` as a quote character. In a batch file, `"%~dp0"` as an argument is such a path; write `"%~dp0."`. Before, a backslash before a quote was an ordinary character. Inside quoted text, `""` is now a quote character that ends the quoted part, where it was dropped before; write `\"` for a quote (#734).
- **On Windows, `lwpt format` and `lwpt lint` accept file names that the system code page cannot hold**, such as `源.pas` under code page 1252. A name with an unpaired surrogate is still refused (#734).
- **A program that depends on the `cli` package gets version 0.18.1, after 0.15.0, once it moves that dependency to LWPT 1.2.0.** The [guide](https://github.com/frostney/lwpt/blob/1.2.0/docs/user/cli-package.md) lists what each version changes. Four points can matter without a change in your code:
  - On Windows, the arguments are the ones Windows gives, as for `lwpt`. In a program built with Free Pascal 3.3.1, an apostrophe is no longer a quote character either, and an empty argument is no longer `"`. Read the arguments with `GetCommandLineArguments`, not with `ParamStr` at the same position. The new `SplitCommandLine` splits another command line by the same rules (#734).
  - In a build with `CLI_UNICODE_STRINGS`, a positional argument, a value of a repeatable option or a scope is an error when it has a character that the system code page lacks. The error names the argument. Before, it was read as another text, so a program could open a different file than the one given (#733).
  - A subclass of `TRepeatableOption` that overrides `CheckValue` now has that check run while the command line is parsed, on the value that reaches the inherited `Apply` (#733).
  - A scope list without the scope it requires is a `TCLIUsageError`, which is still a `TParseError`. A program that already handles `TCLIUsageError` separately may now exit with a different code (#735).
- **A program that parses without a command registry can tell an unusable command line from a bad value.** With the new parse rule `prRejectionsAreUsageErrors`, an unknown option, an option without its value and a positional argument that the returned list would change are a `TCLIUsageError`. The rule is off by default (#735).

### Bug Fixes

- fix(cli): on Windows, read a program path that is quoted only in part as one path (#737)
- fix(cli): on Windows, lwpt and programs on its cli package read the arguments as Windows gives them (#734)
- fix(cli): refuse an argument that the option lists would change, instead of reading it as another text (#733)
- fix(build): refuse flags that drop a release build's -Xs (#731)

### Documentation

- docs: use the 1.1.0 release in the examples and the registry image (#730)

### New Features

- feat(cli): a program can tell an unusable command line from a bad value, and exit with its usage code (#735)
## [1.1.0] - 2026-12-28

### Upgrade notes

- **Moving the `lwpt` program from 1.0.0 needs no change in a project.** Your manifest, `lwpt.lock` and `lwpt.cfg` stay as they are. Two cases outside the program do need one, and follow here.
- **Pascal programs that name `THTTPAddress` or `THTTPAddresses`** now find them in the unit `HTTPClient.Addresses`, no longer in `HTTPClient.Connection`. This applies once you take HTTPClient 0.15.4 or later; the unit `HTTPClient` itself is unchanged (#713).
- **Repositories that call the `lwpt-update.yml` workflow** get fewer Free Pascal packages when it has to build `lwpt` itself: the RTL, FCL and OpenSSL units and InstantFPC. An install hook that needs another package, such as `fp-units-db`, has to install it. This applies at once if you call the workflow at `@main` (#704).
- **`lwpt` runs on FreeBSD and OpenBSD.** You build it from source, because there are no downloads for them, and no CI job covers them. On OpenBSD it was checked with Free Pascal 3.2.4; with 3.2.2 or 3.2.3 it cannot reach the network there. What was checked by hand on each BSD, and why DragonFly and NetBSD do not work yet, is in the [deployment guide](https://github.com/frostney/lwpt/blob/1.1.0/docs/contributor/deployment.md#platform-tier-matrix) (#724).
- **`lwpt init` and the registry work on 32-bit Linux.** Both refused valid files there (#723).
- **A failed link shows its reason.** The error of `lwpt build` now contains what the linker wrote, not only "Error while linking" (#696).
- **HTTPClient 0.15.7 opens HTTPS connections faster on Linux.** It reads the system's certificates once, not for each connection: 100 requests on new connections took 0.14 s, where they took 1.1 s. It reads them again when the certificate file or directory in use is replaced, or when `SSL_CERT_FILE` or `SSL_CERT_DIR` changes. Connections with TLS options of their own work as before (#719).
- **HTTPClient also compiles for FreeBSD, OpenBSD, NetBSD and DragonFly.** With `HTTPCLIENT_NO_SOCKETS`, it refuses a host that needs no lookup, such as a malformed address, with the same error as other builds (#713, #720).
- **Semver 0.1.5 coerces a long text in time proportional to its length.** The results are the same (#716).

### Bug Fixes

- fix: let init and the registry open their own files on 32-bit Linux (#723)
- fix(httpclient): compile for the BSDs, and open an identity file there without fstatat (#720)
- fix: refuse links and open directories with the right flags on 32-bit ARM, PowerPC and m68k Linux (#717)
- fix(httpclient): refuse a host in a build without sockets as other builds do (#713)
- fix(build): show the linker's own message when a link fails (#696)

### Documentation

- docs: compare LWPT's packages only with the units GocciaScript still has (#722)
- docs: use the 1.0.0 release in the examples and the registry image (#706)

### Internal

- test(httpclient): keep the localhost tests off ports other programs use (#727)
- test(httpclient): see a waiting request by what it does, not after a fixed time (#712)
- ci(release): try every published download on its own system (#707)
- ci: the Linux jobs download only the FPC packages they use, so a slow Ubuntu mirror no longer uses up their time (#704)

### New Features

- feat: run lwpt on FreeBSD and OpenBSD (#724)

### Performance

- perf(httpclient): read the system's certificates once with OpenSSL, not for each connection (#719)
- perf(semver): coerce long text in time proportional to its length (#716)
## [1.0.0] - 2026-12-27

### Upgrade notes

- **The compatibility promise starts here.** What the [1.x contract](https://github.com/frostney/lwpt/blob/1.0.0/docs/contributor/compatibility.md) covers keeps working through 1.x. A complete lockfile written by 0.12.1 works unchanged, unless a dependency contains other packages or has a name that is no longer allowed (both below). 1.0 does not convert older files: turn a v3 lockfile into v4 with `lwpt repair` on 0.12.1 first. If a version before 0.5.0 wrote it, then also run `lwpt install --accept-moved-tags` on 0.12.1 and review the versions it selects. Put the project's name in `[package]`. The contract explains how to [read and restore generated state](https://github.com/frostney/lwpt/blob/1.0.0/docs/contributor/compatibility.md#reading-and-restoring-generated-state) (#543, #545).
- **Refresh the generated response file once.** `lwpt.cfg` now lists several unit directories so that FPC searches the first declared one first, and a frozen install refuses the old order. Run `lwpt install --offline`, review and commit the result, and check it with `lwpt install --frozen`. Move the CLI on your machine and in CI together. If two directories contain a unit of the same name, check which one is used now (#542).
- **Unknown manifest keys are errors.** A misspelled or unknown key in a known table of the root `lwpt.toml` stops every command until you correct or remove it. `health`, `lint` and `duplication` check workspace manifests the same way. LWPT also refuses `[[...]]` for its own tables (#545, #685).
- **Package names contain only letters, digits, `-` and `_`.** This applies to every key in `[dependencies]` and `[dev-dependencies]` and to workspace packages, because each name becomes a directory. Rename others, such as `my.lib`, and delete their entry from `lwpt.lock` before you install. `lwpt registry publish` refuses such names too (#702).
- **A downloaded package uses only its own directories.** Its local sources have to be inside it and spelled as the directories are named, and the directories in its `[package].units` have to stay below `.lwpt/modules`. In every dependency, `units` refuses `$` except for a compiler macro such as `$fpctarget`, and a space or comma at the start or end of a path part (#702).
- **A dependency that contains other packages now passes `lwpt install --frozen`.** Run `lwpt install` once and commit `lwpt.lock` (#702).
- **Rename `[patch]`, `[lint]` and `[registry]` run tasks.** All three are command names and are now reserved (#537, #541, #543).
- **Library build entries need `kind = "library"`.** An entry whose source is a `library` stops without it. The published file then gets its platform's name: `output = "build/engine"` becomes `build/libengine.so` on Linux. Leave `lib` out of `output`, or give the full file name with its extension (#643).
- **`lwpt test` compiles with development checks.** Range checks, stack checks and assertions are on by default, so a test can fail on an error that went unnoticed. To turn only the checks off, set `-Cr-`, `-Ct-` and `-Sa-` in `[test] flags`. `--mode release` also optimizes and defines `PRODUCTION` (#684).
- **Each test program has its own temporary directory.** A program that hands files to another one through the system's temporary directory needs another place for them. The directory starts empty and is deleted when the program ends, so files that a hook or a CI step prepares or collects need another place too (#611).
- **`lwpt test` refuses a target other than this machine's,** also one that would run through emulation. Unset `FPC_TARGET_CPU` and `FPC_TARGET_OS` for tests when they name one (#607).
- **Version ranges follow node-semver.** `> 1.2.3` and `^1.5.0-rc.1` were misread, so a corrected range can select another version and a malformed one now fails. Run `lwpt install` when a frozen install reports an excluded version. The `semver` package follows the same rules, so in strict mode `V1.2.3` and `=1.2.3` are no longer versions (#615).
- **`lwpt outdated` and `lwpt update` keep a pin that is ahead of the latest tag** or cannot be compared with it. `outdated` no longer exits with 1 for such a pin (#619).
- **Run `lwpt agents` once if your `AGENTS.md` has its generated block.** The block is now three lines, and `lwpt agents --check` reports the old one as stale (#580).
- **Run `lwpt format` once.** `format --check` now also reports a conditional `inline` directive that is not on its routine's line. With `sort-uses = true`, units are now grouped by where they come from, so some move; review the diff and run your tests. `group-uses = false` sorts without grouping (#540, #681).
- **Check a registry's data directory before you restart it.** An origin or mirror now refuses directories that another account owns or can write to. Follow [directory access](https://github.com/frostney/lwpt/blob/1.0.0/docs/user/registry-deployment.md#directory-access) (#568).
- **A server reached by IP address needs that address as an IP entry in its certificate.** A DNS entry with the same digits no longer counts (#549).
- **Security: a dependency can no longer reach outside the project.** In every earlier version, `lwpt install` could replace a directory elsewhere on the machine or copy one into the project, because a dependency's manifest said so. See GHSA-g559-w2g5-wv2f (#702).
- **Security: HTTPClient 0.15.3 protects credentials and request text.** `Authorization`, `Cookie` and `Proxy-Authorization` no longer follow a redirect to another scheme, host or port, so also not from `http` to `https`: request the final URL. A credential in any other header still follows it; set `MaximumRedirects` to 0 for such a request. Line breaks and other control characters in headers and URLs are refused, and so are URLs that programs read differently: a host that is percent-encoded or not in ASCII, a backslash before the path, or an invalid port or IPv6 address. `lwpt registry publish` was not affected. See GHSA-73gc-v6jc-cc5c (#699).
- **HTTPClient 0.15.3 sends `lwpt-httpclient` as its default `User-Agent`**, not `GocciaScript/1.0`, and no longer has the unit `StringBuffer`. It also connects over IPv6, and resolves relative redirects as browsers do. On request it also offers HTTP/2 (with OpenSSL only), kept-open connections, compressed bodies and cancellation (#648, #649, #650, #691, #697).

### Breaking Changes

- feat(manifest)!: refuse an unknown key in the root manifest (#685)
- feat(test)!: compile test programs with the flags of a build mode (#684)
- feat(install)!: start 1.x with a single lock and manifest format (#545)

### Bug Fixes

- fix(install): keep every package inside the project's own directories (#702)
- fix(httpclient): keep credentials on the first origin, and refuse control characters in requests (#699)
- fix(build): give {item.output} the default output, and match the guides to what 1.0 does (#698)
- fix(httpclient): send the package name instead of GocciaScript as the default User-Agent (#697)
- fix(httpclient): compile for a target that is neither Unix nor Windows, and bracket an IPv6 host in connect errors (#694)
- fix(httpclient): test HTTP/2 with UnicodeString and drop an unused StringBuffer (#691)
- fix(hooks): give a script only its own arguments after InstantFPC options on Windows (#690)
- fix(lint): give each rule its own work budget (#679)
- fix(lint): accept an include that only an inactive branch reads (#678)
- fix(lint): bound the syntax in memory, not the size of the project (#672)
- fix(build): build a macOS library when an unread project-root file changes (#671)
- fix(semver): read versions and ranges as node-semver does (#615)
- fix(update): keep pins that are ahead of the latest tag (#619)
- fix(lint): read noinline and bare procedure values in every build (#644)
- fix(analysis): read FPC multi-line strings between apostrophes (#652)
- fix(analysis): read FPC multi-line backtick strings (#640)
- fix(cache): ignore project-root files that a compile cannot read (#638)
- fix(cache): recompile only the units that read a changed include (#637)
- fix(cache): store the resources that belong to compiled units (#636)
- fix(cache): reuse builds that link a library by name (#635)
- fix(cache): follow the comment mode that an include sets (#632)
- fix(workers): keep used worker tokens from child processes on macOS 26 (#656)
- fix(toml): refuse octal and binary integers beyond 64 bits (#614)
- fix(duplication): keep analysis time in step with the token count (#617)
- fix(lint): accept modifier words as names (#616)
- fix(cache): rebuild on changed FPC inputs and clarify 1.0 upgrades (#587)
- fix(cache): keep compiled units when a prerequisite's output is unchanged (#612)
- fix(test): refuse a target set through FPC_TARGET_* before compiling (#607)
- fix: hold Unix spawn guard until exec and report exec failures (#589)
- fix(format): keep split routine parameters and nested comments intact (#586)
- fix(cache): rebuild when a linked object or resource changes (#585)
- fix(cli): initialize dynamic-array Result before SetLength (#578) (#579)
- fix(core): keep backslashes in Unix file names (#575)
- fix(cache): recognize FPC 3.3.1 include trace lines (#573)
- fix(cache): keep producer-lease repair safe beside other repairs and producers (#571)
- fix(build): join the Windows heartbeat before freeing it (#570)
- fix(test): reuse a result published just before taking the cache lock (#569)
- fix(registry): verify directory access and publish through open handles (#568)
- fix(registry): stop retrying permanent publication failures (#567)
- fix(httpclient): handle high socket numbers, peer resets and IP certificates (#549)
- fix(format): follow comment modes in local Pascal includes (#546)
- fix(testing): run fixture cleanup once after a failed test (#558)
- fix(process): confirm macOS process group exit before reporting a signal error (#548)
- fix(install): make a missing INSTALL_DIR without sudo (#550) (#551)
- fix(compat): align compiler path priority and version dependency scans (#542)

### Documentation

- docs(testing): remove the generated test total (#647)
- docs: add Live verifier section with post-deploy docs check to DoD (#539)

### Internal

- test(httpclient): skip the live trust test when the network drops midway (#688)
- test: run the watch and test cache checks as two programs each (#665)
- test(compiler-driver): start the 500 ms limit once the escaped process exists (#664)
- ci(windows): give slow runners 30 minutes to finish the tests (#662)
- test(cache): split the unit reuse tests into three programs (#660)
- test(duplication): measure growth in processor time so a busy machine passes (#658)
- test(gitignore): pass with Git before 2.52 (#655)
- test(httpclient): finish a fixture connect that a signal interrupts (#627)
- ci(macos): reject direct OpenSSL dependencies before upload (#584)
- chore(skills): refresh project Agent Skills (#561)
- test(git): keep the shared-deadline test independent of sleep length (#577)
- test(scheduling): keep cached cancellation timing measurable (#566)
- test(cache): recognize verified hits after lease takeover (#560)
- test(httpclient): interrupt bounded TLS reads without a sender thread (#564)
- test(httpclient): synchronize the bounded read with the signal sender (#555)
- test(registry): allow concurrent readers of the verification fixtures (#556)
- chore(skills): refresh project Agent Skills (#492)
- chore(compat): define the 1.x contract and check packaged starters (#543)

### New Features

- feat(manifest): expand placeholders in a build entry's target (#683)
- feat(build): leave an entry out of a plain build with default = false (#682)
- feat(format): put {$IFDEF FPC}inline;{$ENDIF} on its routine's line (#681)
- feat(cli): add option kinds, parse rules and a Unicode build (#646)
- feat(build): build shared libraries as build entries (#643)
- feat(cache): share test units when the compiler command is FPC itself (#639)
- feat(cache): say in verbose output why nothing was reused (#634)
- feat(httpclient): keep connections open and speak HTTP/2 on request (#650)
- feat(httpclient): decode gzip, deflate and Brotli bodies on request (#649)
- feat(httpclient): cover GocciaScript's requests with one client (#648)
- feat(testing): add temp trees, code pages, error detail and silent runners (#642)
- feat(test): run postbuild commands on linked test programs (#613)
- feat(build): keep the linker map and object files for postbuild hooks (#620)
- feat(test): limit test programs and give each its own temp directory (#611)
- feat(hooks): tell build and test hooks the mode and target (#608)
- feat(agents): point AGENTS.md at the installed help (#580)
- feat(test): report where each test program spends its time (#552)
- feat(lint): run local interpreted rules on selected Pascal syntax (#541)
- feat(format): group units by compiler and project origin (#540)
- feat(install): capture and replay local dependency patches (#537)
- feat(format): select files, directories and globs (#536)

### Performance

- perf(build): speed up FPC tests and generate constant-only versions (#544)
- perf(build): reuse verified FPC units after source edits (#538)
## [0.12.1] - 2026-12-20

### Bug Fixes

- fix(watch): tolerate concurrent ignore-file deletes and Windows contention (#534)
## [0.12.0] - 2026-12-16

### Upgrade notes

- **Rename `[deps]` and `[affected]` tasks before upgrading.** `lwpt deps` and `lwpt affected` reserve `deps` and `affected` (including case variants) as command names when `lwpt.toml` loads, even for unrelated commands; rename any existing `[deps]` or `[affected]` run task and update its callers (#519, #521).
- **Rename any `[dev-dependencies]` task before upgrading.** `[dev-dependencies]` is now a manifest dependency section (included for the current project and its workspaces only) and is reserved as a task name; rename any existing `[dev-dependencies]` task and update its callers (#512).
- **HTTPClient 0.10.0 adds bounded client TLS reads and nonblocking polls.** Consumers can call `TransportSecurityReadBounded` on an established blocking client connection with no active session deadline to bound per-read waits or poll nonblockingly (`0` ms) while draining buffered plaintext/records and preserving partial TLS state across timeouts (#528).

### Bug Fixes

- fix(docs): put guides with the requested command options first (#533)
- fix: forward Unix signals only in the process that owns the pipe (#529)
- fix: verify generated compiler paths on every frozen install (#523)

### Documentation

- docs: show pinned LWPT setup in GitHub Actions (#517)
- docs: publish the LWPT guide and architecture decisions on GitHub Pages (#515)

### Internal

- test: pilot private reuse of verified FPC unit pairs (#525)

### New Features

- feat(httpclient): add bounded client TLS reads and nonblocking polls (#528)
- feat: watch build and test inputs across saves (#530)
- feat: explain how local changes affect Pascal builds and tests (#521)
- feat(registry): verify complete client proofs and restored archives (#520)
- feat: trace Pascal source dependencies without compiling (#519)
- feat(build): resolve Pascal unit siblings for the requested target (#516)
- feat(install): preview package files and honor author exclusions (#514)
- feat(build): run one published host executable (#513)
- feat(install): keep development dependencies local to the project (#512)
- feat(test): save command results and failed paths as JSON (#511)
- feat(analysis): apply health and duplication settings by path (#509)

### Performance

- perf(health): read file history in bounded batches (#524)
- perf(test): start two long end-to-end programs early in CI (#522)
- perf(install): skip excluded local file contents (#518)
## [0.11.0] - 2026-12-16

### Upgrade notes

- **Reusable results miss once.** Build and test-executable cache fingerprints now include the compiler's full build identity (`-iW` and `-iD`) and implicit project-root inputs, so the first `lwpt build` and `lwpt test` after upgrading recompile and store new entries (#493, #502).
- **`lwpt format` preserves authored `uses` order by default.** Projects that relied on automatic `uses` grouping and alphabetical sorting can opt back in with `[format] sort-uses = true` after checking unit initialization and name-resolution order (#507).
- **Dependency edits reject concurrent manifest or lock changes.** `lwpt add`, `lwpt remove` and `lwpt update` stop before publishing if `lwpt.toml` or `lwpt.lock` changed while planning the edit; move any `preinstall` hook that rewrites either file into a separate step first (#500).
- **`lwpt init` protects existing source files.** Fresh scaffolding now stops if `lwpt.toml` or the starter program already exists unless `--force` is passed, and `--force` requires the existing manifest to parse so configured module and archive directories stay protected (#496).
- **HTTPClient 0.9.0 adds bounded client TLS startup.** Consumers can call `StartBoundedTransportSecurity` and `TransportSecurityClearDeadline` to bound TLS negotiation and an opening exchange on a blocking socket without expiring long-lived connections; existing `StartTransportSecurity` overloads keep whole-request behavior (#497).

### Bug Fixes

- fix(format): preserve authored uses order by default (#507)
- fix(release): verify the six archives and run the packaged starter (#503)
- fix(build): include implicit project-root files in FPC results (#502)
- fix(hooks): isolate InstantFPC scripts and honor the Windows tool path (#501)
- fix(install): reject stale dependency edits before publication (#500)
- fix(init): preserve existing source files during scaffolding (#496)
- fix(build): key cached results on the compiler's full build, not only its release (#493)

### Internal

- ci: verify every discovered test runs in exactly one group (#508)
- refactor(install): share workspace matching across resolution and verification (#506)
- fix(ci): pin cross-compiler inputs and restore runner-specific paths (#499)
- fix(ci): run macOS tests with verified native FPC packages (#494)
- ci(skills): publish the weekly skills refresh as the skills App so its pull request checks run (#491)
- chore(skills): refresh project Agent Skills and move the weekly refresh to known-good-route 8ee85dc (#488)
- test(httpclient): give Secure Transport stale-keychain fixtures a live owner (#487)
- ci(skills): refresh the project skills every week from known-good-route in one draft pull request (#486)
- chore(skills): refresh project skills from known-good-route, so deliveries here go through to merged (#485)

### New Features

- feat(httpclient): bound TLS handshakes without expiring long-lived connections (#497)
- feat(cli): list build entries and tests before setup (#505)
- feat(init): adopt an existing Pascal program with --from (#504)

### Performance

- perf(build): resolve output exclusions once per input walk (#495)
## [0.10.1] - 2026-12-02

### Upgrade notes

- **Reusable results miss once.** The build and test-executable cache fingerprints now also hash every search directory the compile receives and the files a compiler profile's command reads, so the first `lwpt build` and `lwpt test` after upgrading recompile and store new entries. A search option with no fixed directory, such as a `..` after a `*` wildcard, keeps that compile off the cache: a build entry reports `cache miss: unbounded-inputs` and a test program `cache bypass: unavailable` (#450, #482).
- **Declare what a compiler wrapper reads.** A profile whose `command` names a file in the project counts that file automatically. Everything else the command reads that LWPT cannot see goes in the new `[compiler.profiles.<name>].inputs`: a linker order file or toolchain lock a wrapper opens, and a script run through an interpreter, such as `command = "instantfpc"` with `args = ["tools/wrap.pas"]`. Without it, a change to such a file alone still reuses the old result. See `docs/user/build-system.md` (#482).
- **Shared cache root must be yours.** On Unix, a cache root (`LWPT_CACHE_DIR` or the default) that another user can change is refused: `build` and `test` warn and compile without it, `install` uses project archives, and `repair` leaves it alone. Fix the path the warning names and empty the root, or point `LWPT_CACHE_DIR` at a fresh private directory; emptying alone does not help while the root's owner or mode, or a directory above it, is wrong. A `0755` root from an earlier release whose contents are yours is tightened to `0700` (#481).
- **Test discovery skips what Git ignores.** `lwpt test` skips paths the project's ignore files match and nested Git repositories (scratch checkouts, submodules, linked worktrees), and a selector naming such a path is refused. It reads the ignore files, not Git's index, so a tracked test program that matches an ignore pattern stops running: re-include it with a `!` pattern or move it (#454, #475).
- **A test run whose inputs change mid-run is void.** The program that notices reports `VOID` with the changed file, pending and running programs are cancelled, and `lwpt test` exits 1. A test or profile driver that writes scratch files into a project-root file or a selected program's source directory now voids the run: write them to a temporary directory instead (#445).
- **Staleness-gated hooks run until they have a run record.** A hook or run task with `inputs` and `output` now skips only when a successful run in this checkout recorded its definition, inputs and output, kept under `.lwpt/sessions/hook-runs/`. The first command that reaches it after upgrading, and the first in a fresh clone, therefore runs it even when the committed output is newer than every input, so its command must be available. An output that cannot keep a record, such as one two runs produced at once, runs again next time. On Windows, an `output` that is a symbolic link or junction fails before the command runs (#443, #472).
- **Older sessions' staging is pruned.** When a build or test finishes, pass or fail, it removes the executables, units and candidates of each entry or test program it staged from the project's older inactive sessions; logs, `failure.txt` and the session state stay. Copy anything you need from an earlier failed session before running again. Sessions an earlier LWPT wrote record no project identity, so they are kept and a warning names them; `lwpt repair` removes them, logs included (#439).
- **Plain `lwpt install` prunes the replaced archive.** After a hand-edited version bump, the old archive leaves `.lwpt/archives/`, as with `add` and `update`; commit the deletion (#477, #459).

### Bug Fixes

- fix(cache): hash files a compiler profile's command reads (#482)
- fix(cache): refuse a shared cache root another user can change (#481)
- fix(process-tree): end managed trees when any command is interrupted (#480)
- fix(install): prune the archive a plain install replaces (#477)
- fix(hooks): keep no record for overlapping runs of one gated output (#472)
- fix(test): stop test discovery at nested Git repositories (#475)
- fix: speed up SHA-256 verification on Windows (#471)
- fix(core): speed up SHA-256 verification on Linux (#468)
- fix(build): keep FPC capability probe timings in session logs (#462)
- fix(cache): never follow a link below the shared cache root (#465)
- fix(registry): keep checkpoint reads independent of lease heartbeats (#464)
- fix(install): speed up dependency tree verification on macOS (#461)
- fix(install): prune replaced archives on in-range updates (#459)
- fix(repair): speed up shared-cache hashing on macOS (#458)
- fix(registry): keep serve's error output on standard error on macOS (#452)
- fix(test): fingerprint every search directory the compile receives (#450)
- fix(repair): upgrade a v3 lock before shared-cache recovery and name every file to restore (#453)
- fix(test): skip Git-ignored paths in test discovery (#454)
- fix(process): keep a child's pipe ends out of concurrently spawned siblings (#449)
- fix(test): void a run whose compiler inputs change after it starts (#445)
- fix(hooks): regenerate an output that no longer matches its last run (#443)
- fix(test): remove a program's superseded binary from older retained sessions (#439)
- fix(build): give compiler probes the compile deadline instead of a fixed 30 s (#441)
- fix(workers): waiting for a worker slot no longer rewrites coordinator state on every poll (#438)

### Documentation

- docs: correct drift found while preparing the next release (#483)

### Internal

- test: report loopback fixture startup failures promptly (#470)
- test(cache): count hit and admission work instead of timing it so a loaded runner cannot fail the 20 000-object case (#447)
## [0.10.0] - 2026-11-12

### Upgrade notes

- **An option value spelled `help` is a value.** `lwpt` and any program built on the `cli` package give `help` to the option that takes it instead of printing the command's help. `lwpt build --mode help` reports an invalid mode, and `lwpt registry init --data-dir help` initializes a directory named `help` (#425).
- **Hosts moving from `cli` 0.6.0 to 0.13.0.** `TOptionBaseList` is gone: a host that names it declares `TObjectList<TOptionBase>` from `Generics.Collections` itself (#426). Command help lists an option's short name (#416), and every new host setting is off by default. See `docs/user/cli-package.md`.

### Bug Fixes

- fix(httpclient): compile the OpenSSL loader with FPC 3.2.4 (#434)
- fix(cli): never read an option value spelled help or -h as a help request (#425)

### Documentation

- docs: sync the cli guide with shipped behavior for 0.10.0 (#435)

### Internal

- test(httpclient): prove the macOS anchor pass is offline without relying on trustd's fetch policy (#430)
- test(cache): count admission work instead of timing it so a slow runner cannot fail the flat-cost case (#418)

### New Features

- feat(cli): let a host match command names exactly (#433)
- feat(cli): let a host make words after a top-level flag usage errors (#431)
- feat(cli): let an option tell --name= from --name, and add an optional-value option (#428)
- feat(cli): let a host make unknown single-dash words usage errors (#427)
- feat(cli): list an option's short name in command help (#416)

### Performance

- perf(cli): keep Generics.Collections out of every host of the package (#426)
## [0.9.0] - 2026-11-11

### Upgrade notes

- **`--` ends option parsing.** `lwpt` and any program built on the `cli` package now read `--` after a command name as the end-of-options marker instead of rejecting it as an unknown option. `lwpt health --` runs as it does without arguments, and an argument after `--` is a positional, so commands that take none still refuse it (#410).
- **Hosts moving from `cli` 0.5.1 to 0.6.0.** Top-level help no longer prints LWPT's tagline: set `Description` to print the host's own. A command named `run` no longer dispatches the subcommand its first argument names unless it sets `AliasesSubcommands`. See `docs/user/cli-package.md` (#410).

### Documentation

- docs: sync the cli guide and release steps with shipped behavior for 0.9.0 (#413)

### Internal

- test(httpclient): keep the macOS certificate-retrieval control observable under trustd's SSRF policy (#412)

### New Features

- feat(cli): let any host program build its whole command line on the subcommand registry (#410)
## [0.8.1] - 2026-11-03

### Upgrade notes

- **Shared cache at its budget.** The first command that adds to a full shared cache after upgrading measures it once and evicts down to 90% of `LWPT_CACHE_MAX_BYTES` (9 GiB of the default 10 GiB). Later admissions read a small usage ledger (`lifecycle/usage`) instead of walking the cache, so `--no-cache` is no longer needed to avoid the slowdown, and no `lwpt repair` is required (#405, #406).
- **Mixed versions.** Older lwpt binaries can keep sharing the cache. Their index writes make 0.8.1 distrust its ledger and measure again, and they still enforce the budget themselves, but they keep their own slow admissions until they are upgraded.

### Bug Fixes

- fix(process): retain buffered termination acknowledgements at the deadline (#402)
- fix(test): end simulated crash children without finalization (#395)

### Documentation

- docs: sync documentation and records with shipped behavior for 0.8.1 (#407)
- docs(orchestration): record review reports in the PR body and name no reviewer model (#400)
- docs: split documentation into user and contributor guides (#396)
- docs: post-release 0.8.0 pins, image defaults, and heading-less tag upgrade notes (#394)

### Internal

- ci: run the full matrix on every PR and retire pr.yml and the manual full-CI rule (#403)
- chore(skills): sync provisioned skills (#398)

### Performance

- perf(cache): judge admissions from a usage ledger and evict to a low-water mark (#406)
## [0.8.0] - 2026-10-05

### Upgrade notes

- **Lockfile schema v4 (breaking).** 0.8.0 reads only schema v4 lockfiles, which use a framed tree digest (ADR-0052). `install`, `add`, `remove`, `update` and `outdated` refuse a v3 `lwpt.lock`. Run `lwpt repair` once in each project and commit the updated `lwpt.lock` (#355).
- **Upgrade every lwpt install, including pinned ones.** A 0.7.0 `lwpt build` or `lwpt test` can wedge the shared per-user worker budget. It writes a request with `pid=0` and empty `lease-tokens` that claims the whole budget, which stalls every other lwpt on the machine. 0.8.0 can't wedge this way (#312). If a pre-0.8.0 run hangs with such a request, terminate it: its PID is the prefix of the request's file name.
- **Leftover 0.7.0 install locks.** `lwpt repair` now reclaims `.lwpt/install.lock` only when a kernel record lock proves its owner has exited (ADR-0053). A lock left by a crashed 0.7.0 install has no such record, so repair names the file. Delete it by hand once no install or repair is running for the project.

### Bug Fixes

- fix(repair): reclaim the install lock only from a provably dead owner and hold it while recovering (#392)
- fix(registry): wipe the TLS identity password on every platform (#390)
- fix(registry): share delete access on Windows reads and never treat transient state absence as fresh (#383)
- fix(test): make lwpt test --inventory work on the repository and explain failures (#382)
- fix(install): verify local and workspace snapshots against their sources under --frozen (#379)
- fix(hooks): judge hook and task staleness by full-resolution modification times (#369)
- fix(build): make the stamp-version hook safe under concurrent self-builds (#362)
- fix(core): address toolkit state by extended-length paths on Windows (#364)
- fix(build): serialize version-include generation across concurrent builds (#360)
- fix(httpclient): verify TLS trust anchors offline so SChannel never blocks on network retrieval (#346)
- fix(test): join test workers before freeing what they share (#341)
- fix(process-tree): stop and join signal forwarders before runtime shutdown (#337)
- fix(build): self-host on Windows: bootstrap writes lwpt.exe and rebuilds replace the running image (#336)
- fix(install): end crash-injection seams without running finalization (#332)
- fix(install): extract archives without paszlib's 255-character path limit (#328)
- fix(workers): detect the Linux online processor count for the default budget (#325)
- fix(format): keep comments and strings out of the rename passes (#307)
- fix(install): harden git-host fetches against redirects, moved tags and test seams (#308)
- fix(test): wait for BuildFairness children to release their handles on Windows (#311)
- fix(process): let a child that closes stdin early decide the result (#305)
- fix(workers): keep coordinator state readable when children inherit locks (#312)
- fix(process-tree): accept Darwin's spurious setpgid EPERM once the group exists (#310)
- fix(build): preserve FIFO position while polling worker capacity (#296)
- fix(workers): detect the macOS logical CPU budget (#295)
- fix(cli): improve help discovery and consumer documentation (#293)
- fix(test): transfer PID payload read ownership in TestScheduling (#291)
- fix(format): preserve uses clauses that carry comments (#289)
- fix(process-tree): harden Windows pipe validation (#290)
- fix(cache): prevent inherited locks and isolate Ctrl-Break delivery (#273)
- fix(cache): recover repeated staged verification interrupts (#272)
- fix(cache): retry transient staged verification opens (#265)
- fix(test): transfer WorkerBudget marker ownership (#263)
- fix(cache): preserve transitive build references (#259)

### Documentation

- docs: sync documentation and records with shipped behavior for 0.8.0 (#391)
- docs(registry): container deployment guide and registry end-to-end matrix (#56) (#357)
- docs(adr): propose lockfile schema v4 with a framed tree digest (ADR-0052, #352) (#353)
- docs(adr): propose registry dependency sources (ADR-0051, #62) (#340)
- docs(adr): propose ADR-0049 registry remote publication (#54) (#334)
- docs(orchestration): cap lane waits at five minutes (#326)

### Internal

- test: bound every child-process wait in test code and guard it (#368)
- test(httpclient): move the retrieval recorder below every ephemeral port range (#373)
- test: share delete access when reading files a live writer may be renaming on Windows (#371)
- test(registry): relocate publication origins and bound every registry child wait (#363)
- test: hand cross-process payloads over through their completion marker, and guard the pattern (#359)
- test(support): give tarsynth gzip temp files unique names (#354)
- test(registry): start Registry.E2E servers on kernel-chosen ports (#348)
- ci(windows): compile x86_64-win64 test programs as win64 (#335)
- ci: replace managed delivery with the known-good-route skills (#315)
- test(cache): bound the scale test relative to one cache walk (#327)
- chore(skills): refresh known-good-route workflows (#304)
- ci: run the full test queue so one run reports every failure (#306)
- chore(ci): inherit CodeRabbit's central frostney config (#298)
- test: expose Darwin scheduling failures (#277)
- fix(ci): extend focused scheduling diagnostic budget (#261)
- ci: add trusted Linux scheduling observability (#270)
- fix(delivery): accept exact no-code review skips (#267)
- test: stabilize scheduling fixture startup (#256)
- test(cache): preserve ObjectStore child failure diagnostics (#252)
- test: make sibling fanout proof structural (#255)
- test: stabilize scheduling fixture phases (#251)

### New Features

- feat(registry): bound the per-user registry document store (#366)
- feat(registry): publish packages with registry dependencies (#62, ADR-0049 decision 4 lift) (#356)
- feat(install): lockfile schema v4 with a framed tree digest (ADR-0052) (#355)
- feat(registry): lwpt registry publish client (#54 slice 3) (#350)
- feat(install): verify and restore registry dependencies under --frozen and --offline (#62 slice B, #226) (#351)
- feat(install): consume registry dependencies online (#62 slice A) (#344)
- feat(registry): authenticated remote publication, server side (#54 slice 2) (#343)
- feat(archive): canonical tar.gz writer, bounded zip reader, and publication archive validation (#54 slice 1) (#342)
- feat(httpclient): outbound TLS client options (trust anchors, client identity, insecure mode, peer certificate) (#339)
- feat(registry): enforce a maximum checkpoint lifetime and a clock-rollback floor (#333)
- feat(registry): add verified read-only mirrors and signed key rotation (#292)
- feat(install): accept commit pins only when reachable from upstream refs (#316)
- feat(registry): add self-hosted content-addressed origin (#253)
- feat(install): add locked offline materialization (#283)

### Performance

- perf(cache): load the lifecycle index and judge admissions in near-linear time (#297)
## [0.7.0] - 2026-08-23

### Bug Fixes

- fix(release): align preparation with shipped behavior (#246)
- fix(delivery): open review only after PR is ready (#240)
- fix(test): observe sibling cancellation fanout (#228)
- fix(review): include tests in Macroscope correctness (#233)
- fix(build): retry Win32 version-include replace (#230)
- fix(test): avoid waiting for inherited pipe EOF (#224)
- fix(cli): reject unexpected positional arguments (#220)

### Internal

- chore(skills): install agent-writing (#245)
- chore(skills): refresh project workflows (#244)
- ci: bridge selector-driven test routes (#243)
- ci: add reusable LWPT dependency updater (#231)
- test: capture Darwin scheduling recurrence evidence (#218)

### New Features

- feat(build): focus routine progress output (#242)
- feat(test): keep grouping in userland (#241)
- feat(test): cache verified executables (#234)
- feat(cache): bound shared cache lifecycle (#225)
- feat(deps): give consumers a sanctioned way to bump git-host packages (#229)
- feat(cache): coalesce producer misses (#222)
- feat(build): cache verified build results (#221)
- feat(install): add per-user dependency archive CAS (#219)
## [0.6.1] - 2026-08-15

### Bug Fixes

- fix(release): require installer checksum verification (#216)
- fix(ci): run default scheduling diagnostic (#215)
- fix(test): hand off WorkerBudget marker reads (#206)
- fix(process-tree): reconcile exited Windows jobs (#210)
- fix(test): stabilize Windows scheduling fixtures (#203)
- fix(test): bind nested scheduling acknowledgement (#200)

### Internal

- ci: bound native test jobs (#199)
- ci: prune no-op delivery observer events (#202)
- refactor(delivery): use native admission job (#197)

### Other Changes

- Validate Chocolatey FPC retry success
## [0.6.0] - 2026-08-12

### Bug Fixes

- fix(httpclient): harden socket waits and chunk bounds (#183)

### Documentation

- docs: align release readiness contracts (#195)
- docs(release): reuse integrated CI evidence (#189)
- docs(testing): correct HTTPClient test count (#182)

### Internal

- chore: refresh workflow skills and repair full-CI finalization (#194)
- ci: tolerate absent Windows compiler roots (#193)
- ci: make cross-platform proof progressive (#192)

### New Features

- feat(test): verify runtime registration inventory (#191)
- feat(delivery): discover active review adapters (#190)
- feat(test): select test paths and globs (#185)
- feat(httpclient): native SChannel server TLS on Windows (win64 + win32) (#184)
- feat(build): allow relocating session staging (#181)
- HTTPClient: add POST support on a body-capable request core (#180)
- feat(manifest): expose declarative schema (#179)
- feat(test): support manifest compiler flags (#177)
- Unify direct commands and compiler targets (#176)
## [0.5.1] - 2026-08-10

### Bug Fixes

- fix(install): pin the frozen constraint fingerprint to LF line endings (#168)
- fix(testing): fail the process by default when a suite fails (#167)
- fix(test): synchronize concurrency fixtures (#173)

### Internal

- ci: add managed delivery orchestration (#166)
## [0.5.0] - 2026-08-04

### Bug Fixes

- fix(process): preserve Windows job assignment ordering (#157)
- fix(worker-budget): make delegation handoff atomic (#152)
- Skip writer threads for empty process input (#151)
- Retry concurrent worker-budget state-root creation (#139)

### Documentation

- docs: remove stale analysis roadmap links (#163)

### Internal

- chore: reconcile release preparation findings (#164)
- chore(skills): add run-retro workflow (#162)
- test(build): expose raw status on observable failure (#147)
- test(process): make missing-ack cancellation deterministic (#158)
- refactor(process): type Windows process-tree state (#150)
- test(worker-budget): expose delegation failure state (#143)
- refactor(output): share typed progress reporting (#144)
- test(compiler): await Windows proxy release (#146)
- Run HTTP mock-server regressions natively on Windows (#130)
- ci: gate stacked PR validation (#129)

### New Features

- Acknowledge nested process-tree termination (#155)
- Forward Windows console cancellation (#154)
- Add universal silent output mode (#149)
- Add the typed output event foundation (#136)
- Harden TLS server identity lifecycle (#148)
- Add Lakon compiler driver (#142)
- Add Delphi compiler driver (#140)
- Add Blaise compiler driver (#141)
- Add deterministic HTTP fetch-failure tests (#131)
- Report Pascal complexity and Git health hotspots (#138)
- Detect Type-2 duplication across typed Pascal regions (#137)
- Expose root-owned compiler profiles and embedding defaults (#132)
- Resolve one dependency version across the full graph (#134)
- Bound encrypted TLS handshake buffering (#135)
- Add the shared Pascal analysis foundation (#133)
- feat(cli): report subcommand completion timings (#128)
## [0.4.0] - 2026-08-01

### Bug Fixes

- fix(test): retry transient worker scratch cleanup (#124)
- fix(test): classify latest-release resolution failures (#119)
- fix(core): normalize tree-hash path separators for cross-platform lockfiles (#116)
- fix(format): exclude toolkit state by default (#111)

### Internal

- chore: synchronize release readiness contracts (#125)
- ci: restore Windows E2E and frozen installs (#123)
- ci(pr): gate e2e on the Linux leg and add a native aarch64-darwin leg (#115)

### New Features

- feat(build): support per-target compiler flags (#121)
- feat(init): adopt existing manifests (#120)
- feat(build): move FPC compilation and capability probing behind the driver seam (#118)
- feat(workers): fall back to a repo-local state dir when the default is unwritable (#117)
## [0.3.0] - 2026-07-21

### Bug Fixes

- fix(test): repair the two post-#84 main failures (Linux TLS close, darwin fpc-proxy misroute) (#105)
- fix(core): keep sibling tmp paths of bare filenames in current directory (#91)
- fix(test): surface nested-run failures in TestScheduling via shared diagnostics (#104)
- fix(test): contention-robust, self-diagnosing BuildSessions concurrency barriers (#103)
- fix(test): widen BuildSessions concurrency-barrier windows to stop main flaking (#101)
- fix(core): guarantee fresh MakeTmpPath results under same-window calls (#79)
- fix(test): isolate integration-test scratch directories per invocation (#80)
- fix(build): report nonzero compiler exits dropped by TProcess on unix (#69)
- fix(test): remove Windows worker-budget races (#68)

### Documentation

- docs: 0.3.0 release-preparation truth sync (#110)
- docs: add retro gates from the PR #105 root-cause session (#106)
- docs: define product direction and delivery gates (#57)

### Internal

- ci(release): stamp the tag version with a host-linkable FPC (#114)
- test: apply codex-review findings on the #105 fixes (#108)
- refactor(run): derive list-mode subcommand aliases from the live registry (#94)
- refactor(test): derive suite descriptions from PROJECT_NAME (#82)
- ci: harden release governance (#63)
- chore(skills): update project skill set (#26)

### New Features

- feat(agents): add agents subcommand generating the AGENTS.md command reference (#93)
- feat(build): schedule targets in parallel (#67)
- feat(build): define compiler-neutral build requests (#66)
- feat: run test programs in parallel with numeric bail (#65)
- Support valued and attached short CLI options (#59)

### Other Changes

- Server-side accept TLS: memory-BIO, PKCS#12, nonblocking handshake (#70) (#84)
- Process-tree cascade termination (#73) + observable parallel work (#41) (#83)
- Keep compiler staging paths within FPC's 255-character limit (#75)
- Specify the decentralized HTTP registry protocol (#58)
- Isolate build sessions and publish outputs atomically (#60)
- Coordinate a machine-wide worker budget (#61)
## [0.2.0] - 2026-06-24

### Bug Fixes

- Fix Windows build break and harden install-time tree walks (#21)
- Fix nested-manifest discovery, multi-target build, and [format] exclude for hidden dirs (#17)
- Fix Windows name resolution collisions (#15)

### New Features

- Add lwpt add/remove subcommands (ADR-0019) (#20)
- Add pre-merge Windows compile signal to pr.yml (win64 cross-compile) (#23)
- Add Windows bootstrap smoke to CI (#14)

### Other Changes

- more more skills
- Guard CopyDirTree and archive-link materialization against directory cycles; dedup hash helpers (#22)
- Upgrade build --clean to whole-tree artefact sweep with stale-artefact retry hint (#18)
- Isolate FPC unit output per build target and mode (#19)
- Regenerate lwpt.lock and gate PRs on install --frozen (#16)
- Deepen install transaction architecture (#13)
## [0.1.0] - 2026-06-04

### Bug Fixes

- Skip live-network e2e tests on transient host downtime (#10)

### Other Changes

- Install-script e2e smoke (latest-resolving) + stamp release version from tag (ADR-0018) (#11)
## [0.1.0-rc.2] - 2026-06-02

### Bug Fixes

- Fix release archive format for macOS targets (#8)
## [0.1.0-rc.1] - 2026-06-01

### Bug Fixes

- Fix Windows SChannel archive fetches (#5)
- Fix CI output paths and module link handling (#1)

### Internal

- Update skills (#4)

### Other Changes

- Align release tag examples with SemVer 2.0.0 canonical form (#6)
- Rescope CI FPC packages slice for LWPT (#2)
- Initial version
- Initial commit

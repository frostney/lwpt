{ CLIOptions.Test — spawn ./build/lwpt with various argv shapes
  and assert on exit codes + stdout/stderr.

  Lives in the repository's integration group because it covers the built
  binary: how LWPT's own command registration, handlers and exit codes
  answer an argv. The parser's and the registry's own rules are covered
  by the cli package's tests.

  Coverage:

    - `lwpt --help` and `lwpt -h` (alias) → exit 0, stdout lists every
      registered subcommand. Catches accidental subcommand removal +
      help formatting regressions.
    - `lwpt unknownsubcommand` → exit 1, stderr names the unknown
      subcommand, the help that follows goes to stdout. Catches "silent
      fallthrough" regressions where an unknown verb does nothing.
    - The other registry defaults LWPT keeps: a bare `lwpt` prints help
      and exits 0, and an unknown option exits 1.
    - `--` ends option parsing: what follows is positional, including
      option and help spellings.
    - `lwpt build --mode release <scratch project>` → the space-separated
      option-value regression. CLI.Parser accepts the space-separated
      form (`--mode release`) for plain string/integer options as well
      as the equals form (`--mode=release`); both are tested so any
      divergence between the two shapes is caught.
    - `lwpt build --mode invalid` → exit != 0; the mode value is
      validated by the build subcommand itself (not the parser), so
      this catches regressions in BOTH parsing + the validation step.

  Scratch project: built in-test under an invocation-private root with
  a minimal lwpt.toml + one trivial source. Not committed; gets wiped
  and regenerated on each test run. }

program CLIOptions.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  Classes,
  {$IFDEF MSWINDOWS}
  Process,
  {$ENDIF}
  SysUtils,

  Platform,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch;

type
  TCLIOptionsE2E = class(TTestSuite)
  private
    FOrigDir, FScratch: string;
    procedure SetupScratchProject;
  protected
    procedure BeforeAll; override;
    procedure AfterAll;  override;
  public
    procedure SetupTests; override;
    procedure TestHelpListsAllSubcommands;
    procedure TestShortHelpAlias;
    procedure TestUnknownSubcommandExitsOneWithHelpOnStdout;
    procedure TestBareInvocationPrintsHelpAndSucceeds;
    procedure TestUnknownOptionExitsOne;
    procedure TestEndOfOptionsMarkerMakesLaterArgumentsPositional;
    procedure TestBuildModeSpaceSeparatedValueParses;
    procedure TestBuildModeEqualsSeparatedValueParses;
    procedure TestBuildModeInvalidValueExitsNonZero;
    procedure TestInstallRejectsUnexpectedPositionalBeforeSideEffects;
    procedure TestFormatValidatesSelectorsBeforeSideEffects;
    procedure TestFormatSelectorUnion;
    procedure TestFormatSelectorBoundaries;
    procedure TestFormatStorageAndAliases;
    procedure TestRepairRejectsUnexpectedPositionalBeforeSideEffects;
    procedure TestInitRejectsUnexpectedPositionalBeforeSideEffects;
    procedure TestVerboseFlagIsLongOnly;
    procedure TestSubcommandHelpSurface;
    procedure TestSuccessfulCommandReportsCompletion;
    procedure TestFailedCommandReportsCompletion;
    procedure TestRunAliasReportsResolvedCommand;
    procedure TestSilentSuccessEmitsOnlyCompletion;
    procedure TestSilentFailureReplaysDiagnosticBeforeCompletion;
    procedure TestSilentFormatCheckRetainsEvidenceAfterWarning;
    procedure TestSilentVerboseConflictIsRejected;
    procedure TestSilentRunAliasUsesResolvedCommand;
    procedure TestSilentRunTaskSuppressesSuccessfulChildOutput;
    procedure TestSilentRunTaskReplaysFailedChildOutput;
    procedure TestSilentBuildReplaysFailedCompilerOutputOnly;
    procedure TestSilentNoBuildEntriesRetainsFailureAfterWarning;
    procedure TestSilentInteractiveInitIsRejected;
    procedure TestTestSelectsOneExactFile;
    procedure TestTestSelectsDirectoryRecursively;
    procedure TestTestSelectsGlobAndDeduplicatesUnion;
    procedure TestTestSelectorRunsMatchingProgramRegardlessOfPath;
    procedure TestTestWithoutSelectorsRunsCompleteDiscovery;
    procedure TestPretestCannotAddTestPrograms;
    procedure TestInvalidTestSelectorsFailBeforePretest;
    procedure TestDiscoverySkipsGitIgnoredPaths;
    procedure TestDiscoverySkipsIgnoredPathsInSiblingUnitRoot;
    procedure TestSelectorNamingIgnoredPathIsRefused;
    procedure TestDiscoverySkipsNestedRepositories;
    procedure TestProjectWithGitFileDiscoversOwnTests;
    procedure TestSelectorInNestedRepositoryIsRefused;
    procedure TestInventorySkipsHooksAndTestBodies;
    procedure TestCommittedInventoryMismatchFailsActionably;
    procedure TestInventoryFailureReportsExitCodeAndOutput;
    procedure TestEmptyDiscoveryRejectsStaleInventory;
  end;

function CompletionPrefix(const ACommand, AStatus: string): string;
begin
  Result := ChangeFileExt(ExtractFileName(LwptBinaryPath), '') + ' '
    + ACommand + ': ' + AStatus;
end;

function CountOccurrences(const AText, ANeedle: string): Integer;
var
  Offset, FoundAt : Integer;
begin
  Result := 0;
  Offset := 1;
  while Offset <= Length(AText) do
  begin
    FoundAt := Pos(ANeedle, Copy(AText, Offset, MaxInt));
    if FoundAt = 0 then Exit;
    Inc(Result);
    Inc(Offset, FoundAt + Length(ANeedle) - 1);
  end;
end;

function NativeDisplayPath(const APath: string): string;
begin
  Result := StringReplace(APath, '/', PathDelim, [rfReplaceAll]);
end;

procedure TCLIOptionsE2E.SetupScratchProject;
begin
  ForceDirectories(FScratch + '/source');
  ForceDirectories(FScratch + '/scripts');
  ForceDirectories(FScratch + '/tests/integration/nested');
  ForceDirectories(FScratch + '/tests/e2e');

  WriteTextFile(FScratch + '/lwpt.toml',
    '[package]'#10 +
    'name = "cli-e2e"'#10 +
    'version = "0.0.0"'#10 +
    'units = ["source"]'#10 +
    ''#10 +
    '[build.hello]'#10 +
    'source = "source/hello.pas"'#10 +
    'output = "build/hello"'#10 +
    ''#10 +
    '[child-success]'#10 +
    'command = "instantfpc"'#10 +
    'args = ["scripts/child-success.pas"]'#10 +
    ''#10 +
    '[child-failure]'#10 +
    'command = "instantfpc"'#10 +
    'args = ["scripts/child-failure.pas"]'#10 +
    ''#10 +
    '[prebuild]'#10 +
    'successful = { command = "instantfpc", args = ["scripts/child-success.pas"] }'#10 +
    ''#10 +
    '[pretest]'#10 +
    'marker = { command = "instantfpc", args = ["scripts/pretest-marker.pas"] }'#10 +
    ''#10 +
    '[posttest]'#10 +
    'marker = { command = "instantfpc", args = ["scripts/posttest-marker.pas"] }'#10 +
    ''#10 +
    '[unknown-section]'#10 +
    'enabled = true'#10);

  WriteTextFile(FScratch + '/source/hello.pas',
    'program hello;'#10 +
    '{$mode delphi}{$H+}'#10 +
    'begin'#10 +
    '  WriteLn(''hello e2e'');'#10 +
    'end.'#10);

  WriteTextFile(FScratch + '/scripts/child-success.pas',
    'program ChildSuccess;'#10 +
    '{$mode delphi}{$H+}'#10 +
    'begin'#10 +
    '  WriteLn(''successful-child-output'');'#10 +
    'end.'#10);
  WriteTextFile(FScratch + '/scripts/child-failure.pas',
    'program ChildFailure;'#10 +
    '{$mode delphi}{$H+}'#10 +
    'begin'#10 +
    '  Write(''failed-child-output'');'#10 +
    '  Halt(7);'#10 +
    'end.'#10);
  WriteTextFile(FScratch + '/scripts/pretest-marker.pas',
    'program PretestMarker;'#10 +
    '{$mode delphi}{$H+}'#10 +
    'var Marker: Text;'#10 +
    'begin'#10 +
    '  Assign(Marker, ''pretest-ran.txt'');'#10 +
    '  Rewrite(Marker);'#10 +
    '  Close(Marker);'#10 +
    'end.'#10);
  WriteTextFile(FScratch + '/scripts/posttest-marker.pas',
    'program PosttestMarker;'#10 +
    '{$mode delphi}{$H+}'#10 +
    'var Marker: Text;'#10 +
    'begin'#10 +
    '  Assign(Marker, ''posttest-ran.txt'');'#10 +
    '  Rewrite(Marker);'#10 +
    '  Close(Marker);'#10 +
    'end.'#10);
  WriteTextFile(FScratch + '/source/Alpha.Test.pas',
    'program Alpha.Test;'#10 +
    '{$mode delphi}{$H+}'#10 +
    'begin'#10 +
    '  WriteLn(''alpha selected'');'#10 +
    'end.'#10);
  WriteTextFile(FScratch + '/tests/integration/nested/Beta.Test.pas',
    'program Beta.Test;'#10 +
    '{$mode delphi}{$H+}'#10 +
    'begin'#10 +
    '  WriteLn(''beta selected'');'#10 +
    'end.'#10);
  WriteTextFile(FScratch + '/tests/e2e/Gamma.E2E.Test.pas',
    'program Gamma.E2E.Test;'#10 +
    '{$mode delphi}{$H+}'#10 +
    'begin'#10 +
    '  WriteLn(''gamma selected'');'#10 +
    'end.'#10);
end;

procedure TCLIOptionsE2E.BeforeAll;
begin
  FOrigDir := GetCurrentDir;
  FScratch := CreateScratchRoot('cli-options-e2e');
  { Absolutise the binary path BEFORE we chdir into the scratch dir;
    LwptBinaryPath caches the path the first time SetLwptBinaryPath
    is called, and we want that resolution against the project root,
    not the scratch dir. }
  SetLwptBinaryPath(ExpandFileName('build/lwpt'));

  { Wipe + re-seed the scratch on each run. }
  RecursiveDelete(FScratch);
  ForceDirectories(FScratch);
  SetupScratchProject;

  { lwpt install in the scratch (writes lwpt.cfg from a 0-dep manifest). }
  RunLwpt(['install'], FScratch);
end;

procedure TCLIOptionsE2E.AfterAll;
begin
  SetCurrentDir(FOrigDir);
end;

procedure TCLIOptionsE2E.TestHelpListsAllSubcommands;
var R: TLwptResult;
begin
  R := RunLwpt(['--help']);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('install', R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('outdated', R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('update',  R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('build',   R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('deps',    R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('affected', R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('format',  R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('lint', R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('duplication', R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('test',    R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('repair',  R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('init',    R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('run',     R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('health',  R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('agents',  R.Stdout) > 0).ToBe(True);
  { Per ADR-0015, `export` is gone — verify it's NOT listed. }
  Expect<Boolean>(Pos('export',  R.Stdout) > 0).ToBe(False);
end;

procedure TCLIOptionsE2E.TestShortHelpAlias;
var R: TLwptResult;
begin
  R := RunLwpt(['-h']);
  { The short form must produce the same exit code as --help and
    list the subcommands. We don't byte-compare stdout because the
    formatter may evolve; we just assert on the load-bearing content. }
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('install', R.Stdout) > 0).ToBe(True);
end;

procedure TCLIOptionsE2E.TestUnknownSubcommandExitsOneWithHelpOnStdout;
var R: TLwptResult;
begin
  { LWPT keeps the registry's usage-error defaults: the code a failing
    command returns, the message on stderr, the help on stdout. }
  R := RunLwpt(['does-not-exist-as-a-subcommand']);
  Expect<Integer>(R.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('unknown command: does-not-exist-as-a-subcommand',
    R.Stderr) > 0).ToBe(True);
  Expect<Boolean>(Pos('usage: lwpt <command> [options]', R.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('usage:', R.Stderr) > 0).ToBe(False);
end;

procedure TCLIOptionsE2E.TestBareInvocationPrintsHelpAndSucceeds;
var R: TLwptResult;
begin
  R := RunLwpt([]);
  Expect<Integer>(R.ExitCode).ToBe(0);
  { LWPT's description leads the help. Its version flag is accepted
    without being listed, so the help has no options section. }
  Expect<Boolean>(Pos('lightweight Pascal toolkit', R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('lightweight Pascal toolkit', R.Stdout)
    < Pos('usage: lwpt <command> [options]', R.Stdout)).ToBe(True);
  Expect<Boolean>(Pos('install', R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('options:', R.Stdout) > 0).ToBe(False);
end;

procedure TCLIOptionsE2E.TestUnknownOptionExitsOne;
var R: TLwptResult;
begin
  R := RunLwpt(['build', '--does-not-exist'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('lwpt build: Unknown option: --does-not-exist',
    R.Stderr) > 0).ToBe(True);
end;

procedure TCLIOptionsE2E.TestEndOfOptionsMarkerMakesLaterArgumentsPositional;
var R: TLwptResult;
begin
  { Treat flags and help after the marker as literal selectors. }
  R := RunLwpt(['format', '--', '--check'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('format selector "--check"',
    R.Stderr) > 0).ToBe(True);

  R := RunLwpt(['format', '--', 'help'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('format selector "help"',
    R.Stderr) > 0).ToBe(True);
  Expect<Boolean>(Pos('usage:', R.Stdout) > 0).ToBe(False);
end;

procedure TCLIOptionsE2E.TestBuildModeSpaceSeparatedValueParses;
var R: TLwptResult;
begin
  { Space-separated option-value form: --mode release (a SPACE between
    the option and its value, not an =). The CLI.Parser accepts this
    shape for plain string options like --mode; the test pins the
    behaviour against regression. }
  R := RunLwpt(['build', 'hello', '--mode', 'release'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(FileExists(ExpectedExe(FScratch + '/build/hello'))).ToBe(True);
  Expect<Boolean>(Pos('build entries: hello', R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('build mode: release', R.Stdout) > 0).ToBe(True);
end;

procedure TCLIOptionsE2E.TestBuildModeEqualsSeparatedValueParses;
var R: TLwptResult;
begin
  { Sibling shape: --mode=release. Must produce the same outcome as
    the space-separated form; any divergence between the two shapes
    is a parser regression. }
  R := RunLwpt(['build', 'hello', '--mode=release'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(FileExists(ExpectedExe(FScratch + '/build/hello'))).ToBe(True);
  Expect<Boolean>(Pos('build entries: hello', R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('build mode: release', R.Stdout) > 0).ToBe(True);
end;

procedure TCLIOptionsE2E.TestBuildModeInvalidValueExitsNonZero;
var R: TLwptResult;
begin
  { An invalid value for --mode must exit non-zero. The mode value is
    validated by the build subcommand (not the parser), so this guards
    both the parse path AND the validation step. }
  R := RunLwpt(['build', 'hello', '--mode', 'totally-wrong'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
end;

procedure TCLIOptionsE2E.TestInstallRejectsUnexpectedPositionalBeforeSideEffects;
var
  MarkerPath: string;
  R: TLwptResult;
begin
  MarkerPath := FScratch + '/.lwpt/tmp/unexpected-positional-marker';
  WriteTextFile(MarkerPath, 'preserve');
  R := RunLwpt(['install', 'first-unexpected', 'version'],
    FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('lwpt install: unexpected argument "first-unexpected"',
    R.Stderr) > 0).ToBe(True);
  Expect<Boolean>(Pos('install takes no positional arguments', R.Stderr) > 0)
    .ToBe(True);
  Expect<Boolean>(FileExists(MarkerPath)).ToBe(True);
end;

const
  UnformattedProgram =
    'program hello;'#10 +
    '{$mode delphi}{$H+}'#10 +
    'procedure lowerCaseName; begin end;'#10 +
    'begin'#10 +
    '  WriteLn(''hello e2e'');'#10 +
    'end.'#10;

procedure TCLIOptionsE2E.TestFormatValidatesSelectorsBeforeSideEffects;
var
  OriginalSource, SourcePath, WrittenSource: string;
  R: TLwptResult;
begin
  SourcePath := FScratch + '/source/hello.pas';
  OriginalSource := ReadBinaryFile(SourcePath);
  WriteTextFile(SourcePath, UnformattedProgram);
  WrittenSource := ReadBinaryFile(SourcePath);
  try
    R := RunLwpt(['format', 'source/hello.pas', 'unexpected'], FScratch);
    Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
    Expect<Boolean>(Pos('format selector "unexpected"',
      R.Stderr) > 0).ToBe(True);
    Expect<Boolean>(Pos('matched no eligible source files', R.Stderr) > 0)
      .ToBe(True);
    Expect<string>(ReadBinaryFile(SourcePath)).ToBe(WrittenSource);
  finally
    WriteTextFile(SourcePath, OriginalSource);
  end;
end;

procedure TCLIOptionsE2E.TestFormatSelectorUnion;
var
  Dir, Original, First, Second, Third, Stem: string;
  R: TLwptResult;
begin
  Stem := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  Dir := FScratch + '/selected';
  First := Dir + '/src/top.pas';
  Second := Dir + '/src/nested/other.pas';
  Third := Dir + '/src/nested/keep.pas';
  WriteTextFile(Dir + '/' + Stem + '.toml',
    '[package]'#10'name = "focus"'#10'version = "1.0.0"'#10
    + 'units = ["src"]'#10'[format]'#10'include = ["src/**"]'#10);
  WriteTextFile(First, UnformattedProgram);
  Original := ReadBinaryFile(First);
  WriteTextFile(Second, UnformattedProgram);
  WriteTextFile(Third, UnformattedProgram);
  R := RunLwpt(['format', '--check', 'src/top.pas', '--silent'], Dir);
  Expect<Integer>(R.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('needs formatting: top.pas', R.Stderr) > 0).ToBe(True);
  Expect<Boolean>(Pos('other.pas', R.Stderr) > 0).ToBe(False);
  Expect<string>(ReadBinaryFile(First)).ToBe(Original);

  R := RunLwpt(['format', 'src/*.pas', './src/top.pas',
    'src/**/oth?r.pas'], Dir);
  if R.ExitCode <> 0 then Fail(R.Stderr);
  Expect<Boolean>(Pos('2 of 2 file(s) formatted', R.Stdout) > 0).ToBe(True);
  Expect<Boolean>((Pos('formatted: other.pas', R.Stdout) > 0)
    and (Pos('formatted: top.pas', R.Stdout) > Pos('formatted: other.pas', R.Stdout))).ToBe(True);
  Expect<Integer>(CountOccurrences(R.Stdout, 'formatted: top.pas')).ToBe(1);
  Expect<Integer>(CountOccurrences(R.Stdout, 'formatted: other.pas')).ToBe(1);
  Expect<Boolean>(ReadBinaryFile(First) <> Original).ToBe(True);
  Expect<Boolean>(ReadBinaryFile(Second) <> Original).ToBe(True);
  Expect<string>(ReadBinaryFile(Third)).ToBe(Original);

  R := RunLwpt(['run', 'format', 'src/top.pas', '--check'], Dir);
  Expect<Integer>(R.ExitCode).ToBe(0);
  R := RunLwpt(['format', '--check', 'src/'], Dir);
  Expect<Integer>(R.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('1 of 3 file(s) need formatting', R.Stdout) > 0).ToBe(True);
  R := RunLwpt(['format', 'src\nested'], Dir);
  if R.ExitCode <> 0 then Fail(R.Stderr);
  Expect<Boolean>(Pos('1 of 2 file(s) formatted', R.Stdout) > 0).ToBe(True);
  R := RunLwpt(['format', '--check'], Dir);
  Expect<Integer>(R.ExitCode).ToBe(0);
end;

procedure TCLIOptionsE2E.TestFormatSelectorBoundaries;
var
  Dir, Original, First, Excluded, ProtectedPath, Stem: string;
  R: TLwptResult;

  procedure Reject(const ASelector: string);
  begin
    if ASelector <> '' then
      R := RunLwpt(['format', 'src/top.pas', ASelector], Dir)
    else
    begin
      {$IFDEF UNIX}
      R := RunLwptRelay(Dir);
      {$ELSE}
      R := RunLwpt(['format', 'src/top.pas', '""'], Dir);
      {$ENDIF}
    end;
    if R.ExitCode = 0 then Fail('accepted selector "' + ASelector + '"');
    Expect<Boolean>(Pos('selector', R.Stderr) > 0).ToBe(True);
    Expect<string>(ReadBinaryFile(First)).ToBe(Original);
    Expect<string>(ReadBinaryFile(Excluded)).ToBe(Original);
    Expect<string>(ReadBinaryFile(ProtectedPath)).ToBe(Original);
  end;

begin
  Stem := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  Dir := FScratch + '/scope';
  First := Dir + '/src/top.pas';
  Excluded := Dir + '/src/omitted.pas';
  ProtectedPath := Dir + '/.' + Stem + '/vendored.pas';
  WriteTextFile(Dir + '/' + Stem + '.toml',
    '[package]'#10'name = "scope"'#10'version = "1.0.0"'#10
    + 'units = ["src", "' + StringReplace(Dir, '\', '/', [rfReplaceAll]) + '/src/.", "'
    + StringReplace(Dir, '\', '/', [rfReplaceAll]) + '/./.' + Stem + '"]'#10'[format]'#10
    + 'include = ["src/**"]'#10
    + 'exclude = ["src/omitted.pas"]'#10);
  WriteTextFile(First, UnformattedProgram);
  Original := ReadBinaryFile(First);
  WriteTextFile(Excluded, UnformattedProgram);
  WriteTextFile(ProtectedPath, UnformattedProgram);
  WriteTextFile(Dir + '/extra/no.pas', UnformattedProgram);
  {$IFDEF UNIX}
  Expect<Integer>(FpSymlink(PChar(Excluded), PChar(Dir + '/src/link.pas'))).ToBe(0);
  Reject('src/link.pas');
  Expect<Boolean>(DeleteFile(Dir + '/src/link.pas')).ToBe(True);
  {$ENDIF}
  MakeHardLink(ProtectedPath, Dir + '/src/alias.pas');
  Reject('src/alias.pas');
  Expect<Boolean>(DeleteFile(Dir + '/src/alias.pas')).ToBe(True);
  CreateDirectoryAlias(Dir + '/extra', Dir + '/src/linked');
  Reject('src/linked');
  Reject('src/linked/no.pas');
  Reject('');
  Reject('src/top.pas/.');
  Reject('src/top.pas/');
  Reject(First);
  Reject('C:\src\top.pas');
  Reject('../source/hello.pas');
  Reject('src/../src/top.pas');
  Reject('src/missing.pas');
  Reject(Stem + '.toml');
  Reject('extra');
  Reject('extra/no.pas');
  Reject('src/*.lpr');
  Reject('src/omitted.pas');
  Reject('.' + Stem + '/**');
  R := RunLwpt(['format', '**/*.pas'], Dir);
  if R.ExitCode <> 0 then Fail(R.Stderr);
  Expect<Boolean>(ReadBinaryFile(First) <> Original).ToBe(True);
  Expect<string>(ReadBinaryFile(Excluded)).ToBe(Original);
  Expect<string>(ReadBinaryFile(ProtectedPath)).ToBe(Original);
  Expect<string>(ReadBinaryFile(Dir + '/extra/no.pas')).ToBe(Original);
  {$IFDEF UNIX}
  WriteTextFile(Dir + '/src/one/two.pas', UnformattedProgram);
  WriteTextFile(Dir + '/src/one\two.pas', UnformattedProgram);
  try
    R := RunLwpt(['format', 'src/one\two.pas'], Dir);
    if R.ExitCode <> 0 then Fail(R.Stderr);
    Expect<Boolean>(ReadBinaryFile(Dir + '/src/one\two.pas') <> Original).ToBe(True);
    Expect<string>(ReadBinaryFile(Dir + '/src/one/two.pas')).ToBe(Original);
    WriteTextFile(Dir + '/src/a\..\file.pas', UnformattedProgram);
    R := RunLwpt(['format', 'src/a\..\file.pas'], Dir);
    if R.ExitCode <> 0 then Fail(R.Stderr);
    Expect<Boolean>(ReadBinaryFile(Dir + '/src/a\..\file.pas') <> Original).ToBe(True);
    WriteTextFile(Dir + '/src/one\two.pas', UnformattedProgram);
    WriteTextFile(Dir + '/' + Stem + '.toml',
      '[package]'#10'name = "scope"'#10'version = "1.0.0"'#10
      + 'units = ["src"]'#10'[format]'#10'include = ["src/**"]'#10
      + 'exclude = [''src/one\two.pas'']'#10);
    R := RunLwpt(['format', 'src/one\two.pas'], Dir);
    Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
    Expect<string>(ReadBinaryFile(Dir + '/src/one\two.pas')).ToBe(Original);
    Expect<string>(ReadBinaryFile(Dir + '/src/one/two.pas')).ToBe(Original);
    R := RunLwpt(['format', 'src/one/two.pas'], Dir);
    if R.ExitCode <> 0 then Fail(R.Stderr);
    Expect<Boolean>(ReadBinaryFile(Dir + '/src/one/two.pas') <> Original).ToBe(True);
    WriteTextFile(Dir + '/src/one/two.pas', UnformattedProgram);
    WriteTextFile(Dir + '/' + Stem + '.toml',
      '[package]'#10'name = "scope"'#10'version = "1.0.0"'#10
      + 'units = ["src"]'#10'[format]'#10'include = ["src/**"]'#10);
    Expect<Boolean>(DeleteFile(Dir + '/src/one\two.pas')).ToBe(True);
    Expect<Integer>(FpSymlink(PChar('absent'), PChar(Dir + '/src/one\two.pas'))).ToBe(0);
    R := RunLwpt(['format', 'src/one\two.pas'], Dir);
    Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
    Expect<string>(ReadBinaryFile(Dir + '/src/one/two.pas')).ToBe(Original);
  finally
    DeleteFile(Dir + '/src/a\..\file.pas');
    DeleteFile(Dir + '/src/one\two.pas');
  end;
  {$ENDIF}
end;

procedure TCLIOptionsE2E.TestFormatStorageAndAliases;
const
  Header = '[package]'#10'name = "aliases"'#10'version = "1.0.0"'#10;
var
  Dir, Manifest, Stem, First, Original, ProtectedPath, Ignored: string;
  R: TLwptResult;
  {$IFDEF MSWINDOWS}
  Child: TProcess;
  Command: RawByteString;
  Output, Errors: string;
  {$ENDIF}

  procedure Reject(const ASelector: string);
  begin
    R := RunLwpt(['format', 'src/a.pas', ASelector], Dir);
    if R.ExitCode = 0 then Fail('accepted "' + ASelector + '"');
    Expect<Boolean>(Pos('selector', R.Stderr) > 0).ToBe(True);
    Expect<string>(ReadBinaryFile(First)).ToBe(Original);
  end;

begin
  Stem := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  Dir := FScratch + '/aliases';
  Manifest := Dir + '/' + Stem + '.toml';
  First := Dir + '/src/a.pas';
  ProtectedPath := Dir + '/vendor/modules/pkg/message.pas';
  Ignored := Dir + '/src/ignored.pas';
  WriteTextFile(First, UnformattedProgram);
  Original := ReadBinaryFile(First);
  WriteTextFile(ProtectedPath, UnformattedProgram);
  WriteTextFile(Ignored, UnformattedProgram);
  WriteTextFile(Dir + '/.' + Stem + '/module.pas', UnformattedProgram);
  WriteTextFile(Manifest, Header + 'units = ["src", "SRC", "vendor/modules/pkg", ".'
    + UpperCase(Stem) + '"]'#10'[' + Stem + ']'#10'modules-dir = ''vendor\modules'''#10
    + '[format]'#10'exclude = ["src/ignored.pas"]'#10);
  Reject('vendor/modules/pkg/message.pas');
  Expect<string>(ReadBinaryFile(ProtectedPath)).ToBe(Original);
  Reject('SRC/ignored.pas');
  Reject('.' + UpperCase(Stem) + '/module.pas');
  R := RunLwpt(['format', '--check', '.'], Dir);
  Expect<Integer>(R.ExitCode).ToBe(1);
  Expect<Integer>(CountOccurrences(R.Stdout, 'needs formatting: a.pas')).ToBe(1);
  Expect<Integer>(CountOccurrences(R.Stdout, 'needs formatting:')).ToBe(1);
  R := RunLwpt(['format'], Dir);
  if R.ExitCode <> 0 then Fail(R.Stderr);
  Expect<Boolean>(ReadBinaryFile(First) <> Original).ToBe(True);
  Expect<string>(ReadBinaryFile(ProtectedPath)).ToBe(Original);
  Expect<string>(ReadBinaryFile(Ignored)).ToBe(Original);
  Expect<string>(ReadBinaryFile(Dir + '/.' + Stem + '/module.pas')).ToBe(Original);
  WriteTextFile(First, UnformattedProgram);
  {$IFDEF UNIX}
  { The OS must see the authored path before lexical normalization. }
  WriteTextFile(Manifest, Header + 'units = ["absent/../src"]'#10);
  R := RunLwpt(['format'], Dir);
  if R.ExitCode <> 0 then Fail(R.Stderr);
  Expect<string>(ReadBinaryFile(First)).ToBe(Original);
  R := RunLwpt(['format', 'src'], Dir);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  WriteTextFile(Manifest, Header + 'units = ["src"]'#10'[format]'#10
    + 'include = ["absent/../src/a.pas"]'#10);
  R := RunLwpt(['format'], Dir);
  Expect<Boolean>(Pos('does not exist', R.Stderr) > 0).ToBe(True);
  R := RunLwpt(['format', 'src'], Dir);
  Expect<Boolean>(Pos('does not exist', R.Stderr) > 0).ToBe(True);
  {$ELSE}
  { A missing Unicode literal must not become a one-character wildcard
    when Windows constructs the ANSI command line. }
  WriteTextFile(Manifest, Header + 'units = ["src"]'#10);
  Child := TProcess.Create(nil);
  try
    Child.CurrentDirectory := Dir;
    Child.Options := [poUsePipes];
    Command := UTF8Encode('"' + UnicodeString(LwptBinaryPath)
      + '" format "src/' + WideChar($8868) + '.pas"');
    {$PUSH}
    {$WARN SYMBOL_DEPRECATED OFF}
    Child.CommandLine := Command;
    {$POP}
    ConfigureLwptChildEnvironment(Child, []);
    ExecuteOwnedChild(Child);
    Expect<Boolean>(FinishChild(Child, Output, Errors, 30000, 'wide format selector') <> 0)
      .ToBe(True);
    Expect<Boolean>(Pos('selector', Errors) > 0).ToBe(True);
  finally
    Child.Free;
  end;
  {$ENDIF}
  Expect<string>(ReadBinaryFile(First)).ToBe(Original);
end;

procedure TCLIOptionsE2E.TestRepairRejectsUnexpectedPositionalBeforeSideEffects;
var
  MarkerPath: string;
  R: TLwptResult;
begin
  MarkerPath := FScratch + '/.lwpt/tmp/repair-positional-marker';
  WriteTextFile(MarkerPath, 'preserve');
  R := RunLwpt(['repair', 'unexpected'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('lwpt repair: unexpected argument "unexpected"',
    R.Stderr) > 0).ToBe(True);
  Expect<Boolean>(Pos('repair takes no positional arguments', R.Stderr) > 0)
    .ToBe(True);
  Expect<Boolean>(FileExists(MarkerPath)).ToBe(True);
end;

procedure TCLIOptionsE2E.TestInitRejectsUnexpectedPositionalBeforeSideEffects;
const
  ExistingManifest = '[package]'#10 +
    'name = "preserve-me"'#10 +
    'version = "0.0.0"'#10;
var
  ExistingManifestOnDisk, InitPath: string;
  R: TLwptResult;
begin
  InitPath := FScratch + '/init-positional-project';
  ForceDirectories(InitPath);
  WriteTextFile(InitPath + '/lwpt.toml', ExistingManifest);
  ExistingManifestOnDisk := ReadBinaryFile(InitPath + '/lwpt.toml');
  R := RunLwpt(['init', 'unexpected', '--yes', '--force'], InitPath);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('lwpt init: unexpected argument "unexpected"',
    R.Stderr) > 0).ToBe(True);
  Expect<Boolean>(Pos('init takes no positional arguments', R.Stderr) > 0)
    .ToBe(True);
  Expect<string>(ReadBinaryFile(InitPath + '/lwpt.toml')).ToBe(
    ExistingManifestOnDisk);
  Expect<Boolean>(DirectoryExists(InitPath + '/source')).ToBe(False);
end;

procedure TCLIOptionsE2E.TestVerboseFlagIsLongOnly;
var
  BuildHelp, TestHelp: TLwptResult;
begin
  BuildHelp := RunLwpt(['build', '--help']);
  TestHelp := RunLwpt(['test', '--help']);
  Expect<Integer>(BuildHelp.ExitCode).ToBe(0);
  Expect<Integer>(TestHelp.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('--verbose', BuildHelp.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('[--silent] [--run [-- args...]]]', BuildHelp.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('--verbose', TestHelp.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('-v, --verbose', BuildHelp.Stdout) = 0).ToBe(True);
  Expect<Boolean>(Pos('-v, --verbose', TestHelp.Stdout) = 0).ToBe(True);
end;

procedure TCLIOptionsE2E.TestSubcommandHelpSurface;
const
  Commands: array[0..18] of string = ('install', 'add', 'patch', 'remove', 'outdated',
    'update', 'build', 'deps', 'affected', 'format', 'lint', 'duplication', 'test', 'repair', 'init',
    'run', 'health', 'agents', 'registry');
var
  CommandIndex: Integer;
  HelpResult: TLwptResult;
begin
  for CommandIndex := 0 to High(Commands) do
  begin
    HelpResult := RunLwpt([Commands[CommandIndex], '--help']);
    Expect<Integer>(HelpResult.ExitCode).ToBe(0);
    Expect<Boolean>(Pos('--silent', HelpResult.Stdout) > 0).ToBe(True);
    Expect<Integer>(CountOccurrences(HelpResult.Stdout,
      'run "lwpt --help" to see all commands')).ToBe(1);
    HelpResult := RunLwpt([Commands[CommandIndex], '-h']);
    Expect<Integer>(HelpResult.ExitCode).ToBe(0);
    Expect<Integer>(CountOccurrences(HelpResult.Stdout,
      'run "lwpt --help" to see all commands')).ToBe(1);
  end;
  HelpResult := RunLwpt(['registry', 'init', '--help'], FScratch);
  Expect<Integer>(HelpResult.ExitCode).ToBe(0);
  Expect<Integer>(CountOccurrences(HelpResult.Stdout,
    'run "lwpt --help" to see all commands')).ToBe(1);
  Expect<Boolean>(DirectoryExists(FScratch + '/.lwpt/registry')).ToBe(False);
  HelpResult := RunLwpt(['registry', 'serve', '--help'], FScratch);
  Expect<Integer>(HelpResult.ExitCode).ToBe(0);
  Expect<Integer>(CountOccurrences(HelpResult.Stdout,
    'run "lwpt --help" to see all commands')).ToBe(1);
end;

procedure TCLIOptionsE2E.TestSuccessfulCommandReportsCompletion;
var
  R: TLwptResult;
  Prefix, StderrText: string;
begin
  R := RunLwpt(['build', '--help']);
  Prefix := CompletionPrefix('build', 'completed in ');
  StderrText := Trim(R.Stderr);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Integer>(CountOccurrences(R.Stdout, Prefix)).ToBe(0);
  Expect<Integer>(CountOccurrences(R.Stderr, Prefix)).ToBe(1);
  Expect<Boolean>(Pos(Prefix, StderrText) > 0).ToBe(True);
  Expect<Boolean>((StderrText <> '')
    and (StderrText[Length(StderrText)] = 's')).ToBe(True);
end;

procedure TCLIOptionsE2E.TestFailedCommandReportsCompletion;
var
  R : TLwptResult;
  Prefix : string;
begin
  R := RunLwpt(['build', '--mode', 'totally-wrong'], FScratch);
  Prefix := CompletionPrefix('build', 'failed after ');
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('--mode must be', R.Stderr) > 0).ToBe(True);
  Expect<Integer>(CountOccurrences(R.Stderr, Prefix)).ToBe(1);
end;

procedure TCLIOptionsE2E.TestRunAliasReportsResolvedCommand;
var
  R : TLwptResult;
  BuildPrefix, RunPrefix : string;
begin
  R := RunLwpt(['run', 'build', '--help']);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Integer>(CountOccurrences(R.Stdout,
    'run "lwpt --help" to see all commands')).ToBe(1);
  BuildPrefix := CompletionPrefix('build', 'completed in ');
  RunPrefix := CompletionPrefix('run', 'completed in ');
  Expect<Integer>(CountOccurrences(R.Stderr, BuildPrefix)).ToBe(1);
  Expect<Integer>(CountOccurrences(R.Stderr, RunPrefix)).ToBe(0);
end;

procedure TCLIOptionsE2E.TestSilentSuccessEmitsOnlyCompletion;
var
  R: TLwptResult;
  Prefix, StdoutText: string;
begin
  R := RunLwpt(['build', 'hello', '--silent'], FScratch);
  Prefix := CompletionPrefix('build', 'completed in ');
  StdoutText := Trim(R.Stdout);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<string>(R.Stderr).ToBe('');
  Expect<Integer>(CountOccurrences(StdoutText, Prefix)).ToBe(1);
  Expect<Boolean>(Pos(LineEnding, StdoutText) = 0).ToBe(True);
  Expect<Boolean>(Pos('discovered', StdoutText) = 0).ToBe(True);
  Expect<Boolean>(Pos('summary:', StdoutText) = 0).ToBe(True);
end;

procedure TCLIOptionsE2E.TestSilentFailureReplaysDiagnosticBeforeCompletion;
var
  R: TLwptResult;
  DiagnosticAt, FinalAt: Integer;
begin
  R := RunLwpt(['build', '--mode', 'totally-wrong', '--silent'], FScratch);
  DiagnosticAt := Pos('--mode must be', R.Stderr);
  FinalAt := Pos(CompletionPrefix('build', 'failed after '), R.Stderr);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<string>(R.Stdout).ToBe('');
  Expect<Boolean>(DiagnosticAt > 0).ToBe(True);
  Expect<Boolean>(FinalAt > DiagnosticAt).ToBe(True);
  Expect<Integer>(CountOccurrences(R.Stderr,
    CompletionPrefix('build', 'failed after '))).ToBe(1);
end;

procedure TCLIOptionsE2E.TestSilentFormatCheckRetainsEvidenceAfterWarning;
var
  EvidenceAt, FinalAt, WarningAt: Integer;
  R: TLwptResult;
begin
  WriteTextFile(FScratch + '/source/hello.pas', UnformattedProgram);
  try
    R := RunLwpt(['format', '--check', '--silent'], FScratch);
    WarningAt := Pos('warning: unrecognised section [unknown-section]',
      R.Stderr);
    EvidenceAt := Pos('needs formatting: hello.pas', R.Stderr);
    FinalAt := Pos(CompletionPrefix('format', 'failed after '), R.Stderr);
    Expect<Integer>(R.ExitCode).ToBe(1);
    Expect<string>(R.Stdout).ToBe('');
    Expect<Boolean>(WarningAt > 0).ToBe(True);
    Expect<Boolean>(EvidenceAt > WarningAt).ToBe(True);
    Expect<Boolean>(FinalAt > EvidenceAt).ToBe(True);
  finally
    WriteTextFile(FScratch + '/source/hello.pas',
      'program hello;'#10 +
      '{$mode delphi}{$H+}'#10 +
      'begin'#10 +
      '  WriteLn(''hello e2e'');'#10 +
      'end.'#10);
  end;
end;

procedure TCLIOptionsE2E.TestSilentVerboseConflictIsRejected;
var
  R: TLwptResult;
begin
  R := RunLwpt(['build', 'hello', '--silent', '--verbose'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<string>(R.Stdout).ToBe('');
  Expect<Boolean>(Pos('--silent cannot be combined with --verbose',
    R.Stderr) > 0).ToBe(True);
  Expect<Integer>(CountOccurrences(R.Stderr,
    CompletionPrefix('build', 'failed after '))).ToBe(1);
end;

procedure TCLIOptionsE2E.TestSilentRunAliasUsesResolvedCommand;
var
  R: TLwptResult;
begin
  R := RunLwpt(['run', 'build', 'hello', '--silent'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<string>(R.Stderr).ToBe('');
  Expect<Integer>(CountOccurrences(R.Stdout,
    CompletionPrefix('build', 'completed in '))).ToBe(1);
  Expect<Integer>(CountOccurrences(R.Stdout,
    CompletionPrefix('run', 'completed in '))).ToBe(0);
  Expect<Boolean>(Pos(LineEnding, Trim(R.Stdout)) = 0).ToBe(True);
end;

procedure TCLIOptionsE2E.TestSilentRunTaskSuppressesSuccessfulChildOutput;
var
  R: TLwptResult;
begin
  R := RunLwpt(['run', 'child-success', '--silent'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<string>(R.Stderr).ToBe('');
  Expect<Boolean>(Pos('successful-child-output', R.Stdout) = 0).ToBe(True);
  Expect<Integer>(CountOccurrences(R.Stdout,
    CompletionPrefix('run', 'completed in '))).ToBe(1);
  Expect<Boolean>(Pos(LineEnding, Trim(R.Stdout)) = 0).ToBe(True);
end;

procedure TCLIOptionsE2E.TestSilentRunTaskReplaysFailedChildOutput;
var
  R: TLwptResult;
  ChildAt, FinalAt, WarningAt: Integer;
begin
  R := RunLwpt(['run', 'child-failure', '--silent'], FScratch);
  WarningAt := Pos('warning: unrecognised section [unknown-section]',
    R.Stderr);
  ChildAt := Pos('failed-child-output', R.Stderr);
  FinalAt := Pos(CompletionPrefix('run', 'failed after '), R.Stderr);
  Expect<Integer>(R.ExitCode).ToBe(7);
  Expect<string>(R.Stdout).ToBe('');
  Expect<Boolean>(WarningAt > 0).ToBe(True);
  Expect<Boolean>(ChildAt > WarningAt).ToBe(True);
  Expect<Boolean>(ChildAt > 0).ToBe(True);
  Expect<Boolean>(FinalAt > ChildAt).ToBe(True);
  Expect<Boolean>(Pos('failed-child-output' + LineEnding
    + CompletionPrefix('run', 'failed after '), R.Stderr) > 0).ToBe(True);
  Expect<Integer>(CountOccurrences(R.Stderr,
    CompletionPrefix('run', 'failed after '))).ToBe(1);
end;

procedure TCLIOptionsE2E.TestSilentBuildReplaysFailedCompilerOutputOnly;
var
  R: TLwptResult;
begin
  WriteTextFile(FScratch + '/source/hello.pas',
    'program hello;'#10 +
    'begin'#10 +
    '  this is not valid Pascal'#10 +
    'end.'#10);
  try
    R := RunLwpt(['build', 'hello', '--clean', '--silent'], FScratch);
    Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
    Expect<string>(R.Stdout).ToBe('');
    Expect<Boolean>((Pos('Fatal:', R.Stderr) > 0)
      or (Pos('Error:', R.Stderr) > 0)).ToBe(True);
    Expect<Boolean>(Pos('successful-child-output', R.Stderr) = 0).ToBe(True);
    Expect<Boolean>(Pos('discovered ', R.Stderr) = 0).ToBe(True);
    Expect<Boolean>(Pos('START hello', R.Stderr) = 0).ToBe(True);
    Expect<Integer>(CountOccurrences(R.Stderr,
      CompletionPrefix('build', 'failed after '))).ToBe(1);
  finally
    WriteTextFile(FScratch + '/source/hello.pas',
      'program hello;'#10 +
      '{$mode delphi}{$H+}'#10 +
      'begin'#10 +
      '  WriteLn(''hello e2e'');'#10 +
      'end.'#10);
  end;
end;

procedure TCLIOptionsE2E.TestSilentNoBuildEntriesRetainsFailureAfterWarning;
var
  EvidenceAt, FinalAt, WarningAt: Integer;
  ProjectPath: string;
  R: TLwptResult;
begin
  ProjectPath := FScratch + '/no-build';
  ForceDirectories(ProjectPath + '/source');
  WriteTextFile(ProjectPath + '/lwpt.toml',
    '[package]'#10 +
    'name = "no-build"'#10 +
    'version = "0.0.0"'#10 +
    'units = ["source"]'#10 +
    ''#10 +
    '[unknown-section]'#10 +
    'enabled = true'#10);
  R := RunLwpt(['build', '--silent'], ProjectPath);
  WarningAt := Pos('warning: unrecognised section [unknown-section]',
    R.Stderr);
  EvidenceAt := Pos('no [build] entries defined in lwpt.toml', R.Stderr);
  FinalAt := Pos(CompletionPrefix('build', 'failed after '), R.Stderr);
  Expect<Integer>(R.ExitCode).ToBe(1);
  Expect<string>(R.Stdout).ToBe('');
  Expect<Boolean>(WarningAt > 0).ToBe(True);
  Expect<Boolean>(EvidenceAt > WarningAt).ToBe(True);
  Expect<Boolean>(FinalAt > EvidenceAt).ToBe(True);
end;

procedure TCLIOptionsE2E.TestSilentInteractiveInitIsRejected;
var
  InitPath: string;
  R: TLwptResult;
begin
  InitPath := FScratch + '/interactive-init';
  ForceDirectories(InitPath);
  R := RunLwpt(['init', '--silent'], InitPath, [], 1000);
  Expect<Boolean>(R.TimedOut).ToBe(False);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<string>(R.Stdout).ToBe('');
  Expect<Boolean>(Pos('--silent requires --yes, --adopt or --from for '
    + 'non-interactive init', R.Stderr) > 0).ToBe(True);
  Expect<Integer>(CountOccurrences(R.Stderr,
    CompletionPrefix('init', 'failed after '))).ToBe(1);
  Expect<Boolean>(FileExists(InitPath + '/lwpt.toml')).ToBe(False);
end;

procedure TCLIOptionsE2E.TestTestSelectsOneExactFile;
var
  R: TLwptResult;
begin
  R := RunLwpt(['test', 'source/Alpha.Test.pas', '--jobs=1'], FScratch);
  DumpRunFailure('exact test selector', R, 0);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('selected 1 of 3 discovered test file(s)',
    R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos(NativeDisplayPath('source/Alpha.Test.pas') + ' ... pass',
    R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/pretest-ran.txt')).ToBe(True);
end;

procedure TCLIOptionsE2E.TestTestSelectsDirectoryRecursively;
var
  R: TLwptResult;
begin
  R := RunLwpt(['test', 'tests/integration', '--jobs=1'], FScratch);
  DumpRunFailure('directory test selector', R, 0);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('selected 1 of 3 discovered test file(s)',
    R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos(NativeDisplayPath(
    'tests/integration/nested/Beta.Test.pas') + ' ... pass',
    R.Stdout) > 0).ToBe(True);
end;

procedure TCLIOptionsE2E.TestTestSelectsGlobAndDeduplicatesUnion;
var
  R: TLwptResult;
begin
  R := RunLwpt(['test', 'source/*.Test.pas',
    'source/Alpha.Test.pas', 'tests/**/B?ta.Test.pas', '--jobs=1'],
    FScratch);
  DumpRunFailure('glob test selector', R, 0);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('selected 2 of 3 discovered test file(s)',
    R.Stdout) > 0).ToBe(True);
  Expect<Integer>(CountOccurrences(R.Stdout,
    NativeDisplayPath('source/Alpha.Test.pas') + ' ... pass')).ToBe(1);
  Expect<Integer>(CountOccurrences(R.Stdout,
    NativeDisplayPath('tests/integration/nested/Beta.Test.pas')
    + ' ... pass')).ToBe(1);
end;

procedure TCLIOptionsE2E.TestTestSelectorRunsMatchingProgramRegardlessOfPath;
var
  Run: TLwptResult;
begin
  Run := RunLwpt(['test',
    'tests/e2e/Gamma.E2E.Test.pas', '--jobs=1'], FScratch);
  DumpRunFailure('selected test in user-owned e2e directory', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Expect<Boolean>(Pos(NativeDisplayPath('tests/e2e/Gamma.E2E.Test.pas')
    + ' ... pass',
    Run.Stdout) > 0).ToBe(True);
end;

procedure TCLIOptionsE2E.TestTestWithoutSelectorsRunsCompleteDiscovery;
var
  Run: TLwptResult;
begin
  Run := RunLwpt(['test', '--jobs=1'], FScratch);
  DumpRunFailure('complete discovered inventory', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('discovered 3 test file(s)', Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos(NativeDisplayPath('source/Alpha.Test.pas') + ' ... pass',
    Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos(NativeDisplayPath(
    'tests/integration/nested/Beta.Test.pas') + ' ... pass',
    Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos(NativeDisplayPath('tests/e2e/Gamma.E2E.Test.pas')
    + ' ... pass', Run.Stdout) > 0).ToBe(True);
end;

procedure TCLIOptionsE2E.TestPretestCannotAddTestPrograms;
var
  ProjectPath: string;
  R: TLwptResult;
begin
  ProjectPath := FScratch + '/generated-test-project';
  ForceDirectories(ProjectPath + '/source');
  ForceDirectories(ProjectPath + '/scripts');
  WriteTextFile(ProjectPath + '/lwpt.toml',
    '[package]'#10 +
    'name = "generated-test-project"'#10 +
    'version = "0.0.0"'#10 +
    'units = ["source"]'#10 +
    ''#10 +
    '[pretest]'#10 +
    'generate = { command = "instantfpc", args = ["scripts/generate-test.pas"] }'#10);
  WriteTextFile(ProjectPath + '/source/Existing.Test.pas',
    'program Existing.Test;'#10 +
    '{$mode delphi}{$H+}'#10 +
    'begin'#10 +
    'end.'#10);
  WriteTextFile(ProjectPath + '/scripts/generate-test.pas',
    'program GenerateTest;'#10 +
    '{$mode delphi}{$H+}'#10 +
    'var Generated: Text;'#10 +
    'begin'#10 +
    '  Assign(Generated, ''source/Generated.Test.pas'');'#10 +
    '  Rewrite(Generated);'#10 +
    '  WriteLn(Generated, ''program Generated.Test;'');'#10 +
    '  WriteLn(Generated, ''{$mode delphi}{$H+}'');'#10 +
    '  WriteLn(Generated, ''begin'');'#10 +
    '  WriteLn(Generated, ''end.'');'#10 +
    '  Close(Generated);'#10 +
    'end.'#10);

  R := RunLwpt(['test', '--jobs=1'], ProjectPath);
  DumpRunFailure('pretest discovery freeze', R, 0);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(FileExists(
    ProjectPath + '/source/Generated.Test.pas')).ToBe(True);
  Expect<Boolean>(Pos('discovered 1 test file(s)', R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos(NativeDisplayPath('source/Existing.Test.pas')
    + ' ... pass', R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos(NativeDisplayPath('source/Generated.Test.pas')
    + ' ... ', R.Stdout) = 0).ToBe(True);
end;

procedure TCLIOptionsE2E.TestInvalidTestSelectorsFailBeforePretest;
var
  MarkerPath: string;

  procedure ExpectRejected(const ASelector, AMessage: string);
  var
    R: TLwptResult;
  begin
    if FileExists(MarkerPath) then DeleteFile(MarkerPath);
    R := RunLwpt(['test', ASelector, '--jobs=1'], FScratch);
    Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
    Expect<Boolean>(Pos(AMessage, R.Stderr) > 0).ToBe(True);
    Expect<Boolean>(Pos('test session:', R.Stdout) = 0).ToBe(True);
    Expect<Boolean>(FileExists(MarkerPath)).ToBe(False);
  end;

begin
  MarkerPath := FScratch + '/pretest-ran.txt';
  ExpectRejected('missing/**/*.Test.pas',
    'matched no discovered test files');
  ExpectRejected('source/hello.pas', 'is not a *.Test.pas file');
  ExpectRejected('../*.Test.pas', 'must be project-root-relative');
end;

{ A project whose Git ignore rules hide folders of failing test programs:
  the root file ignores `.agent/` and all of `scratch/` but one program, a
  nested file ignores one program name below `tests/`, and every hidden
  program fails if it is ever compiled and run. }
function WriteIgnoredTestsProject(const AScratch: string): string;

  procedure WriteProgram(const APath, AName: string; const AFails: Boolean);
  var
    Body: string;
  begin
    if AFails then
      Body := '  WriteLn(''ignored program ran'');'#10 + '  Halt(1);'#10
    else
      Body := '  WriteLn(''kept program ran'');'#10;
    WriteTextFile(APath,
      'program ' + AName + ';'#10 +
      '{$mode delphi}{$H+}'#10 +
      'begin'#10 + Body + 'end.'#10);
  end;

begin
  Result := AScratch + '/ignored-tests-project';
  ForceDirectories(Result + '/source');
  { Its own `.git` makes the project its worktree top, so the ignore files
    of the checkout the scratch directory sits in never apply. }
  ForceDirectories(Result + '/.git');
  WriteTextFile(Result + '/lwpt.toml',
    '[package]'#10 +
    'name = "ignored-tests-project"'#10 +
    'version = "0.0.0"'#10 +
    'units = ["source"]'#10);
  WriteTextFile(Result + '/.gitignore',
    '.agent/'#10 +
    'scratch/*'#10 +
    '!scratch/Kept.Test.pas'#10);
  WriteTextFile(Result + '/tests/.gitignore', 'Local.Test.pas'#10);
  WriteProgram(Result + '/source/Plain.Test.pas', 'Plain.Test', False);
  WriteProgram(Result + '/tests/Normal.Test.pas', 'Normal.Test', False);
  WriteProgram(Result + '/tests/Local.Test.pas', 'Local.Test', True);
  WriteProgram(Result + '/tests/deep/Local.Test.pas', 'DeepLocal.Test', True);
  WriteProgram(Result + '/scratch/Kept.Test.pas', 'Kept.Test', False);
  WriteProgram(Result + '/scratch/Failing.Test.pas', 'Failing.Test', True);
  WriteProgram(Result + '/.agent/scratch/probe/tests/Ignored.Test.pas',
    'Ignored.Test', True);
end;

procedure TCLIOptionsE2E.TestDiscoverySkipsGitIgnoredPaths;
var
  ProjectPath: string;
  R: TLwptResult;
begin
  ProjectPath := WriteIgnoredTestsProject(FScratch);
  R := RunLwpt(['test', '--jobs=1'], ProjectPath);
  DumpRunFailure('discovery skips Git-ignored paths', R, 0);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('discovered 3 test file(s)', R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos(NativeDisplayPath('source/Plain.Test.pas') + ' ... pass',
    R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos(NativeDisplayPath('tests/Normal.Test.pas') + ' ... pass',
    R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos(NativeDisplayPath('scratch/Kept.Test.pas') + ' ... pass',
    R.Stdout) > 0).ToBe(True);
  Expect<Integer>(Pos('ignored program ran', R.Stdout + R.Stderr)).ToBe(0);
  Expect<Integer>(Pos('Local.Test.pas', R.Stdout)).ToBe(0);
  Expect<Integer>(Pos('Failing.Test.pas', R.Stdout)).ToBe(0);
  Expect<Integer>(Pos('Ignored.Test.pas', R.Stdout)).ToBe(0);
end;

procedure TCLIOptionsE2E.TestDiscoverySkipsIgnoredPathsInSiblingUnitRoot;
var
  Root, ProjectPath: string;
  R: TLwptResult;
begin
  { The project's worktree is marked by its own `.git`, so the result does
    not depend on the checkout the scratch directory sits in. }
  Root := FScratch + '/sibling-units-worktree';
  ProjectPath := Root + '/app';
  ForceDirectories(Root + '/.git');
  ForceDirectories(ProjectPath + '/source');
  WriteTextFile(Root + '/.gitignore', 'shared/ignored/'#10);
  WriteTextFile(ProjectPath + '/lwpt.toml',
    '[package]'#10 +
    'name = "sibling-units"'#10 +
    'version = "0.0.0"'#10 +
    'units = ["source", "../shared"]'#10);
  WriteTextFile(ProjectPath + '/source/App.Test.pas',
    'program App.Test;'#10'{$mode delphi}{$H+}'#10'begin'#10'end.'#10);
  WriteTextFile(Root + '/shared/Shared.Test.pas',
    'program Shared.Test;'#10'{$mode delphi}{$H+}'#10'begin'#10'end.'#10);
  WriteTextFile(Root + '/shared/ignored/Bad.Test.pas',
    'program Bad.Test;'#10'{$mode delphi}{$H+}'#10'begin'#10
    + '  WriteLn(''ignored program ran'');'#10'  Halt(1);'#10'end.'#10);
  R := RunLwpt(['test', '--jobs=1'], ProjectPath);
  DumpRunFailure('sibling unit root skips Git-ignored paths', R, 0);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('discovered 2 test file(s)', R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('Shared.Test.pas', R.Stdout) > 0).ToBe(True);
  Expect<Integer>(Pos('Bad.Test.pas', R.Stdout)).ToBe(0);
  Expect<Integer>(Pos('ignored program ran', R.Stdout + R.Stderr)).ToBe(0);
end;

procedure TCLIOptionsE2E.TestSelectorNamingIgnoredPathIsRefused;
var
  ProjectPath: string;

  procedure ExpectRefused(const ASelector, ARule: string);
  var
    R: TLwptResult;
  begin
    R := RunLwpt(['test', ASelector, '--jobs=1'], ProjectPath);
    Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
    Expect<Boolean>(Pos('test selector "' + ASelector + '" is ignored by '
      + ARule + '; test discovery skips Git-ignored paths',
      R.Stderr) > 0).ToBe(True);
    Expect<Integer>(Pos('test session:', R.Stdout)).ToBe(0);
    Expect<Integer>(Pos('ignored program ran', R.Stdout + R.Stderr)).ToBe(0);
  end;

begin
  ProjectPath := WriteIgnoredTestsProject(FScratch);
  ExpectRefused('.agent/scratch/probe/tests/Ignored.Test.pas',
    '.gitignore:1 (.agent/)');
  ExpectRefused('.agent', '.gitignore:1 (.agent/)');
  ExpectRefused('scratch/Failing.Test.pas', '.gitignore:2 (scratch/*)');
  ExpectRefused('tests/deep/Local.Test.pas',
    'tests/.gitignore:1 (Local.Test.pas)');
end;

procedure WriteNestedTestProgram(const APath, AName: string;
  const AFails: Boolean);
var
  Body: string;
begin
  if AFails then
    Body := '  WriteLn(''nested program ran'');'#10 + '  Halt(1);'#10
  else
    Body := '  WriteLn(''own program ran'');'#10;
  WriteTextFile(APath,
    'program ' + AName + ';'#10 +
    '{$mode delphi}{$H+}'#10 +
    'begin'#10 + Body + 'end.'#10);
end;

{ A workspace-member-like project below its worktree's top that holds three
  nested repositories, each with a test program that fails if it ever runs:
  a nested checkout (its own `.git` directory), a linked worktree (a `.git`
  file), and a submodule-like checkout holding one of the project's unit
  roots. No ignore rule of the project hides any of them; the checkout's
  own `.gitignore` ignores its program, which must not change the reason a
  selector inside it is refused. Returns the project root. }
function WriteNestedRepositoriesProject(const AScratch: string): string;
var
  Top: string;
begin
  Top := AScratch + '/nested-repos-worktree';
  Result := Top + '/packages/app';
  ForceDirectories(Top + '/.git');
  ForceDirectories(Result + '/source');
  WriteTextFile(Result + '/lwpt.toml',
    '[package]'#10 +
    'name = "nested-repos"'#10 +
    'version = "0.0.0"'#10 +
    'units = ["source", "vendor/lib/source"]'#10);
  WriteNestedTestProgram(Result + '/source/App.Test.pas', 'App.Test', False);
  ForceDirectories(Result + '/checkout/.git');
  WriteTextFile(Result + '/checkout/.gitignore', '*.Test.pas'#10);
  WriteNestedTestProgram(Result + '/checkout/tests/Checkout.Test.pas',
    'Checkout.Test', True);
  WriteTextFile(Result + '/linked/.git',
    'gitdir: ../../../.git/worktrees/linked'#10);
  WriteNestedTestProgram(Result + '/linked/tests/Linked.Test.pas',
    'Linked.Test', True);
  WriteTextFile(Result + '/vendor/lib/.git',
    'gitdir: ../../../../.git/modules/lib'#10);
  WriteNestedTestProgram(Result + '/vendor/lib/source/Lib.Test.pas',
    'Lib.Test', True);
end;

procedure TCLIOptionsE2E.TestDiscoverySkipsNestedRepositories;
var
  ProjectPath: string;
  R: TLwptResult;
begin
  ProjectPath := WriteNestedRepositoriesProject(FScratch);
  R := RunLwpt(['test', '--jobs=1'], ProjectPath);
  DumpRunFailure('discovery skips nested repositories', R, 0);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('discovered 1 test file(s)', R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos(NativeDisplayPath('source/App.Test.pas') + ' ... pass',
    R.Stdout) > 0).ToBe(True);
  Expect<Integer>(Pos('nested program ran', R.Stdout + R.Stderr)).ToBe(0);
  Expect<Integer>(Pos('Checkout.Test.pas', R.Stdout)).ToBe(0);
  Expect<Integer>(Pos('Linked.Test.pas', R.Stdout)).ToBe(0);
  Expect<Integer>(Pos('Lib.Test.pas', R.Stdout)).ToBe(0);
end;

procedure TCLIOptionsE2E.TestProjectWithGitFileDiscoversOwnTests;
var
  ProjectPath: string;
  R: TLwptResult;
begin
  { A project that is itself a submodule or linked worktree: its own `.git`
    file makes it the worktree top, never a nested repository. }
  ProjectPath := FScratch + '/git-file-project';
  ForceDirectories(ProjectPath + '/source');
  WriteTextFile(ProjectPath + '/.git', 'gitdir: ../.git/modules/project'#10);
  WriteTextFile(ProjectPath + '/lwpt.toml',
    '[package]'#10 +
    'name = "git-file-project"'#10 +
    'version = "0.0.0"'#10 +
    'units = ["source"]'#10);
  WriteNestedTestProgram(ProjectPath + '/tests/Own.Test.pas', 'Own.Test',
    False);
  ForceDirectories(ProjectPath + '/scratch/main/.git');
  WriteNestedTestProgram(ProjectPath + '/scratch/main/tests/Copy.Test.pas',
    'Copy.Test', True);
  R := RunLwpt(['test', '--jobs=1'], ProjectPath);
  DumpRunFailure('a project with a .git file discovers its own tests', R, 0);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('discovered 1 test file(s)', R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos(NativeDisplayPath('tests/Own.Test.pas') + ' ... pass',
    R.Stdout) > 0).ToBe(True);
  Expect<Integer>(Pos('nested program ran', R.Stdout + R.Stderr)).ToBe(0);
end;

procedure TCLIOptionsE2E.TestSelectorInNestedRepositoryIsRefused;
var
  ProjectPath: string;

  procedure ExpectRefused(const ASelector, ARepository: string);
  var
    R: TLwptResult;
  begin
    R := RunLwpt(['test', ASelector, '--jobs=1'], ProjectPath);
    Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
    Expect<Boolean>(Pos('test selector "' + ASelector
      + '" is in the nested Git repository "' + ARepository
      + '"; test discovery skips nested repositories, submodules and '
      + 'linked worktrees', R.Stderr) > 0).ToBe(True);
    Expect<Integer>(Pos('test session:', R.Stdout)).ToBe(0);
    Expect<Integer>(Pos('nested program ran', R.Stdout + R.Stderr)).ToBe(0);
  end;

begin
  ProjectPath := WriteNestedRepositoriesProject(FScratch);
  ExpectRefused('checkout/tests/Checkout.Test.pas', 'checkout');
  ExpectRefused('checkout', 'checkout');
  ExpectRefused('linked/tests', 'linked');
  ExpectRefused('vendor/lib/source/Lib.Test.pas', 'vendor/lib');
end;

procedure WriteInventoryProbe(const AProjectPath: string);
begin
  WriteTextFile(AProjectPath + '/source/Inventory.Test.pas',
    'program Inventory.Test;'#10 +
    '{$mode delphi}{$H+}'#10 +
    'uses SysUtils;'#10 +
    'var Marker: Text; Mode: string;'#10 +
    'begin'#10 +
    '  Mode := GetEnvironmentVariable(''TESTING_PASCAL_LIBRARY_INVENTORY'');'#10 +
    '  if (Mode <> '''') and SameFileName(ExpandFileName(ParamStr(0)),'#10 +
    '    ExpandFileName(GetEnvironmentVariable('#10 +
    '      ''TESTING_PASCAL_LIBRARY_INVENTORY_EXECUTABLE''))) then'#10 +
    '    WriteLn(''tpl-inventory-v1'', #9, ''1'', #9, ''1'');'#10 +
    '  if Mode = ''only'' then Halt(0);'#10 +
    '  Assign(Marker, ''inventory-body-ran.txt'');'#10 +
    '  Rewrite(Marker);'#10 +
    '  Close(Marker);'#10 +
    'end.'#10);
end;

function InventoryPlatformDeclarations: string;
begin
  {$IFDEF WINDOWS}
  { The checked-in x64 LWPT binary can run an i386-compiled test program. }
  Result := 'platform'#9'windows/x86'#10 +
    'platform'#9'windows/x86_64'#10;
  {$ELSE}
  Result := 'platform'#9 + Platform.GetBuildOS + '/' +
    Platform.GetBuildArch + #10;
  {$ENDIF}
end;

procedure TCLIOptionsE2E.TestInventorySkipsHooksAndTestBodies;
var
  R: TLwptResult;
begin
  WriteInventoryProbe(FScratch);
  DeleteFile(FScratch + '/pretest-ran.txt');
  DeleteFile(FScratch + '/posttest-ran.txt');
  DeleteFile(FScratch + '/inventory-body-ran.txt');
  R := RunLwpt(['test', '--inventory', 'source/Inventory.Test.pas',
    '--jobs=1'], FScratch);
  DumpRunFailure('test inventory', R, 0);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('"schema":"lwpt.test-inventory"', R.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('"version":2', R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('"path":"source/Inventory.Test.pas"', R.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('"tier":', R.Stdout) = 0).ToBe(True);
  Expect<Boolean>(Pos('"suites":1,"cases":1', R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/pretest-ran.txt')).ToBe(False);
  Expect<Boolean>(FileExists(FScratch + '/posttest-ran.txt')).ToBe(False);
  Expect<Boolean>(FileExists(FScratch + '/inventory-body-ran.txt')).ToBe(False);
end;

procedure TCLIOptionsE2E.TestCommittedInventoryMismatchFailsActionably;
var
  R: TLwptResult;
begin
  WriteInventoryProbe(FScratch);
  ForceDirectories(FScratch + '/tests');
  WriteTextFile(FScratch + '/tests/test-inventory.tsv',
    'lwpt-test-inventory-v2'#10 +
    InventoryPlatformDeclarations +
    'program'#9'*'#9'source/Inventory.Test.pas'#9'1'#9'2'#10);
  try
    R := RunLwpt(['test', 'source/Inventory.Test.pas', '--jobs=1'], FScratch);
    Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
    Expect<Boolean>(Pos('test inventory is stale', R.Stderr) > 0).ToBe(True);
    Expect<Boolean>(Pos('expected 1 suites/2 cases, got 1 suites/1 cases',
      R.Stderr) > 0).ToBe(True);
  finally
    DeleteFile(FScratch + '/tests/test-inventory.tsv');
  end;
end;

procedure TCLIOptionsE2E.TestInventoryFailureReportsExitCodeAndOutput;
var
  R: TLwptResult;
begin
  WriteTextFile(FScratch + '/source/InventoryFailure.Test.pas',
    'program InventoryFailure.Test;'#10 +
    '{$mode delphi}{$H+}'#10 +
    'begin'#10 +
    '  WriteLn(''inventory probe startup output'');'#10 +
    '  WriteLn(ErrOutput, ''inventory probe startup failed'');'#10 +
    '  Halt(7);'#10 +
    'end.'#10);
  try
    R := RunLwpt(['test', '--inventory',
      'source/InventoryFailure.Test.pas', '--jobs=1'], FScratch);
    Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
    Expect<Boolean>(Pos('test inventory failed for '
      + '"source/InventoryFailure.Test.pas": test executable exited with '
      + 'code 7; last output lines:', R.Stderr) > 0).ToBe(True);
    Expect<Boolean>(Pos('inventory probe startup output', R.Stderr) > 0)
      .ToBe(True);
    Expect<Boolean>(Pos('inventory probe startup failed', R.Stderr) > 0)
      .ToBe(True);
  finally
    DeleteFile(FScratch + '/source/InventoryFailure.Test.pas');
  end;
end;

procedure TCLIOptionsE2E.TestEmptyDiscoveryRejectsStaleInventory;
var
  ProjectPath: string;
  R: TLwptResult;
begin
  ProjectPath := FScratch + '/empty-inventory-project';
  ForceDirectories(ProjectPath + '/tests');
  WriteTextFile(ProjectPath + '/lwpt.toml',
    '[package]'#10 +
    'name = "empty-inventory"'#10 +
    'version = "0.0.0"'#10 +
    'units = ["source"]'#10);
  ForceDirectories(ProjectPath + '/source');
  WriteTextFile(ProjectPath + '/tests/test-inventory.tsv',
    'lwpt-test-inventory-v2'#10 +
    InventoryPlatformDeclarations +
    'program'#9'*'#9'source/Gone.Test.pas'#9'1'#9'1'#10);
  R := RunLwpt(['test', '--jobs=1', '--report', 'empty.json'], ProjectPath);
  Expect<Boolean>(Pos('"commandError":"inventory"',
    ReadBinaryFile(ProjectPath + '/empty.json')) > 0).ToBe(True);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('is not a discovered test program', R.Stderr) > 0)
    .ToBe(True);
  WriteTextFile(ProjectPath + '/source/Gone.Test.pas',
    'program Gone; begin end.');
  R := RunLwpt(['test', '--report', 'no-record.json'], ProjectPath);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('"status":"run-failed","exitCode":0',
    ReadBinaryFile(ProjectPath + '/no-record.json')) > 0).ToBe(True);
  WriteTextFile(ProjectPath + '/tests/test-inventory.tsv', 'invalid');
  R := RunLwpt(['test', '--report', 'invalid.json'], ProjectPath);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('"commandError":"inventory"',
    ReadBinaryFile(ProjectPath + '/invalid.json')) > 0).ToBe(True);
end;

procedure TCLIOptionsE2E.SetupTests;
begin
  Test('lwpt --help lists every subcommand on stdout',
    TestHelpListsAllSubcommands);
  Test('-h is an alias for --help and produces equivalent output',
    TestShortHelpAlias);
  Test('unknown subcommand exits 1, named on stderr, with help on stdout',
    TestUnknownSubcommandExitsOneWithHelpOnStdout);
  Test('bare lwpt prints help led by its description and exits 0',
    TestBareInvocationPrintsHelpAndSucceeds);
  Test('unknown option exits 1 and is named on stderr',
    TestUnknownOptionExitsOne);
  Test('-- makes option and help spellings after it positional',
    TestEndOfOptionsMarkerMakesLaterArgumentsPositional);
  Test('build --mode release (space-separated value) parses correctly',
    TestBuildModeSpaceSeparatedValueParses);
  Test('build --mode=release (equals-separated value) parses correctly',
    TestBuildModeEqualsSeparatedValueParses);
  Test('build --mode invalid (unknown mode value) exits non-zero',
    TestBuildModeInvalidValueExitsNonZero);
  Test('install rejects its first positional before cleaning install tmp',
    TestInstallRejectsUnexpectedPositionalBeforeSideEffects);
  Test('format validates the last selector before editing the first',
    TestFormatValidatesSelectorsBeforeSideEffects);
  Test('format narrows scope to a deduplicated union and forwards through run',
    TestFormatSelectorUnion);
  Test('format rejects invalid or out-of-scope selectors before any writes',
    TestFormatSelectorBoundaries);
  Test('formatter protects redirected storage, aliases and literal names',
    TestFormatStorageAndAliases);
  Test('repair rejects a positional before cleaning project residue',
    TestRepairRejectsUnexpectedPositionalBeforeSideEffects);
  Test('init rejects a positional before overwriting project files',
    TestInitRejectsUnexpectedPositionalBeforeSideEffects);
  Test('--verbose is long-only for build and test',
    TestVerboseFlagIsLongOnly);
  Test('every subcommand help exposes shared options and top-level navigation',
    TestSubcommandHelpSurface);
  Test('successful subcommand reports one final completion line',
    TestSuccessfulCommandReportsCompletion);
  Test('failed subcommand reports its diagnostic and one final completion line',
    TestFailedCommandReportsCompletion);
  Test('run alias reports the resolved subcommand name',
    TestRunAliasReportsResolvedCommand);
  Test('silent success emits exactly one canonical completion line',
    TestSilentSuccessEmitsOnlyCompletion);
  Test('silent failure replays diagnostics before one failure result',
    TestSilentFailureReplaysDiagnosticBeforeCompletion);
  Test('silent format check retains evidence after an unrelated warning',
    TestSilentFormatCheckRetainsEvidenceAfterWarning);
  Test('silent and verbose are rejected as contradictory',
    TestSilentVerboseConflictIsRejected);
  Test('silent run alias reports only the resolved command result',
    TestSilentRunAliasUsesResolvedCommand);
  Test('silent successful run task suppresses child output',
    TestSilentRunTaskSuppressesSuccessfulChildOutput);
  Test('silent failed run task replays child output before the result',
    TestSilentRunTaskReplaysFailedChildOutput);
  Test('silent failed build replays compiler output without progress',
    TestSilentBuildReplaysFailedCompilerOutputOnly);
  Test('silent no-build failure survives an unrelated manifest warning',
    TestSilentNoBuildEntriesRetainsFailureAfterWarning);
  Test('silent interactive init is rejected without waiting for input',
    TestSilentInteractiveInitIsRejected);
  Test('test selects one exact project test file',
    TestTestSelectsOneExactFile);
  Test('test selects every descendant test under a directory',
    TestTestSelectsDirectoryRecursively);
  Test('test glob selectors support globstar and deduplicate their union',
    TestTestSelectsGlobAndDeduplicatesUnion);
  Test('test selectors run matching programs regardless of directory',
    TestTestSelectorRunsMatchingProgramRegardlessOfPath);
  Test('test without selectors runs the complete discovered inventory',
    TestTestWithoutSelectorsRunsCompleteDiscovery);
  Test('pretest cannot add programs to the frozen test inventory',
    TestPretestCannotAddTestPrograms);
  Test('invalid test selectors fail before pretest and session creation',
    TestInvalidTestSelectorsFailBeforePretest);
  Test('test discovery skips Git-ignored paths',
    TestDiscoverySkipsGitIgnoredPaths);
  Test('a sibling unit root skips Git-ignored paths',
    TestDiscoverySkipsIgnoredPathsInSiblingUnitRoot);
  Test('a selector naming a Git-ignored path is refused with its rule',
    TestSelectorNamingIgnoredPathIsRefused);
  Test('test discovery skips nested repositories, submodules and worktrees',
    TestDiscoverySkipsNestedRepositories);
  Test('a project with its own .git file discovers its own tests',
    TestProjectWithGitFileDiscoversOwnTests);
  Test('a selector in a nested repository is refused',
    TestSelectorInNestedRepositoryIsRefused);
  Test('test inventory skips hooks and registered test bodies',
    TestInventorySkipsHooksAndTestBodies);
  Test('committed inventory mismatches fail with expected and actual counts',
    TestCommittedInventoryMismatchFailsActionably);
  Test('a program failing in inventory mode reports its exit code and output',
    TestInventoryFailureReportsExitCodeAndOutput);
  Test('empty discovery rejects a stale committed inventory',
    TestEmptyDiscoveryRejectsStaleInventory);
end;

begin
  {$IFDEF UNIX}
  RelayLwptArguments(['format', 'src/top.pas', '']);
  {$ENDIF}
  TestRunnerProgram.AddSuite(TCLIOptionsE2E.Create(
    'CLI options: subprocess (E2E)'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

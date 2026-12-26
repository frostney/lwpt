{ TestCacheInputs.Test — search directories, linked files and compiler
  configuration that must invalidate a cached test executable. }
program TestCacheInputs.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  SysUtils,

  TestingPascalLibrary,
  Tests.CompilerWrapper,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch,
  Tests.TestCache,

  LWPT.BuildSession,
  LWPT.Core;

const
  { Bounds a run that a blocking open would otherwise hang. }
  FIFO_RUN_TIMEOUT_MILLISECONDS = 120000;

type
  TTestCacheInputs = class(TTestCacheFixture)
  private
    procedure WriteSearchProject(const AProjectRoot, AManifestTail,
      AProgramHead, AEditedPath, AInitial: string);
    procedure RequireEditRecompiles(const ALabel, AProjectRoot,
      AEditedPath, AEdited: string;
      const AExtraEnvironment: array of string);
  public
    procedure SetupTests; override;
    procedure TestFlagUnitDirectoryInvalidatesFingerprint;
    procedure TestLinkedResource;
    procedure TestLinkedObject;
    procedure TestProfileIncludeDirectoryInvalidatesFingerprint;
    procedure TestConfigurationIncludeDirectoryInvalidatesFingerprint;
    procedure TestEnvironmentMacroDirectoryInvalidatesFingerprint;
    procedure TestConfigurationDirectoryIncludeInvalidatesFingerprint;
    procedure TestUnboundedSearchEntryIsNeverReused;
    procedure TestExhaustedMacroExpansionIsNeverReused;
    procedure TestRepeatedIncludeUnderNewDirectoryInvalidates;
    procedure TestDeclaredCompilerInputInvalidatesFingerprint;
    procedure TestCompilerBuildChangeInvalidatesFingerprint;
    {$IFDEF UNIX}
    procedure TestFifoInUnitDirectoryDoesNotHangCachedRun;
    procedure TestConfigurationSwappedForFifoDoesNotHangCachedRun;
    {$ENDIF}
  end;

{ A project whose only test program prints the constant V that it reads
  through a search directory only AManifestTail (or a cfg file the caller
  writes) names. AEditedPath starts with AInitial. }
procedure TTestCacheInputs.WriteSearchProject(const AProjectRoot, AManifestTail,
  AProgramHead, AEditedPath, AInitial: string);
begin
  RecursiveDelete(AProjectRoot);
  WriteTextFile(AProjectRoot + '/lwpt.toml',
      '[package]'#10
    + 'name = "search-directory-fixture"'#10
    + 'version = "0.0.0"'#10
    + 'units = ["source"]'#10
    + AManifestTail);
  WriteTextFile(AProjectRoot + '/' + AEditedPath, AInitial);
  WriteTextFile(AProjectRoot + '/tests/Search.Test.pas',
      'program Search;'#10
    + '{$mode delphi}{$H+}'#10
    + AProgramHead
    + 'begin'#10
    + '  WriteLn(''SEARCH V='', V);'#10
    + 'end.'#10);
end;

{ The stable rerun must be a cache hit that prints V=1, which proves the
  compile read AEditedPath (a full path) through the search directory under
  test. After AEditedPath changes to AEdited (V=2), the next run must
  recompile, and the run after it hits the cache again: an unchanged tree
  keeps its fingerprint. Every run adds AExtraEnvironment. }
procedure TTestCacheInputs.RequireEditRecompiles(const ALabel, AProjectRoot,
  AEditedPath, AEdited: string; const AExtraEnvironment: array of string);
var
  Environment: TStringArray;
  Seed, Hit, Edited, Rerun: TLwptResult;
  i: Integer;
begin
  RecursiveDelete(FScratch + '/' + ALabel + '-cache');
  Environment := CacheEnvironment(FScratch + '/' + ALabel + '-cache',
    FScratch + '/' + ALabel + '-marker');
  for i := 0 to High(AExtraEnvironment) do
  begin
    SetLength(Environment, Length(Environment) + 1);
    Environment[High(Environment)] := AExtraEnvironment[i];
  end;
  Seed := RunLwpt(['test', '--verbose', '--jobs=1'], AProjectRoot,
    Environment);
  RequireSuccess(ALabel + ' seed', Seed);
  Expect<Boolean>(Pos('cache miss: no-result', Seed.Stdout) > 0).ToBe(True);
  Hit := RunLwpt(['test', '--verbose', '--jobs=1'], AProjectRoot,
    Environment);
  RequireSuccess(ALabel + ' stable rerun', Hit);
  Expect<Boolean>(Pos('cache hit:', Hit.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('SEARCH V=1', Hit.Stdout) > 0).ToBe(True);

  WriteTextFile(AEditedPath, AEdited);
  Edited := RunLwpt(['test', '--verbose', '--jobs=1'], AProjectRoot,
    Environment);
  RequireSuccess(ALabel + ' edited run', Edited);
  Expect<Boolean>(Pos('cache hit:', Edited.Stdout) = 0).ToBe(True);
  Expect<Boolean>(Pos('SEARCH V=2', Edited.Stdout) > 0).ToBe(True);

  Rerun := RunLwpt(['test', '--verbose', '--jobs=1'], AProjectRoot,
    Environment);
  RequireSuccess(ALabel + ' edited rerun', Rerun);
  Expect<Boolean>(Pos('cache hit:', Rerun.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('SEARCH V=2', Rerun.Stdout) > 0).ToBe(True);
end;

procedure TTestCacheInputs.TestDeclaredCompilerInputInvalidatesFingerprint;
var
  ProjectRoot: string;
begin
  ProjectRoot := FScratch + '/declared-compiler-input';
  { The profile's wrapper defines TWO from a file that no compiler argument
    names; only its declaration brings that file into the fingerprint. }
  WriteSearchProject(ProjectRoot,
    LayoutWrapperCompilerSection('"' + WRAPPER_SCRIPT_FILE + '", "'
      + WRAPPER_LAYOUT_FILE + '"'),
    '{$IFDEF TWO}const V = 2;{$ELSE}const V = 1;{$ENDIF}'#10,
    WRAPPER_LAYOUT_FILE, 'ONE'#10);
  WriteLayoutWrapper(ProjectRoot, 'ONE');
  RequireEditRecompiles('declared-compiler-input', ProjectRoot,
    ProjectRoot + '/' + WRAPPER_LAYOUT_FILE, 'TWO'#10,
    [BUILD_SESSION_DIR_ENV + '=' + FScratch + '/relocated',
     WRAPPER_LOG_ENV + '=' + FScratch + '/wrapper-log']);
  CheckWrapperCaches(ProjectRoot, FScratch + '/relocated', FScratch + '/wrapper-log');
end;

procedure TTestCacheInputs.TestCompilerBuildChangeInvalidatesFingerprint;
var
  ProjectRoot: string;
begin
  ProjectRoot := FScratch + '/compiler-build';
  { The wrapper declares no inputs and stays the same on disk; only the
    build it reports for the compiler (-iW) follows tools/layout.txt, as a
    shim's does when its target is relinked to another build. }
  WriteSearchProject(ProjectRoot, LayoutWrapperCompilerSection(''),
    '{$IFDEF TWO}const V = 2;{$ELSE}const V = 1;{$ENDIF}'#10,
    WRAPPER_LAYOUT_FILE, 'ONE'#10);
  WriteLayoutWrapper(ProjectRoot, 'ONE', True);
  RequireEditRecompiles('compiler-build', ProjectRoot,
    ProjectRoot + '/' + WRAPPER_LAYOUT_FILE, 'TWO'#10, []);
end;

procedure TTestCacheInputs.TestLinkedResource;
const
  Hook = 'stamp = { command = "fpcres", args = ["assets/stamp.rc", "-of", "res",'
    + ' "-o", "build/page/stamp.res"], inputs = ["assets/stamp.rc", "assets/stamp.txt"],'
    + ' output = "build/page/stamp.res" }'#10;
var
  ProjectRoot, Output: string;
  Environment: TStringArray;
  Build, TestRun: TLwptResult;

  procedure Generate(const AValue: string);
  begin
    WriteTextFile(ProjectRoot + '/assets/data.txt', AValue);
    if RunChildCommand(ProjectRoot, ExpectedExe('fpcres'),
      ['assets/page.rc', '-of', 'res', '-o', 'build/page/page.res'], Output) <> 0 then
      Fail(Output);
  end;

  procedure Check(const AValue: string; const AHit: Boolean; const AExitCode: Integer);
  begin
    Build := RunLwpt(['build', '--verbose'], ProjectRoot, Environment);
    RequireSuccess('resource build', Build);
    Expect<Boolean>(Pos('cache hit:', Build.Stdout) > 0).ToBe(AHit);
    Expect<Integer>(RunChildCommand(ProjectRoot, ExpectedExe(ProjectRoot + '/build/probe'),
      [], Output)).ToBe(AExitCode);
    Expect<string>(Trim(Output)).ToBe(AValue);
    TestRun := RunLwpt(['test', '--verbose'], ProjectRoot, Environment);
    Expect<Integer>(TestRun.ExitCode).ToBe(Ord(AExitCode <> 0));
    Expect<Boolean>(Pos('cache hit:', TestRun.Stdout) > 0).ToBe(AHit);
    Expect<Boolean>(Pos(AValue, TestRun.Stdout) > 0).ToBe(True);
  end;

begin
  ProjectRoot := FScratch + '/resource';
  Environment := CacheEnvironment(FScratch + '/resource-cache', FScratch + '/resource-marker');
  RecursiveDelete(ProjectRoot);
  RecursiveDelete(FScratch + '/resource-cache');
  WriteTextFile(ProjectRoot + '/' + MANIFEST_FILE, '[package]'#10'name = "resource"'#10
    + 'version = "0.0.0"'#10'units = ["source"]'#10'[build]'#10
    + 'probe = { source = "source/Probe.Test.pas", output = "build/probe" }'#10
    + '[prebuild]'#10 + Hook + '[pretest]'#10 + Hook);
  WriteTextFile(ProjectRoot + '/source/Probe.Test.pas', 'program Probe;'#10
    + '{$mode delphi}{$H+}{$L+}{$L-}{$I page.inc}'#10'uses Classes, SysUtils;'#10
    + 'var Stream: TResourceStream; Text: AnsiString;'#10'begin'#10
    + '  Stream := TResourceStream.Create(HInstance, ''PAGE'', PChar(10));'#10
    + '  SetLength(Text, Stream.Size); Stream.ReadBuffer(Text[1], Stream.Size); Stream.Free;'#10
    + '  WriteLn(Trim(Text)); if Trim(Text) = ''BBB'' then Halt(7)'#10'end.'#10);
  WriteTextFile(ProjectRoot + '/source/page.inc', '{$R ../build/page/page.res}'#10);
  WriteTextFile(ProjectRoot + '/assets/page.rc', 'PAGE RCDATA "data.txt"'#10);
  WriteTextFile(ProjectRoot + '/assets/stamp.rc', 'STAMP RCDATA "stamp.txt"'#10);
  WriteTextFile(ProjectRoot + '/assets/stamp.txt', 'one');
  ForceDirectories(ProjectRoot + '/build/page');
  Generate('AAA');
  Check('AAA', False, 0);
  Check('AAA', True, 0);
  { No directive mentions the stamp. Only the declared hook outputs can
    invalidate these results. The embedded resource remains unchanged. }
  WriteTextFile(ProjectRoot + '/assets/stamp.txt', 'two');
  Check('AAA', False, 0);
  Check('AAA', True, 0);
  Generate('BBB');
  Check('BBB', False, 7);
  Check('BBB', True, 7);
end;

procedure TTestCacheInputs.TestLinkedObject;
var
  ProjectRoot, Output: string;
  Environment: TStringArray;
  Build, TestRun: TLwptResult;

  procedure CompileValue(const AValue: Integer);
  begin
    WriteTextFile(ProjectRoot + '/build/code/value.pas', 'unit value; interface implementation '
      + 'function ReadValue: LongInt; cdecl; public; '
      + 'begin ReadValue := ' + IntToStr(AValue) + ' end; end.');
    if RunChildCommand(ProjectRoot, TestCompilerExecutable,
      ['-B', '-FUbuild/code', 'build/code/value.pas'], Output) <> 0 then Fail(Output);
  end;

  procedure Check(const AValue: Integer; const AHit: Boolean);
  begin
    Build := RunLwpt(['build', '--verbose'], ProjectRoot, Environment);
    RequireSuccess('linked object build', Build);
    Expect<Boolean>(Pos('cache hit:', Build.Stdout) > 0).ToBe(AHit);
    Expect<Integer>(RunChildCommand(ProjectRoot, ExpectedExe(ProjectRoot + '/build/probe'),
      [], Output)).ToBe(0);
    Expect<string>(Trim(Output)).ToBe('VALUE=' + IntToStr(AValue));
    TestRun := RunLwpt(['test', '--verbose'], ProjectRoot, Environment);
    RequireSuccess('linked object', TestRun);
    Expect<Boolean>(Pos('cache hit:', TestRun.Stdout) > 0).ToBe(AHit);
    Expect<Boolean>(Pos('VALUE=' + IntToStr(AValue), TestRun.Stdout) > 0).ToBe(True);
  end;

begin
  ProjectRoot := FScratch + '/object';
  Environment := CacheEnvironment(FScratch + '/object-cache', FScratch + '/object-marker');
  RecursiveDelete(ProjectRoot);
  RecursiveDelete(FScratch + '/object-cache');
  WriteTextFile(ProjectRoot + '/' + MANIFEST_FILE, '[package]'#10'name = "object"'#10
    + 'version = "0.0.0"'#10'units = ["source"]'#10'[build]'#10
    + 'probe = { source = "source/Probe.Test.pas", output = "build/probe" }'#10);
  WriteTextFile(ProjectRoot + '/source/Probe.Test.pas', 'program Probe;'#10
    + '{$L ../build/code/value.o}'#10
    + 'function ReadValue: LongInt; cdecl; external;'#10
    + 'begin WriteLn(''VALUE='', ReadValue) end.');
  CompileValue(11);
  Check(11, False);
  Check(11, True);
  CompileValue(22);
  Check(22, False);
  Check(22, True);
end;

procedure TTestCacheInputs.TestFlagUnitDirectoryInvalidatesFingerprint;
var
  ProjectRoot: string;
begin
  ProjectRoot := FScratch + '/flag-unit-directory';
  { A unit directory that only a [test] flag names. }
  WriteSearchProject(ProjectRoot,
    '[test]'#10'flags = ["-Fuextra"]'#10, 'uses Extra;'#10,
    'extra/Extra.pas',
    'unit Extra; interface const V = 1; implementation end.'#10);
  RequireEditRecompiles('flag-unit-directory', ProjectRoot,
    ProjectRoot + '/extra/Extra.pas',
    'unit Extra; interface const V = 2; implementation end.'#10, []);
end;

procedure TTestCacheInputs.TestProfileIncludeDirectoryInvalidatesFingerprint;
var
  ProjectRoot: string;
begin
  ProjectRoot := FScratch + '/profile-include-directory';
  { An include directory that only the compiler profile's args name. }
  WriteSearchProject(ProjectRoot,
      '[compiler]'#10
    + 'default = "pinned"'#10
    + '[compiler.profiles.pinned]'#10
    + 'driver = "fpc"'#10
    + 'args = ["-Fiincs"]'#10,
    '{$I Value.inc}'#10, 'incs/Value.inc', 'const V = 1;'#10);
  RequireEditRecompiles('profile-include-directory', ProjectRoot,
    ProjectRoot + '/incs/Value.inc', 'const V = 2;'#10, []);
end;

procedure TTestCacheInputs.TestConfigurationIncludeDirectoryInvalidatesFingerprint;
var
  ProjectRoot: string;
begin
  ProjectRoot := FScratch + '/cfg-include-directory';
  { An include directory that only the cfg file names: its -Fu lines reach
    the request's unit paths, its -Fi lines do not. }
  WriteSearchProject(ProjectRoot,
    '[lwpt]'#10'cfg-file = "custom.cfg"'#10, '{$I Value.inc}'#10,
    'incs/Value.inc', 'const V = 1;'#10);
  WriteTextFile(ProjectRoot + '/custom.cfg', '-Fiincs'#10);
  RequireEditRecompiles('cfg-include-directory', ProjectRoot,
    ProjectRoot + '/incs/Value.inc', 'const V = 2;'#10, []);
end;

procedure TTestCacheInputs.TestEnvironmentMacroDirectoryInvalidatesFingerprint;
var
  External, ProjectRoot: string;
begin
  ProjectRoot := FScratch + '/environment-macro-directory';
  External := FScratch + '/environment-macro-includes';
  { FPC replaces "$NAME$" in a search option with that environment
    variable, a set but empty one included, so the include directory lies
    outside the project. }
  WriteSearchProject(ProjectRoot,
    '[test]'#10
    + 'flags = ["-Fi$LWPT_FIXTURE_EMPTY$$LWPT_FIXTURE_INCLUDES$"]'#10,
    '{$I Value.inc}'#10, 'source/Unused.pas',
    'unit Unused; interface implementation end.'#10);
  RecursiveDelete(External);
  WriteTextFile(External + '/Value.inc', 'const V = 1;'#10);
  RequireEditRecompiles('environment-macro-directory', ProjectRoot,
    External + '/Value.inc', 'const V = 2;'#10,
    ['LWPT_FIXTURE_EMPTY=', 'LWPT_FIXTURE_INCLUDES=' + External]);
end;

procedure TTestCacheInputs.TestConfigurationDirectoryIncludeInvalidatesFingerprint;
var
  ProjectRoot: string;
begin
  ProjectRoot := FScratch + '/cfgdir-include';
  { The profile passes a response file. It adds a #CFGDIR directory and
    includes paths.cfg, which FPC finds there; only that file names the
    include directory. }
  WriteSearchProject(ProjectRoot,
      '[compiler]'#10
    + 'default = "pinned"'#10
    + '[compiler.profiles.pinned]'#10
    + 'driver = "fpc"'#10
    + 'args = ["@opts.rsp"]'#10,
    '{$I Value.inc}'#10, 'incs/Value.inc', 'const V = 1;'#10);
  WriteTextFile(ProjectRoot + '/opts.rsp',
    '#CFGDIR cfgs'#10'#INCLUDE paths.cfg'#10);
  WriteTextFile(ProjectRoot + '/cfgs/paths.cfg', '-Fiincs'#10);
  RequireEditRecompiles('cfgdir-include', ProjectRoot,
    ProjectRoot + '/incs/Value.inc', 'const V = 2;'#10, []);
end;

procedure TTestCacheInputs.TestUnboundedSearchEntryIsNeverReused;
var
  Environment: TStringArray;
  ProjectRoot: string;
  Run: TLwptResult;
  Attempt: Integer;
begin
  ProjectRoot := FScratch + '/unbounded-search-entry';
  { "incs/$FPCTARGET/../../incs" resolves to incs/ only once the compiler
    names its target; no fixed directory is known to hold it, so the
    program compiles every time, and sees each edit. }
  WriteSearchProject(ProjectRoot,
    '[test]'#10'flags = ["-Fiincs/$FPCTARGET/../../incs"]'#10,
    '{$I Value.inc}'#10, 'incs/Value.inc', 'const V = 1;'#10);
  RecursiveDelete(FScratch + '/unbounded-search-entry-cache');
  Environment := CacheEnvironment(FScratch + '/unbounded-search-entry-cache',
    FScratch + '/unbounded-search-entry-marker');
  for Attempt := 1 to 3 do
  begin
    if Attempt = 3 then
      WriteTextFile(ProjectRoot + '/incs/Value.inc', 'const V = 2;'#10);
    Run := RunLwpt(['test', '--verbose', '--jobs=1'], ProjectRoot,
      Environment);
    RequireSuccess('unbounded search entry run ' + IntToStr(Attempt), Run);
    Expect<Boolean>(Pos('cache bypass: unavailable (', Run.Stdout) > 0).ToBe(True);
    Expect<Boolean>(Pos('option "-Fiincs/$FPCTARGET/../../incs"', Run.Stdout) > 0).ToBe(True);
    Expect<Boolean>(Pos('cache hit:', Run.Stdout) = 0).ToBe(True);
    if Attempt = 3 then
      Expect<Boolean>(Pos('SEARCH V=2', Run.Stdout) > 0).ToBe(True)
    else
      Expect<Boolean>(Pos('SEARCH V=1', Run.Stdout) > 0).ToBe(True);
  end;
end;

procedure TTestCacheInputs.TestExhaustedMacroExpansionIsNeverReused;
const
  CHAIN_LENGTH = 70;
var
  Environment: TStringArray;
  ProjectRoot: string;
  Run: TLwptResult;
  Attempt, i: Integer;
begin
  ProjectRoot := FScratch + '/macro-chain';
  { FPC follows a chain of 70 "$NAME$" variables to the include directory;
    LWPT stops expanding at its bound, so it cannot know the directory and
    never reuses the result. }
  WriteSearchProject(ProjectRoot,
    '[test]'#10'flags = ["-Fi$LWPT_FIXTURE_CHAIN_0$"]'#10,
    '{$I Value.inc}'#10, 'incs/Value.inc', 'const V = 1;'#10);
  RecursiveDelete(FScratch + '/macro-chain-cache');
  Environment := CacheEnvironment(FScratch + '/macro-chain-cache',
    FScratch + '/macro-chain-marker');
  for i := 0 to CHAIN_LENGTH - 1 do
  begin
    SetLength(Environment, Length(Environment) + 1);
    Environment[High(Environment)] := 'LWPT_FIXTURE_CHAIN_' + IntToStr(i)
      + '=$LWPT_FIXTURE_CHAIN_' + IntToStr(i + 1) + '$';
  end;
  SetLength(Environment, Length(Environment) + 1);
  Environment[High(Environment)] := 'LWPT_FIXTURE_CHAIN_'
    + IntToStr(CHAIN_LENGTH) + '=' + ProjectRoot + '/incs';
  for Attempt := 1 to 2 do
  begin
    Run := RunLwpt(['test', '--verbose', '--jobs=1'], ProjectRoot,
      Environment);
    RequireSuccess('macro chain run ' + IntToStr(Attempt), Run);
    Expect<Boolean>(Pos('SEARCH V=1', Run.Stdout) > 0).ToBe(True);
    Expect<Boolean>(Pos('cache bypass: unavailable (', Run.Stdout) > 0).ToBe(True);
    Expect<Boolean>(Pos('option "-Fi$LWPT_FIXTURE_CHAIN_0$"', Run.Stdout) > 0).ToBe(True);
  end;
end;

procedure TTestCacheInputs.TestRepeatedIncludeUnderNewDirectoryInvalidates;
var
  ProjectRoot: string;
begin
  ProjectRoot := FScratch + '/repeated-include';
  { The profile's response file includes wrapper.cfg twice; after the
    #CFGDIR, FPC parses it again and its #INCLUDE finds later/paths.cfg,
    the only file that names the include directory. }
  WriteSearchProject(ProjectRoot,
      '[compiler]'#10
    + 'default = "pinned"'#10
    + '[compiler.profiles.pinned]'#10
    + 'driver = "fpc"'#10
    + 'args = ["@opts.rsp"]'#10,
    '{$I Value.inc}'#10, 'incs/Value.inc', 'const V = 1;'#10);
  WriteTextFile(ProjectRoot + '/opts.rsp', '#INCLUDE wrapper.cfg'#10
    + '#CFGDIR later'#10'#INCLUDE wrapper.cfg'#10);
  WriteTextFile(ProjectRoot + '/wrapper.cfg', '#INCLUDE paths.cfg'#10);
  WriteTextFile(ProjectRoot + '/paths.cfg', '-Fiunused'#10);
  WriteTextFile(ProjectRoot + '/later/paths.cfg', '-Fiincs'#10);
  RequireEditRecompiles('repeated-include', ProjectRoot,
    ProjectRoot + '/incs/Value.inc', 'const V = 2;'#10, []);
end;

{$IFDEF UNIX}
procedure TTestCacheInputs.TestFifoInUnitDirectoryDoesNotHangCachedRun;
var
  Environment: TStringArray;
  ProjectRoot: string;
  Seed, Hit: TLwptResult;
begin
  ProjectRoot := FScratch + '/fifo-unit-directory';
  { The fingerprint walks every file in a unit directory. A FIFO there has
    no writer, so opening it with a blocking open would hang the run; the
    fingerprint records it by type instead, and keeps doing so. }
  WriteSearchProject(ProjectRoot, '', 'const V = 1;'#10, 'source/Unused.pas',
    'unit Unused; interface implementation end.'#10);
  Expect<Integer>(FpMkfifo(ProjectRoot + '/source/pipe', &600)).ToBe(0);
  RecursiveDelete(FScratch + '/fifo-unit-directory-cache');
  Environment := CacheEnvironment(FScratch + '/fifo-unit-directory-cache',
    FScratch + '/fifo-unit-directory-marker');
  Seed := RunLwpt(['test', '--verbose', '--jobs=1'], ProjectRoot,
    Environment, FIFO_RUN_TIMEOUT_MILLISECONDS);
  RequireSuccess('FIFO unit directory seed', Seed);
  Expect<Boolean>(Pos('cache miss: no-result', Seed.Stdout) > 0).ToBe(True);
  Hit := RunLwpt(['test', '--verbose', '--jobs=1'], ProjectRoot,
    Environment, FIFO_RUN_TIMEOUT_MILLISECONDS);
  RequireSuccess('FIFO unit directory rerun', Hit);
  Expect<Boolean>(Pos('cache hit:', Hit.Stdout) > 0).ToBe(True);
end;

procedure TTestCacheInputs.TestConfigurationSwappedForFifoDoesNotHangCachedRun;
var
  Environment: TStringArray;
  ProjectRoot: string;
  Run: TLwptResult;
begin
  ProjectRoot := FScratch + '/cfg-fifo-cached';
  { A replaces the cfg file with a FIFO that has no writer. B compiles from
    the run's copy, but its cache fingerprint hashes the live cfg file; that
    read must not block, and the run's input check then voids B. }
  RecursiveDelete(ProjectRoot);
  WriteTextFile(ProjectRoot + '/lwpt.toml',
      '[package]'#10
    + 'name = "cfg-fifo-fixture"'#10
    + 'version = "0.0.0"'#10
    + 'units = ["source"]'#10);
  WriteTextFile(ProjectRoot + '/lwpt.cfg', '# fixture configuration'#10);
  WriteTextFile(ProjectRoot + '/tests/A.Test.pas',
      'program A;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses BaseUnix, SysUtils;'#10
    + 'begin'#10
    + '  if not DeleteFile(''' + ProjectRoot + '/lwpt.cfg'') then Halt(2);'#10
    + '  if FpMkfifo(''' + ProjectRoot + '/lwpt.cfg'', &600) <> 0 then '
    + 'Halt(3);'#10
    + 'end.'#10);
  WriteTextFile(ProjectRoot + '/tests/B.Test.pas',
    'program B;'#10'begin'#10'end.'#10);
  RecursiveDelete(FScratch + '/cfg-fifo-cached-cache');
  Environment := CacheEnvironment(FScratch + '/cfg-fifo-cached-cache',
    FScratch + '/cfg-fifo-cached-marker');
  Run := RunLwpt(['test', '--verbose', '--jobs=1'], ProjectRoot,
    Environment, FIFO_RUN_TIMEOUT_MILLISECONDS);
  Expect<Integer>(Run.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('tests/A.Test.pas ... pass', Run.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('tests/B.Test.pas ... VOID (compiler inputs changed '
    + 'after this test run started (lwpt.cfg)', Run.Stdout) > 0).ToBe(True);
end;
{$ENDIF}

procedure TTestCacheInputs.SetupTests;
begin
  Test('a unit directory named by a test flag invalidates the fingerprint',
    TestFlagUnitDirectoryInvalidatesFingerprint);
  Test('an external resource changes both the published binary and the test result',
    TestLinkedResource);
  Test('a separately compiled object invalidates a test outside its search roots',
    TestLinkedObject);
  Test('an include directory named by the compiler profile invalidates the '
    + 'fingerprint', TestProfileIncludeDirectoryInvalidatesFingerprint);
  Test('an include directory named only by the cfg file invalidates the '
    + 'fingerprint', TestConfigurationIncludeDirectoryInvalidatesFingerprint);
  Test('an include directory behind an environment macro invalidates the '
    + 'fingerprint', TestEnvironmentMacroDirectoryInvalidatesFingerprint);
  Test('an include directory named by a #CFGDIR-found file invalidates the '
    + 'fingerprint', TestConfigurationDirectoryIncludeInvalidatesFingerprint);
  Test('a search entry no fixed directory holds is never reused',
    TestUnboundedSearchEntryIsNeverReused);
  Test('a macro chain past the expansion bound is never reused',
    TestExhaustedMacroExpansionIsNeverReused);
  Test('a file included again after #CFGDIR invalidates the fingerprint',
    TestRepeatedIncludeUnderNewDirectoryInvalidates);
  Test('a declared compiler-profile input invalidates the fingerprint',
    TestDeclaredCompilerInputInvalidatesFingerprint);
  Test('another build of the compiler invalidates the fingerprint',
    TestCompilerBuildChangeInvalidatesFingerprint);
  {$IFDEF UNIX}
  Test('a FIFO in a unit directory neither hangs nor defeats the cache',
    TestFifoInUnitDirectoryDoesNotHangCachedRun);
  Test('a cfg file swapped for a FIFO does not hang a cached run',
    TestConfigurationSwappedForFifoDoesNotHangCachedRun);
  {$ENDIF}
end;

begin
  TestRunnerProgram.AddSuite(TTestCacheInputs.Create('test executable cache inputs'));
  TestRunnerProgram.Run;
end.

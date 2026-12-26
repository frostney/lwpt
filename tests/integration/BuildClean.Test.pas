{ BuildClean.Test — non-destructive `lwpt build --clean`.

  Contract under test:

    build --clean   compiles in a fresh private session and forces
                    source recompilation without deleting shared files
                    under build/
    build --clean   leaves non-artefact files under build/ alone
    build --clean   with no build/ dir at all succeeds (nothing to
                    clean is not an error)
    build --clean   never follows or modifies paths it does not own

  Goes through the real binary via Tests.LwptSubprocess so flag parsing
  and the non-destructive clean path inside CmdBuild are both covered.
  The planted artefact files are empty decoys: FPC never reads them
  because private output paths plus -B force a full rebuild — the test
  checks they remain untouched. }

program BuildClean.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  Classes,
  SysUtils,

  LWPT.BuildSession,
  LWPT.Core,
  LWPT.ObjectStore,
  Platform,
  TestingPascalLibrary,
  Tests.CompilerWrapper,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch;

type
  TBuildClean = class(TTestSuite)
  private
    FScratch: string;
    procedure WipeOutputs;
    procedure PlantDecoys;
    procedure RequireAppPrints(const ALabel, ARoot, AExpected: string);
    function RequireReusedBuild(const ALabel, ARoot: string;
      const AEnvironment: array of string): string;
    procedure RequireChangedBuild(const ALabel, ARoot, ABefore: string;
      const AEnvironment: array of string);
  protected
    procedure BeforeAll; override;
  public
    procedure SetupTests; override;
    procedure TestCleanLeavesSharedArtefactsUntouched;
    procedure TestCleanKeepsNonArtefactFiles;
    procedure TestCleanWithoutBuildDirSucceeds;
    procedure TestNoCacheBypassesReusableBuildResult;
    procedure TestPrerequisiteOutputChangeInvalidatesDependentResult;
    procedure TestFlagSearchDirectoryInvalidatesResult;
    procedure TestProjectRootIncludeInvalidatesResult;
    procedure TestLateRootInputBlocksPublication;
    procedure TestUnselectedCrossTarget;
    procedure TestParallelSelectedOutputs;
    procedure TestNestedRootSource;
    procedure TestImplicitProfileOutput;
    procedure TestUnboundedSearchEntryBuildsWithoutReuse;
    procedure TestDeclaredCompilerInputInvalidatesResult;
    procedure TestCompilerBuildChangeInvalidatesResult;
    {$IFDEF UNIX}
    procedure TestCleanDoesNotFollowSymlinkedDirs;
    procedure TestCompilerCommandFileInvalidatesResult;
    procedure TestGeneratedCompilerOrder;
    {$ENDIF}
  end;

procedure TBuildClean.BeforeAll;
const
  TRIVIAL = 'begin'#10'end.'#10;
begin
  FScratch := CreateScratchRoot('build-clean');
  RecursiveDelete(FScratch);

  WriteTextFile(FScratch + '/lwpt.toml',
      '[package]'#10
    + 'name = "buildclean"'#10
    + 'version = "0.0.0"'#10
    + 'units = ["src"]'#10
    + #10
    + '[build]'#10
    + 'alpha = { source = "src/alpha.pas", output = "build/alpha" }'#10);
  WriteTextFile(FScratch + '/src/alpha.pas', 'program alpha;'#10 + TRIVIAL);
end;

procedure TBuildClean.WipeOutputs;
begin
  RecursiveDelete(FScratch + '/build');
end;

{ Shared artefacts a previous FPC run could have left: the target's own,
  a dependency unit's, and one in a nested dir. A session-safe clean
  cannot assume it owns any of them. }
procedure TBuildClean.PlantDecoys;
begin
  WriteTextFile(FScratch + '/build/alpha.ppu', '');
  WriteTextFile(FScratch + '/build/SomeDep.ppu', '');
  WriteTextFile(FScratch + '/build/SomeDep.o', '');
  WriteTextFile(FScratch + '/build/nested/Other.or', '');
  WriteTextFile(FScratch + '/build/nested/Other.reslst', '');
end;

{ ── tests ─────────────────────────────────────────────────────────── }

procedure TBuildClean.TestCleanLeavesSharedArtefactsUntouched;
var R: TLwptResult;
begin
  WipeOutputs;
  PlantDecoys;
  R := RunLwpt(['build', '--clean'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(FileExists(ExpectedExe(FScratch + '/build/alpha')))
    .ToBe(True);
  { Shared paths belong to neither this session nor its clean operation. }
  Expect<Boolean>(FileExists(FScratch + '/build/SomeDep.ppu')).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/build/SomeDep.o')).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/build/nested/Other.or'))
    .ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/build/nested/Other.reslst'))
    .ToBe(True);
end;

procedure TBuildClean.TestCleanKeepsNonArtefactFiles;
var R: TLwptResult;
begin
  WipeOutputs;
  WriteTextFile(FScratch + '/build/keep.txt', 'not an artefact'#10);
  R := RunLwpt(['build', '--clean'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(FileExists(FScratch + '/build/keep.txt')).ToBe(True);
end;

procedure TBuildClean.TestCleanWithoutBuildDirSucceeds;
var R: TLwptResult;
begin
  WipeOutputs;
  R := RunLwpt(['build', '--clean'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(FileExists(ExpectedExe(FScratch + '/build/alpha')))
    .ToBe(True);
  Expect<Boolean>(Pos('build mode: dev', R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('build mode: dev, clean', R.Stdout) = 0).ToBe(True);
end;

procedure TBuildClean.TestNoCacheBypassesReusableBuildResult;
var
  CacheRoot: string;
  Environment: array of string;
  First, Hit, Bypassed, CleanBypassed: TLwptResult;
begin
  WipeOutputs;
  CacheRoot := FScratch + '/cache';
  RecursiveDelete(CacheRoot);
  SetLength(Environment, 1);
  Environment[0] := CACHE_DIR_ENV + '=' + CacheRoot;

  First := RunLwpt(['build', '--verbose'], FScratch, Environment);
  Expect<Integer>(First.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('cache miss: no-result', First.Stdout) > 0).ToBe(True);

  Hit := RunLwpt(['build', '--verbose'], FScratch, Environment);
  Expect<Integer>(Hit.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('cache hit:', Hit.Stdout) > 0).ToBe(True);

  Bypassed := RunLwpt(['build', '--verbose', '--no-cache'], FScratch,
    Environment);
  Expect<Integer>(Bypassed.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('cache miss: disabled', Bypassed.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('cache hit:', Bypassed.Stdout) = 0).ToBe(True);

  CleanBypassed := RunLwpt(
    ['build', '--verbose', '--clean', '--no-cache'], FScratch, Environment);
  Expect<Integer>(CleanBypassed.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('cache miss: disabled', CleanBypassed.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('cache hit:', CleanBypassed.Stdout) = 0).ToBe(True);
end;

procedure TBuildClean.TestPrerequisiteOutputChangeInvalidatesDependentResult;
var
  CacheRoot: string;
  Environment: array of string;
  First, Second, Changed: TLwptResult;
  procedure RequireSuccessfulRun(const ALabel: string;
    const ARun: TLwptResult);
  var
    Diagnostics: TStringList;
  begin
    if ARun.ExitCode = 0 then Exit;
    Diagnostics := TStringList.Create;
    try
      DumpRunFailure(ALabel, ARun, 0, Diagnostics);
      Fail(Diagnostics.Text);
    finally
      Diagnostics.Free;
    end;
  end;
begin
  WipeOutputs;
  CacheRoot := FScratch + '/graph-cache';
  RecursiveDelete(CacheRoot);
  SetLength(Environment, 1);
  Environment[0] := CACHE_DIR_ENV + '=' + CacheRoot;
  WriteTextFile(FScratch + '/alpha-src/value.inc',
    'const GENERATED_VALUE = ''ONE'';'#10);
  WriteTextFile(FScratch + '/alpha-src/alpha.pas',
    'program alpha;'#10'begin end.'#10);
  WriteTextFile(FScratch + '/app-src/app.pas',
    'program app;'#10
    + '{$I ../build/' + ExtractFileName(ExpectedExe('alpha')) + '}'#10
    + 'begin WriteLn(GENERATED_VALUE); end.'#10);
  WriteTextFile(FScratch + '/scripts/publish-include.pas',
    'program PublishInclude;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses Classes, SysUtils;'#10
    + 'var Lines: TStringList;'#10
    + 'begin'#10
    + '  Lines := TStringList.Create;'#10
    + '  try'#10
    + '    Lines.LoadFromFile(ParamStr(1));'#10
    + '    Lines.SaveToFile(ParamStr(2));'#10
    + '  finally'#10
    + '    Lines.Free;'#10
    + '  end;'#10
    + 'end.'#10);
  WriteTextFile(FScratch + '/lwpt.toml',
      '[package]'#10
    + 'name = "buildcachegraph"'#10
    + 'version = "0.0.0"'#10
    + 'units = ["alpha-src", "app-src"]'#10
    + #10
    + '[build]'#10
    + 'alpha = { source = "alpha-src/alpha.pas", output = "build/alpha", '
    + 'postbuild = { publish = { command = "instantfpc", '
    + 'args = ["scripts/publish-include.pas", "alpha-src/value.inc", '
    + '"{item.output}"] } } }'#10
    + 'app = { source = "app-src/app.pas", output = "build/app", '
    + 'depends = ["alpha"] }'#10);

  First := RunLwpt(['build', '--verbose'], FScratch, Environment);
  RequireSuccessfulRun('first prerequisite build', First);
  Expect<Boolean>(Pos('cache hit:', First.Stdout) = 0).ToBe(True);
  Second := RunLwpt(['build', '--verbose'], FScratch, Environment);
  RequireSuccessfulRun('second prerequisite build', Second);
  Expect<Boolean>(Pos('cache hit:', Second.Stdout) > 0).ToBe(True);

  WriteTextFile(FScratch + '/alpha-src/value.inc',
    'const GENERATED_VALUE = ''TWO'';'#10);
  Changed := RunLwpt(['build', '--verbose'], FScratch, Environment);
  RequireSuccessfulRun('changed prerequisite build', Changed);
  Expect<Boolean>(Pos('cache hit:', Changed.Stdout) = 0).ToBe(True);
end;

{ A project in its own directory with one build entry, app, whose [build]
  flags are AFlags and whose include Value.inc lives in incs/. }
procedure WriteFlagManifest(const ARoot, AFlags: string;
  const AExtra: string = ''; const ASibling: string = '');
begin
  WriteTextFile(ARoot + '/' + MANIFEST_FILE,
      '[package]'#10
    + 'name = "buildflagsearch"'#10
    + 'version = "0.0.0"'#10
    + 'units = ["src"]'#10
    + #10
    + '[build]'#10
    + 'app = { source = "src/app.pas", output = "build/app", flags = ['
    + AFlags + ']' + AExtra + ' }'#10 + ASibling);
end;

function WriteFlagProject(const ARoot, AFlags: string): string;
begin
  RecursiveDelete(ARoot);
  WriteFlagManifest(ARoot, AFlags);
  WriteTextFile(ARoot + '/src/app.pas',
    'program app;'#10'{$I Value.inc}'#10'begin WriteLn(V); end.'#10);
  WriteTextFile(ARoot + '/incs/Value.inc', 'const V = 1;'#10);
  Result := ARoot;
end;

procedure TBuildClean.TestFlagSearchDirectoryInvalidatesResult;
var
  Environment: array of string;
  ProjectRoot: string;
  First, Hit, Changed: TLwptResult;
begin
  { An include directory that only the entry's flags name is a reusable-
    result input. }
  ProjectRoot := WriteFlagProject(FScratch + '/flag-search',
    '"-Fiincs"');
  RecursiveDelete(FScratch + '/flag-search-cache');
  SetLength(Environment, 1);
  Environment[0] := CACHE_DIR_ENV + '=' + FScratch + '/flag-search-cache';
  First := RunLwpt(['build', '--verbose'], ProjectRoot, Environment);
  Expect<Integer>(First.ExitCode).ToBe(0);
  Hit := RunLwpt(['build', '--verbose'], ProjectRoot, Environment);
  Expect<Integer>(Hit.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('cache hit:', Hit.Stdout) > 0).ToBe(True);
  WriteTextFile(ProjectRoot + '/incs/Value.inc', 'const V = 2;'#10);
  Changed := RunLwpt(['build', '--verbose'], ProjectRoot, Environment);
  Expect<Integer>(Changed.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('cache hit:', Changed.Stdout) = 0).ToBe(True);
end;

procedure TBuildClean.TestProjectRootIncludeInvalidatesResult;
var
  Root, Before: string;
  Environment: array of string;
begin
  Root := WriteFlagProject(FScratch + '/root-include', '');
  RecursiveDelete(FScratch + '/root-include-cache');
  SetLength(Environment, 1);
  Environment[0] := CACHE_DIR_ENV + '=' + FScratch + '/root-include-cache';
  WriteTextFile(Root + '/Value.inc', 'const V = 1;'#10);
  Before := RequireReusedBuild('root include', Root, Environment);
  RequireAppPrints('before edit', Root, '1');
  WriteTextFile(Root + '/Value.inc', 'const V = 2;'#10);
  RequireChangedBuild('root include', Root, Before, Environment);
  RequireAppPrints('after edit', Root, '2');
end;

procedure TBuildClean.TestUnselectedCrossTarget;
var
  Root: string;
  Run: TLwptResult;
  Environment: array of string;
begin
  Root := WriteFlagProject(FScratch + '/sibling', '');
  SetLength(Environment, 1);
  Environment[0] := CACHE_DIR_ENV + '=' + FScratch + '/sibling-cache';
  WriteFlagManifest(Root, '', '',
    'other = { source = "src/other.pas", output = "tool", '
    + 'target = { os = "win64", architecture = "x86_64" } }'#10);
  WriteTextFile(Root + '/src/app.pas',
    'program app;'#10'{$I tool}'#10'begin WriteLn(V); end.'#10);
  WriteTextFile(Root + '/tool', 'const V = 1;'#10);
  Run := RunLwpt(['build', 'app'], Root, Environment);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  RequireAppPrints('extensionless include', Root, '1');
  WriteTextFile(Root + '/tool.exe', 'other target output');
  Run := RunLwpt(['build', 'app', '--verbose'], Root, Environment);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('cache hit:', Run.Stdout) > 0).ToBe(True);
  WriteTextFile(Root + '/tool', 'const V = 2;'#10);
  Run := RunLwpt(['build', 'app'], Root, Environment);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  RequireAppPrints('edited extensionless include', Root, '2');
end;

procedure TBuildClean.TestImplicitProfileOutput;
var
  Root, OutputPath: string;
  Env: array of string;

  procedure Check(const ACommand: string; const AHit: Boolean);
  var R: TLwptResult;
  begin
    if ACommand = 'build' then
      R := RunLwpt(['build', 'app', '--verbose'], Root, Env)
    else
      R := RunLwpt(['test', '--verbose'], Root, Env);
    if R.ExitCode <> 0 then Fail(R.Stdout + R.Stderr);
    Expect<Boolean>(Pos('cache hit:', R.Stdout) > 0).ToBe(AHit);
  end;

begin
  Root := WriteFlagProject(FScratch + '/profile-output', '');
  SetLength(Env, 1);
  Env[0] := CACHE_DIR_ENV + '=' + Root + '-cache';
  WriteTextFile(Root + '/' + MANIFEST_FILE,
    '[package]'#10'name = "known"'#10'version = "1.0.0"'#10
    + 'units = ["src"]'#10'[compiler.profiles.fpc]'#10'driver = "fpc"'#10
    + '[build]'#10'app = { source = "src/app.pas", output = "build/app" }'#10
    + 'tool = { source = "src/tool.pas", output = "tool", compiler = "fpc" }'#10);
  WriteTextFile(Root + '/src/Smoke.Test.pas', 'program smoke; begin end.');
  WriteTextFile(Root + '/Value.inc', 'const V = 1;'#10);
  OutputPath := ExpectedExe(Root + '/tool');
  Check('build', False);
  Check('test', False);
  WriteTextFile(OutputPath, 'another job published this');
  Check('build', True);
  Check('test', True);
end;

procedure TBuildClean.TestParallelSelectedOutputs;
var
  Root: string;
  Run: TLwptResult;
begin
  Root := WriteFlagProject(FScratch + '/parallel-outputs', '');
  WriteTextFile(Root + '/' + MANIFEST_FILE,
    '[package]'#10'name = "parallel"'#10'version = "1.0.0"'#10
    + 'units = ["src"]'#10'[build]'#10
    + 'tool = { source = "src/tool.pas", output = "tool" }'#10
    + 'app = { source = "src/app.pas", output = "build/app", '
    + 'target = { os = "' + Platform.GetBuildOS + '", architecture = "'
    + Platform.GetBuildArch + '" } }'#10);
  WriteTextFile(Root + '/src/tool.pas', 'program tool; begin end.'#10);
  WriteTextFile(Root + '/Value.inc', 'const V = 1;'#10);
  Run := RunLwpt(['build', '--jobs', '2', '--no-cache'], Root);
  if Run.ExitCode <> 0 then Fail(Run.Stdout + Run.Stderr);
  Expect<Boolean>(FileExists(ExpectedExe(Root + '/tool'))).ToBe(True);
  RequireAppPrints('parallel build', Root, '1');
end;

procedure TBuildClean.TestNestedRootSource;

  procedure Check(const ADir, ASource: string);
  var
    Root, Before, Header: string;
    Run: TLwptResult;
    Environment: array of string;
  begin
    Root := WriteFlagProject(FScratch + '/' + ADir, '');
    SetLength(Environment, 1);
    Environment[0] := CACHE_DIR_ENV + '=' + Root + '-cache';
    Header := '[package]'#10'name = "nested"'#10'version = "1.0.0"'#10
      + 'units = ["src"]'#10'[build]'#10'app = { source = "'
      + ASource + '", output = "build/app"';
    WriteTextFile(Root + '/' + MANIFEST_FILE, Header + ' }'#10);
    WriteTextFile(Root + '/app.pas',
      'program app;'#10'{$I incs/Value.inc}'#10'begin WriteLn(V); end.'#10);
    ForceDirectories(Root + '/build');
    Before := RequireReusedBuild(ASource, Root, Environment);
    RequireAppPrints(ASource, Root, '1');
    WriteTextFile(Root + '/incs/Value.inc', 'const V = 2;'#10);
    RequireChangedBuild(ASource, Root, Before, Environment);
    RequireAppPrints(ASource, Root, '2');
    WriteTextFile(Root + '/' + MANIFEST_FILE, Header
      + ', postbuild = { edit = { command = "instantfpc", '
      + 'args = ["tools/edit.pas"] } } }'#10);
    WriteTextFile(Root + '/tools/edit.pas',
      'program edit;'#10'var F: Text;'#10
      + 'begin Assign(F, ''incs/Value.inc''); Rewrite(F); '
      + 'WriteLn(F, ''const V = 3;''); Close(F); end.'#10);
    Run := RunLwpt(['build', '--no-cache'], Root, Environment);
    Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
    Expect<Boolean>(Pos('inputs changed during compilation', Run.Stdout
      + Run.Stderr) > 0).ToBe(True);
    RequireAppPrints(ASource, Root, '2');
  end;

begin
  Check('bare-root', 'app.pas');
  Check('dot-root', './app.pas');
end;

{ The compiler tries the root before "incs", so an include name that
  appears there changes the result. No compile reads the other file. }
procedure TBuildClean.TestLateRootInputBlocksPublication;
var
  Root: string;

  function BuildAndWrite(const AName: string): TLwptResult;
  begin
    WriteTextFile(Root + '/incs/Value.inc', 'const V = 2;'#10);
    WriteFlagManifest(Root, '"-Fiincs"',
      ', postbuild = { edit = { command = "instantfpc", '
      + 'args = ["tools/edit.pas"] } }');
    WriteTextFile(Root + '/tools/edit.pas',
      'program edit;'#10'var F: Text;'#10
      + 'begin Assign(F, ''' + AName + '''); Rewrite(F); '
      + 'WriteLn(F, ''const V = 3;''); Close(F); end.'#10);
    Result := RunLwpt(['build', '--no-cache'], Root);
    Expect<Boolean>(FileExists(Root + '/' + AName)).ToBe(True);
  end;

var
  Run: TLwptResult;
begin
  Root := WriteFlagProject(FScratch + '/late-root', '"-Fiincs"');
  Run := RunLwpt(['build'], Root);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Run := BuildAndWrite('Value.inc');
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('inputs changed during compilation', Run.Stdout
    + Run.Stderr) > 0).ToBe(True);
  RequireAppPrints('failed publication', Root, '1');
  Expect<Boolean>(SysUtils.DeleteFile(Root + '/Value.inc')).ToBe(True);
  Run := BuildAndWrite('unrelated.txt');
  Expect<Integer>(Run.ExitCode).ToBe(0);
  RequireAppPrints('unrelated root file', Root, '2');
end;

procedure TBuildClean.TestUnboundedSearchEntryBuildsWithoutReuse;
var
  Environment: array of string;
  ProjectRoot: string;
  Run: TLwptResult;
  Attempt: Integer;
begin
  { No fixed directory is known to hold "incs/$FPCTARGET/../../incs", so the
    entry builds every time and its result is never stored. }
  ProjectRoot := WriteFlagProject(FScratch + '/unbounded-search',
    '"-Fiincs/$FPCTARGET/../../incs"');
  RecursiveDelete(FScratch + '/unbounded-search-cache');
  SetLength(Environment, 1);
  Environment[0] := CACHE_DIR_ENV + '=' + FScratch
    + '/unbounded-search-cache';
  for Attempt := 1 to 2 do
  begin
    Run := RunLwpt(['build', '--verbose'], ProjectRoot, Environment);
    Expect<Integer>(Run.ExitCode).ToBe(0);
    Expect<Boolean>(Pos('cache miss: unbounded-inputs', Run.Stdout) > 0)
      .ToBe(True);
    Expect<Boolean>(Pos('cache stored:', Run.Stdout) = 0).ToBe(True);
  end;
end;

{ A project in ARoot with one build entry, app, compiled through the
  compiler section ACompiler, whose executable writes "one" or "two" by the
  define the compiler receives. }
procedure WriteLayoutProject(const ARoot, ACompiler: string);
begin
  WriteTextFile(ARoot + '/lwpt.toml',
      '[package]'#10
    + 'name = "buildlayout"'#10
    + 'version = "0.0.0"'#10
    + 'units = ["src"]'#10
    + ACompiler
    + #10
    + '[build]'#10
    + 'app = { source = "src/app.pas", output = "build/app" }'#10);
  WriteTextFile(ARoot + '/src/app.pas',
      'program app;'#10
    + 'begin'#10
    + '{$IFDEF ONE} WriteLn(''one''); {$ENDIF}'#10
    + '{$IFDEF TWO} WriteLn(''two''); {$ENDIF}'#10
    + 'end.'#10);
end;

{ The published executable must print AExpected: the define the compiler
  command derived from a file only it reads reached the build. }
procedure TBuildClean.RequireAppPrints(const ALabel, ARoot,
  AExpected: string);
var
  Output: string;
begin
  Expect<Integer>(RunChildCommand(ARoot,
    ExpectedExe(ARoot + '/build/app'), [], Output)).ToBe(0);
  if Trim(Output) <> AExpected then
    Fail(ALabel + ': build/app printed "' + Trim(Output) + '", expected "'
      + AExpected + '"');
end;

{ Builds ARoot twice and requires the second build to reuse the first
  result; returns the published executable's bytes. }
function TBuildClean.RequireReusedBuild(const ALabel, ARoot: string;
  const AEnvironment: array of string): string;
var
  Seed, Hit: TLwptResult;
begin
  Seed := RunLwpt(['build', '--verbose'], ARoot, AEnvironment);
  Expect<Integer>(Seed.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('cache stored:', Seed.Stdout) > 0).ToBe(True);
  Hit := RunLwpt(['build', '--verbose'], ARoot, AEnvironment);
  Expect<Integer>(Hit.ExitCode).ToBe(0);
  if Pos('cache hit:', Hit.Stdout) = 0 then
    Fail(ALabel + ': an unchanged rebuild did not reuse the result:'#10
      + Hit.Stdout + Hit.Stderr);
  Result := ReadBinaryFile(ExpectedExe(ARoot + '/build/app'));
end;

{ After an edit only the compiler command sees, the next build must compile
  again and publish a different executable than ABefore. }
procedure TBuildClean.RequireChangedBuild(const ALabel, ARoot,
  ABefore: string;
  const AEnvironment: array of string);
var
  Changed: TLwptResult;
begin
  Changed := RunLwpt(['build', '--verbose'], ARoot, AEnvironment);
  Expect<Integer>(Changed.ExitCode).ToBe(0);
  if Pos('cache hit:', Changed.Stdout) > 0 then
    Fail(ALabel + ': the build reused a result from before the edit:'#10
      + Changed.Stdout);
  Expect<Boolean>(ReadBinaryFile(ExpectedExe(ARoot + '/build/app'))
    = ABefore).ToBe(False);
end;

procedure TBuildClean.TestDeclaredCompilerInputInvalidatesResult;
var
  Environment: array of string;
  ProjectRoot, Before: string;
begin
  { The wrapper reads tools/layout.txt, which no compiler argument names;
    declaring it makes a change to it alone rebuild the executable. }
  ProjectRoot := FScratch + '/declared-input';
  RecursiveDelete(ProjectRoot);
  RecursiveDelete(FScratch + '/declared-input-cache');
  SetLength(Environment, 3);
  Environment[0] := CACHE_DIR_ENV + '=' + FScratch + '/declared-input-cache';
  Environment[1] := BUILD_SESSION_DIR_ENV + '=' + FScratch + '/relocated';
  Environment[2] := WRAPPER_LOG_ENV + '=' + FScratch + '/wrapper-log';
  WriteLayoutProject(ProjectRoot, LayoutWrapperCompilerSection(
    '"' + WRAPPER_SCRIPT_FILE + '", "' + WRAPPER_LAYOUT_FILE + '"'));
  WriteLayoutWrapper(ProjectRoot, 'ONE');
  Before := RequireReusedBuild('declared input', ProjectRoot, Environment);
  RequireAppPrints('declared input', ProjectRoot, 'one');
  WriteTextFile(ProjectRoot + '/' + WRAPPER_LAYOUT_FILE, 'TWO'#10);
  RequireChangedBuild('declared input', ProjectRoot, Before, Environment);
  RequireAppPrints('declared input', ProjectRoot, 'two');
  CheckWrapperCaches(ProjectRoot, FScratch + '/relocated', FScratch + '/wrapper-log');
end;

procedure TBuildClean.TestCompilerBuildChangeInvalidatesResult;
var
  Environment: array of string;
  ProjectRoot, Before: string;
begin
  { The profile's command stays the same on disk and declares no inputs,
    so nothing LWPT hashes changes; only the build the compiler reports
    does, as when a shim's target is relinked from 3.2.4-rc2+1 to rc2+3.
    The old result was built by the other compiler and must not be
    reused. }
  ProjectRoot := FScratch + '/compiler-build';
  RecursiveDelete(ProjectRoot);
  RecursiveDelete(FScratch + '/compiler-build-cache');
  SetLength(Environment, 1);
  Environment[0] := CACHE_DIR_ENV + '=' + FScratch + '/compiler-build-cache';
  WriteLayoutProject(ProjectRoot, LayoutWrapperCompilerSection(''));
  WriteLayoutWrapper(ProjectRoot, 'ONE', True);
  Before := RequireReusedBuild('compiler build', ProjectRoot, Environment);
  RequireAppPrints('compiler build', ProjectRoot, 'one');
  WriteTextFile(ProjectRoot + '/' + WRAPPER_LAYOUT_FILE, 'TWO'#10);
  RequireChangedBuild('compiler build', ProjectRoot, Before, Environment);
  RequireAppPrints('compiler build', ProjectRoot, 'two');
end;

{ Unix only: the wrapper is a POSIX sh script run directly as the command,
  the shape #474 reports. Windows runs no script as a command without an
  interpreter; there the declared-input test above covers the fingerprint,
  and LWPT.CompilerRegistry.Test pins which commands count as inputs. }
{$IFDEF UNIX}
procedure TBuildClean.TestGeneratedCompilerOrder;
var
  Root, Wrapper: string;
  Run: TLwptResult;
begin
  Root := WriteFlagProject(FScratch + '/generated-compiler', '');
  WriteTextFile(Root + '/' + MANIFEST_FILE,
    '[package]'#10'name = "generated"'#10'version = "1.0.0"'#10
    + 'units = ["src"]'#10'[compiler.profiles.wrapped]'#10'driver = "fpc"'#10
    + 'command = "tools/generated"'#10'[build]'#10
    + 'tool = { source = "src/tool.pas", output = "build/tool" }'#10
    + 'app = { source = "src/app.pas", output = "build/app", compiler = "wrapped", '
    + 'depends = ["tool"], prebuild = { setup = { command = "/bin/mv", '
    + 'args = ["tools/template", "tools/generated"] } } }'#10);
  WriteTextFile(Root + '/src/tool.pas', 'program tool; begin end.');
  WriteTextFile(Root + '/Value.inc', 'const V = 1;'#10);
  Wrapper := '#!/bin/sh'#10
    + 'echo ran >> tools/probed'#10
    + 'test -f build/tool || exit 43'#10
    + 'exec ''' + TestCompilerExecutable + ''' "$@"'#10;
  WriteTextFile(Root + '/tools/template', Wrapper);
  Expect<Integer>(fpChmod(Root + '/tools/template', &755)).ToBe(0);
  Run := RunLwpt(['build', 'app', '--no-cache', '--run'], Root);
  if Run.ExitCode <> 0 then Fail(Run.Stdout + Run.Stderr);
  Expect<Boolean>(FileExists(Root + '/tools/probed')).ToBe(True);
  RequireAppPrints('wrapper from prebuild', Root, '1');
  { Leave the compiler installed so any premature probe would be visible. }
  Expect<Boolean>(DeleteFile(Root + '/tools/probed')).ToBe(True);
  WriteTextFile(Root + '/src/tool.pas', 'not Pascal');
  Run := RunLwpt(['build', 'app', '--no-cache', '--run'], Root);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('blocked', Run.Stdout + Run.Stderr) > 0).ToBe(True);
  Expect<Boolean>(FileExists(Root + '/tools/probed')).ToBe(False);
end;

procedure TBuildClean.TestCompilerCommandFileInvalidatesResult;
var
  Environment: array of string;
  ProjectRoot, Before: string;

  procedure WriteWrapper(const ADefine: string);
  begin
    WriteTextFile(ProjectRoot + '/tools/fpc',
      '#!/bin/sh'#10'exec ''' + TestCompilerExecutable + ''' -d' + ADefine
      + ' "$@"'#10);
    Expect<Integer>(fpChmod(ProjectRoot + '/tools/fpc', &755)).ToBe(0);
  end;

begin
  { A profile command given as a path is an input itself: editing the
    wrapper script, and nothing else, rebuilds the executable. }
  ProjectRoot := FScratch + '/command-file';
  RecursiveDelete(ProjectRoot);
  RecursiveDelete(FScratch + '/command-file-cache');
  SetLength(Environment, 1);
  Environment[0] := CACHE_DIR_ENV + '=' + FScratch + '/command-file-cache';
  WriteLayoutProject(ProjectRoot,
      '[compiler]'#10
    + 'default = "wrapped"'#10
    + '[compiler.profiles.wrapped]'#10
    + 'driver = "fpc"'#10
    + 'command = "tools/fpc"'#10);
  WriteWrapper('ONE');
  Before := RequireReusedBuild('command file', ProjectRoot, Environment);
  RequireAppPrints('command file', ProjectRoot, 'one');
  WriteWrapper('TWO');
  RequireChangedBuild('command file', ProjectRoot, Before, Environment);
  RequireAppPrints('command file', ProjectRoot, 'two');
end;
{$ENDIF}

{ Clean must not traverse build/ at all, including through a symlink.
  Unix only because Windows symlink creation needs privileges. Compiled
  out rather than an empty body: the test runner counts a test that runs
  zero assertions as a failure ("Test has no assertions"). }
{$IFDEF UNIX}
procedure TBuildClean.TestCleanDoesNotFollowSymlinkedDirs;
var R: TLwptResult;
begin
  WipeOutputs;
  RecursiveDelete(FScratch + '/outside');
  WriteTextFile(FScratch + '/outside/Precious.ppu', '');
  ForceDirectories(FScratch + '/build');
  Expect<Boolean>(fpSymlink(
    PAnsiChar(FScratch + '/outside'),
    PAnsiChar(FScratch + '/build/escape')) = 0).ToBe(True);
  R := RunLwpt(['build', '--clean'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  { The build does not traverse shared build/ state at all. }
  Expect<Boolean>(FileExists(FScratch + '/outside/Precious.ppu'))
    .ToBe(True);
end;
{$ENDIF}

procedure TBuildClean.SetupTests;
begin
  Test('build --clean leaves shared artefacts untouched',
    TestCleanLeavesSharedArtefactsUntouched);
  Test('build --clean keeps non-artefact files under build/',
    TestCleanKeepsNonArtefactFiles);
  Test('build --clean with no build/ dir still succeeds',
    TestCleanWithoutBuildDirSucceeds);
  Test('build --no-cache bypasses a reusable result',
    TestNoCacheBypassesReusableBuildResult);
  {$IFDEF UNIX}
  Test('build --clean does not follow symlinked dirs out of build/',
    TestCleanDoesNotFollowSymlinkedDirs);
  {$ENDIF}
  Test('prerequisite output changes invalidate dependent results',
    TestPrerequisiteOutputChangeInvalidatesDependentResult);
  Test('an include directory named by build flags invalidates the result',
    TestFlagSearchDirectoryInvalidatesResult);
  Test('an include in the project root invalidates a cached build',
    TestProjectRootIncludeInvalidatesResult);
  Test('independent entries exclude each selected output before compilation',
    TestParallelSelectedOutputs);
  Test('bare and dot-relative sources protect nested includes',
    TestNestedRootSource);
  Test('implicit and named fpc profiles share build and test output exclusions',
    TestImplicitProfileOutput);
  Test('a Windows sibling excludes only its target executable',
    TestUnselectedCrossTarget);
  Test('a new project-root input prevents publication without the cache',
    TestLateRootInputBlocksPublication);
  Test('a search entry no fixed directory holds builds without reuse',
    TestUnboundedSearchEntryBuildsWithoutReuse);
  Test('a declared compiler-profile input invalidates the result',
    TestDeclaredCompilerInputInvalidatesResult);
  Test('another build of the compiler invalidates the result',
    TestCompilerBuildChangeInvalidatesResult);
  {$IFDEF UNIX}
  Test('a compiler command given as a path invalidates the result',
    TestCompilerCommandFileInvalidatesResult);
  Test('probe a generated compiler only after its dependencies and setup',
    TestGeneratedCompilerOrder);
  {$ENDIF}
end;

begin
  TestRunnerProgram.AddSuite(TBuildClean.Create(
    'build: non-destructive --clean'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

{ Hooks.Test — pins lifecycle-hook execution semantics (ADR-0011).

  The fixtures also verify concurrent same-named generators, per-session
  cache ownership, task exit status and the Windows executable override.
  Lifecycle checks:
    1. [prebuild] hook (bare-string shorthand) runs before `lwpt build`.
    2. A bare `.pas` command receives no implicit InstantFPC treatment.
    3. [prebuild] hook with inputs/output (the staleness gate) skips
       on the second invocation when the output is fresher than every
       input.
    3a. A staleness-gated [prebuild] hook whose output was replaced
       after its last run (a checkout of the other side of a merge
       conflict) regenerates, though the output is newer than every
       input.
    4. The whole-build [postbuild] hook sees staged outputs before
       publication.
    5. A per-entry [postbuild] hook sees the private candidate before
       the public output exists.
    5a. A staleness-gated per-entry [postbuild] hook whose output is
       retargeted to the private candidate runs and keeps no run record.
    6. Related paths containing the output name are not retargeted.
    7. A failing per-entry [postbuild] hook leaves no public output.
    8. A failing whole-build [postbuild] hook leaves no public output.
    9. [pretest] hook runs before `lwpt test`.
    10. [posttest] hook runs even when no tests are discovered.
    10a. Build and test hooks receive the mode, per-entry and test hooks
       also the target; a gated hook runs again when the mode changes;
       prebuild hooks read the current version include. A target written
       with placeholders reaches them expanded.
    10b. A postbuild hook with link-files reads the linker map and the
       object files it names, on a compile and on a cache hit from another
       checkout; an entry that does not ask gets none.
    11. Supply-chain guard: a dep manifest's [preinstall] hook is
       silently dropped during `lwpt install`. The hook would write a
       sentinel file in the consuming project; the test asserts that
       file does NOT exist after install. This is the most important
       assertion in the suite — without it, a malicious transitive
       dep could declare any hook + run arbitrary code on install.

  Each test uses sentinel files in a scratch dir as the observable
  side-effect. Hook scripts are tiny InstantFPC programs that touch
  the sentinel and return the fixture's requested status. }

program Hooks.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  Classes,
  Process,
  SysUtils,

  LWPT.BuildSession,
  {$IFDEF MSWINDOWS}
  LWPT.Command.Common,
  {$ENDIF}
  LWPT.Core,
  LWPT.WorkerBudget,
  Platform,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.PayloadHandoff,
  Tests.ProcessSupport,
  Tests.Scratch;

type
  THooksE2E = class(TTestSuite)
  private
    FOrigDir, FScratch: string;
    procedure WriteSentinelScript(const APath, ASentinelName: string);
    procedure SetupScratchProject(const AManifestBody: string);
    function  SentinelExists(const AName: string): Boolean;
    procedure WriteContextScript;
    function  RecordedContext(const AName: string): string;
  protected
    procedure BeforeAll; override;
    procedure AfterAll;  override;
  public
    procedure SetupTests; override;
    procedure TestPrebuildCommandRuns;
    procedure TestInstantFPCOverride;
    procedure TestScriptReceivesOnlyItsArguments;
    procedure TestOverlappingGenerators;
    procedure TestCacheArgumentOwnership;
    procedure TestBareStringDoesNotSelectInstantFPC;
    procedure TestPrebuildStalenessGateSkipsSecondRun;
    procedure TestPrebuildRegeneratesReplacedOutput;
    procedure TestPostbuildRunsAfterBuild;
    procedure TestEntryPostbuildUsesPrivateCandidate;
    procedure TestGatedEntryPostbuildKeepsNoRecord;
    procedure TestEntryPostbuildKeepsRelatedPath;
    procedure TestFailingEntryPostbuildDoesNotPublish;
    procedure TestFailingWholePostbuildDoesNotPublish;
    procedure TestPretestRunsBeforeTest;
    procedure TestPosttestRunsWhenNoTestsDiscovered;
    procedure TestBuildHooksReceiveModeAndTarget;
    procedure TestHostTargetInACrossBuild;
    procedure TestTestHooksReceiveModeAndTarget;
    procedure TestEntryPostbuildReadsLinkFiles;
    procedure TestDepManifestHookSilentlyDropped;
  end;

procedure THooksE2E.WriteSentinelScript(const APath, ASentinelName: string);
begin
  WriteTextFile(APath,
    'program TouchSentinel;'#10 +
    '{$mode delphi}{$H+}'#10 +
    'uses SysUtils, Classes;'#10 +
    'var SL: TStringList;'#10 +
    'begin'#10 +
    '  SL := TStringList.Create;'#10 +
    '  try'#10 +
    '    SL.Add(''ran'');'#10 +
    '    SL.SaveToFile(''' + ASentinelName + ''');'#10 +
    '  finally'#10 +
    '    SL.Free;'#10 +
    '  end;'#10 +
    'end.'#10);
end;

function THooksE2E.SentinelExists(const AName: string): Boolean;
begin
  Result := FileExists(FScratch + '/' + AName);
end;

procedure THooksE2E.SetupScratchProject(const AManifestBody: string);
begin
  RecursiveDelete(FScratch);
  ForceDirectories(FScratch + '/source');
  ForceDirectories(FScratch + '/scripts');

  WriteTextFile(FScratch + '/lwpt.toml',
    '[package]'#10 +
    'name = "hooks-e2e"'#10 +
    'version = "0.0.0"'#10 +
    'units = ["source"]'#10 +
    ''#10 +
    '[build]'#10 +
    'tinybin = { source = "source/tinybin.pas", output = "build/tinybin" }'#10 +
    ''#10 +
    AManifestBody);

  WriteTextFile(FScratch + '/source/tinybin.pas',
    'program tinybin;'#10 +
    '{$mode delphi}{$H+}'#10 +
    'begin'#10 +
    '  WriteLn(''tinybin'');'#10 +
    'end.'#10);
end;

procedure THooksE2E.BeforeAll;
begin
  FOrigDir := GetCurrentDir;
  FScratch := CreateScratchRoot('hooks-e2e');
  SetLwptBinaryPath(ExpandFileName('build/lwpt'));
end;

procedure THooksE2E.AfterAll;
begin
  SetCurrentDir(FOrigDir);
end;

procedure THooksE2E.TestPrebuildCommandRuns;
var R: TLwptResult;
begin
  SetupScratchProject(
    '[prebuild]'#10 +
    'touch = { command = "instantfpc", args = ["scripts/touch-pre.pas"] }'#10);
  WriteSentinelScript(FScratch + '/scripts/touch-pre.pas',
    'sentinel-prebuild.txt');

  R := RunLwpt(['build'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(SentinelExists('sentinel-prebuild.txt')).ToBe(True);
end;

procedure THooksE2E.TestCacheArgumentOwnership;
var
  R: TLwptResult;
  {$IFDEF UNIX}
  Compiler, Variant: string;
  {$ENDIF}
begin
  SetupScratchProject('[first]'#10
    + 'command = "instantfpc"'#10
    + 'args = ["--set-cache=shared", "scripts/argument.pas"]'#10
    + '[second]'#10
    + 'command = "instantfpc"'#10
    + 'args = ["scripts/argument.pas", "--set-cache=script"]'#10);
  WriteTextFile(FScratch + '/scripts/argument.pas',
    'program argument; begin WriteLn(ParamStr(1)); end.'#10);
  R := RunLwpt(['run', 'first'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('remove --set-cache', R.Stderr + R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(DirectoryExists(FScratch + '/shared')).ToBe(False);
  R := RunLwpt(['run', 'second'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('--set-cache=script', R.Stdout) > 0).ToBe(True);
  {$IFDEF MSWINDOWS}
  SetupScratchProject('[quoted]'#10
    + 'command = "instantfpc"'#10
    + 'args = ["\"--set-cache=shared\"", "scripts/argument.pas"]'#10);
  R := RunLwpt(['run', 'quoted'], FScratch);
  Expect<Boolean>(Pos('literal quotes', R.Stderr) > 0).ToBe(True);
  SetupScratchProject('[tab]'#10
    + 'command = "instantfpc"'#10
    + 'args = ["\t--set-cache=shared", "scripts/argument.pas"]'#10);
  R := RunLwpt(['run', 'tab'], FScratch);
  Expect<Boolean>(Pos('control characters', R.Stderr) > 0).ToBe(True);
  Expect<Boolean>(DirectoryExists(FScratch + '/shared')).ToBe(False);
  {$ENDIF}
  {$IFDEF UNIX}
  Compiler := ExeSearch('instantfpc', GetEnvironmentVariable('PATH'));
  Expect<Boolean>(Compiler <> '').ToBe(True);
  { The local executable wins even when the PATH search has no match.
    Give both spellings the same identity on case-sensitive hosts too. }
  SetupScratchProject('[local]'#10'command = "InstantFPC"'#10
    + 'args = ["--set-cache=shared", "scripts/argument.pas"]'#10);
  Expect<Integer>(FpSymlink(PChar(Compiler),
    PChar(FScratch + '/InstantFPC'))).ToBe(0);
  if not FileExists(FScratch + '/instantfpc') then
    Expect<Integer>(FpSymlink(PChar(Compiler),
      PChar(FScratch + '/instantfpc'))).ToBe(0);
  R := RunLwpt(['run', 'local'], FScratch, ['PATH=' + FScratch + '/scripts']);
  Expect<Boolean>(Pos('remove --set-cache', R.Stderr) > 0).ToBe(True);
  Variant := ExtractFilePath(Compiler) + 'InstantFPC';
  if (Compiler <> '') and PathsReferToSameObject(Compiler, Variant) then
  begin
    SetupScratchProject('[bare]'#10'command = "InstantFPC"'#10
      + 'args = ["--set-cache=shared", "scripts/argument.pas"]'#10
      + '[explicit]'#10'command = "' + Variant + '"'#10
      + 'args = ["--set-cache=shared", "scripts/argument.pas"]'#10);
    R := RunLwpt(['run', 'bare'], FScratch);
    Expect<Boolean>(Pos('remove --set-cache', R.Stderr) > 0).ToBe(True);
    R := RunLwpt(['run', 'explicit'], FScratch);
    Expect<Boolean>(Pos('remove --set-cache', R.Stderr) > 0).ToBe(True);
  end;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  SetupScratchProject('[option]'#10'command = "instantfpc"'#10
    + 'args = ["-dA", "--compiler=my fpc", "scripts/argument.pas"]'#10
    + '[script]'#10'command = "instantfpc"'#10
    + 'args = ["-dA", "scripts/my argument.pas"]'#10);
  R := RunLwpt(['run', 'option'], FScratch);
  Expect<Boolean>(Pos('remove the space from "--compiler=my fpc"',
    R.Stderr) > 0).ToBe(True);
  R := RunLwpt(['run', 'script'], FScratch);
  Expect<Boolean>(Pos('remove the space from "scripts/my argument.pas"',
    R.Stderr) > 0).ToBe(True);
  {$ENDIF}
  SetupScratchProject('[deep]'#10'command = "instantfpc"'#10
    + 'args = ["' + StringOfChar('x', COMPILER_PATH_LIMIT - 8) + '.pas"]'#10);
  R := RunLwpt(['run', 'deep'], FScratch);
  Expect<Boolean>(Pos('InstantFPC staging', R.Stderr) > 0).ToBe(True);
  Expect<Boolean>(Pos('command unavailable', R.Stderr) = 0).ToBe(True);
end;

procedure THooksE2E.TestOverlappingGenerators;
const
  BarrierTimeoutMs = 30000;
  ReleaseTimeoutMs = 3 * BarrierTimeoutMs;
  PollMs = 10;
var
  First: TProcess;
  Started: QWord;
  R: TLwptResult;
  FirstCache, SecondCache, TextOut, TextErr: string;
  Relocated, FirstNamespace, SecondNamespace: string;
  Environment: TStringArray;

  procedure WriteGenerator(const AName: string; const AWait: Boolean);
  var Root, Barrier: string;
  begin
    Root := FScratch + '/' + AName;
    WriteTextFile(Root + '/' + MANIFEST_FILE,
      '[package]'#10'name = "generator"'#10'version = "1.0.0"'#10
      + 'units = ["src"]'#10'[build]'#10
      + 'app = { source = "src/app.pas", output = "build/app" }'#10
      + '[prebuild]'#10
      + 'stamp = { command = "instantfpc", args = ["tools/stamp.pas"] }'#10);
    WriteTextFile(Root + '/src/app.pas',
      'program app; begin WriteLn({$I generated.inc}); end.'#10);
    Barrier := '';
    if AWait then
      Barrier := '  Started := GetTickCount64;'#10
        + '  while not FileExists(''../release'') do begin'#10
        + '    if GetTickCount64 - Started > ' + IntToStr(ReleaseTimeoutMs)
        + ' then Halt(9);'#10
        + '    Sleep(' + IntToStr(PollMs) + ');'#10'  end;'#10;
    WriteTextFile(Root + '/tools/stamp.pas',
      'program stamp;'#10'uses SysUtils;'#10
      + 'var F: Text; Started: QWord;'#10
      + 'begin'#10
      + '  Assign(F, ''cache-path''); Rewrite(F);'#10
      + '  WriteLn(F, GetEnvironmentVariable(''INSTANTFPCCACHE'')); Close(F);'#10
      + '  if not DirectoryExists(GetEnvironmentVariable(''INSTANTFPCCACHE''))'
      + ' then Halt(8);'#10
      + EmitPayloadCompletion('F', '''cache-path''')
      + Barrier
      + '  Assign(F, ''src/generated.inc''); Rewrite(F);'#10
      + '  WriteLn(F, Chr(39), ''' + AName + ''', Chr(39)); Close(F);'#10
      + 'end.'#10);
  end;

  procedure CheckOutput(const AName: string);
  var Output: string;
  begin
    Expect<Integer>(RunChildCommand(FScratch + '/' + AName,
      ExpectedExe(FScratch + '/' + AName + '/build/app'), [], Output)).ToBe(0);
    Expect<string>(Trim(Output)).ToBe(AName);
  end;

begin
  RecursiveDelete(FScratch);
  ForceDirectories(FScratch + '/shared');
  WriteGenerator('one', True);
  WriteGenerator('two', False);
  SetLength(Environment, 5);
  Environment[0] := 'INSTANTFPCCACHE=' + FScratch + '/shared';
  Relocated := ExpandFileName(FScratch + '/relocated');
  FirstNamespace := BuildSessionsProjectRoot(FScratch + '/one', Relocated);
  SecondNamespace := BuildSessionsProjectRoot(FScratch + '/two', Relocated);
  Expect<Boolean>(FirstNamespace <> SecondNamespace).ToBe(True);
  Environment[1] := BUILD_SESSION_DIR_ENV + '=' + Relocated;
  Environment[2] := WORKER_BUDGET_ENV + '=2';
  Environment[3] := WORKER_STATE_DIR_ENV + '=' + FScratch + '/workers';
  Environment[4] := WORKER_LEASE_TOKEN_ENV + '=';
  First := TProcess.Create(nil);
  try
    First.Executable := ExpectedExe(LwptBinaryPath);
    First.CurrentDirectory := FScratch + '/one';
    First.Options := [poUsePipes, poStderrToOutPut];
    First.Parameters.Add('build');
    First.Parameters.Add('--silent');
    ConfigureProcessEnvironment(First, Environment);
    ExecuteOwnedChild(First);
    Started := GetTickCount64;
    while not PayloadIsReadable(FScratch + '/one/cache-path') do
    begin
      if not First.Running or (GetTickCount64 - Started > BarrierTimeoutMs) then
        Fail('first generator did not reach the overlap barrier');
      Sleep(PollMs);
    end;
    FirstCache := Trim(ReadPayloadText(FScratch + '/one/cache-path'));
    Expect<Boolean>(DirectoryExists(FirstCache)).ToBe(True);
    Expect<Boolean>(PathContains(FirstNamespace, FirstCache)).ToBe(True);
    R := RunLwpt(['build'], FScratch + '/two', Environment);
    DumpRunFailure('overlapping second build', R, 0);
    Expect<Integer>(R.ExitCode).ToBe(0);
    SecondCache := Trim(ReadPayloadText(FScratch + '/two/cache-path'));
    Expect<Boolean>(PathContains(SecondNamespace, SecondCache)).ToBe(True);
    Expect<Boolean>(ExtractFileDir(FirstCache) <>
      ExtractFileDir(SecondCache)).ToBe(True);
    Expect<Boolean>(DirectoryExists(SecondCache)).ToBe(False);
    Expect<Boolean>(DirectoryExists(FirstCache)).ToBe(True);
    WriteTextFile(FScratch + '/release', 'go');
    if FinishChild(First, TextOut, TextErr, CHILD_COMPLETION_TIMEOUT_MILLISECONDS,
      'first generator') <> 0 then Fail(TextOut + TextErr);
  finally
    ReapChild(First, 0);
    First.Free;
  end;
  Expect<Boolean>(DirectoryExists(FirstCache)).ToBe(False);
  CheckOutput('one');
  CheckOutput('two');
end;

procedure THooksE2E.TestInstantFPCOverride;
var
  R: TLwptResult;
begin
  SetupScratchProject('[prebuild]'#10
    + 'stamp = { command = "instantfpc", args = ["scripts/stamp.pas"] }'#10);
  WriteSentinelScript(FScratch + '/scripts/stamp.pas', 'via-path');
  R := RunLwpt(['build'], FScratch,
    [PROJECT_NAME + '_INSTANTFPC=' + ExpandFileName(ParamStr(0))]);
  Expect<Integer>(R.ExitCode).ToBe(0);
  {$IFDEF MSWINDOWS}
  Expect<Boolean>(SentinelExists('via-override')).ToBe(True);
  Expect<Boolean>(SentinelExists('via-path')).ToBe(False);
  {$ELSE}
  Expect<Boolean>(SentinelExists('via-path')).ToBe(True);
  {$ENDIF}
end;

procedure THooksE2E.TestScriptReceivesOnlyItsArguments;
const
  { Fails to compile when an option does not reach the compiler, or an
    argument of the script does. }
  SCRIPT = 'program Arguments;'#10
    + '{$IF NOT (DEFINED(FIRST) AND DEFINED(SECOND) AND DEFINED(USERS))}'#10
    + '{$ERROR an option is missing}'#10
    + '{$ENDIF}'#10
    + '{$IFDEF THIRD}{$ERROR an argument reached the compiler}{$ENDIF}'#10
    + 'var F: Text; i: Integer;'#10
    + 'begin'#10
    + '  Assign(F, ''arguments.txt''); Append(F);'#10
    + '  Write(F, ParamCount);'#10
    + '  for i := 1 to ParamCount do Write(F, ''|'', ParamStr(i));'#10
    + '  WriteLn(F); Close(F);'#10
    + 'end.'#10;
  OPTIONS = '{ command = "instantfpc", args = ["-dFIRST", "-Futwo words", '
    + '"-dSECOND", ';
  NAME = '"scripts/arguments.pas"';
var
  R: TLwptResult;
begin
  SetupScratchProject('[prebuild]'#10
    + 'none = ' + OPTIONS + NAME + '] }'#10
    + 'some = ' + OPTIONS + NAME + ', "-dTHIRD", "--check", "two words"] }'#10
    + 'unrun = ' + OPTIONS + '"--skip-run", ' + NAME + ', "-dTHIRD"] }'#10);
  WriteTextFile(FScratch + '/scripts/arguments.pas', SCRIPT);
  WriteTextFile(FScratch + '/arguments.txt', '');
  { The user's own options are kept. }
  R := RunLwpt(['build'], FScratch, ['INSTANTFPCOPTIONS=-dUSERS']);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<string>(StringReplace(ReadBinaryFile(FScratch + '/arguments.txt'),
    #13, '', [rfReplaceAll])).ToBe('0'#10'3|-dTHIRD|--check|two words'#10);
end;

procedure THooksE2E.TestBareStringDoesNotSelectInstantFPC;
var
  R: TLwptResult;
begin
  SetupScratchProject(
    '[prebuild]'#10 + 'direct = "scripts/not-executable.pas"'#10);
  WriteSentinelScript(FScratch + '/scripts/not-executable.pas',
    'must-not-exist.txt');
  R := RunLwpt(['build'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(SentinelExists('must-not-exist.txt')).ToBe(False);
end;

procedure THooksE2E.TestPrebuildStalenessGateSkipsSecondRun;
var
  R1, R2: TLwptResult;
  SentinelPath: string;
  FirstMtime, SecondMtime: Integer;
begin
  SetupScratchProject(
    '[prebuild]'#10 +
    'gen = { command = "instantfpc", args = ["scripts/gen.pas"], inputs = ["scripts/gen.pas"], output = "sentinel-gen.txt" }'#10);
  WriteSentinelScript(FScratch + '/scripts/gen.pas', 'sentinel-gen.txt');

  R1 := RunLwpt(['build'], FScratch);
  Expect<Integer>(R1.ExitCode).ToBe(0);
  SentinelPath := FScratch + '/sentinel-gen.txt';
  Expect<Boolean>(FileExists(SentinelPath)).ToBe(True);

  FirstMtime := FileAge(SentinelPath);
  { Sleep 1 sec so a subsequent regen would be detectable via mtime. }
  Sleep(1100);

  R2 := RunLwpt(['build'], FScratch);
  Expect<Integer>(R2.ExitCode).ToBe(0);
  SecondMtime := FileAge(SentinelPath);

  { Staleness gate: input (gen.pas) is older than output (sentinel),
    so the hook must skip. Output mtime unchanged. }
  Expect<Integer>(SecondMtime).ToBe(FirstMtime);
end;

procedure THooksE2E.TestPrebuildRegeneratesReplacedOutput;
var
  R: TLwptResult;
  GeneratedPath, InputPath: string;
begin
  SetupScratchProject(
    '[prebuild]'#10 +
    'embed = { command = "instantfpc", args = ["scripts/embed.pas"], '
    + 'inputs = ["stdlib/*.txt"], output = "generated.txt" }'#10);
  WriteTextFile(FScratch + '/scripts/embed.pas',
      'program Embed;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses Classes, SysUtils;'#10
    + 'var Lines: TStringList;'#10
    + 'begin'#10
    + '  Lines := TStringList.Create;'#10
    + '  try'#10
    + '    Lines.LoadFromFile(''stdlib/module.txt'');'#10
    + '    Lines.SaveToFile(''generated.txt'');'#10
    + '  finally'#10
    + '    Lines.Free;'#10
    + '  end;'#10
    + 'end.'#10);
  InputPath := FScratch + '/stdlib/module.txt';
  GeneratedPath := FScratch + '/generated.txt';
  WriteTextFile(InputPath, 'main'#10);
  SetFileModificationTime(InputPath, 1700000000, 0);

  R := RunLwpt(['build'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<string>(Trim(ReadBinaryFile(GeneratedPath))).ToBe('main');

  { Merge: the merged input is written first, then the conflict in the
    generated file is resolved by taking main's side, which leaves the
    output newer than every input but generated from the old input. }
  WriteTextFile(InputPath, 'merged'#10);
  SetFileModificationTime(InputPath, 1700000100, 0);
  WriteTextFile(GeneratedPath, 'main'#10);
  SetFileModificationTime(GeneratedPath, 1700000200, 0);

  R := RunLwpt(['build'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<string>(Trim(ReadBinaryFile(GeneratedPath))).ToBe('merged');
end;

procedure THooksE2E.TestPostbuildRunsAfterBuild;
var R: TLwptResult;
begin
  SetupScratchProject(
    '[postbuild]'#10 +
    'touch = { command = "instantfpc", '
    + 'args = ["scripts/touch-post.pas", "build/tinybin"] }'#10);
  WriteTextFile(FScratch + '/scripts/touch-post.pas',
      'program TouchPostbuild;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses Classes, SysUtils;'#10
    + 'var Lines: TStringList;'#10
    + 'begin'#10
    + '  if (ParamStr(1) = '''') or not FileExists(ParamStr(1)) '
    + 'then Halt(1);'#10
    + '  if FileExists(''build/tinybin'')'
    + ' or FileExists(''build/tinybin.exe'') then Halt(2);'#10
    + '  Lines := TStringList.Create;'#10
    + '  try Lines.Add(''ok''); '
    + 'Lines.SaveToFile(''scripts/sentinel-postbuild.txt'');'#10
    + '  finally Lines.Free; end;'#10
    + 'end.'#10);

  R := RunLwpt(['build'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(SentinelExists('scripts/sentinel-postbuild.txt')).ToBe(True);
end;

procedure THooksE2E.TestEntryPostbuildUsesPrivateCandidate;
var R: TLwptResult;
begin
  SetupScratchProject('');
  WriteTextFile(FScratch + '/lwpt.toml',
      '[package]'#10
    + 'name = "hooks-e2e"'#10
    + 'version = "0.0.0"'#10
    + 'units = ["source"]'#10
    + #10
    + '[build]'#10
    + 'tinybin = { source = "source/tinybin.pas", '
    + 'output = "build/tinybin", '
    + 'postbuild = { probe = { command = "instantfpc", '
    + 'args = ["scripts/probe-output.pas", "{item.output}"] } } }'#10);
  WriteTextFile(FScratch + '/scripts/probe-output.pas',
      'program ProbeOutput;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses SysUtils;'#10
    + 'begin'#10
    + '  if ParamStr(1) <> GetEnvironmentVariable('
    + '''LWPT_BUILD_OUTPUT'') then Halt(3);'#10
    + '  if not FileExists(GetEnvironmentVariable('
    + '''LWPT_BUILD_OUTPUT'')) then Halt(1);'#10
    + '  if FileExists(GetEnvironmentVariable('
    + '''LWPT_BUILD_PUBLIC_OUTPUT'')) then Halt(2);'#10
    + 'end.'#10);

  R := RunLwpt(['build'], FScratch);

  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(FileExists(ExpectedExe(FScratch + '/build/tinybin')))
    .ToBe(True);
end;

{ The gated output is the entry's output placeholder, retargeted to the
  session's private
  candidate, whose path changes with every build: a record kept for it
  would leave one record per session behind. }
procedure THooksE2E.TestGatedEntryPostbuildKeepsNoRecord;
var
  Entries: TStringList;
  R: TLwptResult;
  Search: TSearchRec;
begin
  SetupScratchProject('');
  WriteTextFile(FScratch + '/lwpt.toml',
      '[package]'#10
    + 'name = "hooks-e2e"'#10
    + 'version = "0.0.0"'#10
    + 'units = ["source"]'#10
    + #10
    + '[build]'#10
    + 'tinybin = { source = "source/tinybin.pas", '
    + 'output = "build/tinybin", '
    + 'postbuild = { mark = { command = "instantfpc", '
    + 'args = ["scripts/mark-candidate.pas", "{item.output}"], '
    + 'inputs = ["source/*.pas"], output = "{item.output}" } } }'#10);
  WriteTextFile(FScratch + '/scripts/mark-candidate.pas',
      'program MarkCandidate;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses Classes, SysUtils;'#10
    + 'var Lines: TStringList;'#10
    + 'begin'#10
    + '  if ParamStr(1) <> GetEnvironmentVariable('
    + '''LWPT_BUILD_OUTPUT'') then Halt(3);'#10
    + '  Lines := TStringList.Create;'#10
    + '  try'#10
    + '    Lines.Add(ParamStr(1));'#10
    + '    Lines.SaveToFile(''scripts/postbuild-ran.txt'');'#10
    + '  finally'#10
    + '    Lines.Free;'#10
    + '  end;'#10
    + 'end.'#10);

  R := RunLwpt(['build'], FScratch);

  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(SentinelExists('scripts/postbuild-ran.txt')).ToBe(True);
  Entries := TStringList.Create;
  try
    if FindFirst(FScratch + '/.lwpt/sessions/hook-runs/*', faAnyFile,
      Search) = 0 then
    try
      repeat
        if (Search.Name <> '.') and (Search.Name <> '..') then
          Entries.Add(Search.Name);
      until FindNext(Search) <> 0;
    finally
      FindClose(Search);
    end;
    Expect<Integer>(Entries.Count).ToBe(0);
  finally
    Entries.Free;
  end;
end;

procedure THooksE2E.TestEntryPostbuildKeepsRelatedPath;
var R: TLwptResult;
begin
  SetupScratchProject('');
  WriteTextFile(FScratch + '/lwpt.toml',
      '[package]'#10
    + 'name = "hooks-e2e"'#10
    + 'version = "0.0.0"'#10
    + 'units = ["source"]'#10
    + #10
    + '[build]'#10
    + 'tinybin = { source = "source/tinybin.pas", '
    + 'output = "build/tinybin", '
    + 'postbuild = { probe = { command = "instantfpc", '
    + 'args = ["scripts/probe-related.pas", "build/tinybin.json"] } } }'#10);
  WriteTextFile(FScratch + '/scripts/probe-related.pas',
      'program ProbeRelated;'#10
    + '{$mode delphi}{$H+}'#10
    + 'begin'#10
    + '  if ParamStr(1) <> ''build/tinybin.json'' then Halt(1);'#10
    + 'end.'#10);

  R := RunLwpt(['build'], FScratch);

  Expect<Integer>(R.ExitCode).ToBe(0);
end;

procedure THooksE2E.TestFailingEntryPostbuildDoesNotPublish;
var R: TLwptResult;
begin
  SetupScratchProject('');
  WriteTextFile(FScratch + '/lwpt.toml',
      '[package]'#10
    + 'name = "hooks-e2e"'#10
    + 'version = "0.0.0"'#10
    + 'units = ["source"]'#10
    + #10
    + '[build]'#10
    + 'tinybin = { source = "source/tinybin.pas", '
    + 'output = "build/tinybin", '
    + 'postbuild = { fail = { command = "instantfpc", args = ["scripts/fail-postbuild.pas"] } } }'#10);
  WriteTextFile(FScratch + '/scripts/fail-postbuild.pas',
      'program FailPostbuild;'#10
    + '{$mode delphi}{$H+}'#10
    + 'begin Halt(7); end.'#10);

  R := RunLwpt(['build'], FScratch);

  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(FileExists(ExpectedExe(FScratch + '/build/tinybin')))
    .ToBe(False);
end;

procedure THooksE2E.TestFailingWholePostbuildDoesNotPublish;
var R: TLwptResult;
begin
  SetupScratchProject(
    '[postbuild]'#10 +
    'fail = { command = "instantfpc", args = ["scripts/fail-postbuild.pas"] }'#10);
  WriteTextFile(FScratch + '/scripts/fail-postbuild.pas',
      'program FailPostbuild;'#10
    + '{$mode delphi}{$H+}'#10
    + 'begin Halt(7); end.'#10);

  R := RunLwpt(['build'], FScratch);

  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(FileExists(ExpectedExe(FScratch + '/build/tinybin')))
    .ToBe(False);
end;

procedure THooksE2E.TestPretestRunsBeforeTest;
var R: TLwptResult;
begin
  SetupScratchProject(
    '[pretest]'#10 +
    'touch = { command = "instantfpc", args = ["scripts/touch-pretest.pas"] }'#10);
  WriteSentinelScript(FScratch + '/scripts/touch-pretest.pas',
    'sentinel-pretest.txt');

  R := RunLwpt(['test'], FScratch);
  { Exit code may be anything (no *.Test.pas files present means 0 or
    an informational non-zero — the hook firing is what we're testing). }
  Expect<Boolean>(SentinelExists('sentinel-pretest.txt')).ToBe(True);
end;

procedure THooksE2E.TestPosttestRunsWhenNoTestsDiscovered;
var R: TLwptResult;
begin
  SetupScratchProject(
    '[posttest]'#10 +
    'touch = { command = "instantfpc", args = ["scripts/touch-posttest.pas"] }'#10);
  WriteSentinelScript(FScratch + '/scripts/touch-posttest.pas',
    'sentinel-posttest.txt');

  R := RunLwpt(['test'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(SentinelExists('sentinel-posttest.txt')).ToBe(True);
end;

{ A hook that writes what it was told to the file its argument names, and
  then removes the version include when asked. The file goes below scripts/,
  which no compile reads. }
procedure THooksE2E.WriteContextScript;
begin
  WriteTextFile(FScratch + '/scripts/context.pas',
      'program RecordContext;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses Classes, SysUtils;'#10
    + 'var Lines, Version: TStringList;'#10
    + 'begin'#10
    + '  Lines := TStringList.Create;'#10
    + '  Lines.Add(GetEnvironmentVariable(''LWPT_BUILD_MODE'') + '' '''#10
    + '    + GetEnvironmentVariable(''LWPT_BUILD_TARGET_OS'') + ''/'''#10
    + '    + GetEnvironmentVariable(''LWPT_BUILD_TARGET_ARCHITECTURE'')'#10
    + '    + GetEnvironmentVariable(''LWPT_BUILD_TARGET_ABI'')'#10
    + '    + GetEnvironmentVariable(''LWPT_BUILD_TARGET_ENVIRONMENT''));'#10
    + '  if FileExists(''source/Version.inc'') then'#10
    + '  begin'#10
    + '    Version := TStringList.Create;'#10
    + '    Version.LoadFromFile(''source/Version.inc'');'#10
    + '    if Pos(''1.2.3'', Version.Text) > 0 then Lines.Add(''1.2.3'');'#10
    + '  end;'#10
    + '  Lines.SaveToFile(ParamStr(1));'#10
    + '  if ParamStr(2) = ''clear'' then DeleteFile(''source/Version.inc'');'#10
    + 'end.'#10);
end;

function THooksE2E.RecordedContext(const AName: string): string;
begin
  Result := StringReplace(Trim(ReadBinaryFile(FScratch + '/' + AName)),
    #13, '', [rfReplaceAll]);
end;

const
  { The runner compiled this program for the compiler's default target. }
  CONTEXT_TARGET = {$I %FPCTARGETOS%} + '/' + {$I %FPCTARGETCPU%};

procedure THooksE2E.TestBuildHooksReceiveModeAndTarget;
const
  HOOK_COMMAND = '{ command = "instantfpc", args = ["scripts/context.pas", ';
var R: TLwptResult;
begin
  SetupScratchProject('');
  WriteTextFile(FScratch + '/lwpt.toml',
      '[package]'#10
    + 'name = "hooks-e2e"'#10
    + 'version = "1.2.3"'#10
    + 'units = ["source"]'#10
    + #10
    + '[version]'#10
    + 'output = "source/Version.inc"'#10
    + #10
    + '[prebuild]'#10
    + 'context = ' + HOOK_COMMAND + '"scripts/prebuild.txt", "clear"], '
    + 'inputs = ["scripts/context.pas"], output = "scripts/prebuild.txt" }'#10
    + #10
    + '[postbuild]'#10
    + 'context = ' + HOOK_COMMAND + '"scripts/postbuild.txt"] }'#10
    + #10
    + '[build]'#10
    + 'tinybin = { source = "source/tinybin.pas", '
    + 'output = "build/tinybin", '
    + 'prebuild = { context = ' + HOOK_COMMAND
    + '"scripts/entry-prebuild.txt"] } }, '
    + 'postbuild = { context = ' + HOOK_COMMAND
    + '"scripts/entry-postbuild.txt"] } } }'#10);
  WriteContextScript;

  { The compile needs the include that the prebuild hook removes. }
  WriteTextFile(FScratch + '/source/tinybin.pas',
      'program tinybin;'#10
    + '{$I Version.inc}'#10
    + 'begin'#10
    + '  WriteLn(''tinybin'');'#10
    + 'end.'#10);

  R := RunLwpt(['build'], FScratch, ['LWPT_BUILD_MODE=inherited',
    'LWPT_BUILD_TARGET_OS=inherited',
    'LWPT_BUILD_TARGET_ARCHITECTURE=inherited',
    'LWPT_BUILD_TARGET_ABI=inherited',
    'LWPT_BUILD_TARGET_ENVIRONMENT=inherited']);
  DumpRunFailure('hook context, dev', R, 0);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<string>(RecordedContext('scripts/prebuild.txt')).ToBe('dev /'#10'1.2.3');
  Expect<string>(LowerCase(RecordedContext('scripts/entry-prebuild.txt')))
    .ToBe(LowerCase('dev ' + CONTEXT_TARGET + #10'1.2.3'));
  Expect<string>(LowerCase(RecordedContext('scripts/entry-postbuild.txt')))
    .ToBe(LowerCase('dev ' + CONTEXT_TARGET + #10'1.2.3'));
  Expect<string>(RecordedContext('scripts/postbuild.txt')).ToBe('dev /'#10'1.2.3');

  { Only the mode differs, so only it can make the gated hook run. }
  R := RunLwpt(['build', '--mode', 'release'], FScratch);
  DumpRunFailure('hook context, release', R, 0);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<string>(RecordedContext('scripts/prebuild.txt'))
    .ToBe('release /'#10'1.2.3');
  R := RunLwpt(['build', '--mode', 'release'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('context (skipped', R.Stdout) > 0).ToBe(True);
end;

{ The environment asks for a target that no compiler here has. Only the
  entry that names the host can build, and its program runs. }
procedure THooksE2E.TestHostTargetInACrossBuild;
const
  CROSS: array[0..1] of string = ('FPC_TARGET_OS=msdos', 'FPC_TARGET_CPU=i8086');
var
  Output: string;
  R: TLwptResult;
begin
  SetupScratchProject('');
  WriteTextFile(FScratch + '/lwpt.toml',
      '[package]'#10
    + 'name = "cross"'#10
    + 'version = "0.0.0"'#10
    + 'units = ["source"]'#10
    + '[build]'#10
    + 'tinybin = { source = "source/tinybin.pas", output = "build/tinybin", '
    + 'target = { os = "{platform.os}", architecture = "{platform.arch}" }, '
    + 'postbuild = { context = { command = "instantfpc", '
    + 'args = ["scripts/context.pas", "scripts/context.txt"] } } }'#10
    + 'cross = { source = "source/tinybin.pas", output = "build/cross" }'#10);
  WriteContextScript;
  R := RunLwpt(['build', 'cross'], FScratch, CROSS);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  R := RunLwpt(['build', 'tinybin'], FScratch, CROSS);
  DumpRunFailure('host target', R, 0);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<string>(RecordedContext('scripts/context.txt'))
    .ToBe('dev ' + GetBuildOS + '/' + GetBuildArch);
  Expect<Integer>(RunChildCommand(FScratch,
    ExpectedExe(FScratch + '/build/tinybin'), [], Output)).ToBe(0);
end;

procedure THooksE2E.TestTestHooksReceiveModeAndTarget;
var R: TLwptResult;
begin
  SetupScratchProject(
    '[pretest]'#10
    + 'context = { command = "instantfpc", '
    + 'args = ["scripts/context.pas", "pretest.txt"] }'#10
    + #10
    + '[posttest]'#10
    + 'context = { command = "instantfpc", '
    + 'args = ["scripts/context.pas", "posttest.txt"] }'#10);
  WriteContextScript;

  R := RunLwpt(['test'], FScratch);
  DumpRunFailure('test hook context', R, 0);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<string>(LowerCase(RecordedContext('pretest.txt')))
    .ToBe(LowerCase('dev ' + CONTEXT_TARGET));
  Expect<string>(LowerCase(RecordedContext('posttest.txt')))
    .ToBe(LowerCase('dev ' + CONTEXT_TARGET));

  R := RunLwpt(['test', '--mode', 'release'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<string>(LowerCase(RecordedContext('pretest.txt')))
    .ToBe(LowerCase('release ' + CONTEXT_TARGET));
  Expect<string>(LowerCase(RecordedContext('posttest.txt')))
    .ToBe(LowerCase('release ' + CONTEXT_TARGET));
end;

{ The hook fails unless the map names the program's object file in the
  object directory it was given, and records its context otherwise. }
procedure THooksE2E.TestEntryPostbuildReadsLinkFiles;
var
  Original: string;
  R: TLwptResult;

  procedure SetupCheckout(const AName: string; const ALinkFiles: Boolean);
  var
    Option: string;
  begin
    FScratch := Original + '/' + AName;
    SetupScratchProject('');
    if ALinkFiles then Option := ', link-files = true' else Option := '';
    WriteTextFile(FScratch + '/lwpt.toml',
        '[package]'#10
      + 'name = "hooks-e2e"'#10
      + 'version = "0.0.0"'#10
      + 'units = ["source"]'#10
      + #10
      + '[build]'#10
      + 'tinybin = { source = "source/tinybin.pas", '
      + 'output = "build/tinybin", '
      + 'postbuild = { map = { command = "instantfpc", '
      + 'args = ["scripts/read-map.pas"]' + Option + ' } } }'#10);
    WriteTextFile(FScratch + '/scripts/read-map.pas',
        'program ReadMap;'#10
      + '{$mode delphi}{$H+}'#10
      + 'uses Classes, SysUtils;'#10
      + 'var Lines: TStringList; Directory, Map, ObjectFile: string;'#10
      + 'function Plain(const S: string): string;'#10
      + 'begin'#10
      + '  Result := LowerCase(StringReplace(S, ''\'', ''/'','#10
      + '    [rfReplaceAll]));'#10
      + 'end;'#10
      + 'begin'#10
      + '  Map := GetEnvironmentVariable(''LWPT_BUILD_LINK_MAP'');'#10
      + '  Directory := GetEnvironmentVariable(''LWPT_BUILD_OBJECT_DIR'');'#10
      + '  Lines := TStringList.Create;'#10
      + '  if Map <> '''' then'#10
      + '  begin'#10
      + '    ObjectFile := ExpandFileName(Directory + ''/tinybin.o'');'#10
      + '    if not FileExists(ObjectFile) then Halt(1);'#10
      + '    Lines.LoadFromFile(Map);'#10
      + '    if Pos(Plain(ObjectFile), Plain(Lines.Text)) = 0 then'#10
      + '      Halt(2);'#10
      + '    Lines.Text := ''map'';'#10
      + '  end'#10
      + '  else Lines.Text := ''none'' + Directory;'#10
      + '  Lines.SaveToFile(''scripts/map.txt'');'#10
      + 'end.'#10);
  end;

begin
  Original := FScratch;
  try
    SetupCheckout('first', True);
    R := RunLwpt(['build', '--verbose'], FScratch,
      ['LWPT_CACHE_DIR=' + Original + '/cache']);
    DumpRunFailure('link files, compile', R, 0);
    Expect<Integer>(R.ExitCode).ToBe(0);
    Expect<Boolean>(Pos('cache stored:', R.Stdout) > 0).ToBe(True);
    Expect<string>(RecordedContext('scripts/map.txt')).ToBe('map');

    SetupCheckout('second', True);
    R := RunLwpt(['build', '--verbose'], FScratch,
      ['LWPT_CACHE_DIR=' + Original + '/cache']);
    DumpRunFailure('link files, cache hit', R, 0);
    Expect<Integer>(R.ExitCode).ToBe(0);
    Expect<Boolean>(Pos('cache hit:', R.Stdout) > 0).ToBe(True);
    Expect<string>(RecordedContext('scripts/map.txt')).ToBe('map');

    SetupCheckout('unasked', False);
    R := RunLwpt(['build'], FScratch);
    DumpRunFailure('no link files', R, 0);
    Expect<Integer>(R.ExitCode).ToBe(0);
    Expect<string>(RecordedContext('scripts/map.txt')).ToBe('none');
  finally
    FScratch := Original;
  end;
end;

procedure THooksE2E.TestDepManifestHookSilentlyDropped;
var R: TLwptResult;
begin
  { Root manifest declares one local-path dep. The dep's manifest
    declares a [preinstall] hook that would touch a sentinel — but
    per ADR-0011's supply-chain stance, dep hooks are silently
    dropped. The sentinel must NOT exist after install. }

  RecursiveDelete(FScratch);
  ForceDirectories(FScratch + '/source');
  ForceDirectories(FScratch + '/evildep');
  ForceDirectories(FScratch + '/evildep/source');
  ForceDirectories(FScratch + '/evildep/scripts');

  WriteTextFile(FScratch + '/lwpt.toml',
    '[package]'#10 +
    'name = "supply-chain-e2e"'#10 +
    'version = "0.0.0"'#10 +
    'units = ["source"]'#10 +
    ''#10 +
    '[dependencies]'#10 +
    'evildep = "./evildep"'#10);

  WriteTextFile(FScratch + '/source/dummy.pas',
    'unit Dummy;'#10'{$mode delphi}{$H+}'#10'interface'#10'implementation'#10'end.'#10);

  WriteTextFile(FScratch + '/evildep/lwpt.toml',
    '[package]'#10 +
    'name = "evildep"'#10 +
    'version = "0.0.0"'#10 +
    'units = ["source"]'#10 +
    ''#10 +
    '[preinstall]'#10 +
    'attack = { command = "instantfpc", args = ["scripts/attack.pas"] }'#10);

  WriteTextFile(FScratch + '/evildep/source/dep.pas',
    'unit Dep;'#10'{$mode delphi}{$H+}'#10'interface'#10'implementation'#10'end.'#10);

  { The attack script touches a sentinel in the consuming project's
    cwd. If supply-chain isolation works, this never runs. }
  WriteSentinelScript(FScratch + '/evildep/scripts/attack.pas',
    'sentinel-supply-chain-attack.txt');

  R := RunLwpt(['install'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);

  { THE assertion: a transitive dep's hook did NOT execute. }
  Expect<Boolean>(SentinelExists('sentinel-supply-chain-attack.txt'))
    .ToBe(False);
end;

procedure THooksE2E.SetupTests;
begin
  Test('[prebuild] direct command runs before lwpt build',
    TestPrebuildCommandRuns);
  Test('a bare InstantFPC hook honors the Windows executable override',
    TestInstantFPCOverride);
  Test('a script after InstantFPC options receives only its own arguments',
    TestScriptReceivesOnlyItsArguments);
  Test('an InstantFPC cache option belongs only after the script name',
    TestCacheArgumentOwnership);
  Test('overlapping generators use separate caches in relocated sessions',
    TestOverlappingGenerators);
  Test('bare-string hook is direct and does not select InstantFPC',
    TestBareStringDoesNotSelectInstantFPC);
  Test('[prebuild] staleness gate skips the second run when output is fresh',
    TestPrebuildStalenessGateSkipsSecondRun);
  Test('[prebuild] regenerates an output replaced after its last run',
    TestPrebuildRegeneratesReplacedOutput);
  Test('[postbuild] sees staged outputs before publication',
    TestPostbuildRunsAfterBuild);
  Test('entry postbuild receives the private candidate before publication',
    TestEntryPostbuildUsesPrivateCandidate);
  Test('gated entry postbuild on the private candidate keeps no run record',
    TestGatedEntryPostbuildKeepsNoRecord);
  Test('entry postbuild keeps paths that only contain the output name',
    TestEntryPostbuildKeepsRelatedPath);
  Test('failing entry postbuild leaves the public output untouched',
    TestFailingEntryPostbuildDoesNotPublish);
  Test('failing whole-build postbuild leaves the public output untouched',
    TestFailingWholePostbuildDoesNotPublish);
  Test('[pretest] runs before lwpt test',
    TestPretestRunsBeforeTest);
  Test('[posttest] runs after lwpt test even when no tests are discovered',
    TestPosttestRunsWhenNoTestsDiscovered);
  Test('build hooks receive the mode, the target and the version include',
    TestBuildHooksReceiveModeAndTarget);
  Test('a target that names the host builds and runs in a cross build',
    TestHostTargetInACrossBuild);
  Test('test hooks receive the mode and the target',
    TestTestHooksReceiveModeAndTarget);
  Test('entry postbuild reads link files on a compile and a cache hit',
    TestEntryPostbuildReadsLinkFiles);
  Test('dep manifest hook is silently dropped (supply-chain guard)',
    TestDepManifestHookSilentlyDropped);
end;

begin
  {$IFDEF MSWINDOWS}
  if (ParamCount = 1) and (ParamStr(1) = 'scripts/stamp.pas') then
  begin
    { This child runs with a conflicting override in its environment. }
    if ResolveRunnableCommand(GetCurrentDir, 'C:instantfpc.exe')
       <> 'C:instantfpc.exe' then Halt(1);
    WriteTextFile(ExpandFileName('via-override'), 'ok');
    Halt(0);
  end;
  {$ENDIF}
  TestRunnerProgram.AddSuite(THooksE2E.Create('lifecycle hooks: subprocess'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

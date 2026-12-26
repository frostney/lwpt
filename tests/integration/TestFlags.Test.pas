{ TestFlags.Test — pins root [test].flags and target compiler-request wiring.

  The tests cross the real CLI boundary against scratch projects. They prove
  flags reach every selected test program, remain subject to compiler-driver
  confinement, and cannot leak into direct lifecycle commands, and that a
  target set through FPC_TARGET_* is refused or accepted before any compile. }

program TestFlags.Test;

{$mode delphi}{$H+}

uses
  Classes,
  SysUtils,

  Platform,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.Scratch;

type
  TTestFlagsIntegration = class(TTestSuite)
  private
    FScratch: string;
    procedure SetupScratchProject(const AFlags, AHookSection: string;
      const AIncludeNestedTest: Boolean);
  protected
    procedure BeforeAll; override;
  public
    procedure SetupTests; override;
    procedure TestFlagsReachAllSelectedCompiles;
    procedure TestManagedOutputArgumentIsRejected;
    procedure TestDirectPretestCommandDoesNotInheritFlags;
    procedure TestForeignTargetEnvironmentStopsBeforeCompiling;
    procedure TestHostTargetEnvironmentRunsTests;
    procedure TestModeSelectsTheFlagsOfABuild;
    procedure TestFlagsTurnModeChecksOff;
    procedure TestUnknownModeIsRefused;
  end;

procedure TTestFlagsIntegration.SetupScratchProject(const AFlags,
  AHookSection: string; const AIncludeNestedTest: Boolean);
const
  FLAG_TEST_SOURCE =
    'program FlagTest;'#10 +
    '{$mode delphi}{$H+}'#10 +
    '{$ifndef ISSUE172_FLAG}'#10 +
    '  {$fatal ISSUE172_FLAG was not forwarded to the test compile}'#10 +
    '{$endif}'#10 +
    'begin'#10 +
    'end.'#10;
begin
  RecursiveDelete(FScratch);
  ForceDirectories(FScratch + '/source');
  WriteTextFile(FScratch + '/lwpt.toml',
    '[package]'#10 +
    'name = "test-flags-integration"'#10 +
    'version = "0.0.0"'#10 +
    'units = ["source"]'#10 +
    ''#10 +
    '[test]'#10 +
    'flags = [' + AFlags + ']'#10 +
    AHookSection);
  WriteTextFile(FScratch + '/source/DefaultFlag.Test.pas', FLAG_TEST_SOURCE);
  if AIncludeNestedTest then
  begin
    ForceDirectories(FScratch + '/tests/custom');
    WriteTextFile(FScratch + '/tests/custom/NestedFlag.Test.pas',
      FLAG_TEST_SOURCE);
  end;
end;

procedure TTestFlagsIntegration.BeforeAll;
begin
  FScratch := CreateScratchRoot('test-flags-integration');
  SetLwptBinaryPath(ExpandFileName('build/lwpt'));
end;

procedure TTestFlagsIntegration.TestFlagsReachAllSelectedCompiles;
var
  Run: TLwptResult;
begin
  SetupScratchProject('"-dISSUE172_FLAG"', '', True);

  Run := RunLwpt(['test', '--jobs=1'], FScratch);
  DumpRunFailure('test flags on complete discovery', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
end;

procedure TTestFlagsIntegration.TestManagedOutputArgumentIsRejected;
var
  Run: TLwptResult;
begin
  SetupScratchProject('"-FEescaped-output"', '', False);

  Run := RunLwpt(['test', '--jobs=1'], FScratch);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('managed by LWPT', Run.Stdout + Run.Stderr) > 0)
    .ToBe(True);
  Expect<Boolean>(DirectoryExists(FScratch + '/escaped-output')).ToBe(False);
end;

procedure TTestFlagsIntegration.TestDirectPretestCommandDoesNotInheritFlags;
var
  Run: TLwptResult;
begin
  SetupScratchProject('"-dISSUE172_FLAG"',
    ''#10 +
    '[pretest]'#10 +
    'probe = { command = "instantfpc", args = '
      + '["scripts/probe-hook.pas", "declared-argument"] }'#10,
    False);
  WriteTextFile(FScratch + '/scripts/probe-hook.pas',
    'program ProbeHook;'#10 +
    '{$mode delphi}{$H+}'#10 +
    '{$ifdef ISSUE172_FLAG}'#10 +
    '  {$fatal test flags leaked into the direct pretest command}'#10 +
    '{$endif}'#10 +
    'uses Classes;'#10 +
    'var Lines: TStringList;'#10 +
    'begin'#10 +
    '  if ParamCount <> 1 then Halt(1);'#10 +
    '  if ParamStr(1) <> ''declared-argument'' then Halt(2);'#10 +
    '  Lines := TStringList.Create;'#10 +
    '  try'#10 +
    '    Lines.Add(''ok'');'#10 +
    '    Lines.SaveToFile(''hook-arguments-ok.txt'');'#10 +
    '  finally'#10 +
    '    Lines.Free;'#10 +
    '  end;'#10 +
    'end.'#10);

  Run := RunLwpt(['test', '--jobs=1'], FScratch);
  DumpRunFailure('direct pretest command isolation', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Expect<Boolean>(FileExists(FScratch + '/hook-arguments-ok.txt')).ToBe(True);
end;

{ Only the target variables select the foreign target: the compiler still
  reports the host as its own default. }
procedure TTestFlagsIntegration.TestForeignTargetEnvironmentStopsBeforeCompiling;
var
  Run: TLwptResult;
  Text: string;
begin
  SetupScratchProject('"-dISSUE172_FLAG"', '', False);

  Run := RunLwpt(['test', '--jobs=1'], FScratch,
    ['FPC_TARGET_OS=msdos', 'FPC_TARGET_CPU=i8086']);
  Text := Run.Stdout + Run.Stderr;
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('generic test runner requires a host artifact; '
    + 'selected compiler target is "msdos/i8086" but host is "'
    + GetBuildOS + '/' + GetBuildArch + '"', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('DefaultFlag', Text) = 0).ToBe(True);
end;

procedure TTestFlagsIntegration.TestHostTargetEnvironmentRunsTests;
var
  Run: TLwptResult;
begin
  SetupScratchProject('"-dISSUE172_FLAG"', '', False);

  Run := RunLwpt(['test', '--jobs=1'], FScratch,
    ['FPC_TARGET_OS=' + LowerCase({$I %FPCTARGETOS%}),
     'FPC_TARGET_CPU=' + LowerCase({$I %FPCTARGETCPU%})]);
  DumpRunFailure('host target from the environment', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
end;

{ The program compiles only with the checks AState names and prints the
  mode that it was compiled for. }
function ModeProgram(const AState: string): string;
begin
  Result := 'program Mode;'#10'{$mode delphi}{$H+}'#10
    + '{$ifopt R' + AState + '}{$fatal range checks}{$endif}'#10
    + '{$ifopt S' + AState + '}{$fatal stack checks}{$endif}'#10
    + '{$ifopt C' + AState + '}{$fatal assertions}{$endif}'#10
    + 'begin'#10
    + '  WriteLn(''compiled for '', {$ifdef PRODUCTION}''release''{$else}''dev''{$endif});'#10
    + 'end.'#10;
end;

procedure TTestFlagsIntegration.TestModeSelectsTheFlagsOfABuild;
var
  Source: string;

  procedure Check(const AArguments: array of string; const AMode, ACache: string);
  var
    Run: TLwptResult;
  begin
    Run := RunLwpt(AArguments, FScratch, ['LWPT_CACHE_DIR=' + FScratch + '-cache']);
    DumpRunFailure('test mode ' + AMode, Run, 0);
    Expect<Integer>(Run.ExitCode).ToBe(0);
    Expect<Boolean>(Pos('test mode: ' + AMode, Run.Stdout) > 0).ToBe(True);
    Expect<Boolean>(Pos('compiled for ' + AMode, Run.Stdout) > 0).ToBe(True);
    Expect<Boolean>(Pos(ACache, Run.Stdout) > 0).ToBe(True);
  end;

begin
  SetupScratchProject('"-dISSUE172_FLAG"', '', False);
  RecursiveDelete(FScratch + '-cache');
  Source := FScratch + '/source/DefaultFlag.Test.pas';
  WriteTextFile(Source, ModeProgram('-'));
  Check(['test', '--verbose'], 'dev', 'cache miss');
  Check(['test', '--verbose', '--mode', 'dev'], 'dev', 'cache hit');
  WriteTextFile(Source, ModeProgram('+'));
  Check(['test', '--verbose', '--mode', 'release'], 'release', 'cache miss');
  Check(['test', '--verbose', '--mode', 'release'], 'release', 'cache hit');

  { One source for both modes: each has its own stored program. }
  WriteTextFile(Source, 'program Mode; begin'#10
    + '  WriteLn(''compiled for '', {$ifdef PRODUCTION}''release''{$else}''dev''{$endif});'#10
    + 'end.'#10);
  Check(['test', '--verbose'], 'dev', 'cache miss');
  Check(['test', '--verbose', '--mode', 'release'], 'release', 'cache miss');
  Check(['test', '--verbose'], 'dev', 'cache hit');
end;

{ The upgrade note names these three flags as the way back. }
procedure TTestFlagsIntegration.TestFlagsTurnModeChecksOff;
var
  Run: TLwptResult;
begin
  SetupScratchProject('"-Cr-", "-Ct-", "-Sa-"', '', False);
  WriteTextFile(FScratch + '/source/DefaultFlag.Test.pas', ModeProgram('+'));
  Run := RunLwpt(['test'], FScratch);
  DumpRunFailure('checks turned off', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
end;

procedure TTestFlagsIntegration.TestUnknownModeIsRefused;
var
  Run: TLwptResult;
begin
  SetupScratchProject('"-dISSUE172_FLAG"', '', False);
  Run := RunLwpt(['test', '--mode', 'production'], FScratch);
  Expect<Integer>(Run.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('--mode must be "dev" or "release", got "production"',
    Run.Stderr) > 0).ToBe(True);
end;

procedure TTestFlagsIntegration.SetupTests;
begin
  Test('--mode gives test programs the flags of a build and its own cache entry',
    TestModeSelectsTheFlagsOfABuild);
  Test('[test] flags can turn the checks of the mode off',
    TestFlagsTurnModeChecksOff);
  Test('a mode other than dev and release is refused',
    TestUnknownModeIsRefused);
  Test('[test] flags reach every selected test compile',
    TestFlagsReachAllSelectedCompiles);
  Test('[test] flags reject LWPT-managed output arguments',
    TestManagedOutputArgumentIsRejected);
  Test('[test] flags do not alter direct pretest command arguments',
    TestDirectPretestCommandDoesNotInheritFlags);
  Test('a foreign FPC_TARGET_* selection stops before compiling',
    TestForeignTargetEnvironmentStopsBeforeCompiling);
  Test('a host FPC_TARGET_* selection runs the tests',
    TestHostTargetEnvironmentRunsTests);
end;

begin
  TestRunnerProgram.AddSuite(
    TTestFlagsIntegration.Create('test flags: subprocess'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

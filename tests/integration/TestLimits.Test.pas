{ TestLimits.Test — the time limit and private temporary directory that
  `lwpt test` gives each program (ADR-0078).

  Every case spawns the CLI against a scratch project whose test programs
  record what they saw below build/. }
program TestLimits.Test;

{$mode delphi}{$H+}

uses
  Classes,
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.Scratch,

  LWPT.WorkerBudget;

const
  { The growth a surviving child would show, and long enough to see it. }
  SURVIVOR_WRITE_MILLISECONDS = 20;
  SURVIVOR_OBSERVATION_MILLISECONDS = 500;

type
  TTestLimitsIntegration = class(TTestSuite)
  private
    FScratch: string;
    procedure SetupProject(const ATestSettings: string);
    procedure AddProgram(const AName, ABody: string);
    function Recorded(const AName: string): string;
  protected
    procedure BeforeAll; override;
    procedure AfterAll; override;
  public
    procedure SetupTests; override;
    procedure TestTimeoutEndsTheProcessTree;
    procedure TestProgramsHavePrivateTemporaryDirectories;
    procedure TestLeftoversFailWhenChecked;
    procedure TestInvalidTimeoutIsRejected;
  end;

procedure TTestLimitsIntegration.BeforeAll;
begin
  FScratch := CreateScratchRoot('test-limits');
  SetLwptBinaryPath(ExpandFileName('build/lwpt'));
end;

procedure TTestLimitsIntegration.AfterAll;
begin
  RecursiveDelete(FScratch);
end;

procedure TTestLimitsIntegration.SetupProject(const ATestSettings: string);
begin
  RecursiveDelete(FScratch);
  ForceDirectories(FScratch + '/source');
  ForceDirectories(FScratch + '/build');
  WriteTextFile(FScratch + '/lwpt.toml',
    '[package]'#10'name = "test-limits"'#10'version = "0.0.0"'#10
    + 'units = ["source"]'#10#10'[test]'#10 + ATestSettings);
end;

procedure TTestLimitsIntegration.AddProgram(const AName, ABody: string);
begin
  WriteTextFile(FScratch + '/source/' + AName + '.Test.pas',
    'program ' + AName + ';'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses Classes, Process, SysUtils;'#10
    + 'procedure Save(const APath, AText: string);'#10
    + 'var Lines: TStringList;'#10
    + 'begin'#10
    + '  Lines := TStringList.Create;'#10
    + '  try Lines.Text := AText; Lines.SaveToFile(APath);'#10
    + '  finally Lines.Free; end;'#10
    + 'end;'#10
    + ABody);
end;

function TTestLimitsIntegration.Recorded(const AName: string): string;
begin
  Result := Trim(ReadBinaryFile(FScratch + '/build/' + AName));
end;

procedure TTestLimitsIntegration.TestTimeoutEndsTheProcessTree;
var
  Before, Report, Text: string;
  Run: TLwptResult;
begin
  SetupProject('timeout-seconds = 4'#10);
  { Both the program and its child, which keeps writing, outlast the limit. }
  AddProgram('Sleeper',
    'var Child: TProcess; Tick: Integer;'#10
    + 'begin'#10
    + '  if ParamStr(1) = ''child'' then'#10
    + '    for Tick := 1 to 3000 do'#10
    + '    begin'#10
    + '      with TFileStream.Create(''build/child.log'','#10
    + '        fmOpenReadWrite or fmShareDenyNone) do'#10
    + '      try Seek(0, soFromEnd); WriteByte(46); finally Free; end;'#10
    + '      Sleep(' + IntToStr(SURVIVOR_WRITE_MILLISECONDS) + ');'#10
    + '    end'#10
    + '  else'#10
    + '  begin'#10
    + '    WriteLn(''before the limit''); Flush(Output);'#10
    + '    Save(''build/Sleeper.dir'', GetTempDir(False));'#10
    + '    Save(IncludeTrailingPathDelimiter(GetTempDir(False)) + ''x'', '''');'#10
    + '    Save(''build/child.log'', ''started'');'#10
    + '    Child := TProcess.Create(nil);'#10
    + '    Child.Executable := ParamStr(0);'#10
    + '    Child.Parameters.Add(''child'');'#10
    + '    Child.Execute;'#10
    + '    Sleep(60000);'#10
    + '  end;'#10
    + 'end.'#10);

  Run := RunLwpt(['test', '--report', 'build/report.json'], FScratch);
  Text := Run.Stdout + Run.Stderr;
  Expect<Integer>(Run.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('FAIL (timed out after 4 s)', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('before the limit', Text) > 0).ToBe(True);

  Before := Recorded('child.log');
  Expect<Boolean>(Length(Before) > Length('started')).ToBe(True);
  Sleep(SURVIVOR_OBSERVATION_MILLISECONDS);
  Expect<string>(Recorded('child.log')).ToBe(Before);

  Expect<Boolean>(DirectoryExists(Recorded('Sleeper.dir'))).ToBe(False);

  Report := Recorded('report.json');
  Expect<Boolean>(Pos('"status":"timed-out","exitCode":null', Report) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('"failedPaths":["source/Sleeper.Test.pas"]',
    Report) > 0).ToBe(True);
  { LWPT replaces its own report, one with a time-out included. }
  Run := RunLwpt(['test', '--report', 'build/report.json'], FScratch);
  Expect<Boolean>(Pos('FAIL (timed out after 4 s)', Run.Stdout) > 0)
    .ToBe(True);
end;

procedure TTestLimitsIntegration.TestProgramsHavePrivateTemporaryDirectories;
var
  Run: TLwptResult;

  { Each program waits for the other's file before it reads its own back. }
  procedure AddWriter(const AName, AOther: string);
  begin
    AddProgram(AName,
      'var Lines: TStringList; Path: string; Wait: Integer;'#10
      + 'begin'#10
      + '  Path := IncludeTrailingPathDelimiter(GetTempDir(False));'#10
      + '  Save(''build/' + AName + '.dir'', Path);'#10
      + '  if FileExists(Path + ''same.txt'') then Halt(1);'#10
      + '  Save(Path + ''same.txt'', ''' + AName + ''');'#10
      + '  Save(''build/' + AName + '.ready'', '''');'#10
      + '  Wait := 0;'#10
      + '  while (Wait < 1000)'#10
      + '    and not FileExists(''build/' + AOther + '.ready'') do'#10
      + '  begin Sleep(20); Inc(Wait); end;'#10
      + '  if Wait = 1000 then Halt(3);'#10
      + '  if (GetEnvironmentVariable(''TMPDIR'') <> GetEnvironmentVariable(''TMP''))'#10
      + '    or (GetEnvironmentVariable(''TMPDIR'') <> GetEnvironmentVariable(''TEMP''))'#10
      + '    or (IncludeTrailingPathDelimiter(GetEnvironmentVariable(''TMPDIR''))'#10
      + '      <> Path) then Halt(4);'#10
      + '  Lines := TStringList.Create;'#10
      + '  Lines.LoadFromFile(Path + ''same.txt'');'#10
      + '  if Trim(Lines.Text) <> ''' + AName + ''' then Halt(2);'#10
      + 'end.'#10);
  end;

begin
  SetupProject('bail = 0'#10);
  AddWriter('First', 'Second');
  AddWriter('Second', 'First');
  { The programs only meet when both workers of this run are free. }
  Run := RunLwpt(['test', '--jobs=2'], FScratch, [WORKER_BUDGET_ENV + '=2',
    WORKER_LEASE_TOKEN_ENV + '=',
    WORKER_STATE_DIR_ENV + '=' + FScratch + '/worker-state']);
  DumpRunFailure('private temporary directories', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Expect<Boolean>(Recorded('First.dir') <> Recorded('Second.dir'))
    .ToBe(True);
  Expect<Boolean>(DirectoryExists(Recorded('First.dir'))).ToBe(False);
  Expect<Boolean>(DirectoryExists(Recorded('Second.dir'))).ToBe(False);
end;

procedure TTestLimitsIntegration.TestLeftoversFailWhenChecked;
const
  LEAVE_FILE =
    'begin'#10
    + '  Save(''build/'' + LEAVE_NAME + ''.dir'', GetTempDir(False));'#10
    + '  Save(IncludeTrailingPathDelimiter(GetTempDir(False))'#10
    + '    + ''left.txt'', ''x'');'#10
    + '  Halt(LEAVE_EXIT);'#10
    + 'end.'#10;
var
  Report: string;
  Run: TLwptResult;
begin
  SetupProject('fail-on-leftovers = true'#10);
  AddProgram('Leaves', 'const LEAVE_EXIT = 0; LEAVE_NAME = ''Leaves'';'#10 + LEAVE_FILE);
  AddProgram('Cleans',
    'var Path: string;'#10
    + 'begin'#10
    + '  Path := IncludeTrailingPathDelimiter(GetTempDir(False))'#10
    + '    + ''gone.txt'';'#10
    + '  Save(Path, ''x'');'#10
    + '  if not DeleteFile(Path) then Halt(1);'#10
    + 'end.'#10);
  { The program's own failure is the one to show. }
  AddProgram('Breaks', 'const LEAVE_EXIT = 3; LEAVE_NAME = ''Breaks'';'#10 + LEAVE_FILE);
  Run := RunLwpt(['test', '--report', 'build/report.json'], FScratch);
  Expect<Integer>(Run.ExitCode).ToBe(1);
  Report := Recorded('report.json');
  Expect<Boolean>(Pos('"path":"source/Leaves.Test.pas","status":"run-failed",'
    + '"exitCode":0', Report) > 0).ToBe(True);
  Expect<Boolean>(Pos('"failedPaths":["source/Breaks.Test.pas",'
    + '"source/Leaves.Test.pas"]', Report) > 0).ToBe(True);
  Expect<Boolean>(Pos('Breaks.Test.pas ... FAIL (exit 3)', Run.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(DirectoryExists(Recorded('Leaves.dir'))).ToBe(False);
  Expect<Boolean>(Pos('Leaves.Test.pas ... FAIL (left in its temporary '
    + 'directory: left.txt)', Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('Cleans.Test.pas ... pass', Run.Stdout) > 0)
    .ToBe(True);

  SetupProject('bail = 0'#10);
  AddProgram('Leaves', 'const LEAVE_EXIT = 0; LEAVE_NAME = ''Leaves'';'#10 + LEAVE_FILE);
  Run := RunLwpt(['test'], FScratch);
  DumpRunFailure('unchecked leftovers', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
end;

procedure TTestLimitsIntegration.TestInvalidTimeoutIsRejected;
var
  Run: TLwptResult;
begin
  SetupProject('timeout-seconds = -1'#10);
  AddProgram('Never', 'begin'#10'end.'#10);
  Run := RunLwpt(['test'], FScratch);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('[test] timeout-seconds must be a non-negative integer',
    Run.Stdout + Run.Stderr) > 0).ToBe(True);
end;

procedure TTestLimitsIntegration.SetupTests;
begin
  Test('a program past its limit fails and leaves no process',
    TestTimeoutEndsTheProcessTree);
  Test('programs do not see each other''s temporary files',
    TestProgramsHavePrivateTemporaryDirectories);
  Test('leftovers fail a program when the project checks them',
    TestLeftoversFailWhenChecked);
  Test('a negative limit is rejected', TestInvalidTimeoutIsRejected);
end;

begin
  TestRunnerProgram.AddSuite(TTestLimitsIntegration.Create('test limits'));
  TestRunnerProgram.Run;
end.

{ Watch the public CLI through pipes. Control files and the isolated
  worker coordinator live outside the project being observed. }
program Watch.E2E.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ELSE}
  Windows,
  {$ENDIF}
  Classes,
  Process,
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch;

const
  Header = '[package]'#10'name = "watch"'#10'version = "1.0.0"'#10
    + 'units = ["src"]'#10'[build]'#10;
  Project = Header + 'tool = { source = "src/tool.pas", output = "out/tool" }'#10
    + 'app = { source = "src/main.pas", output = "out/app", depends = ["tool"] }'#10
    + 'other = { source = "src/other.pas", output = "out/other" }'#10;
  Deadline = 45000;
  StableTime = 1735300000;
  { Cover the 1600 ms ceiling, debounce and another short scan. }
  IdleObservation = 2350;
  {$IFDEF MSWINDOWS}
  ExecutableSuffix = '.exe';
  {$ELSE}
  ExecutableSuffix = '';
  {$ENDIF}

type
  TLWPTWatchTests = class(TTestSuite)
  private
    FRoot, FProject, FTool, FManifest, FOutput, FErrors: string;
    FChild: TProcess;
    procedure Save(const APath, AContent: string);
    procedure AssertGone(const AFile: string);
    procedure Start(const AArguments: array of string);
    procedure Await(const AText: string; const AFile: Boolean = False);
    procedure Idle(const ANext: string);
    procedure Reject(const AArgs: array of string; const AMessage: string);
  protected
    procedure BeforeEach; override;
    procedure AfterEach; override;
  public
    procedure SetupTests; override;
    procedure Selection;
    procedure Recovery;
    procedure Batch;
    procedure Sibling;
    procedure Launcher;
    procedure Discovery;
    procedure Supersede;
    procedure Restart;
    procedure Invocation;
  end;

procedure TLWPTWatchTests.BeforeEach;
begin
  FRoot := CreateScratchRoot('watch');
  FProject := FRoot + '/project with spaces';
  FTool := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  FManifest := FTool + '.toml';
  FOutput := '';
  FErrors := '';
  WriteTextFile(FProject + '/' + FManifest, Project);
  WriteTextFile(FProject + '/src/tool.pas', 'program Tool; begin end.');
  WriteTextFile(FProject + '/src/main.pas', 'program Main; begin end.');
  WriteTextFile(FProject + '/src/other.pas',
    'program Other; uses Data; begin WriteLn(X) end.');
  WriteTextFile(FProject + '/src/Data.pas', 'unit Data; interface const X=0; implementation end.');
  SetFileModificationTime(FProject + '/src/Data.pas', StableTime, 0);
end;

procedure TLWPTWatchTests.AfterEach;
begin
  if FChild <> nil then
    try
      if FChild.Running then
      begin
        {$IFDEF UNIX}
        if FpKill(FChild.ProcessID, SIGINT) = 0 then
          WaitForChildExit(FChild, FOutput, FErrors, Deadline);
        {$ENDIF}
        if FChild.Running then TerminateChildProcess(FChild, FOutput, FErrors);
      end;
      if not ReapChild(FChild) then Fail('could not reap watch command');
    finally
      FreeAndNil(FChild);
    end;
  RecursiveDelete(FRoot);
end;

procedure TLWPTWatchTests.Save(const APath, AContent: string);
var
  Name, Temp: string;
  Started: QWord;
begin
  Name := FProject + '/' + APath;
  Temp := Name + '.tmp';
  WriteTextFile(Temp, AContent);
  SetFileModificationTime(Temp, StableTime, 0);
  Started := GetTickCount64;
  repeat
    {$IFDEF UNIX}
    if RenameFile(Temp, Name) then Exit;
    {$ELSE}
    if MoveFileExW(PWideChar(UnicodeString(Temp)), PWideChar(UnicodeString(Name)),
      MOVEFILE_REPLACE_EXISTING) then Exit;
    {$ENDIF}
    Sleep(10);
  until GetTickCount64 - Started > Deadline;
  Fail('cannot replace ' + APath);
end;

procedure TLWPTWatchTests.Start(const AArguments: array of string);
var
  Arg, Prefix: string;
begin
  FChild := TProcess.Create(nil);
  FChild.Executable := LwptBinaryPath;
  FChild.CurrentDirectory := FProject;
  FChild.Options := [poUsePipes];
  for Arg in AArguments do FChild.Parameters.Add(Arg);
  Prefix := UpperCase(FTool);
  ConfigureProcessEnvironment(FChild, [Prefix + '_WORKER_LEASE_TOKEN=',
    Prefix + '_WORKER_BUDGET=2', Prefix + '_WORKER_STATE_DIR=' + FRoot + '/state',
    Prefix + '_CACHE_DIR=' + FProject + '/cache']);
  ExecuteOwnedChild(FChild, True);
end;

procedure TLWPTWatchTests.Await(const AText: string; const AFile: Boolean);
var
  Started: QWord;
begin
  Started := GetTickCount64;
  repeat
    DrainChildPipes(FChild, FOutput, FErrors);
    if not FChild.Running then Break;
    if AFile then
    begin
      if FileExists(FRoot + '/' + AText) then Exit;
    end
    else if Pos(AText, FOutput) > 0 then Exit;
    Sleep(15);
  until GetTickCount64 - Started >= Deadline;
  Fail('missing ' + AText + ': ' + FOutput + FErrors);
end;

procedure TLWPTWatchTests.Idle(const ANext: string);
begin
  Sleep(IdleObservation);
  DrainChildPipes(FChild, FOutput, FErrors);
  Expect<Boolean>(FChild.Running).ToBe(True);
  if Pos(ANext, FOutput) > 0 then Fail('unexpected cycle: ' + FOutput + FErrors);
end;

procedure TLWPTWatchTests.AssertGone(const AFile: string);
var
  PID: Integer;
begin
  PID := StrToInt(Trim(ReadBinaryFile(FRoot + '/' + AFile)));
  Expect<Boolean>(PID > 0).ToBe(True);
  if ProcessIsLive(PID) then Fail('still running: ' + AFile + ' PID ' + IntToStr(PID));
end;

procedure TLWPTWatchTests.Selection;
begin
  Start(['build', '--watch', '--jobs=2']);
  Await('#1 passed');
  WriteTextFile(FProject + '/build/transient.note', 'output');
  WriteTextFile(FProject + '/cache/entry', 'cache');
  WriteTextFile(FProject + '/.' + FTool + '/sessions/ignored', 'private');
  Save('src/Data.pas', 'unit Data; interface const X=0; implementation end.');
  Idle('#2');
  Save('src/Data.pas', 'unit Data; interface const X=1; implementation end.');
  Await('#2 passed');
  if Pos('RESULT PASS (1 built', FOutput) = 0 then Fail(FOutput + FErrors);
  Save('src/tool.pas', 'broken');
  Save('src/tool.pas', 'program Tool; begin WriteLn(2) end.');
  Await('#3 passed');
  if Pos('RESULT PASS (2 built', FOutput) = 0 then Fail(FOutput + FErrors);
  Idle('#4');
end;

procedure TLWPTWatchTests.Recovery;
begin
  Start(['build', '--watch', 'app', '--no-cache']);
  Await('#1 passed');
  Save('src/other.pas', 'broken');
  Idle('#2');
  Save(FManifest, '[invalid');
  Await('#2 failed');
  Save(FManifest, Project);
  Await('#3 passed');
  Save('src/main.pas', 'broken');
  Await('#4 failed');
  Save('src/main.pas', 'program Restored; begin end.');
  Await('#5 passed');
end;

procedure TLWPTWatchTests.Batch;
var
  Text: string;
begin
  Save(FManifest, Header
    + 'tool = { source = "src/tool.pas", output = "out/tool" }'#10
    + 'app = { source = "src/main.pas", output = "out/app" }'#10);
  Save('src/tool.pas', 'program Tool; begin WriteLn(21) end.');
  Save('src/main.pas', 'broken');
  Start(['build', '--watch', '--jobs=2']);
  Await('#1 failed');
  Save('src/main.pas', 'program Main; begin WriteLn(42) end.');
  Await('#2 passed');
  Expect<Integer>(RunChildCommand(FProject, FProject + '/out/tool' + ExecutableSuffix,
    [], Text)).ToBe(0);
  Expect<string>(Trim(Text)).ToBe('21');
  Expect<Integer>(RunChildCommand(FProject, FProject + '/out/app' + ExecutableSuffix,
    [], Text)).ToBe(0);
  Expect<string>(Trim(Text)).ToBe('42');
end;

procedure TLWPTWatchTests.Sibling;
const
  First = '../shared/First.Test.pas';
begin
  ForceDirectories(FRoot + '/shared');
  Save(FManifest, StringReplace(Project, '["src"]', '["src", "../shared"]', []));
  Start(['test', '--watch']);
  Await('#1 passed');
  Save(First, 'program First; begin Halt(8) end.');
  Await('#2 failed');
  Expect<Boolean>(SysUtils.DeleteFile(FProject + '/' + First)).ToBe(True);
  Await('#3 passed');
  Save(First, 'program First; begin end.');
  Await('#4 passed');
end;

procedure TLWPTWatchTests.Discovery;
var
  Report: string;
begin
  Save('tests/A.Test.pas', 'program A; begin WriteLn(''noisy success'') end.');
  Save('outside/Z.Test.pas', 'program Z; begin Halt(22) end.');
  ForceDirectories(FProject + '/reports');
  CreateDirectoryAlias(FProject + '/reports', FProject + '/alias');
  Start(['test', 'tests', '--watch', '--silent', '--bail=0', '--report', 'alias/results.json']);
  Await('#1 passed');
  Save('tests/B.Test.pas', 'program B; begin WriteLn(''read failure''); Halt(8) end.');
  Await('#2 failed');
  DrainChildPipes(FChild, FOutput, FErrors);
  Expect<Boolean>(Pos('read failure', FOutput + FErrors) > 0).ToBe(True);
  Report := ReadBinaryFile(FProject + '/reports/results.json');
  Expect<Boolean>(Pos('tests/B.Test.pas', Report) > 0).ToBe(True);
  Expect<Integer>(Pos('Z.Test.pas', Report)).ToBe(0);
  Expect<Boolean>(SysUtils.DeleteFile(FProject + '/tests/B.Test.pas')).ToBe(True);
  Await('#3 passed');
  Save('guide.md', 'runtime fixture');
  Await('#4 passed');
  Save('fixture.tmp', 'test-owned input');
  Await('#5 passed');
  { An extensionless output name can also be a real source directory. }
  Save('out/app/input.dat', 'runtime fixture');
  Await('#6 passed');
  Save(FManifest, '[broken');
  Await('#7 failed');
  Report := ReadBinaryFile(FProject + '/reports/results.json');
  Expect<Boolean>(Pos('"commandError":"manifest"', Report) > 0).ToBe(True);
  Save(FManifest, Project);
  Await('#8 passed');
  Idle('#9');
  Expect<Integer>(Pos('noisy success', FOutput + FErrors)).ToBe(0);
  Expect<Integer>(Pos(' started', FOutput)).ToBe(0);
  Expect<Integer>(Pos('B.Test.pas', ReadBinaryFile(FProject + '/reports/results.json'))).ToBe(0);
end;

procedure TLWPTWatchTests.Supersede;
begin
  Save('tests/A.Test.pas', 'program Slow; uses SysUtils; var F: Text; begin '
    + 'Assign(F, ''../began''); Rewrite(F); WriteLn(F, GetProcessID); Close(F); Sleep(120000) end.');
  Start(['test', '--watch', '--silent']);
  Await('began', True);
  Save('tests/A.Test.pas', 'program Fast; begin end.');
  Await('#2 passed');
  AssertGone('began');
  Expect<string>(Trim(FOutput)).ToBe(FTool + ' test watch #1 cancelled' + LineEnding
    + FTool + ' test watch #2 passed');
  Idle('#3');
end;

procedure TLWPTWatchTests.Restart;
begin
  Save('src/main.pas', 'program Serve; uses SysUtils; var F: Text; begin '
    + 'if ParamStr(1) <> ''two words'' then Halt(9); '
    + 'Assign(F, ''../ready''); Rewrite(F); WriteLn(F, GetProcessID); Close(F); Sleep(120000) end.');
  Start(['build', 'app', '--watch', '--run', '--', 'two words']);
  Await('ready', True);
  Save('src/main.pas', 'broken');
  Await('#2 failed');
  AssertGone('ready');
  Expect<Boolean>(Pos('#1 cancelled', FOutput) > 0).ToBe(True);
  Save('src/main.pas', 'program Stop; begin Halt(23) end.');
  Await('#3 program exited 23');
  Save('src/main.pas', 'program OwnExit; begin Halt(130) end.');
  Await('#4 program exited 130');
  Save('src/main.pas', 'program Fixed; begin end.');
  Await('#5 program exited 0');
  Idle('#6');
end;

procedure TLWPTWatchTests.Launcher;
begin
  Save('src/main.pas', 'program Launcher; uses Process, SysUtils; '
    + 'var P: TProcess; F: Text; begin if ParamStr(1) = ''child'' then '
    + 'begin Sleep(120000); Halt end; P := TProcess.Create(nil); '
    + 'P.Executable := ExpandFileName(ParamStr(0)); P.Parameters.Add(''child''); '
    + 'P.Execute; Assign(F, ''../helper''); Rewrite(F); WriteLn(F, P.ProcessID); '
    + 'Close(F); P.Free end.');
  Start(['build', 'app', '--watch', '--run']);
  Await('#1 program exited 0');
  AssertGone('helper');
end;

procedure TLWPTWatchTests.Reject(const AArgs: array of string; const AMessage: string);
var
  Run: TLwptResult;
begin
  Run := RunLwpt(AArgs, FProject, [UpperCase(FTool) + '_CACHE_DIR=' + FRoot + '/cache'],
    Deadline);
  Expect<Integer>(Run.ExitCode).ToBe(1);
  if Pos(AMessage, Run.Stdout + Run.Stderr) = 0 then Fail(Run.Stdout + Run.Stderr);
end;

procedure TLWPTWatchTests.Invocation;
begin
  Reject(['test', '--inventory', '--watch'], '--inventory');
  Reject(['build', '--list', '--watch'], '--watch');
  Reject(['test', '--watch', 'missing'], 'missing');
  Reject(['build', 'missing', '--watch'], 'missing');
  Save(FManifest, Header + 'app = { source = "src/main.pas", flags = ["-Tlinux"] }'#10);
  Reject(['build', '--watch'], 'managed by');
  Save('tests/Flags.Test.pas', 'program Flags; begin end.');
  Save(FManifest, Project + '[test]'#10'flags = ["-Tlinux"]'#10);
  Reject(['test', '--watch'], 'managed by');
  Save(FManifest, '[broken');
  Reject(['build', '--watch'], 'TOML');
end;

procedure TLWPTWatchTests.SetupTests;
begin
  Test('poll bytes, coalesce atomic saves and rebuild only selected dependents', Selection);
  Test('recover after transient manifest and compile errors', Recovery);
  Test('publish both independent outputs after fixing one build', Batch);
  Test('discover the first test in a sibling directory twice', Sibling);
  Test('stop helpers when the launcher exits normally', Launcher);
  Test('refresh discovery, preserve selectors and replace a report', Discovery);
  Test('retire a running test before the next silent cycle', Supersede);
  Test('restart a published program only after a successful rebuild', Restart);
  Test('reject invalid commands before waiting for saves', Invocation);
end;

begin
  TestRunnerProgram.AddSuite(TLWPTWatchTests.Create('watch'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

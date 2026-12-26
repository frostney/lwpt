{ Watch the public CLI through pipes: cycles, publication, recovery and exit. }
program Watch.E2E.Test;

{$mode delphi}{$H+}

uses
  SysUtils,

  LWPT.BuildSession,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.PayloadHandoff,
  Tests.ProcessSupport,
  Tests.Scratch,
  Tests.Watch;

type
  TLWPTWatchTests = class(TLWPTWatchFixture)
  private
    procedure Reject(const AArgs: array of string; const AMessage: string;
      const ABudget: string = '2');
  public
    procedure SetupTests; override;
    procedure Selection;
    procedure DefaultEntries;
    procedure Recovery;
    procedure Batch;
    procedure Publication;
    procedure LocalState;
    procedure Joined;
    procedure Launcher;
    procedure Discovery;
    procedure TestMode;
    procedure Supersede;
    procedure Restart;
    procedure Invocation;
  end;

procedure TLWPTWatchTests.DefaultEntries;
begin
  Save(FManifest, Header
    + 'tool = { source = "src/tool.pas", output = "out/tool", default = false }'#10
    + 'app = { source = "src/main.pas", output = "out/app", depends = ["tool"] }'#10
    + 'other = { source = "src/other.pas", output = "out/other", default = false }'#10);
  Start(['build', '--watch', '--jobs=2']);
  Await('#1 passed');
  Expect<Boolean>(FileExists(FProject + '/out/tool' + ExecutableSuffix)).ToBe(True);
  Save('src/other.pas', 'broken');
  Idle('#2');
  Save('src/tool.pas', 'program Tool; begin WriteLn(2) end.');
  Await('#2 passed');
  Expect<Boolean>(FileExists(FProject + '/out/other' + ExecutableSuffix)).ToBe(False);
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

procedure TLWPTWatchTests.Publication;
var
  Guard: TObject;
  OutputPath, Sessions, Coordinator, Previous: string;
  Started: QWord;
begin
  Sessions := FProject + '/.' + FTool + '/sessions';
  Coordinator := Sessions + '/locks/session-roots.lock';
  OutputPath := FProject + '/out/other' + ExecutableSuffix;
  Save(FManifest, Project + '[prebuild]'#10 + Generator('build/input.txt'));
  Save('build/input.txt', 'ready');
  WriteTextFile(OutputPath, 'previous executable');
  Previous := ReadBinaryFile(OutputPath);
  Guard := AcquireShortLock(BuildPublicationLockPath(Sessions, OutputPath));
  try
    Start(['build', '--watch', 'other']);
    { The generator runs after session creation. The shared coordinator
      then stays locked while publication waits on this output lock. }
    Started := GetTickCount64;
    repeat
      DrainChildPipes(FChild, FOutput, FErrors);
      if FileExists(FProject + '/src/generated.inc') and OwnerGuardHeld(Coordinator) then
      begin
        Sleep(120);
        if OwnerGuardHeld(Coordinator) then Break;
      end;
      if not FChild.Running or (GetTickCount64 - Started > 20000) then
        Fail('expected publication contention: ' + FOutput + FErrors);
      Sleep(15);
    until False;
    { Only the hook input changes. The pending compiler fingerprint
      still matches. The replacement cycle cannot compile successfully. }
    Save('build/input.txt', 'stop');
    Await('#1 cancelled');
  finally
    Guard.Free;
  end;
  Await('#2 failed');
  Expect<string>(ReadBinaryFile(OutputPath)).ToBe(Previous);
  Expect<Boolean>(DirectoryExists(FProject + '/cache/build-results/refs/sha256')).ToBe(False);
end;

procedure TLWPTWatchTests.LocalState;
var
  Name: string;
  Wide: UnicodeString;
begin
  ForceDirectories(FProject + '/real');
  CreateDirectoryAlias(FProject + '/real', FProject + '/alias');
  Save(FManifest, StringReplace(Project, 'out/tool', 'alias/tool', []));
  Save('tests/Slow.Test.pas', 'program Slow; uses SysUtils; begin Sleep(1100) end.');
  Start(['test', '--watch', '--silent', '--report', 'alias/results.json'], True);
  Await('#1 passed');
  Save('real/tool' + ExecutableSuffix, 'declared output');
  Idle('#2');
  Wide := 'caf' + WideChar($00E9) + '.txt';
  {$IFDEF MSWINDOWS}
  Name := string(Wide);
  if UnicodeString(Name) <> Wide then Name := 'fixture.txt';
  {$ELSE}
  Name := UTF8Encode(Wide);
  {$ENDIF}
  Save(Name, 'one');
  Await('#2 passed');
  Save(Name, 'two');
  Await('#3 passed');
  Idle('#4');
end;

procedure TLWPTWatchTests.Discovery;
var
  Report: string;
begin
  Save('guide.md', 'ok');
  Save('tests/A.Test.pas', 'program A; var F: Text; Value: string; begin '
    + 'Assign(F, ''guide.md''); Reset(F); ReadLn(F, Value); Close(F); '
    + 'if Value = ''fail'' then Halt(19); WriteLn(''noisy success'') end.');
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
  Save('guide.md', 'fail');
  Await('#4 failed');
  Report := ReadBinaryFile(FProject + '/reports/results.json');
  Expect<Boolean>(Pos('"failedPaths":["tests/A.Test.pas"]', Report) > 0).ToBe(True);
  Expect<Boolean>(Pos('"exitCode":19', Report) > 0).ToBe(True);
  Save('guide.md', 'ok');
  Await('#5 passed');
  Save('fixture.tmp', 'test-owned input');
  Await('#6 passed');
  { An extensionless output name can also be a real source directory. }
  Save('out/app/input.dat', 'runtime fixture');
  Await('#7 passed');
  Save(FManifest, '[broken');
  Await('#8 failed');
  Report := ReadBinaryFile(FProject + '/reports/results.json');
  Expect<Boolean>(Pos('"commandError":"manifest"', Report) > 0).ToBe(True);
  Save(FManifest, Project);
  Await('#9 passed');
  Idle('#10');
  Expect<Integer>(Pos('noisy success', FOutput + FErrors)).ToBe(0);
  Expect<Integer>(Pos(' started', FOutput)).ToBe(0);
  Expect<Integer>(Pos('B.Test.pas', ReadBinaryFile(FProject + '/reports/results.json'))).ToBe(0);
end;

procedure TLWPTWatchTests.TestMode;
const
  RELEASE_ONLY = 'program A; begin {$IFNDEF PRODUCTION}Halt(3);{$ENDIF} end.';
begin
  Save('tests/A.Test.pas', RELEASE_ONLY);
  Start(['test', 'tests', '--mode=release', '--watch']);
  Await('#1 passed');
  Save('tests/A.Test.pas', RELEASE_ONLY + ' { saved }');
  Await('#2 passed');
  Expect<Integer>(Pos('test mode: dev', FOutput)).ToBe(0);
end;

function SlowTest: string;
begin
  Result := 'program Slow; uses SysUtils; var F: Text; begin '
    + 'Assign(F, ' + QuotedStr('../began') + '); Rewrite(F); WriteLn(F, GetProcessID); Close(F);'
    + EmitPayloadCompletion('F', QuotedStr('../began')) + 'Sleep(120000) end.';
end;

procedure TLWPTWatchTests.Joined;
var
  Report: string;
begin
  Save('tests/A.Test.pas', 'program A; begin end.');
  Save('tests/B.Test.pas', SlowTest);
  Save('tests/C.Test.pas', 'program C; begin end.');
  Start(['test', '--watch', '--jobs=1', '--report', 'totals.json']);
  Await('began', True);
  Save('tests/B.Test.pas', 'program Pause; uses SysUtils; begin Sleep(120000) end.');
  Await('#1 cancelled');
  AssertGone('began');
  if Pos('summary: 1 passed, 0 failed, 0 did not compile, 2 cancelled', FOutput) = 0 then
    Fail(FOutput + FErrors);
  Expect<Integer>(Pos('bail threshold', FOutput)).ToBe(0);
  Report := ReadBinaryFile(FProject + '/totals.json');
  Expect<Boolean>(Pos('"status":"cancelled"', Report) > 0).ToBe(True);
  Expect<Boolean>(Pos('"failedPaths":[]', Report) > 0).ToBe(True);
  Await('#2 started');
  Save('tests/B.Test.pas', 'program Fast; begin end.');
  Await('#3 passed');
end;

procedure TLWPTWatchTests.Supersede;
begin
  Save('tests/A.Test.pas', SlowTest);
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
    + 'Assign(F, ' + QuotedStr('../ready') + '); Rewrite(F); WriteLn(F, GetProcessID); Close(F);'
    + EmitPayloadCompletion('F', QuotedStr('../ready')) + 'Sleep(120000) end.');
  Start(['build', 'app', '--watch', '--run', '--', 'two words']);
  Await('ready', True);
  Save('src/main.pas', 'broken');
  Await('#2 failed');
  Expect<Integer>(Pos('RESULT FAIL', Copy(FOutput, 1, Pos('#1 cancelled', FOutput)))).ToBe(0);
  AssertGone('ready');
  Expect<Boolean>(Pos('#1 cancelled', FOutput) > 0).ToBe(True);
  Save('src/main.pas', 'program Stop; begin Halt(23) end.');
  Await('#3 program exited 23');
  Save('logs/runtime.md', 'unrelated edit');
  Idle('#4');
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
    + 'P.Execute; Assign(F, ' + QuotedStr('../helper') + '); Rewrite(F); WriteLn(F, P.ProcessID); '
    + 'Close(F);' + EmitPayloadCompletion('F', QuotedStr('../helper')) + 'P.Free end.');
  Start(['build', 'app', '--watch', '--run']);
  Await('#1 program exited 0');
  Await('helper', True);
  AssertGone('helper');
end;

procedure TLWPTWatchTests.Reject(const AArgs: array of string; const AMessage: string;
  const ABudget: string);
var
  Run: TLwptResult;
begin
  Run := RunLwpt(AArgs, FProject, [UpperCase(FTool) + '_CACHE_DIR=' + FRoot + '/cache',
    UpperCase(FTool) + '_WORKER_LEASE_TOKEN=', UpperCase(FTool) + '_WORKER_BUDGET=' + ABudget,
    UpperCase(FTool) + '_WORKER_STATE_DIR=' + FRoot + '/reject-' + ABudget], Deadline);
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
  Save(FManifest, Project);
  Reject(['test', '--watch'], 'positive integer', '0');
  Save(FManifest, Project + '[test]'#10'flags = ["-Tlinux"]'#10);
  Reject(['test', '--watch'], 'managed by');
  Save(FManifest, '[broken');
  Reject(['build', '--watch'], 'TOML');
end;

procedure TLWPTWatchTests.SetupTests;
begin
  Test('poll bytes, coalesce atomic saves and rebuild only selected dependents', Selection);
  Test('watch only the entries of a plain build', DefaultEntries);
  Test('recover after transient manifest and compile errors', Recovery);
  Test('publish both independent outputs after fixing one build', Batch);
  Test('cancel a waiting publication before replacing the previous output', Publication);
  Test('ignore owned state and detect changes to native filenames', LocalState);
  Test('count completed and cancelled jobs after joining', Joined);
  Test('stop helpers when the launcher exits normally', Launcher);
  Test('refresh discovery, preserve selectors and replace a report', Discovery);
  Test('compile the tests with the flags of the chosen mode in every cycle', TestMode);
  Test('retire a running test before the next silent cycle', Supersede);
  Test('restart a published program only after a successful rebuild', Restart);
  Test('reject invalid commands before waiting for saves', Invocation);
end;

begin
  RunInputCopy;
  TestRunnerProgram.AddSuite(TLWPTWatchTests.Create('watch'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

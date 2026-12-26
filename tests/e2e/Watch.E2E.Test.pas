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

  LWPT.BuildSession,
  LWPT.Manifest,
  LWPT.WatchInputs,
  LWPT.WatchState,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.PayloadHandoff,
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
    procedure Start(const AArguments: array of string; const ALocalState: Boolean = False);
    procedure Await(const AText: string; const AFile: Boolean = False);
    procedure AwaitAfter(const AOffset: Integer; const AText: string);
    procedure Idle(const ANext: string);
    procedure Reject(const AArgs: array of string; const AMessage: string;
      const ABudget: string = '2');
  protected
    procedure BeforeEach; override;
    procedure AfterEach; override;
    procedure AfterAll; override;
  public
    procedure SetupTests; override;
    procedure Selection;
    procedure Recovery;
    procedure Batch;
    procedure Sibling;
    procedure ForeignInputs;
    procedure SiblingEligibility;
    procedure IgnoreFileChurn;
    procedure HookInputs;
    procedure GeneratedBuild;
    procedure GeneratedTest;
    procedure DiscoveryRace;
    procedure Publication;
    procedure Boundaries;
    procedure LocalState;
    procedure Joined;
    procedure Launcher;
    procedure Discovery;
    procedure Supersede;
    procedure Restart;
    procedure Invocation;
  end;

procedure TLWPTWatchTests.BeforeEach;
begin
  { Retire any fixture left by incomplete setup or cleanup. }
  if FRoot <> '' then AfterEach;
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
  FRoot := '';
end;

procedure TLWPTWatchTests.AfterAll;
begin
  if FRoot <> '' then AfterEach;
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

procedure TLWPTWatchTests.Start(const AArguments: array of string; const ALocalState: Boolean);
var
  Arg, Prefix, Home, Temp: string;
begin
  FChild := TProcess.Create(nil);
  FChild.Executable := LwptBinaryPath;
  FChild.CurrentDirectory := FProject;
  FChild.Options := [poUsePipes];
  for Arg in AArguments do FChild.Parameters.Add(Arg);
  Prefix := UpperCase(FTool);
  if ALocalState then
  begin
    Home := FProject + '/home';
    Temp := FProject + '/temporary';
    ForceDirectories(Home);
    ForceDirectories(Temp);
    ConfigureProcessEnvironment(FChild, [Prefix + '_WORKER_LEASE_TOKEN=',
      Prefix + '_WORKER_BUDGET=2', Prefix + '_WORKER_STATE_DIR=',
      Prefix + '_CACHE_DIR=' + FProject + '/cache', 'XDG_CONFIG_HOME=' + Home,
      'HOME=' + Home, 'TMPDIR=' + Temp, 'TMP=' + Temp, 'TEMP=' + Temp]);
  end
  else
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
      if PayloadIsReadable(FRoot + '/' + AText) then Exit;
    end
    else if Pos(AText, FOutput) > 0 then Exit;
    Sleep(15);
  until GetTickCount64 - Started >= Deadline;
  Fail('missing ' + AText + ': ' + FOutput + FErrors);
end;

procedure TLWPTWatchTests.AwaitAfter(const AOffset: Integer; const AText: string);
var
  Started: QWord;
begin
  Started := GetTickCount64;
  repeat
    DrainChildPipes(FChild, FOutput, FErrors);
    if not FChild.Running then Break;
    if Pos(AText, Copy(FOutput, AOffset + 1, MaxInt)) > 0 then Exit;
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
  PID := StrToInt(Trim(ReadPayloadText(FRoot + '/' + AFile)));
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

procedure TLWPTWatchTests.ForeignInputs;
const
  Outside = '../external/test.inc';
var
  Text: string;
begin
  Save(FManifest, Project + '[compiler]'#10'default = "pinned"'#10
    + '[compiler.profiles.pinned]'#10'driver = "fpc"'#10'inputs = ["tools"]'#10);
  Save('src/main.pas', 'program Main; {$I ../../external/test.inc} begin WriteLn(X) end.');
  Save(Outside, 'const X=1;');
  Save('../shared/order.txt', 'one');
  ForceDirectories(FProject + '/tools');
  CreateDirectoryAlias(FRoot + '/shared', FProject + '/tools/shared');
  Start(['build', 'app', '--watch', '--verbose']);
  Await('watch: skipping cache: src/main.pas:1: explicit path');
  Await('#1 passed');
  Save('../shared/order.txt', 'two');
  Await('#2 passed');
  Expect<Boolean>(SysUtils.DeleteFile(FProject + '/' + Outside)).ToBe(True);
  Await('#3 failed');
  Save('../external/child.inc', 'const X=1;');
  Save(Outside, '{$I child}');
  Await('#4 passed');
  Expect<Boolean>(SysUtils.DeleteFile(FRoot + '/external/child.inc')).ToBe(True);
  Await('#5 failed');
  Save('../external/child.inc', 'const X=2;');
  Await('#6 passed');
  Expect<Integer>(RunChildCommand(FProject, FProject + '/out/app' + ExecutableSuffix,
    [], Text)).ToBe(0);
  Expect<string>(Trim(Text)).ToBe('2');
end;

procedure TLWPTWatchTests.SiblingEligibility;
begin
  ForceDirectories(FRoot + '/.git');
  Save('../shared/.git', 'repository boundary');
  Save('../shared/First.Test.pas', 'program First; begin Halt(6) end.');
  Save(FManifest, StringReplace(Project, '["src"]', '["src", "../shared"]', []));
  Start(['test', '--watch']);
  Await('#1 passed');
  Expect<Boolean>(SysUtils.DeleteFile(FRoot + '/shared/.git')).ToBe(True);
  Await('#2 failed');
  Save('../.gitignore', 'shared/');
  Await('#3 passed');
  Expect<Boolean>(SysUtils.DeleteFile(FRoot + '/.gitignore')).ToBe(True);
  Await('#4 failed');
  Save('../.git/info/exclude', 'shared/');
  Await('#5 passed');
  Expect<Boolean>(SysUtils.DeleteFile(FRoot + '/.git/info/exclude')).ToBe(True);
  Await('#6 failed');
  ForceDirectories(FRoot + '/shared/.git');
  Await('#7 passed');
  Save('../shared/First.Test.pas', 'program First; begin end.');
  Idle('#8');
end;

procedure TLWPTWatchTests.IgnoreFileChurn;
var
  I, Offset: Integer;
  IgnorePath: string;
  {$IFDEF MSWINDOWS}
  LockHandle: THandle;
  Started: QWord;
  {$ENDIF}
begin
  ForceDirectories(FRoot + '/.git');
  Save('../shared/First.Test.pas', 'program First; begin Halt(6) end.');
  Save(FManifest, StringReplace(Project, '["src"]', '["src", "../shared"]', []));
  Start(['test', '--watch']);
  Await('#1 failed');
  { Churn .git/info/exclude and .gitignore across active polling cycles. }
  for I := 1 to 8 do
  begin
    Save('../.git/info/exclude', 'shared/');
    Sleep(25);
    Expect<Boolean>(SysUtils.DeleteFile(FRoot + '/.git/info/exclude')).ToBe(True);
    Sleep(25);
    Save('../.gitignore', 'shared/');
    Sleep(25);
    Expect<Boolean>(SysUtils.DeleteFile(FRoot + '/.gitignore')).ToBe(True);
    Sleep(25);
  end;
  DrainChildPipes(FChild, FOutput, FErrors);
  Expect<Boolean>(FChild.Running).ToBe(True);
  Expect<Integer>(Pos('cannot read ignore file', FErrors)).ToBe(0);

  { Synchronize on a distinct post-churn failure so subsequent state transitions
    cannot race an in-flight cycle from the churn loop. }
  Save('../shared/First.Test.pas', 'program First; begin Halt(11) end.');
  Await('(exit 11;');
  Offset := Pos('(exit 11;', FOutput);
  AwaitAfter(Offset, 'idle (all tests)');

  { Positive ignore, deletion to absence, and restoration must all be observed. }
  Offset := Length(FOutput);
  Save('../.git/info/exclude', 'shared/');
  AwaitAfter(Offset, ' passed');
  AwaitAfter(Offset, 'idle (all tests)');
  Offset := Length(FOutput);
  Expect<Boolean>(SysUtils.DeleteFile(FRoot + '/.git/info/exclude')).ToBe(True);
  AwaitAfter(Offset, ' failed');
  AwaitAfter(Offset, 'idle (all tests)');
  Offset := Length(FOutput);
  Save('../.git/info/exclude', 'shared/');
  AwaitAfter(Offset, ' passed');
  AwaitAfter(Offset, 'idle (all tests)');

  { Persistent unreadable ignore files must still terminate watch with an error. }
  IgnorePath := FRoot + '/.gitignore';
  Save('../.gitignore', 'shared/');
  {$IFDEF UNIX}
  if FpGetEUid = 0 then
    WriteLn('running as root: persistent unreadable ignore check skipped in watch E2E')
  else
  begin
    Expect<Integer>(FpChmod(IgnorePath, 0)).ToBe(0);
    try
      Expect<Boolean>(WaitForChildExit(FChild, FOutput, FErrors, Deadline)).ToBe(True);
      Expect<Integer>(ChildProcessExitCode(FChild)).ToBe(1);
      Expect<Boolean>(Pos('cannot read ignore file', FErrors) > 0).ToBe(True);
    finally
      FpChmod(IgnorePath, &644);
    end;
  end;
  {$ELSE}
  LockHandle := THandle(Windows.INVALID_HANDLE_VALUE);
  Started := GetTickCount64;
  repeat
    LockHandle := Windows.CreateFileW(PWideChar(UnicodeString(IgnorePath)),
      Windows.GENERIC_READ, 0, nil, Windows.OPEN_EXISTING,
      Windows.FILE_ATTRIBUTE_NORMAL, 0);
    if LockHandle <> THandle(Windows.INVALID_HANDLE_VALUE) then Break;
    Sleep(15);
  until GetTickCount64 - Started >= 5000;
  Expect<Boolean>(LockHandle <> THandle(Windows.INVALID_HANDLE_VALUE)).ToBe(True);
  try
    Expect<Boolean>(WaitForChildExit(FChild, FOutput, FErrors, Deadline)).ToBe(True);
    Expect<Integer>(ChildProcessExitCode(FChild)).ToBe(1);
    Expect<Boolean>(Pos('cannot read ignore file', FErrors) > 0).ToBe(True);
  finally
    Windows.CloseHandle(LockHandle);
  end;
  {$ENDIF}
end;

function Generator(const APattern: string): string;
var
  Child: string;
begin
  Child := StringReplace(StringReplace(ExpandFileName(ParamStr(0)),
    '\', '\\', [rfReplaceAll]), '"', '\"', [rfReplaceAll]);
  Result := 'copy = { command = "' + Child + '", args = ["--copy-input"], '
    + 'inputs = ["' + APattern + '"], output = "src/generated.inc" }';
end;

procedure TLWPTWatchTests.HookInputs;
begin
  Save(FManifest, Project + '[pretest]'#10 + Generator('build/*.txt') + #10
    + '[prebuild]'#10 + StringReplace(Generator('build/*.log'), 'generated.inc', 'unused.inc', []));
  Save('build/input.txt', 'one');
  Save('build/run.log', 'started');
  Save('src/First.Test.pas', 'program First; var F:Text; begin '
    + 'Assign(F, ''build/run.log''); Append(F); WriteLn(F, ''ran''); Close(F) end.');
  Start(['test', '--watch']);
  Await('#1 passed');
  Idle('#2');
  Save('build/input.txt', 'two');
  Await('#2 passed');
  Expect<string>(Trim(ReadBinaryFile(FProject + '/src/generated.inc'))).ToBe('two');
  Idle('#3');
  Expect<string>(Trim(ReadBinaryFile(FProject + '/build/run.log'))).ToBe(
    'started' + LineEnding + 'ran' + LineEnding + 'ran');
end;

procedure TLWPTWatchTests.GeneratedBuild;
var
  Text: string;
begin
  Save(FManifest, StringReplace(Project, 'output = "out/app"',
    'output = "out/app", prebuild = { ' + Generator('build/input.txt') + ' }', []));
  Save('src/main.pas', 'program Main; {$I generated.inc} begin WriteLn(X) end.');
  Save('build/input.txt', '{$I ../../shared/value.inc}');
  Save('../shared/value.inc', 'const X=1;');
  Start(['build', 'app', '--watch', '--verbose']);
  Await('watch: skipping cache: src/generated.inc:1: explicit path');
  Await('#1 passed');
  Save('../shared/value.inc', 'const X=2;');
  Await('#2 passed');
  Expect<Integer>(RunChildCommand(FProject, FProject + '/out/app' + ExecutableSuffix,
    [], Text)).ToBe(0);
  Expect<string>(Trim(Text)).ToBe('2');
end;

procedure TLWPTWatchTests.GeneratedTest;
begin
  Save(FManifest, Project + '[pretest]'#10 + Generator('build/input.txt'));
  Save('src/First.Test.pas', 'program First; {$I generated.inc} begin if X=2 then Halt(8) end.');
  Save('build/input.txt', '{$I ../../shared/value.inc}');
  Save('../shared/value.inc', 'const X=1;');
  Start(['test', '--watch']);
  Await('#1 passed');
  Save('../shared/value.inc', 'const X=2;');
  Await('#2 failed');
  Expect<Boolean>(Pos('First.Test.pas', FOutput) > 0).ToBe(True);
  Save('../shared/value.inc', 'const X=1;');
  Await('#3 passed');
end;

procedure TLWPTWatchTests.DiscoveryRace;
var
  Original: string;
  Selectors: TStringList;
  Scope: TLWPTWatchInputs;
  Before: TLWPTWatchSnapshot;
begin
  { Interpose the edit deterministically between discovery and the
    first scan. Only the second trace can see the external reference. }
  Save('src/First.Test.pas', 'program First; begin end.');
  Save('../shared/value.inc', 'const X=1;');
  Original := GetCurrentDir;
  Selectors := TStringList.Create;
  BeginWatch;
  try
    BeginWatchCycle;
    SetCurrentDir(FProject);
    Scope := TLWPTWatchInputs.Create(LoadManifest(FManifest), 'test', Selectors, '');
    try
      Save('src/First.Test.pas', 'program First; {$I ../../shared/value.inc} begin WriteLn(X) end.');
      Before := Scope.Capture;
      try
        Scope.VerifyTrace(Before);
        Expect<Boolean>(WatchCancelled).ToBe(True);
      finally
        Before.Free;
      end;
    finally
      Scope.Free;
    end;
  finally
    SetCurrentDir(Original);
    EndWatch;
    Selectors.Free;
  end;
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

procedure TLWPTWatchTests.Boundaries;
begin
  Save('nested/.git', 'repository boundary');
  Save('nested/Z.Test.pas', 'program Z; begin Halt(22) end.');
  Start(['test', '--watch']);
  Await('#1 passed');
  Expect<Boolean>(SysUtils.DeleteFile(FProject + '/nested/.git')).ToBe(True);
  Await('#2 failed');
  ForceDirectories(FProject + '/nested/.git');
  Await('#3 passed');
  Save('nested/.git/transient', 'internal state');
  Idle('#4');
  { Ordinary test discovery compares directory names exactly. }
  Save('Build/Capital.Test.pas', 'program Capital; begin Halt(7) end.');
  Await('#4 failed');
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
  Test('recover after transient manifest and compile errors', Recovery);
  Test('publish both independent outputs after fixing one build', Batch);
  Test('discover the first test in a sibling directory twice', Sibling);
  Test('watch linked compiler inputs and recover an external include', ForeignInputs);
  Test('rediscover tests when repository boundaries move', Boundaries);
  Test('re-evaluate excluded sibling test roots without scanning them', SiblingEligibility);
  Test('tolerate concurrent ignore-file deletes and fail on unreadable ones', IgnoreFileChurn);
  Test('match only active hook inputs under scratch directories', HookInputs);
  Test('follow external inputs introduced by a build entry hook', GeneratedBuild);
  Test('follow external inputs introduced by a test hook', GeneratedTest);
  Test('discard a test graph when a save races discovery', DiscoveryRace);
  Test('cancel a waiting publication before replacing the previous output', Publication);
  Test('ignore owned state and detect changes to native filenames', LocalState);
  Test('count completed and cancelled jobs after joining', Joined);
  Test('stop helpers when the launcher exits normally', Launcher);
  Test('refresh discovery, preserve selectors and replace a report', Discovery);
  Test('retire a running test before the next silent cycle', Supersede);
  Test('restart a published program only after a successful rebuild', Restart);
  Test('reject invalid commands before waiting for saves', Invocation);
end;

begin
  if ParamStr(1) = '--copy-input' then
  begin
    if Trim(ReadBinaryFile('build/input.txt')) = 'stop' then Halt(9);
    WriteTextFile('src/generated.inc', ReadBinaryFile('build/input.txt'));
    Halt(0);
  end;
  TestRunnerProgram.AddSuite(TLWPTWatchTests.Create('watch'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

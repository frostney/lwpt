{ Watch the public CLI through pipes: which saves outside the declared
  sources start a new cycle. }
program WatchInputs.E2E.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ELSE}
  Windows,
  {$ENDIF}
  Classes,
  SysUtils,

  LWPT.Manifest,
  LWPT.WatchInputs,
  LWPT.WatchState,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.PayloadHandoff,
  Tests.ProcessSupport,
  Tests.Scratch,
  Tests.Watch;

type
  TLWPTWatchInputTests = class(TLWPTWatchFixture)
  public
    procedure SetupTests; override;
    procedure Sibling;
    procedure ForeignInputs;
    procedure SiblingEligibility;
    procedure IgnoreFileChurn;
    procedure HookInputs;
    procedure GeneratedBuild;
    procedure GeneratedTest;
    procedure DiscoveryRace;
    procedure Boundaries;
  end;

procedure TLWPTWatchInputTests.Sibling;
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

procedure TLWPTWatchInputTests.ForeignInputs;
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

procedure TLWPTWatchInputTests.SiblingEligibility;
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

procedure TLWPTWatchInputTests.IgnoreFileChurn;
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

procedure TLWPTWatchInputTests.HookInputs;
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

procedure TLWPTWatchInputTests.GeneratedBuild;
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

procedure TLWPTWatchInputTests.GeneratedTest;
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

procedure TLWPTWatchInputTests.DiscoveryRace;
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

procedure TLWPTWatchInputTests.Boundaries;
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

procedure TLWPTWatchInputTests.SetupTests;
begin
  Test('discover the first test in a sibling directory twice', Sibling);
  Test('watch linked compiler inputs and recover an external include', ForeignInputs);
  Test('rediscover tests when repository boundaries move', Boundaries);
  Test('re-evaluate excluded sibling test roots without scanning them', SiblingEligibility);
  Test('tolerate concurrent ignore-file deletes and fail on unreadable ones', IgnoreFileChurn);
  Test('match only active hook inputs under scratch directories', HookInputs);
  Test('follow external inputs introduced by a build entry hook', GeneratedBuild);
  Test('follow external inputs introduced by a test hook', GeneratedTest);
  Test('discard a test graph when a save races discovery', DiscoveryRace);
end;

begin
  RunInputCopy;
  TestRunnerProgram.AddSuite(TLWPTWatchInputTests.Create('watched inputs'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

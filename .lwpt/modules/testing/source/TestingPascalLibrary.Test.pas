{ TestingPascalLibrary.Test — the framework canary.

  The testing package's self-test. Every consumer's *.Test.pas file
  uses TestingPascalLibrary; if the framework breaks (an upstream
  change, an FPC version shift, a heap-corruption regression), every
  other *.Test.pas in the consumer either fails to compile or fails
  to report results, and the failure mode is opaque.

  This file is the canary. It exercises the framework's most basic
  invariants — instantiate a suite, register a test, run, observe
  the result — through nothing but writeln and exit-code assertions.
  If THIS file fails or fails to compile, the framework is what's
  broken, not the project's tests of it.

  Separate runners exercise failure reporting and fixture cleanup
  without adding deliberate failures to the public test inventory.

  earlier this lived in source/Tests.TestingPascalLibrary.Canary.Test.pas
  while TestingPascalLibrary was an embedded-blob in the lwpt binary
  (the `lwpt export testing` model). ADR-0015 graduated the testing
  framework to this workspace package, so the canary moves with the
  library and is named conventionally (PackageName.Test.pas) like
  every other package's self-test. }

program TestingPascalLibrary.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  Classes,
  Process,
  SysUtils,

  TestingPascalLibrary,
  TestingPascalLibrary.Protocol;

const
  ACTIVE_CASE_CHILD_ARGUMENT = '--active-case-marker-canary-child';
  { The marker child runs one small suite and exits. }
  CHILD_TIMEOUT_MILLISECONDS = 60000;
  CanaryTests = {$IFDEF UNIX}3{$ELSE}2{$ENDIF};

type
  TCanarySuite = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestAddsAFakeAssertion;
    {$IFDEF UNIX}
    procedure TestConsumedVariableLeavesRuntimeEnvironment;
    {$ENDIF}
    procedure TestInventoryRequestIsConsumedBeforeBodies;
  end;

  { Deliberately failing suite: pins Run's fail-the-process default
    (a failing suite sets ExitCode without per-program boilerplate). }
  TFailingCanarySuite = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestDeliberateFailure;
  end;

  TCleanupCanarySuite = class(TTestSuite)
  public
    Setups, Bodies, Cleanups, SuiteCleanups: Integer;
    procedure SetupTests; override;
    procedure BeforeEach; override;
    procedure AfterEach; override;
    procedure AfterAll; override;
    procedure Body;
  end;

  TActiveCaseCanarySuite = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestFirstCaseMarker;
    procedure TestSecondCaseMarker;
  end;

var
  ActiveCaseMarkerPath: string;

function ReadMarker: string;
var
  Lines: TStringList;
begin
  Lines := TStringList.Create;
  try
    Lines.LoadFromFile(ActiveCaseMarkerPath);
    Result := Trim(Lines.Text);
  finally
    Lines.Free;
  end;
end;

procedure TCanarySuite.SetupTests;
begin
  Test('canary always assigns FHasAssertions', TestAddsAFakeAssertion);
  Test('inventory authorization is consumed before test bodies',
    TestInventoryRequestIsConsumedBeforeBodies);
  {$IFDEF UNIX}
  Test('a consumed variable leaves the environment of children',
    TestConsumedVariableLeavesRuntimeEnvironment);
  {$ENDIF}
end;

{$IFDEF UNIX}
function CSetEnvironmentVariable(AName, AValue: PAnsiChar;
  AOverwrite: LongInt): LongInt; cdecl;
  {$IFDEF DARWIN}
  external name 'setenv';
  {$ELSE}
  external 'c' name 'setenv';
  {$ENDIF}

procedure TCanarySuite.TestConsumedVariableLeavesRuntimeEnvironment;
var
  Kept, Removed: AnsiString;
  Entries: array[0..3] of PAnsiChar;
  Runtime: PPAnsiChar;
begin
  { An array of its own, as after the C library has moved to another one. }
  Kept := 'KEPT=1';
  Removed := TEST_ACTIVE_CASE_FILE_ENVIRONMENT + '=1';
  Entries[0] := PAnsiChar(Removed);
  Entries[1] := PAnsiChar(Kept);
  Entries[2] := PAnsiChar(Removed);
  Entries[3] := nil;
  Runtime := envp;
  envp := @Entries[0];
  try
    { FPC asks the C library for a value on macOS and this array on Linux. }
    Expect<Integer>(CSetEnvironmentVariable(TEST_ACTIVE_CASE_FILE_ENVIRONMENT,
      '1', 1)).ToBe(0);
    ConsumeActiveTestCaseFile;
    Expect<string>(string(Entries[0])).ToBe('KEPT=1');
    Expect<Boolean>(Entries[1] = nil).ToBe(True);
  finally
    envp := Runtime;
  end;
end;
{$ENDIF}

procedure TCanarySuite.TestInventoryRequestIsConsumedBeforeBodies;
begin
  Expect<string>(GetEnvironmentVariable(TEST_INVENTORY_ENVIRONMENT)).ToBe('');
  Expect<string>(GetEnvironmentVariable(
    TEST_INVENTORY_EXECUTABLE_ENVIRONMENT)).ToBe('');
end;

procedure TFailingCanarySuite.SetupTests;
begin
  Test('deliberately failing assertion', TestDeliberateFailure);
end;

procedure TCleanupCanarySuite.SetupTests;
begin
  Test('assertion', Body);
  Test('body and cleanup', Body);
  Test('cleanup only', Body);
  Skip('no hooks', Body);
  Test('setup only', Body);
  Test('no assertions', Body);
  Test('still runs', Body);
end;

procedure TCleanupCanarySuite.BeforeEach;
begin
  Inc(Setups);
  if Setups = 4 then raise Exception.Create('setup failed');
end;

procedure TCleanupCanarySuite.Body;
begin
  Inc(Bodies);
  case Setups of
    1: Fail('assertion failed');
    2: raise Exception.Create('body failed');
    5: Exit;  { A body with no assertions must fail. }
  else
    Expect<Boolean>(True).ToBe(True);
  end;
end;

procedure TCleanupCanarySuite.AfterEach;
begin
  Inc(Cleanups);
  if Setups in [2, 3] then raise Exception.Create('cleanup failed');
end;

procedure TCleanupCanarySuite.AfterAll;
begin
  Inc(SuiteCleanups);
  raise Exception.Create('suite cleanup failed');
end;

procedure TestCleanupProtocol;
var
  Runner: TTestRunner;
  Suite: TCleanupCanarySuite;
  Raised: Boolean;

  procedure CheckCase(const AIndex: Integer; const AStatus: TTestStatus;
    const AMessage: string);
  var
    Actual: TTestResult;
  begin
    Actual := Runner.Results[AIndex];
    if (Actual.Status = AStatus) and (Actual.ErrorMessage = AMessage) then
      Exit;
    WriteLn(ErrOutput, 'FATAL: unexpected result for ', Actual.Name, ' (',
      Ord(Actual.Status), ') ', Actual.ErrorMessage);
    Halt(24);
  end;

begin
  Runner := TTestRunner.Create;
  try
    Suite := TCleanupCanarySuite.Create('cleanup canary');
    Runner.AddSuite(Suite);
    Raised := False;
    try
      Runner.Run;
    except
      on E: Exception do
        Raised := E.Message = 'suite cleanup failed';
    end;
    if not Raised or (Suite.Setups <> 6) or (Suite.Bodies <> 5) or
       (Suite.Cleanups <> 5) or (Suite.SuiteCleanups <> 1) or
       (Runner.Results.Count <> 7) then
    begin
      WriteLn(ErrOutput, 'FATAL: unexpected fixture calls. Setups=',
        Suite.Setups, ' bodies=', Suite.Bodies, ' cleanups=', Suite.Cleanups,
        ' suite cleanups=', Suite.SuiteCleanups, ' results=', Runner.Results.Count);
      Halt(23);
    end;
    CheckCase(0, tsFail, 'assertion failed');
    CheckCase(1, tsFail, 'body failed (AfterEach also failed: cleanup failed)');
    CheckCase(2, tsFail, 'cleanup failed');
    CheckCase(3, tsSkip, '');
    CheckCase(4, tsFail, 'setup failed');
    CheckCase(5, tsFail, 'Test has no assertions');
    CheckCase(6, tsPass, '');
  finally
    Runner.Free;
  end;
end;

procedure TActiveCaseCanarySuite.SetupTests;
begin
  Test('first marker case', TestFirstCaseMarker);
  Test('second marker case', TestSecondCaseMarker);
end;

procedure TActiveCaseCanarySuite.TestFirstCaseMarker;
begin
  Expect<string>(GetEnvironmentVariable(
    TEST_ACTIVE_CASE_FILE_ENVIRONMENT)).ToBe('');
  Expect<string>(ReadMarker).ToBe(
    'active case canary > first marker case');
end;

procedure TActiveCaseCanarySuite.TestSecondCaseMarker;
begin
  Expect<string>(ReadMarker).ToBe(
    'active case canary > second marker case');
end;

procedure TFailingCanarySuite.TestDeliberateFailure;
begin
  Expect<Boolean>(True).ToBe(False);
end;

procedure TCanarySuite.TestAddsAFakeAssertion;
begin
  if not Assigned(TestRunnerProgram) then
    Halt(11);   { framework initialization broken; not even a fair canary }
  if not Assigned(_ActiveTestSuite) then
    Self.Fail('_ActiveTestSuite was nil during a running test');
  { Single, minimal assertion. If THIS line fails, TPL is broken in
    a way the rest of the suite cannot diagnose for us. }
  Expect<Boolean>(True).ToBe(True);
end;

procedure TestInventoryProtocol;
var
  Runner: TTestRunner;
begin
  Runner := TTestRunner.Create;
  try
    Runner.AddSuite(TCanarySuite.Create('inventory canary'));
    if Runner.InventoryLine <> TEST_INVENTORY_PREFIX + '1'#9 + IntToStr(CanaryTests) then
    begin
      WriteLn(ErrOutput, 'FATAL: inventory protocol mismatch: ',
        Runner.InventoryLine);
      Halt(15);
    end;
  finally
    Runner.Free;
  end;
end;

procedure RunActiveCaseMarkerChild;
var
  MarkerRunner: TTestRunner;
  MarkerResult: TTestResult;
begin
  { The parent strips its inventory request from this child's environment.
    An inherited request would make this same executable list its cases
    instead of running them, or add a second record to the parent's output. }
  if (GetEnvironmentVariable(TEST_INVENTORY_ENVIRONMENT) <> '')
     or (GetEnvironmentVariable(
       TEST_INVENTORY_EXECUTABLE_ENVIRONMENT) <> '') then
  begin
    WriteLn(ErrOutput, 'FATAL: active-case marker child inherited the ',
      'inventory request');
    Halt(22);
  end;
  ActiveCaseMarkerPath := GetEnvironmentVariable(
    TEST_ACTIVE_CASE_FILE_ENVIRONMENT);
  MarkerRunner := TTestRunner.Create;
  try
    MarkerRunner.AddSuite(TActiveCaseCanarySuite.Create('active case canary'));
    MarkerRunner.Run;
    for MarkerResult in MarkerRunner.Results do
      if MarkerResult.Status <> tsPass then
        Halt(19);
    if GetEnvironmentVariable(TEST_ACTIVE_CASE_FILE_ENVIRONMENT) <> '' then
      Halt(20);
  finally
    MarkerRunner.Free;
  end;
end;

function IsInventoryRequestEntry(const AEntry: string): Boolean;
var
  Name: string;
  Separator: Integer;
begin
  Separator := Pos('=', AEntry);
  if Separator = 0 then Name := AEntry
  else Name := Copy(AEntry, 1, Separator - 1);
  {$IFDEF MSWINDOWS}
  Result := SameText(Name, TEST_INVENTORY_ENVIRONMENT)
    or SameText(Name, TEST_INVENTORY_EXECUTABLE_ENVIRONMENT);
  {$ELSE}
  Result := (Name = TEST_INVENTORY_ENVIRONMENT)
    or (Name = TEST_INVENTORY_EXECUTABLE_ENVIRONMENT);
  {$ENDIF}
end;

{$IFDEF MSWINDOWS}
{ Declared here rather than through the Windows unit, which would shadow
  SysUtils routines. }
function TerminateChildHandle(AProcess: THandle;
  AExitCode: LongWord): LongBool; stdcall;
  external 'kernel32.dll' name 'TerminateProcess';
{$ENDIF}

{ A bounded replacement for poWaitOnExit, which waits forever for a child
  that never exits. Running is a nonblocking status query that also reaps
  the child on Unix, so ExitCode then decodes its status. A child past the
  deadline is killed and reported as an error. }
function FinishChildWithin(AProcess: TProcess;
  const ATimeoutMilliseconds: QWord): Integer;
var
  StartedAt: QWord;
begin
  StartedAt := GetTickCount64;
  while AProcess.Running
    and (GetTickCount64 - StartedAt < ATimeoutMilliseconds) do
    Sleep(10);
  if AProcess.Running then
  begin
    {$IFDEF UNIX}
    FpKill(AProcess.ProcessID, SIGKILL);
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    TerminateChildHandle(AProcess.ProcessHandle, 1);
    {$ENDIF}
    StartedAt := GetTickCount64;
    while AProcess.Running and (GetTickCount64 - StartedAt < 2000) do
      Sleep(10);
    raise Exception.CreateFmt('child %s did not exit within %d ms',
      [AProcess.Executable, ATimeoutMilliseconds]);
  end;
  Result := AProcess.ExitCode;
  if (Result = 0) and (AProcess.ExitStatus <> 0) then
    Result := AProcess.ExitStatus;
end;

procedure TestActiveCaseMarkerProtocol;
var
  EnvironmentEntry: string;
  EnvironmentIndex, MarkerExitCode: Integer;
  MarkerProcess: TProcess;
begin
  ActiveCaseMarkerPath := GetTempFileName('', 'tpl-active-case-');
  DeleteFile(ActiveCaseMarkerPath);
  MarkerProcess := TProcess.Create(nil);
  try
    MarkerProcess.Executable := ParamStr(0);
    MarkerProcess.Parameters.Add(ACTIVE_CASE_CHILD_ARGUMENT);
    for EnvironmentIndex := 1 to GetEnvironmentVariableCount do
    begin
      EnvironmentEntry := GetEnvironmentString(EnvironmentIndex);
      if not IsInventoryRequestEntry(EnvironmentEntry) then
        MarkerProcess.Environment.Add(EnvironmentEntry);
    end;
    MarkerProcess.Environment.Values[TEST_ACTIVE_CASE_FILE_ENVIRONMENT] :=
      ActiveCaseMarkerPath;
    MarkerProcess.Execute;
    MarkerExitCode := FinishChildWithin(MarkerProcess,
      CHILD_TIMEOUT_MILLISECONDS);
    if MarkerExitCode <> 0 then Halt(MarkerExitCode);
    if ReadMarker <> 'active case canary > second marker case' then Halt(21);
  finally
    MarkerProcess.Free;
    DeleteFile(ActiveCaseMarkerPath);
  end;
end;

var
  Suite: TCanarySuite;
  Runner: TTestRunner;
  Passed, Failed: Integer;
  R: TTestResult;
begin
  if (ParamCount = 1) and (ParamStr(1) = ACTIVE_CASE_CHILD_ARGUMENT) then
  begin
    RunActiveCaseMarkerChild;
    Halt(0);
  end;
  TestInventoryProtocol;
  { Inventory-only mode lists registrations without running test bodies, and
    the marker check spawns a child process, so it is a test body. The
    inventory request itself is consumed by the first Runner.Run below. }
  if CurrentTestInventoryMode <> TEST_INVENTORY_MODE_ONLY then
    TestActiveCaseMarkerProtocol;
  WriteLn('TestingPascalLibrary canary starting');

  if not Assigned(TestRunnerProgram) then
  begin
    WriteLn(ErrOutput, 'FATAL: TestRunnerProgram was nil at startup');
    Halt(10);
  end;

  { Build a tiny throwaway runner so the canary doesn't share state
    with TestRunnerProgram's globals. If TTestRunner's instantiation
    or AddSuite is broken, we crash here with a clear exit code. }
  Runner := TTestRunner.Create;
  try
    Suite := TCanarySuite.Create('canary');
    try
      Runner.AddSuite(Suite);
    except
      on E: Exception do
      begin
        WriteLn(ErrOutput, 'FATAL: Runner.AddSuite raised: ', E.Message);
        Halt(12);
      end;
    end;

    try
      Runner.Run;
    except
      on E: Exception do
      begin
        WriteLn(ErrOutput, 'FATAL: Runner.Run raised: ', E.Message);
        Halt(13);
      end;
    end;

    Passed := 0;
    Failed := 0;
    for R in Runner.Results do
      case R.Status of
        tsPass: Inc(Passed);
        tsFail: Inc(Failed);
      end;

    if (Passed <> CanaryTests) or (Failed <> 0) then
    begin
      WriteLn(ErrOutput, Format(
        'FATAL: expected %d passes / 0 fail; got %d pass / %d fail',
        [CanaryTests, Passed, Failed]));
      Halt(14);
    end;

    { A fully passing run must leave the process exit code alone. }
    if ExitCode <> 0 then
    begin
      WriteLn(ErrOutput, Format(
        'FATAL: passing Run set ExitCode to %d', [ExitCode]));
      Halt(15);
    end;
  finally
    Runner.Free;
  end;

  { Fail-the-process default: a failing suite run through a fresh
    throwaway runner must set ExitCode = 1 on its own — this is the
    contract lwpt test gates on, with no per-program boilerplate. }
  Runner := TTestRunner.Create;
  try
    Runner.AddSuite(TFailingCanarySuite.Create('failing canary'));
    try
      Runner.Run;
    except
      on E: Exception do
      begin
        WriteLn(ErrOutput, 'FATAL: failing-suite Run raised: ', E.Message);
        Halt(16);
      end;
    end;

    if ExitCode <> 1 then
    begin
      WriteLn(ErrOutput, Format(
        'FATAL: failing Run left ExitCode at %d, expected 1', [ExitCode]));
      Halt(17);
    end;
  finally
    Runner.Free;
  end;

  TestCleanupProtocol;
  WriteLn('TestingPascalLibrary canary green');
  ExitCode := 0;
end.

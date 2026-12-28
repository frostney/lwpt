{ TestScheduling.Test — parallel test scheduling and numeric bail policy.

  Every PID or timestamp payload a parent reads back from a child is handed
  over with the Tests.PayloadHandoff ownership-transfer marker: on Windows a
  written file becomes visible before its writer's handle is released, so
  path existence alone never grants read ownership. Same defect class as
  issues #205 and #262, reproduced for this suite on PR #289's Windows CI
  run. Markers that are only ever tested for existence stay existence-only,
  per #262. }
program TestScheduling.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  cthreads,
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Windows,
  {$ENDIF}
  Classes,
  Process,
  SysUtils,

  Platform,
  TestingPascalLibrary,
  TestingPascalLibrary.Protocol,
  Tests.LwptSubprocess,
  Tests.PayloadHandoff,
  Tests.ProcessSupport,
  Tests.Scratch,

  LWPT.BuildSession,
  LWPT.CacheLifecycle,
  LWPT.Command.Testing,
  LWPT.Core,
  LWPT.Heartbeat,
  LWPT.ObjectStore,
  LWPT.ProcessTree,
  LWPT.ProgressReporter,
  LWPT.UnitCache,
  LWPT.WorkerBudget;

const
  CancellationCompletionCeilingSeconds = 12;
  AcknowledgementSuccessExitDelayMilliseconds = 300;
  CompilerExecutableEnvironment = PROJECT_NAME + '_FPC';
  IgnoreTerminateCompilerProxyMode = 'ignore-term';
  LongRunningFixtureMilliseconds = 15000;
  MarkerWaitCeilingSeconds = 5;
  ProcessExitCeilingSeconds = 8;
  ProcessStartupCeilingSeconds = 10;
  { Bound on a direct child that a test or fixture reaps while the test
    drives its termination; it outlasts every termination wait below. }
  ProcessReapCeilingSeconds = 60;
  { Bound on the nested build a cancellation fixture waits for; the bail
    under test ends that fixture long before. }
  NestedFixtureWaitMilliseconds = 120000;
  WindowsControllerCompletionCeilingSeconds =
    ProcessStartupCeilingSeconds + ProcessExitCeilingSeconds + 2;
  ProcessCaptureOverflowBytes = 16 * 1024 * 1024 + 64 * 1024;
  ProcessCaptureOverflowHoldMilliseconds = 2000;
  SiblingFanoutDiagnosticIterations = 1;
  SubprocessDrainCompletionCeilingMilliseconds = 5000;
  { Scheduling speed is not part of the fanout contract. This ceiling only
    diagnoses a sibling that genuinely never reaches the startup barrier. }
  SiblingStartupBarrierCeilingSeconds = ProcessStartupCeilingSeconds * 3;
  ProcessTreeProxyModeEnvironment = PROJECT_NAME
    + '_PROCESS_TREE_TEST_PROXY_MODE';
  ProcessTreeProxyPIDFileEnvironment = PROJECT_NAME
    + '_PROCESS_TREE_TEST_PID_FILE';
  ManagedProcessTreeEnvironment = PROJECT_NAME + '_PROCESS_TREE_PARENT';
  ProcessTreeStatusHandleEnvironment = PROJECT_NAME
    + '_PROCESS_TREE_STATUS_HANDLE';
  ProcessTreeControlHandleEnvironment = PROJECT_NAME
    + '_PROCESS_TREE_CONTROL_HANDLE';
  ProcessTreeChannelTokenEnvironment = PROJECT_NAME
    + '_PROCESS_TREE_CHANNEL_TOKEN';
  ProcessTreeAcknowledgementProtocol = PROJECT_NAME + '-ACK/1';
  SiblingFailureReadySuffix = '-failure-ready';
  SiblingCancellationReceivedSuffix = '-cancellation-received';
  SiblingFanoutObservedSuffix = '-fanout-observed';
  FixtureSetupModeName = 'fixture-setup-mode';
  FixtureSetupReadySuffix = '-setup-ready';
  NestedCompilerNaturalExitSuffix = '-natural-exit';
  NestedCompilerStartedAtSuffix = '-started-at';
  SiblingSlowSources: array[0..5] of string = (
    'A.Slow.Test.pas', 'C.Slow.Test.pas', 'D.Slow.Test.pas',
    'E.Slow.Test.pas', 'F.Slow.Test.pas', 'G.Slow.Test.pas');
  SlowCompilerProxyMode = 'slow';
  WorkerErrorCompilerProxyMode = 'worker-error';
  SuccessfulAcknowledgementCompilerProxyMode = 'successful-acknowledgement';
  FailedAcknowledgementCompilerProxyMode = 'failed-acknowledgement';
  CleanAcknowledgementExitProxyMode = 'clean-acknowledgement-exit';
  MissingAcknowledgementCompilerProxyMode = 'missing-acknowledgement';
  MissingAcknowledgementSiblingCompilerProxyMode =
    'missing-acknowledgement-siblings';
  ImmediateAcknowledgementLeafProxyMode = 'immediate-acknowledgement-leaf';
  InheritedChannelProbeProxyMode = 'inherited-channel-probe';
  SuccessfulAcknowledgementLeafProxyMode = 'successful-acknowledgement-leaf';
  FailedAcknowledgementLeafProxyMode = 'failed-acknowledgement-leaf';
  BufferedFailedAcknowledgementLeafProxyMode = 'buffered-failed-acknowledgement';
  BufferedSuccessfulAcknowledgementLeafProxyMode = 'buffered-successful-acknowledgement';
  {$IFDEF UNIX}
  ExecFailureCompilerProxyMode = 'exec-failure';
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  WindowsConsoleControllerOption = '--' + PROGRAM_NAME
    + '-console-controller';
  WindowsControllerStateSuffix = '-controller-state';
  WindowsControlExitCode = DWORD($C000013A);
  WindowsIgnoreControlCompilerProxyMode = 'ignore-control';
  {$ENDIF}
  TestHeartbeatIntervalMilliseconds = 75;
  TestHeartbeatJobDurationMilliseconds =
    TestHeartbeatIntervalMilliseconds * 4;

type
  TExpectedTiming = (etColdRun, etCompileFailure, etCachedRun);

  TProcessWaitThread = class(TThread)
  private
    FProcess: TProcess;
  protected
    procedure Execute; override;
  public
    constructor Create(const AProcess: TProcess);
  end;

  TBlockingProcess = class(TProcess)
  private
    FCriticalSection: TRTLCriticalSection;
    FEntered: Boolean;
    FReleased: Boolean;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Execute; override;
    function Entered: Boolean;
    procedure Release;
  end;

  TNotifyingProcess = class(TProcess)
  private
    FCriticalSection: TRTLCriticalSection;
    FEntered: Boolean;
  public
    constructor Create;
    destructor Destroy; override;
    procedure Execute; override;
    function Entered: Boolean;
  end;

  TSpawnThread = class(TThread)
  private
    FCriticalSection: TRTLCriticalSection;
    FErrorMessage: string;
    FAttempted: Boolean;
    FProcess: TProcess;
    FProcessTree: TLWPTProcessTree;
  protected
    procedure Execute; override;
  public
    constructor Create(const AProcess: TProcess;
      const AProcessTree: TLWPTProcessTree);
    destructor Destroy; override;
    function Attempted: Boolean;
    property ErrorMessage: string read FErrorMessage;
  end;

  TTestScheduling = class(TTestSuite)
  private
    FScratch: string;
    FPreparedCacheDiagnostics: string;
    procedure ResetProject(const ABail: Integer);
    procedure WriteMarkerProgram(const AFileName, AMarker: string;
      const AExitCode: Integer);
    procedure WriteOverlapProgram(const AFileName, AOwnMarker,
      AOtherMarker: string);
    procedure WriteBuildProject(const AProjectRoot: string);
    procedure PrepareTestFixtures(const ASelectors,
      AReadyMarkers: array of string);
    function SessionLogOccurrenceCount(const ARun: TLwptResult;
      const ANeedle: string): Integer; overload;
    function SessionLogOccurrenceCount(const ARun: TLwptResult;
      const ANeedle: string; out AMatchingLines: string): Integer; overload;
    function SessionCacheDecisionDiagnostics(
      const ARun: TLwptResult): string;
    procedure AssertPreparedFixturesUsed(const ARun: TLwptResult;
      const AExpectedCount: Integer);
    function RunTests(const AArgs: array of string): TLwptResult;
    function RunTestsWithCompilerProxy(const AArgs: array of string;
      const AProxyMode, APIDFile: string;
      const ABudget: Integer = 2): TLwptResult;
    {$IFDEF UNIX}
    procedure RunSignalForwardingTest(const ASignal: Integer;
      const AProjectName: string);
    {$ENDIF}
    function RunTestsWithDiagnostics(const AArgs: array of string;
      const AHeartbeatMilliseconds: Integer;
      const ATimeoutMilliseconds: QWord = 0): TLwptResult;
    procedure CheckProgramTiming(const AOutput, APath: string;
      const AExpected: TExpectedTiming);
    procedure CheckBufferedAcknowledgement(const ASucceeded: Boolean);
  protected
    procedure BeforeAll; override;
    procedure BeforeEach; override;
  public
    procedure SetupTests; override;
    procedure TestDefaultJobsOverlap;
    procedure TestCacheUnavailableDiagnosticIsBoundedSingleLine;
    procedure TestDiagnosticLinesNeutralizeEightBitControls;
    procedure TestDiagnosticLinesTruncateWholeCharactersWithinLimit;
    procedure TestOutputTailKeepsLastTenNonBlankLines;
    procedure TestPreparedCacheFailureReportsSourceDecisions;
    procedure TestJobsOneRunsInSourceOrder;
    procedure TestPriorityOrder;
    procedure TestUnitCompiles;
    procedure TestUnitHandoff;
    procedure TestHeartbeatShutdown;
    procedure TestPriorityBail;
    procedure TestBailZeroOverridesManifestAndRunsAll;
    procedure TestCompileFailureCountsTowardBail;
    procedure TestBailTerminatesActiveAndLeavesPendingUnstarted;
    procedure TestBailTerminatesNestedLWPTCompilerIgnoringSIGTERM;
    procedure TestWorkerErrorTerminatesActiveProcessTree;
    procedure TestSuccessfulTerminationAcknowledgementCompletesCancellation;
    procedure TestSuccessfulAcknowledgementHasSeparateReapWindow;
    procedure TestManagedAndUnmanagedSpawnsShareCriticalSection;
    procedure TestExitedRegisteredProcessTreeIsSuccessfulNoOp;
    procedure TestFailedNestedTerminationAcknowledgementFailsCancellation;
    procedure TestBufferedFailedAcknowledgementSurvivesDeadline;
    procedure TestBufferedSuccessfulAcknowledgementSurvivesDeadline;
    procedure TestMissingTerminationAcknowledgementFailsCancellation;
    procedure TestSiblingTerminationAcknowledgementsShareFanout;
    procedure TestProtocolFramingIsBoundedAndIncremental;
    procedure TestProcessFailureSurvivesDelegationCleanupFailure;
    procedure TestVisiblePayloadIsNotReadableUntilPublished;
    {$IFDEF UNIX}
    procedure TestSIGINTTerminatesActiveProcessTree;
    procedure TestSIGTERMTerminatesActiveProcessTree;
    procedure TestInheritedChannelRejectsRegularFiles;
    procedure TestInheritedChannelRejectsWrongPipeDirection;
    procedure TestAcknowledgementControlReadIsBounded;
    procedure TestSubprocessDrainDoesNotWaitForInheritedPipeEOF;
    procedure TestExecFailureReportsStartFailureAndKeepsExit127;
    procedure TestCompilerExecFailureFailsJobWithoutAbortingScheduler;
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    procedure RunWindowsConsoleForwardingTest(const AControlType: DWORD;
      const AProjectName: string);
    procedure TestCtrlCTerminatesActiveProcessTree;
    procedure TestCtrlBreakTerminatesActiveProcessTree;
    {$ENDIF}
    procedure TestSilentJobEmitsHeartbeatAndProgress;
    procedure TestFailureReplaysAndPreservesIsolatedLog;
    procedure TestVerboseSuccessLogsNeverInterleave;
  end;

var
  BufferedAcknowledgementChild: TProcess;
  BufferedAcknowledgementPIDFile: string;

function PascalString(const AValue: string): string;
begin
  Result := '''' + StringReplace(AValue, '''', '''''', [rfReplaceAll]) + '''';
end;

constructor TProcessWaitThread.Create(const AProcess: TProcess);
begin
  inherited Create(True);
  FProcess := AProcess;
end;

procedure TProcessWaitThread.Execute;
begin
  { Running reaps the child, polled against a deadline. }
  WaitForChildExit(FProcess, QWord(ProcessReapCeilingSeconds) * 1000);
end;

{ Cleanup for a child that runs under a process tree: the tree's bounded
  termination ends its descendants, then the direct child is ended and
  reaped, bounded, in case the tree could not. }
procedure EndChildProcessTree(const ATree: TLWPTProcessTree;
  const AChild: TProcess);
begin
  if Assigned(ATree) and (AChild.ProcessID > 0) then
    try
      ATree.Terminate;
    except
      { The direct child's termination below is the fallback. }
    end;
  TerminateChildProcess(AChild);
end;

constructor TBlockingProcess.Create;
begin
  inherited Create(nil);
  InitCriticalSection(FCriticalSection);
end;

destructor TBlockingProcess.Destroy;
begin
  DoneCriticalSection(FCriticalSection);
  inherited Destroy;
end;

function TBlockingProcess.Entered: Boolean;
begin
  EnterCriticalSection(FCriticalSection);
  try
    Result := FEntered;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

procedure TBlockingProcess.Execute;
var
  Released: Boolean;
begin
  EnterCriticalSection(FCriticalSection);
  try
    FEntered := True;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
  repeat
    EnterCriticalSection(FCriticalSection);
    try
      Released := FReleased;
    finally
      LeaveCriticalSection(FCriticalSection);
    end;
    if not Released then Sleep(ProcessPollMilliseconds);
  until Released;
end;

procedure TBlockingProcess.Release;
begin
  EnterCriticalSection(FCriticalSection);
  try
    FReleased := True;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

constructor TNotifyingProcess.Create;
begin
  inherited Create(nil);
  InitCriticalSection(FCriticalSection);
end;

destructor TNotifyingProcess.Destroy;
begin
  DoneCriticalSection(FCriticalSection);
  inherited Destroy;
end;

function TNotifyingProcess.Entered: Boolean;
begin
  EnterCriticalSection(FCriticalSection);
  try
    Result := FEntered;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

procedure TNotifyingProcess.Execute;
begin
  EnterCriticalSection(FCriticalSection);
  try
    FEntered := True;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
  inherited Execute;
end;

constructor TSpawnThread.Create(const AProcess: TProcess;
  const AProcessTree: TLWPTProcessTree);
begin
  inherited Create(True);
  InitCriticalSection(FCriticalSection);
  FProcess := AProcess;
  FProcessTree := AProcessTree;
end;

destructor TSpawnThread.Destroy;
begin
  DoneCriticalSection(FCriticalSection);
  inherited Destroy;
end;

function TSpawnThread.Attempted: Boolean;
begin
  EnterCriticalSection(FCriticalSection);
  try
    Result := FAttempted;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

procedure TSpawnThread.Execute;
begin
  EnterCriticalSection(FCriticalSection);
  try
    FAttempted := True;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
  try
    if Assigned(FProcessTree) then FProcessTree.Execute
    else ExecuteUnmanagedProcess(FProcess);
  except
    on E: Exception do FErrorMessage := E.Message;
  end;
end;

function ReadAcknowledgementControlBefore(const AHandle: PtrInt;
  const ADeadline: QWord): Boolean;
var
  Buffer: array[0..511] of Byte;
  BytesRead: LongInt;
  {$IFDEF UNIX}
  ControlFlags, ErrorCode: LongInt;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  AvailableBytes, WindowsBytesRead: DWORD;
  {$ENDIF}
begin
  Result := False;
  {$IFDEF UNIX}
  ControlFlags := FpFcntl(AHandle, F_GetFl);
  if (ControlFlags < 0)
     or (FpFcntl(AHandle, F_SetFl,
       ControlFlags or O_NONBLOCK) < 0) then Exit;
  repeat
    BytesRead := FpRead(AHandle, Buffer, SizeOf(Buffer));
    if BytesRead > 0 then Exit(True);
    if BytesRead = 0 then Exit;
    ErrorCode := FpGetErrNo;
    if not (ErrorCode in [ESysEINTR, ESysEAGAIN]) then Exit;
    if GetTickCount64 >= ADeadline then Exit;
    Sleep(ProcessPollMilliseconds);
  until False;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  repeat
    AvailableBytes := 0;
    if not Windows.PeekNamedPipe(THandle(AHandle), nil, 0, nil,
      @AvailableBytes, nil) then Exit;
    if AvailableBytes > 0 then
    begin
      WindowsBytesRead := 0;
      if not Windows.ReadFile(THandle(AHandle), Buffer[0], SizeOf(Buffer),
        WindowsBytesRead, nil) then Exit;
      BytesRead := WindowsBytesRead;
      Exit(BytesRead > 0);
    end;
    if GetTickCount64 >= ADeadline then Exit;
    Sleep(ProcessPollMilliseconds);
  until False;
  {$ENDIF}
end;

{ Scheduler progress lines print discovered test paths with the native
  separator (tests\A.Test.pas on Windows); normalise so assertions can be
  written with '/' on every platform. }
function SlashNorm(const AOutput: string): string;
begin
  Result := StringReplace(AOutput, '\', '/', [rfReplaceAll]);
end;

function OccurrenceCount(const ANeedle, AText: string): Integer;
var
  Offset: Integer;
begin
  Result := 0;
  Offset := Pos(ANeedle, AText);
  while Offset > 0 do
  begin
    Inc(Result);
    Offset := Pos(ANeedle, AText, Offset + Length(ANeedle));
  end;
end;

function HasProcessArgument(const AValue: string): Boolean;
var
  ArgumentIndex: Integer;
begin
  for ArgumentIndex := 1 to ParamCount do
    if ParamStr(ArgumentIndex) = AValue then Exit(True);
  Result := False;
end;

procedure TTestScheduling.BeforeAll;
begin
  FScratch := CreateScratchRoot('test-scheduling');
  SetLwptBinaryPath(ExpandFileName('build/lwpt'));
end;

procedure TTestScheduling.BeforeEach;
begin
  RecursiveDelete(FScratch);
  ForceDirectories(FScratch + '/tests');
  ForceDirectories(FScratch + '/control');
  FPreparedCacheDiagnostics := '';
end;

procedure TTestScheduling.ResetProject(const ABail: Integer);
begin
  RecursiveDelete(FScratch + '/tests');
  RecursiveDelete(FScratch + '/.lwpt');
  RecursiveDelete(FScratch + '/shared-cache');
  RecursiveDelete(FScratch + '/worker-state');
  RecursiveDelete(FScratch + '/control');
  ForceDirectories(FScratch + '/tests');
  ForceDirectories(FScratch + '/control');
  WriteTextFile(FScratch + '/' + MANIFEST_FILE,
      '[package]'#10
    + 'name = "scheduler-fixture"'#10
    + 'version = "0.0.0"'#10
    + 'units = ["tests"]'#10
    + #10
    + '[test]'#10
    + 'bail = ' + IntToStr(ABail) + #10);
end;

procedure TTestScheduling.WriteMarkerProgram(const AFileName,
  AMarker: string; const AExitCode: Integer);
begin
  WriteTextFile(FScratch + '/tests/' + AFileName,
      'program MarkerFixture;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses Classes;'#10
    + 'begin'#10
    + '  TFileStream.Create(' + PascalString(FScratch + '/control/' + AMarker)
    + ', fmCreate).Free;'#10
    + '  Halt(' + IntToStr(AExitCode) + ');'#10
    + 'end.'#10);
end;

procedure TTestScheduling.WriteOverlapProgram(const AFileName,
  AOwnMarker, AOtherMarker: string);
begin
  WriteTextFile(FScratch + '/tests/' + AFileName,
      'program OverlapFixture;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses Classes, SysUtils;'#10
    + 'var Started: TDateTime;'#10
    + 'begin'#10
    + '  if FileExists('
    + PascalString(FScratch + '/control/' + FixtureSetupModeName) + ') then'#10
    + '  begin'#10
    + '    TFileStream.Create('
    + PascalString(FScratch + '/control/' + AOwnMarker
      + FixtureSetupReadySuffix) + ', fmCreate).Free;'#10
    + '    Halt(0);'#10
    + '  end;'#10
    + '  TFileStream.Create('
    + PascalString(FScratch + '/control/' + AOwnMarker + '-ready')
    + ', fmCreate).Free;'#10
    + '  Started := Now;'#10
    + '  while (not FileExists('
    + PascalString(FScratch + '/control/' + AOtherMarker + '-ready') + '))'#10
    + '    and ((Now - Started) * ' + IntToStr(SecondsPerDay) + ' < '
    + IntToStr(ProcessStartupCeilingSeconds) + ') do Sleep('
    + IntToStr(ProcessPollMilliseconds) + ');'#10
    + '  if not FileExists('
    + PascalString(FScratch + '/control/' + AOtherMarker + '-ready')
    + ') then Halt(2);'#10
    + '  TFileStream.Create(' + PascalString(FScratch + '/control/' + AOwnMarker)
    + ', fmCreate).Free;'#10
    + '  Started := Now;'#10
    + '  while (not FileExists('
    + PascalString(FScratch + '/control/' + AOtherMarker) + '))'#10
    + '    and ((Now - Started) * ' + IntToStr(SecondsPerDay) + ' < '
    + IntToStr(MarkerWaitCeilingSeconds) + ') do Sleep('
    + IntToStr(ProcessPollMilliseconds) + ');'#10
    + '  if not FileExists('
    + PascalString(FScratch + '/control/' + AOtherMarker) + ') then Halt(3);'#10
    + 'end.'#10);
end;

procedure TTestScheduling.WriteBuildProject(const AProjectRoot: string);
begin
  ForceDirectories(AProjectRoot + '/source');
  WriteTextFile(AProjectRoot + '/' + MANIFEST_FILE,
      '[package]'#10
    + 'name = "process-tree-fixture"'#10
    + 'version = "0.0.0"'#10
    + 'units = ["source"]'#10
    + #10
    + '[build]'#10
    + 'app = { source = "source/app.pas", output = "build/app" }'#10);
  WriteTextFile(AProjectRoot + '/source/app.pas',
      'program ProcessTreeFixture;'#10
    + '{$mode delphi}{$H+}'#10
    + 'begin'#10
    + 'end.'#10);
end;

procedure TTestScheduling.PrepareTestFixtures(const ASelectors,
  AReadyMarkers: array of string);
var
  Args: array of string;
  Index: Integer;
  SetupResult: TLwptResult;
  SetupTimeoutMilliseconds: QWord;
begin
  if Length(ASelectors) <> Length(AReadyMarkers) then
    Fail('fixture setup selectors and readiness markers must match');
  if Length(ASelectors) = 0 then Fail('fixture setup requires a selector');
  TFileStream.Create(FScratch + '/control/' + FixtureSetupModeName,
    fmCreate).Free;
  SetLength(Args, Length(ASelectors) + 1);
  for Index := 0 to High(ASelectors) do Args[Index] := ASelectors[Index];
  Args[High(Args)] := '--jobs=' + IntToStr(Length(ASelectors));
  SetupTimeoutMilliseconds := QWord(ProcessStartupCeilingSeconds) * 1000
    * QWord(Length(ASelectors));
  try
    SetupResult := RunTestsWithDiagnostics(Args, 0, SetupTimeoutMilliseconds);
    DumpRunFailure('fixture setup run', SetupResult, 0);
    if SetupResult.TimedOut then
      Fail('fixture setup exceeded its parent-owned '
        + UIntToStr(SetupTimeoutMilliseconds) + ' ms deadline');
    Expect<Integer>(SetupResult.ExitCode).ToBe(0);
    FPreparedCacheDiagnostics :=
      SessionCacheDecisionDiagnostics(SetupResult);
    { Ready markers prove bounded setup completion. Each caller immediately
      proves exact direct-cache reuse and rejects every compilation path. }
    for Index := 0 to High(AReadyMarkers) do
      Expect<Boolean>(FileExists(FScratch + '/control/'
        + AReadyMarkers[Index] + FixtureSetupReadySuffix)).ToBe(True);
  finally
    RecursiveDelete(FScratch + '/control');
    ForceDirectories(FScratch + '/control');
  end;
end;

function TTestScheduling.SessionLogOccurrenceCount(const ARun: TLwptResult;
  const ANeedle: string): Integer;
var
  MatchingLines: string;
begin
  Result := SessionLogOccurrenceCount(ARun, ANeedle, MatchingLines);
end;

function TTestScheduling.SessionLogOccurrenceCount(const ARun: TLwptResult;
  const ANeedle: string; out AMatchingLines: string): Integer;
const
  SessionReferencePrefix = ' (';
  TestSessionPrefix = 'test session: ';
var
  LineIndex: Integer;
  LogContent, LogDirectory, LogPath, SessionReference: string;
  LogSearch: TSearchRec;
  LogLines: TStringList;
  ReferenceEnd, ReferenceStart, SessionStart: Integer;
begin
  Result := 0;
  AMatchingLines := '';
  SessionStart := Pos(TestSessionPrefix, ARun.Stdout);
  if SessionStart = 0 then Fail('test run did not report its session');
  ReferenceStart := Pos(SessionReferencePrefix, ARun.Stdout, SessionStart);
  if ReferenceStart = 0 then Fail('test run did not report its session path');
  Inc(ReferenceStart, Length(SessionReferencePrefix));
  ReferenceEnd := Pos(')', ARun.Stdout, ReferenceStart);
  if ReferenceEnd = 0 then Fail('test run reported an invalid session path');
  SessionReference := Copy(ARun.Stdout, ReferenceStart,
    ReferenceEnd - ReferenceStart);
  LogDirectory := FScratch + '/' + SessionReference + '/logs';
  if not DirectoryExists(LogDirectory) then
    Fail('test run session log directory does not exist');
  if FindFirst(IncludeTrailingPathDelimiter(LogDirectory) + '*.log',
    faAnyFile, LogSearch) <> 0 then
    Fail('test run session contains no compiler logs');
  try
    repeat
      if (LogSearch.Attr and faDirectory) = 0 then
      begin
        LogPath := IncludeTrailingPathDelimiter(LogDirectory) + LogSearch.Name;
        LogContent := ReadBinaryFile(LogPath);
        Inc(Result, OccurrenceCount(ANeedle, LogContent));
        LogLines := TStringList.Create;
        try
          LogLines.Text := LogContent;
          for LineIndex := 0 to LogLines.Count - 1 do
            if Pos(ANeedle, LogLines[LineIndex]) > 0 then
            begin
              if AMatchingLines <> '' then AMatchingLines :=
                AMatchingLines + ' | ';
              AMatchingLines := AMatchingLines + LogSearch.Name + ': '
                + LogLines[LineIndex];
            end;
        finally
          LogLines.Free;
        end;
      end;
    until FindNext(LogSearch) <> 0;
  finally
    FindClose(LogSearch);
  end;
end;

function TTestScheduling.SessionCacheDecisionDiagnostics(
  const ARun: TLwptResult): string;
var
  MatchingLines: string;

  procedure AppendDecision(const ANeedle: string);
  begin
    SessionLogOccurrenceCount(ARun, ANeedle, MatchingLines);
    if MatchingLines = '' then Exit;
    if Result <> '' then Result := Result + ' | ';
    Result := Result + MatchingLines;
  end;

begin
  Result := '';
  AppendDecision('cache hit: sha256:');
  AppendDecision('cache wait hit: sha256:');
  AppendDecision('cache takeover hit: sha256:');
  AppendDecision('cache miss:');
  AppendDecision('cache corruption:');
  AppendDecision('cache bypass:');
  AppendDecision('cache stored:');
  AppendDecision('cache store skipped:');
end;

procedure TTestScheduling.AssertPreparedFixturesUsed(const ARun: TLwptResult;
  const AExpectedCount: Integer);
var
  CacheBypassCount, CacheCorruptionCount, CacheHitCount, CacheMissCount,
    CacheStoreCount, CacheTakeoverHitCount, CacheWaitHitCount,
    StoreSkippedCount: Integer;
  CacheBypassLines, CacheCorruptionLines, CacheHitLines, CacheMissLines,
    CacheStoreLines, CacheTakeoverHitLines, CacheWaitHitLines,
    DiagnosticLines, DiagnosticSuffix, StoreSkippedLines: string;
begin
  CacheHitCount := SessionLogOccurrenceCount(ARun, 'cache hit: sha256:',
    CacheHitLines);
  CacheWaitHitCount := SessionLogOccurrenceCount(ARun,
    'cache wait hit: sha256:', CacheWaitHitLines);
  CacheTakeoverHitCount := SessionLogOccurrenceCount(ARun,
    'cache takeover hit: sha256:', CacheTakeoverHitLines);
  CacheMissCount := SessionLogOccurrenceCount(ARun, 'cache miss:',
    CacheMissLines);
  CacheCorruptionCount := SessionLogOccurrenceCount(ARun,
    'cache corruption:', CacheCorruptionLines);
  CacheBypassCount := SessionLogOccurrenceCount(ARun, 'cache bypass:',
    CacheBypassLines);
  CacheStoreCount := SessionLogOccurrenceCount(ARun, 'cache stored:',
    CacheStoreLines);
  StoreSkippedCount := SessionLogOccurrenceCount(ARun,
    'cache store skipped:', StoreSkippedLines);
  DiagnosticLines := SessionCacheDecisionDiagnostics(ARun);
  DiagnosticSuffix := '';
  if FPreparedCacheDiagnostics <> '' then
    DiagnosticSuffix := '; setup diagnostics: '
      + FPreparedCacheDiagnostics;
  if DiagnosticLines <> '' then
    DiagnosticSuffix := DiagnosticSuffix + '; behavior diagnostics: '
      + DiagnosticLines;
  if (CacheHitCount <> AExpectedCount) or (CacheWaitHitCount <> 0)
     or (CacheTakeoverHitCount <> 0) or (CacheMissCount <> 0)
     or (CacheCorruptionCount <> 0) or (CacheBypassCount <> 0)
     or (CacheStoreCount <> 0) or (StoreSkippedCount <> 0) then
    Fail('behavior run cache proof failed: direct hits '
      + IntToStr(CacheHitCount) + '/' + IntToStr(AExpectedCount)
      + ', wait hits ' + IntToStr(CacheWaitHitCount) + ', takeover hits '
      + IntToStr(CacheTakeoverHitCount) + ', misses '
      + IntToStr(CacheMissCount) + ', corruptions '
      + IntToStr(CacheCorruptionCount) + ', bypasses '
      + IntToStr(CacheBypassCount) + ', stores '
      + IntToStr(CacheStoreCount) + ', store skips '
      + IntToStr(StoreSkippedCount) + DiagnosticSuffix);
end;

procedure TTestScheduling.TestCacheUnavailableDiagnosticIsBoundedSingleLine;
var
  Diagnostic, ErrorMessage, LogDirectory: string;
  Raised: Boolean;
  RunResult: TLwptResult;
begin
  Diagnostic := CacheUnavailableDiagnostic('EProbe',
    'first'#13#10'second'#9'third'#0'fourth');
  Expect<string>(Diagnostic).ToBe(
    'cache bypass: unavailable (EProbe: first  second third fourth)');
  Diagnostic := CacheUnavailableDiagnostic(StringOfChar('C', 80),
    StringOfChar('m', 300));
  Expect<string>(Diagnostic).ToBe('cache bypass: unavailable ('
    + StringOfChar('C', 61) + '...: ' + StringOfChar('m', 253) + '...)');

  LogDirectory := FScratch + '/.lwpt/sessions/s-diagnostic/logs';
  ForceDirectories(LogDirectory);
  WriteTextFile(LogDirectory + '/fixture.log',
    'cache bypass: unavailable (EProbe: rendered detail)' + LineEnding);
  RunResult := Default(TLwptResult);
  RunResult.Stdout := 'test session: s-diagnostic '
    + '(.lwpt/sessions/s-diagnostic)' + LineEnding;
  Raised := False;
  ErrorMessage := '';
  try
    AssertPreparedFixturesUsed(RunResult, 0);
  except
    on E: ETestAssertionError do
    begin
      Raised := True;
      ErrorMessage := E.Message;
    end;
  end;
  Expect<Boolean>(Raised).ToBe(True);
  Expect<Boolean>(Pos('diagnostics: fixture.log: cache bypass: unavailable '
    + '(EProbe: rendered detail)', ErrorMessage) > 0).ToBe(True);
end;

procedure TTestScheduling.TestDiagnosticLinesNeutralizeEightBitControls;
begin
  { A raw C1 byte is invalid UTF-8; an encoded C1 code point is valid UTF-8
    but still a terminal control. Both become '?', while ordinary multi-byte
    characters survive intact. }
  Expect<string>(BoundedSingleLine('a'#$9B'2J'#$C2#$9B'H'#$C3#$A9'z', 50))
    .ToBe('a?2J?H'#$C3#$A9'z');
  Expect<string>(BoundedSingleLine('x'#$C0#$AF'y'#$FF, 50)).ToBe('x??y?');
  Expect<string>(BoundedSingleLine('q'#$E2#$82, 50)).ToBe('q??');
  Expect<string>(BoundedSingleLine('tab'#9'nul'#0'del'#127, 50))
    .ToBe('tab nul del ');
end;

procedure TTestScheduling.TestDiagnosticLinesTruncateWholeCharactersWithinLimit;
var
  Line: string;
begin
  { 199 ASCII characters plus one two-byte character is exactly 200
    characters, so it is not truncated even though it is 201 bytes. }
  Line := StringOfChar('a', 199) + #$C3#$A9;
  Expect<string>(BoundedSingleLine(Line, 200)).ToBe(Line);
  Expect<string>(BoundedSingleLine(Line + 'b', 200))
    .ToBe(StringOfChar('a', 197) + '...');
  Expect<string>(BoundedSingleLine(StringOfChar('a', 196) + #$C3#$A9
    + StringOfChar('b', 10), 200))
    .ToBe(StringOfChar('a', 196) + #$C3#$A9 + '...');
  Expect<Integer>(Length(BoundedSingleLine(StringOfChar('x', 300), 200)))
    .ToBe(200);
end;

procedure TTestScheduling.TestOutputTailKeepsLastTenNonBlankLines;
var
  i: Integer;
  Output, Expected: string;
begin
  Output := 'root cause' + LineEnding;
  for i := 1 to 10 do Output := Output + '   ' + LineEnding;
  Output := Output + 'final message' + LineEnding + LineEnding;
  Expect<string>(TestOutputTail(Output)).ToBe(LineEnding + '    root cause'
    + LineEnding + '    final message');

  Output := '';
  Expected := '';
  for i := 1 to 12 do
  begin
    Output := Output + 'line ' + IntToStr(i) + LineEnding + LineEnding;
    if i > 2 then
      Expected := Expected + LineEnding + '    line ' + IntToStr(i);
  end;
  Expect<string>(TestOutputTail(Output)).ToBe(Expected);
end;

procedure TTestScheduling.TestPreparedCacheFailureReportsSourceDecisions;
var
  ErrorMessage, LogDirectory, SetupLogDirectory: string;
  Raised: Boolean;
  RunResult, SetupResult: TLwptResult;
begin
  SetupLogDirectory := FScratch + '/.lwpt/sessions/s-setup/logs';
  ForceDirectories(SetupLogDirectory);
  WriteTextFile(SetupLogDirectory + '/tests_A.Prepared.Test.pas.log',
    'cache miss: no-result: sha256:' + StringOfChar('c', 64) + LineEnding
    + 'cache stored: sha256:' + StringOfChar('c', 64) + LineEnding);
  WriteTextFile(SetupLogDirectory + '/tests_B.Prepared.Test.pas.log',
    'cache miss: no-result: sha256:' + StringOfChar('d', 64) + LineEnding
    + 'cache store skipped: inputs changed during compilation' + LineEnding);
  SetupResult := Default(TLwptResult);
  SetupResult.Stdout := 'test session: s-setup '
    + '(.lwpt/sessions/s-setup)' + LineEnding;
  FPreparedCacheDiagnostics :=
    SessionCacheDecisionDiagnostics(SetupResult);

  LogDirectory := FScratch + '/.lwpt/sessions/s-prepared/logs';
  ForceDirectories(LogDirectory);
  WriteTextFile(LogDirectory + '/tests_A.Prepared.Test.pas.log',
    'cache hit: sha256:' + StringOfChar('a', 64) + LineEnding);
  WriteTextFile(LogDirectory + '/tests_B.Prepared.Test.pas.log',
    'cache corruption: artifact-set-invalid: destination-exists: sha256:'
    + StringOfChar('b', 64) + LineEnding
    + 'cache stored: sha256:' + StringOfChar('b', 64) + LineEnding);
  RunResult := Default(TLwptResult);
  RunResult.Stdout := 'test session: s-prepared '
    + '(.lwpt/sessions/s-prepared)' + LineEnding;
  Raised := False;
  ErrorMessage := '';
  try
    AssertPreparedFixturesUsed(RunResult, 2);
  except
    on E: ETestAssertionError do
    begin
      Raised := True;
      ErrorMessage := E.Message;
    end;
  end;
  Expect<Boolean>(Raised).ToBe(True);
  Expect<Boolean>(Pos('setup diagnostics:', ErrorMessage) > 0).ToBe(True);
  Expect<Boolean>(Pos('tests_A.Prepared.Test.pas.log: cache miss: '
    + 'no-result: sha256:'
    + StringOfChar('c', 64), ErrorMessage) > 0).ToBe(True);
  Expect<Boolean>(Pos('tests_B.Prepared.Test.pas.log: cache store skipped: '
    + 'inputs changed during compilation', ErrorMessage) > 0).ToBe(True);
  Expect<Boolean>(Pos('behavior diagnostics:', ErrorMessage) > 0).ToBe(True);
  Expect<Boolean>(Pos('tests_A.Prepared.Test.pas.log: cache hit: '
    + 'sha256:' + StringOfChar('a', 64), ErrorMessage) > 0).ToBe(True);
  Expect<Boolean>(Pos('tests_B.Prepared.Test.pas.log: cache corruption: '
    + 'artifact-set-invalid: destination-exists: sha256:'
    + StringOfChar('b', 64), ErrorMessage) > 0).ToBe(True);
  Expect<Boolean>(Pos('tests_B.Prepared.Test.pas.log: cache stored: sha256:'
    + StringOfChar('b', 64), ErrorMessage) > 0).ToBe(True);
end;

function TTestScheduling.RunTests(const AArgs: array of string): TLwptResult;
begin
  Result := RunTestsWithDiagnostics(AArgs, 0);
end;

function TTestScheduling.RunTestsWithDiagnostics(
  const AArgs: array of string;
  const AHeartbeatMilliseconds: Integer;
  const ATimeoutMilliseconds: QWord): TLwptResult;
var
  Args, Environment: array of string;
  ArgumentIndex: Integer;
begin
  SetLength(Args, Length(AArgs) + 1);
  Args[0] := 'test';
  for ArgumentIndex := 0 to High(AArgs) do
    Args[ArgumentIndex + 1] := AArgs[ArgumentIndex];
  if AHeartbeatMilliseconds > 0 then SetLength(Environment, 7)
  else SetLength(Environment, 6);
  Environment[0] := WORKER_LEASE_TOKEN_ENV + '=';
  Environment[1] := WORKER_STATE_DIR_ENV + '='
    + FScratch + '/worker-state';
  Environment[2] := WORKER_BUDGET_ENV + '=2';
  Environment[3] := CACHE_DIR_ENV + '='
    + FScratch + '/shared-cache';
  Environment[4] := CACHE_MAX_BYTES_ENV + '='
    + IntToStr(DEFAULT_CACHE_MAX_BYTES);
  Environment[5] := TEST_TIMING_ENV + '=';
  if AHeartbeatMilliseconds > 0 then
  begin
    Environment[5] := TEST_TIMING_ENV + '=1';
    Environment[6] := ObservabilityHeartbeatIntervalEnvironment + '='
      + IntToStr(AHeartbeatMilliseconds);
  end;
  Result := RunLwpt(Args, FScratch, Environment, ATimeoutMilliseconds);
end;

function TTestScheduling.RunTestsWithCompilerProxy(
  const AArgs: array of string; const AProxyMode,
  APIDFile: string; const ABudget: Integer): TLwptResult;
var
  Args, Environment: array of string;
  ArgumentIndex: Integer;
begin
  SetLength(Args, Length(AArgs) + 1);
  Args[0] := 'test';
  for ArgumentIndex := 0 to High(AArgs) do
    Args[ArgumentIndex + 1] := AArgs[ArgumentIndex];
  SetLength(Environment, 6);
  Environment[0] := WORKER_LEASE_TOKEN_ENV + '=';
  Environment[1] := WORKER_STATE_DIR_ENV + '='
    + FScratch + '/worker-state';
  Environment[2] := WORKER_BUDGET_ENV + '=' + IntToStr(ABudget);
  Environment[3] := CompilerExecutableEnvironment + '='
    + ExpandFileName(ParamStr(0));
  Environment[4] := ProcessTreeProxyModeEnvironment + '=' + AProxyMode;
  Environment[5] := ProcessTreeProxyPIDFileEnvironment + '=' + APIDFile;
  Result := RunLwpt(Args, FScratch, Environment);
end;

procedure TTestScheduling.CheckProgramTiming(const AOutput, APath: string;
  const AExpected: TExpectedTiming);
var
  Lines, Fields: TStringList;
  Line: string;
  Compiler, Execution, Total: QWord;
  Matches: Integer;
begin
  Lines := TStringList.Create;
  Fields := TStringList.Create;
  try
    Lines.Text := SlashNorm(AOutput);
    Fields.StrictDelimiter := True;
    Fields.Delimiter := ' ';
    Matches := 0;
    for Line in Lines do
    begin
      if Pos('TIMING test ', Line) <> 1 then Continue;
      Fields.DelimitedText := Line;
      if Fields[Fields.Count - 1] <> APath then Continue;
      Inc(Matches);
      Compiler := StrToQWord(Fields.Values['compiler_ms']);
      Execution := StrToQWord(Fields.Values['execute_ms']);
      Total := Compiler + Execution + StrToQWord(Fields.Values['worker_ms'])
        + StrToQWord(Fields.Values['unit_wait_ms']);
      if (Compiler = 0) <> (AExpected = etCachedRun) then
        Fail('unexpected compiler time in ' + Line);
      if (Execution = 0) <> (AExpected = etCompileFailure) then
        Fail('unexpected execution time in ' + Line);
      if Total > StrToQWord(Fields.Values['elapsed_ms']) then
        Fail('phase times exceed elapsed time in ' + Line);
    end;
    Expect<Integer>(Matches).ToBe(1);
  finally
    Fields.Free;
    Lines.Free;
  end;
end;

procedure TTestScheduling.TestSilentJobEmitsHeartbeatAndProgress;
var
  RunResult: TLwptResult;
begin
  ResetProject(0);
  WriteTextFile(FScratch + '/tests/A.Silent.Test.pas',
      'program SilentFixture;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses SysUtils;'#10
    + 'begin Sleep(' + IntToStr(TestHeartbeatJobDurationMilliseconds)
    + ') end.'#10);
  WriteTextFile(FScratch + '/tests/e2e/B.Selected.Test.pas',
      'program SelectedFixture;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses SysUtils;'#10
    + 'begin'#10
    + '  if GetEnvironmentVariable(' + PascalString(TEST_INVENTORY_ENVIRONMENT)
    + ') <> '''' then'#10
    + '    WriteLn(' + PascalString(TEST_INVENTORY_PREFIX + '1'#9'1') + ');'#10
    + 'end.'#10);
  RunResult := RunTestsWithDiagnostics([], TestHeartbeatIntervalMilliseconds);
  DumpRunFailure('silent heartbeat run', RunResult, 0);
  Expect<Integer>(RunResult.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('test session: ', RunResult.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('(.lwpt/sessions/', RunResult.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('discovered 2 test file(s)', RunResult.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('effective workers: 2', RunResult.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('START tests/A.Silent.Test.pas',
    SlashNorm(RunResult.Stdout)) > 0).ToBe(True);
  Expect<Integer>(OccurrenceCount('TIMING test worker_ms=',
    RunResult.Stdout)).ToBe(2);
  CheckProgramTiming(RunResult.Stdout, 'tests/A.Silent.Test.pas', etColdRun);
  Expect<Boolean>(Pos('HEARTBEAT test elapsed ', RunResult.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('active: tests/A.Silent.Test.pas',
    SlashNorm(RunResult.Stdout)) > 0).ToBe(True);
  Expect<Boolean>(Pos('PASS tests/A.Silent.Test.pas',
    SlashNorm(RunResult.Stdout)) > 0).ToBe(True);
  Expect<Boolean>(Pos('PASS tests/e2e/B.Selected.Test.pas',
    SlashNorm(RunResult.Stdout)) > 0).ToBe(True);
  Expect<Boolean>(Pos('summary: 2 passed, 0 failed, 0 did not compile, '
    + '0 cancelled; elapsed ', RunResult.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos(' ms', RunResult.Stdout) > 0).ToBe(True);

  { A warm cache hit skips compilation and unit waits, while --inventory
    suppresses timing lines so its JSON output stays clean. }
  RunResult := RunTestsWithDiagnostics(['tests/e2e/B.Selected.Test.pas'],
    TestHeartbeatIntervalMilliseconds);
  DumpRunFailure('cached timing run', RunResult, 0);
  Expect<Integer>(RunResult.ExitCode).ToBe(0);
  Expect<Integer>(OccurrenceCount('TIMING test worker_ms=',
    RunResult.Stdout)).ToBe(1);
  Expect<Integer>(OccurrenceCount(' unit_wait_ms=0 compiler_ms=0 execute_ms=',
    RunResult.Stdout)).ToBe(1);

  RunResult := RunTestsWithDiagnostics(['--inventory',
    'tests/e2e/B.Selected.Test.pas'], TestHeartbeatIntervalMilliseconds);
  DumpRunFailure('inventory suppresses timings', RunResult, 0);
  Expect<Integer>(RunResult.ExitCode).ToBe(0);
  Expect<Integer>(OccurrenceCount('TIMING test ', RunResult.Stdout)).ToBe(0);
  Expect<Boolean>(Pos('{"schema":"', Trim(RunResult.Stdout)) = 1).ToBe(True);
end;

procedure TTestScheduling.TestFailureReplaysAndPreservesIsolatedLog;
var
  RunResult: TLwptResult;
  SessionSearch, LogSearch: TSearchRec;
  LogPath: string;
begin
  ResetProject(0);
  WriteTextFile(FScratch + '/tests/A.Fail.Test.pas',
      'program FailingFixture;'#10
    + '{$mode delphi}{$H+}'#10
    + 'begin Write(''failure-detail-41''); Halt(7) end.'#10);
  RunResult := RunTests([]);
  Expect<Integer>(RunResult.ExitCode).ToBe(1);
  Expect<Integer>(OccurrenceCount('TIMING test ', RunResult.Stdout)).ToBe(0);
  Expect<Boolean>(Pos('FAIL tests/A.Fail.Test.pas (exit 7;',
    SlashNorm(RunResult.Stdout)) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('failure-detail-41', SlashNorm(RunResult.Stdout))
    > Pos('FAIL tests/A.Fail.Test.pas', SlashNorm(RunResult.Stdout)))
    .ToBe(True);
  LogPath := '';
  if FindFirst(FScratch + '/.lwpt/sessions/s-*', faDirectory,
    SessionSearch) = 0 then
  try
    repeat
      if (SessionSearch.Attr and faDirectory) = 0 then Continue;
      if FindFirst(FScratch + '/.lwpt/sessions/' + SessionSearch.Name
        + '/logs/*.log', faAnyFile, LogSearch) = 0 then
      try
        LogPath := FScratch + '/.lwpt/sessions/' + SessionSearch.Name
          + '/logs/' + LogSearch.Name;
      finally
        FindClose(LogSearch);
      end;
    until (LogPath <> '') or (FindNext(SessionSearch) <> 0);
  finally
    FindClose(SessionSearch);
  end;
  Expect<Boolean>(LogPath <> '').ToBe(True);
  Expect<Boolean>(Pos('failure-detail-41', ReadBinaryFile(LogPath)) > 0)
    .ToBe(True);

  RunResult := RunTestsWithDiagnostics([], TestHeartbeatIntervalMilliseconds);
  Expect<Integer>(RunResult.ExitCode).ToBe(1);
  Expect<Integer>(OccurrenceCount('TIMING test worker_ms=',
    RunResult.Stdout)).ToBe(1);
  Expect<Integer>(OccurrenceCount(' unit_wait_ms=0 compiler_ms=0 execute_ms=',
    RunResult.Stdout)).ToBe(1);
end;

procedure TTestScheduling.TestVerboseSuccessLogsNeverInterleave;
var
  RunResult: TLwptResult;
begin
  ResetProject(0);
  WriteTextFile(FScratch + '/tests/A.Output.Test.pas',
      'program OutputA;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses SysUtils;'#10
    + 'begin Write(''alpha-1|''); Flush(Output); Sleep(120); '
    + 'Write(''alpha-2|'') end.'#10);
  WriteTextFile(FScratch + '/tests/B.Output.Test.pas',
      'program OutputB;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses SysUtils;'#10
    + 'begin Write(''beta-1|''); Flush(Output); Sleep(80); '
    + 'Write(''beta-2|'') end.'#10);
  RunResult := RunTests([]);
  DumpRunFailure('quiet output run', RunResult, 0);
  Expect<Integer>(RunResult.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('alpha-1|', RunResult.Stdout) = 0).ToBe(True);
  Expect<Boolean>(Pos('beta-1|', RunResult.Stdout) = 0).ToBe(True);
  Expect<Boolean>(Pos('HEARTBEAT ', RunResult.Stdout) = 0).ToBe(True);

  ResetProject(0);
  WriteTextFile(FScratch + '/tests/A.Output.Test.pas',
      'program OutputA;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses SysUtils;'#10
    + 'begin Write(''alpha-1|''); Flush(Output); Sleep(120); '
    + 'Write(''alpha-2|'') end.'#10);
  WriteTextFile(FScratch + '/tests/B.Output.Test.pas',
      'program OutputB;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses SysUtils;'#10
    + 'begin Write(''beta-1|''); Flush(Output); Sleep(80); '
    + 'Write(''beta-2|'') end.'#10);
  RunResult := RunTests(['--verbose']);
  DumpRunFailure('verbose output run', RunResult, 0);
  Expect<Integer>(RunResult.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('alpha-1|alpha-2|', RunResult.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('beta-1|beta-2|', RunResult.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('summary: 2 passed, 0 failed, 0 did not compile, '
    + '0 cancelled; elapsed ', RunResult.Stdout) > 0).ToBe(True);
end;

procedure TTestScheduling.TestDefaultJobsOverlap;
var
  CommandResult: TLwptResult;
begin
  ResetProject(0);
  WriteOverlapProgram('A.First.Test.pas', 'first-started', 'second-started');
  WriteOverlapProgram('B.Second.Test.pas', 'second-started', 'first-started');
  PrepareTestFixtures(['tests/A.First.Test.pas',
    'tests/B.Second.Test.pas'], ['first-started', 'second-started']);
  { The original marker exchange remains the behavior-specific overlap
    contract after the parent-owned compilation phase. }
  CommandResult := RunTests([]);
  DumpRunFailure('default overlap run', CommandResult, 0);
  AssertPreparedFixturesUsed(CommandResult, 2);
  Expect<Integer>(CommandResult.ExitCode).ToBe(0);
  Expect<Boolean>(FileExists(FScratch
    + '/control/first-started-ready')).ToBe(True);
  Expect<Boolean>(FileExists(FScratch
    + '/control/second-started-ready')).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/control/first-started')).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/control/second-started')).ToBe(True);
end;

procedure TTestScheduling.TestJobsOneRunsInSourceOrder;
var
  CommandResult: TLwptResult;
  Lines: TStringList;
begin
  ResetProject(0);
  WriteTextFile(FScratch + '/tests/A.First.Test.pas',
      'program FirstFixture;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses Classes, SysUtils;'#10
    + 'var Lines: TStringList;'#10
    + 'begin'#10
    + '  Lines := TStringList.Create;'#10
    + '  try'#10
    + '    Lines.Add(''first'');'#10
    + '    Lines.SaveToFile('
    + PascalString(FScratch + '/control/order') + ');'#10
    + '  finally Lines.Free end;'#10
    + 'end.'#10);
  WriteTextFile(FScratch + '/tests/B.Second.Test.pas',
      'program SecondFixture;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses Classes, SysUtils;'#10
    + 'var Lines: TStringList;'#10
    + 'begin'#10
    + '  Lines := TStringList.Create;'#10
    + '  try'#10
    + '    Lines.LoadFromFile('
    + PascalString(FScratch + '/control/order') + ');'#10
    + '    Lines.Add(''second'');'#10
    + '    Lines.SaveToFile('
    + PascalString(FScratch + '/control/order') + ');'#10
    + '  finally Lines.Free end;'#10
    + 'end.'#10);
  CommandResult := RunTests(['--jobs=1', '--priority', 'tests/B.Second.Test.pas']);
  DumpRunFailure('jobs=1 sequential run', CommandResult, 0);
  Expect<Integer>(CommandResult.ExitCode).ToBe(0);
  Lines := TStringList.Create;
  try
    Lines.LoadFromFile(FScratch + '/control/order');
    Expect<Integer>(Lines.Count).ToBe(2);
    Expect<string>(Lines[0]).ToBe('first');
    Expect<string>(Lines[1]).ToBe('second');
  finally
    Lines.Free;
  end;
end;

type
  TUnitWorker = class(TThread)
  public
    Group: TLWPTUnitGroup;
    Required: LWPT.Core.TStringArray;
    Producer: Boolean;
    procedure Execute; override;
  end;

procedure TUnitWorker.Execute;
var
  Name: string;
begin
  Producer := Group.Acquire(Required);
  if not Producer then Exit;
  try
    for Name in Required do Group.AddReadyForTesting(Name);
  finally
    Group.Release;
  end;
end;

procedure TTestScheduling.TestUnitHandoff;

  procedure CheckHandoff(const AStopSharing: Boolean);
  var
    Group: TLWPTUnitGroup;
    Workers: array[0..2] of TUnitWorker;
    I: Integer;
    Started: QWord;
  begin
    Group := TLWPTUnitGroup.Create;
    for I := 0 to High(Workers) do Workers[I] := nil;
    try
      Expect<Boolean>(Group.Acquire(['Common'])).ToBe(True);
      try
        for I := 0 to High(Workers) do
        begin
          Workers[I] := TUnitWorker.Create(True);
          Workers[I].Group := Group;
          case I of
            0: Workers[I].Required := ['Common', 'Bridge'];
            1: Workers[I].Required := ['Common', 'Extra'];
            2: Workers[I].Required := ['Common', 'Bridge', 'Leaf'];
          end;
          Workers[I].Start;
        end;
        Started := GetTickCount64;
        while (Group.WaitingForTesting < Length(Workers))
          and (GetTickCount64 - Started < 10000) do Sleep(1);
        Expect<Integer>(Group.WaitingForTesting).ToBe(Length(Workers));
        Group.AddReadyForTesting('Common');
      finally
        Group.Release(AStopSharing);
      end;
      Started := GetTickCount64;
      for I := 0 to High(Workers) do
      begin
        while not Workers[I].Finished and (GetTickCount64 - Started < 10000) do Sleep(1);
        if not Workers[I].Finished then
        begin
          { Free would wait indefinitely on the broken handoff. }
          WriteLn(StdErr, 'Timed out waiting for unit handoff to worker ', I);
          Halt(1);
        end;
        Workers[I].WaitFor;
      end;
      for I := 0 to High(Workers) do
      begin
        Expect<Boolean>(Workers[I].FatalException = nil).ToBe(True);
        Expect<Boolean>(Workers[I].Producer).ToBe((I = 2) and not AStopSharing);
      end;
      if AStopSharing then Expect<Boolean>(Group.Acquire(['Later'])).ToBe(False);
      Expect<Integer>(Group.WaitingForTesting).ToBe(0);
    finally
      for I := 0 to High(Workers) do Workers[I].Free;
      Group.Free;
    end;
  end;

begin
  CheckHandoff(False);
  CheckHandoff(True);
end;

procedure TTestScheduling.TestHeartbeatShutdown;
var
  Heartbeat: TLWPTHeartbeat;
  Touches: TStringList;
  Started: QWord;
begin
  { A 30 second interval leaves plenty of margin for a busy worker.
    Destruction must signal the thread even before its first touch. }
  Touches := TStringList.Create;
  try
    Touches.Add('initial');
    Heartbeat := TLWPTHeartbeat.Create(90, Touches.Clear);
    Sleep(20);
    Started := GetTickCount64;
    Heartbeat.Free;
    Expect<Boolean>(GetTickCount64 - Started < 10000).ToBe(True);
    Expect<Integer>(Touches.Count).ToBe(1);
  finally
    Touches.Free;
  end;
end;

procedure TTestScheduling.TestUnitCompiles;
var
  Available: TStringList;
  Turns: TLWPTUnitTurns;
  Requests: array of LWPT.Core.TStringArray;
begin
  Available := TStringList.Create;
  try
    SetLength(Requests, 4);
    Requests[0] := ['Common', 'Bridge'];
    Requests[1] := ['Common', 'Independent'];
    Requests[2] := ['Common', 'Bridge', 'Leaf'];
    Requests[3] := ['Common'];
    { A failed first producer left no checked units. Try the widest
      request before any followers consume a bundle. }
    Turns := PlanUnitCompiles(Available, Requests);
    Expect<Boolean>(Turns[2] = utProduce).ToBe(True);
    Expect<Boolean>(Turns[0] = utWait).ToBe(True);
    Expect<Boolean>(Turns[1] = utWait).ToBe(True);
    Expect<Boolean>(Turns[3] = utWait).ToBe(True);
    Available.Add('Common');
    Turns := PlanUnitCompiles(Available, Requests);
    Expect<Boolean>(Turns[2] = utProduce).ToBe(True);
    Expect<Boolean>(Turns[0] = utWait).ToBe(True);
    Expect<Boolean>(Turns[1] = utPrivate).ToBe(True);
    Expect<Boolean>(Turns[3] = utPrivate).ToBe(True);
    Available.Add('Bridge');
    Available.Add('Leaf');
    Turns := PlanUnitCompiles(Available, Requests);
    Expect<Boolean>(Turns[0] = utPrivate).ToBe(True);
    Expect<Boolean>(Turns[1] = utProduce).ToBe(True);
    Expect<Boolean>(Turns[2] = utPrivate).ToBe(True);
    Available.Add('Independent');
    Requests[3] := nil;
    Turns := PlanUnitCompiles(Available, Requests);
    Expect<Boolean>(Turns[3] = utProduce).ToBe(True);
  finally
    Available.Free;
  end;
end;

procedure TTestScheduling.TestPriorityOrder;
var
  CommandResult: TLwptResult;
  Report: string;
  A, B, C, D: Integer;
  Hints: TStringList;
  Order: TLWPTTestClaimOrder;

  procedure CheckPriority(const AName: string; const AExpected: Integer);
  begin
    WriteTextFile(FScratch + '/tests/' + AName,
        'program CheckPriority;'#10
      + 'uses SysUtils;'#10
      + 'begin if not FileExists(' + PascalString(FScratch + '/control/c')
      + ') and not FileExists(' + PascalString(FScratch + '/control/d')
      + ') then Halt(9); Halt(' + IntToStr(AExpected) + ') end.'#10);
  end;

begin
  Hints := TStringList.Create;
  try
    Hints.Add('D');
    Hints.Add('C');
    Hints.Add('D');
    Hints.Add('Absent');
    Order := TestClaimOrder(['A', 'B', 'C', 'D'], Hints);
    Expect<Integer>(Length(Order)).ToBe(4);
    Expect<Integer>(Order[0]).ToBe(3);
    Expect<Integer>(Order[1]).ToBe(2);
    Expect<Integer>(Order[2]).ToBe(0);
    Expect<Integer>(Order[3]).ToBe(1);
  finally
    Hints.Free;
  end;
  ResetProject(0);
  { Both ordinary jobs check. If no hints reach the queue, the first
    of A or B to finish must report the unexpected exit code 9. }
  CheckPriority('A.Check.Test.pas', 0);
  CheckPriority('B.Fail.Test.pas', 7);
  WriteMarkerProgram('C.First.Test.pas', 'c', 0);
  WriteMarkerProgram('D.Next.Test.pas', 'd', 0);
  WriteTextFile(FScratch + '/other/Unselected.Test.pas', 'program Unselected; begin Halt(2) end.');
  CommandResult := RunTests(['tests', '--jobs=2', '--bail=0', '--report', 'build/order.json',
    '--priority', 'tests/D.Next.Test.pas', '--priority', 'tests/C.First.Test.pas',
    '--priority', 'tests/D.Next.Test.pas', '--priority', 'tests/Absent.Test.pas',
    '--priority', 'other/Unselected.Test.pas']);
  DumpRunFailure('priority queue', CommandResult, 1);
  Expect<Integer>(CommandResult.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('3 passed, 1 failed', CommandResult.Stdout) > 0).ToBe(True);
  Report := ReadBinaryFile(FScratch + '/build/order.json');
  A := Pos('"path":"tests/A.Check.Test.pas"', Report);
  B := Pos('"path":"tests/B.Fail.Test.pas","status":"run-failed","exitCode":7,', Report);
  C := Pos('"path":"tests/C.First.Test.pas"', Report);
  D := Pos('"path":"tests/D.Next.Test.pas"', Report);
  Expect<Boolean>((A > 0) and (A < B) and (B < C) and (C < D)).ToBe(True);
  Expect<Boolean>(Pos('"failedPaths":["tests/B.Fail.Test.pas"]', Report) > 0).ToBe(True);
  Expect<Integer>(Pos('Absent.Test.pas', Report)).ToBe(0);
  Expect<Integer>(Pos('Unselected.Test.pas', Report)).ToBe(0);
end;

procedure TTestScheduling.TestPriorityBail;
var
  Run: TLwptResult;
begin
  ResetProject(1);
  WriteMarkerProgram('A.Fail.Test.pas', 'a', 1);
  WriteMarkerProgram('B.Fail.Test.pas', 'b', 1);
  WriteMarkerProgram('C.Pending.Test.pas', 'pending', 0);
  Run := RunTests(['--jobs=2', '--priority', 'tests/C.Pending.Test.pas']);
  DumpRunFailure('priority with bail', Run, 1);
  Expect<Integer>(Run.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('Fail.Test.pas ... FAIL (exit 1)', Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('C.Pending.Test.pas ... cancelled', Run.Stdout) > 0).ToBe(True);
  Expect<Integer>(Pos('START tests/C.Pending.Test.pas', SlashNorm(Run.Stdout))).ToBe(0);
  Expect<Boolean>(FileExists(FScratch + '/control/pending')).ToBe(False);
end;

procedure TTestScheduling.TestBailZeroOverridesManifestAndRunsAll;
var
  CommandResult: TLwptResult;
begin
  ResetProject(1);
  WriteMarkerProgram('A.Fail.Test.pas', 'failed-ran', 1);
  WriteMarkerProgram('B.Pass.Test.pas', 'pass-ran', 0);
  CommandResult := RunTests(['--jobs=1', '--bail=0']);
  Expect<Integer>(CommandResult.ExitCode).ToBe(1);
  Expect<Boolean>(FileExists(FScratch + '/control/failed-ran')).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/control/pass-ran')).ToBe(True);
  Expect<Boolean>(Pos('1 passed, 1 failed', CommandResult.Stdout) > 0)
    .ToBe(True);
end;

procedure TTestScheduling.TestCompileFailureCountsTowardBail;
var
  CommandResult: TLwptResult;
begin
  ResetProject(0);
  WriteTextFile(FScratch + '/tests/A.Bad.Test.pas',
    'program BadFixture; begin this is not valid pascal end.'#10);
  WriteMarkerProgram('B.Pending.Test.pas', 'pending-ran', 0);
  CommandResult := RunTestsWithDiagnostics(['--jobs=1', '--bail=1'],
    TestHeartbeatIntervalMilliseconds);
  Expect<Integer>(CommandResult.ExitCode).ToBe(1);
  Expect<Boolean>(FileExists(FScratch + '/control/pending-ran')).ToBe(False);
  Expect<Integer>(OccurrenceCount('TIMING test worker_ms=',
    CommandResult.Stdout)).ToBe(1);
  CheckProgramTiming(CommandResult.Stdout, 'tests/A.Bad.Test.pas',
    etCompileFailure);
  Expect<Boolean>(Pos('A.Bad.Test.pas ... COMPILE FAILED',
    CommandResult.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('B.Pending.Test.pas ... cancelled',
    CommandResult.Stdout) > 0)
    .ToBe(True);
end;

procedure TTestScheduling.TestBailTerminatesActiveAndLeavesPendingUnstarted;
var
  CancellationElapsed, ReturnedAt, SlowStartedAt: QWord;
  CommandResult: TLwptResult;
  SlowStartedAtPath, SlowTestStartedPath: string;
  Started: TDateTime;
  GrandchildPID: Integer;
begin
  ResetProject(0);
  SlowStartedAtPath := FScratch + '/control/slow-started-at';
  SlowTestStartedPath := FScratch + '/control/slow-test-started';
  WriteTextFile(FScratch + '/tests/A.Slow.Test.pas',
      'program SlowFixture;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses Classes, Process, SysUtils;'#10
    + 'var Child: TProcess; PIDFile: TStringList;'#10
    + '  CompleteFile, StartedFile: Text;'#10
    + 'begin'#10
    + '  if (ParamCount = 1) and (ParamStr(1) = ''--grandchild'') then'#10
    + '  begin Sleep(' + IntToStr(LongRunningFixtureMilliseconds)
    + '); Halt(0) end;'#10
    + '  if FileExists('
    + PascalString(FScratch + '/control/' + FixtureSetupModeName) + ') then'#10
    + '  begin'#10
    + '    TFileStream.Create('
    + PascalString(FScratch + '/control/slow' + FixtureSetupReadySuffix)
    + ', fmCreate).Free;'#10
    + '    Halt(0);'#10
    + '  end;'#10
    + '  TFileStream.Create(' + PascalString(SlowTestStartedPath)
    + ', fmCreate).Free;'#10
    + '  Child := TProcess.Create(nil);'#10
    + '  Child.Executable := ParamStr(0);'#10
    + '  Child.Parameters.Add(''--grandchild'');'#10
    + '  Child.Execute;'#10
    + '  PIDFile := TStringList.Create;'#10
    + '  try'#10
    + '    PIDFile.Text := IntToStr(Child.ProcessID);'#10
    + '    PIDFile.SaveToFile('
    + PascalString(FScratch + '/control/grandchild-pid') + ');'#10
    + '  finally PIDFile.Free end;'#10
    + EmitPayloadCompletion('CompleteFile',
      PascalString(FScratch + '/control/grandchild-pid'))
    + '  Assign(StartedFile, ' + PascalString(SlowStartedAtPath) + ');'#10
    + '  Rewrite(StartedFile);'#10
    + '  Write(StartedFile, GetTickCount64);'#10
    + '  Close(StartedFile);'#10
    + EmitPayloadCompletion('CompleteFile', PascalString(SlowStartedAtPath))
    + '  TFileStream.Create('
    + PascalString(FScratch + '/control/slow-started')
    + ', fmCreate).Free;'#10
    + '  Sleep(' + IntToStr(LongRunningFixtureMilliseconds) + ');'#10
    + '  TFileStream.Create('
    + PascalString(FScratch + '/control/slow-completed')
    + ', fmCreate).Free;'#10
    + 'end.'#10);
  WriteTextFile(FScratch + '/tests/B.Fail.Test.pas',
      'program FailFixture;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses Classes, SysUtils;'#10
    + 'var Started: TDateTime;'#10
    + 'begin'#10
    + '  if FileExists('
    + PascalString(FScratch + '/control/' + FixtureSetupModeName) + ') then'#10
    + '  begin'#10
    + '    TFileStream.Create('
    + PascalString(FScratch + '/control/failure' + FixtureSetupReadySuffix)
    + ', fmCreate).Free;'#10
    + '    Halt(0);'#10
    + '  end;'#10
    + '  Started := Now;'#10
    + '  while (not FileExists(' + PascalString(SlowTestStartedPath) + '))'#10
    + '    and ((Now - Started) * ' + IntToStr(SecondsPerDay) + ' < '
    + IntToStr(ProcessStartupCeilingSeconds) + ') do Sleep('
    + IntToStr(ProcessPollMilliseconds) + ');'#10
    + '  if not FileExists(' + PascalString(SlowTestStartedPath)
    + ') then Halt(2);'#10
    + '  Started := Now;'#10
    + '  while (not FileExists('
    + PascalString(FScratch + '/control/slow-started') + '))'#10
    + '    and ((Now - Started) * ' + IntToStr(SecondsPerDay) + ' < '
    + IntToStr(MarkerWaitCeilingSeconds) + ') do Sleep('
    + IntToStr(ProcessPollMilliseconds) + ');'#10
    + '  if not FileExists('
    + PascalString(FScratch + '/control/slow-started') + ') then Halt(3);'#10
    { If the marker already exists, this cached child can exit within one
      clock tick. Give both active programs a measurable execution time. }
    + '  Sleep(' + IntToStr(TestHeartbeatIntervalMilliseconds) + ');'#10
    + '  Halt(1);'#10
    + 'end.'#10);
  WriteMarkerProgram('C.Pending.Test.pas', 'pending-ran', 0);
  PrepareTestFixtures(['tests/A.Slow.Test.pas',
    'tests/B.Fail.Test.pas'], ['slow', 'failure']);
  CommandResult := RunTestsWithDiagnostics(['--jobs=2', '--bail=1'],
    TestHeartbeatIntervalMilliseconds);
  ReturnedAt := GetTickCount64;
  AssertPreparedFixturesUsed(CommandResult, 2);
  Expect<Integer>(CommandResult.ExitCode).ToBe(1);
  Expect<Integer>(OccurrenceCount('TIMING test ', CommandResult.Stdout))
    .ToBe(2);
  CheckProgramTiming(CommandResult.Stdout, 'tests/A.Slow.Test.pas',
    etCachedRun);
  CheckProgramTiming(CommandResult.Stdout, 'tests/B.Fail.Test.pas',
    etCachedRun);
  if not FileExists(SlowTestStartedPath) then
    Fail('slow test did not reach its runtime startup barrier');
  if not PayloadIsReadable(SlowStartedAtPath) then
    Fail('slow test did not record its monotonic readiness time');
  SlowStartedAt := StrToQWord(Trim(ReadPayloadText(SlowStartedAtPath)));
  if ReturnedAt < SlowStartedAt then
    Fail('slow test readiness time followed command return');
  CancellationElapsed := ReturnedAt - SlowStartedAt;
  if CancellationElapsed >=
     QWord(CancellationCompletionCeilingSeconds) * 1000 then
    Fail('active process-tree cancellation took '
      + UIntToStr(CancellationElapsed) + ' ms; ceiling is '
      + IntToStr(CancellationCompletionCeilingSeconds * 1000) + ' ms');
  Expect<Boolean>(FileExists(FScratch + '/control/slow-started')).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/control/slow-completed')).ToBe(False);
  Expect<Boolean>(FileExists(FScratch + '/control/pending-ran')).ToBe(False);
  Expect<Boolean>(PayloadIsReadable(FScratch + '/control/grandchild-pid'))
    .ToBe(True);
  GrandchildPID := StrToInt(Trim(ReadPayloadText(
    FScratch + '/control/grandchild-pid')));
  Started := Now;
  while ProcessIsRunning(GrandchildPID)
    and ((Now - Started) * SecondsPerDay < ProcessExitCeilingSeconds) do
    Sleep(ProcessPollMilliseconds);
  Expect<Boolean>(ProcessIsRunning(GrandchildPID)).ToBe(False);
  Expect<Boolean>(Pos('A.Slow.Test.pas ... cancelled',
    CommandResult.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('B.Fail.Test.pas ... FAIL (exit 1)',
    CommandResult.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('C.Pending.Test.pas ... cancelled',
    CommandResult.Stdout) > 0)
    .ToBe(True);
end;

procedure TTestScheduling.TestBailTerminatesNestedLWPTCompilerIgnoringSIGTERM;
var
  CancellationElapsed, CompilerStartedAt, ReturnedAt: QWord;
  CompilerPID: Integer;
  NestedProject, NestedTestStartedPath, PIDFile: string;
  CommandResult: TLwptResult;
begin
  ResetProject(0);
  NestedProject := FScratch + '/nested-build';
  NestedTestStartedPath := FScratch + '/control/nested-test-started';
  PIDFile := FScratch + '/control/nested-compiler-pid';
  WriteBuildProject(NestedProject);
  WriteTextFile(FScratch + '/tests/A.Nested.Test.pas',
      'program Nested' + PROJECT_NAME + 'Fixture;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses {$IFDEF UNIX}BaseUnix,{$ENDIF} Process, SysUtils;'#10
    + '{$IFDEF MSWINDOWS}'#10
    + 'function TerminateProcess(AProcess: THandle; ACode: LongWord):'#10
    + '  LongBool; stdcall; external ''kernel32.dll'';'#10
    + '{$ENDIF}'#10
    + 'var Child: TProcess; Entry: string; Index: Integer;'#10
    + '  MarkerFile: Text; StartedAt: QWord;'#10
    + 'begin'#10
    + '  if FileExists('
    + PascalString(FScratch + '/control/' + FixtureSetupModeName) + ') then'#10
    + '  begin'#10
    + '    Assign(MarkerFile, '
    + PascalString(FScratch + '/control/nested' + FixtureSetupReadySuffix)
    + ');'#10
    + '    Rewrite(MarkerFile);'#10
    + '    Close(MarkerFile);'#10
    + '    Halt(0);'#10
    + '  end;'#10
    + '  Assign(MarkerFile, ' + PascalString(NestedTestStartedPath) + ');'#10
    + '  Rewrite(MarkerFile);'#10
    + '  Write(MarkerFile, GetTickCount64);'#10
    + '  Close(MarkerFile);'#10
    + '  Child := TProcess.Create(nil);'#10
    + '  try'#10
    + '    Child.Executable := '
    + PascalString(LwptBinaryPath) + ';'#10
    + '    Child.Parameters.Add(''build'');'#10
    + '    Child.Parameters.Add(''--no-cache'');'#10
    + '    Child.CurrentDirectory := ' + PascalString(NestedProject) + ';'#10
    + '    for Index := 1 to GetEnvironmentVariableCount do'#10
    + '    begin'#10
    + '      Entry := GetEnvironmentString(Index);'#10
    + '      if (not SameText(Copy(Entry, 1, Length('
    + PascalString(CompilerExecutableEnvironment + '=') + ')), '
    + PascalString(CompilerExecutableEnvironment + '=') + '))'#10
    + '        and (not SameText(Copy(Entry, 1, Length('
    + PascalString(ProcessTreeProxyModeEnvironment + '=') + ')), '
    + PascalString(ProcessTreeProxyModeEnvironment + '=') + '))'#10
    + '        and (not SameText(Copy(Entry, 1, Length('
    + PascalString(ProcessTreeProxyPIDFileEnvironment + '=') + ')), '
    + PascalString(ProcessTreeProxyPIDFileEnvironment + '=') + '))'#10
    + '        and (not SameText(Copy(Entry, 1, Length('
    + PascalString(ManagedProcessTreeEnvironment + '=') + ')), '
    + PascalString(ManagedProcessTreeEnvironment + '=') + ')) then'#10
    + '        Child.Environment.Add(Entry);'#10
    + '    end;'#10
    + '    { Delegate the inherited acknowledgement channel to the direct'#10
    + '      child with the parent identity it will validate. }'#10
    + '    Child.Environment.Add('
    + PascalString(ManagedProcessTreeEnvironment + '=')
    + ' + IntToStr(GetProcessID));'#10
    + '    Child.Environment.Add('
    + PascalString(CompilerExecutableEnvironment + '='
      + ExpandFileName(ParamStr(0))) + ');'#10
    + '    Child.Environment.Add('
    + PascalString(ProcessTreeProxyModeEnvironment + '='
      + IgnoreTerminateCompilerProxyMode) + ');'#10
    + '    Child.Environment.Add('
    + PascalString(ProcessTreeProxyPIDFileEnvironment + '=' + PIDFile)
    + ');'#10
    + '    Child.Execute;'#10
    + '    StartedAt := GetTickCount64;'#10
    + '    while Child.Running and (GetTickCount64 - StartedAt < '
    + IntToStr(NestedFixtureWaitMilliseconds) + ') do'#10
    + '      Sleep(10);'#10
    { The bail under test cancels this fixture long before the deadline.
      Reaching it means the cancellation failed: end the nested build,
      which forwards SIGTERM to its compiler on Unix, and fail. }
    + '    if Child.Running then'#10
    + '    begin'#10
    + '      {$IFDEF UNIX}FpKill(Child.ProcessID, SIGTERM);{$ENDIF}'#10
    + '      {$IFDEF MSWINDOWS}TerminateProcess(Child.ProcessHandle, 1);'#10
    + '      {$ENDIF}'#10
    + '      StartedAt := GetTickCount64;'#10
    + '      while Child.Running and (GetTickCount64 - StartedAt < 10000)'#10
    + '        do Sleep(10);'#10
    + '      {$IFDEF UNIX}if Child.Running then'#10
    + '        FpKill(Child.ProcessID, SIGKILL);{$ENDIF}'#10
    + '      StartedAt := GetTickCount64;'#10
    + '      while Child.Running and (GetTickCount64 - StartedAt < 5000)'#10
    + '        do Sleep(10);'#10
    + '      WriteLn(''nested build outlived its ' + IntToStr(
      NestedFixtureWaitMilliseconds) + ' ms deadline'');'#10
    + '      ExitCode := 4;'#10
    + '    end;'#10
    + '  finally'#10
    + '    Child.Free;'#10
    + '  end;'#10
    + 'end.'#10);
  { Compilation order is intentionally unconstrained. Start the compiler
    startup ceiling only after the nested test reaches its runtime phase. }
  WriteTextFile(FScratch + '/tests/B.Fail.Test.pas',
      'program FailAfterNestedCompilerStarts;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses SysUtils;'#10
    + 'var MarkerFile: Text; Started: TDateTime;'#10
    + 'begin'#10
    + '  if FileExists('
    + PascalString(FScratch + '/control/' + FixtureSetupModeName) + ') then'#10
    + '  begin'#10
    + '    Assign(MarkerFile, '
    + PascalString(FScratch + '/control/nested-failure'
      + FixtureSetupReadySuffix) + ');'#10
    + '    Rewrite(MarkerFile);'#10
    + '    Close(MarkerFile);'#10
    + '    Halt(0);'#10
    + '  end;'#10
    + '  Started := Now;'#10
    + '  while (not FileExists(' + PascalString(NestedTestStartedPath)
    + '))'#10
    + '    and ((Now - Started) * ' + IntToStr(SecondsPerDay) + ' < '
    + IntToStr(ProcessStartupCeilingSeconds) + ') do Sleep('
    + IntToStr(ProcessPollMilliseconds) + ');'#10
    + '  if not FileExists(' + PascalString(NestedTestStartedPath)
    + ') then Halt(2);'#10
    + '  Started := Now;'#10
    { Cancellation starts when this fixture fails, so it waits for the
      compiler's completion marker, not its PID payload: a compiler stopped
      between the two would otherwise never publish its PID. }
    + '  while (not FileExists('
    + PascalString(PIDFile + PayloadCompleteSuffix) + '))'#10
    + '    and ((Now - Started) * ' + IntToStr(SecondsPerDay) + ' < '
    + IntToStr(MarkerWaitCeilingSeconds) + ') do Sleep('
    + IntToStr(ProcessPollMilliseconds) + ');'#10
    + '  if not FileExists('
    + PascalString(PIDFile + PayloadCompleteSuffix) + ') then Halt(3);'#10
    + '  Halt(1);'#10
    + 'end.'#10);
  WriteMarkerProgram('C.Pending.Test.pas', 'nested-pending-ran', 0);

  PrepareTestFixtures(['tests/A.Nested.Test.pas',
    'tests/B.Fail.Test.pas'], ['nested', 'nested-failure']);

  CommandResult := RunTests(['--jobs=2', '--bail=1']);
  ReturnedAt := GetTickCount64;
  AssertPreparedFixturesUsed(CommandResult, 2);
  if not FileExists(NestedTestStartedPath) then
    Fail('nested test did not reach its runtime startup barrier');
  if not PayloadIsReadable(PIDFile) then
    Fail('nested compiler did not reach its startup barrier');
  if not PayloadIsReadable(PIDFile + NestedCompilerStartedAtSuffix) then
    Fail('nested compiler did not record its monotonic startup time');
  CompilerStartedAt := StrToQWord(Trim(ReadPayloadText(
    PIDFile + NestedCompilerStartedAtSuffix)));
  if ReturnedAt < CompilerStartedAt then
    Fail('nested compiler startup time followed command return');
  CancellationElapsed := ReturnedAt - CompilerStartedAt;
  if CancellationElapsed >=
     QWord(CancellationCompletionCeilingSeconds) * 1000 then
    Fail('nested compiler cancellation took '
      + UIntToStr(CancellationElapsed) + ' ms; ceiling is '
      + IntToStr(CancellationCompletionCeilingSeconds * 1000) + ' ms');
  Expect<Boolean>(FileExists(PIDFile + NestedCompilerNaturalExitSuffix))
    .ToBe(False);
  Expect<Integer>(CommandResult.ExitCode).ToBe(1);
  CompilerPID := StrToInt(Trim(ReadPayloadText(PIDFile)));
  { Reap-until-empty is part of the command-return contract: no retry loop. }
  Expect<Boolean>(ProcessIsRunning(CompilerPID)).ToBe(False);
  Expect<Boolean>(FileExists(FScratch + '/control/nested-pending-ran'))
    .ToBe(False);
  Expect<Boolean>(Pos('A.Nested.Test.pas ... cancelled',
    CommandResult.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('B.Fail.Test.pas ... FAIL (exit 1)',
    CommandResult.Stdout) > 0)
    .ToBe(True);
end;

procedure TTestScheduling.TestWorkerErrorTerminatesActiveProcessTree;
var
  CompilerPID: Integer;
  PIDFile: string;
  CommandResult: TLwptResult;
begin
  ResetProject(0);
  PIDFile := FScratch + '/control/worker-error-compiler-pid';
  WriteTextFile(FScratch + '/tests/A.Slow.Test.pas',
    'program SlowCompilerInput; begin end.'#10);
  WriteTextFile(FScratch + '/tests/B.Error.Test.pas',
    'program MissingRuntimeBinaryInput; begin end.'#10);

  CommandResult := RunTestsWithCompilerProxy(['--jobs=2'],
    WorkerErrorCompilerProxyMode, PIDFile);
  Expect<Integer>(CommandResult.ExitCode).ToBe(1);
  Expect<Boolean>(PayloadIsReadable(PIDFile)).ToBe(True);
  CompilerPID := StrToInt(Trim(ReadPayloadText(PIDFile)));
  Expect<Boolean>(ProcessIsRunning(CompilerPID)).ToBe(False);
  { AbortWithError must assign the documented internal failure outcome before
    the reporter accepts the typed terminal event. }
  Expect<Boolean>(Pos('FAIL tests/B.Error.Test.pas (scheduler error;',
    SlashNorm(CommandResult.Stdout)) > 0).ToBe(True);
  Expect<Boolean>(Pos('B.Error.Test.pas ... ERROR', CommandResult.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('scheduler error:', CommandResult.Stderr) > 0)
    .ToBe(True);
end;

procedure TTestScheduling.TestMissingTerminationAcknowledgementFailsCancellation;
var
  AcknowledgementDeadline, DescendantDeadline: QWord;
  Child: TProcess;
  ChildReaped: Boolean;
  ChildTree: TLWPTProcessTree;
  CleanupAbandoned: Boolean;
  CompilerPID: Integer;
  Environment: array of string;
  PIDFile: string;
  Raised: Boolean;
  Started: TDateTime;
  WaitThread: TProcessWaitThread;
  WaitThreadStarted: Boolean;
  {$IFDEF MSWINDOWS}
  ChildProcessHandle: THandle;
  {$ENDIF}

  procedure JoinWaitThreadAfterBoundedExit;
  var
    ExitStarted: TDateTime;
    NativeTerminationAttempted, NativeTerminationSucceeded: Boolean;
  begin
    ExitStarted := Now;
    while ProcessIsRunning(CompilerPID)
      and ((Now - ExitStarted) * SecondsPerDay
        < ProcessExitCeilingSeconds) do
      Sleep(ProcessPollMilliseconds);
    if ProcessIsRunning(CompilerPID) then
    begin
      try
        ChildTree.Terminate;
      except
        { Native termination below is the cleanup fallback. }
      end;
      NativeTerminationAttempted := False;
      NativeTerminationSucceeded := False;
      if ProcessIsRunning(CompilerPID) then
      begin
        NativeTerminationAttempted := True;
        {$IFDEF UNIX}
        NativeTerminationSucceeded := FpKill(CompilerPID, SIGKILL) = 0;
        {$ENDIF}
        {$IFDEF MSWINDOWS}
        if ChildProcessHandle <> 0 then
          NativeTerminationSucceeded :=
            Windows.TerminateProcess(ChildProcessHandle, 1);
        {$ENDIF}
      end;
      ExitStarted := Now;
      while ProcessIsRunning(CompilerPID)
        and ((Now - ExitStarted) * SecondsPerDay
          < ProcessExitCeilingSeconds) do
        Sleep(ProcessPollMilliseconds);
      if ProcessIsRunning(CompilerPID) then
      begin
        { WaitThread still owns Child, so a bounded test failure must leave
          both objects alive rather than enter an unbounded join or free an
          object that the thread can still access. }
        CleanupAbandoned := True;
        Fail('missing-acknowledgement child remained alive after forced cleanup'
          + ' (native termination attempted: '
          + BoolToStr(NativeTerminationAttempted, True)
          + '; succeeded: '
          + BoolToStr(NativeTerminationSucceeded, True) + ')');
      end;
    end;
    WaitThread.WaitFor;
    ChildReaped := True;
  end;
begin
  PIDFile := FScratch + '/control/missing-acknowledgement-compiler-pid';
  SetLength(Environment, 2);
  Environment[0] := ProcessTreeProxyModeEnvironment + '='
    + MissingAcknowledgementCompilerProxyMode;
  Environment[1] := ProcessTreeProxyPIDFileEnvironment + '=' + PIDFile;
  Child := TProcess.Create(nil);
  ChildTree := TLWPTProcessTree.Create(Child);
  ChildReaped := False;
  CleanupAbandoned := False;
  CompilerPID := 0;
  WaitThread := nil;
  WaitThreadStarted := False;
  {$IFDEF MSWINDOWS}
  ChildProcessHandle := 0;
  {$ENDIF}
  try
    Child.Executable := ExpandFileName(ParamStr(0));
    Child.Parameters.Add('A.Slow.Test.pas');
    ConfigureProcessEnvironment(Child, Environment);
    ChildTree.Execute;
    Started := Now;
    while (not PayloadIsReadable(PIDFile)) and Child.Running
      and ((Now - Started) * SecondsPerDay
        < ProcessStartupCeilingSeconds) do
      Sleep(ProcessPollMilliseconds);
    if not PayloadIsReadable(PIDFile) then
      Fail('missing-acknowledgement child did not publish its PID');
    CompilerPID := StrToInt(Trim(ReadPayloadText(PIDFile)));
    {$IFDEF MSWINDOWS}
    ChildProcessHandle := Child.ProcessHandle;
    {$ENDIF}

    WaitThread := TProcessWaitThread.Create(Child);
    WaitThread.Start;
    WaitThreadStarted := True;
    TLWPTProcessTree.NewTerminationDeadlines(DescendantDeadline,
      AcknowledgementDeadline);
    ChildTree.BeginTermination(DescendantDeadline,
      AcknowledgementDeadline);
    Raised := False;
    try
      ChildTree.CompleteTermination;
    except
      on E: EOSError do
        Raised := Pos('termination acknowledgement was not received',
          E.Message) > 0;
    end;
    JoinWaitThreadAfterBoundedExit;
    Expect<Boolean>(Raised).ToBe(True);
    Expect<Boolean>(ProcessIsRunning(CompilerPID)).ToBe(False);
  finally
    if not CleanupAbandoned then
    begin
      if WaitThreadStarted and not ChildReaped then
        JoinWaitThreadAfterBoundedExit
      else if not WaitThreadStarted then EndChildProcessTree(ChildTree, Child);
      WaitThread.Free;
      ChildTree.Free;
      Child.Free;
    end;
  end;
end;

procedure TTestScheduling.TestSuccessfulTerminationAcknowledgementCompletesCancellation;
var
  DescendantPID, OwnerPID: Integer;
  PIDFile: string;
  CommandResult: TLwptResult;
begin
  ResetProject(0);
  PIDFile := FScratch + '/control/successful-acknowledgement-compiler-pid';
  WriteTextFile(FScratch + '/tests/A.Slow.Test.pas',
    'program SlowCompilerInput; begin end.'#10);
  WriteTextFile(FScratch + '/tests/B.Error.Test.pas',
    'program MissingRuntimeBinaryInput; begin end.'#10);

  CommandResult := RunTestsWithCompilerProxy(['--jobs=2'],
    SuccessfulAcknowledgementCompilerProxyMode, PIDFile);
  Expect<Integer>(CommandResult.ExitCode).ToBe(1);
  Expect<Boolean>(PayloadIsReadable(PIDFile + '-owner')).ToBe(True);
  Expect<Boolean>(PayloadIsReadable(PIDFile + '-descendant')).ToBe(True);
  OwnerPID := StrToInt(Trim(ReadPayloadText(PIDFile + '-owner')));
  DescendantPID := StrToInt(Trim(ReadPayloadText(PIDFile + '-descendant')));
  Expect<Boolean>(ProcessIsRunning(OwnerPID)).ToBe(False);
  Expect<Boolean>(ProcessIsRunning(DescendantPID)).ToBe(False);
  Expect<Boolean>(Pos('process-tree termination failed',
    CommandResult.Stdout) = 0).ToBe(True);
end;

procedure TTestScheduling.TestSuccessfulAcknowledgementHasSeparateReapWindow;
var
  AcknowledgementDeadline, DescendantDeadline: QWord;
  Child: TProcess;
  ChildProcessID: Integer;
  ChildTree: TLWPTProcessTree;
  Environment: array of string;
  Marker: string;
  Started: TDateTime;
  TerminationCompleted: Boolean;
  WaitThread: TProcessWaitThread;
  WaitThreadStarted: Boolean;
  {$IFDEF MSWINDOWS}
  ChildProcessHandle: THandle;
  {$ENDIF}
begin
  Marker := FScratch + '/control/delayed-successful-acknowledgement';
  SetLength(Environment, 2);
  Environment[0] := ProcessTreeProxyModeEnvironment + '='
    + SuccessfulAcknowledgementLeafProxyMode;
  Environment[1] := ProcessTreeProxyPIDFileEnvironment + '=' + Marker;
  Child := TProcess.Create(nil);
  ChildTree := TLWPTProcessTree.Create(Child);
  ChildProcessID := 0;
  TerminationCompleted := False;
  WaitThread := nil;
  WaitThreadStarted := False;
  {$IFDEF MSWINDOWS}
  ChildProcessHandle := 0;
  {$ENDIF}
  try
    Child.Executable := ExpandFileName(ParamStr(0));
    ConfigureProcessEnvironment(Child, Environment);
    ChildTree.Execute;
    ChildProcessID := Child.ProcessID;
    {$IFDEF MSWINDOWS}
    ChildProcessHandle := Child.ProcessHandle;
    {$ENDIF}
    Started := Now;
    while (not PayloadIsReadable(Marker + '-descendant')) and Child.Running
      and ((Now - Started) * SecondsPerDay
        < ProcessStartupCeilingSeconds) do
      Sleep(ProcessPollMilliseconds);
    Expect<Boolean>(PayloadIsReadable(Marker + '-descendant')).ToBe(True);

    { Reap the direct child concurrently, as the production runner does. The
      process tree can then distinguish its delayed exit from a live member. }
    WaitThread := TProcessWaitThread.Create(Child);
    WaitThread.Start;
    WaitThreadStarted := True;
    TLWPTProcessTree.NewTerminationDeadlines(DescendantDeadline,
      AcknowledgementDeadline);
    ChildTree.BeginTermination(DescendantDeadline,
      AcknowledgementDeadline);
    ChildTree.CompleteTermination;
    TerminationCompleted := True;
    WaitThread.WaitFor;
    Expect<Integer>(Child.ExitStatus).ToBe(0);
  finally
    if WaitThreadStarted then
    begin
      if not TerminationCompleted then
        try
          ChildTree.Terminate;
        except
          {$IFDEF UNIX}
          if ChildProcessID > 0 then FpKill(ChildProcessID, SIGKILL);
          {$ENDIF}
          {$IFDEF MSWINDOWS}
          if ChildProcessHandle <> 0 then
            Windows.TerminateProcess(ChildProcessHandle, 1);
          {$ENDIF}
        end;
      WaitThread.Free;
      WaitThread := nil;
    end
    else
    begin
      WaitThread.Free;
      WaitThread := nil;
      EndChildProcessTree(ChildTree, Child);
    end;
    ChildTree.Free;
    Child.Free;
  end;
end;

procedure TTestScheduling.TestManagedAndUnmanagedSpawnsShareCriticalSection;
var
  Blocker: TBlockingProcess;
  BlockerThread, ManagedThread: TSpawnThread;
  Environment: array of string;
  ManagedProcess: TNotifyingProcess;
  ManagedTree: TLWPTProcessTree;
  Marker: string;
  Started: TDateTime;
  BlockerThreadStarted, ManagedThreadStarted: Boolean;
begin
  Marker := FScratch + '/control/serialized-managed-spawn';
  Blocker := TBlockingProcess.Create;
  ManagedProcess := TNotifyingProcess.Create;
  ManagedTree := TLWPTProcessTree.Create(ManagedProcess);
  BlockerThread := TSpawnThread.Create(Blocker, nil);
  ManagedThread := TSpawnThread.Create(ManagedProcess, ManagedTree);
  BlockerThreadStarted := False;
  ManagedThreadStarted := False;
  try
    SetLength(Environment, 2);
    Environment[0] := ProcessTreeProxyModeEnvironment + '='
      + CleanAcknowledgementExitProxyMode;
    Environment[1] := ProcessTreeProxyPIDFileEnvironment + '=' + Marker;
    ManagedProcess.Executable := ExpandFileName(ParamStr(0));
    ConfigureProcessEnvironment(ManagedProcess, Environment);

    BlockerThread.Start;
    BlockerThreadStarted := True;
    Started := Now;
    while (not Blocker.Entered)
      and ((Now - Started) * SecondsPerDay
        < ProcessStartupCeilingSeconds) do
      Sleep(ProcessPollMilliseconds);
    Expect<Boolean>(Blocker.Entered).ToBe(True);
    ManagedThread.Start;
    ManagedThreadStarted := True;
    Started := Now;
    while (not ManagedThread.Attempted)
      and ((Now - Started) * SecondsPerDay
        < ProcessStartupCeilingSeconds) do
      Sleep(ProcessPollMilliseconds);
    Expect<Boolean>(ManagedThread.Attempted).ToBe(True);
    Expect<Boolean>(ManagedProcess.Entered).ToBe(False);

    Blocker.Release;
    BlockerThread.WaitFor;
    ManagedThread.WaitFor;
    Expect<string>(BlockerThread.ErrorMessage).ToBe('');
    Expect<string>(ManagedThread.ErrorMessage).ToBe('');
    Expect<Boolean>(ManagedProcess.Entered).ToBe(True);
    Expect<Boolean>(WaitForChildExit(ManagedProcess,
      QWord(ProcessExitCeilingSeconds) * 1000)).ToBe(True);
    Expect<Boolean>(PayloadIsReadable(Marker)).ToBe(True);
  finally
    Blocker.Release;
    { Not WaitFor: a thread can be joined only once. }
    while BlockerThreadStarted and not BlockerThread.Finished do Sleep(1);
    while ManagedThreadStarted and not ManagedThread.Finished do Sleep(1);
    if ManagedThreadStarted then
      EndChildProcessTree(ManagedTree, ManagedProcess);
    BlockerThread.Free;
    ManagedThread.Free;
    ManagedTree.Free;
    ManagedProcess.Free;
    Blocker.Free;
  end;
end;

procedure TTestScheduling.TestExitedRegisteredProcessTreeIsSuccessfulNoOp;
var
  AcknowledgementDeadline, DescendantDeadline: QWord;
  Child: TProcess;
  ChildTree: TLWPTProcessTree;
  Environment: array of string;
  Marker: string;
begin
  Marker := FScratch + '/control/clean-acknowledgement-exit';
  SetLength(Environment, 2);
  Environment[0] := ProcessTreeProxyModeEnvironment + '='
    + CleanAcknowledgementExitProxyMode;
  Environment[1] := ProcessTreeProxyPIDFileEnvironment + '=' + Marker;
  Child := TProcess.Create(nil);
  ChildTree := TLWPTProcessTree.Create(Child);
  try
    Child.Executable := ExpandFileName(ParamStr(0));
    ConfigureProcessEnvironment(Child, Environment);
    ChildTree.Execute;
    Expect<Boolean>(WaitForChildExit(Child,
      QWord(ProcessExitCeilingSeconds) * 1000)).ToBe(True);
    Expect<Integer>(ChildProcessExitCode(Child)).ToBe(0);
    Expect<Boolean>(PayloadIsReadable(Marker)).ToBe(True);

    TLWPTProcessTree.NewTerminationDeadlines(DescendantDeadline,
      AcknowledgementDeadline);
    ChildTree.BeginTermination(DescendantDeadline,
      AcknowledgementDeadline);
    ChildTree.CompleteTermination;
  finally
    EndChildProcessTree(ChildTree, Child);
    ChildTree.Free;
    Child.Free;
  end;
end;

procedure TTestScheduling.TestFailedNestedTerminationAcknowledgementFailsCancellation;
var
  DescendantPID, OwnerPID: Integer;
  PIDFile: string;
  CommandResult: TLwptResult;
begin
  ResetProject(0);
  PIDFile := FScratch + '/control/failed-acknowledgement-compiler-pid';
  WriteTextFile(FScratch + '/tests/A.Slow.Test.pas',
    'program SlowCompilerInput; begin end.'#10);
  WriteTextFile(FScratch + '/tests/B.Error.Test.pas',
    'program MissingRuntimeBinaryInput; begin end.'#10);

  CommandResult := RunTestsWithCompilerProxy(['--jobs=2'],
    FailedAcknowledgementCompilerProxyMode, PIDFile);
  Expect<Integer>(CommandResult.ExitCode).ToBe(1);
  if not PayloadIsReadable(PIDFile + '-owner') then
    Fail('failed-acknowledgement owner did not publish its PID'
      + LineEnding + CommandResult.Stdout + LineEnding + CommandResult.Stderr);
  if not PayloadIsReadable(PIDFile + '-descendant') then
    Fail('failed-acknowledgement descendant did not publish its PID'
      + LineEnding + CommandResult.Stdout + LineEnding + CommandResult.Stderr);
  OwnerPID := StrToInt(Trim(ReadPayloadText(PIDFile + '-owner')));
  DescendantPID := StrToInt(Trim(ReadPayloadText(PIDFile + '-descendant')));
  Expect<Boolean>(ProcessIsRunning(OwnerPID)).ToBe(False);
  Expect<Boolean>(ProcessIsRunning(DescendantPID)).ToBe(False);
  if Pos('nested process reported failed process-tree termination',
    CommandResult.Stdout) = 0 then
    Fail('descendant FAILED acknowledgement did not reach the ancestor'
      + ' (owner PID ' + IntToStr(OwnerPID) + ', descendant PID '
      + IntToStr(DescendantPID) + ')' + LineEnding
      + CommandResult.Stdout + LineEnding + CommandResult.Stderr);
end;

procedure ReleaseBufferedAcknowledgement;
begin
  { The owner has already taken its first snapshot. Only now may the leaf
    send its terminal frame. Reaping it makes the pipe write happen-before
    the owner resumes, without relying on a scheduling delay. }
  WriteTextFile(BufferedAcknowledgementPIDFile + '-release', '');
  if not WaitForChildExit(BufferedAcknowledgementChild,
    QWord(ProcessExitCeilingSeconds) * 1000) then
    raise Exception.Create('buffered acknowledgement leaf did not exit');
end;

procedure TTestScheduling.CheckBufferedAcknowledgement(
  const ASucceeded: Boolean);
var
  Child: TProcess;
  ChildTree: TLWPTProcessTree;
  Environment: array of string;
  ErrorMessage, PIDFile: string;
  AcknowledgementDeadline, Started: QWord;
begin
  PIDFile := FScratch + '/control/buffered-acknowledgement';
  SetLength(Environment, 2);
  if ASucceeded then
    Environment[0] := ProcessTreeProxyModeEnvironment + '='
      + BufferedSuccessfulAcknowledgementLeafProxyMode
  else
    Environment[0] := ProcessTreeProxyModeEnvironment + '='
      + BufferedFailedAcknowledgementLeafProxyMode;
  Environment[1] := ProcessTreeProxyPIDFileEnvironment + '=' + PIDFile;
  Child := TProcess.Create(nil);
  ChildTree := TLWPTProcessTree.Create(Child);
  try
    Child.Executable := ExpandFileName(ParamStr(0));
    ConfigureProcessEnvironment(Child, Environment);
    ChildTree.Execute;
    Started := GetTickCount64;
    while not PayloadIsReadable(PIDFile + '-descendant') and Child.Running
      and (GetTickCount64 - Started
        < QWord(ProcessStartupCeilingSeconds) * 1000) do
      Sleep(ProcessPollMilliseconds);
    if not PayloadIsReadable(PIDFile + '-descendant') then
      Fail('buffered acknowledgement leaf did not publish its PID');

    BufferedAcknowledgementChild := Child;
    BufferedAcknowledgementPIDFile := PIDFile;
    ProcessTreeBeforeAcknowledgementWaitForTesting :=
      ReleaseBufferedAcknowledgement;
    { Pin the losing interleaving: the first snapshot sees only HELLO, the
      leaf then writes and exits while the owner is held at the hook, and
      the owner resumes with its acknowledgement deadline already expired.
      No production timeout is changed, and no sleep chooses the ordering. }
    { Expire the ACK wait now, while retaining the ordinary final reap window
      for kernel bookkeeping such as Windows Job Object active counts. }
    AcknowledgementDeadline := GetTickCount64;
    ChildTree.BeginTermination(AcknowledgementDeadline,
      AcknowledgementDeadline);
    ErrorMessage := '';
    try
      ChildTree.CompleteTermination;
    except
      on E: Exception do ErrorMessage := E.Message;
    end;
    if ASucceeded then
      Expect<string>(ErrorMessage).ToBe('')
    else
      Expect<string>(ErrorMessage).ToBe(
        'nested process reported failed process-tree termination');
    Expect<Boolean>(Child.Running).ToBe(False);
    if ASucceeded then Expect<Integer>(ChildProcessExitCode(Child)).ToBe(0)
    else Expect<Integer>(ChildProcessExitCode(Child)).ToBe(1);
  finally
    ProcessTreeBeforeAcknowledgementWaitForTesting := nil;
    BufferedAcknowledgementChild := nil;
    BufferedAcknowledgementPIDFile := '';
    EndChildProcessTree(ChildTree, Child);
    ChildTree.Free;
    Child.Free;
  end;
end;

procedure TTestScheduling.TestBufferedFailedAcknowledgementSurvivesDeadline;
begin
  CheckBufferedAcknowledgement(False);
end;

procedure TTestScheduling.TestBufferedSuccessfulAcknowledgementSurvivesDeadline;
begin
  CheckBufferedAcknowledgement(True);
end;

procedure TTestScheduling.TestSiblingTerminationAcknowledgementsShareFanout;
var
  CompilerPID, Iteration, SourceIndex: Integer;
  MissingCancellationSources, MissingFanoutSources, MissingMarkerSources,
    NaturalExitSources, PIDFile, SourcePIDFile: string;
  CommandResult: TLwptResult;
begin
  for Iteration := 1 to SiblingFanoutDiagnosticIterations do
  begin
    ResetProject(0);
    PIDFile := FScratch + '/control/sibling-ack-compiler-pid';
    WriteTextFile(FScratch + '/tests/B.Error.Test.pas',
      'program MissingRuntimeBinaryInput; begin end.'#10);
    for SourceIndex := Low(SiblingSlowSources) to High(SiblingSlowSources) do
      WriteTextFile(FScratch + '/tests/' + SiblingSlowSources[SourceIndex],
        'program SlowCompilerInput; begin end.'#10);

    CommandResult := RunTestsWithCompilerProxy(['--jobs=7'],
      MissingAcknowledgementSiblingCompilerProxyMode, PIDFile, 7);
    if not FileExists(PIDFile + SiblingFailureReadySuffix) then
    begin
      MissingMarkerSources := '';
      NaturalExitSources := '';
      for SourceIndex := Low(SiblingSlowSources) to High(SiblingSlowSources) do
      begin
        SourcePIDFile := PIDFile + '-' + SiblingSlowSources[SourceIndex];
        if not PayloadIsReadable(SourcePIDFile) then
        begin
          if MissingMarkerSources <> '' then
            MissingMarkerSources := MissingMarkerSources + ', ';
          MissingMarkerSources := MissingMarkerSources
            + SiblingSlowSources[SourceIndex];
        end;
        if FileExists(SourcePIDFile + NestedCompilerNaturalExitSuffix) then
        begin
          if NaturalExitSources <> '' then
            NaturalExitSources := NaturalExitSources + ', ';
          NaturalExitSources := NaturalExitSources
            + SiblingSlowSources[SourceIndex];
        end;
      end;
      Fail(Format('fanout iteration %d did not publish the failure-ready '
        + 'marker; missing sibling markers: %s; sibling safety exits: '
        + '%s; seven effective workers: %s', [Iteration, MissingMarkerSources,
        NaturalExitSources,
        BoolToStr(Pos('effective workers: 7', CommandResult.Stdout) > 0,
          True)]));
    end;
    if CommandResult.ExitCode <> 1 then
      Fail(Format('fanout iteration %d exited %d instead of 1',
        [Iteration, CommandResult.ExitCode]));
    MissingCancellationSources := '';
    MissingFanoutSources := '';
    NaturalExitSources := '';
    for SourceIndex := Low(SiblingSlowSources) to High(SiblingSlowSources) do
    begin
      SourcePIDFile := PIDFile + '-' + SiblingSlowSources[SourceIndex];
      if not FileExists(SourcePIDFile
        + SiblingCancellationReceivedSuffix) then
      begin
        if MissingCancellationSources <> '' then
          MissingCancellationSources := MissingCancellationSources + ', ';
        MissingCancellationSources := MissingCancellationSources
          + SiblingSlowSources[SourceIndex];
      end;
      if not FileExists(SourcePIDFile + SiblingFanoutObservedSuffix) then
      begin
        if MissingFanoutSources <> '' then
          MissingFanoutSources := MissingFanoutSources + ', ';
        MissingFanoutSources := MissingFanoutSources
          + SiblingSlowSources[SourceIndex];
      end;
      if FileExists(SourcePIDFile + NestedCompilerNaturalExitSuffix) then
      begin
        if NaturalExitSources <> '' then
          NaturalExitSources := NaturalExitSources + ', ';
        NaturalExitSources := NaturalExitSources
          + SiblingSlowSources[SourceIndex];
      end;
    end;
    if MissingCancellationSources <> '' then
      Fail(Format('fanout iteration %d did not deliver cancellation to: %s',
        [Iteration, MissingCancellationSources]));
    if MissingFanoutSources <> '' then
      Fail(Format('fanout iteration %d did not let every sibling observe '
        + 'the complete cancellation fanout: %s',
        [Iteration, MissingFanoutSources]));
    if NaturalExitSources <> '' then
      Fail(Format('fanout iteration %d failed to cancel sibling proxies: %s',
        [Iteration, NaturalExitSources]));
    for SourceIndex := Low(SiblingSlowSources) to High(SiblingSlowSources) do
    begin
      SourcePIDFile := PIDFile + '-' + SiblingSlowSources[SourceIndex];
      if not PayloadIsReadable(SourcePIDFile) then
        Fail(Format('fanout iteration %d did not publish the PID marker for %s',
          [Iteration, SiblingSlowSources[SourceIndex]]));
      CompilerPID := StrToInt(Trim(ReadPayloadText(SourcePIDFile)));
      if ProcessIsRunning(CompilerPID) then
        Fail(Format('fanout iteration %d left %s running as PID %d',
          [Iteration, SiblingSlowSources[SourceIndex], CompilerPID]));
      if Pos(SiblingSlowSources[SourceIndex] + ' ... ERROR',
        CommandResult.Stdout) = 0 then
        Fail(Format('fanout iteration %d omitted %s ERROR',
          [Iteration, SiblingSlowSources[SourceIndex]]));
    end;
  end;
  Expect<Boolean>(True).ToBe(True);
end;

procedure TTestScheduling.TestProtocolFramingIsBoundedAndIncremental;
var
  Buffer, Line: string;
begin
  Buffer := '';
  Expect<TLWPTProtocolReadResult>(FeedProcessTreeProtocol(Buffer,
    ProcessTreeAcknowledgementProtocol + ' token ', Line)).ToBe(prrPending);
  Expect<TLWPTProtocolReadResult>(FeedProcessTreeProtocol(Buffer,
    'CANCEL 100 250'#10'TRAILING'#10, Line)).ToBe(prrFrame);
  Expect<string>(Line).ToBe(ProcessTreeAcknowledgementProtocol
    + ' token CANCEL 100 250');
  Expect<TLWPTProtocolReadResult>(FeedProcessTreeProtocol(Buffer, '', Line))
    .ToBe(prrFrame);
  Expect<string>(Line).ToBe('TRAILING');
  Expect<TLWPTProtocolReadResult>(FeedProcessTreeProtocol(Buffer,
    StringOfChar('x', 4097), Line)).ToBe(prrRejected);
  Expect<string>(Buffer).ToBe('');
end;

procedure TTestScheduling.TestProcessFailureSurvivesDelegationCleanupFailure;
var
  CommandResult: TLwptResult;
begin
  ResetProject(0);
  WriteTextFile(FScratch + '/tests/A.OutputLimit.Test.pas',
      'program OutputLimitFixture;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses Classes, SysUtils;'#10
    + 'var BlockedTmp, OutputChunk: string;'#10
    + '  Remaining, Written: Integer;'#10
    + 'begin'#10
    + '  BlockedTmp := IncludeTrailingPathDelimiter(GetEnvironmentVariable('
    + PascalString(WORKER_STATE_DIR_ENV) + ')) + ''tmp'';'#10
    + '  if DirectoryExists(BlockedTmp) and not RemoveDir(BlockedTmp) then'
    + ' Halt(2);'#10
    + '  TFileStream.Create(BlockedTmp, fmCreate).Free;'#10
    + '  OutputChunk := StringOfChar(''x'', 64 * 1024);'#10
    + '  Remaining := ' + IntToStr(ProcessCaptureOverflowBytes) + ';'#10
    + '  while Remaining > 0 do begin'#10
    + '    Written := Length(OutputChunk);'#10
    + '    if Written > Remaining then Written := Remaining;'#10
    + '    Written := FileWrite(StdOutputHandle, OutputChunk[1], Written);'#10
    + '    if Written <= 0 then Halt(3);'#10
    + '    Dec(Remaining, Written);'#10
    + '  end;'#10
    + '  Sleep(' + IntToStr(ProcessCaptureOverflowHoldMilliseconds) + ');'#10
    + 'end.'#10);

  CommandResult := RunTests(['--jobs=1', '--bail=0']);
  if (CommandResult.ExitCode <> 1)
     or (Pos('standard output exceeded its 16777216-byte capture limit',
       CommandResult.Stderr) = 0)
     or (Pos('Unable to create file', CommandResult.Stderr) > 0) then
    Fail('delegation-cleanup failure evidence:' + LineEnding
      + 'stdout:' + LineEnding + CommandResult.Stdout + LineEnding
      + 'stderr:' + LineEnding + CommandResult.Stderr);
  Expect<Integer>(CommandResult.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('standard output exceeded its 16777216-byte capture '
    + 'limit', CommandResult.Stderr) > 0).ToBe(True);
  Expect<Boolean>(Pos('Unable to create file', CommandResult.Stderr) = 0)
    .ToBe(True);
end;

{ The #262 acceptance criterion, held for this suite's PID payloads: a
  reader that trusts the payload path's own existence has no read ownership.
  The Windows condition is simulated rather than depended on — the writer
  keeps its handle open past the moment the path becomes visible, which is
  exactly the window PR #289's Windows CI run opened into a sharing
  violation, and the simulation runs identically on every platform. Native
  Windows CI remains the decisive proof of the underlying share-mode
  failure; this case pins the ordering contract that avoids it. }
procedure TTestScheduling.TestVisiblePayloadIsNotReadableUntilPublished;
var
  Payload, PayloadPath, RoundTripPath: string;
  Raised: Boolean;
  Writer: TFileStream;
begin
  PayloadPath := FScratch + '/control/handoff-payload';
  RoundTripPath := FScratch + '/control/handoff-round-trip';
  Payload := IntToStr(GetProcessID);
  Raised := False;
  Writer := TFileStream.Create(PayloadPath, fmCreate);
  try
    Expect<Boolean>(FileExists(PayloadPath)).ToBe(True);
    Expect<Boolean>(PayloadIsReadable(PayloadPath)).ToBe(False);
    try
      ReadPayloadText(PayloadPath);
    except
      on EPayloadNotPublished do Raised := True;
    end;
    Writer.WriteBuffer(Payload[1], Length(Payload));
  finally
    Writer.Free;
  end;
  Expect<Boolean>(Raised).ToBe(True);
  { The writer has returned, but has not yet transferred ownership. }
  Expect<Boolean>(PayloadIsReadable(PayloadPath)).ToBe(False);
  PublishPayloadCompletion(PayloadPath);
  Expect<Boolean>(PayloadIsReadable(PayloadPath)).ToBe(True);
  Expect<string>(ReadPayloadText(PayloadPath)).ToBe(Payload);

  PublishReadablePayload(RoundTripPath, Payload);
  Expect<Boolean>(PayloadIsReadable(RoundTripPath)).ToBe(True);
  Expect<string>(Trim(ReadPayloadText(RoundTripPath))).ToBe(Payload);
  { A retracted payload must not keep claiming read ownership. }
  RetractPayload(RoundTripPath);
  Expect<Boolean>(PayloadIsReadable(RoundTripPath)).ToBe(False);
  Expect<Boolean>(FileExists(RoundTripPath)).ToBe(False);
  Expect<Boolean>(FileExists(RoundTripPath + PayloadCompleteSuffix))
    .ToBe(False);
end;

{$IFDEF UNIX}
procedure TTestScheduling.RunSignalForwardingTest(const ASignal: Integer;
  const AProjectName: string);
var
  CompilerPID: Integer;
  Environment: array of string;
  PIDFile, ProjectRoot: string;
  Process: TProcess;
  Started: TDateTime;
begin
  ProjectRoot := FScratch + '/' + AProjectName;
  PIDFile := FScratch + '/control/' + AProjectName + '-compiler-pid';
  WriteBuildProject(ProjectRoot);
  SetLength(Environment, 6);
  Environment[0] := WORKER_LEASE_TOKEN_ENV + '=';
  Environment[1] := WORKER_STATE_DIR_ENV + '=' + FScratch
    + '/' + AProjectName + '-worker-state';
  Environment[2] := WORKER_BUDGET_ENV + '=1';
  Environment[3] := CompilerExecutableEnvironment + '='
    + ExpandFileName(ParamStr(0));
  Environment[4] := ProcessTreeProxyModeEnvironment + '='
    + SlowCompilerProxyMode;
  Environment[5] := ProcessTreeProxyPIDFileEnvironment + '=' + PIDFile;

  CompilerPID := -1;
  Process := TProcess.Create(nil);
  try
    Process.Executable := LwptBinaryPath;
    Process.Parameters.Add('build');
    Process.CurrentDirectory := ProjectRoot;
    ConfigureProcessEnvironment(Process, Environment);
    Process.Execute;
    Started := Now;
    while (not PayloadIsReadable(PIDFile))
      and ((Now - Started) * SecondsPerDay
        < ProcessStartupCeilingSeconds) do
      Sleep(ProcessPollMilliseconds);
    Expect<Boolean>(PayloadIsReadable(PIDFile)).ToBe(True);
    CompilerPID := StrToInt(Trim(ReadPayloadText(PIDFile)));
    Expect<Integer>(FpKill(Process.ProcessID, ASignal)).ToBe(0);
    Expect<Boolean>(WaitForChildExit(Process,
      QWord(ProcessExitCeilingSeconds) * 1000)).ToBe(True);
    { The raw wait status: LWPT re-raises the forwarded signal. }
    Expect<Integer>(Process.ExitStatus).ToBe(ASignal);
    Expect<Boolean>(ProcessIsRunning(CompilerPID)).ToBe(False);
  finally
    if Process.Running then FpKill(Process.ProcessID, SIGKILL);
    if ProcessIsRunning(CompilerPID) then FpKill(CompilerPID, SIGKILL);
    Process.Free;
  end;
end;

procedure TTestScheduling.TestSIGINTTerminatesActiveProcessTree;
begin
  RunSignalForwardingTest(SIGINT, 'signal-int');
end;

procedure TTestScheduling.TestSIGTERMTerminatesActiveProcessTree;
begin
  RunSignalForwardingTest(SIGTERM, 'signal-term');
end;

procedure TTestScheduling.TestInheritedChannelRejectsRegularFiles;
const
  ChannelToken = '0123456789abcdef0123456789abcdef';
var
  ChannelFile: TFileStream;
  Child: TProcess;
  Environment: array of string;
  Marker: string;
  Started: TDateTime;
begin
  Marker := FScratch + '/control/regular-channel-probe';
  ChannelFile := TFileStream.Create(Marker + '.channel', fmCreate);
  Child := TProcess.Create(nil);
  try
    SetLength(Environment, 6);
    Environment[0] := ProcessTreeProxyModeEnvironment + '='
      + InheritedChannelProbeProxyMode;
    Environment[1] := ProcessTreeProxyPIDFileEnvironment + '=' + Marker;
    Environment[2] := ManagedProcessTreeEnvironment + '='
      + IntToStr(GetProcessID);
    Environment[3] := ProcessTreeStatusHandleEnvironment + '='
      + IntToStr(ChannelFile.Handle);
    Environment[4] := ProcessTreeControlHandleEnvironment + '='
      + IntToStr(ChannelFile.Handle);
    Environment[5] := ProcessTreeChannelTokenEnvironment + '=' + ChannelToken;
    Child.Executable := ExpandFileName(ParamStr(0));
    ConfigureProcessEnvironment(Child, Environment);
    Child.Execute;
    Started := Now;
    while (not PayloadIsReadable(Marker)) and Child.Running
      and ((Now - Started) * SecondsPerDay
        < ProcessStartupCeilingSeconds) do
      Sleep(ProcessPollMilliseconds);
    Expect<Boolean>(PayloadIsReadable(Marker)).ToBe(True);
    Expect<Int64>(ChannelFile.Size).ToBe(0);
  finally
    TerminateChildProcess(Child);
    Child.Free;
    ChannelFile.Free;
  end;
end;

procedure TTestScheduling.TestInheritedChannelRejectsWrongPipeDirection;
const
  ChannelToken = '0123456789abcdef0123456789abcdef';
var
  Buffer: array[0..255] of Byte;
  BytesRead, OpenFlags: LongInt;
  Child: TProcess;
  ControlPipe, StatusPipe: TFilDes;
  Environment: array of string;
  Marker: string;
  Started: TDateTime;
begin
  StatusPipe[0] := -1;
  StatusPipe[1] := -1;
  ControlPipe[0] := -1;
  ControlPipe[1] := -1;
  Child := TProcess.Create(nil);
  try
    if FpPipe(StatusPipe) = -1 then RaiseLastOSError;
    if FpPipe(ControlPipe) = -1 then RaiseLastOSError;
    Marker := FScratch + '/control/direction-channel-probe';
    SetLength(Environment, 6);
    Environment[0] := ProcessTreeProxyModeEnvironment + '='
      + InheritedChannelProbeProxyMode;
    Environment[1] := ProcessTreeProxyPIDFileEnvironment + '=' + Marker;
    Environment[2] := ManagedProcessTreeEnvironment + '='
      + IntToStr(GetProcessID);
    Environment[3] := ProcessTreeStatusHandleEnvironment + '='
      + IntToStr(StatusPipe[1]);
    { The status end is valid, but a control write end cannot receive CANCEL. }
    Environment[4] := ProcessTreeControlHandleEnvironment + '='
      + IntToStr(ControlPipe[1]);
    Environment[5] := ProcessTreeChannelTokenEnvironment + '=' + ChannelToken;
    Child.Executable := ExpandFileName(ParamStr(0));
    ConfigureProcessEnvironment(Child, Environment);
    Child.Execute;
    Started := Now;
    while (not PayloadIsReadable(Marker)) and Child.Running
      and ((Now - Started) * SecondsPerDay
        < ProcessStartupCeilingSeconds) do
      Sleep(ProcessPollMilliseconds);
    Expect<Boolean>(PayloadIsReadable(Marker)).ToBe(True);
    OpenFlags := FpFcntl(StatusPipe[0], F_GetFl);
    if (OpenFlags < 0)
       or (FpFcntl(StatusPipe[0], F_SetFl,
         OpenFlags or O_NONBLOCK) < 0) then RaiseLastOSError;
    BytesRead := FpRead(StatusPipe[0], Buffer, SizeOf(Buffer));
    Expect<Boolean>(BytesRead <= 0).ToBe(True);
  finally
    TerminateChildProcess(Child);
    Child.Free;
    if StatusPipe[0] >= 0 then FpClose(StatusPipe[0]);
    if StatusPipe[1] >= 0 then FpClose(StatusPipe[1]);
    if ControlPipe[0] >= 0 then FpClose(ControlPipe[0]);
    if ControlPipe[1] >= 0 then FpClose(ControlPipe[1]);
  end;
end;

procedure TTestScheduling.TestAcknowledgementControlReadIsBounded;
var
  ByteValue: Byte;
  ControlPipe: TFilDes;
  StartedAt: QWord;
begin
  ControlPipe[0] := -1;
  ControlPipe[1] := -1;
  try
    if FpPipe(ControlPipe) = -1 then RaiseLastOSError;
    FpClose(ControlPipe[1]);
    ControlPipe[1] := -1;
    StartedAt := GetTickCount64;
    Expect<Boolean>(ReadAcknowledgementControlBefore(ControlPipe[0],
      StartedAt + 50)).ToBe(False);
    Expect<Boolean>(GetTickCount64 - StartedAt < 500).ToBe(True);
    FpClose(ControlPipe[0]);
    ControlPipe[0] := -1;

    if FpPipe(ControlPipe) = -1 then RaiseLastOSError;
    StartedAt := GetTickCount64;
    Expect<Boolean>(ReadAcknowledgementControlBefore(ControlPipe[0],
      StartedAt + 50)).ToBe(False);
    Expect<Boolean>(GetTickCount64 - StartedAt < 500).ToBe(True);

    ByteValue := 1;
    Expect<Int64>(FpWrite(ControlPipe[1], ByteValue,
      SizeOf(ByteValue))).ToBe(SizeOf(ByteValue));
    Expect<Boolean>(ReadAcknowledgementControlBefore(ControlPipe[0],
      GetTickCount64 + 50)).ToBe(True);
  finally
    if ControlPipe[0] >= 0 then FpClose(ControlPipe[0]);
    if ControlPipe[1] >= 0 then FpClose(ControlPipe[1]);
  end;
end;

procedure TTestScheduling.TestSubprocessDrainDoesNotWaitForInheritedPipeEOF;
var
  DrainElapsed, FixtureCompletedAt, ReturnedAt: QWord;
  HolderPID: Integer;
  FixtureCompletedPath, HolderPIDPath: string;
  RunResult: TLwptResult;
  StartedAt: QWord;
begin
  HolderPID := -1;
  ResetProject(0);
  FixtureCompletedPath := FScratch + '/control/pipe-fixture-completed';
  HolderPIDPath := FScratch + '/control/pipe-holder-pid';
  WriteTextFile(FScratch + '/tests/A.InheritPipe.Test.pas',
      'program InheritPipeFixture;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses Process, SysUtils;'#10
    + 'var Child: TProcess; CompleteFile, PIDFile: Text;'#10
    + 'begin'#10
    + '  Child := TProcess.Create(nil);'#10
    + '  try'#10
    + '    Child.Executable := ''/bin/sleep'';'#10
    + '    Child.Parameters.Add(''15'');'#10
    + '    Child.Execute;'#10
    + '    Assign(PIDFile, ' + PascalString(HolderPIDPath) + ');'#10
    + '    Rewrite(PIDFile);'#10
    + '    Write(PIDFile, Child.ProcessID);'#10
    + '    Close(PIDFile);'#10
    + '  finally Child.Free end;'#10
    + EmitPayloadCompletion('CompleteFile', PascalString(HolderPIDPath))
    + '  Assign(PIDFile, ' + PascalString(FixtureCompletedPath) + ');'#10
    + '  Rewrite(PIDFile);'#10
    + '  Write(PIDFile, GetTickCount64);'#10
    + '  Close(PIDFile);'#10
    + EmitPayloadCompletion('CompleteFile', PascalString(FixtureCompletedPath))
    + 'end.'#10);
  try
    RunResult := RunTests(['--jobs=1']);
    ReturnedAt := GetTickCount64;
    Expect<Integer>(RunResult.ExitCode).ToBe(0);
    { Compilation and worker acquisition precede the behavior under test. }
    if not PayloadIsReadable(FixtureCompletedPath) then
      Fail('pipe fixture did not record its monotonic completion time');
    FixtureCompletedAt := StrToQWord(Trim(ReadPayloadText(
      FixtureCompletedPath)));
    if ReturnedAt < FixtureCompletedAt then
      Fail('pipe fixture completion time followed command return');
    DrainElapsed := ReturnedAt - FixtureCompletedAt;
    if DrainElapsed >= SubprocessDrainCompletionCeilingMilliseconds then
      Fail('subprocess drain took ' + UIntToStr(DrainElapsed)
        + ' ms after fixture completion; ceiling is '
        + IntToStr(SubprocessDrainCompletionCeilingMilliseconds) + ' ms');
    Expect<Boolean>(PayloadIsReadable(HolderPIDPath)).ToBe(True);
    if PayloadIsReadable(HolderPIDPath) then
      HolderPID := StrToInt(Trim(ReadPayloadText(HolderPIDPath)));
    Expect<Boolean>(ProcessIsRunning(HolderPID)).ToBe(True);
  finally
    if (HolderPID > 0) and ProcessIsRunning(HolderPID) then
    begin
      FpKill(HolderPID, SIGTERM);
      StartedAt := GetTickCount64;
      while ProcessIsRunning(HolderPID)
        and (GetTickCount64 - StartedAt
          < QWord(ProcessExitCeilingSeconds) * 1000) do
        Sleep(ProcessPollMilliseconds);
    end;
  end;
end;
{$ENDIF}

{$IFDEF MSWINDOWS}
function TryReadWindowsProcessID(const APath: string;
  out APID: Integer): Boolean;
var
  CandidatePID: Integer;
begin
  APID := -1;
  Result := False;
  try
    if not PayloadIsReadable(APath) then Exit;
    if not TryStrToInt(Trim(ReadPayloadText(APath)), CandidatePID) then Exit;
    APID := CandidatePID;
    Result := True;
  except
    { Cleanup is best-effort; the owning Job Object remains authoritative. }
    APID := -1;
  end;
end;

procedure TerminateWindowsProcess(const APID: Integer);
var
  ProcessHandle: THandle;
begin
  if not ProcessIsRunning(APID) then Exit;
  ProcessHandle := Windows.OpenProcess(Windows.PROCESS_TERMINATE, False,
    DWORD(APID));
  if ProcessHandle = 0 then Exit;
  try
    Windows.TerminateProcess(ProcessHandle, 1);
  finally
    Windows.CloseHandle(ProcessHandle);
  end;
end;

function IgnoreWindowsConsoleControl(AControlType: DWORD): BOOL; stdcall;
begin
  Result := (AControlType = Windows.CTRL_C_EVENT)
    or (AControlType = Windows.CTRL_BREAK_EVENT);
end;

procedure TTestScheduling.RunWindowsConsoleForwardingTest(
  const AControlType: DWORD; const AProjectName: string);
var
  CompilerPID: Integer;
  Controller: TProcess;
  ControllerTree: TLWPTProcessTree;
  ControllerState, ControllerStateFile, PIDFile, ProjectRoot: string;
begin
  CompilerPID := -1;
  ProjectRoot := FScratch + '/' + AProjectName;
  PIDFile := FScratch + '/control/' + AProjectName + '-compiler-pid';
  ControllerStateFile := PIDFile + WindowsControllerStateSuffix;
  WriteBuildProject(ProjectRoot);
  Controller := TProcess.Create(nil);
  ControllerTree := nil;
  try
    ControllerTree := TLWPTProcessTree.Create(Controller);
    Controller.Executable := ExpandFileName(ParamStr(0));
    Controller.Parameters.Add(WindowsConsoleControllerOption);
    Controller.Parameters.Add(IntToStr(AControlType));
    Controller.Parameters.Add(LwptBinaryPath);
    Controller.Parameters.Add(ProjectRoot);
    Controller.Parameters.Add(PIDFile);
    Controller.Parameters.Add(FScratch + '/' + AProjectName + '-worker-state');
    Controller.Options := [poNewConsole];
    ControllerTree.Execute;
    Expect<Boolean>(WaitForChildExit(Controller,
      QWord(WindowsControllerCompletionCeilingSeconds) * 1000)).ToBe(True);
    if Controller.ExitStatus <> 0 then
    begin
      ControllerState := 'not recorded';
      { The controller rewrites this file at every step, so a one-shot
        completion marker could not describe which write it covers. The
        controller has already exited here, so no writer handle survives. }
      if FileExists(ControllerStateFile) then
        ControllerState := Trim(ReadBinaryFile(ControllerStateFile));
      Fail('console controller exited with '
        + IntToStr(Controller.ExitStatus) + '; last state: '
        + ControllerState);
    end;
    Expect<Boolean>(PayloadIsReadable(PIDFile)).ToBe(True);
    CompilerPID := StrToInt(Trim(ReadPayloadText(PIDFile)));
    Expect<Boolean>(ProcessIsRunning(CompilerPID)).ToBe(False);
  finally
    if CompilerPID < 0 then
      TryReadWindowsProcessID(PIDFile, CompilerPID);
    try
      if Assigned(ControllerTree) then ControllerTree.Terminate;
    finally
      TerminateWindowsProcess(CompilerPID);
      ControllerTree.Free;
      Controller.Free;
    end;
  end;
end;

procedure RecordWindowsControllerState(const APath, AState: string);
begin
  WriteTextFile(APath + WindowsControllerStateSuffix,
    UIntToStr(GetTickCount64) + ' ' + AState);
end;

procedure TTestScheduling.TestCtrlCTerminatesActiveProcessTree;
begin
  RunWindowsConsoleForwardingTest(Windows.CTRL_C_EVENT, 'console-control-c');
end;

procedure TTestScheduling.TestCtrlBreakTerminatesActiveProcessTree;
begin
  RunWindowsConsoleForwardingTest(Windows.CTRL_BREAK_EVENT,
    'console-control-break');
end;

function RunWindowsConsoleController: Integer;
var
  CompilerPID: Integer;
  ControlProcessGroupID: DWORD;
  ControlType: DWORD;
  Environment: array of string;
  LwptProcess: TProcess;
  WrongReadHandle, WrongWriteHandle: THandle;
  SecurityAttributes: Windows.TSecurityAttributes;
  Started: TDateTime;
  ProcessContext, StatePath: string;
begin
  Result := 1;
  CompilerPID := -1;
  StatePath := ParamStr(5);
  RecordWindowsControllerState(StatePath, 'entered');
  WrongReadHandle := 0;
  WrongWriteHandle := 0;
  { Controller failures: 2 invalid control type; 3 missing compiler PID;
    4 acknowledgement pipe creation; 5 inherited Ctrl-C-ignore setup;
    7 control broadcast; 8 LWPT exit timeout;
    9 unexpected LWPT exit status; 10 compiler process still active. }
  ControlType := DWORD(StrToInt(ParamStr(2)));
  if (ControlType <> Windows.CTRL_C_EVENT)
     and (ControlType <> Windows.CTRL_BREAK_EVENT) then Exit(2);
  SetLength(Environment, 10);
  Environment[0] := WORKER_LEASE_TOKEN_ENV + '=';
  Environment[1] := WORKER_STATE_DIR_ENV + '=' + ParamStr(6);
  Environment[2] := WORKER_BUDGET_ENV + '=1';
  Environment[3] := CompilerExecutableEnvironment + '='
    + ExpandFileName(ParamStr(0));
  Environment[4] := ProcessTreeProxyModeEnvironment + '='
    + WindowsIgnoreControlCompilerProxyMode;
  Environment[5] := ProcessTreeProxyPIDFileEnvironment + '=' + ParamStr(5);
  FillChar(SecurityAttributes, SizeOf(SecurityAttributes), 0);
  SecurityAttributes.nLength := SizeOf(SecurityAttributes);
  SecurityAttributes.bInheritHandle := True;
  if not Windows.CreatePipe(WrongReadHandle, WrongWriteHandle,
    @SecurityAttributes, 4096) then Exit(4);
  RecordWindowsControllerState(StatePath, 'wrong-direction pipes created');
  { Both handles are valid, inheritable pipes, but their directions are
    deliberately reversed. LWPT must reject them and use console fallback. }
  Environment[6] := ProcessTreeStatusHandleEnvironment + '='
    + IntToStr(PtrInt(WrongReadHandle));
  Environment[7] := ProcessTreeControlHandleEnvironment + '='
    + IntToStr(PtrInt(WrongWriteHandle));
  Environment[8] := ProcessTreeChannelTokenEnvironment
    + '=0123456789abcdef0123456789abcdef';
  Environment[9] := ManagedProcessTreeEnvironment + '='
    + IntToStr(GetProcessID);
  LwptProcess := TProcess.Create(nil);
  try
    { Pin the inherited Ctrl-C-ignore case explicitly. Production LWPT must
      restore Ctrl-C delivery before installing its forwarding handler. }
    if not Windows.SetConsoleCtrlHandler(nil, True) then Exit(5);
    RecordWindowsControllerState(StatePath, 'Ctrl-C ignore installed');
    LwptProcess.Executable := ParamStr(3);
    LwptProcess.Parameters.Add('build');
    LwptProcess.CurrentDirectory := ParamStr(4);
    ConfigureProcessEnvironment(LwptProcess, Environment);
    LwptProcess.InheritHandles := True;
    LwptProcess.Options := [poNewProcessGroup];
    LwptProcess.Execute;
    ProcessContext := 'LWPT pid '
      + UIntToStr(QWord(LwptProcess.ProcessID));
    RecordWindowsControllerState(StatePath, 'LWPT started, '
      + ProcessContext);
    Windows.CloseHandle(WrongReadHandle);
    WrongReadHandle := 0;
    Windows.CloseHandle(WrongWriteHandle);
    WrongWriteHandle := 0;
    Started := Now;
    while (not PayloadIsReadable(ParamStr(5))) and LwptProcess.Running
      and ((Now - Started) * SecondsPerDay
        < ProcessStartupCeilingSeconds) do
      Sleep(ProcessPollMilliseconds);
    if not PayloadIsReadable(ParamStr(5)) then Exit(3);
    CompilerPID := StrToInt(Trim(ReadPayloadText(ParamStr(5))));
    ProcessContext := 'LWPT pid '
      + UIntToStr(QWord(LwptProcess.ProcessID)) + ', compiler pid '
      + IntToStr(CompilerPID);
    RecordWindowsControllerState(StatePath, 'compiler ready, '
      + ProcessContext);
    { Ctrl-C cannot target one process group, so broadcast it while this
      controller keeps the inherited ignore attribute. Ctrl-Break ignores that
      attribute and targets LWPT's process group, excluding this controller
      without an asynchronous Pascal callback. }
    if ControlType = Windows.CTRL_BREAK_EVENT then
      ControlProcessGroupID := LwptProcess.ProcessID
    else
      ControlProcessGroupID := 0;
    if not Windows.GenerateConsoleCtrlEvent(ControlType,
      ControlProcessGroupID) then Exit(7);
    RecordWindowsControllerState(StatePath, 'control sent '
      + UIntToStr(QWord(ControlType)) + ', ' + ProcessContext);
    if not WaitForChildExit(LwptProcess,
      QWord(ProcessExitCeilingSeconds) * 1000) then Exit(8);
    RecordWindowsControllerState(StatePath, 'LWPT exited '
      + IntToStr(LwptProcess.ExitStatus) + ', ' + ProcessContext);
    if DWORD(LwptProcess.ExitStatus) <> WindowsControlExitCode then Exit(9);
    if ProcessIsRunning(CompilerPID) then Exit(10);
    RecordWindowsControllerState(StatePath, 'compiler reaped, '
      + ProcessContext);
    Result := 0;
    RecordWindowsControllerState(StatePath, 'complete, ' + ProcessContext);
  finally
    TerminateChildProcess(LwptProcess);
    TerminateWindowsProcess(CompilerPID);
    if WrongReadHandle <> 0 then Windows.CloseHandle(WrongReadHandle);
    if WrongWriteHandle <> 0 then Windows.CloseHandle(WrongWriteHandle);
    LwptProcess.Free;
  end;
end;
{$ENDIF}

function RunAcknowledgementLeaf(const AMode, APIDFile: string): Integer;
var
  ChannelToken, ControlHandleText, Frame, StatusHandleText: string;
  ControlHandle, StatusHandle: PtrInt;
  Started: QWord;
  {$IFDEF MSWINDOWS}
  Buffer: array[0..511] of Byte;
  BytesRead, BytesWritten: DWORD;
  {$ENDIF}
begin
  StatusHandleText := GetEnvironmentVariable(
    ProcessTreeStatusHandleEnvironment);
  ControlHandleText := GetEnvironmentVariable(
    ProcessTreeControlHandleEnvironment);
  ChannelToken := GetEnvironmentVariable(
    ProcessTreeChannelTokenEnvironment);
  StatusHandle := StrToInt64(StatusHandleText);
  ControlHandle := StrToInt64(ControlHandleText);
  Frame := ProcessTreeAcknowledgementProtocol + ' ' + ChannelToken
    + ' HELLO' + LineEnding;
  {$IFDEF UNIX}
  FpSignal(SIGTERM, SignalHandler(SIG_IGN));
  if FpWrite(StatusHandle, Frame[1], Length(Frame)) <> Length(Frame) then
    Exit(2);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  BytesWritten := 0;
  if not Windows.WriteFile(THandle(StatusHandle), Frame[1], Length(Frame),
    BytesWritten, nil) or (BytesWritten <> DWORD(Length(Frame))) then
    Exit(2);
  {$ENDIF}
  if AMode = CleanAcknowledgementExitProxyMode then
  begin
    { This fixture needs only to register before a clean exit. Starting the
      production forwarding threads here races immediate process shutdown on
      Win32 and is unrelated to the already-empty Job Object contract. }
    PublishReadablePayload(APIDFile, IntToStr(GetProcessID));
    Exit(0);
  end;
  PublishReadablePayload(APIDFile + '-descendant', IntToStr(GetProcessID));
  {$IFDEF UNIX}
  if not ReadAcknowledgementControlBefore(ControlHandle,
    GetTickCount64 + QWord(ProcessExitCeilingSeconds) * 1000) then Exit(3);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  BytesRead := 0;
  if not Windows.ReadFile(THandle(ControlHandle), Buffer[0], SizeOf(Buffer),
    BytesRead, nil) or (BytesRead = 0) then Exit(3);
  {$ENDIF}
  if (AMode = BufferedFailedAcknowledgementLeafProxyMode)
     or (AMode = BufferedSuccessfulAcknowledgementLeafProxyMode) then
  begin
    Started := GetTickCount64;
    while not FileExists(APIDFile + '-release')
      and (GetTickCount64 - Started
        < QWord(ProcessExitCeilingSeconds) * 1000) do
      Sleep(ProcessPollMilliseconds);
    if not FileExists(APIDFile + '-release') then Exit(5);
  end;
  if (AMode = SuccessfulAcknowledgementLeafProxyMode)
     or (AMode = ImmediateAcknowledgementLeafProxyMode)
     or (AMode = BufferedSuccessfulAcknowledgementLeafProxyMode) then
    Frame := ProcessTreeAcknowledgementProtocol + ' ' + ChannelToken
      + ' REAPED' + LineEnding
  else
    Frame := ProcessTreeAcknowledgementProtocol + ' ' + ChannelToken
      + ' FAILED' + LineEnding;
  {$IFDEF UNIX}
  if FpWrite(StatusHandle, Frame[1], Length(Frame)) <> Length(Frame) then
    Exit(4);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  BytesWritten := 0;
  if not Windows.WriteFile(THandle(StatusHandle), Frame[1], Length(Frame),
    BytesWritten, nil) or (BytesWritten <> DWORD(Length(Frame))) then
    Exit(4);
  {$ENDIF}
  if AMode = SuccessfulAcknowledgementLeafProxyMode then
  begin
    { A successful terminal frame precedes process exit. Keep the leaf alive
      past the acknowledgement deadline to pin the separate final reap window. }
    Sleep(AcknowledgementSuccessExitDelayMilliseconds);
  end
  else if (AMode <> ImmediateAcknowledgementLeafProxyMode)
      and (AMode <> BufferedSuccessfulAcknowledgementLeafProxyMode) then
    Exit(1);
  Result := 0;
end;

procedure CloseInheritedStatusHandle;
var
  StatusHandleText: string;
begin
  StatusHandleText := GetEnvironmentVariable(
    ProcessTreeStatusHandleEnvironment);
  if StatusHandleText <> '' then
  begin
    {$IFDEF UNIX}
    FpClose(StrToInt(StatusHandleText));
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    Windows.CloseHandle(THandle(StrToInt64(StatusHandleText)));
    {$ENDIF}
  end;
end;

function RunAcknowledgementOwner(const AMode, APIDFile: string): Integer;
var
  Child: TProcess;
  ChildTree: TLWPTProcessTree;
  Environment: array of string;
  Started: TDateTime;
begin
  Result := 1;
  InstallProcessTreeSignalForwarding;
  SetLength(Environment, 2);
  if AMode = SuccessfulAcknowledgementCompilerProxyMode then
    Environment[0] := ProcessTreeProxyModeEnvironment + '='
      + ImmediateAcknowledgementLeafProxyMode
  else
    Environment[0] := ProcessTreeProxyModeEnvironment + '='
      + FailedAcknowledgementLeafProxyMode;
  Environment[1] := ProcessTreeProxyPIDFileEnvironment + '=' + APIDFile;
  Child := TProcess.Create(nil);
  ChildTree := TLWPTProcessTree.Create(Child);
  try
    Child.Executable := ExpandFileName(ParamStr(0));
    ConfigureProcessEnvironment(Child, Environment);
    ChildTree.Execute;
    Started := Now;
    while (not PayloadIsReadable(APIDFile + '-descendant')) and Child.Running
      and ((Now - Started) * SecondsPerDay
        < ProcessStartupCeilingSeconds) do
      Sleep(ProcessPollMilliseconds);
    if not PayloadIsReadable(APIDFile + '-descendant') then Exit(2);
    PublishReadablePayload(APIDFile + '-owner', IntToStr(GetProcessID));
    if not WaitForChildExit(Child, QWord(ProcessReapCeilingSeconds) * 1000)
    then
      Exit(3);
    { The forwarding thread owns the cancellation decision, while this main
      thread reaps the fixture child so Unix process-group membership can
      become empty before the inherited absolute deadline. }
    Sleep(LongRunningFixtureMilliseconds);
    Result := 0;
  finally
    if Child.Running then EndChildProcessTree(ChildTree, Child);
    ChildTree.Free;
    Child.Free;
  end;
end;

function SiblingAcknowledgementMarkersReady(const APIDFile: string): Boolean;
var
  SourceIndex: Integer;
begin
  for SourceIndex := Low(SiblingSlowSources) to High(SiblingSlowSources) do
    if not PayloadIsReadable(APIDFile + '-'
      + SiblingSlowSources[SourceIndex]) then
      Exit(False);
  Result := True;
end;

function WaitForSiblingAcknowledgementMarkers(
  const APIDFile: string): Boolean;
var
  Started: TDateTime;
begin
  Started := Now;
  while not SiblingAcknowledgementMarkersReady(APIDFile)
    and ((Now - Started) * SecondsPerDay
      < SiblingStartupBarrierCeilingSeconds) do
    Sleep(ProcessPollMilliseconds);
  Result := SiblingAcknowledgementMarkersReady(APIDFile);
end;

function SiblingCancellationMarkersReady(const APIDFile: string): Boolean;
var
  SourceIndex: Integer;
begin
  for SourceIndex := Low(SiblingSlowSources) to High(SiblingSlowSources) do
    if not FileExists(APIDFile + '-' + SiblingSlowSources[SourceIndex]
      + SiblingCancellationReceivedSuffix) then
      Exit(False);
  Result := True;
end;

function WaitForSiblingCancellationMarkers(
  const APIDFile: string): Boolean;
var
  Deadline: QWord;
begin
  Deadline := GetTickCount64 + QWord(ProcessExitCeilingSeconds) * 1000;
  while not SiblingCancellationMarkersReady(APIDFile)
    and (GetTickCount64 < Deadline) do
    Sleep(ProcessPollMilliseconds);
  Result := SiblingCancellationMarkersReady(APIDFile);
end;

function RunMissingAcknowledgementSiblingProxy(const ARootPIDFile,
  ASourceFile: string): Integer;
var
  ChannelToken, ControlHandleText, Frame, PIDFile,
    StatusHandleText: string;
  ControlHandle, StatusHandle: PtrInt;
  {$IFDEF MSWINDOWS}
  BytesWritten: DWORD;
  {$ENDIF}
begin
  Result := 1;
  StatusHandleText := GetEnvironmentVariable(
    ProcessTreeStatusHandleEnvironment);
  ControlHandleText := GetEnvironmentVariable(
    ProcessTreeControlHandleEnvironment);
  ChannelToken := GetEnvironmentVariable(
    ProcessTreeChannelTokenEnvironment);
  if (StatusHandleText = '') or (ControlHandleText = '') then Exit(2);
  StatusHandle := StrToInt64(StatusHandleText);
  ControlHandle := StrToInt64(ControlHandleText);
  Frame := ProcessTreeAcknowledgementProtocol + ' ' + ChannelToken
    + ' HELLO' + LineEnding;
  {$IFDEF UNIX}
  FpSignal(SIGTERM, SignalHandler(SIG_IGN));
  if FpWrite(StatusHandle, Frame[1], Length(Frame)) <> Length(Frame) then
    Exit(3);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  BytesWritten := 0;
  if not Windows.WriteFile(THandle(StatusHandle), Frame[1], Length(Frame),
    BytesWritten, nil) or (BytesWritten <> DWORD(Length(Frame))) then Exit(3);
  {$ENDIF}
  PIDFile := ARootPIDFile + '-' + ASourceFile;
  PublishReadablePayload(PIDFile, IntToStr(GetProcessID));
  if not WaitForSiblingAcknowledgementMarkers(ARootPIDFile) then
  begin
    WriteLn(StdErr, 'sibling compiler startup barrier timed out');
    RetractPayload(PIDFile);
    WriteTextFile(PIDFile + NestedCompilerNaturalExitSuffix,
      UIntToStr(GetTickCount64));
    Exit(4);
  end;
  if not ReadAcknowledgementControlBefore(ControlHandle,
    GetTickCount64 + QWord(SiblingStartupBarrierCeilingSeconds) * 1000) then
  begin
    WriteLn(StdErr, 'sibling compiler cancellation frame timed out');
    RetractPayload(PIDFile);
    WriteTextFile(PIDFile + NestedCompilerNaturalExitSuffix,
      UIntToStr(GetTickCount64));
    Exit(5);
  end;
  WriteTextFile(PIDFile + SiblingCancellationReceivedSuffix,
    UIntToStr(GetTickCount64));
  { Every proxy must observe every sibling's cancellation marker before the
    parent reaps it. Pairing BeginCancel and CompleteCancel per sibling kills
    the first proxy before later siblings receive cancellation, so this proves
    fanout without measuring unrelated command teardown time. }
  if not WaitForSiblingCancellationMarkers(ARootPIDFile) then
  begin
    WriteLn(StdErr, 'sibling compiler fanout barrier timed out');
    RetractPayload(PIDFile);
    WriteTextFile(PIDFile + NestedCompilerNaturalExitSuffix,
      UIntToStr(GetTickCount64));
    Exit(6);
  end;
  WriteTextFile(PIDFile + SiblingFanoutObservedSuffix,
    UIntToStr(GetTickCount64));
  Sleep(LongRunningFixtureMilliseconds);
  { A healthy parent reaps this proxy after its missing acknowledgement. }
  RetractPayload(PIDFile);
  WriteTextFile(PIDFile + NestedCompilerNaturalExitSuffix,
    UIntToStr(GetTickCount64));
  Result := 0;
end;

function RunProcessTreeCompilerProxy: Integer;
var
  Mode, PIDFile, SourceFile: string;
  Started: TDateTime;
  {$IFDEF UNIX}
  OutputBinary: string;
  ParamIndex: Integer;
  {$ENDIF}
begin
  if HasProcessArgument('-iV') and HasProcessArgument('-iTO')
     and HasProcessArgument('-iTP') then
  begin
    WriteLn('3.2.2 ', GetBuildOS, ' ', GetBuildArch);
    Exit(0);
  end;
  Mode := GetEnvironmentVariable(ProcessTreeProxyModeEnvironment);
  PIDFile := GetEnvironmentVariable(ProcessTreeProxyPIDFileEnvironment);
  if ParamCount > 0 then SourceFile := ExtractFileName(ParamStr(ParamCount))
  else SourceFile := '';

  {$IFDEF UNIX}
  if Mode = ExecFailureCompilerProxyMode then
  begin
    for ParamIndex := 1 to ParamCount do
      if Copy(ParamStr(ParamIndex), 1, 2) = '-o' then
      begin
        OutputBinary := Copy(ParamStr(ParamIndex), 3, MaxInt);
        ForceDirectories(ExtractFileDir(OutputBinary));
        if SameText(SourceFile, 'A.NoExec.Test.pas') then
        begin
          WriteTextFile(OutputBinary, '#!/bin/sh'#10'exit 0'#10);
          if FpChmod(OutputBinary, &644) <> 0 then Exit(2);
        end
        else
        begin
          WriteTextFile(OutputBinary, '#!/bin/sh'#10'exit 127'#10);
          if FpChmod(OutputBinary, &755) <> 0 then Exit(2);
        end;
        Exit(0);
      end;
    WriteLn(StdErr, 'exec-failure compiler proxy missing -o argument');
    Exit(2);
  end;
  {$ENDIF}
  if (Mode = SuccessfulAcknowledgementLeafProxyMode)
     or (Mode = ImmediateAcknowledgementLeafProxyMode)
     or (Mode = FailedAcknowledgementLeafProxyMode)
     or (Mode = BufferedFailedAcknowledgementLeafProxyMode)
     or (Mode = BufferedSuccessfulAcknowledgementLeafProxyMode)
     or (Mode = CleanAcknowledgementExitProxyMode) then
    Exit(RunAcknowledgementLeaf(Mode, PIDFile));
  if Mode = InheritedChannelProbeProxyMode then
  begin
    InstallProcessTreeSignalForwarding;
    PublishReadablePayload(PIDFile, IntToStr(GetProcessID));
    Sleep(LongRunningFixtureMilliseconds);
    Exit(0);
  end;
  if ((Mode = SuccessfulAcknowledgementCompilerProxyMode)
      or (Mode = FailedAcknowledgementCompilerProxyMode))
     and SameText(SourceFile, 'A.Slow.Test.pas') then
    Exit(RunAcknowledgementOwner(Mode, PIDFile));
  if (Mode = SuccessfulAcknowledgementCompilerProxyMode)
     or (Mode = FailedAcknowledgementCompilerProxyMode) then
  begin
    Started := Now;
    while ((not PayloadIsReadable(PIDFile + '-owner'))
      or (not PayloadIsReadable(PIDFile + '-descendant')))
      and ((Now - Started) * SecondsPerDay
        < ProcessStartupCeilingSeconds) do
      Sleep(ProcessPollMilliseconds);
    if (not PayloadIsReadable(PIDFile + '-owner'))
       or (not PayloadIsReadable(PIDFile + '-descendant')) then
    begin
      WriteLn(StdErr, 'acknowledgement owner startup barrier timed out');
      Exit(2);
    end;
    Exit(0);
  end;

  {$IFDEF UNIX}
  if Mode = IgnoreTerminateCompilerProxyMode then
    FpSignal(SIGTERM, SignalHandler(SIG_IGN));
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  if Mode = WindowsIgnoreControlCompilerProxyMode then
    if not Windows.SetConsoleCtrlHandler(@IgnoreWindowsConsoleControl,
      True) then Exit(2);
  {$ENDIF}
  if (Mode = MissingAcknowledgementSiblingCompilerProxyMode)
     and not SameText(SourceFile, 'B.Error.Test.pas') then
    Exit(RunMissingAcknowledgementSiblingProxy(PIDFile, SourceFile));
  if Mode = MissingAcknowledgementCompilerProxyMode then
  begin
    InstallProcessTreeSignalForwarding;
    CloseInheritedStatusHandle;
  end;
  if (Mode = SlowCompilerProxyMode)
     or (Mode = IgnoreTerminateCompilerProxyMode)
     or ((Mode = MissingAcknowledgementCompilerProxyMode)
       and SameText(SourceFile, 'A.Slow.Test.pas'))
     {$IFDEF MSWINDOWS}
     or (Mode = WindowsIgnoreControlCompilerProxyMode)
     {$ENDIF}
     or ((Mode = WorkerErrorCompilerProxyMode)
       and SameText(SourceFile, 'A.Slow.Test.pas')) then
  begin
    if Mode = IgnoreTerminateCompilerProxyMode then
      PublishReadablePayload(PIDFile + NestedCompilerStartedAtSuffix,
        UIntToStr(GetTickCount64));
    PublishReadablePayload(PIDFile, IntToStr(GetProcessID));
    Sleep(LongRunningFixtureMilliseconds);
    if Mode = IgnoreTerminateCompilerProxyMode then
    begin
      { Reaching the safety exit means cancellation failed to reap the proxy. }
      WriteTextFile(PIDFile + NestedCompilerNaturalExitSuffix,
        UIntToStr(GetTickCount64));
    end;
    Exit(0);
  end;

  if (Mode = WorkerErrorCompilerProxyMode)
     or (Mode = MissingAcknowledgementCompilerProxyMode)
     or (Mode = MissingAcknowledgementSiblingCompilerProxyMode) then
  begin
    { Returning compiler success without creating B.Error's binary makes its
      runtime TProcess.Execute raise, driving AbortWithError while A is live. }
    Started := Now;
    if Mode = MissingAcknowledgementSiblingCompilerProxyMode then
    begin
      if not WaitForSiblingAcknowledgementMarkers(PIDFile) then
      begin
        WriteLn(StdErr, 'sibling compiler startup barrier timed out');
        Exit(2);
      end;
      WriteTextFile(PIDFile + SiblingFailureReadySuffix,
        UIntToStr(GetTickCount64));
    end
    else
    begin
      while not PayloadIsReadable(PIDFile)
        and ((Now - Started) * SecondsPerDay
          < ProcessStartupCeilingSeconds) do
        Sleep(ProcessPollMilliseconds);
      if not PayloadIsReadable(PIDFile) then
      begin
        WriteLn(StdErr, 'compiler proxy startup barrier timed out');
        Exit(2);
      end;
    end;
    Exit(0);
  end;
  Result := 1;
end;

{$IFDEF UNIX}
procedure TTestScheduling.TestExecFailureReportsStartFailureAndKeepsExit127;
var
  CommandResult: TLwptResult;
  ExpectedReason, ExpectedStartDetail, LogLines, ReportPath,
    ReportText: string;
  RunPass: Integer;
begin
  ResetProject(0);
  WriteTextFile(FScratch + '/tests/A.NoExec.Test.pas',
    'program NoExecFixture; begin end.'#10);
  WriteTextFile(FScratch + '/tests/B.Exit127.Test.pas',
    'program Exit127Fixture; begin Halt(127); end.'#10);
  ExpectedReason := SysErrorMessage(ESysEACCES);
  ExpectedStartDetail := 'start failed: ' + ExpectedReason;
  ReportPath := FScratch + '-exec-failure-report.json';

  { Run twice: first populates the shared test cache, second exercises the
    cache-hit path where the job log already carries a cache-hit line. }
  try
    for RunPass := 1 to 2 do
    begin
      CommandResult := RunTestsWithCompilerProxy(
        ['--jobs=2', '--report', ReportPath], ExecFailureCompilerProxyMode, '');
      Expect<Integer>(CommandResult.ExitCode).ToBe(1);
      Expect<Boolean>(Pos('FAIL tests/A.NoExec.Test.pas ('
        + ExpectedStartDetail + ';', SlashNorm(CommandResult.Stdout)) > 0)
        .ToBe(True);
      Expect<Boolean>(Pos('A.NoExec.Test.pas ... FAIL ('
        + ExpectedStartDetail + ')', SlashNorm(CommandResult.Stdout)) > 0)
        .ToBe(True);
      Expect<Boolean>(Pos('A.NoExec.Test.pas ... FAIL (exit 127)',
        SlashNorm(CommandResult.Stdout)) > 0).ToBe(False);
      Expect<Boolean>(Pos('B.Exit127.Test.pas ... FAIL (exit 127)',
        SlashNorm(CommandResult.Stdout)) > 0).ToBe(True);
      Expect<Boolean>(Pos('scheduler error:', CommandResult.Stderr) > 0)
        .ToBe(False);
      Expect<Integer>(SessionLogOccurrenceCount(CommandResult,
        ExpectedStartDetail, LogLines)).ToBe(1);
      ReportText := ReadBinaryFile(ReportPath);
      Expect<Boolean>(Pos(
        '"path":"tests/A.NoExec.Test.pas","status":"run-failed","exitCode":null',
        ReportText) > 0).ToBe(True);
      Expect<Boolean>(Pos(
        '"path":"tests/B.Exit127.Test.pas","status":"run-failed","exitCode":127',
        ReportText) > 0).ToBe(True);
      if RunPass = 2 then
        Expect<Integer>(SessionLogOccurrenceCount(CommandResult,
          'cache hit: sha256:', LogLines)).ToBe(2);
    end;
  finally
    if FileExists(ReportPath) then SysUtils.DeleteFile(ReportPath);
  end;
end;

procedure TTestScheduling.TestCompilerExecFailureFailsJobWithoutAbortingScheduler;
var
  CommandResult: TLwptResult;
  CompilerScript, ExpectedStartDetail, LogLines, ProbeMarker, ReportPath,
    ReportText: string;
  Environment: array of string;
begin
  ResetProject(0);
  WriteTextFile(FScratch + '/tests/A.CompileStartFail.Test.pas',
    'program CompileStartFailFixture; begin end.'#10);
  CompilerScript := FScratch + '-noexec-fpc.sh';
  ProbeMarker := CompilerScript + '.probed';
  ReportPath := FScratch + '-compiler-start-fail-report.json';
  ExpectedStartDetail := 'start failed: ' + SysErrorMessage(ESysEACCES);
  try
    { Answer both the startup and per-job compiler probes cleanly; after the
      second probe, drop execute permission so TTestScheduler.RunOne hits
      EACCES when launching the compiler process. }
    WriteTextFile(CompilerScript,
      '#!/bin/sh'#10
      + 'for arg in "$@"; do'#10
      + '  case "$arg" in'#10
      + '    -iV)'#10
      + '      echo "3.2.2 ' + GetBuildOS + ' ' + GetBuildArch + '"'#10
      + '      if [ -f "$0.probed" ]; then chmod 0644 "$0"; else touch "$0.probed"; fi'#10
      + '      exit 0 ;;'#10
      + '  esac'#10
      + 'done'#10
      + 'exit 1'#10);
    Expect<LongInt>(FpChmod(CompilerScript, &755)).ToBe(0);

    SetLength(Environment, 4);
    Environment[0] := WORKER_LEASE_TOKEN_ENV + '=';
    Environment[1] := WORKER_STATE_DIR_ENV + '=' + FScratch + '/worker-state';
    Environment[2] := WORKER_BUDGET_ENV + '=2';
    Environment[3] := CompilerExecutableEnvironment + '=' + CompilerScript;

    CommandResult := RunLwpt(['test', '--jobs=1', '--bail=0', '--report',
      ReportPath], FScratch, Environment);
    Expect<Integer>(CommandResult.ExitCode).ToBe(1);
    Expect<Boolean>(Pos('A.CompileStartFail.Test.pas ... COMPILE FAILED',
      SlashNorm(CommandResult.Stdout)) > 0).ToBe(True);
    Expect<Boolean>(Pos('scheduler error:', CommandResult.Stderr) > 0)
      .ToBe(False);
    Expect<Integer>(SessionLogOccurrenceCount(CommandResult,
      ExpectedStartDetail, LogLines)).ToBe(1);
    ReportText := ReadBinaryFile(ReportPath);
    Expect<Boolean>(Pos(
      '"path":"tests/A.CompileStartFail.Test.pas","status":"compile-failed","exitCode":null',
      ReportText) > 0).ToBe(True);
  finally
    if FileExists(ProbeMarker) then SysUtils.DeleteFile(ProbeMarker);
    if FileExists(CompilerScript) then SysUtils.DeleteFile(CompilerScript);
    if FileExists(ReportPath) then SysUtils.DeleteFile(ReportPath);
  end;
end;
{$ENDIF}

procedure TTestScheduling.SetupTests;
begin
  Test('default jobs overlap', TestDefaultJobsOverlap);
  Test('cache unavailable diagnostic is bounded and single-line',
    TestCacheUnavailableDiagnosticIsBoundedSingleLine);
  Test('diagnostic lines neutralize eight-bit controls and invalid UTF-8',
    TestDiagnosticLinesNeutralizeEightBitControls);
  Test('diagnostic lines truncate whole characters within the limit',
    TestDiagnosticLinesTruncateWholeCharactersWithinLimit);
  Test('inventory output tail keeps the last ten non-blank lines',
    TestOutputTailKeepsLastTenNonBlankLines);
  Test('prepared cache failures report source decisions and fingerprints',
    TestPreparedCacheFailureReportsSourceDecisions);
  Test('--jobs=1 runs in source order', TestJobsOneRunsInSourceOrder);
  Test('one producer covers shared units while independent compiles proceed', TestUnitCompiles);
  Test('waiting compilers hand off once or run privately after a refused store', TestUnitHandoff);
  Test('shutdown wakes a heartbeat before its long interval expires', TestHeartbeatShutdown);
  Test('priority changes claims and keeps results sorted and complete', TestPriorityOrder);
  Test('a positive bail threshold keeps the original queue', TestPriorityBail);
  Test('--bail=0 overrides manifest and runs all',
    TestBailZeroOverridesManifestAndRunsAll);
  Test('compile failure counts toward bail',
    TestCompileFailureCountsTowardBail);
  Test('bail terminates active and leaves pending unstarted',
    TestBailTerminatesActiveAndLeavesPendingUnstarted);
  Test('bail reaps nested ' + PROJECT_NAME
    + ' compiler that ignores SIGTERM',
    TestBailTerminatesNestedLWPTCompilerIgnoringSIGTERM);
  Test('worker error terminates another active process tree',
    TestWorkerErrorTerminatesActiveProcessTree);
  Test('successful nested termination acknowledgement completes cancellation',
    TestSuccessfulTerminationAcknowledgementCompletesCancellation);
  Test('successful acknowledgement has a separate final reap window',
    TestSuccessfulAcknowledgementHasSeparateReapWindow);
  Test('managed and unmanaged spawns share one critical section',
    TestManagedAndUnmanagedSpawnsShareCriticalSection);
  Test('already-exited registered process tree is a successful no-op',
    TestExitedRegisteredProcessTreeIsSuccessfulNoOp);
  Test('failed descendant termination acknowledgement propagates to ancestor',
    TestFailedNestedTerminationAcknowledgementFailsCancellation);
  Test('buffered FAILED acknowledgement survives the deadline check',
    TestBufferedFailedAcknowledgementSurvivesDeadline);
  Test('buffered REAPED acknowledgement survives the deadline check',
    TestBufferedSuccessfulAcknowledgementSurvivesDeadline);
  Test('missing nested termination acknowledgement fails cancellation',
    TestMissingTerminationAcknowledgementFailsCancellation);
  Test('registered sibling cancellations share one fanout',
    TestSiblingTerminationAcknowledgementsShareFanout);
  Test('process-tree protocol framing is bounded and incremental',
    TestProtocolFramingIsBoundedAndIncremental);
  Test('process failure survives delegation cleanup failure',
    TestProcessFailureSurvivesDelegationCleanupFailure);
  Test('a visible payload is not readable until its writer publishes it',
    TestVisiblePayloadIsNotReadableUntilPublished);
  {$IFDEF UNIX}
  Test('SIGINT reaps the active compiler tree',
    TestSIGINTTerminatesActiveProcessTree);
  Test('SIGTERM reaps the active compiler tree',
    TestSIGTERMTerminatesActiveProcessTree);
  Test('inherited acknowledgement channel rejects regular files',
    TestInheritedChannelRejectsRegularFiles);
  {$IF DEFINED(FREEBSD) OR DEFINED(DRAGONFLY) OR DEFINED(OPENBSD)}
  Skip('inherited acknowledgement channel rejects wrong pipe direction',
    TestInheritedChannelRejectsWrongPipeDirection,
    'both ends of a pipe can be read and written here');
  {$ELSE}
  Test('inherited acknowledgement channel rejects wrong pipe direction',
    TestInheritedChannelRejectsWrongPipeDirection);
  {$ENDIF}
  Test('acknowledgement control read is bounded for EOF and no data',
    TestAcknowledgementControlReadIsBounded);
  Test('subprocess drain does not wait for inherited pipe EOF',
    TestSubprocessDrainDoesNotWaitForInheritedPipeEOF);
  Test('exec failure reports start failure with reason while exit 127 stays exit 127',
    TestExecFailureReportsStartFailureAndKeepsExit127);
  Test('compiler exec failure fails job without aborting scheduler',
    TestCompilerExecFailureFailsJobWithoutAbortingScheduler);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Test('Ctrl-C reaps the active compiler Job Object',
    TestCtrlCTerminatesActiveProcessTree);
  Test('Ctrl-Break reaps the active compiler Job Object',
    TestCtrlBreakTerminatesActiveProcessTree);
  {$ENDIF}
  Test('silent jobs emit heartbeat and serialized progress',
    TestSilentJobEmitsHeartbeatAndProgress);
  Test('failures replay output and preserve isolated logs',
    TestFailureReplaysAndPreservesIsolatedLog);
  Test('verbose success logs never interleave',
    TestVerboseSuccessLogsNeverInterleave);
end;

begin
  {$IFDEF MSWINDOWS}
  if (ParamCount = 6)
     and (ParamStr(1) = WindowsConsoleControllerOption) then
    Halt(RunWindowsConsoleController);
  {$ENDIF}
  if GetEnvironmentVariable(ProcessTreeProxyModeEnvironment) <> '' then
    Halt(RunProcessTreeCompilerProxy);
  TestRunnerProgram.AddSuite(TTestScheduling.Create('TestScheduling'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

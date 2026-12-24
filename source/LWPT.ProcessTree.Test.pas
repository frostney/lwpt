{ Unix process-group isolation contract for managed process trees. The same
  executable acts as the spawned child and reports the process group it runs
  in, so the spawn cases observe the real kernel state after LWPT's setup.
  Scripted setpgid(2) outcomes and raw group-query results replay the Darwin
  race from #299 beneath the production classification, and pin the bounded
  retry and its pauses on both sides.

  On every platform, shutdown cases spawn the same executable as a child that
  installs signal forwarding and returns from its main program at once. The
  Tests.ShutdownProbe unit finalizes after every LWPT unit and fails the
  child if a forwarder thread is still alive, pinning #330: a forwarder left
  running while the runtime finalized crashed or hung short-lived commands.
  A clean child must print the probe's marker, which only a completed probe
  writes, so an emergency exit that skips finalization cannot pass; a
  falsification case holds the forwarders unstarted to prove it fails.
  Cancellation cases hold forwarder startup until a cancellation and the
  shutdown are both pending, and require the cancellation to be forwarded
  with its exit status rather than dropped by the stop. }
program LWPT.ProcessTree.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  cthreads,
  BaseUnix,
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Windows,
  {$ENDIF}
  Tests.ShutdownProbe, { before Classes, SysUtils and LWPT units: finalizes after them }
  Classes,
  Pipes,
  Process,
  SysUtils,

  LWPT.Command.Common,
  LWPT.Core,
  LWPT.ProcessRunner,
  LWPT.ProcessTree,
  TestingPascalLibrary,
  Tests.ProcessSupport;

const
  ReportGroupSwitch = '--process-tree-report-group';
  ShutdownChildSwitch = '--process-tree-shutdown-child';
  { The child returns from its main program the moment forwarding is
    installed, racing the forwarder's startup, or after the forwarder has had
    time to block. }
  ShutdownImmediately = 'immediate';
  ShutdownAfterSettling = 'settled';
  ShutdownSettleMilliseconds = 50;
  { Holds the forwarders unstarted for good, so shutdown's bounded join
    expires and the child takes the emergency exit. }
  ShutdownAbandoned = 'abandoned';
  { Queues a cancellation while forwarder startup is held until shutdown. }
  ShutdownWithPendingCancellation = 'pending-cancellation';
  {$IFDEF UNIX}
  ForkReceivesTerminate = 'fork-term';
  ForkReceivesInterrupt = 'fork-int';
  ForkWaitMilliseconds = 5000;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  { Managed child: waits for its parent's CANCEL frame while startup is held. }
  ShutdownWithPendingCancelFrame = 'pending-cancel-frame';
  ShutdownReadyLine = 'shutdown child ready';
  WindowsControlExitCode = Integer(LongWord($C000013A));
  CtrlBreakEvent = 1;
  CancelDescendantMilliseconds = 5000;
  CancelAcknowledgementMilliseconds = 10000;
  {$ENDIF}
  ShutdownChildExitCode = 42;
  ShutdownRunsPerMode = 10;
  ShutdownChildTimeoutMilliseconds = 30000;
  ShutdownPollMilliseconds = 10;
  ReporterTimeoutMilliseconds = 30000;
  ScriptedRejections = 2;
  AlwaysScripted = High(Integer);
  { The retry contract, stated independently of the production constants so
    a change on either side fails here. }
  RequiredGroupSetupAttempts = 5;
  RequiredRetryPauseMilliseconds = 1;
  MicrosecondsPerMillisecond = 1000;
  RequiredRetryPauseMicroseconds = RequiredRetryPauseMilliseconds
    * MicrosecondsPerMillisecond;
  { A process group no test process can lead: the system's first process. }
  ForeignProcessGroupID = 1;
  FailedQueryResult = -1;
  IsolationFailure = 'could not isolate process tree';
  { Pipe inheritance (#448). The sibling outlives every end-of-input bound
    by far, so a reader that only finishes when the sibling ends fails its
    bound instead of passing late. }
  {$IFDEF UNIX}
  EarlyCloseSwitch = '--process-tree-close-output';
  ExitCodeSwitch = '--process-tree-exit-code';
  {$ENDIF}
  StdinReaderSwitch = '--process-tree-read-stdin';
  LingeringSiblingSwitch = '--process-tree-linger';
  StdinReaderReadyLine = 'stdin reader ready';
  StdinReaderTriggerExitCode = 3;
  PipeChildLifetimeMilliseconds = 60000;
  StdinEndMilliseconds = 15000;
  PipePollMilliseconds = 10;
  { Sixteen times the largest default pipe capacity (16 pages of 64 KiB on
    Linux), so the writer still owns its copy of the reader's stdin when the
    sibling starts. The reader's queued-byte report proves it on every run. }
  WriterPayloadBytes = 16 * 1024 * 1024;
  StdinReaderQueuedPrefix = 'queued ';
  PipeProtectionFailurePrefix = 'could not protect child process pipes';
  {$IFDEF UNIX}
  { POSIX fixes FD_CLOEXEC at 1; Linux FPC's BaseUnix does not declare it. }
  PipeCloseOnExecFlag = 1;
  {$ENDIF}

type
  TSpawnResult = record
    ExitCode: Integer;
    ExitStatus: Integer;
    Stdout: string;
    Stderr: string;
    ErrorMessage: string;
  end;

  TProcessTreeShutdown = class(TTestSuite)
    {$IFDEF UNIX}
  private
    procedure ExpectChildSignal(const AMode: string);
    {$ENDIF}
  public
    procedure SetupTests; override;
    procedure TestUnmanagedChildJoinsForwarders;
    procedure TestManagedChildJoinsForwarders;
    procedure TestEmergencyExitFailsTheShutdownCheck;
    procedure TestPendingCancellationSurvivesShutdown;
    {$IFDEF UNIX}
    procedure TestChildTerminateBeforeExec;
    procedure TestChildInterruptBeforeExec;
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    procedure TestPendingCancelFrameSurvivesShutdown;
    {$ENDIF}
  end;

{$IFDEF UNIX}
function CRaise(const ASignal: LongInt): LongInt; cdecl;
  {$IFDEF LINUX}
  external 'c' name 'raise';
  {$ELSE}
  external name 'raise';
  {$ENDIF}
{$ENDIF}

{ Reads a snapshot of the bytes available at entry, never more, so a child
  that writes continuously cannot keep the caller from its deadline. }
function DrainPipe(const AStream: TInputPipeStream): string;
var
  Buffer: array[0..PROCESS_OUTPUT_BUFFER_SIZE - 1] of Byte;
  Available, BytesRead, ReadSize: Integer;
begin
  Result := '';
  Available := AStream.NumBytesAvailable;
  while Available > 0 do
  begin
    ReadSize := SizeOf(Buffer);
    if Available < ReadSize then ReadSize := Available;
    BytesRead := AStream.Read(Buffer[0], ReadSize);
    if BytesRead <= 0 then Break;
    AppendRawBytes(Result, Buffer[0], BytesRead);
    Dec(Available, BytesRead);
  end;
end;

{ Runs an unmanaged child under a deadline. Its merged output is drained
  while it runs; a child that outlives the deadline is killed and reported
  with what it wrote, so a hung shutdown fails the case instead of hanging
  the runner. }
procedure RunUnmanagedChild(const P: TProcess; var AResult: TSpawnResult);
var
  StartedAt: QWord;
begin
  P.Options := [poUsePipes, poStderrToOutPut];
  ExecuteUnmanagedProcess(P);
  StartedAt := GetTickCount64;
  while P.Running do
  begin
    AResult.Stdout := AResult.Stdout + DrainPipe(P.Output);
    if GetTickCount64 - StartedAt >= ShutdownChildTimeoutMilliseconds then
    begin
      TerminateChildProcess(P, AResult.Stdout, AResult.Stderr);
      AResult.ErrorMessage := Format(
        'shutdown child did not exit within %d ms; output: %s',
        [ShutdownChildTimeoutMilliseconds, AResult.Stdout]);
      Exit;
    end;
    Sleep(ShutdownPollMilliseconds);
  end;
  AResult.Stdout := AResult.Stdout + DrainPipe(P.Output);
  AResult.ExitCode := NormalisedExitCode(P);
  AResult.ExitStatus := P.ExitStatus;
end;

{ Spawns this executable in shutdown-child mode. A managed child runs under
  a process tree and inherits its acknowledgement channel, which on Windows
  adds the inherited-control forwarder; an unmanaged child has only the
  console-control or signal forwarder. }
function SpawnShutdownChild(const AManaged: Boolean;
  const AMode: string): TSpawnResult;
var
  Options: TLWPTProcessRunOptions;
  P: TProcess;
  Runner: TLWPTDuplexProcessRunner;
begin
  Result := Default(TSpawnResult);
  Result.ExitCode := -1;
  Result.ExitStatus := -1;
  P := TProcess.Create(nil);
  try
    P.Executable := ExpandFileName(ParamStr(0));
    P.Parameters.Add(ShutdownChildSwitch);
    P.Parameters.Add(AMode);
    if AManaged then
    begin
      Runner := TLWPTDuplexProcessRunner.Create(P);
      try
        Options := DefaultProcessRunOptions('process-tree shutdown child');
        Options.SeparateStandardError := True;
        Options.TimeoutMilliseconds := ShutdownChildTimeoutMilliseconds;
        try
          Result.ExitCode := Runner.Run('', Options, Result.Stdout,
            Result.Stderr);
        except
          on E: Exception do Result.ErrorMessage := E.Message;
        end;
      finally
        Runner.Free;
      end;
    end
    else
      RunUnmanagedChild(P, Result);
  finally
    P.Free;
  end;
end;

{ The regression's verdict: the child returned its own exit code, and the
  shutdown probe ran after every LWPT unit finalized and found no live
  forwarder. The marker is the positive evidence; an exit that skipped
  finalization keeps the exit code but never prints it. }
function ShutdownWasClean(const AResult: TSpawnResult): Boolean;
begin
  Result := (AResult.ErrorMessage = '')
    and (AResult.ExitCode = ShutdownChildExitCode)
    and (Pos(ShutdownProbeFailure, AResult.Stdout + AResult.Stderr) = 0)
    and (Trim(AResult.Stdout) = ShutdownProbeCleanMarker);
end;

procedure ExpectCleanShutdown(const AManaged: Boolean);
var
  ModeIndex, Run: Integer;
  R: TSpawnResult;
const
  Modes: array[0..1] of string = (ShutdownImmediately, ShutdownAfterSettling);
begin
  for ModeIndex := Low(Modes) to High(Modes) do
    for Run := 1 to ShutdownRunsPerMode do
    begin
      R := SpawnShutdownChild(AManaged, Modes[ModeIndex]);
      Expect<string>(R.ErrorMessage).ToBe('');
      Expect<string>(Trim(R.Stderr)).ToBe('');
      Expect<string>(Trim(R.Stdout)).ToBe(ShutdownProbeCleanMarker);
      Expect<Integer>(R.ExitCode).ToBe(ShutdownChildExitCode);
      if not ShutdownWasClean(R) then Exit;
    end;
end;

procedure TProcessTreeShutdown.TestUnmanagedChildJoinsForwarders;
begin
  ExpectCleanShutdown(False);
end;

procedure TProcessTreeShutdown.TestManagedChildJoinsForwarders;
begin
  ExpectCleanShutdown(True);
end;

{ Falsifies the verdict: a child whose forwarders never stop takes the
  emergency exit, which keeps its exit code and writes nothing, and the
  regression must reject exactly that outcome. }
procedure TProcessTreeShutdown.TestEmergencyExitFailsTheShutdownCheck;
var
  R: TSpawnResult;
begin
  R := SpawnShutdownChild(False, ShutdownAbandoned);
  Expect<string>(R.ErrorMessage).ToBe('');
  Expect<Integer>(R.ExitCode).ToBe(ShutdownChildExitCode);
  Expect<string>(Trim(R.Stdout)).ToBe('');
  Expect<Boolean>(ShutdownWasClean(R)).ToBe(False);
end;

{ A cancellation accepted before shutdown must still be forwarded even when
  the forwarder only starts after the stop was requested. }
procedure TProcessTreeShutdown.TestPendingCancellationSurvivesShutdown;
var
  R: TSpawnResult;
begin
  R := SpawnShutdownChild(False, ShutdownWithPendingCancellation);
  Expect<string>(R.ErrorMessage).ToBe('');
  Expect<Boolean>(Pos(ShutdownProbeCleanMarker, R.Stdout) > 0).ToBe(False);
  {$IFDEF UNIX}
  { The forwarder re-raises SIGTERM with the default disposition. }
  Expect<Boolean>(wifsignaled(R.ExitStatus)).ToBe(True);
  Expect<Integer>(wtermsig(R.ExitStatus)).ToBe(SIGTERM);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Expect<Integer>(R.ExitCode).ToBe(WindowsControlExitCode);
  {$ENDIF}
end;

{$IFDEF MSWINDOWS}
{ The managed variant: the parent's CANCEL frame is waiting when shutdown
  starts, so the inherited-control forwarder must still read it, report
  REAPED within the frame's deadline, and end with the control exit code. }
procedure TProcessTreeShutdown.TestPendingCancelFrameSurvivesShutdown;
var
  Output, CancelFailure: string;
  Options: TLWPTProcessRunOptions;
  P: TProcess;
  Runner: TLWPTDuplexProcessRunner;
  StartedAt: QWord;
begin
  Output := '';
  CancelFailure := '';
  P := TProcess.Create(nil);
  try
    P.Executable := ExpandFileName(ParamStr(0));
    P.Parameters.Add(ShutdownChildSwitch);
    P.Parameters.Add(ShutdownWithPendingCancelFrame);
    Runner := TLWPTDuplexProcessRunner.Create(P);
    try
      Options := DefaultProcessRunOptions('process-tree shutdown child');
      Options.SeparateStandardError := True;
      Runner.Start(Options);
      StartedAt := GetTickCount64;
      while (Pos(ShutdownReadyLine, Output) = 0) and P.Running
        and (GetTickCount64 - StartedAt < ShutdownChildTimeoutMilliseconds) do
      begin
        Output := Output + DrainPipe(P.Output);
        Sleep(ShutdownPollMilliseconds);
      end;
      Expect<Boolean>(Pos(ShutdownReadyLine, Output) > 0).ToBe(True);
      try
        Runner.BeginCancel(GetTickCount64 + CancelDescendantMilliseconds,
          GetTickCount64 + CancelAcknowledgementMilliseconds);
        Runner.CompleteCancel;
      except
        on E: Exception do CancelFailure := E.Message;
      end;
      if P.Running then TerminateChildProcess(P);
      Expect<string>(CancelFailure).ToBe('');
      Expect<Integer>(NormalisedExitCode(P)).ToBe(WindowsControlExitCode);
    finally
      Runner.Free;
    end;
  finally
    P.Free;
  end;
end;
{$ENDIF}

{$IFDEF UNIX}
procedure TProcessTreeShutdown.ExpectChildSignal(const AMode: string);
var
  R: TSpawnResult;
begin
  R := SpawnShutdownChild(False, AMode);
  if not ShutdownWasClean(R) then
    Fail(Format('%s parent exit %d (wait status %d), expected %d and clean shutdown. %s %s',
      [AMode, R.ExitCode, R.ExitStatus, ShutdownChildExitCode, R.ErrorMessage,
       Trim(R.Stdout + R.Stderr)]));
  Expect<Integer>(R.ExitCode).ToBe(ShutdownChildExitCode);
end;

procedure TProcessTreeShutdown.TestChildTerminateBeforeExec;
begin
  ExpectChildSignal(ForkReceivesTerminate);
end;

procedure TProcessTreeShutdown.TestChildInterruptBeforeExec;
begin
  ExpectChildSignal(ForkReceivesInterrupt);
end;
{$ENDIF}

procedure TProcessTreeShutdown.SetupTests;
begin
  Test('unmanaged child joins its forwarders before the runtime finalizes',
    TestUnmanagedChildJoinsForwarders);
  Test('managed child joins its forwarders before the runtime finalizes',
    TestManagedChildJoinsForwarders);
  Test('an emergency exit fails the shutdown check',
    TestEmergencyExitFailsTheShutdownCheck);
  Test('a cancellation pending at shutdown is still forwarded',
    TestPendingCancellationSurvivesShutdown);
  {$IFDEF UNIX}
  Test('a child receiving SIGTERM before exec leaves its parent running',
    TestChildTerminateBeforeExec);
  Test('a child receiving SIGINT before exec leaves its parent running',
    TestChildInterruptBeforeExec);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Test('a CANCEL frame pending at shutdown is still acknowledged',
    TestPendingCancelFrameSurvivesShutdown);
  {$ENDIF}
end;

{ Pipe inheritance between concurrent children (#448). The parent's end of a
  child's pipe must never be copied into a sibling spawned while it is open:
  a sibling holding a copy of a stdin write end keeps that stdin from
  reaching end-of-file until the sibling exits. The reader child waits for a
  trigger file, then reads standard input to end-of-file and prints the byte
  count; the sibling stays alive until a stop file appears. Each case closes
  the reader's input while the sibling still runs and requires the reader to
  finish well before the sibling would end on its own. }
type
  TProcessTreePipeInheritance = class(TTestSuite)
  public
    procedure SetupTests;  override;
    procedure TestManagedChildSeesEndOfInput;
    procedure TestUnmanagedChildSeesEndOfInput;
    procedure TestWriterCopySeesEndOfInput;
    {$IFDEF UNIX}
    procedure TestProtectionFailureEndsTheChild;
    procedure TestEarlyOutputClose;
    {$ENDIF}
  end;

var
  PipeSignalSequence: Integer;
  { The writer case starts its sibling from the output callback, which only
    takes plain procedures, so its state lives here. }
  WriterSibling: TProcess;
  WriterSiblingTrigger: string;
  WriterSiblingStarted: Boolean;
  WriterSiblingError: string;

{ A fresh path for a trigger or stop file; the file does not exist yet. }
function NewPipeSignalPath(const AKind: string): string;
begin
  Inc(PipeSignalSequence);
  Result := IncludeTrailingPathDelimiter(GetTempDir(False)) + PROGRAM_NAME
    + '-pipe-inheritance-' + IntToStr(GetProcessID) + '-'
    + IntToStr(PipeSignalSequence) + '.' + AKind;
  if FileExists(Result) then SysUtils.DeleteFile(Result);
end;

procedure CreateSignalFile(const APath: string);
begin
  FileClose(FileCreate(APath));
end;

function WaitForSignalFile(const APath: string): Boolean;
var
  StartedAt: QWord;
begin
  StartedAt := GetTickCount64;
  while not FileExists(APath) do
  begin
    if GetTickCount64 - StartedAt >= PipeChildLifetimeMilliseconds then
      Exit(False);
    Sleep(PipePollMilliseconds);
  end;
  Result := True;
end;

{ Child mode: announce, wait for the trigger, report the bytes already
  queued on standard input, then count it to end-of-file. Nothing is read
  before the trigger, so the queued count is everything the parent wrote
  until then. Without the trigger it exits with a distinct code. }
procedure RunStdinReader(const ATrigger: string);
var
  Buffer: array[0..4095] of Byte;
  Count: LongInt;
  StandardInput: TInputPipeStream;
  Total: Int64;
begin
  WriteLn(StdinReaderReadyLine);
  Flush(Output);
  if not WaitForSignalFile(ATrigger) then Halt(StdinReaderTriggerExitCode);
  StandardInput := TInputPipeStream.Create(StdInputHandle);
  try
    WriteLn(StdinReaderQueuedPrefix, StandardInput.NumBytesAvailable);
    Total := 0;
    repeat
      Count := StandardInput.Read(Buffer[0], SizeOf(Buffer));
      if Count > 0 then Inc(Total, Count);
    until Count <= 0;
  finally
    StandardInput.Free;
  end;
  WriteLn(Total);
end;

{ Child mode: stay alive until the stop file appears, within a lifetime far
  beyond any case's end-of-input bound. }
procedure RunLingeringSibling(const AStop: string);
begin
  WaitForSignalFile(AStop);
end;

function NewPipeChild(const AMode, ASignalPath: string): TProcess;
begin
  Result := TProcess.Create(nil);
  Result.Executable := ExpandFileName(ParamStr(0));
  Result.Parameters.Add(AMode);
  Result.Parameters.Add(ASignalPath);
end;

{ Starts the sibling through the other guarded spawn path, so every case
  spawns through both. }
function StartLingeringSibling(const AStop: string): TProcess;
begin
  Result := NewPipeChild(LingeringSiblingSwitch, AStop);
  try
    Result.Options := [poUsePipes, poStderrToOutPut];
    ExecuteUnmanagedProcess(Result);
  except
    Result.Free;
    raise;
  end;
end;

procedure StopLingeringSibling(var ASibling: TProcess; const AStop: string);
begin
  if Assigned(ASibling) then
  begin
    CreateSignalFile(AStop);
    ReapChild(ASibling, PipeChildLifetimeMilliseconds);
    FreeAndNil(ASibling);
  end;
  if FileExists(AStop) then SysUtils.DeleteFile(AStop);
end;

function OutputHasLine(const AOutput, ALine: string): Boolean;
var
  Lines: TStringList;
begin
  Lines := TStringList.Create;
  try
    Lines.Text := AOutput;
    Result := Lines.IndexOf(ALine) >= 0;
  finally
    Lines.Free;
  end;
end;

{ The byte count the reader found queued on its stdin at the trigger, or -1
  when it did not report one. }
function ReaderQueuedBytes(const AOutput: string): Int64;
var
  Index: Integer;
  Lines: TStringList;
begin
  Result := -1;
  Lines := TStringList.Create;
  try
    Lines.Text := AOutput;
    for Index := 0 to Lines.Count - 1 do
      if Pos(StdinReaderQueuedPrefix, Lines[Index]) = 1 then
        Exit(StrToInt64Def(Copy(Lines[Index],
          Length(StdinReaderQueuedPrefix) + 1, MaxInt), -1));
  finally
    Lines.Free;
  end;
end;

{ The parent's ends of a started child's pipes: close-on-exec on Unix,
  non-inheritable on Windows. }
function ParentPipeEndProtected(const AHandle: THandle): Boolean;
{$IFDEF MSWINDOWS}
var
  Flags: DWORD;
{$ENDIF}
begin
  {$IFDEF UNIX}
  Result := (FpFcntl(AHandle, F_GETFD) and PipeCloseOnExecFlag) <> 0;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Flags := 0;
  Result := Windows.GetHandleInformation(AHandle, @Flags)
    and ((Flags and Windows.HANDLE_FLAG_INHERIT) = 0);
  {$ENDIF}
end;

{ Read before the input closes and asserted after the behaviour, so a
  regression still shows whether the reader saw end-of-input. }
function ParentPipeEndsProtected(const AProcess: TProcess): Boolean;
begin
  Result := ParentPipeEndProtected(AProcess.Input.Handle)
    and ParentPipeEndProtected(AProcess.Output.Handle)
    and ParentPipeEndProtected(AProcess.Stderr.Handle);
end;

function PipeRunOptions: TLWPTProcessRunOptions;
begin
  Result := DefaultProcessRunOptions('pipe inheritance reader');
  Result.SeparateStandardError := True;
  Result.TimeoutMilliseconds := StdinEndMilliseconds;
end;

{ A managed reader, started by TLWPTProcessTree.Execute through the runner,
  keeps its own stdin: the sibling starts while that stdin is open, and
  closing it must still end the reader. }
procedure TProcessTreePipeInheritance.TestManagedChildSeesEndOfInput;
var
  EndsProtected: Boolean;
  ErrorMessage, ReaderStderr, ReaderStdout, Stop, Trigger: string;
  ReaderExitCode: Integer;
  Reader, Sibling: TProcess;
  Runner: TLWPTDuplexProcessRunner;
begin
  Trigger := NewPipeSignalPath('trigger');
  Stop := NewPipeSignalPath('stop');
  CreateSignalFile(Trigger);
  Sibling := nil;
  ErrorMessage := '';
  ReaderExitCode := -1;
  Reader := NewPipeChild(StdinReaderSwitch, Trigger);
  try
    Runner := TLWPTDuplexProcessRunner.Create(Reader);
    try
      Runner.Start(PipeRunOptions);
      EndsProtected := ParentPipeEndsProtected(Reader);
      Sibling := StartLingeringSibling(Stop);
      try
        { Empty input: Communicate closes the original stdin handle. }
        ReaderExitCode := Runner.Communicate('', PipeRunOptions,
          ReaderStdout, ReaderStderr);
      except
        on E: Exception do ErrorMessage := E.Message;
      end;
      Expect<string>(ErrorMessage).ToBe('');
      Expect<Integer>(ReaderExitCode).ToBe(0);
      Expect<Boolean>(OutputHasLine(ReaderStdout, '0')).ToBe(True);
      Expect<Boolean>(Sibling.Running).ToBe(True);
      Expect<Boolean>(EndsProtected).ToBe(True);
    finally
      Runner.Free;
    end;
  finally
    StopLingeringSibling(Sibling, Stop);
    Reader.Free;
    SysUtils.DeleteFile(Trigger);
  end;
end;

{ The same contract for a reader started by ExecuteUnmanagedProcess. }
procedure TProcessTreePipeInheritance.TestUnmanagedChildSeesEndOfInput;
var
  EndsProtected, Exited: Boolean;
  ReaderStderr, ReaderStdout, Stop, Trigger: string;
  Reader, Sibling: TProcess;
begin
  Trigger := NewPipeSignalPath('trigger');
  Stop := NewPipeSignalPath('stop');
  CreateSignalFile(Trigger);
  Sibling := nil;
  ReaderStdout := '';
  ReaderStderr := '';
  Reader := NewPipeChild(StdinReaderSwitch, Trigger);
  try
    Reader.Options := [poUsePipes];
    ExecuteUnmanagedProcess(Reader);
    try
      EndsProtected := ParentPipeEndsProtected(Reader);
      Sibling := StartLingeringSibling(Stop);
      Reader.CloseInput;
      Exited := WaitForChildExit(Reader, ReaderStdout, ReaderStderr,
        StdinEndMilliseconds);
      Expect<Boolean>(Exited).ToBe(True);
      Expect<Boolean>(Sibling.Running).ToBe(True);
      Expect<Integer>(ChildProcessExitCode(Reader)).ToBe(0);
      Expect<Boolean>(OutputHasLine(ReaderStdout, '0')).ToBe(True);
      Expect<Boolean>(EndsProtected).ToBe(True);
    finally
      StopLingeringSibling(Sibling, Stop);
      Reader.CloseInput;
      ReapChild(Reader, StdinEndMilliseconds);
    end;
  finally
    Reader.Free;
    SysUtils.DeleteFile(Trigger);
  end;
end;

{ Starts the sibling once the reader has announced itself. By then the
  runner has closed the original stdin handle and its writer thread owns the
  only write end: a duplicate, blocked because the payload exceeds the pipe
  capacity and the reader does not read before the trigger. The case checks
  that precondition from the reader's queued-byte report. }
procedure StartSiblingOnReaderOutput(const AData: RawByteString;
  const AStandardError: Boolean);
begin
  if WriterSiblingStarted or AStandardError then Exit;
  WriterSiblingStarted := True;
  try
    WriterSibling := StartLingeringSibling(WriterSiblingTrigger + '.stop');
  except
    on E: Exception do WriterSiblingError := E.Message;
  end;
  CreateSignalFile(WriterSiblingTrigger);
end;

{ The writer's duplicate of the child's stdin must not leak into a sibling
  either: once the writer closes it, the reader must see end-of-file. }
procedure TProcessTreePipeInheritance.TestWriterCopySeesEndOfInput;
var
  ErrorMessage, Payload, ReaderStderr, ReaderStdout, Stop: string;
  ReaderExitCode: Integer;
  Options: TLWPTProcessRunOptions;
  Reader: TProcess;
  Runner: TLWPTDuplexProcessRunner;
begin
  WriterSiblingTrigger := NewPipeSignalPath('trigger');
  Stop := WriterSiblingTrigger + '.stop';
  if FileExists(Stop) then SysUtils.DeleteFile(Stop);
  WriterSibling := nil;
  WriterSiblingStarted := False;
  WriterSiblingError := '';
  ErrorMessage := '';
  ReaderExitCode := -1;
  Payload := StringOfChar('x', WriterPayloadBytes);
  Reader := NewPipeChild(StdinReaderSwitch, WriterSiblingTrigger);
  try
    Runner := TLWPTDuplexProcessRunner.Create(Reader);
    try
      Options := PipeRunOptions;
      Options.OnOutputChunk := StartSiblingOnReaderOutput;
      Runner.Start(Options);
      try
        ReaderExitCode := Runner.Communicate(Payload, Options,
          ReaderStdout, ReaderStderr);
      except
        on E: Exception do ErrorMessage := E.Message;
      end;
      Expect<Boolean>(Runner.UsedStandardInputWriter).ToBe(True);
      Expect<Boolean>(WriterSiblingStarted).ToBe(True);
      Expect<string>(WriterSiblingError).ToBe('');
      Expect<string>(ErrorMessage).ToBe('');
      Expect<Integer>(ReaderExitCode).ToBe(0);
      Expect<Boolean>(OutputHasLine(ReaderStdout, IntToStr(WriterPayloadBytes)))
        .ToBe(True);
      { Precondition, proven rather than assumed from a pipe size: less than
        the payload was queued at the trigger, so the writer had not finished
        and still held its copy when the sibling started before it. }
      Expect<Boolean>(ReaderQueuedBytes(ReaderStdout) >= 0).ToBe(True);
      Expect<Boolean>(ReaderQueuedBytes(ReaderStdout) < WriterPayloadBytes)
        .ToBe(True);
      Expect<Boolean>(Assigned(WriterSibling) and WriterSibling.Running)
        .ToBe(True);
    finally
      Runner.Free;
    end;
  finally
    StopLingeringSibling(WriterSibling, Stop);
    Reader.Free;
    SysUtils.DeleteFile(WriterSiblingTrigger);
  end;
end;

{$IFDEF UNIX}
procedure RunEarlyCloseChild;
var
  OutputInfo, Info: Stat;
  FD: Integer;
begin
  { FPC can leave another copy of the pipe writer open across exec.
    Close those copies too, or the parent sees EOF only at child exit. }
  if FpFStat(StdOutputHandle, OutputInfo) <> 0 then Halt(1);
  for FD := 3 to 1023 do
    if (FpFStat(FD, Info) = 0) and (Info.st_dev = OutputInfo.st_dev)
      and (Info.st_ino = OutputInfo.st_ino) then FpClose(FD);
  if FpClose(StdOutputHandle) <> 0 then Halt(1);
  Sleep(150);
  WriteLn(ErrOutput, 'still running');
end;

procedure TProcessTreePipeInheritance.TestEarlyOutputClose;
var
  Child: TProcess;
  Runner: TLWPTDuplexProcessRunner;
  OutText, ErrText: string;
  Started: QWord;
begin
  Child := NewPipeChild(EarlyCloseSwitch, '');
  try
    Runner := TLWPTDuplexProcessRunner.Create(Child);
    try
      IdlePollsForTesting := 0;
      Started := GetTickCount64;
      Expect<Integer>(Runner.Run('', PipeRunOptions, OutText, ErrText)).ToBe(0);
      Expect<Boolean>(OutputHasLine(ErrText, 'still running')).ToBe(True);
      { A closed pipe can report both readable and hung up. Allow ten
        times the normal poll rate, plus startup and final delivery. }
      Expect<Boolean>(IdlePollsForTesting < GetTickCount64 - Started + 100).ToBe(True);
    finally
      Runner.Free;
    end;
  finally
    Child.Free;
  end;
end;

{ A pipe end that cannot be made close-on-exec fails the spawn: the child is
  ended and reaped, and the error names the cause, on both guarded paths
  and for the writer's duplicate. }
procedure TProcessTreePipeInheritance.TestProtectionFailureEndsTheChild;
var
  ErrorMessage, ReaderStderr, ReaderStdout, Trigger: string;
  Reader: TProcess;
  Runner: TLWPTDuplexProcessRunner;
begin
  Trigger := NewPipeSignalPath('trigger');
  try
    { Managed spawn. }
    ErrorMessage := '';
    Reader := NewPipeChild(StdinReaderSwitch, Trigger);
    try
      Runner := TLWPTDuplexProcessRunner.Create(Reader);
      try
        ProcessTreePipeProtectionErrorForTesting := ESysEBADF;
        try
          Runner.Start(PipeRunOptions);
        except
          on E: Exception do ErrorMessage := E.Message;
        end;
        ProcessTreePipeProtectionErrorForTesting := 0;
        Expect<Boolean>(Pos(PipeProtectionFailurePrefix, ErrorMessage) > 0)
          .ToBe(True);
        Expect<Boolean>(Reader.Running).ToBe(False);
      finally
        Runner.Free;
      end;
    finally
      Reader.Free;
    end;

    { Unmanaged spawn. }
    ErrorMessage := '';
    Reader := NewPipeChild(StdinReaderSwitch, Trigger);
    try
      Reader.Options := [poUsePipes];
      ProcessTreePipeProtectionErrorForTesting := ESysEBADF;
      try
        ExecuteUnmanagedProcess(Reader);
      except
        on E: Exception do ErrorMessage := E.Message;
      end;
      ProcessTreePipeProtectionErrorForTesting := 0;
      Expect<Boolean>(Pos(PipeProtectionFailurePrefix, ErrorMessage) > 0)
        .ToBe(True);
      Expect<Boolean>(Reader.Running).ToBe(False);
    finally
      Reader.Free;
    end;

    { The writer's duplicate: the runner ends the started tree. }
    ErrorMessage := '';
    Reader := NewPipeChild(StdinReaderSwitch, Trigger);
    try
      Runner := TLWPTDuplexProcessRunner.Create(Reader);
      try
        Runner.Start(PipeRunOptions);
        ProcessTreePipeProtectionErrorForTesting := ESysEBADF;
        try
          Runner.Communicate('input', PipeRunOptions, ReaderStdout,
            ReaderStderr);
        except
          on E: Exception do ErrorMessage := E.Message;
        end;
        ProcessTreePipeProtectionErrorForTesting := 0;
        Expect<Boolean>(Pos('could not prepare standard-input writer: '
          + PipeProtectionFailurePrefix, ErrorMessage) > 0).ToBe(True);
        Expect<Boolean>(WaitForChildExit(Reader, StdinEndMilliseconds))
          .ToBe(True);
      finally
        Runner.Free;
      end;
    finally
      ReapChild(Reader, PipeChildLifetimeMilliseconds);
      Reader.Free;
    end;
  finally
    ProcessTreePipeProtectionErrorForTesting := 0;
  end;
end;
{$ENDIF}

procedure TProcessTreePipeInheritance.SetupTests;
begin
  Test('a managed child sees end of input while a sibling runs',
    TestManagedChildSeesEndOfInput);
  Test('an unmanaged child sees end of input while a sibling runs',
    TestUnmanagedChildSeesEndOfInput);
  Test('the writer''s stdin copy does not leak into a sibling',
    TestWriterCopySeesEndOfInput);
  {$IFDEF UNIX}
  Test('an early stdout close leaves stderr readable without a busy wait',
    TestEarlyOutputClose);
  Test('a pipe end that cannot be protected ends the child and raises',
    TestProtectionFailureEndsTheChild);
  {$ENDIF}
end;

{$IFDEF UNIX}
{ Exercise the interval before even the first instruction of a child's
  fork callback. Only the new process receives the signal. Its parent
  checks the raw wait status and still has to finalize cleanly. }
function ForkSignalStayedLocal(const ASignal: LongInt): Boolean;
var
  Child, Reaped, ChildStatus, ErrorCode: LongInt;
  StartedAt: QWord;
  Escalated: Boolean;
begin
  Result := False;
  Child := FpFork;
  if Child < 0 then
  begin
    ErrorCode := FpGetErrNo;
    WriteLn(ErrOutput, 'fork failed with errno ', ErrorCode);
    Exit;
  end;
  if Child = 0 then
  begin
    FpKill(FpGetPid, ASignal);
    FpExit(1);
  end;
  StartedAt := GetTickCount64;
  Escalated := False;
  repeat
    Reaped := FpWaitPid(Child, @ChildStatus, WNOHANG);
    if Reaped = Child then
    begin
      Result := not Escalated and wifsignaled(ChildStatus) and (wtermsig(ChildStatus) = ASignal);
      if not Result then
        WriteLn(ErrOutput, 'child wait status ', ChildStatus, ', expected signal ', ASignal);
      Exit;
    end;
    if Reaped < 0 then
    begin
      ErrorCode := FpGetErrNo;
      if ErrorCode <> ESysEINTR then
      begin
        WriteLn(ErrOutput, 'waitpid failed with errno ', ErrorCode);
        Exit;
      end;
    end;
    if GetTickCount64 - StartedAt >= ForkWaitMilliseconds then
    begin
      if Escalated then
      begin
        WriteLn(ErrOutput, 'child did not exit after SIGKILL');
        Exit;
      end;
      WriteLn(ErrOutput, 'child did not exit after signal ', ASignal);
      FpKill(Child, SIGKILL);
      Escalated := True;
      StartedAt := GetTickCount64;
    end;
    Sleep(ShutdownPollMilliseconds);
  until False;
end;
{$ENDIF}

procedure RunShutdownChild;
{$IFDEF MSWINDOWS}
var
  StartedAt: QWord;
{$ENDIF}
begin
  ArmShutdownProbe(ProcessTreeLiveForwardersForTesting);
  if (ParamStr(2) = ShutdownWithPendingCancellation)
     {$IFDEF UNIX}
     or (ParamStr(2) = ForkReceivesTerminate)
     or (ParamStr(2) = ForkReceivesInterrupt)
     {$ENDIF}
     {$IFDEF MSWINDOWS}
     or (ParamStr(2) = ShutdownWithPendingCancelFrame)
     {$ENDIF} then
    ProcessTreeForwarderStartForTesting := fstAtShutdown
  else if ParamStr(2) = ShutdownAbandoned then
    ProcessTreeForwarderStartForTesting := fstNever;
  InstallProcessTreeSignalForwarding;
  {$IFDEF UNIX}
  { Drain the parent's pipe only at shutdown. An inherited write then
    has to beat the stop sentinel, regardless of thread scheduling. }
  if ((ParamStr(2) = ForkReceivesTerminate) and not ForkSignalStayedLocal(SIGTERM))
    or ((ParamStr(2) = ForkReceivesInterrupt) and not ForkSignalStayedLocal(SIGINT)) then
  begin
    ExitCode := 1;
    Exit;
  end;
  {$ENDIF}
  if ParamStr(2) = ShutdownAfterSettling then
    Sleep(ShutdownSettleMilliseconds);
  if ParamStr(2) = ShutdownWithPendingCancellation then
  begin
    {$IFDEF UNIX}
    { raise(3) runs the handler on this thread before it returns, so the
      signal is admitted and queued before shutdown begins. }
    CRaise(SIGTERM);
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    ProcessTreeDeliverConsoleControlForTesting(CtrlBreakEvent);
    {$ENDIF}
  end;
  {$IFDEF MSWINDOWS}
  if ParamStr(2) = ShutdownWithPendingCancelFrame then
  begin
    WriteLn(ShutdownReadyLine);
    Flush(Output);
    StartedAt := GetTickCount64;
    while not ProcessTreeInheritedControlPendingForTesting
      and (GetTickCount64 - StartedAt < ShutdownChildTimeoutMilliseconds) do
      Sleep(1);
  end;
  {$ENDIF}
  ExitCode := ShutdownChildExitCode;
end;

{$IFDEF UNIX}
type
  TProcessTreeIsolation = class(TTestSuite)
  public
    procedure BeforeEach; override;
    procedure AfterEach; override;
    procedure SetupTests; override;
    procedure TestChildLeadsItsOwnGroup;
    {$IFDEF DARWIN}
    procedure TestExitBeforeTermination;
    procedure TestGroupStillPresent;
    procedure TestForwardedExit;
    procedure TestForwardedGroupStillPresent;
    {$ENDIF}
    procedure TestChildToleratesEPERMAfterItsCallApplied;
    procedure TestParentToleratesEPERMAfterItsCallApplied;
    procedure TestParentRetriesUntilTheGroupExists;
    procedure TestParentAcceptsAQueriedLeader;
    procedure TestParentAcceptsAChildThatAlreadyExited;
    procedure TestParentRejectsOtherQueryFailures;
    procedure TestParentStopsAfterTheRequiredAttempts;
    procedure TestChildRetriesUntilItLeadsItsGroup;
    procedure TestChildAcceptsAQueriedLeader;
    procedure TestChildStopsAfterTheRequiredAttempts;
    procedure TestParentRaisesWhenTheGroupNeverAppears;
    procedure TestChildExitsWithSetupCodeWhenItCannotIsolate;
    procedure TestIneffectiveIsolationFails;
  end;

function SpawnReporter: TSpawnResult;
var
  Options: TLWPTProcessRunOptions;
  P: TProcess;
  Runner: TLWPTDuplexProcessRunner;
begin
  Result := Default(TSpawnResult);
  Result.ExitCode := -1;
  P := TProcess.Create(nil);
  try
    P.Executable := ExpandFileName(ParamStr(0));
    P.Parameters.Add(ReportGroupSwitch);
    Runner := TLWPTDuplexProcessRunner.Create(P);
    try
      Options := DefaultProcessRunOptions('process-tree isolation probe');
      Options.SeparateStandardError := True;
      Options.TimeoutMilliseconds := ReporterTimeoutMilliseconds;
      try
        Result.ExitCode := Runner.Run('', Options, Result.Stdout,
          Result.Stderr);
      except
        on E: Exception do Result.ErrorMessage := E.Message;
      end;
    finally
      Runner.Free;
    end;
  finally
    P.Free;
  end;
end;

procedure ExpectIsolatedChild(const AResult: TSpawnResult);
var
  Fields: TStringList;
begin
  Expect<string>(AResult.ErrorMessage).ToBe('');
  Expect<Integer>(AResult.ExitCode).ToBe(0);
  Fields := TStringList.Create;
  try
    Fields.Delimiter := ' ';
    Fields.DelimitedText := Trim(AResult.Stdout);
    Expect<Integer>(Fields.Count).ToBe(2);
    if Fields.Count = 2 then
      Expect<string>(Fields[1]).ToBe(Fields[0]);
  finally
    Fields.Free;
  end;
end;

{ In-process cases apply the child and parent sides to this test process,
  which LWPT's own runner already isolated, so the real setpgid(2) calls a
  script lets through leave its group unchanged. }
procedure ExpectLeadsOwnGroup;
begin
  Expect<Boolean>(FpGetpgrp = FpGetpid).ToBe(True);
end;

{ Rejects the first ACount setpgid(2) calls without effect, and reports the
  first ACount raw group queries as a group the target does not lead. }
procedure ScriptForeignGroup(var AScript: TLWPTProcessGroupScript;
  const ACount: Integer);
begin
  AScript.RejectedCalls := ACount;
  AScript.ScriptedQueries := ACount;
  AScript.QueryResult := ForeignProcessGroupID;
end;

procedure ScriptQueryFailure(var AScript: TLWPTProcessGroupScript;
  const AErrorCode: Integer);
begin
  AScript.RejectedCalls := AlwaysScripted;
  AScript.ScriptedQueries := AlwaysScripted;
  AScript.QueryResult := FailedQueryResult;
  AScript.QueryErrorCode := AErrorCode;
end;

{ Pauses occur only between attempts: one before each retry, none before the
  first call or after the last, each for the required timeout. }
procedure ExpectPausesBetween(const AScript: TLWPTProcessGroupScript;
  const ACalls: Integer);
var
  PauseIndex: Integer;
begin
  Expect<Integer>(AScript.Pauses).ToBe(ACalls - 1);
  for PauseIndex := 0 to AScript.Pauses - 1 do
    Expect<Integer>(AScript.PauseAfterCalls[PauseIndex]).ToBe(PauseIndex + 1);
  if AScript.Pauses > 0 then
    Expect<Integer>(AScript.PauseMicroseconds)
      .ToBe(RequiredRetryPauseMicroseconds);
end;

procedure ResetGroupScripts;
begin
  ProcessTreeChildGroupScript := Default(TLWPTProcessGroupScript);
  ProcessTreeParentGroupScript := Default(TLWPTProcessGroupScript);
end;

{ Start each case with real kernel behavior. }
procedure TProcessTreeIsolation.BeforeEach;
begin
  ResetGroupScripts;
end;

procedure TProcessTreeIsolation.AfterEach;
begin
  ResetGroupScripts;
end;

procedure TProcessTreeIsolation.TestChildLeadsItsOwnGroup;
begin
  ExpectIsolatedChild(SpawnReporter);
end;

procedure TProcessTreeIsolation.TestChildToleratesEPERMAfterItsCallApplied;
begin
  ProcessTreeChildGroupScript.RejectedCalls := AlwaysScripted;
  ProcessTreeChildGroupScript.RejectionTakesEffect := True;
  ExpectIsolatedChild(SpawnReporter);
end;

procedure TProcessTreeIsolation.TestParentToleratesEPERMAfterItsCallApplied;
begin
  ProcessTreeParentGroupScript.RejectedCalls := AlwaysScripted;
  ProcessTreeParentGroupScript.RejectionTakesEffect := True;
  ExpectIsolatedChild(SpawnReporter);
  Expect<Integer>(ProcessTreeParentGroupScript.Calls).ToBe(1);
  Expect<Integer>(ProcessTreeParentGroupScript.Queries).ToBe(1);
end;

procedure TProcessTreeIsolation.TestParentRetriesUntilTheGroupExists;
var
  ErrorCode: Integer;
begin
  ExpectLeadsOwnGroup;
  ScriptForeignGroup(ProcessTreeParentGroupScript, ScriptedRejections);
  Expect<Boolean>(IsolateChildProcessGroup(FpGetpid, ErrorCode)).ToBe(True);
  Expect<Integer>(ProcessTreeParentGroupScript.Calls)
    .ToBe(ScriptedRejections + 1);
  Expect<Integer>(ProcessTreeParentGroupScript.Queries)
    .ToBe(ScriptedRejections);
  ExpectPausesBetween(ProcessTreeParentGroupScript, ScriptedRejections + 1);
end;

procedure TProcessTreeIsolation.TestParentAcceptsAQueriedLeader;
var
  ErrorCode: Integer;
begin
  ProcessTreeParentGroupScript.RejectedCalls := AlwaysScripted;
  ProcessTreeParentGroupScript.ScriptedQueries := AlwaysScripted;
  ProcessTreeParentGroupScript.QueryResult := FpGetpid;
  Expect<Boolean>(IsolateChildProcessGroup(FpGetpid, ErrorCode)).ToBe(True);
  Expect<Integer>(ProcessTreeParentGroupScript.Calls).ToBe(1);
  ExpectPausesBetween(ProcessTreeParentGroupScript, 1);
end;

procedure TProcessTreeIsolation.TestParentAcceptsAChildThatAlreadyExited;
var
  ErrorCode: Integer;
begin
  ScriptQueryFailure(ProcessTreeParentGroupScript, ESysESRCH);
  Expect<Boolean>(IsolateChildProcessGroup(FpGetpid, ErrorCode)).ToBe(True);
  Expect<Integer>(ProcessTreeParentGroupScript.Calls).ToBe(1);
  ExpectPausesBetween(ProcessTreeParentGroupScript, 1);
end;

procedure TProcessTreeIsolation.TestParentRejectsOtherQueryFailures;
var
  ErrorCode: Integer;
begin
  ScriptQueryFailure(ProcessTreeParentGroupScript, ESysEINVAL);
  Expect<Boolean>(IsolateChildProcessGroup(FpGetpid, ErrorCode)).ToBe(False);
  Expect<Integer>(ErrorCode).ToBe(ESysEPERM);
  Expect<Integer>(ProcessTreeParentGroupScript.Calls)
    .ToBe(RequiredGroupSetupAttempts);
end;

procedure TProcessTreeIsolation.TestParentStopsAfterTheRequiredAttempts;
var
  ErrorCode: Integer;
begin
  ScriptForeignGroup(ProcessTreeParentGroupScript, AlwaysScripted);
  Expect<Boolean>(IsolateChildProcessGroup(FpGetpid, ErrorCode)).ToBe(False);
  Expect<Integer>(ErrorCode).ToBe(ESysEPERM);
  Expect<Integer>(ProcessTreeParentGroupScript.Calls)
    .ToBe(RequiredGroupSetupAttempts);
  Expect<Integer>(ProcessTreeParentGroupScript.Queries)
    .ToBe(RequiredGroupSetupAttempts);
  ExpectPausesBetween(ProcessTreeParentGroupScript,
    RequiredGroupSetupAttempts);
end;

procedure TProcessTreeIsolation.TestChildRetriesUntilItLeadsItsGroup;
begin
  ExpectLeadsOwnGroup;
  ScriptForeignGroup(ProcessTreeChildGroupScript, ScriptedRejections);
  Expect<Boolean>(LeadOwnProcessGroupAfterFork).ToBe(True);
  Expect<Integer>(ProcessTreeChildGroupScript.Calls)
    .ToBe(ScriptedRejections + 1);
  Expect<Integer>(ProcessTreeChildGroupScript.Queries)
    .ToBe(ScriptedRejections);
  ExpectPausesBetween(ProcessTreeChildGroupScript, ScriptedRejections + 1);
end;

procedure TProcessTreeIsolation.TestChildAcceptsAQueriedLeader;
begin
  ProcessTreeChildGroupScript.RejectedCalls := AlwaysScripted;
  ProcessTreeChildGroupScript.ScriptedQueries := AlwaysScripted;
  ProcessTreeChildGroupScript.QueryResult := FpGetpid;
  Expect<Boolean>(LeadOwnProcessGroupAfterFork).ToBe(True);
  Expect<Integer>(ProcessTreeChildGroupScript.Calls).ToBe(1);
  ExpectPausesBetween(ProcessTreeChildGroupScript, 1);
end;

procedure TProcessTreeIsolation.TestChildStopsAfterTheRequiredAttempts;
begin
  ScriptForeignGroup(ProcessTreeChildGroupScript, AlwaysScripted);
  Expect<Boolean>(LeadOwnProcessGroupAfterFork).ToBe(False);
  Expect<Integer>(ProcessTreeChildGroupScript.Calls)
    .ToBe(RequiredGroupSetupAttempts);
  Expect<Integer>(ProcessTreeChildGroupScript.Queries)
    .ToBe(RequiredGroupSetupAttempts);
  ExpectPausesBetween(ProcessTreeChildGroupScript,
    RequiredGroupSetupAttempts);
end;

procedure TProcessTreeIsolation.TestParentRaisesWhenTheGroupNeverAppears;
var
  R: TSpawnResult;
begin
  ScriptForeignGroup(ProcessTreeParentGroupScript, AlwaysScripted);
  R := SpawnReporter;
  Expect<Boolean>(Pos(IsolationFailure, R.ErrorMessage) > 0).ToBe(True);
  Expect<Integer>(ProcessTreeParentGroupScript.Calls)
    .ToBe(RequiredGroupSetupAttempts);
end;

procedure TProcessTreeIsolation.TestChildExitsWithSetupCodeWhenItCannotIsolate;
var
  R: TSpawnResult;
begin
  ScriptForeignGroup(ProcessTreeChildGroupScript, AlwaysScripted);
  R := SpawnReporter;
  Expect<string>(R.ErrorMessage).ToBe('');
  Expect<Integer>(R.ExitCode).ToBe(ProcessTreeSetupExitCode);
  Expect<Boolean>(Pos(ProcessTreeSetupFailure, R.Stderr) > 0).ToBe(True);
  Expect<string>(Trim(R.Stdout)).ToBe('');
end;

procedure TProcessTreeIsolation.TestIneffectiveIsolationFails;
var
  R: TSpawnResult;
begin
  { Both sides are rejected without effect and query the real kernel, so
    the group genuinely never exists. Whichever side notices first reports
    it: the parent raises, or the child exits with the setup code. }
  ProcessTreeChildGroupScript.RejectedCalls := AlwaysScripted;
  ProcessTreeParentGroupScript.RejectedCalls := AlwaysScripted;
  R := SpawnReporter;
  Expect<Boolean>((Pos(IsolationFailure, R.ErrorMessage) > 0)
    or ((R.ExitCode = ProcessTreeSetupExitCode)
      and (Pos(ProcessTreeSetupFailure, R.Stderr) > 0))).ToBe(True);
  Expect<string>(Trim(R.Stdout)).ToBe('');
end;

{$IFDEF DARWIN}
{ Hold an exited child until the test reaps it. On Darwin, a group with
  only this child returns EPERM to a probe and to termination signals. }
procedure WaitForExitedGroup(P: TProcess);
var
  Deadline: QWord;
  ErrorCode: Integer;
begin
  { Reading P.Running here would collect the exit status. }
  Deadline := GetTickCount64 + ReporterTimeoutMilliseconds;
  repeat
    if FpKill(-P.ProcessID, 0) <> 0 then Break;
    if GetTickCount64 >= Deadline then
      raise Exception.Create('child did not exit before the deadline');
    Sleep(1);
  until False;
  ErrorCode := FpGetErrNo;
  Expect<Integer>(ErrorCode).ToBe(ESysEPERM);
end;

procedure CollectExitedChild(AProcess: TProcess);
var
  Output, Errors: string;
begin
  Expect<Boolean>(WaitForChildExit(AProcess, Output, Errors,
    ReporterTimeoutMilliseconds)).ToBe(True);
end;

procedure CheckExitedGroup(const AReapBeforeCompletion, AForward: Boolean);
var
  P: TProcess;
  Tree: TLWPTProcessTree;
  DescendantDeadline, AcknowledgementDeadline: QWord;
  Failure: string;
begin
  P := TProcess.Create(nil);
  try
    P.Executable := ExpandFileName(ParamStr(0));
    P.Parameters.Add(ReportGroupSwitch);
    P.Options := [poUsePipes];
    Tree := TLWPTProcessTree.Create(P);
    try
      Tree.Execute;
      try
        WaitForExitedGroup(P);
        Failure := '';
        try
          if AForward then
          begin
            if AReapBeforeCompletion then
              ForwardProcessTreeForTesting(Tree, CollectExitedChild)
            else
              ForwardProcessTreeForTesting(Tree, nil);
          end
          else
          begin
            TLWPTProcessTree.NewTerminationDeadlines(DescendantDeadline,
              AcknowledgementDeadline);
            Tree.BeginTermination(DescendantDeadline, AcknowledgementDeadline);
            if AReapBeforeCompletion then CollectExitedChild(P);
            Tree.CompleteTermination;
          end;
        except
          on E: EOSError do Failure := E.Message;
        end;
        if AReapBeforeCompletion then
          Expect<string>(Failure).ToBe('')
        else
        begin
          if AForward then
            Expect<Boolean>(Pos('still had members after forwarded termination',
              Failure) > 0).ToBe(True)
          else
            Expect<Boolean>(Pos('still had members', Failure) > 0).ToBe(True);
          Expect<Boolean>(Pos('EPERM', Failure) > 0).ToBe(True);
        end;
      finally
        Expect<Boolean>(ReapChild(P, ReporterTimeoutMilliseconds)).ToBe(True);
      end;
      Expect<Integer>(ChildProcessExitCode(P)).ToBe(0);
    finally
      Tree.Free;
    end;
  finally
    P.Free;
  end;
end;

procedure TProcessTreeIsolation.TestExitBeforeTermination;
begin
  CheckExitedGroup(True, False);
end;

procedure TProcessTreeIsolation.TestGroupStillPresent;
begin
  CheckExitedGroup(False, False);
end;

procedure TProcessTreeIsolation.TestForwardedExit;
begin
  CheckExitedGroup(True, True);
end;

procedure TProcessTreeIsolation.TestForwardedGroupStillPresent;
begin
  CheckExitedGroup(False, True);
end;
{$ENDIF}

procedure TProcessTreeIsolation.SetupTests;
begin
  Test('managed child leads its own process group',
    TestChildLeadsItsOwnGroup);
  {$IFDEF DARWIN}
  Test('termination succeeds when the exited group is reaped',
    TestExitBeforeTermination);
  Test('termination fails when the exited group stays present',
    TestGroupStillPresent);
  Test('forwarded termination succeeds when the exited group is reaped',
    TestForwardedExit);
  Test('forwarded termination fails when the exited group stays present',
    TestForwardedGroupStillPresent);
  {$ENDIF}
  Test('child accepts EPERM when its own call took effect',
    TestChildToleratesEPERMAfterItsCallApplied);
  Test('parent accepts EPERM when its own call took effect',
    TestParentToleratesEPERMAfterItsCallApplied);
  Test('parent retries until the child group exists',
    TestParentRetriesUntilTheGroupExists);
  Test('parent accepts EPERM once getpgid shows the child leading',
    TestParentAcceptsAQueriedLeader);
  Test('parent accepts a child whose getpgid fails with ESRCH',
    TestParentAcceptsAChildThatAlreadyExited);
  Test('parent rejects other getpgid failures',
    TestParentRejectsOtherQueryFailures);
  Test('parent stops after exactly five attempts with pauses between',
    TestParentStopsAfterTheRequiredAttempts);
  Test('child retries until it leads its group',
    TestChildRetriesUntilItLeadsItsGroup);
  Test('child accepts EPERM once getpgrp shows it leading',
    TestChildAcceptsAQueriedLeader);
  Test('child stops after exactly five attempts with pauses between',
    TestChildStopsAfterTheRequiredAttempts);
  Test('parent raises when the child group never appears',
    TestParentRaisesWhenTheGroupNeverAppears);
  Test('child exits with the setup code when it cannot isolate',
    TestChildExitsWithSetupCodeWhenItCannotIsolate);
  Test('ineffective isolation on both sides fails',
    TestIneffectiveIsolationFails);
end;
{$ENDIF}

{$IFDEF UNIX}
type
  TProcessTreeSpawnUntilExec = class(TTestSuite)
  private
    procedure ExerciseConcurrentWriteAndSpawn(const AManaged: Boolean);
    procedure ExerciseExecFailure(const AManaged: Boolean);
    procedure ExerciseExit127(const AManaged: Boolean);
    procedure ExerciseStoppedBeforeExec(const AManaged: Boolean);
    procedure ExerciseKilledBeforeExec(const AManaged: Boolean);
    procedure ExerciseExitBeforeExec(const AManaged: Boolean);
  public
    procedure SetupTests; override;
    procedure TestManagedSpawnHoldsGateUntilExec;
    procedure TestUnmanagedSpawnHoldsGateUntilExec;
    procedure TestManagedExecFailureReportsSystemReason;
    procedure TestUnmanagedExecFailureReportsSystemReason;
    procedure TestChildExit127IsNotReportedAsStartFailure;
    procedure TestChildStoppedBeforeExecDoesNotDeadlock;
    procedure TestChildKilledBeforeExecDoesNotDeadlock;
    procedure TestChildExitsBeforeExecDoesNotDeadlock;
    procedure TestSpawnLeavesNoOpenDescriptors;
  end;

  TSpawnForkAction = (sfaNone, sfaHoldOnPipe, sfaStopSelf, sfaExit99);

  TSpawnUntilExecThread = class(TThread)
  private
    FManaged: Boolean;
    FExecutable: string;
    FExitCodeArg: string;
    FForkAction: TSpawnForkAction;
    FErrorMessage: string;
    FErrorCode: Integer;
    FIsStartError: Boolean;
    FChildRunningAfterError: Boolean;
    FChildExitCode: Integer;
    FChildWaitStatus: Integer;
    FChildPID: LongInt;
    FLeaveChildRunning: Boolean;
    FChild: TProcess;
    FTree: TLWPTProcessTree;
    procedure HandleTestFork(ASender: TObject);
  protected
    procedure Execute; override;
  public
    constructor Create(const AManaged: Boolean; const AExecutable: string;
      const AForkAction: TSpawnForkAction; const AExitCodeArg: string = '0';
      const ALeaveChildRunning: Boolean = False);
    destructor Destroy; override;
    procedure CleanupChild;
    property ErrorMessage: string read FErrorMessage;
    property ErrorCode: Integer read FErrorCode;
    property IsStartError: Boolean read FIsStartError;
    property ChildRunningAfterError: Boolean read FChildRunningAfterError;
    property ChildExitCode: Integer read FChildExitCode;
    property ChildWaitStatus: Integer read FChildWaitStatus;
    property ChildPID: LongInt read FChildPID;
  end;

  TOpenProtectedFileThread = class(TThread)
  private
    FPath: string;
    FErrorMessage: string;
  protected
    procedure Execute; override;
  public
    constructor Create(const APath: string);
    property ErrorMessage: string read FErrorMessage;
  end;

var
  HoldPreviousFork: TProcessForkEvent;
  HoldEnteredWriteFD: LongInt = -1;
  HoldReleaseReadFD: LongInt = -1;
  HoldReleaseWriteFD: LongInt = -1;

procedure CloseFDIfOpen(var AFD: LongInt);
begin
  if AFD >= 0 then
  begin
    FpClose(AFD);
    AFD := -1;
  end;
end;

function CreateCloseOnExecPipe(out APipe: TFilDes): Boolean;
begin
  APipe[0] := -1;
  APipe[1] := -1;
  if FpPipe(APipe) <> 0 then Exit(False);
  if (FpFcntl(APipe[0], F_SetFD, PipeCloseOnExecFlag) < 0)
     or (FpFcntl(APipe[1], F_SetFD, PipeCloseOnExecFlag) < 0) then
  begin
    CloseFDIfOpen(APipe[0]);
    CloseFDIfOpen(APipe[1]);
    Exit(False);
  end;
  Result := True;
end;

function WaitForPipePID(const AFD: LongInt;
  const ATimeoutMilliseconds: QWord; out APID: LongInt): Boolean;
var
  PollEntry: TPollFd;
  Deadline, Remaining: QWord;
  Ready, BytesRead, TotalRead: LongInt;
  Buffer: array[0..SizeOf(LongInt) - 1] of Byte;
begin
  Result := False;
  APID := -1;
  TotalRead := 0;
  FillChar(Buffer, SizeOf(Buffer), 0);
  Deadline := GetTickCount64 + ATimeoutMilliseconds;
  repeat
    if GetTickCount64 >= Deadline then Exit;
    Remaining := Deadline - GetTickCount64;
    if Remaining > 50 then Remaining := 50;
    PollEntry.fd := AFD;
    PollEntry.events := POLLIN;
    PollEntry.revents := 0;
    Ready := FpPoll(@PollEntry, 1, Remaining);
    if Ready < 0 then
    begin
      if FpGetErrNo = ESysEINTR then Continue;
      Exit;
    end;
    if Ready > 0 then
    begin
      repeat
        BytesRead := FpRead(AFD, Buffer[TotalRead],
          SizeOf(Buffer) - TotalRead);
        if BytesRead > 0 then
        begin
          Inc(TotalRead, BytesRead);
          if TotalRead = SizeOf(Buffer) then
          begin
            Move(Buffer[0], APID, SizeOf(APID));
            Exit(True);
          end;
        end
        else if BytesRead = 0 then Exit(False)
        else if FpGetErrNo <> ESysEINTR then Exit(False);
      until False;
    end;
  until False;
end;

function LowestAvailableFD: LongInt;
begin
  Result := FpDup(0);
  if Result >= 0 then FpClose(Result);
end;

function WaitForThreadWithDeadline(const AThread: TThread;
  const ATimeoutMilliseconds: QWord = 5000): Boolean;
var
  Deadline: QWord;
begin
  if not Assigned(AThread) then Exit(True);
  Deadline := GetTickCount64 + ATimeoutMilliseconds;
  while (not AThread.Finished) and (GetTickCount64 < Deadline) do
    Sleep(5);
  Result := AThread.Finished;
  if Result then AThread.WaitFor;
end;

constructor TOpenProtectedFileThread.Create(const APath: string);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FPath := APath;
  FErrorMessage := '';
end;

procedure TOpenProtectedFileThread.Execute;
begin
  try
    OpenProtectedFileStream(FPath, fmOpenRead or fmShareDenyNone).Free;
  except
    on E: Exception do FErrorMessage := E.Message;
  end;
end;

constructor TSpawnUntilExecThread.Create(const AManaged: Boolean;
  const AExecutable: string; const AForkAction: TSpawnForkAction;
  const AExitCodeArg: string; const ALeaveChildRunning: Boolean);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FManaged := AManaged;
  FExecutable := AExecutable;
  FExitCodeArg := AExitCodeArg;
  FForkAction := AForkAction;
  FLeaveChildRunning := ALeaveChildRunning;
  FErrorMessage := '';
  FErrorCode := 0;
  FIsStartError := False;
  FChildRunningAfterError := False;
  FChildExitCode := -1;
  FChildWaitStatus := -1;
  FChildPID := -1;
  FChild := nil;
  FTree := nil;
end;

destructor TSpawnUntilExecThread.Destroy;
begin
  CleanupChild;
  inherited Destroy;
end;

procedure TSpawnUntilExecThread.CleanupChild;
begin
  if Assigned(FChild) then
  begin
    if FChild.ProcessID > 0 then
    begin
      FpKill(FChild.ProcessID, SIGCONT);
      ReapChild(FChild, ReporterTimeoutMilliseconds);
    end;
    FreeAndNil(FTree);
    FreeAndNil(FChild);
  end
  else
    FreeAndNil(FTree);
end;

{ Async-signal-safe only: runs in the forked child before exec. }
procedure TSpawnUntilExecThread.HandleTestFork(ASender: TObject);
var
  ChildPID, Count: LongInt;
  Marker: Byte;
begin
  if Assigned(HoldPreviousFork) then HoldPreviousFork(ASender);
  case FForkAction of
    sfaHoldOnPipe:
      begin
        if HoldReleaseWriteFD >= 0 then FpClose(HoldReleaseWriteFD);
        ChildPID := FpGetPid;
        repeat
          Count := FpWrite(HoldEnteredWriteFD, ChildPID, SizeOf(ChildPID));
        until (Count >= 0) or (FpGetErrNo <> ESysEINTR);
        repeat
          Count := FpRead(HoldReleaseReadFD, Marker, SizeOf(Marker));
        until (Count >= 0) or (FpGetErrNo <> ESysEINTR);
      end;
    sfaStopSelf:
      FpKill(FpGetPid, SIGSTOP);
    sfaExit99:
      FpExit(99);
  end;
end;

procedure TSpawnUntilExecThread.Execute;
var
  StdoutText, StderrText: string;
begin
  FChild := TProcess.Create(nil);
  try
    try
      FChild.Executable := FExecutable;
      if FExitCodeArg <> '' then
      begin
        FChild.Parameters.Add(ExitCodeSwitch);
        FChild.Parameters.Add(FExitCodeArg);
      end;
      FChild.Options := [poUsePipes];
      if FManaged then
      begin
        FTree := TLWPTProcessTree.Create(FChild);
        if FForkAction <> sfaNone then
        begin
          HoldPreviousFork := FChild.OnForkEvent;
          FChild.OnForkEvent := HandleTestFork;
        end;
        FTree.Execute;
      end
      else
      begin
        if FForkAction <> sfaNone then
        begin
          HoldPreviousFork := nil;
          FChild.OnForkEvent := HandleTestFork;
        end;
        ExecuteUnmanagedProcess(FChild);
      end;
      FChildPID := FChild.ProcessID;
      if FLeaveChildRunning then Exit;
      try
        if not WaitForChildExit(FChild, StdoutText, StderrText,
          ReporterTimeoutMilliseconds) then
          FErrorMessage := 'child did not exit before deadline'
        else
        begin
          FChildExitCode := ChildProcessExitCode(FChild);
          FChildWaitStatus := FChild.ExitStatus;
        end;
      finally
        ReapChild(FChild, ReporterTimeoutMilliseconds);
      end;
    except
      on E: ELWPTProcessStartError do
      begin
        FIsStartError := True;
        FErrorCode := E.ErrorCode;
        FErrorMessage := E.Message;
        FChildRunningAfterError := FChild.Running;
      end;
      on E: Exception do FErrorMessage := E.Message;
    end;
  finally
    if not FLeaveChildRunning then
    begin
      FreeAndNil(FTree);
      FreeAndNil(FChild);
    end;
  end;
end;

procedure CopyExecutableIntoStream(const ASourcePath: string;
  const ADestination: TLWPTProtectedFileStream);
var
  Source: TLWPTProtectedFileStream;
  Buffer: array[0..65535] of Byte;
  BytesRead: LongInt;
begin
  Source := OpenProtectedFileStream(ASourcePath,
    fmOpenRead or fmShareDenyNone);
  try
    repeat
      BytesRead := Source.Read(Buffer[0], SizeOf(Buffer));
      if BytesRead > 0 then ADestination.WriteBuffer(Buffer[0], BytesRead);
    until BytesRead <= 0;
  finally
    Source.Free;
  end;
end;

procedure TProcessTreeSpawnUntilExec.ExerciseConcurrentWriteAndSpawn(
  const AManaged: Boolean);
var
  EnteredPipe, ReleasePipe: TFilDes;
  TargetExe: string;
  TargetStream: TLWPTProtectedFileStream;
  HolderThread, RunnerThread: TSpawnUntilExecThread;
  OpenThread: TOpenProtectedFileThread;
  Contended, Entered, HolderFinished, OpenFinished, Released,
    RunnerFinished: Boolean;
  Deadline: QWord;
  HeldPID: LongInt;
  ReleaseByte: Byte;
begin
  EnteredPipe[0] := -1;
  EnteredPipe[1] := -1;
  ReleasePipe[0] := -1;
  ReleasePipe[1] := -1;
  TargetStream := nil;
  HolderThread := nil;
  RunnerThread := nil;
  OpenThread := nil;
  HeldPID := 0;
  Released := False;
  TargetExe := NewPipeSignalPath('target-exe');
  try
    Expect<Boolean>(CreateCloseOnExecPipe(EnteredPipe)).ToBe(True);
    Expect<Boolean>(CreateCloseOnExecPipe(ReleasePipe)).ToBe(True);
    HoldEnteredWriteFD := EnteredPipe[1];
    HoldReleaseReadFD := ReleasePipe[0];
    HoldReleaseWriteFD := ReleasePipe[1];

    { Worker A holds TargetExe open for writing (FD_CLOEXEC), as
      MaterializeTestArtifactSet does while copying a cached test binary. }
    TargetStream := OpenProtectedFileStream(TargetExe, fmCreate);
    CopyExecutableIntoStream(ExpandFileName(ParamStr(0)), TargetStream);

    { Worker B forks a child while TargetStream is open, then pauses that
      child between fork and exec so it still holds the inherited write fd. }
    HolderThread := TSpawnUntilExecThread.Create(AManaged,
      ExpandFileName(ParamStr(0)), sfaHoldOnPipe);
    HolderThread.Start;

    Entered := WaitForPipePID(EnteredPipe[0], 5000, HeldPID);
    Expect<Boolean>(Entered).ToBe(True);

    { Worker A finishes writing and closes its own descriptor. Opening another
      protected file must not stall while Worker B's child is between fork and
      exec; starting TargetExe must wait for Worker B's child to reach exec. }
    FreeAndNil(TargetStream);
    Expect<LongInt>(FpChmod(TargetExe, &755)).ToBe(0);
    OpenThread := TOpenProtectedFileThread.Create(TargetExe);
    OpenThread.Start;
    OpenFinished := WaitForThreadWithDeadline(OpenThread, 5000);
    Expect<Boolean>(OpenFinished).ToBe(True);
    if OpenFinished then
    begin
      Expect<string>(OpenThread.ErrorMessage).ToBe('');
      FreeAndNil(OpenThread);
    end;

    ResetSpawnExecGuardObservationForTesting;
    RunnerThread := TSpawnUntilExecThread.Create(AManaged, TargetExe, sfaNone);
    RunnerThread.Start;

    Contended := False;
    Deadline := GetTickCount64 + 5000;
    while (not RunnerThread.Finished) and (GetTickCount64 < Deadline) do
    begin
      if SpawnExecGuardContendedForTesting then
      begin
        Contended := True;
        Break;
      end;
      Sleep(1);
    end;

    { Release Worker B's child so it can complete exec (or exit cleanly). }
    ReleaseByte := Ord('G');
    FpWrite(ReleasePipe[1], ReleaseByte, SizeOf(ReleaseByte));
    Released := True;
    CloseFDIfOpen(ReleasePipe[1]);

    HolderFinished := WaitForThreadWithDeadline(HolderThread, 5000);
    RunnerFinished := WaitForThreadWithDeadline(RunnerThread, 5000);

    Expect<Boolean>(HolderFinished).ToBe(True);
    Expect<Boolean>(RunnerFinished).ToBe(True);
    Expect<string>(HolderThread.ErrorMessage).ToBe('');
    Expect<Integer>(HolderThread.ChildExitCode).ToBe(0);
    Expect<string>(RunnerThread.ErrorMessage).ToBe('');
    Expect<Integer>(RunnerThread.ChildExitCode).ToBe(0);
    Expect<Boolean>(Contended).ToBe(True);
  finally
    if (not Released) and (ReleasePipe[1] >= 0) then
    begin
      ReleaseByte := Ord('G');
      FpWrite(ReleasePipe[1], ReleaseByte, SizeOf(ReleaseByte));
    end;
    CloseFDIfOpen(ReleasePipe[1]);
    if Assigned(OpenThread) and WaitForThreadWithDeadline(OpenThread, 5000) then
      FreeAndNil(OpenThread);
    if Assigned(HolderThread) then
    begin
      if (not WaitForThreadWithDeadline(HolderThread, 5000))
         and (HeldPID > 0) then
        FpKill(HeldPID, SIGKILL);
      if WaitForThreadWithDeadline(HolderThread, 5000) then
        FreeAndNil(HolderThread);
    end;
    if Assigned(RunnerThread)
       and WaitForThreadWithDeadline(RunnerThread, 5000) then
      FreeAndNil(RunnerThread);
    TargetStream.Free;
    HoldPreviousFork := nil;
    HoldEnteredWriteFD := -1;
    HoldReleaseReadFD := -1;
    HoldReleaseWriteFD := -1;
    CloseFDIfOpen(EnteredPipe[0]);
    CloseFDIfOpen(EnteredPipe[1]);
    CloseFDIfOpen(ReleasePipe[0]);
    CloseFDIfOpen(ReleasePipe[1]);
    if FileExists(TargetExe) then SysUtils.DeleteFile(TargetExe);
  end;
end;

procedure TProcessTreeSpawnUntilExec.TestManagedSpawnHoldsGateUntilExec;
begin
  ExerciseConcurrentWriteAndSpawn(True);
end;

procedure TProcessTreeSpawnUntilExec.TestUnmanagedSpawnHoldsGateUntilExec;
begin
  ExerciseConcurrentWriteAndSpawn(False);
end;

procedure TProcessTreeSpawnUntilExec.ExerciseExecFailure(
  const AManaged: Boolean);
var
  NonExecutablePath: string;
  Stream: TLWPTProtectedFileStream;
  Worker: TSpawnUntilExecThread;
  FinishedInTime: Boolean;
begin
  NonExecutablePath := NewPipeSignalPath('no-exec');
  Worker := nil;
  try
    Stream := OpenProtectedFileStream(NonExecutablePath, fmCreate);
    try
      Stream.WriteBuffer('#!/bin/sh'#10'exit 0'#10[1], 17);
    finally
      Stream.Free;
    end;
    Expect<LongInt>(FpChmod(NonExecutablePath, &644)).ToBe(0);

    Worker := TSpawnUntilExecThread.Create(AManaged, NonExecutablePath,
      sfaNone, '');
    Worker.Start;
    FinishedInTime := WaitForThreadWithDeadline(Worker, 5000);
    Expect<Boolean>(FinishedInTime).ToBe(True);
    Expect<Boolean>(Worker.IsStartError).ToBe(True);
    Expect<Integer>(Worker.ErrorCode).ToBe(ESysEACCES);
    Expect<Boolean>(Pos(SysErrorMessage(ESysEACCES), Worker.ErrorMessage) > 0)
      .ToBe(True);
    Expect<Boolean>(Worker.ChildRunningAfterError).ToBe(False);
  finally
    if Assigned(Worker) and WaitForThreadWithDeadline(Worker, 5000) then
      FreeAndNil(Worker);
    if FileExists(NonExecutablePath) then SysUtils.DeleteFile(NonExecutablePath);
  end;
end;

procedure TProcessTreeSpawnUntilExec.TestManagedExecFailureReportsSystemReason;
begin
  ExerciseExecFailure(True);
end;

procedure TProcessTreeSpawnUntilExec.TestUnmanagedExecFailureReportsSystemReason;
begin
  ExerciseExecFailure(False);
end;

procedure TProcessTreeSpawnUntilExec.ExerciseExit127(const AManaged: Boolean);
var
  Worker: TSpawnUntilExecThread;
  FinishedInTime: Boolean;
begin
  Worker := TSpawnUntilExecThread.Create(AManaged,
    ExpandFileName(ParamStr(0)), sfaNone, '127');
  try
    Worker.Start;
    FinishedInTime := WaitForThreadWithDeadline(Worker, 5000);
    Expect<Boolean>(FinishedInTime).ToBe(True);
    Expect<Boolean>(Worker.IsStartError).ToBe(False);
    Expect<string>(Worker.ErrorMessage).ToBe('');
    Expect<Integer>(Worker.ChildExitCode).ToBe(127);
  finally
    if Assigned(Worker) and WaitForThreadWithDeadline(Worker, 5000) then
      FreeAndNil(Worker);
  end;
end;

procedure TProcessTreeSpawnUntilExec.TestChildExit127IsNotReportedAsStartFailure;
begin
  ExerciseExit127(True);
  ExerciseExit127(False);
end;

procedure TProcessTreeSpawnUntilExec.ExerciseStoppedBeforeExec(
  const AManaged: Boolean);
var
  Worker: TSpawnUntilExecThread;
  FinishedInTime: Boolean;
begin
  Worker := TSpawnUntilExecThread.Create(AManaged,
    ExpandFileName(ParamStr(0)), sfaStopSelf, '0', True);
  try
    Worker.Start;
    FinishedInTime := WaitForThreadWithDeadline(Worker, 5000);
    Expect<Boolean>(FinishedInTime).ToBe(True);
    Expect<string>(Worker.ErrorMessage).ToBe('');
    Expect<Boolean>(Worker.ChildPID > 0).ToBe(True);
    { Resume the stopped child and confirm it finishes exec cleanly. }
    if Worker.ChildPID > 0 then
    begin
      FpKill(Worker.ChildPID, SIGCONT);
      Expect<Boolean>(WaitForChildExit(Worker.FChild, 5000)).ToBe(True);
      Expect<Integer>(ChildProcessExitCode(Worker.FChild)).ToBe(0);
    end;
  finally
    HoldPreviousFork := nil;
    if WaitForThreadWithDeadline(Worker, 5000) then
    begin
      Worker.CleanupChild;
      FreeAndNil(Worker);
    end
    else if Worker.ChildPID > 0 then
      FpKill(Worker.ChildPID, SIGCONT);
  end;
end;

procedure TProcessTreeSpawnUntilExec.TestChildStoppedBeforeExecDoesNotDeadlock;
begin
  ExerciseStoppedBeforeExec(True);
  ExerciseStoppedBeforeExec(False);
end;

procedure TProcessTreeSpawnUntilExec.ExerciseKilledBeforeExec(
  const AManaged: Boolean);
var
  EnteredPipe, ReleasePipe: TFilDes;
  Worker: TSpawnUntilExecThread;
  ChildPID: LongInt;
  FinishedInTime: Boolean;
  ReleaseByte: Byte;
begin
  EnteredPipe[0] := -1;
  EnteredPipe[1] := -1;
  ReleasePipe[0] := -1;
  ReleasePipe[1] := -1;
  Worker := nil;
  ChildPID := 0;
  try
    Expect<Boolean>(CreateCloseOnExecPipe(EnteredPipe)).ToBe(True);
    Expect<Boolean>(CreateCloseOnExecPipe(ReleasePipe)).ToBe(True);
    HoldEnteredWriteFD := EnteredPipe[1];
    HoldReleaseReadFD := ReleasePipe[0];
    HoldReleaseWriteFD := ReleasePipe[1];

    Worker := TSpawnUntilExecThread.Create(AManaged,
      ExpandFileName(ParamStr(0)), sfaHoldOnPipe);
    Worker.Start;

    Expect<Boolean>(WaitForPipePID(EnteredPipe[0], 5000, ChildPID)).ToBe(True);
    Expect<Boolean>(ChildPID > 0).ToBe(True);
    Expect<LongInt>(FpKill(ChildPID, SIGKILL)).ToBe(0);

    FinishedInTime := WaitForThreadWithDeadline(Worker, 5000);
    Expect<Boolean>(FinishedInTime).ToBe(True);
    Expect<string>(Worker.ErrorMessage).ToBe('');
    Expect<Boolean>(wifsignaled(Worker.ChildWaitStatus)).ToBe(True);
    Expect<Integer>(wtermsig(Worker.ChildWaitStatus)).ToBe(SIGKILL);
  finally
    if ReleasePipe[1] >= 0 then
    begin
      ReleaseByte := Ord('G');
      FpWrite(ReleasePipe[1], ReleaseByte, SizeOf(ReleaseByte));
    end;
    CloseFDIfOpen(ReleasePipe[1]);
    if Assigned(Worker) then
    begin
      if (not WaitForThreadWithDeadline(Worker, 5000)) and (ChildPID > 0) then
        FpKill(ChildPID, SIGKILL);
      if WaitForThreadWithDeadline(Worker, 5000) then FreeAndNil(Worker);
    end;
    HoldPreviousFork := nil;
    HoldEnteredWriteFD := -1;
    HoldReleaseReadFD := -1;
    HoldReleaseWriteFD := -1;
    CloseFDIfOpen(EnteredPipe[0]);
    CloseFDIfOpen(EnteredPipe[1]);
    CloseFDIfOpen(ReleasePipe[0]);
    CloseFDIfOpen(ReleasePipe[1]);
  end;
end;

procedure TProcessTreeSpawnUntilExec.TestChildKilledBeforeExecDoesNotDeadlock;
begin
  ExerciseKilledBeforeExec(True);
  ExerciseKilledBeforeExec(False);
end;

procedure TProcessTreeSpawnUntilExec.ExerciseExitBeforeExec(
  const AManaged: Boolean);
var
  Worker: TSpawnUntilExecThread;
  FinishedInTime: Boolean;
begin
  Worker := TSpawnUntilExecThread.Create(AManaged,
    ExpandFileName(ParamStr(0)), sfaExit99);
  try
    Worker.Start;
    FinishedInTime := WaitForThreadWithDeadline(Worker, 5000);
    Expect<Boolean>(FinishedInTime).ToBe(True);
    Expect<string>(Worker.ErrorMessage).ToBe('');
    Expect<Integer>(Worker.ChildExitCode).ToBe(99);
  finally
    HoldPreviousFork := nil;
    if WaitForThreadWithDeadline(Worker, 5000) then FreeAndNil(Worker);
  end;
end;

procedure TProcessTreeSpawnUntilExec.TestChildExitsBeforeExecDoesNotDeadlock;
begin
  ExerciseExitBeforeExec(True);
  ExerciseExitBeforeExec(False);
end;

procedure TProcessTreeSpawnUntilExec.TestSpawnLeavesNoOpenDescriptors;
var
  BeforeFD, AfterFD: LongInt;
begin
  BeforeFD := LowestAvailableFD;
  ExerciseExit127(True);
  ExerciseExit127(False);
  ExerciseExecFailure(True);
  ExerciseExecFailure(False);
  ExerciseKilledBeforeExec(True);
  ExerciseKilledBeforeExec(False);
  AfterFD := LowestAvailableFD;
  Expect<LongInt>(AfterFD).ToBe(BeforeFD);
end;

procedure TProcessTreeSpawnUntilExec.SetupTests;
begin
  Test('managed spawn holds the spawn-exec gate until exec',
    TestManagedSpawnHoldsGateUntilExec);
  Test('unmanaged spawn holds the spawn-exec gate until exec',
    TestUnmanagedSpawnHoldsGateUntilExec);
  Test('managed exec failure reports the operating-system reason',
    TestManagedExecFailureReportsSystemReason);
  Test('unmanaged exec failure reports the operating-system reason',
    TestUnmanagedExecFailureReportsSystemReason);
  Test('a child exiting 127 is not reported as a start failure',
    TestChildExit127IsNotReportedAsStartFailure);
  Test('a child stopped before exec does not deadlock the spawn gate',
    TestChildStoppedBeforeExecDoesNotDeadlock);
  Test('a child killed before exec does not deadlock the spawn gate',
    TestChildKilledBeforeExecDoesNotDeadlock);
  Test('a child exiting before exec does not deadlock the spawn gate',
    TestChildExitsBeforeExecDoesNotDeadlock);
  Test('guarded spawns leave no exec-pipe descriptors open on any path',
    TestSpawnLeavesNoOpenDescriptors);
end;
{$ENDIF}

begin
  { The child returns from here, like the lwpt program, so unit
    finalization runs exactly as it does after a fast command failure. }
  if ParamStr(1) = ShutdownChildSwitch then
  begin
    RunShutdownChild;
    Exit;
  end;
  if ParamStr(1) = StdinReaderSwitch then
  begin
    RunStdinReader(ParamStr(2));
    Exit;
  end;
  if ParamStr(1) = LingeringSiblingSwitch then
  begin
    RunLingeringSibling(ParamStr(2));
    Exit;
  end;
  {$IFDEF UNIX}
  if ParamStr(1) = ExitCodeSwitch then
    Halt(StrToIntDef(ParamStr(2), 0));
  if ParamStr(1) = EarlyCloseSwitch then
  begin
    RunEarlyCloseChild;
    Exit;
  end;
  if ParamStr(1) = ReportGroupSwitch then
  begin
    WriteLn(FpGetpid, ' ', FpGetpgrp);
    Halt(0);
  end;
  TestRunnerProgram.AddSuite(TProcessTreeIsolation.Create(
    PROJECT_NAME + '.ProcessTree: Unix process-group isolation'));
  TestRunnerProgram.AddSuite(TProcessTreeSpawnUntilExec.Create(
    PROJECT_NAME + '.ProcessTree: spawn-until-exec guard'));
  {$ENDIF}
  TestRunnerProgram.AddSuite(TProcessTreeShutdown.Create(
    PROJECT_NAME + '.ProcessTree: forwarder shutdown'));
  TestRunnerProgram.AddSuite(TProcessTreePipeInheritance.Create(
    PROJECT_NAME + '.ProcessTree: pipe inheritance between children'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

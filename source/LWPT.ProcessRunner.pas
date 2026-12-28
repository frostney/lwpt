{ LWPT.ProcessRunner — bounded duplex child-process communication. }
unit LWPT.ProcessRunner;

{$I Shared.inc}
{$J-}

interface

uses
  Process,

  LWPT.Core,
  LWPT.ProcessTree;

const
  PROCESS_RUNNER_DEFAULT_CAPTURE_BYTES = 16 * 1024 * 1024;

type
  ELWPTProcessRunnerError = class(ELWPTError);
  ELWPTProcessRunnerTimeout = class(ELWPTProcessRunnerError);
  ELWPTStandardOutputLimit = class(ELWPTProcessRunnerError);

  TLWPTProcessOutputHandler = procedure(const AData: RawByteString;
    const AStandardError: Boolean);

  TLWPTProcessRunOptions = record
    DiscardCapturedOutput: Boolean;
    SeparateStandardError: Boolean;
    TimeoutMilliseconds: QWord;
    MaximumStandardOutputBytes: QWord;
    MaximumStandardErrorBytes: QWord;
    OperationName: string;
    OnOutputChunk: TLWPTProcessOutputHandler;
  end;

  TLWPTDuplexProcessRunner = class
  private
    FProcess: TProcess;
    FProcessTree: TLWPTProcessTree;
    FStarted: Boolean;
    FUsedStandardInputWriter: Boolean;
  public
    constructor Create(const AProcess: TProcess);
    destructor Destroy; override;
    procedure Start(const AOptions: TLWPTProcessRunOptions);
    function Communicate(const AStandardInput: string;
      const AOptions: TLWPTProcessRunOptions; out AStandardOutput,
      AStandardError: string): Integer;
    function Run(const AStandardInput: string;
      const AOptions: TLWPTProcessRunOptions; out AStandardOutput,
      AStandardError: string): Integer;
    procedure BeginCancel(const ADescendantDeadline,
      AAcknowledgementDeadline: QWord);
    procedure Cancel;
    procedure CompleteCancel;
    { For an owner cancelling before Communicate starts. }
    procedure CancelAndReap;
    property UsedStandardInputWriter: Boolean
      read FUsedStandardInputWriter;
  end;

{$IF DEFINED(UNIX) AND DEFINED(PROCESSTREE_TESTING)}
threadvar
  IdlePollsForTesting: QWord;
{$ENDIF}

function ManagedProcessRunning(const AProcess: TProcess): Boolean;
function DefaultProcessRunOptions(const AOperationName: string):
  TLWPTProcessRunOptions;
procedure CancelProcessAndReap(AProcess: TProcess; ATree: TLWPTProcessTree);

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Windows,
  {$ENDIF}
  Classes,
  SysUtils,

  LWPT.Command.Common,
  LWPT.WatchState,
  Pipes;

const
  PROCESS_RUNNER_POLL_MILLISECONDS = 10;
  {$IFDEF MSWINDOWS}
  PROCESS_RUNNER_PIPE_BYTES = 64 * 1024;
  {$ENDIF}
  PROCESS_RUNNER_DIRECT_CHILD_EXIT_MILLISECONDS = 1000;
  PROCESS_RUNNER_WRITER_EXIT_MILLISECONDS = 1000;

{$IFDEF MSWINDOWS}
function LWPTCancelSynchronousIo(const AThreadHandle: THandle): BOOL; stdcall;
  external 'kernel32.dll' name 'CancelSynchronousIo';
{$ENDIF}

type
  TLWPTPipeWriter = class(TThread)
  private
    FInputHandle: THandle;
    FStartAttempted: Boolean;
    FStarted: Boolean;
    FText: string;
    FErrorMessage: string;
    procedure CloseOwnedInput;
    procedure RequestCancellation;
    function WaitUntilFinished(const ATimeoutMilliseconds: QWord): Boolean;
  protected
    procedure Execute; override;
  public
    constructor Create(const AProcess: TProcess;
      const AText: string);
    destructor Destroy; override;
    function CancelAndJoin: Boolean;
    function StartWriting: Boolean;
    property ErrorMessage: string read FErrorMessage;
  end;

  TLWPTProcessTerminationThread = class(TThread)
  private
    FProcessTree: TLWPTProcessTree;
    FErrorMessage: string;
    FDone: Boolean;
    FJoined: Boolean;
    FStarted: Boolean;
    FCriticalSection: TRTLCriticalSection;
  protected
    procedure Execute; override;
  public
    constructor Create(const AProcessTree: TLWPTProcessTree);
    destructor Destroy; override;
    function ErrorMessage: string;
    function IsDone: Boolean;
    procedure StartTermination;
    procedure WaitForCompletion;
  end;

var
  AbandonedPipeWriters: TList;
  AbandonedPipeWritersCriticalSection: TRTLCriticalSection;

procedure ClosePipeHandle(var AHandle: THandle);
var
  HandleToClose: THandle;
begin
  HandleToClose := AHandle;
  AHandle := THandle(-1);
  if HandleToClose = THandle(-1) then Exit;
  {$IFDEF UNIX}
  FpClose(HandleToClose);
  {$ELSE}
  Windows.CloseHandle(HandleToClose);
  {$ENDIF}
end;

constructor TLWPTPipeWriter.Create(const AProcess: TProcess;
  const AText: string);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FInputHandle := THandle(-1);
  { The writer's own copy of the child's standard input. It must not leak
    into a sibling spawned while it is open, or the child would not see
    end-of-file until that sibling exits. }
  FInputHandle := DuplicateParentPipeHandle(AProcess.Input.Handle);
  FText := AText;
end;

procedure TLWPTPipeWriter.CloseOwnedInput;
begin
  ClosePipeHandle(FInputHandle);
end;

procedure TLWPTPipeWriter.Execute;
{$IFDEF UNIX}
var
  ErrorCode, InputFlags, InputHandle, Offset, WriteCount, Written: Integer;
  Space: TPollFd;
{$ENDIF}
{$IFDEF MSWINDOWS}
var
  ErrorCode, Offset, WriteCount: Integer;
  Written: DWORD;
{$ENDIF}
begin
  try
    try
      if Terminated then Exit;
      {$IFDEF UNIX}
      InputHandle := FInputHandle;
      InputFlags := FpFcntl(InputHandle, F_GETFL, 0);
      if InputFlags < 0 then RaiseLastOSError;
      if FpFcntl(InputHandle, F_SETFL, InputFlags or O_NONBLOCK) < 0 then
        RaiseLastOSError;
      Offset := 1;
      while (Offset <= Length(FText)) and (not Terminated) do
      begin
        WriteCount := Length(FText) - Offset + 1;
        if WriteCount > PROCESS_OUTPUT_BUFFER_SIZE then
          WriteCount := PROCESS_OUTPUT_BUFFER_SIZE;
        Written := FpWrite(InputHandle, FText[Offset], WriteCount);
        if Written > 0 then
          Inc(Offset, Written)
        else if Written = 0 then
          Sleep(PROCESS_RUNNER_POLL_MILLISECONDS)
        else
        begin
          ErrorCode := FpGetErrNo;
          if (ErrorCode = ESysEAGAIN) or (ErrorCode = ESysEWOULDBLOCK)
             or (ErrorCode = ESysEINTR) then
          begin
            { Returns as soon as the child has read. A fixed sleep per full
              pipe took 20 seconds for 16 MiB where a pipe holds 16 KiB. }
            Space.fd := InputHandle;
            Space.events := POLLOUT;
            Space.revents := 0;
            FpPoll(@Space, 1, PROCESS_RUNNER_POLL_MILLISECONDS);
          end
          else if ErrorCode = ESysEPIPE then
            { The child closed its input before consuming all of it. That is
              the child's decision, not a write failure: its exit status and
              output decide the result. }
            Break
          else if not Terminated then
            raise EOSError.Create(SysErrorMessage(ErrorCode));
        end;
      end;
      {$ELSE}
      Offset := 1;
      while (Offset <= Length(FText)) and (not Terminated) do
      begin
        WriteCount := Length(FText) - Offset + 1;
        if WriteCount > PROCESS_OUTPUT_BUFFER_SIZE then
          WriteCount := PROCESS_OUTPUT_BUFFER_SIZE;
        Written := 0;
        if Windows.WriteFile(FInputHandle, FText[Offset], WriteCount, Written,
          nil) then
        begin
          if Written > 0 then Inc(Offset, Written)
          else Sleep(PROCESS_RUNNER_POLL_MILLISECONDS);
        end
        else
        begin
          ErrorCode := Windows.GetLastError;
          { See the EPIPE case above: a closed read end ends the input. }
          if (ErrorCode = ERROR_BROKEN_PIPE) or (ErrorCode = ERROR_NO_DATA) then
            Break;
          if not Terminated then
            raise EOSError.Create(SysErrorMessage(ErrorCode));
        end;
      end
      {$ENDIF}
    except
      on E: Exception do
        if not Terminated then FErrorMessage := E.Message;
    end;
  finally
    CloseOwnedInput;
  end;
end;

function TLWPTPipeWriter.StartWriting: Boolean;
begin
  FStartAttempted := True;
  try
    Start;
    FStarted := True;
    Result := True;
  except
    on E: Exception do
    begin
      FStartAttempted := False;
      FErrorMessage := 'could not start standard-input writer: ' + E.Message;
      Terminate;
      CloseOwnedInput;
      Result := False;
    end;
  end;
end;

procedure QuarantinePipeWriter(const AWriter: TLWPTPipeWriter);
begin
  EnterCriticalSection(AbandonedPipeWritersCriticalSection);
  try
    AbandonedPipeWriters.Add(AWriter);
  finally
    LeaveCriticalSection(AbandonedPipeWritersCriticalSection);
  end;
end;

procedure ReapFinishedPipeWriters;
var
  Index: Integer;
  Writer: TLWPTPipeWriter;
begin
  EnterCriticalSection(AbandonedPipeWritersCriticalSection);
  try
    Index := AbandonedPipeWriters.Count - 1;
    while Index >= 0 do
    begin
      Writer := TLWPTPipeWriter(AbandonedPipeWriters[Index]);
      if Writer.Finished then
      begin
        AbandonedPipeWriters.Delete(Index);
        Writer.Free;
      end;
      Dec(Index);
    end;
  finally
    LeaveCriticalSection(AbandonedPipeWritersCriticalSection);
  end;
end;

procedure TLWPTPipeWriter.RequestCancellation;
begin
  Terminate;
  {$IFDEF MSWINDOWS}
  { Anonymous-pipe writes are synchronous on Windows. Cancel the writer's
    pending I/O so a surviving descendant cannot pin thread destruction. }
  if FStartAttempted and (not Finished) then
    LWPTCancelSynchronousIo(Handle);
  {$ENDIF}
end;

function TLWPTPipeWriter.WaitUntilFinished(
  const ATimeoutMilliseconds: QWord): Boolean;
var
  Deadline: QWord;
begin
  Deadline := GetTickCount64 + ATimeoutMilliseconds;
  while (not Finished) and (GetTickCount64 < Deadline) do
  begin
    {$IFDEF MSWINDOWS}
    { Cancellation may have raced just ahead of the synchronous write. Keep
      cancelling until the writer acknowledges completion. }
    if Terminated then LWPTCancelSynchronousIo(Handle);
    {$ENDIF}
    Sleep(PROCESS_RUNNER_POLL_MILLISECONDS);
  end;
  Result := Finished;
end;

function TLWPTPipeWriter.CancelAndJoin: Boolean;
begin
  if not FStartAttempted then
  begin
    Terminate;
    CloseOwnedInput;
    Exit(True);
  end;
  if not Finished then RequestCancellation;
  if not WaitUntilFinished(PROCESS_RUNNER_WRITER_EXIT_MILLISECONDS) then
  begin
    FErrorMessage :=
      'standard-input writer did not stop after cancellation';
    { The writer exclusively owns a duplicated pipe handle and no process
      object. Quarantine it instead of blocking this invocation or destroying
      a live thread. }
    Exit(False);
  end;
  WaitFor;
  Result := True;
end;

destructor TLWPTPipeWriter.Destroy;
begin
  { Startup and exception cleanup use the same bounded cancellation contract
    as the normal communication path. }
  try
    if not FStarted then
    begin
      Terminate;
      CloseOwnedInput;
    end
    else if not Finished then
      WaitFor;
  finally
    inherited Destroy;
  end;
end;

constructor TLWPTProcessTerminationThread.Create(
  const AProcessTree: TLWPTProcessTree);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FProcessTree := AProcessTree;
  InitCriticalSection(FCriticalSection);
end;

destructor TLWPTProcessTerminationThread.Destroy;
begin
  try
    if FStarted then WaitForCompletion
    else Terminate;
    inherited Destroy;
  finally
    DoneCriticalSection(FCriticalSection);
  end;
end;

procedure TLWPTProcessTerminationThread.Execute;
begin
  try
    if Terminated then Exit;
    try
      FProcessTree.Terminate;
    except
      on E: Exception do
      begin
        EnterCriticalSection(FCriticalSection);
        try
          FErrorMessage := E.Message;
        finally
          LeaveCriticalSection(FCriticalSection);
        end;
      end;
    end;
  finally
    EnterCriticalSection(FCriticalSection);
    try
      FDone := True;
    finally
      LeaveCriticalSection(FCriticalSection);
    end;
  end;
end;

procedure TLWPTProcessTerminationThread.StartTermination;
begin
  try
    Start;
    FStarted := True;
  except
    on E: Exception do
    begin
      EnterCriticalSection(FCriticalSection);
      try
        FErrorMessage := 'termination worker did not start: ' + E.Message;
        FDone := True;
      finally
        LeaveCriticalSection(FCriticalSection);
      end;
      Terminate;
    end;
  end;
end;

{ POSIX leaves a second join of a thread undefined. OpenBSD can wait forever. }
procedure TLWPTProcessTerminationThread.WaitForCompletion;
begin
  if FJoined or not FStarted then Exit;
  WaitFor;
  FJoined := True;
end;

function TLWPTProcessTerminationThread.ErrorMessage: string;
begin
  EnterCriticalSection(FCriticalSection);
  try
    Result := FErrorMessage;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

function TLWPTProcessTerminationThread.IsDone: Boolean;
begin
  EnterCriticalSection(FCriticalSection);
  try
    Result := FDone;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

function ManagedProcessRunning(const AProcess: TProcess): Boolean;
begin
  {$IFDEF MSWINDOWS}
  { An exited process may legitimately return STILL_ACTIVE (259). Check
    the handle and let TProcess preserve the actual exit code on success. }
  Result := not AProcess.WaitOnExit(0);
  {$ELSE}
  Result := AProcess.Running;
  {$ENDIF}
end;

function DefaultProcessRunOptions(const AOperationName: string):
  TLWPTProcessRunOptions;
begin
  Result := Default(TLWPTProcessRunOptions);
  Result.OperationName := AOperationName;
  Result.MaximumStandardOutputBytes := PROCESS_RUNNER_DEFAULT_CAPTURE_BYTES;
  Result.MaximumStandardErrorBytes := PROCESS_RUNNER_DEFAULT_CAPTURE_BYTES;
end;

constructor TLWPTDuplexProcessRunner.Create(const AProcess: TProcess);
begin
  inherited Create;
  if not Assigned(AProcess) then
    raise ELWPTProcessRunnerError.Create('process runner needs a process');
  FProcess := AProcess;
  FProcessTree := TLWPTProcessTree.Create(FProcess);
end;

destructor TLWPTDuplexProcessRunner.Destroy;
begin
  FProcessTree.Free;
  inherited Destroy;
end;

procedure TLWPTDuplexProcessRunner.Start(
  const AOptions: TLWPTProcessRunOptions);
begin
  if FStarted then
    raise ELWPTProcessRunnerError.Create('process runner already started');
  FProcess.Options := [poUsePipes];
  {$IFDEF MSWINDOWS}
  { FPC defaults to 1 KiB pipes on Windows. Compiler traces routinely
    exceed that, so allow the writer to get ahead by a full burst. }
  if FProcess.PipeBufferSize < PROCESS_RUNNER_PIPE_BYTES then
    FProcess.PipeBufferSize := PROCESS_RUNNER_PIPE_BYTES;
  {$ENDIF}
  if not AOptions.SeparateStandardError then
    FProcess.Options := FProcess.Options + [poStderrToOutPut];
  FProcessTree.Execute;
  FStarted := True;
end;

{$IFDEF UNIX}
type
  TLWPTOutputPoll = array[0..1] of TPollFd;

{ Compiler traces can fill a pipe between two cancellation checks.
  Poll only the streams that can still receive data. On macOS EOF
  reports both POLLIN and POLLHUP, so leaving the descriptor in the
  set would immediately wake every later poll. DrainPipe still reads
  the last bytes when the writer closes. }
procedure WaitForOutput(var APipes: TLWPTOutputPoll);
var
  Ready, I: Integer;
begin
  {$IFDEF PROCESSTREE_TESTING}
  Inc(IdlePollsForTesting);
  {$ENDIF}
  Ready := fpPoll(@APipes[0], Length(APipes), PROCESS_RUNNER_POLL_MILLISECONDS);
  if Ready < 0 then Sleep(PROCESS_RUNNER_POLL_MILLISECONDS);
  if Ready <= 0 then Exit;
  for I := 0 to High(APipes) do
    if (APipes[I].revents and (POLLHUP or POLLERR or POLLNVAL)) <> 0 then
      APipes[I].fd := -1;
end;
{$ENDIF}

function DrainPipe(const APipe: TInputPipeStream; var AOutput: string;
  const AMaximumBytes: QWord; var AExceeded: Boolean;
  const AOnOutputChunk: TLWPTProcessOutputHandler;
  const AStandardError, ADiscardCapturedOutput: Boolean): Boolean;
var
  Buffer: array[0..PROCESS_OUTPUT_BUFFER_SIZE - 1] of Byte;
  Chunk: RawByteString;
  Available, Count, ReadSize, RetainedCount: Integer;
  Remaining: QWord;
begin
  Result := False;
  { Drain a bounded snapshot so a child that emits faster than the parent can
    read cannot trap the runner inside this procedure before timeout/overflow
    handling gets a turn. Later bytes are consumed on the next poll. }
  Available := APipe.NumBytesAvailable;
  while Available > 0 do
  begin
    ReadSize := SizeOf(Buffer);
    if Available < ReadSize then ReadSize := Available;
    Count := APipe.Read(Buffer[0], ReadSize);
    if Count <= 0 then Exit;
    Result := True;
    Dec(Available, Count);
    if Assigned(AOnOutputChunk) then
    begin
      SetLength(Chunk, Count);
      Move(Buffer[0], Chunk[1], Count);
      try
        AOnOutputChunk(Chunk, AStandardError);
      except
        { Output observation is best effort. A renderer failure must not
          replace the child result or interrupt pipe drainage. }
      end;
    end;
    RetainedCount := Count;
    if ADiscardCapturedOutput then
      RetainedCount := 0
    else if AExceeded then
      RetainedCount := 0
    else if AMaximumBytes > 0 then
    begin
      if QWord(Length(AOutput)) >= AMaximumBytes then
      begin
        RetainedCount := 0;
        AExceeded := True;
      end
      else
      begin
        Remaining := AMaximumBytes - QWord(Length(AOutput));
        if QWord(Count) > Remaining then
        begin
          RetainedCount := Integer(Remaining);
          AExceeded := True;
        end;
      end;
    end;
    if RetainedCount > 0 then
      AppendRawBytes(AOutput, Buffer[0], RetainedCount);
  end;
end;

{ A Unix process group can include a zombie until the direct child is
  reaped. Join the tree concurrently with the owner's pipe drain and
  Running checks, including cancellation before communication starts. }
function TerminateAndDrain(AProcess: TProcess; ATree: TLWPTProcessTree;
  const AOptions: TLWPTProcessRunOptions;
  var AStandardOutput, AStandardError: string;
  var AOutputExceeded, AErrorExceeded: Boolean): string;
var
  TerminationThread: TLWPTProcessTerminationThread;
  DirectChildDeadline: QWord;

  procedure Drain;
  begin
    if not (poUsePipes in AProcess.Options) then Exit;
    DrainPipe(AProcess.Output, AStandardOutput,
      AOptions.MaximumStandardOutputBytes, AOutputExceeded,
      AOptions.OnOutputChunk, False, AOptions.DiscardCapturedOutput);
    if AOptions.SeparateStandardError then
      DrainPipe(AProcess.Stderr, AStandardError,
        AOptions.MaximumStandardErrorBytes, AErrorExceeded,
        AOptions.OnOutputChunk, True, AOptions.DiscardCapturedOutput);
  end;

begin
  Result := '';
  TerminationThread := TLWPTProcessTerminationThread.Create(ATree);
  try
    TerminationThread.StartTermination;
    while ManagedProcessRunning(AProcess) do
    begin
      Drain;
      if TerminationThread.IsDone then
      begin
        Result := TerminationThread.ErrorMessage;
        { One direct fallback, bounded even when tree termination failed. }
        try
          ATree.TryTerminateDirectChild;
        except
          on E: Exception do
            if Result = '' then Result := E.Message;
        end;
        DirectChildDeadline := GetTickCount64
          + PROCESS_RUNNER_DIRECT_CHILD_EXIT_MILLISECONDS;
        while ManagedProcessRunning(AProcess) and (GetTickCount64 < DirectChildDeadline) do
        begin
          Drain;
          Sleep(PROCESS_RUNNER_POLL_MILLISECONDS);
        end;
        if ManagedProcessRunning(AProcess) then
        begin
          Result := 'direct child remained live after process-tree termination';
          raise ELWPTProcessRunnerError.Create(Result);
        end;
        Break;
      end;
      Sleep(PROCESS_RUNNER_POLL_MILLISECONDS);
    end;
    TerminationThread.WaitForCompletion;
    if Result = '' then Result := TerminationThread.ErrorMessage;
  finally
    if Result <> '' then RecordWatchCleanupFailure(Result);
    TerminationThread.Free;
  end;
end;

procedure CancelProcessAndReap(AProcess: TProcess; ATree: TLWPTProcessTree);
var
  Options: TLWPTProcessRunOptions;
  IgnoredOutput, IgnoredError, Failure: string;
  OutputExceeded, ErrorExceeded: Boolean;
begin
  Options := DefaultProcessRunOptions('cancellation');
  Options.DiscardCapturedOutput := True;
  Options.SeparateStandardError := not (poStderrToOutPut in AProcess.Options);
  OutputExceeded := False;
  ErrorExceeded := False;
  Failure := TerminateAndDrain(AProcess, ATree, Options, IgnoredOutput,
    IgnoredError, OutputExceeded, ErrorExceeded);
  if Failure <> '' then
    raise ELWPTProcessRunnerError.Create(
      'could not terminate process tree: ' + Failure);
end;

procedure TLWPTDuplexProcessRunner.CancelAndReap;
begin
  if FStarted then CancelProcessAndReap(FProcess, FProcessTree);
end;

function TLWPTDuplexProcessRunner.Communicate(
  const AStandardInput: string; const AOptions: TLWPTProcessRunOptions;
  out AStandardOutput, AStandardError: string): Integer;
var
  FailureMessage, TerminationFailure: string;
  StartedAt: QWord;
  StandardErrorExceeded, StandardOutputExceeded: Boolean;
  CaptureFailed, ReadOutput, TimedOut: Boolean;
  WriterAbandoned: Boolean;
  Writer: TLWPTPipeWriter;
  {$IFDEF UNIX}
  OutputPoll: TLWPTOutputPoll;
  {$ENDIF}

  procedure CheckCaptureLimits;
  begin
    if FailureMessage <> '' then Exit;
    if StandardOutputExceeded then
    begin
      CaptureFailed := True;
      FailureMessage := Format('standard output exceeded its %d-byte capture limit',
        [AOptions.MaximumStandardOutputBytes]);
    end
    else if StandardErrorExceeded then
      FailureMessage := Format('standard error exceeded its %d-byte capture limit',
        [AOptions.MaximumStandardErrorBytes]);
  end;

begin
  if not FStarted then
    raise ELWPTProcessRunnerError.Create('process runner is not started');
  ReapFinishedPipeWriters;
  AStandardOutput := '';
  AStandardError := '';
  FailureMessage := '';
  CaptureFailed := False;
  TerminationFailure := '';
  TimedOut := False;
  StandardOutputExceeded := False;
  StandardErrorExceeded := False;
  WriterAbandoned := False;
  Writer := nil;
  try
    if AStandardInput <> '' then
      try
        Writer := TLWPTPipeWriter.Create(FProcess, AStandardInput);
        FUsedStandardInputWriter := True;
      except
        on E: Exception do
        begin
          FailureMessage := 'could not prepare standard-input writer: '
            + E.Message;
          try
            FProcessTree.Terminate;
          except
            on TerminationError: Exception do
              FailureMessage := FailureMessage
                + '; process-tree termination: '
                + TerminationError.Message;
          end;
          raise ELWPTProcessRunnerError.Create(FailureMessage);
        end;
      end;
    StartedAt := GetTickCount64;
    try
      if Assigned(Writer) and (not Writer.StartWriting) then
        FailureMessage := Writer.ErrorMessage;
      { A non-empty payload is owned by the independent writer. An empty
        payload needs only EOF, so close the original pipe directly instead
        of scheduling a writer thread that has no bytes to publish. }
      try
        FProcess.CloseInput;
      except
        on E: Exception do
          if FailureMessage = '' then
            FailureMessage := 'could not close original standard-input '
              + 'handle: ' + E.Message;
      end;
      {$IFDEF UNIX}
      OutputPoll[0].fd := FProcess.Output.Handle;
      OutputPoll[0].events := POLLIN;
      if AOptions.SeparateStandardError then OutputPoll[1].fd := FProcess.Stderr.Handle
      else OutputPoll[1].fd := -1;
      OutputPoll[1].events := POLLIN;
      {$ENDIF}
      while ManagedProcessRunning(FProcess) do
      begin
        if FailureMessage <> '' then Break;
        ReadOutput := DrainPipe(FProcess.Output, AStandardOutput,
          AOptions.MaximumStandardOutputBytes, StandardOutputExceeded,
          AOptions.OnOutputChunk, False, AOptions.DiscardCapturedOutput);
        if AOptions.SeparateStandardError then
          if DrainPipe(FProcess.Stderr, AStandardError,
            AOptions.MaximumStandardErrorBytes, StandardErrorExceeded,
            AOptions.OnOutputChunk, True, AOptions.DiscardCapturedOutput) then
            ReadOutput := True;
        CheckCaptureLimits;
        if FailureMessage <> '' then Break;
        if (AOptions.TimeoutMilliseconds > 0)
           and (GetTickCount64 - StartedAt
             >= AOptions.TimeoutMilliseconds) then
        begin
          TimedOut := True;
          Break;
        end;
        { Only idle polls need a delay. Recheck both pipes and deadlines
          between bounded reads even if the child is continuously writing. }
        if not ReadOutput then
          {$IFDEF UNIX}
          WaitForOutput(OutputPoll);
          {$ELSE}
          Sleep(PROCESS_RUNNER_POLL_MILLISECONDS);
          {$ENDIF}
      end;
      if TimedOut or (FailureMessage <> '') then
      begin
        if Assigned(Writer) then Writer.RequestCancellation;
        TerminationFailure := TerminateAndDrain(FProcess, FProcessTree,
          AOptions, AStandardOutput, AStandardError, StandardOutputExceeded,
          StandardErrorExceeded);
      end;
      DrainPipe(FProcess.Output, AStandardOutput,
        AOptions.MaximumStandardOutputBytes, StandardOutputExceeded,
        AOptions.OnOutputChunk, False, AOptions.DiscardCapturedOutput);
      if AOptions.SeparateStandardError then
        DrainPipe(FProcess.Stderr, AStandardError,
          AOptions.MaximumStandardErrorBytes, StandardErrorExceeded,
          AOptions.OnOutputChunk, True, AOptions.DiscardCapturedOutput);
      CheckCaptureLimits;
      { The final poll or cancellation has already reaped the child. }
    finally
      if Assigned(Writer) then
        WriterAbandoned := not Writer.CancelAndJoin;
    end;
    if TimedOut then
    begin
      FailureMessage := Format('%s timed out after %d ms',
        [AOptions.OperationName, AOptions.TimeoutMilliseconds]);
      { Only a tree that has ended is a plain time-out. }
      if TerminationFailure <> '' then
        raise ELWPTProcessRunnerError.Create(FailureMessage
          + '; process-tree termination: ' + TerminationFailure);
      raise ELWPTProcessRunnerTimeout.Create(FailureMessage);
    end;
    if FailureMessage <> '' then
    begin
      if CaptureFailed and (TerminationFailure = '') and not StandardErrorExceeded then
        raise ELWPTStandardOutputLimit.Create(FailureMessage);
      if TerminationFailure <> '' then
        FailureMessage := FailureMessage + '; process-tree termination: '
          + TerminationFailure;
      raise ELWPTProcessRunnerError.Create(FailureMessage);
    end;
    if TerminationFailure <> '' then
      raise ELWPTProcessRunnerError.Create(
        'could not terminate process tree: ' + TerminationFailure);
    if Assigned(Writer) and (Writer.ErrorMessage <> '') then
      raise ELWPTProcessRunnerError.Create(
        'could not write process standard input: ' + Writer.ErrorMessage);
    Result := NormalisedExitCode(FProcess);
  finally
    if WriterAbandoned then
    begin
      QuarantinePipeWriter(Writer);
      Writer := nil;
    end;
    Writer.Free;
  end;
end;

function TLWPTDuplexProcessRunner.Run(const AStandardInput: string;
  const AOptions: TLWPTProcessRunOptions; out AStandardOutput,
  AStandardError: string): Integer;
begin
  Start(AOptions);
  Result := Communicate(AStandardInput, AOptions, AStandardOutput,
    AStandardError);
end;

procedure TLWPTDuplexProcessRunner.Cancel;
begin
  if FStarted then FProcessTree.Terminate;
end;

procedure TLWPTDuplexProcessRunner.BeginCancel(
  const ADescendantDeadline, AAcknowledgementDeadline: QWord);
begin
  if FStarted then FProcessTree.BeginTermination(ADescendantDeadline,
    AAcknowledgementDeadline);
end;

procedure TLWPTDuplexProcessRunner.CompleteCancel;
begin
  if FStarted then FProcessTree.CompleteTermination;
end;

initialization
  AbandonedPipeWriters := TList.Create;
  InitCriticalSection(AbandonedPipeWritersCriticalSection);
  {$IFDEF UNIX}
  { A timed-out child may close stdin while the writer thread is blocked.
    Treat that as an ordinary write error instead of terminating LWPT. }
  FpSignal(SIGPIPE, SignalHandler(SIG_IGN));
  {$ENDIF}

finalization
  { Never wait during unit shutdown. Finished quarantined writers are reaped;
    a still-blocked writer and its private OS handle are left for process exit. }
  ReapFinishedPipeWriters;
  AbandonedPipeWriters.Free;
  DoneCriticalSection(AbandonedPipeWritersCriticalSection);

end.

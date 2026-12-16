{ LWPT.ProgramProcess — launch a published executable with its own argv. }
unit LWPT.ProgramProcess;

{$I Shared.inc}
{$J-}

interface

uses
  Process,

  LWPT.BuildSession,
  LWPT.ProcessRunner,
  LWPT.ProcessTree;

type
  TLWPTProgramProcess = class(TProcess)
  {$IFDEF UNIX}
  private
    FArguments, FVariables: array of PChar;
    FStorage: array of string;
    FPreviousFork: TProcessForkEvent;
    FEmpty: Char;
    FErrorPipe, FTerminalOwner: LongInt;
    procedure SendStartup(const ACode: LongInt);
    procedure FailToStart(const ACode: LongInt);
    procedure StartProgram(ASender: TObject);
  {$ENDIF}
  public
    procedure Execute; override;
    procedure RestoreTerminal;
    procedure WaitForProgram;
  end;

  { The receipt need only survive construction. The caller owns the
    running tree, can cancel it, and joins it before releasing the session. }
  TLWPTRunningProgram = class
  private
    FProcess: TLWPTProgramProcess;
    FTree: TLWPTProcessTree;
    FRunner: TLWPTDuplexProcessRunner;
    FOptions: TLWPTProcessRunOptions;
    FStarted, FJoined: Boolean;
    FResult: Integer;
  public
    constructor Create(const AReceipt: TLWPTPublishedBuild;
      const AArguments: array of string;
      const AOutput: TLWPTProcessOutputHandler = nil);
    destructor Destroy; override;
    procedure Cancel;
    function Wait: Integer;
    function Running: Boolean;
  end;

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  Unix,
  {$ENDIF}
  SysUtils,

  LWPT.Command.Common;

{$IFDEF UNIX}
{$if not declared(FD_CLOEXEC)}
const
  FD_CLOEXEC = 1;
{$endif}

function ForegroundGroup(const ADescriptor: LongInt): LongInt; cdecl;
  {$IFDEF LINUX}
  external 'c' name 'tcgetpgrp';
  {$ELSE}
  external name 'tcgetpgrp';
  {$ENDIF}

function SetForegroundGroup(const ADescriptor, AGroup: LongInt): LongInt; cdecl;
  {$IFDEF LINUX}
  external 'c' name 'tcsetpgrp';
  {$ELSE}
  external name 'tcsetpgrp';
  {$ENDIF}

{ tcsetpgrp records its failure in libc, not the RTL syscall threadvar. }
function TerminalErrno: PInteger; cdecl;
  {$IFDEF LINUX}
  external 'c' name '__errno_location';
  {$ELSE}
  external name '__error';
  {$ENDIF}

function TransferTerminal(const AGroup: LongInt): LongInt;
var
  Blocked, Previous: SigSet_t;
begin
  { Block SIGTTOU only on this thread while changing the foreground. }
  FpSigEmptySet(Blocked);
  FpSigAddSet(Blocked, SIGTTOU);
  if FpSigProcMask(SIG_BLOCK, @Blocked, @Previous) <> 0 then Exit(FpGetErrNo);
  Result := 0;
  if SetForegroundGroup(StdInputHandle, AGroup) <> 0 then
    Result := TerminalErrno^;
  if (FpSigProcMask(SIG_SETMASK, @Previous, nil) <> 0) and (Result = 0) then
    Result := FpGetErrNo;
end;

procedure TLWPTProgramProcess.SendStartup(const ACode: LongInt);
var
  Written: LongInt;
begin
  repeat
    Written := FpWrite(FErrorPipe, ACode, SizeOf(ACode));
  until (Written >= 0) or (FpGetErrno <> ESysEINTR);
  if Written <> SizeOf(ACode) then FpExit(127);
end;

procedure TLWPTProgramProcess.FailToStart(const ACode: LongInt);
begin
  SendStartup(ACode);
  FpExit(127);
end;

procedure TLWPTProgramProcess.StartProgram(ASender: TObject);
var
  ErrorCode: LongInt;
begin
  { TProcess has already set up the working directory and pipes. Preserve
    the tree runner's group and acknowledgement setup. Nothing after fork
    may allocate or take a lock. }
  if Assigned(FPreviousFork) then FPreviousFork(ASender);
  if FTerminalOwner > 0 then
  begin
    ErrorCode := TransferTerminal(FpGetpgrp);
    if ErrorCode <> 0 then FailToStart(ErrorCode);
  end;
  { EOF before this acknowledgement means the group setup callback
    exited. After it, EOF signals successful close-on-exec. }
  SendStartup(0);
  if Length(FVariables) = 0 then
    FpExecV(FArguments[0], @FArguments[0])
  else
    FpExecVE(FArguments[0], @FArguments[0], @FVariables[0]);
  FailToStart(FpGetErrNo);
end;

procedure TLWPTProgramProcess.Execute;
var
  i, Count: Integer;
  Ready: TFilDes;
  Bytes, ErrorCode: LongInt;
begin
  { FPC 3.2.2 builds argv with StrNew, which returns nil for an empty
    string. That truncates argv before every argument that follows it.
    Hold all bytes in the parent, with a non-nil empty argument. }
  Count := Parameters.Count + 1;
  SetLength(FStorage, Count + Environment.Count);
  SetLength(FArguments, Count + 1);
  FStorage[0] := Executable;
  FArguments[0] := PChar(FStorage[0]);
  for i := 1 to Count - 1 do
  begin
    FStorage[i] := Parameters[i - 1];
    if FStorage[i] = '' then FArguments[i] := @FEmpty
    else FArguments[i] := PChar(FStorage[i]);
  end;
  Parameters.Clear;
  if Environment.Count > 0 then
  begin
    SetLength(FVariables, Environment.Count + 1);
    for i := 0 to Environment.Count - 1 do
    begin
      FStorage[Count + i] := Environment[i];
      FVariables[i] := PChar(FStorage[Count + i]);
    end;
  end;

  { A fork alone cannot release the publication locks. The child's copy
    of this write end closes at exec or on failure. Both spawn paths
    already hold the process-handle setup guard. }
  FTerminalOwner := 0;
  if not (poUsePipes in Options) and Assigned(OnForkEvent)
     and (ForegroundGroup(StdInputHandle) = FpGetpgrp) then
    FTerminalOwner := FpGetpgrp;
  if FpPipe(Ready) <> 0 then RaiseLastOSError;
  FErrorPipe := Ready[1];
  try
    try
      if (FpFcntl(Ready[0], F_SetFD, FD_CLOEXEC) < 0)
         or (FpFcntl(Ready[1], F_SetFD, FD_CLOEXEC) < 0) then RaiseLastOSError;
      FPreviousFork := OnForkEvent;
      OnForkEvent := StartProgram;
      try
        inherited Execute;
      finally
        OnForkEvent := FPreviousFork;
      end;
    finally
      FpClose(Ready[1]);
    end;
    repeat
      Bytes := FpRead(Ready[0], ErrorCode, SizeOf(ErrorCode));
    until (Bytes >= 0) or (FpGetErrno <> ESysEINTR);
    if (Bytes = SizeOf(ErrorCode)) and (ErrorCode = 0) then
    begin
      repeat
        Bytes := FpRead(Ready[0], ErrorCode, SizeOf(ErrorCode));
      until (Bytes >= 0) or (FpGetErrno <> ESysEINTR);
      if Bytes = 0 then Exit;
    end;
    if Bytes <> SizeOf(ErrorCode) then
    begin
      ErrorCode := ESysEIO;
      if Running then Terminate(1);
    end;
    if Running then WaitOnExit;
    RestoreTerminal;
    raise EOSError.CreateFmt('could not execute "%s": %s',
      [Executable, SysErrorMessage(ErrorCode)]);
  finally
    FpClose(Ready[0]);
  end;
end;
{$ENDIF}
{$IFDEF MSWINDOWS}
procedure TLWPTProgramProcess.Execute;
var
  i, j: Integer;
  Argument: string;
begin
  { TProcess only quotes a parameter containing a space. The FPC startup
    reader also splits on tabs and skips unquoted empty parameters. }
  for i := 0 to Parameters.Count - 1 do
  begin
    Argument := Parameters[i];
    if Argument = '' then Parameters[i] := '""'
    else
      for j := 1 to Length(Argument) do
        if Argument[j] < ' ' then
        begin
          Parameters[i] := '"' + Argument + '"';
          Break;
        end;
  end;
  inherited Execute;
end;
{$ENDIF}

procedure TLWPTProgramProcess.RestoreTerminal;
begin
  {$IFDEF UNIX}
  if (FTerminalOwner > 0) and (ProcessID > 0)
    and (ForegroundGroup(StdInputHandle) = ProcessID) then
    TransferTerminal(FTerminalOwner);
  FTerminalOwner := 0;
  {$ENDIF}
end;

procedure TLWPTProgramProcess.WaitForProgram;
{$IFDEF UNIX}
var
  Child, ChildStatus, ErrorCode: LongInt;
{$ENDIF}
begin
  {$IFDEF UNIX}
  if FTerminalOwner > 0 then
  begin
    { The child owns the terminal. A keyboard stop therefore stops its
      group alone. Return the terminal to the launcher and stop it too,
      letting the shell observe and resume the job in the usual way. }
    while FRunning do
    begin
      Child := FpWaitPid(ProcessID, @ChildStatus, WUNTRACED);
      if Child < 0 then
      begin
        if FpGetErrNo = ESysEINTR then Continue;
        RaiseLastOSError;
      end;
      if not WIFSTOPPED(ChildStatus) then
      begin
        FExitCode := Cardinal(ChildStatus);
        FRunning := False;
        Exit;
      end;
      if ForegroundGroup(StdInputHandle) = ProcessID then
      begin
        ErrorCode := TransferTerminal(FTerminalOwner);
        if ErrorCode <> 0 then RaiseLastOSError(ErrorCode);
      end;
      if FpKill(FpGetPID, SIGSTOP) <> 0 then RaiseLastOSError;
      if ForegroundGroup(StdInputHandle) = FTerminalOwner then
      begin
        ErrorCode := TransferTerminal(ProcessID);
        if ErrorCode <> 0 then RaiseLastOSError(ErrorCode);
      end;
      if (FpKill(-ProcessID, SIGCONT) <> 0) and (FpGetErrNo <> ESysESRCH) then
        RaiseLastOSError;
    end;
    Exit;
  end;
  {$ENDIF}
  if Running then WaitOnExit;
end;

constructor TLWPTRunningProgram.Create(const AReceipt: TLWPTPublishedBuild;
  const AArguments: array of string; const AOutput: TLWPTProcessOutputHandler);
var
  Argument: string;
  Guard: TObject;
begin
  inherited Create;
  FProcess := TLWPTProgramProcess.Create(nil);
  FProcess.Executable := AReceipt.Output;
  FProcess.CurrentDirectory := AReceipt.ProjectRoot;
  for Argument in AArguments do FProcess.Parameters.Add(Argument);
  if Assigned(AOutput) then
  begin
    FOptions := DefaultProcessRunOptions('built program "' + AReceipt.Output + '"');
    FOptions.SeparateStandardError := True;
    FOptions.DiscardCapturedOutput := True;
    FOptions.OnOutputChunk := AOutput;
    FRunner := TLWPTDuplexProcessRunner.Create(FProcess);
  end
  else FTree := TLWPTProcessTree.Create(FProcess);
  Flush(Output);
  Flush(ErrOutput);
  Guard := AReceipt.AcquireLaunchGuard;
  try
    if Assigned(FRunner) then FRunner.Start(FOptions)
    else FTree.Execute;
    FStarted := True;
  finally
    Guard.Free;
  end;
end;

procedure TLWPTRunningProgram.Cancel;
begin
  if not FStarted or FJoined then Exit;
  try
    if Assigned(FRunner) then FRunner.CancelAndReap
    else CancelProcessAndReap(FProcess, FTree);
    FResult := NormalisedExitCode(FProcess);
    FJoined := True;
  finally
    FProcess.RestoreTerminal;
  end;
end;

function TLWPTRunningProgram.Running: Boolean;
begin
  Result := FStarted and not FJoined and FProcess.Running;
end;

function TLWPTRunningProgram.Wait: Integer;
var
  CapturedOutput, CapturedError: string;
begin
  if not FJoined then
  try
    if Assigned(FRunner) then
      FResult := FRunner.Communicate('', FOptions, CapturedOutput, CapturedError)
    else
    begin
      FProcess.WaitForProgram;
      FResult := NormalisedExitCode(FProcess);
    end;
    FJoined := True;
  finally
    FProcess.RestoreTerminal;
  end;
  Result := FResult;
end;

destructor TLWPTRunningProgram.Destroy;
begin
  try
    if FStarted and not FJoined then Cancel;
  finally
    if Assigned(FProcess) then FProcess.RestoreTerminal;
    FRunner.Free;
    FTree.Free;
    FProcess.Free;
    inherited Destroy;
  end;
end;

end.

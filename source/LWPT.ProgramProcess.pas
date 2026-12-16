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
    procedure FailToStart;
    procedure StartProgram(ASender: TObject);
  {$ENDIF}
  public
    procedure Execute; override;
    procedure RestoreTerminal;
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

function TransferTerminal(const AGroup: LongInt): Boolean;
var
  Blocked, Previous: SigSet_t;
begin
  { The caller can be in the background during either transfer. Block
    SIGTTOU only on this thread and restore the mask before exec. }
  FpSigEmptySet(Blocked);
  FpSigAddSet(Blocked, SIGTTOU);
  if FpSigProcMask(SIG_BLOCK, @Blocked, @Previous) <> 0 then Exit(False);
  Result := SetForegroundGroup(StdInputHandle, AGroup) = 0;
  FpSigProcMask(SIG_SETMASK, @Previous, nil);
end;

procedure TLWPTProgramProcess.FailToStart;
var
  ErrorCode: LongInt;
begin
  ErrorCode := FpGetErrno;
  while FpWrite(FErrorPipe, ErrorCode, SizeOf(ErrorCode)) < 0 do
    if FpGetErrno <> ESysEINTR then Break;
  FpExit(127);
end;

procedure TLWPTProgramProcess.StartProgram(ASender: TObject);
begin
  { TProcess has already set up the working directory and pipes. Preserve
    the tree runner's group and acknowledgement setup. Nothing after fork
    may allocate or take a lock. }
  if Assigned(FPreviousFork) then FPreviousFork(ASender);
  if (FTerminalOwner > 0) and not TransferTerminal(FpGetpgrp) then
    FailToStart;
  if Length(FVariables) = 0 then
    FpExecV(FArguments[0], @FArguments[0])
  else
    FpExecVE(FArguments[0], @FArguments[0], @FVariables[0]);
  FailToStart;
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
    if Bytes <> 0 then
    begin
      if Bytes <> SizeOf(ErrorCode) then
      begin
        ErrorCode := ESysEIO;
        Terminate(1);
      end;
      WaitOnExit;
      RestoreTerminal;
      raise EOSError.CreateFmt('could not execute "%s": %s',
        [Executable, SysErrorMessage(ErrorCode)]);
    end;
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
  if Assigned(FRunner) then FRunner.Cancel
  else FTree.Terminate;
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
      if FProcess.Running then FProcess.WaitOnExit;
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
    if FStarted and not FJoined then
    begin
      Cancel;
      if FProcess.Running then FProcess.WaitOnExit;
    end;
  finally
    if Assigned(FProcess) then FProcess.RestoreTerminal;
    FRunner.Free;
    FTree.Free;
    FProcess.Free;
    inherited Destroy;
  end;
end;

end.

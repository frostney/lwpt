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
  TLWPTProgramProcess = class(TLWPTProcess)
  {$IFDEF UNIX}
  private
    FExecVectors: TLWPTUnixExecVectors;
    FPreviousFork: TProcessForkEvent;
    FErrorPipe, FTerminalOwner: LongInt;
    FStartsInForeground: Boolean;
    procedure SendStartup(const ACode: LongInt;
      const AIgnoreBrokenPipe: Boolean);
    procedure FailToStart(const ACode: LongInt);
    procedure StartProgram(ASender: TObject);
  public
    function ManagesExecCompletion: Boolean; override;
  {$ELSE}
  private
    FForwardedTail: UnicodeString;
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
      const AOutput: TLWPTProcessOutputHandler = nil;
      const AForwardedTail: UnicodeString = '');
    destructor Destroy; override;
    procedure Cancel;
    function Wait: Integer;
    function Running: Boolean;
  end;

{ Preserve the exact UTF-16 suffix only at CLI dispatch, after the parser
  has identified which arguments follow its option marker. }
function ForwardedProgramTail(const ACount: Integer): UnicodeString;

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  InitC,
  Unix,
  {$ELSE}
  Windows,
  {$ENDIF}
  SysUtils,

  {$IFDEF MSWINDOWS}
  CLI.Parser,
  {$ENDIF}
  LWPT.Command.Common,
  LWPT.WatchState;

function ForwardedProgramTail(const ACount: Integer): UnicodeString;
{$IFDEF MSWINDOWS}
var
  Line: UnicodeString;
  Arguments, Front: TWindowsArguments;
  Marker, Start: Integer;

  function SeparatesArguments(const ACharacter: WideChar): Boolean;
  begin
    Result := (ACharacter = ' ') or (ACharacter = #9);
  end;
{$ENDIF}

begin
  Result := '';
  {$IFDEF MSWINDOWS}
  if ACount = 0 then Exit;
  Line := Windows.GetCommandLineW;
  Arguments := SplitCommandLine(Line);
  Marker := High(Arguments) - ACount;
  if (Marker >= 1) and (Arguments[Marker] = END_OF_OPTIONS_MARKER) then
    { The tail begins at the first word before which the line splits into the
      arguments up to the marker. SplitCommandLine splits it, so the quoting
      rules are the ones that the arguments were read with. }
    for Start := 2 to Length(Line) do
      if SeparatesArguments(Line[Start - 1]) and not SeparatesArguments(Line[Start]) then
      begin
        Front := SplitCommandLine(Copy(Line, 1, Start - 1));
        if (High(Front) = Marker) and (Front[Marker] = END_OF_OPTIONS_MARKER) then
          Exit(Copy(Line, Start, MaxInt));
      end;
  raise EArgumentException.Create('cannot identify forwarded arguments');
  {$ENDIF}
end;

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

function CSignal(const ASignal: LongInt;
  const AHandler: Pointer): Pointer; cdecl;
  {$IFDEF LINUX}
  external 'c' name 'signal';
  {$ELSE}
  external name 'signal';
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
    Result := InitC.cerrno;
  if (FpSigProcMask(SIG_SETMASK, @Previous, nil) <> 0) and (Result = 0) then
    Result := FpGetErrNo;
end;

procedure TLWPTProgramProcess.SendStartup(const ACode: LongInt;
  const AIgnoreBrokenPipe: Boolean);
var
  PreviousPipe: Pointer;
  WriteError, Written: LongInt;
begin
  { If the parent stopped waiting because this child received SIGSTOP before
    exec, Ready[0] is already closed. Ignore SIGPIPE around the write and
    restore the previous disposition before exec so a resumed child is never
    killed by SIGPIPE. }
  PreviousPipe := CSignal(SIGPIPE, Pointer(1));
  WriteError := 0;
  repeat
    Written := FpWrite(FErrorPipe, PChar(@ACode), SizeOf(ACode));
    if Written < 0 then WriteError := FpGetErrno;
  until (Written >= 0) or (WriteError <> ESysEINTR);
  if PreviousPipe <> Pointer(-1) then CSignal(SIGPIPE, PreviousPipe);
  if (Written <> SizeOf(ACode))
     and not (AIgnoreBrokenPipe and (WriteError = ESysEPIPE)) then
    FpExit(127);
end;

procedure TLWPTProgramProcess.FailToStart(const ACode: LongInt);
begin
  SendStartup(ACode, True);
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
  if FStartsInForeground then
  begin
    ErrorCode := TransferTerminal(FpGetpgrp);
    if ErrorCode <> 0 then FailToStart(ErrorCode);
  end;
  { EOF before this acknowledgement means the group setup callback
    exited. After it, EOF signals successful close-on-exec. }
  SendStartup(0, True);
  if FExecVectors.HasVariables then
    FpExecVE(FExecVectors.ExecPathPtr, FExecVectors.Argv, FExecVectors.Envp)
  else
    FpExecV(FExecVectors.ExecPathPtr, FExecVectors.Argv);
  FailToStart(FpGetErrNo);
end;

function TLWPTProgramProcess.ManagesExecCompletion: Boolean;
begin
  Result := True;
end;

procedure TLWPTProgramProcess.Execute;
var
  Ready: TFilDes;
  ErrorCode, Foreground, PipeError: LongInt;
  WaitResult: TLWPTExecPipeWaitResult;
begin
  { FPC 3.2.2 builds argv with StrNew, which returns nil for an empty
    string. That truncates argv before every argument that follows it.
    Hold all bytes in the parent, with a non-nil empty argument. }
  PrepareUnixExecVectors(Self, False, FExecVectors);
  Parameters.Clear;

  { A fork alone cannot release the publication locks. The child's copy
    of this write end closes at exec or on failure. Both spawn paths
    already hold the process-handle setup guard. }
  FTerminalOwner := 0;
  FStartsInForeground := False;
  if not Watching and not (poUsePipes in Options) and Assigned(OnForkEvent) then
  begin
    { A background launch must not steal the terminal. Still observe
      SIGTTIN and hand it over if the shell later foregrounds the job. }
    Foreground := ForegroundGroup(StdInputHandle);
    if Foreground > 0 then
    begin
      FTerminalOwner := FpGetpgrp;
      FStartsInForeground := Foreground = FTerminalOwner;
    end;
  end;
  if FpPipe(Ready) = -1 then RaiseLastOSError;
  try
    try
      if not PrepareExecPipeDescriptor(Ready[0])
         or not PrepareExecPipeDescriptor(Ready[1])
         or (FpFcntl(Ready[0], F_SetFl, O_NONBLOCK) < 0) then RaiseLastOSError;
      FErrorPipe := Ready[1];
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
    WaitResult := WaitForProcessExecPipe(Ready[0], ProcessID, ErrorCode,
      PipeError);
    if WaitResult = epwStopped then Exit;
    if (WaitResult = epwCode) and (ErrorCode = 0) then
    begin
      WaitResult := WaitForProcessExecPipe(Ready[0], ProcessID, ErrorCode,
        PipeError);
      if WaitResult in [epwEOF, epwStopped] then Exit;
    end;
    if WaitResult <> epwCode then
    begin
      if (WaitResult = epwError) and (PipeError <> 0) then ErrorCode := PipeError
      else ErrorCode := ESysEIO;
      if Running then Terminate(1);
    end;
    if ManagedProcessRunning(Self) then WaitOnExit;
    RestoreTerminal;
    raise ELWPTProcessStartError.Create(Executable, ErrorCode);
  finally
    FpClose(Ready[0]);
  end;
end;
{$ENDIF}
{$IFDEF MSWINDOWS}
{ TProcess converts each AnsiString into its CreateProcessW buffer. Keep
  the UTF-8 code-page tag through TStringList and CommandLine assignment. }
function TaggedUTF8(const AText: UnicodeString): string;
var
  Bytes: RawByteString;
begin
  Bytes := UTF8Encode(AText);
  Result := Bytes;
end;

procedure InheritProgramEnvironment(const AProcess: TLWPTProgramProcess);
var
  Block, Cursor: PWideChar;
  Entry: UnicodeString;
begin
  Block := Windows.GetEnvironmentStringsW;
  if Block = nil then RaiseLastOSError;
  try
    Cursor := Block;
    while Cursor^ <> #0 do
    begin
      Entry := Cursor;
      AProcess.Environment.Add(TaggedUTF8(Entry));
      Inc(Cursor, Length(Entry) + 1);
    end;
  finally
    Windows.FreeEnvironmentStringsW(Block);
  end;
end;

procedure TLWPTProgramProcess.Execute;
var
  i, j: Integer;
  Argument: string;
begin
  if FForwardedTail <> '' then
  begin
    { FPC 3.2.2 rebuilds Parameters through the default code page.
      Its complete command line goes straight to CreateProcessW. }
    {$PUSH}
    {$WARN SYMBOL_DEPRECATED OFF}
    CommandLine := TaggedUTF8('"' + UnicodeString(Executable) + '" ' + FForwardedTail);
    {$POP}
    inherited Execute;
    Exit;
  end;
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
  if ManagedProcessRunning(Self) then WaitOnExit;
end;

constructor TLWPTRunningProgram.Create(const AReceipt: TLWPTPublishedBuild;
  const AArguments: array of string; const AOutput: TLWPTProcessOutputHandler;
  const AForwardedTail: UnicodeString);
var
  Argument: string;
  Guard: TObject;
begin
  inherited Create;
  FProcess := TLWPTProgramProcess.Create(nil);
  FProcess.Executable := AReceipt.Output;
  FProcess.CurrentDirectory := AReceipt.ProjectRoot;
  {$IFDEF MSWINDOWS}
  FProcess.FForwardedTail := AForwardedTail;
  { The managed tree adds its channel variables to this inherited block. }
  InheritProgramEnvironment(FProcess);
  {$ENDIF}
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
  Result := FStarted and not FJoined and ManagedProcessRunning(FProcess);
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

{ LWPT.ProcessTree — isolated subprocess ownership and cascading cancellation.
  See ADR-0025 for the process-group, nested-job, signal-forwarding, and
  reap-until-empty contracts. }
unit LWPT.ProcessTree;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,
  Process,
  SysUtils,

  LWPT.Core;

type
  TLWPTProtocolReadResult = (prrPending, prrFrame, prrRejected);

  { Raised when starting a child executable fails at exec, preserving the
    operating-system error code rather than reporting exit 127. }
  ELWPTProcessStartError = class(EOSError)
  private
    FExecutable: string;
  public
    constructor Create(const AExecutable: string; const AErrorCode: Integer);
    property Executable: string read FExecutable;
  end;

  { Base class for LWPT TProcess subclasses that prepare per-spawn state before
    arguments and environment are captured, or own their own exec-completion
    handshake under the handle-setup guard. }
  TLWPTProcess = class(TProcess)
  public
    procedure PrepareBeforeSpawn; virtual;
    function ManagesExecCompletion: Boolean; virtual;
  end;

  {$IFDEF UNIX}
  TLWPTExecPipeWaitResult = (epwEOF, epwCode, epwStopped, epwError);
  {$ENDIF}

  TLWPTProcessTree = class
  private
    {$IFDEF MSWINDOWS}
    type
      TWindowsState = class
      private
        FJobHandle: THandle;
      public
        constructor Create;
        destructor Destroy; override;
        function HasActiveProcesses: Boolean;
        function TryAssignProcess(const AProcessHandle: THandle;
          out AErrorCode: LongWord): Boolean;
        function TryTerminate(const AExitCode: LongWord;
          out AErrorCode: LongWord): Boolean;
        function WaitUntilEmptyBefore(const ADeadline: QWord): Boolean;
      end;
    {$ENDIF}
  private
    FProcess: TProcess;
    {$IFDEF MSWINDOWS}
    FWindowsState: TWindowsState;
    {$ENDIF}
    FRegistered: Boolean;
    FImmediateTerminationRequested: LongInt;
    FTerminationCriticalSection: TRTLCriticalSection;
    FCriticalSectionInitialized: Boolean;
    FStatusReadHandle: PtrInt;
    FChildStatusWriteHandle: PtrInt;
    FControlWriteHandle: PtrInt;
    FChildControlReadHandle: PtrInt;
    FChannelToken: string;
    FStatusBuffer: string;
    FAcknowledgementRegistered: Boolean;
    FAcknowledgementFinished: Boolean;
    FAcknowledgementSucceeded: Boolean;
    FCancellationStarted: Boolean;
    FCancellationAcknowledgementRequired: Boolean;
    FCancellationAcknowledgementDeadline: QWord;
    {$IFDEF UNIX}
    FReserveTerminal: Boolean;
    FGroupKillSent: Boolean;
    procedure HandleFork(ASender: TObject);
    {$ENDIF}
    procedure RegisterActive;
    procedure UnregisterActive;
    procedure CreateAcknowledgementChannels;
    procedure CloseAcknowledgementChannels;
    procedure CloseChildAcknowledgementHandles;
    procedure MarkManagedChild;
    procedure DrainAcknowledgementFrames;
    function HasActiveOwnedProcesses: Boolean;
    function HasCancellationTargetBefore(const ADeadline: QWord): Boolean;
    function SendCancellationFrame(const ADescendantDeadline,
      AAcknowledgementDeadline: QWord): Boolean;
    procedure BeginForwardedTermination(const ADescendantDeadline,
      AAcknowledgementDeadline: QWord);
    procedure WaitForForwardedTermination(const ADeadline,
      AFinalReapDeadline: QWord);
    {$IFDEF MSWINDOWS}
    procedure TerminateCreatedProcess;
    {$ENDIF}
  public
    { Non-waiting fallback only. The caller owns the reap deadline. }
    procedure TryTerminateDirectChild;
    class procedure NewTerminationDeadlines(out ADescendantDeadline,
      AAcknowledgementDeadline: QWord); static;
    constructor Create(const AProcess: TProcess);
    destructor Destroy; override;
    procedure BeginTermination(const ADescendantDeadline,
      AAcknowledgementDeadline: QWord);
    procedure CompleteTermination;
    procedure Execute;
    procedure Terminate;
  end;

{ Replace all inherited occurrences using platform name comparison. }
procedure SetProcessEnvironmentEntry(const AEnvironment: TStrings;
  const AName, AValue: string);
{ AName's value in AEnvironment, or '' without one. }
function ProcessEnvironmentEntry(const AEnvironment: TStrings;
  const AName: string): string;
procedure InstallProcessTreeSignalForwarding;
{ The observer calls this only for an executing watch cycle. }
procedure CancelWatchedProcesses;
{ Makes every later managed tree install signal forwarding immediately before
  it spawns, if nothing has installed it yet, so a command that starts a
  managed tree ends it when it is interrupted or terminated. The program
  calls it once at startup; in-process test programs that start trees
  without it keep the signal dispositions they set. }
procedure InstallProcessTreeSignalForwardingOnFirstTree;
{ Spawns under LWPT.Core's process-handle inheritance guard. Like
  TLWPTProcessTree.Execute, it makes the parent's ends of the child's pipes
  close-on-exec before releasing the guard, so no later spawn inherits them. }
procedure ExecuteUnmanagedProcess(const AProcess: TProcess);
{ Duplicates the parent's end of a started child's pipe. The copy is
  close-on-exec on Unix and non-inheritable on Windows, so no later spawn can
  hold the child's pipe open. }
function DuplicateParentPipeHandle(const AHandle: THandle): THandle;
{$IFDEF UNIX}
type
  { Parent-built argv/envp buffers passed to BaseUnix.FpExecVE/FpExecV inside
    a pre-exec fork callback without heap allocation. }
  TLWPTUnixExecVectors = record
    ExecPath: string;
    ExecPathPtr: PChar;
    Storage: array of string;
    Arguments: array of PChar;
    Variables: array of PChar;
    Argv: PPChar;
    Envp: PPChar;
    Empty: Char;
    HasVariables: Boolean;
  end;

{ Populates AVectors in place in the parent before fork so its pointers remain
  stable and safe to pass directly to BaseUnix.FpExecVE/FpExecV in the child. }
procedure PrepareUnixExecVectors(const AProcess: TProcess;
  const ASearchPath: Boolean; var AVectors: TLWPTUnixExecVectors);
{ Moves a pipe descriptor above stdio (0..2) so TProcess.Execute's dup2 calls
  cannot overwrite it, and marks it close-on-exec. }
function PrepareExecPipeDescriptor(var ADescriptor: LongInt): Boolean;
{ Waits on a non-blocking close-on-exec spawn pipe until it reaches EOF,
  delivers one LongInt error code, or the child stops before exec. }
function WaitForProcessExecPipe(const AReadDescriptor: LongInt;
  const AChildPID: LongInt; out ACode, APipeError: LongInt):
  TLWPTExecPipeWaitResult;
{$ENDIF}
function FeedProcessTreeProtocol(var ABuffer: string;
  const ABytes: string; out ALine: string): TLWPTProtocolReadResult;

{$IF DEFINED(MSWINDOWS) AND DEFINED(LWPT_WINDOWS_WINE_DIAGNOSTIC)}
function ValidInheritedPipeHandle(const AHandle: PtrInt;
  const ARequiredAccess: LongWord): Boolean;
{$ENDIF}

const
  { Exit status of a managed child whose pre-exec isolation setup failed. }
  ProcessTreeSetupExitCode = 127;
  ProcessTreeSetupFailure = 'process tree isolation setup failed';
  { Each side of Unix process-group setup makes at most this many attempts,
    pausing between them, before reporting an isolation failure. }
  ProcessTreeGroupSetupAttempts = 5;
  ProcessTreeGroupSetupRetryMilliseconds = 1;

{$IFDEF PROCESSTREE_TESTING}
type
  { When InstallProcessTreeSignalForwarding starts its forwarder threads.
    fstAtShutdown holds them, created but never run, until shutdown has
    requested the stop and queued its wake-ups: the latest point a forwarder
    can still be starting. fstNever never starts them, so shutdown's bounded
    join expires and the process takes its emergency exit. }
  TLWPTForwarderStartForTesting = (fstImmediate, fstAtShutdown, fstNever);
  TLWPTAcknowledgementWaitHookForTesting = procedure;

var
  ProcessTreeForwarderStartForTesting: TLWPTForwarderStartForTesting =
    fstImmediate;
  { Runs after the first acknowledgement snapshot, before the deadline is
    checked. A test can publish a terminal frame while that snapshot is stale. }
  ProcessTreeBeforeAcknowledgementWaitForTesting:
    TLWPTAcknowledgementWaitHookForTesting;

{ Signal-forwarder threads this process started that have not ended: on
  Windows, retained thread handles that are not yet signalled; on Unix, the
  forwarder not yet joined. It reads only plain unit state, so a unit that
  finalizes after this one can call it to verify that shutdown joined every
  forwarder before the runtime tears down. }
function ProcessTreeLiveForwardersForTesting: Integer;
{$IFDEF DARWIN}
type
  TAfterForwardSignal = procedure(AProcess: TProcess);
procedure ForwardProcessTreeForTesting(ATree: TLWPTProcessTree;
  AAfterSignal: TAfterForwardSignal);
{$ENDIF}
{$IFDEF MSWINDOWS}
{ Runs the console-control handler as Windows would for AControlType,
  without broadcasting a real event to every process on the console. }
function ProcessTreeDeliverConsoleControlForTesting(
  const AControlType: LongWord): Boolean;
{ True once a parent's bytes wait unread on the inherited control pipe. }
function ProcessTreeInheritedControlPendingForTesting: Boolean;
{$ENDIF}
{$ENDIF}

{$IFDEF OBJECTSTORE_TESTING}
type
  TLWPTProcessSpawnAttemptHook = procedure;

var
  ProcessTreeBeforeUnmanagedSpawnLockTestHook:
    TLWPTProcessSpawnAttemptHook;
{$ENDIF}

{$IF DEFINED(UNIX) AND DEFINED(PROCESSTREE_TESTING)}
const
  ProcessTreeGroupScriptPauseCapacity = 16;

type
  { Scripted setpgid(2) outcomes for one side of process-group setup. The
    zero value is the real kernel behavior. The script is plain data, so a
    forked child inherits it and follows it without leaving
    async-signal-safe code. The child side is every setpgid(0, 0) call; the
    parent side is every call naming a process. }
  TLWPTProcessGroupScript = record
    { The first RejectedCalls calls report EPERM. }
    RejectedCalls: Integer;
    { A rejected call still performs the real setpgid(2) first, reproducing
      Darwin's applied-but-rejected outcome (#299). }
    RejectionTakesEffect: Boolean;
    { The first ScriptedQueries raw group queries (getpgrp(2) in the child,
      getpgid(2) in the parent) return QueryResult instead of asking the
      kernel. A QueryResult of -1 leaves QueryErrorCode in errno. The
      production classification still runs on the scripted raw result. }
    ScriptedQueries: Integer;
    QueryResult: LongInt;
    QueryErrorCode: Integer;
    { Observed counts. }
    Calls: Integer;
    Queries: Integer;
    { Observed retry pauses: how many occurred, the timeout of the most
      recent one, and the setpgid(2) call count when each began. }
    Pauses: Integer;
    PauseMicroseconds: Integer;
    PauseAfterCalls: array[0..ProcessTreeGroupScriptPauseCapacity - 1]
      of Integer;
  end;
  PLWPTProcessGroupScript = ^TLWPTProcessGroupScript;

var
  ProcessTreeChildGroupScript: TLWPTProcessGroupScript;
  ProcessTreeParentGroupScript: TLWPTProcessGroupScript;
  { When non-zero, marking a parent pipe end close-on-exec fails with this
    errno instead of calling fcntl(2). }
  ProcessTreePipeProtectionErrorForTesting: Integer;

{ Resets and queries contention on the Unix spawn-exec gate. }
procedure ResetSpawnExecGuardObservationForTesting;
function SpawnExecGuardContendedForTesting: Boolean;

{ The child's pre-exec side of group setup, applied to the calling process. }
function LeadOwnProcessGroupAfterFork: Boolean;
{ The parent's side of group setup for a direct, unreaped child. }
function IsolateChildProcessGroup(const APID: LongInt;
  out AErrorCode: Integer): Boolean;
{$ENDIF}

implementation

uses
  LWPT.WatchState,
  {$IFDEF UNIX}
  BaseUnix,
  InitC,
  Termio
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Windows
  {$ENDIF};

{$if not declared(FD_CLOEXEC)}
{ POSIX fixes FD_CLOEXEC at 1; Darwin's BaseUnix declares it but Linux
  FPC's does not, so define it where the RTL omits it. }
const
  FD_CLOEXEC = 1;
{$endif}
{$if defined(UNIX) and not declared(F_DUPFD)}
const
  F_DUPFD = 0;
{$endif}

constructor ELWPTProcessStartError.Create(const AExecutable: string;
  const AErrorCode: Integer);
begin
  FExecutable := AExecutable;
  inherited CreateFmt('could not execute "%s": %s',
    [AExecutable, SysErrorMessage(AErrorCode)]);
  ErrorCode := AErrorCode;
end;

procedure TLWPTProcess.PrepareBeforeSpawn;
begin
end;

function TLWPTProcess.ManagesExecCompletion: Boolean;
begin
  Result := False;
end;

const
  ProcessTreeTerminateGraceMilliseconds = 250;
  ProcessTreeTerminatePollMilliseconds = 10;
  ProcessTreeReapTimeoutMilliseconds = 3000;
  ForwardedReapTimeoutMilliseconds = 100;
  ProcessTreeCancellationExitCode = 1;
  SignalExitCodeBase = 128;
  ProcessGroupSetupError = ProcessTreeSetupFailure + #10;
  ManagedProcessTreeEnvironment = PROJECT_NAME + '_PROCESS_TREE_PARENT';
  StatusHandleEnvironment = PROJECT_NAME + '_PROCESS_TREE_STATUS_HANDLE';
  ControlHandleEnvironment = PROJECT_NAME + '_PROCESS_TREE_CONTROL_HANDLE';
  ChannelTokenEnvironment = PROJECT_NAME + '_PROCESS_TREE_CHANNEL_TOKEN';
  AcknowledgementProtocol = PROJECT_NAME + '-ACK/1';
  AcknowledgementHello = 'HELLO';
  AcknowledgementCancel = 'CANCEL';
  AcknowledgementReaped = 'REAPED';
  AcknowledgementFailed = 'FAILED';
  ProtocolBufferCapacity = 4096;

  {$IFDEF MSWINDOWS}
  JobObjectBasicAccountingInformationClass = 1;
  NestedJobRequirement = '; nested Job Objects require Windows 8 or later';
  ToolhelpSnapshotAttempts = 3;
  {$ENDIF}

  { An idle forwarder observes a stop request within one poll interval; the
    bound only matters if one never does. }
  ForwarderStopTimeoutMilliseconds = 5000;
  { A forwarder that has committed to forwarding ends the process itself
    within its own cancellation deadlines, which this comfortably covers. }
  ForwardingCompletionTimeoutMilliseconds = 30000;
  { ForwardingState: the stop flag plus the count of handlers between
    admission and release. }
  ForwardingStoppedFlag = LongInt($40000000);
  ForwardingHandlerCountMask = ForwardingStoppedFlag - 1;

{$IFDEF UNIX}
type
  PSpawnExecWaiter = ^TSpawnExecWaiter;
  TSpawnExecWaiter = record
    Wake: PRTLEvent;
    Next: PSpawnExecWaiter;
  end;
{$ENDIF}

var
  ActiveProcessTrees: TList;
  ActiveProcessTreesCriticalSection: TRTLCriticalSection;
  {$IFDEF UNIX}
  { Held across fork through exec completion so no later spawn can execute a
    newly written binary while an earlier child still holds an inherited
    FD_CLOEXEC write descriptor (#588). Acquired only while holding
    LWPT.Core's handle-setup lock and waited on outside that lock, so for
    guarded spawns file opens in other workers do not stall or deadlock
    against pre-exec waits. }
  SpawnExecStateCriticalSection: TRTLCriticalSection;
  SpawnExecActive: Boolean = False;
  SpawnExecWaitersHead: PSpawnExecWaiter = nil;
  SpawnExecWaitersTail: PSpawnExecWaiter = nil;
  {$IFDEF PROCESSTREE_TESTING}
  SpawnExecGuardContended: LongInt = 0;
  {$ENDIF}
  {$ENDIF}
  SignalForwardingInstalled: Boolean = False;
  { Set at program startup, before any thread runs; read under the
    process-handle setup guard. }
  SignalForwardingOnFirstTree: Boolean = False;
  { Shutdown handshake between the asynchronous signal or console-control
    handlers, the forwarder threads, and unit finalization; see
    AdmitForwardingHandler. A forwarder sets ForwardingInProgress once it has
    committed to forwarding, after which it ends the process itself. }
  ForwardingState: LongInt = 0;
  ForwardingInProgress: LongInt = 0;
  InheritedStatusWriteHandle: PtrInt = -1;
  InheritedControlReadHandle: PtrInt = -1;
  InheritedChannelToken: string = '';
  InheritedControlBuffer: string = '';
  InheritedManagedProcessTree: Boolean = False;

{ Admission and stopping share the single atomic word ForwardingState, so
  every handler's increment and shutdown's setting of ForwardingStoppedFlag
  are totally ordered in that word's modification order: a handler is
  admitted exactly when its increment precedes the flag, and shutdown then
  sees a non-zero count until that handler releases. Interlocked operations
  are atomic but, on AArch64 in FPC 3.2.2, not ordering (plain LDXR/STXR), so
  each is bracketed by ReadWriteBarrier (DMB ISH there, MFENCE or a locked
  add on x86): a handler's wake-up (its pipe write, or its event and flag)
  is ordered before its release, and shutdown's wake-up after it observes a
  zero count. The barriers are single instructions and async-signal-safe. }
function AdmitForwardingHandler: Boolean;
begin
  ReadWriteBarrier;
  Result := (InterlockedIncrement(ForwardingState)
    and ForwardingStoppedFlag) = 0;
  ReadWriteBarrier;
end;

procedure ReleaseForwardingHandler;
begin
  ReadWriteBarrier;
  InterlockedDecrement(ForwardingState);
  ReadWriteBarrier;
end;

function ForwardingStopped: Boolean;
begin
  ReadWriteBarrier;
  Result := (InterlockedCompareExchange(ForwardingState, 0, 0)
    and ForwardingStoppedFlag) <> 0;
  ReadWriteBarrier;
end;

procedure CommitToForwarding;
begin
  ReadWriteBarrier;
  InterlockedExchange(ForwardingInProgress, 1);
  ReadWriteBarrier;
end;

function ForwardingCommitted: Boolean;
begin
  ReadWriteBarrier;
  Result := InterlockedCompareExchange(ForwardingInProgress, 0, 0) <> 0;
  ReadWriteBarrier;
end;

{$IFDEF UNIX}
const
  SignalPipeReadEnd = 0;
  SignalPipeWriteEnd = 1;

type
  TLWPTSignalForwarder = class(TThread)
  protected
    procedure Execute; override;
  end;

const
  { Written by shutdown, never by a handler: no signal is numbered zero. }
  ForwarderStopSentinel = 0;

var
  SignalForwarder: TLWPTSignalForwarder = nil;
  SignalPipe: TFilDes;
  SignalPipeOwner: TPid;

function CSetProcessGroup(const APID,
  AProcessGroupID: LongInt): LongInt; cdecl;
  {$IFDEF LINUX}
  external 'c' name 'setpgid';
  {$ELSE}
  external name 'setpgid';
  {$ENDIF}

function CSignal(const ASignal: LongInt;
  const AHandler: Pointer): Pointer; cdecl;
  {$IFDEF LINUX}
  external 'c' name 'signal';
  {$ELSE}
  external name 'signal';
  {$ENDIF}

function CRaise(const ASignal: LongInt): LongInt; cdecl;
  {$IFDEF LINUX}
  external 'c' name 'raise';
  {$ELSE}
  external name 'raise';
  {$ENDIF}

function SignalHandlerFailed(const AHandler: Pointer): Boolean; inline;
begin
  Result := PtrUInt(AHandler) = High(PtrUInt);
end;

function CGetProcessGroup(const APID: LongInt): LongInt; cdecl;
  {$IFDEF LINUX}
  external 'c' name 'getpgid';
  {$ELSE}
  external name 'getpgid';
  {$ENDIF}

{ select(2) with no descriptors is the pre-exec pause: POSIX lists it as
  async-signal-safe, unlike nanosleep(2). }
function CSelect(const ADescriptorCount: LongInt; const AReadSet, AWriteSet,
  AExceptionSet: Pointer; const ATimeout: PTimeVal): LongInt; cdecl;
  {$IFDEF LINUX}
  external 'c' name 'select';
  {$ELSE}
  external name 'select';
  {$ENDIF}

type
  { id_t, which holds the process ID that waitid takes. }
  TLWPTWaitID = {$IF DEFINED(FREEBSD) OR DEFINED(DRAGONFLY)}Int64{$ELSE}LongInt{$ENDIF};

{ waitid(2) with WSTOPPED|WNOHANG|WNOWAIT detects a child stopped before exec
  without reaping an exited or signalled child whose status TProcess owns. }
function CWaitID(const AIdType: LongInt; const AId: TLWPTWaitID;
  const ASigInfo: Pointer; const AOptions: LongInt): LongInt; cdecl;
  {$IFDEF LINUX}
  external 'c' name 'waitid';
  {$ELSE}
  external name 'waitid';
  {$ENDIF}

const
  { P_PID, WSTOPPED and WNOWAIT, whose values each system chooses. }
  {$IF DEFINED(DARWIN)}
  WaitIDProcessType = 1;
  WaitIDStoppedFlag = $00000008;
  WaitIDNoWaitFlag = $00000020;
  {$ELSEIF DEFINED(LINUX)}
  WaitIDProcessType = 1;
  WaitIDStoppedFlag = $00000002;
  WaitIDNoWaitFlag = $01000000;
  {$ELSEIF DEFINED(FREEBSD) OR DEFINED(DRAGONFLY)}
  WaitIDProcessType = 0;
  WaitIDStoppedFlag = $00000002;
  WaitIDNoWaitFlag = $00000008;
  {$ELSEIF DEFINED(OPENBSD)}
  WaitIDProcessType = 2;
  WaitIDStoppedFlag = $00000002;
  WaitIDNoWaitFlag = $00000010;
  {$ELSEIF DEFINED(NETBSD)}
  WaitIDProcessType = 1;
  WaitIDStoppedFlag = $00000002;
  WaitIDNoWaitFlag = $00010000;
  {$ELSE}
  {$ERROR Define waitid P_PID, WSTOPPED and WNOWAIT constants for this Unix target}
  {$ENDIF}
  {$IFDEF DRAGONFLY}
  ChildStoppedCode = 5; { CLD_STOPPED }
  {$ENDIF}
  ExecWaitPollMilliseconds = 10;
  ExecFailureReapGraceMilliseconds = 100;

type
  { Zeroed buffer large enough for siginfo_t on every Unix target. si_signo is
    the first LongInt on all of them. DragonFly leaves it zero for a stopped
    child and sets only si_code, the third. }
  TLWPTWaitIDSigInfo = record
    Signo, ErrorNumber, Code: LongInt;
    Padding: array[0..61] of LongInt;
  end;

function ChildIsStoppedBeforeExec(const AChildPID: LongInt): Boolean;
var
  Info: TLWPTWaitIDSigInfo;
  WaitResult: LongInt;
begin
  Result := False;
  if AChildPID <= 0 then Exit;
  FillChar(Info, SizeOf(Info), 0);
  repeat
    WaitResult := CWaitID(WaitIDProcessType, AChildPID, @Info,
      WaitIDStoppedFlag or WNOHANG or WaitIDNoWaitFlag);
  until (WaitResult >= 0) or (InitC.cerrno <> ESysEINTR);
  Result := (WaitResult = 0)
    and {$IFDEF DRAGONFLY}(Info.Code = ChildStoppedCode){$ELSE}(Info.Signo = SIGCHLD){$ENDIF};
end;

{ Waits on the non-blocking close-on-exec guard pipe until the child closes it
  at exec/exit (epwEOF), writes an errno code (epwCode), or stops before exec
  (epwStopped). Returning on epwStopped avoids deadlocking the spawn-exec gate
  if a child is stopped before exec; any inherited write descriptor that child
  still holds remains open until it resumes, and a resulting ETXTBSY is
  reported via ELWPTProcessStartError instead of exit 127. }
function WaitForProcessExecPipe(const AReadDescriptor: LongInt;
  const AChildPID: LongInt; out ACode, APipeError: LongInt):
  TLWPTExecPipeWaitResult;
var
  CodeBytes: array[0..SizeOf(LongInt) - 1] of Byte;
  PollEntry: TPollFd;
  BytesRead, ErrCode, Ready, TotalRead: LongInt;
begin
  ACode := 0;
  APipeError := 0;
  TotalRead := 0;
  FillChar(CodeBytes, SizeOf(CodeBytes), 0);
  repeat
    PollEntry.fd := AReadDescriptor;
    PollEntry.events := POLLIN;
    PollEntry.revents := 0;
    Ready := FpPoll(@PollEntry, 1, ExecWaitPollMilliseconds);
    if Ready < 0 then
    begin
      ErrCode := FpGetErrNo;
      if ErrCode = ESysEINTR then Continue;
      APipeError := ErrCode;
      Exit(epwError);
    end;
    if Ready > 0 then
    begin
      repeat
        BytesRead := FpRead(AReadDescriptor, CodeBytes[TotalRead],
          SizeOf(CodeBytes) - TotalRead);
        if BytesRead > 0 then
        begin
          Inc(TotalRead, BytesRead);
          if TotalRead = SizeOf(CodeBytes) then
          begin
            Move(CodeBytes[0], ACode, SizeOf(ACode));
            Exit(epwCode);
          end;
        end
        else if BytesRead = 0 then
        begin
          if TotalRead = 0 then Exit(epwEOF);
          APipeError := ESysEIO;
          Exit(epwError);
        end
        else
        begin
          ErrCode := FpGetErrNo;
          if ErrCode = ESysEINTR then Continue;
          if (ErrCode = ESysEAGAIN) or (ErrCode = ESysEWOULDBLOCK) then Break;
          APipeError := ErrCode;
          Exit(epwError);
        end;
      until False;
    end;
    if (TotalRead = 0) and ChildIsStoppedBeforeExec(AChildPID) then
      Exit(epwStopped);
  until False;
end;

const
  MicrosecondsPerMillisecond = 1000;
  { Failure return of the libc process-group calls; errno holds the cause. }
  LibcCallFailed = -1;

type
  TLWPTProcessGroupQuery = (pgqLeader, pgqNotLeader, pgqExited);

{$IFDEF PROCESSTREE_TESTING}
function ProcessGroupScript(const APID: LongInt): PLWPTProcessGroupScript;
begin
  if APID = 0 then Result := @ProcessTreeChildGroupScript
  else Result := @ProcessTreeParentGroupScript;
end;

{ Plain record writes only, so the forked child may record. }
procedure RecordGroupSetupPause(var AScript: TLWPTProcessGroupScript;
  const AMicroseconds: Integer);
begin
  if AScript.Pauses <= High(AScript.PauseAfterCalls) then
    AScript.PauseAfterCalls[AScript.Pauses] := AScript.Calls;
  Inc(AScript.Pauses);
  AScript.PauseMicroseconds := AMicroseconds;
end;
{$ENDIF}

function SetProcessGroup(const APID, AProcessGroupID: LongInt): LongInt;
{$IFDEF PROCESSTREE_TESTING}
var
  Script: PLWPTProcessGroupScript;
{$ENDIF}
begin
  {$IFDEF PROCESSTREE_TESTING}
  Script := ProcessGroupScript(APID);
  Inc(Script^.Calls);
  if Script^.Calls <= Script^.RejectedCalls then
  begin
    if Script^.RejectionTakesEffect then
      CSetProcessGroup(APID, AProcessGroupID);
    InitC.cerrno := ESysEPERM;
    Exit(-1);
  end;
  {$ENDIF}
  Result := CSetProcessGroup(APID, AProcessGroupID);
end;

{ The parent and the forked child both call setpgid(2) so the group exists
  before either side proceeds. Darwin can apply one side's call and still
  report EPERM to the other (#299: observed on macOS 26 arm64 with the target
  already leading its own group). The postcondition, not the return code,
  decides; a still-unmet EPERM is retried briefly in case the winning call is
  mid-transition. Any other error, or an EPERM that outlives the retries, is a
  real isolation failure. }

{ Runs in the forked child before exec: setpgid(2), getpgrp(2), getpid(2),
  and select(2) only, all async-signal-safe. }
function CurrentProcessGroup: LongInt;
begin
  {$IFDEF PROCESSTREE_TESTING}
  Inc(ProcessTreeChildGroupScript.Queries);
  if ProcessTreeChildGroupScript.Queries
    <= ProcessTreeChildGroupScript.ScriptedQueries then
    Exit(ProcessTreeChildGroupScript.QueryResult);
  {$ENDIF}
  Result := FpGetpgrp;
end;

function LeadsOwnProcessGroup: Boolean;
begin
  Result := CurrentProcessGroup = FpGetpid;
end;

procedure PauseBeforeGroupSetupRetryAfterFork;
var
  Timeout: TTimeVal;
begin
  Timeout.tv_sec := 0;
  Timeout.tv_usec := ProcessTreeGroupSetupRetryMilliseconds
    * MicrosecondsPerMillisecond;
  {$IFDEF PROCESSTREE_TESTING}
  RecordGroupSetupPause(ProcessTreeChildGroupScript, Timeout.tv_usec);
  {$ENDIF}
  CSelect(0, nil, nil, nil, @Timeout);
end;

function LeadOwnProcessGroupAfterFork: Boolean;
var
  Attempt: Integer;
begin
  for Attempt := 1 to ProcessTreeGroupSetupAttempts do
  begin
    if Attempt > 1 then PauseBeforeGroupSetupRetryAfterFork;
    if SetProcessGroup(0, 0) = 0 then Exit(True);
    if InitC.cerrno <> ESysEPERM then Exit(False);
    if LeadsOwnProcessGroup then Exit(True);
  end;
  Result := False;
end;

{ APID is this tree's direct child and is still unreaped: TProcess reaps only
  through its own waitpid on that PID, which cannot run before Execute
  returns, and LWPT installs no SIGCHLD disposition or wildcard wait. The PID
  therefore cannot be recycled while it is queried here. }
function ProcessGroupOf(const APID: LongInt): LongInt;
begin
  {$IFDEF PROCESSTREE_TESTING}
  Inc(ProcessTreeParentGroupScript.Queries);
  if ProcessTreeParentGroupScript.Queries
    <= ProcessTreeParentGroupScript.ScriptedQueries then
  begin
    if ProcessTreeParentGroupScript.QueryResult = LibcCallFailed then
      InitC.cerrno := ProcessTreeParentGroupScript.QueryErrorCode;
    Exit(ProcessTreeParentGroupScript.QueryResult);
  end;
  {$ENDIF}
  Result := CGetProcessGroup(APID);
end;

function QueryChildProcessGroup(const APID: LongInt): TLWPTProcessGroupQuery;
var
  ErrorCode: Integer;
  ProcessGroupID: LongInt;
begin
  ProcessGroupID := ProcessGroupOf(APID);
  if ProcessGroupID = APID then Exit(pgqLeader);
  if ProcessGroupID = LibcCallFailed then
  begin
    ErrorCode := InitC.cerrno;
    { Darwin cannot query an exited child. Its exit status still reaches
      the caller through the ordinary wait. }
    if ErrorCode = ESysESRCH then Exit(pgqExited);
  end;
  Result := pgqNotLeader;
end;

procedure PauseBeforeGroupSetupRetry;
begin
  {$IFDEF PROCESSTREE_TESTING}
  RecordGroupSetupPause(ProcessTreeParentGroupScript,
    ProcessTreeGroupSetupRetryMilliseconds * MicrosecondsPerMillisecond);
  {$ENDIF}
  Sleep(ProcessTreeGroupSetupRetryMilliseconds);
end;

function IsolateChildProcessGroup(const APID: LongInt;
  out AErrorCode: Integer): Boolean;
var
  Attempt: Integer;
begin
  AErrorCode := 0;
  for Attempt := 1 to ProcessTreeGroupSetupAttempts do
  begin
    if Attempt > 1 then PauseBeforeGroupSetupRetry;
    if SetProcessGroup(APID, APID) = 0 then Exit(True);
    { SetProcessGroup is a libc call: read libc's errno, not FpGetErrNo, or
      the benign post-exec EACCES race reads as a stale unrelated code and
      kills a healthy child. EACCES proves the child has passed the pre-exec
      fork handler; ESRCH means it has already exited. }
    AErrorCode := InitC.cerrno;
    if AErrorCode in [ESysEACCES, ESysESRCH] then Exit(True);
    if AErrorCode <> ESysEPERM then Exit(False);
    if QueryChildProcessGroup(APID) in [pgqLeader, pgqExited] then
      Exit(True);
  end;
  Result := False;
end;
{$ENDIF}

{$IFDEF MSWINDOWS}
{$PACKRECORDS C}
type
  TLWPTJobObjectBasicAccountingInformation = record
    TotalUserTime: Int64;
    TotalKernelTime: Int64;
    ThisPeriodTotalUserTime: Int64;
    ThisPeriodTotalKernelTime: Int64;
    TotalPageFaultCount: DWORD;
    TotalProcesses: DWORD;
    ActiveProcesses: DWORD;
    TotalTerminatedProcesses: DWORD;
  end;
{$PACKRECORDS DEFAULT}

type
  TLWPTConsoleControlForwarder = class(TThread)
  protected
    procedure Execute; override;
  end;

  TLWPTInheritedControlForwarder = class(TThread)
  protected
    procedure Execute; override;
  end;

const
  WindowsControlExitCode = DWORD($C000013A);
  ToolhelpSnapshotProcesses = DWORD($00000002);

{$PACKRECORDS C}
type
  { FPC 3.2.2's Win64 Windows unit omits the Toolhelp process-enumeration
    surface, so keep the SDK ABI local just like the Job Object imports below. }
  TLWPTProcessEntry32W = record
    Size: DWORD;
    UsageCount: DWORD;
    ProcessID: DWORD;
    DefaultHeapID: PtrUInt;
    ModuleID: DWORD;
    ThreadCount: DWORD;
    ParentProcessID: DWORD;
    BasePriority: LongInt;
    Flags: DWORD;
    ExecutableFile: array[0..259] of WideChar;
  end;
{$PACKRECORDS DEFAULT}

var
  ConsoleControlEvent: THandle = 0;
  { Set by the console-control handler before it signals ConsoleControlEvent,
    so the forwarder can tell a control event from a shutdown wake-up. }
  ConsoleControlReceived: LongInt = 0;
  ConsoleControlForwarder: TLWPTConsoleControlForwarder = nil;
  InheritedControlForwarder: TLWPTInheritedControlForwarder = nil;
  {$IFDEF PROCESSTREE_TESTING}
  ForwarderThreadHandles: array[0..1] of THandle;
  ForwarderThreadHandleCount: Integer = 0;
  {$ENDIF}

function LWPTCreateJobObject(const ASecurityAttributes: Pointer;
  const AName: PWideChar): THandle; stdcall;
  external 'kernel32.dll' name 'CreateJobObjectW';
function LWPTAssignProcessToJobObject(const AJob,
  AProcess: THandle): BOOL; stdcall;
  external 'kernel32.dll' name 'AssignProcessToJobObject';
function LWPTTerminateJobObject(const AJob: THandle;
  const AExitCode: UINT): BOOL; stdcall;
  external 'kernel32.dll' name 'TerminateJobObject';
function LWPTQueryInformationJobObject(const AJob: THandle;
  const AInformationClass: DWORD; const AInformation: Pointer;
  const AInformationLength: DWORD; const AReturnLength: PDWORD): BOOL; stdcall;
  external 'kernel32.dll' name 'QueryInformationJobObject';
function LWPTCreateToolhelp32Snapshot(const AFlags,
  AProcessID: DWORD): THandle; stdcall;
  external 'kernel32.dll' name 'CreateToolhelp32Snapshot';
function LWPTProcess32FirstW(const ASnapshot: THandle;
  var AEntry: TLWPTProcessEntry32W): BOOL; stdcall;
  external 'kernel32.dll' name 'Process32FirstW';
function LWPTProcess32NextW(const ASnapshot: THandle;
  var AEntry: TLWPTProcessEntry32W): BOOL; stdcall;
  external 'kernel32.dll' name 'Process32NextW';

constructor TLWPTProcessTree.TWindowsState.Create;
begin
  inherited Create;
  FJobHandle := LWPTCreateJobObject(nil, nil);
  if FJobHandle = 0 then RaiseLastOSError;
end;

destructor TLWPTProcessTree.TWindowsState.Destroy;
begin
  if FJobHandle <> 0 then Windows.CloseHandle(FJobHandle);
  inherited Destroy;
end;

function TLWPTProcessTree.TWindowsState.HasActiveProcesses: Boolean;
var
  Accounting: TLWPTJobObjectBasicAccountingInformation;
  ErrorCode: DWORD;
begin
  FillChar(Accounting, SizeOf(Accounting), 0);
  if not LWPTQueryInformationJobObject(FJobHandle,
    JobObjectBasicAccountingInformationClass, @Accounting,
    SizeOf(Accounting), nil) then
  begin
    ErrorCode := Windows.GetLastError;
    raise EOSError.CreateFmt('could not inspect process Job Object: %s',
      [SysErrorMessage(ErrorCode)]);
  end;
  Result := Accounting.ActiveProcesses > 0;
end;

function TLWPTProcessTree.TWindowsState.TryAssignProcess(
  const AProcessHandle: THandle; out AErrorCode: LongWord): Boolean;
begin
  Result := LWPTAssignProcessToJobObject(FJobHandle, AProcessHandle);
  if Result then AErrorCode := 0
  else AErrorCode := Windows.GetLastError;
end;

function TLWPTProcessTree.TWindowsState.TryTerminate(
  const AExitCode: LongWord; out AErrorCode: LongWord): Boolean;
begin
  Result := LWPTTerminateJobObject(FJobHandle, AExitCode);
  if Result then AErrorCode := 0
  else AErrorCode := Windows.GetLastError;
end;

function TLWPTProcessTree.TWindowsState.WaitUntilEmptyBefore(
  const ADeadline: QWord): Boolean;
begin
  while HasActiveProcesses and (GetTickCount64 < ADeadline) do
    Sleep(ProcessTreeTerminatePollMilliseconds);
  Result := not HasActiveProcesses;
end;

function ProcessExitedBefore(const AProcessHandle: THandle;
  const ADeadline: QWord): Boolean;
var
  CurrentTick: QWord;
  RemainingMilliseconds: QWord;
begin
  if AProcessHandle = 0 then Exit(True);
  CurrentTick := GetTickCount64;
  if CurrentTick >= ADeadline then
    Exit(Windows.WaitForSingleObject(AProcessHandle, 0)
      = Windows.WAIT_OBJECT_0);
  RemainingMilliseconds := ADeadline - CurrentTick;
  if RemainingMilliseconds > High(DWORD) then
    RemainingMilliseconds := High(DWORD);
  Result := Windows.WaitForSingleObject(AProcessHandle,
    DWORD(RemainingMilliseconds)) = Windows.WAIT_OBJECT_0;
end;
{$ENDIF}

function ProtocolFrame(const AToken, AKind: string): string;
begin
  Result := AcknowledgementProtocol + ' ' + AToken + ' ' + AKind
    + LineEnding;
end;

function CancellationFrame(const AToken: string;
  const ADescendantDeadline, AAcknowledgementDeadline: QWord): string;
begin
  Result := AcknowledgementProtocol + ' ' + AToken + ' '
    + AcknowledgementCancel + ' ' + UIntToStr(ADescendantDeadline) + ' '
    + UIntToStr(AAcknowledgementDeadline) + LineEnding;
end;

function WriteProtocolFrame(const AHandle: PtrInt;
  const AFrame: string): Boolean;
{$IFDEF MSWINDOWS}
var
  BytesWritten: DWORD;
{$ENDIF}
begin
  if (AHandle < 0) or (AFrame = '') then Exit(False);
  {$IFDEF UNIX}
  Result := FpWrite(AHandle, AFrame[1], Length(AFrame)) = Length(AFrame);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  BytesWritten := 0;
  Result := Windows.WriteFile(THandle(AHandle), AFrame[1], Length(AFrame),
    BytesWritten, nil) and (BytesWritten = DWORD(Length(AFrame)));
  {$ENDIF}
end;

{$IFDEF MSWINDOWS}
function WriteProtocolFrameWithFailure(const AHandle: PtrInt;
  const AFrame: string; out AErrorCode, ABytesWritten: DWORD): Boolean;
begin
  AErrorCode := Windows.ERROR_INVALID_HANDLE;
  ABytesWritten := 0;
  if (AHandle < 0) or (AFrame = '') then Exit(False);
  if not Windows.WriteFile(THandle(AHandle), AFrame[1], Length(AFrame),
    ABytesWritten, nil) then
  begin
    AErrorCode := Windows.GetLastError;
    Exit(False);
  end;
  if ABytesWritten <> DWORD(Length(AFrame)) then
  begin
    AErrorCode := Windows.ERROR_WRITE_FAULT;
    Exit(False);
  end;
  AErrorCode := Windows.ERROR_SUCCESS;
  Result := True;
end;
{$ENDIF}

procedure CloseProtocolHandle(var AHandle: PtrInt);
begin
  if AHandle < 0 then Exit;
  {$IFDEF UNIX}
  FpClose(AHandle);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Windows.CloseHandle(THandle(AHandle));
  {$ENDIF}
  AHandle := -1;
end;

function NewChannelToken: string;
var
  ChannelID: TGUID;
begin
  if CreateGUID(ChannelID) <> 0 then
    raise EOSError.Create('could not create process-tree channel token');
  Result := GUIDToString(ChannelID);
  Result := StringReplace(Result, '{', '', [rfReplaceAll]);
  Result := StringReplace(Result, '}', '', [rfReplaceAll]);
  Result := StringReplace(Result, '-', '', [rfReplaceAll]);
end;

{$IFDEF UNIX}
function ProcessGroupExists(const AProcessGroupID: LongInt;
  out AErrorCode: Integer): Boolean; forward;
{$ENDIF}

function TryReadProtocolBytes(const AHandle: PtrInt;
  out ABytes: string): Boolean;
const
  ReadCapacity = 512;
{$IFDEF UNIX}
var
  Buffer: array[0..ReadCapacity - 1] of Byte;
  BytesRead: LongInt;
{$ENDIF}
{$IFDEF MSWINDOWS}
var
  Available, BytesRead: DWORD;
  Buffer: array[0..ReadCapacity - 1] of Byte;
{$ENDIF}
begin
  Result := False;
  ABytes := '';
  if AHandle < 0 then Exit;
  {$IFDEF UNIX}
  BytesRead := FpRead(AHandle, Buffer, SizeOf(Buffer));
  if BytesRead <= 0 then Exit;
  SetLength(ABytes, BytesRead);
  Move(Buffer[0], ABytes[1], BytesRead);
  Result := True;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Available := 0;
  if not Windows.PeekNamedPipe(THandle(AHandle), nil, 0, nil,
    @Available, nil) then Exit;
  if Available = 0 then Exit;
  if Available > SizeOf(Buffer) then Available := SizeOf(Buffer);
  BytesRead := 0;
  if not Windows.ReadFile(THandle(AHandle), Buffer[0], Available,
    BytesRead, nil) or (BytesRead = 0) then Exit;
  SetLength(ABytes, BytesRead);
  Move(Buffer[0], ABytes[1], BytesRead);
  Result := True;
  {$ENDIF}
end;

function FeedProcessTreeProtocol(var ABuffer: string;
  const ABytes: string; out ALine: string): TLWPTProtocolReadResult;
var
  NewlinePosition: Integer;
begin
  ALine := '';
  ABuffer := ABuffer + ABytes;
  if Length(ABuffer) > ProtocolBufferCapacity then
  begin
    ABuffer := '';
    Exit(prrRejected);
  end;
  NewlinePosition := Pos(#10, ABuffer);
  if NewlinePosition = 0 then Exit(prrPending);
  ALine := Trim(Copy(ABuffer, 1, NewlinePosition - 1));
  Delete(ABuffer, 1, NewlinePosition);
  Result := prrFrame;
end;

function ReadProtocolLineBefore(const AHandle: PtrInt;
  const ADeadline: QWord; var ABuffer: string;
  out ALine: string): Boolean;
var
  Bytes: string;
  ReadResult: TLWPTProtocolReadResult;
begin
  ReadResult := FeedProcessTreeProtocol(ABuffer, '', ALine);
  if ReadResult <> prrPending then Exit(True);
  repeat
    if TryReadProtocolBytes(AHandle, Bytes) then
      ReadResult := FeedProcessTreeProtocol(ABuffer, Bytes, ALine)
    else
    begin
      Sleep(ProcessTreeTerminatePollMilliseconds);
      ReadResult := prrPending;
    end;
  until (ReadResult <> prrPending) or (GetTickCount64 >= ADeadline);
  Result := ReadResult <> prrPending;
end;

function ParseCancellationFrame(const ALine, AToken: string;
  out ADescendantDeadline, AAcknowledgementDeadline: QWord): Boolean;
var
  Fields: TStringList;
begin
  Result := False;
  ADescendantDeadline := 0;
  AAcknowledgementDeadline := 0;
  Fields := TStringList.Create;
  try
    Fields.Delimiter := ' ';
    Fields.StrictDelimiter := True;
    Fields.DelimitedText := ALine;
    if (Fields.Count <> 5)
       or (Fields[0] <> AcknowledgementProtocol)
       or (Fields[1] <> AToken)
       or (Fields[2] <> AcknowledgementCancel) then Exit;
    if not TryStrToQWord(Fields[3], ADescendantDeadline) then Exit;
    if not TryStrToQWord(Fields[4], AAcknowledgementDeadline) then Exit;
    Result := (ADescendantDeadline > 0)
      and (AAcknowledgementDeadline >= ADescendantDeadline);
  finally
    Fields.Free;
  end;
end;

procedure TLWPTProcessTree.CreateAcknowledgementChannels;
{$IFDEF UNIX}
var
  ControlPipe, StatusPipe: TFilDes;
{$ENDIF}
{$IFDEF MSWINDOWS}
var
  ControlRead, ControlWrite, StatusRead, StatusWrite: THandle;
  SecurityAttributes: Windows.TSecurityAttributes;
{$ENDIF}
begin
  FStatusReadHandle := -1;
  FChildStatusWriteHandle := -1;
  FControlWriteHandle := -1;
  FChildControlReadHandle := -1;
  {$IFDEF UNIX}
  { On FreeBSD and DragonFly, FpPipe can return the first descriptor
    instead of 0. }
  if FpPipe(StatusPipe) = -1 then RaiseLastOSError;
  FStatusReadHandle := StatusPipe[0];
  FChildStatusWriteHandle := StatusPipe[1];
  try
    if FpPipe(ControlPipe) = -1 then RaiseLastOSError;
    FChildControlReadHandle := ControlPipe[0];
    FControlWriteHandle := ControlPipe[1];
    if (FpFcntl(FStatusReadHandle, F_SetFD, FD_CLOEXEC) < 0)
       or (FpFcntl(FChildStatusWriteHandle, F_SetFD, FD_CLOEXEC) < 0)
       or (FpFcntl(FControlWriteHandle, F_SetFD, FD_CLOEXEC) < 0)
       or (FpFcntl(FChildControlReadHandle, F_SetFD, FD_CLOEXEC) < 0)
       or (FpFcntl(FStatusReadHandle, F_SetFl, O_NONBLOCK) < 0)
       or (FpFcntl(FControlWriteHandle, F_SetFl, O_NONBLOCK) < 0) then
      RaiseLastOSError;
  except
    CloseAcknowledgementChannels;
    raise;
  end;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  FillChar(SecurityAttributes, SizeOf(SecurityAttributes), 0);
  SecurityAttributes.nLength := SizeOf(SecurityAttributes);
  SecurityAttributes.bInheritHandle := True;
  if not Windows.CreatePipe(StatusRead, StatusWrite, @SecurityAttributes,
    4096) then RaiseLastOSError;
  FStatusReadHandle := PtrInt(StatusRead);
  FChildStatusWriteHandle := PtrInt(StatusWrite);
  try
    if not Windows.CreatePipe(ControlRead, ControlWrite,
      @SecurityAttributes, 4096) then RaiseLastOSError;
    FChildControlReadHandle := PtrInt(ControlRead);
    FControlWriteHandle := PtrInt(ControlWrite);
    if not Windows.SetHandleInformation(StatusRead,
      Windows.HANDLE_FLAG_INHERIT, 0)
       or not Windows.SetHandleInformation(ControlWrite,
      Windows.HANDLE_FLAG_INHERIT, 0) then RaiseLastOSError;
  except
    CloseAcknowledgementChannels;
    raise;
  end;
  {$ENDIF}
end;

procedure TLWPTProcessTree.CloseChildAcknowledgementHandles;
begin
  CloseProtocolHandle(FChildStatusWriteHandle);
  CloseProtocolHandle(FChildControlReadHandle);
end;

procedure TLWPTProcessTree.CloseAcknowledgementChannels;
begin
  CloseProtocolHandle(FStatusReadHandle);
  CloseProtocolHandle(FChildStatusWriteHandle);
  CloseProtocolHandle(FControlWriteHandle);
  CloseProtocolHandle(FChildControlReadHandle);
end;

procedure TLWPTProcessTree.RegisterActive;
begin
  EnterCriticalSection(ActiveProcessTreesCriticalSection);
  try
    if FRegistered then Exit;
    ActiveProcessTrees.Add(Self);
    FRegistered := True;
  finally
    LeaveCriticalSection(ActiveProcessTreesCriticalSection);
  end;
end;

procedure TLWPTProcessTree.UnregisterActive;
begin
  EnterCriticalSection(ActiveProcessTreesCriticalSection);
  try
    if not FRegistered then Exit;
    ActiveProcessTrees.Remove(Self);
    FRegistered := False;
  finally
    LeaveCriticalSection(ActiveProcessTreesCriticalSection);
  end;
end;

constructor TLWPTProcessTree.Create(const AProcess: TProcess);
begin
  inherited Create;
  FProcess := nil;
  FStatusReadHandle := -1;
  FChildStatusWriteHandle := -1;
  FControlWriteHandle := -1;
  FChildControlReadHandle := -1;
  FCriticalSectionInitialized := False;
  if not Assigned(AProcess) then
    raise EArgumentNilException.Create('process');
  FProcess := AProcess;
  FChannelToken := NewChannelToken;
  InitCriticalSection(FTerminationCriticalSection);
  FCriticalSectionInitialized := True;
  FRegistered := False;
  FImmediateTerminationRequested := 0;
  FAcknowledgementRegistered := False;
  FAcknowledgementFinished := False;
  FAcknowledgementSucceeded := False;
  FCancellationStarted := False;
  FCancellationAcknowledgementRequired := False;
  FCancellationAcknowledgementDeadline := 0;
  {$IFDEF UNIX}
  FGroupKillSent := False;
  FProcess.OnForkEvent := HandleFork;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  FWindowsState := TWindowsState.Create;
  { Windows 8+ permits the suspended child to join this inner job while
    retaining inherited membership in an enclosing LWPT or host job. }
  FProcess.InheritHandles := True;
  FProcess.Options := FProcess.Options + [poRunSuspended];
  {$ENDIF}
end;

function EnvironmentEntryName(const AEntry: string): string;
var
  Separator: Integer;
begin
  Separator := Pos('=', AEntry);
  if Separator = 0 then Result := AEntry
  else Result := Copy(AEntry, 1, Separator - 1);
end;

function EnvironmentNamesEqual(const ALeft, ARight: string): Boolean;
begin
  {$IFDEF MSWINDOWS}
  Result := SameText(ALeft, ARight);
  {$ELSE}
  Result := ALeft = ARight;
  {$ENDIF}
end;

procedure SetProcessEnvironmentEntry(const AEnvironment: TStrings;
  const AName, AValue: string);
var
  EnvironmentIndex: Integer;
begin
  for EnvironmentIndex := AEnvironment.Count - 1 downto 0 do
    if EnvironmentNamesEqual(
      EnvironmentEntryName(AEnvironment[EnvironmentIndex]), AName) then
      AEnvironment.Delete(EnvironmentIndex);
  AEnvironment.Add(AName + '=' + AValue);
end;

function ProcessEnvironmentEntry(const AEnvironment: TStrings;
  const AName: string): string;
var
  Entry: string;
begin
  for Entry in AEnvironment do
    if EnvironmentNamesEqual(EnvironmentEntryName(Entry), AName) then
      Exit(Copy(Entry, Length(AName) + 2, MaxInt));
  Result := '';
end;

procedure TLWPTProcessTree.MarkManagedChild;
begin
  { AppendProcessEnvironment, not a direct sweep: concurrent job threads
    materialising here raced the RTL's unsynchronised lazy env count and
    could truncate a child's environment (see LWPT.Core). }
  if FProcess.Environment.Count = 0 then
    AppendProcessEnvironment(FProcess.Environment);
  SetProcessEnvironmentEntry(FProcess.Environment,
    ManagedProcessTreeEnvironment, IntToStr(GetProcessID));
  SetProcessEnvironmentEntry(FProcess.Environment,
    StatusHandleEnvironment, IntToStr(FChildStatusWriteHandle));
  SetProcessEnvironmentEntry(FProcess.Environment,
    ControlHandleEnvironment, IntToStr(FChildControlReadHandle));
  SetProcessEnvironmentEntry(FProcess.Environment,
    ChannelTokenEnvironment, FChannelToken);
end;

destructor TLWPTProcessTree.Destroy;
var
  FinishGroup: Boolean;
begin
  FinishGroup := FRegistered and Watching;
  UnregisterActive;
  { A watched launcher can exit successfully while a child still owns
    its ports or files. Join the registered cancellation sweep before
    checking the group. Ordinary commands retain their release policy. }
  if FinishGroup then
    try
      if HasActiveOwnedProcesses then Terminate;
    except
      on E: Exception do RecordWatchCleanupFailure(E.Message);
    end;
  CloseAcknowledgementChannels;
  {$IFDEF UNIX}
  if Assigned(FProcess) then FProcess.OnForkEvent := nil;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  FreeAndNil(FWindowsState);
  {$ENDIF}
  if FCriticalSectionInitialized then
  begin
    DoneCriticalSection(FTerminationCriticalSection);
    FCriticalSectionInitialized := False;
  end;
  inherited Destroy;
end;

{$IFDEF UNIX}
procedure TLWPTProcessTree.HandleFork(ASender: TObject);
var
  NullInput: LongInt;
begin
  { Keep the watcher in the foreground for terminal interrupts. A
    background read from that terminal would suspend the child group.
    Redirect only terminal input, never a pipe or a redirected file. }
  if FReserveTerminal then
  begin
    NullInput := FpOpen(PChar('/dev/null'), O_RdOnly);
    if NullInput < 0 then FpExit(ProcessTreeSetupExitCode);
    if NullInput <> StdInputHandle then
    begin
      if FpDup2(NullInput, StdInputHandle) < 0 then FpExit(ProcessTreeSetupExitCode);
      FpClose(NullInput);
    end;
  end;
  { A forked child resets the forwarding handlers before exec. setpgid(2)
    signal(3), and fcntl(2) are async-signal-safe in this post-fork path. Only
    this tree's child channel ends may survive exec; every unrelated process
    inherits them as close-on-exec. }
  if LeadOwnProcessGroupAfterFork
     and (FpFcntl(FChildStatusWriteHandle, F_SetFD, 0) = 0)
     and (FpFcntl(FChildControlReadHandle, F_SetFD, 0) = 0)
     and not SignalHandlerFailed(CSignal(SIGTERM, nil))
     and not SignalHandlerFailed(CSignal(SIGINT, nil))
     and not SignalHandlerFailed(CSignal(SIGPIPE, nil)) then Exit;
  FpWrite(StdErrorHandle, ProcessGroupSetupError[1],
    Length(ProcessGroupSetupError));
  FpExit(ProcessTreeSetupExitCode);
end;
{$ENDIF}

{$IFDEF MSWINDOWS}
procedure TLWPTProcessTree.TerminateCreatedProcess;
var
  ErrorCode: DWORD;
begin
  if not Windows.TerminateProcess(FProcess.ProcessHandle,
    ProcessTreeSetupExitCode) then
  begin
    ErrorCode := Windows.GetLastError;
    if Windows.WaitForSingleObject(FProcess.ProcessHandle, 0)
      <> Windows.WAIT_OBJECT_0 then
      raise EOSError.CreateFmt('could not terminate isolated process: %s',
        [SysErrorMessage(ErrorCode)]);
  end;
  Windows.WaitForSingleObject(FProcess.ProcessHandle, Windows.INFINITE);
end;
{$ENDIF}

const
  PipeProtectionFailure = 'could not protect child process pipes: %s';

{$IFDEF UNIX}
{ Marks one parent-side pipe end close-on-exec; a closed end (-1) needs
  nothing. FPC 3.2.2's TProcess creates its pipes without FD_CLOEXEC, and a
  forked child closes only its own pipes' parent ends. Without this, every
  later fork copies the descriptor, and a child's standard input never
  reaches end-of-file while the copy lives (#448). }
function ProtectParentPipeEnd(const AHandle: THandle;
  var AErrorCode: Integer): Boolean;
begin
  Result := True;
  if AHandle < 0 then Exit;
  {$IFDEF PROCESSTREE_TESTING}
  if ProcessTreePipeProtectionErrorForTesting <> 0 then
  begin
    AErrorCode := ProcessTreePipeProtectionErrorForTesting;
    Exit(False);
  end;
  {$ENDIF}
  if FpFcntl(AHandle, F_SetFD, FD_CLOEXEC) = 0 then Exit;
  AErrorCode := FpGetErrNo;
  Result := False;
end;
{$ENDIF}

{ Runs under the process-handle setup guard, right after AProcess.Execute,
  so no other spawn can fork while the parent's pipe ends are inheritable.
  On Windows there is nothing to change: FPC 3.2.2 creates every pipe with
  non-inheritable handles and makes only the child's ends inheritable, which
  it closes once CreateProcess returns. }
function ProtectParentPipeEnds(const AProcess: TProcess;
  out AErrorCode: Integer): Boolean;
begin
  AErrorCode := 0;
  Result := True;
  {$IFDEF UNIX}
  if not (poUsePipes in AProcess.Options) then Exit;
  if Assigned(AProcess.Input) then
    Result := ProtectParentPipeEnd(AProcess.Input.Handle, AErrorCode);
  if Result and Assigned(AProcess.Output) then
    Result := ProtectParentPipeEnd(AProcess.Output.Handle, AErrorCode);
  if Result and Assigned(AProcess.Stderr) then
    Result := ProtectParentPipeEnd(AProcess.Stderr.Handle, AErrorCode);
  {$ENDIF}
end;

function DuplicateParentPipeHandle(const AHandle: THandle): THandle;
{$IFDEF UNIX}
var
  ErrorCode: Integer;
{$ENDIF}
{$IFDEF MSWINDOWS}
var
  Duplicated: THandle;
{$ENDIF}
begin
  {$IFDEF UNIX}
  { dup(2) clears close-on-exec, so the copy is made and marked under the
    guard every spawn holds: no fork can copy it in between. }
  BeginProcessHandleSetup;
  try
    Result := FpDup(AHandle);
    if Result < 0 then RaiseLastOSError;
    ErrorCode := 0;
    if not ProtectParentPipeEnd(Result, ErrorCode) then
    begin
      FpClose(Result);
      raise EOSError.CreateFmt(PipeProtectionFailure,
        [SysErrorMessage(ErrorCode)]);
    end;
  finally
    EndProcessHandleSetup;
  end;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Duplicated := 0;
  if not Windows.DuplicateHandle(Windows.GetCurrentProcess, AHandle,
    Windows.GetCurrentProcess, @Duplicated, 0, False,
    DUPLICATE_SAME_ACCESS) then
    RaiseLastOSError;
  Result := Duplicated;
  {$ENDIF}
end;

procedure ExecuteAndProtectParentPipes(const AProcess: TProcess);
var
  PipeErrorCode: Integer;
begin
  AProcess.Execute;
  if not ProtectParentPipeEnds(AProcess, PipeErrorCode) then
  begin
    AProcess.Terminate(ProcessTreeSetupExitCode);
    AProcess.WaitOnExit;
    raise EOSError.CreateFmt(PipeProtectionFailure,
      [SysErrorMessage(PipeErrorCode)]);
  end;
end;

{$IFDEF UNIX}
procedure PrepareUnixExecVectors(const AProcess: TProcess;
  const ASearchPath: Boolean; var AVectors: TLWPTUnixExecVectors);
var
  Count, Index: Integer;
  FoundPath: string;
begin
  AVectors.Empty := #0;
  AVectors.ExecPath := AProcess.Executable;
  if ASearchPath and not FileExists(AVectors.ExecPath) then
  begin
    FoundPath := ExeSearch(AVectors.ExecPath, GetEnvironmentVariable('PATH'));
    if FoundPath <> '' then AVectors.ExecPath := FoundPath;
  end;
  UniqueString(AVectors.ExecPath);
  if AVectors.ExecPath = '' then AVectors.ExecPathPtr := @AVectors.Empty
  else AVectors.ExecPathPtr := PChar(AVectors.ExecPath);

  Count := AProcess.Parameters.Count + 1;
  SetLength(AVectors.Storage, Count + AProcess.Environment.Count);
  SetLength(AVectors.Arguments, Count + 1);
  AVectors.Storage[0] := AProcess.Executable;
  if AVectors.Storage[0] = '' then AVectors.Arguments[0] := @AVectors.Empty
  else AVectors.Arguments[0] := PChar(AVectors.Storage[0]);
  for Index := 1 to Count - 1 do
  begin
    AVectors.Storage[Index] := AProcess.Parameters[Index - 1];
    if AVectors.Storage[Index] = '' then
      AVectors.Arguments[Index] := @AVectors.Empty
    else
      AVectors.Arguments[Index] := PChar(AVectors.Storage[Index]);
  end;
  AVectors.Arguments[Count] := nil;
  AVectors.Argv := @AVectors.Arguments[0];

  AVectors.HasVariables := AProcess.Environment.Count > 0;
  if AVectors.HasVariables then
  begin
    SetLength(AVectors.Variables, AProcess.Environment.Count + 1);
    for Index := 0 to AProcess.Environment.Count - 1 do
    begin
      AVectors.Storage[Count + Index] := AProcess.Environment[Index];
      if AVectors.Storage[Count + Index] = '' then
        AVectors.Variables[Index] := @AVectors.Empty
      else
        AVectors.Variables[Index] := PChar(AVectors.Storage[Count + Index]);
    end;
    AVectors.Variables[AProcess.Environment.Count] := nil;
    AVectors.Envp := @AVectors.Variables[0];
  end
  else
  begin
    SetLength(AVectors.Variables, 0);
    AVectors.Envp := nil;
  end;
end;

function UsesUnixExecGuard(const AProcess: TProcess): Boolean;
begin
  Result := not ((AProcess is TLWPTProcess)
                 and TLWPTProcess(AProcess).ManagesExecCompletion)
    and not (poRunSuspended in AProcess.Options);
end;

function TryAcquireSpawnExecOrEnqueue(out AWaiter: PSpawnExecWaiter): Boolean;
begin
  AWaiter := nil;
  EnterCriticalSection(SpawnExecStateCriticalSection);
  try
    if not SpawnExecActive then
    begin
      SpawnExecActive := True;
      Exit(True);
    end;
    {$IFDEF PROCESSTREE_TESTING}
    InterlockedExchange(SpawnExecGuardContended, 1);
    {$ENDIF}
    New(AWaiter);
    try
      AWaiter^.Wake := RTLEventCreate;
      AWaiter^.Next := nil;
    except
      Dispose(AWaiter);
      AWaiter := nil;
      raise;
    end;
    if SpawnExecWaitersTail <> nil then
      SpawnExecWaitersTail^.Next := AWaiter
    else
      SpawnExecWaitersHead := AWaiter;
    SpawnExecWaitersTail := AWaiter;
    Result := False;
  finally
    LeaveCriticalSection(SpawnExecStateCriticalSection);
  end;
end;

procedure WaitForSpawnExecTurn(var AWaiter: PSpawnExecWaiter);
begin
  try
    RTLEventWaitFor(AWaiter^.Wake);
  finally
    RTLEventDestroy(AWaiter^.Wake);
    Dispose(AWaiter);
    AWaiter := nil;
  end;
end;

procedure AcquireHandleSetupAndSpawnExec;
var
  Claimed: Boolean;
  Waiter: PSpawnExecWaiter;
begin
  repeat
    Claimed := False;
    Waiter := nil;
    BeginProcessHandleSetup;
    try
      Claimed := TryAcquireSpawnExecOrEnqueue(Waiter);
    except
      EndProcessHandleSetup;
      raise;
    end;
    if Claimed then Exit;
    EndProcessHandleSetup;
    WaitForSpawnExecTurn(Waiter);
  until False;
end;

procedure ReleaseSpawnExec;
var
  Current, NextWaiter: PSpawnExecWaiter;
begin
  EnterCriticalSection(SpawnExecStateCriticalSection);
  try
    SpawnExecActive := False;
    Current := SpawnExecWaitersHead;
    SpawnExecWaitersHead := nil;
    SpawnExecWaitersTail := nil;
  finally
    LeaveCriticalSection(SpawnExecStateCriticalSection);
  end;
  while Current <> nil do
  begin
    NextWaiter := Current^.Next;
    RTLEventSetEvent(Current^.Wake);
    Current := NextWaiter;
  end;
end;

{$IFDEF PROCESSTREE_TESTING}
procedure ResetSpawnExecGuardObservationForTesting;
begin
  ReadWriteBarrier;
  InterlockedExchange(SpawnExecGuardContended, 0);
  ReadWriteBarrier;
end;

function SpawnExecGuardContendedForTesting: Boolean;
begin
  ReadWriteBarrier;
  Result := InterlockedCompareExchange(SpawnExecGuardContended, 0, 0) <> 0;
  ReadWriteBarrier;
end;
{$ENDIF}

procedure CloseExecDescriptor(var ADescriptor: LongInt);
begin
  if ADescriptor < 0 then Exit;
  FpClose(ADescriptor);
  ADescriptor := -1;
end;

{ Moves a pipe descriptor above stdio (0..2) so TProcess.Execute's dup2 calls
  cannot overwrite it, and marks it close-on-exec while the spawn guard is
  still held. }
function PrepareExecPipeDescriptor(var ADescriptor: LongInt): Boolean;
var
  Moved: LongInt;
begin
  Result := False;
  if ADescriptor < 0 then Exit;
  if ADescriptor <= 2 then
  begin
    Moved := FpFcntl(ADescriptor, F_DUPFD, 3);
    if Moved < 0 then Exit;
    FpClose(ADescriptor);
    ADescriptor := Moved;
  end;
  Result := FpFcntl(ADescriptor, F_SetFD, FD_CLOEXEC) >= 0;
end;

procedure ReapFailedExecChild(const AProcess: TProcess);
begin
  if not AProcess.Running then Exit;
  if not AProcess.WaitOnExit(ExecFailureReapGraceMilliseconds) then
  begin
    if AProcess.ProcessID > 0 then FpKill(AProcess.ProcessID, SIGKILL);
    AProcess.WaitOnExit;
  end;
end;

type
  { Coordinates with the Unix spawn-exec gate so the caller releases
    BeginProcessHandleSetup right after fork while keeping the gate held until
    the child reaches exec, exits, or stops (#588). Runs BaseUnix.FpExecVE or
    BaseUnix.FpExecV directly in the child so an exec failure reports its real
    errno instead of exit 127. }
  TLWPTUnixExecGuard = class
  private
    FProcess: TProcess;
    FPreviousFork: TProcessForkEvent;
    FVectors: TLWPTUnixExecVectors;
    FExecPipe: TFilDes;
    FShouldExecInFork: Boolean;
    procedure HandleExecFork(ASender: TObject);
  public
    constructor Create(const AProcess: TProcess);
    destructor Destroy; override;
    procedure PrepareCommandAndEnvironment;
    procedure ForkWithExecPipe;
    procedure WaitUntilExec;
  end;

constructor TLWPTUnixExecGuard.Create(const AProcess: TProcess);
begin
  inherited Create;
  FProcess := AProcess;
  FExecPipe[0] := -1;
  FExecPipe[1] := -1;
  FVectors.Empty := #0;
  FVectors.ExecPathPtr := nil;
  FVectors.Argv := nil;
  FVectors.Envp := nil;
  FVectors.HasVariables := False;
end;

destructor TLWPTUnixExecGuard.Destroy;
begin
  CloseExecDescriptor(FExecPipe[1]);
  CloseExecDescriptor(FExecPipe[0]);
  inherited Destroy;
end;

procedure TLWPTUnixExecGuard.PrepareCommandAndEnvironment;
var
  HasCommandLine: Boolean;
begin
  {$PUSH}
  {$WARN SYMBOL_DEPRECATED OFF}
  HasCommandLine := (FProcess.CommandLine <> '')
    or (FProcess.ApplicationName <> '');
  {$POP}
  FShouldExecInFork := (FProcess.Executable <> '')
    and not (poRunSuspended in FProcess.Options)
    and not (poNewConsole in FProcess.Options)
    and not HasCommandLine;
  if not FShouldExecInFork then Exit;
  PrepareUnixExecVectors(FProcess, True, FVectors);
end;

{ Async-signal-safe calls only: runs in the forked child before exec. }
procedure TLWPTUnixExecGuard.HandleExecFork(ASender: TObject);
var
  ErrorCode, Written: LongInt;
  PreviousPipe: Pointer;
begin
  if FExecPipe[0] >= 0 then FpClose(FExecPipe[0]);
  if Assigned(FPreviousFork) then FPreviousFork(ASender);
  if not FShouldExecInFork then Exit;
  if FVectors.HasVariables then
    BaseUnix.FpExecVE(FVectors.ExecPathPtr, FVectors.Argv, FVectors.Envp)
  else
    BaseUnix.FpExecV(FVectors.ExecPathPtr, FVectors.Argv);
  ErrorCode := FpGetErrNo;
  PreviousPipe := CSignal(SIGPIPE, Pointer(1));
  repeat
    Written := FpWrite(FExecPipe[1], PChar(@ErrorCode), SizeOf(ErrorCode));
  until (Written >= 0) or (FpGetErrNo <> ESysEINTR);
  if PreviousPipe <> Pointer(-1) then CSignal(SIGPIPE, PreviousPipe);
  FpExit(ProcessTreeSetupExitCode);
end;

procedure TLWPTUnixExecGuard.ForkWithExecPipe;
begin
  if FpPipe(FExecPipe) = -1 then RaiseLastOSError;
  try
    if not PrepareExecPipeDescriptor(FExecPipe[0])
       or not PrepareExecPipeDescriptor(FExecPipe[1])
       or (FpFcntl(FExecPipe[0], F_SetFl, O_NONBLOCK) < 0) then
      RaiseLastOSError;
    FPreviousFork := FProcess.OnForkEvent;
    FProcess.OnForkEvent := HandleExecFork;
    try
      try
        ExecuteAndProtectParentPipes(FProcess);
      finally
        FProcess.OnForkEvent := FPreviousFork;
      end;
    finally
      CloseExecDescriptor(FExecPipe[1]);
    end;
  except
    CloseExecDescriptor(FExecPipe[1]);
    CloseExecDescriptor(FExecPipe[0]);
    raise;
  end;
end;

procedure TLWPTUnixExecGuard.WaitUntilExec;
var
  ExecErrorCode, PipeErrorCode: LongInt;
  WaitResult: TLWPTExecPipeWaitResult;
begin
  try
    if (FExecPipe[0] < 0) or (FProcess.ProcessID <= 0) then Exit;
    WaitResult := WaitForProcessExecPipe(FExecPipe[0], FProcess.ProcessID,
      ExecErrorCode, PipeErrorCode);
    case WaitResult of
      epwEOF, epwStopped:
        Exit;
      epwCode:
        begin
          ReapFailedExecChild(FProcess);
          raise ELWPTProcessStartError.Create(FProcess.Executable,
            ExecErrorCode);
        end;
      epwError:
        begin
          ReapFailedExecChild(FProcess);
          raise ELWPTProcessStartError.Create(FProcess.Executable,
            PipeErrorCode);
        end;
    end;
  finally
    CloseExecDescriptor(FExecPipe[1]);
    CloseExecDescriptor(FExecPipe[0]);
  end;
end;
{$ENDIF}

procedure ExecuteUnmanagedProcess(const AProcess: TProcess);
{$IFDEF UNIX}
var
  ExecGuard: TLWPTUnixExecGuard;
{$ENDIF}
begin
  if not Assigned(AProcess) then
    raise EArgumentNilException.Create('process');
  if AProcess is TLWPTProcess then
    TLWPTProcess(AProcess).PrepareBeforeSpawn;
  { Windows TProcess can only inherit all inheritable handles. Raw production
    spawns therefore share the managed-spawn window; on Unix, guarded spawns
    hold the spawn-exec gate until the child reaches exec while releasing the
    handle-setup lock right after fork so file opens in other workers proceed
    unblocked (#588). }
  {$IFDEF UNIX}
  ExecGuard := nil;
  try
    if UsesUnixExecGuard(AProcess) then
    begin
      ExecGuard := TLWPTUnixExecGuard.Create(AProcess);
      ExecGuard.PrepareCommandAndEnvironment;
    end;
    {$IFDEF OBJECTSTORE_TESTING}
    if Assigned(ProcessTreeBeforeUnmanagedSpawnLockTestHook) then
      ProcessTreeBeforeUnmanagedSpawnLockTestHook;
    {$ENDIF}
    AcquireHandleSetupAndSpawnExec;
    try
      try
        if Assigned(ExecGuard) then
          ExecGuard.ForkWithExecPipe
        else
          ExecuteAndProtectParentPipes(AProcess);
      finally
        EndProcessHandleSetup;
      end;
      if Assigned(ExecGuard) then ExecGuard.WaitUntilExec;
    finally
      ReleaseSpawnExec;
    end;
  finally
    ExecGuard.Free;
  end;
  {$ELSE}
  {$IFDEF OBJECTSTORE_TESTING}
  if Assigned(ProcessTreeBeforeUnmanagedSpawnLockTestHook) then
    ProcessTreeBeforeUnmanagedSpawnLockTestHook;
  {$ENDIF}
  BeginProcessHandleSetup;
  try
    ExecuteAndProtectParentPipes(AProcess);
  finally
    EndProcessHandleSetup;
  end;
  {$ENDIF}
end;

procedure TLWPTProcessTree.Execute;
var
  HoldingHandleSetup: Boolean;
{$IFDEF UNIX}
  ErrorCode: Integer;
  ExecGuard: TLWPTUnixExecGuard;
  HoldingSpawnExec: Boolean;
{$ENDIF}
{$IFDEF MSWINDOWS}
  ErrorCode: DWORD;
  ErrorSuffix: string;
{$ENDIF}
begin
  { Registration precedes the spawn. The termination lock then makes a signal
    arriving during Execute wait until the new group/job is fully addressable.
    On Unix, guarded spawns serialise through child exec under the spawn-exec
    gate while releasing ProcessHandleSetupCriticalSection right after fork and
    waiting for exec outside FTerminationCriticalSection so concurrent file
    opens and signal forwarding do not stall (#588). }
  if FProcess is TLWPTProcess then
    TLWPTProcess(FProcess).PrepareBeforeSpawn;
  {$IFDEF UNIX}
  ExecGuard := nil;
  HoldingSpawnExec := False;
  try
    if UsesUnixExecGuard(FProcess) then
      ExecGuard := TLWPTUnixExecGuard.Create(FProcess);
    HoldingHandleSetup := False;
    AcquireHandleSetupAndSpawnExec;
    HoldingHandleSetup := True;
    HoldingSpawnExec := True;
    try
  {$ELSE}
      HoldingHandleSetup := False;
      BeginProcessHandleSetup;
      HoldingHandleSetup := True;
  {$ENDIF}
      try
        CheckWatchCancellation;
        {$IFDEF UNIX}
        FReserveTerminal := Watching and not (poUsePipes in FProcess.Options)
          and (IsATTY(StdInputHandle) = 1);
        {$ENDIF}
        { Under the guard every spawn holds, so concurrent first trees install
          once and no fork copies the signal pipe before it is close-on-exec. }
        if SignalForwardingOnFirstTree and not SignalForwardingInstalled then
          InstallProcessTreeSignalForwarding;
        CreateAcknowledgementChannels;
        try
          MarkManagedChild;
          {$IFDEF UNIX}
          if Assigned(ExecGuard) then ExecGuard.PrepareCommandAndEnvironment;
          {$ENDIF}
          RegisterActive;
          try
            EnterCriticalSection(FTerminationCriticalSection);
            try
              {$IFDEF MSWINDOWS}
              { Keep assignment-before-resume an Execute-time invariant even when
                a caller configures additional TProcess options after construction. }
              FProcess.Options := FProcess.Options + [poRunSuspended];
              {$ENDIF}
              {$IFDEF UNIX}
              if Assigned(ExecGuard) then
                ExecGuard.ForkWithExecPipe
              else
                ExecuteAndProtectParentPipes(FProcess);
              CloseChildAcknowledgementHandles;
              if HoldingHandleSetup then
              begin
                HoldingHandleSetup := False;
                EndProcessHandleSetup;
              end;
              { Close the parent/child race: this call or the child's pre-exec
                fork handler creates the group before registration completes. }
              if not IsolateChildProcessGroup(FProcess.ProcessID, ErrorCode) then
              begin
                FProcess.Terminate(ProcessTreeSetupExitCode);
                FProcess.WaitOnExit;
                raise EOSError.CreateFmt('could not isolate process tree: %s',
                  [SysErrorMessage(ErrorCode)]);
              end;
              {$ELSE}
              ExecuteAndProtectParentPipes(FProcess);
              CloseChildAcknowledgementHandles;
              if not FWindowsState.TryAssignProcess(FProcess.ProcessHandle,
                ErrorCode) then
              begin
                TerminateCreatedProcess;
                ErrorSuffix := '';
                if ErrorCode = Windows.ERROR_ACCESS_DENIED then
                  ErrorSuffix := NestedJobRequirement;
                raise EOSError.CreateFmt(
                  'could not assign process to Job Object: %s%s',
                  [SysErrorMessage(ErrorCode), ErrorSuffix]);
              end;
              if Windows.ResumeThread(FProcess.ThreadHandle) = DWORD(-1) then
              begin
                ErrorCode := Windows.GetLastError;
                TerminateCreatedProcess;
                raise EOSError.CreateFmt('could not resume isolated process: %s',
                  [SysErrorMessage(ErrorCode)]);
              end;
              {$ENDIF}
            finally
              LeaveCriticalSection(FTerminationCriticalSection);
            end;
            {$IFDEF UNIX}
            if Assigned(ExecGuard) then ExecGuard.WaitUntilExec;
            if HoldingSpawnExec then
            begin
              HoldingSpawnExec := False;
              ReleaseSpawnExec;
            end;
            {$ENDIF}
          except
            CloseChildAcknowledgementHandles;
            UnregisterActive;
            raise;
          end;
        except
          if not FRegistered then
          begin
            CloseAcknowledgementChannels;
            raise;
          end;
          raise;
        end;
      finally
        if HoldingHandleSetup then EndProcessHandleSetup;
      end;
  {$IFDEF UNIX}
    finally
      if HoldingSpawnExec then ReleaseSpawnExec;
    end;
  finally
    ExecGuard.Free;
  end;
  {$ENDIF}
end;

procedure TLWPTProcessTree.DrainAcknowledgementFrames;
var
  Bytes, ExpectedPrefix, FrameKind, Line: string;
  NewlinePosition, ReadCount: Integer;
begin
  ReadCount := 0;
  while (ReadCount < 8)
    and TryReadProtocolBytes(FStatusReadHandle, Bytes) do
  begin
    FStatusBuffer := FStatusBuffer + Bytes;
    Inc(ReadCount);
  end;
  if Length(FStatusBuffer) > ProtocolBufferCapacity then
    Delete(FStatusBuffer, 1,
      Length(FStatusBuffer) - ProtocolBufferCapacity);
  ExpectedPrefix := AcknowledgementProtocol + ' ' + FChannelToken + ' ';
  NewlinePosition := Pos(#10, FStatusBuffer);
  while NewlinePosition > 0 do
  begin
    Line := Trim(Copy(FStatusBuffer, 1, NewlinePosition - 1));
    Delete(FStatusBuffer, 1, NewlinePosition);
    if Copy(Line, 1, Length(ExpectedPrefix)) = ExpectedPrefix then
    begin
      FrameKind := Copy(Line, Length(ExpectedPrefix) + 1, MaxInt);
      if FrameKind = AcknowledgementHello then
        FAcknowledgementRegistered := True
      else if FAcknowledgementRegistered
        and (FrameKind = AcknowledgementReaped) then
      begin
        FAcknowledgementFinished := True;
        FAcknowledgementSucceeded := True;
      end
      else if FAcknowledgementRegistered
        and (FrameKind = AcknowledgementFailed) then
      begin
        FAcknowledgementFinished := True;
        FAcknowledgementSucceeded := False;
      end;
    end;
    NewlinePosition := Pos(#10, FStatusBuffer);
  end;
end;

function TLWPTProcessTree.SendCancellationFrame(
  const ADescendantDeadline, AAcknowledgementDeadline: QWord): Boolean;
begin
  if FCancellationStarted then
  begin
    if (FCancellationAcknowledgementDeadline = 0)
       or (AAcknowledgementDeadline
         < FCancellationAcknowledgementDeadline) then
      FCancellationAcknowledgementDeadline := AAcknowledgementDeadline;
    Exit(False);
  end;
  FCancellationStarted := True;
  { Registration is a property of this cancellation transaction. A HELLO that
    races in after Begin must not turn an already hard-killed arbitrary child
    into an ACK-gated child that never received CANCEL. }
  FCancellationAcknowledgementRequired := FAcknowledgementRegistered;
  FCancellationAcknowledgementDeadline := AAcknowledgementDeadline;
  FAcknowledgementFinished := False;
  FAcknowledgementSucceeded := False;
  if FCancellationAcknowledgementRequired
     and not WriteProtocolFrame(FControlWriteHandle,
    CancellationFrame(FChannelToken, ADescendantDeadline,
      AAcknowledgementDeadline)) then
  begin
    FAcknowledgementFinished := True;
    FAcknowledgementSucceeded := False;
  end;
  Result := True;
end;

function TLWPTProcessTree.HasActiveOwnedProcesses: Boolean;
{$IFDEF UNIX}
var
  ErrorCode, ProcessGroupID: Integer;
{$ENDIF}
begin
  {$IFDEF UNIX}
  ProcessGroupID := FProcess.ProcessID;
  Result := (ProcessGroupID > 0)
    and ProcessGroupExists(ProcessGroupID, ErrorCode);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Result := Assigned(FWindowsState) and FWindowsState.HasActiveProcesses;
  {$ENDIF}
end;

function TLWPTProcessTree.HasCancellationTargetBefore(
  const ADeadline: QWord): Boolean;
begin
  Result := HasActiveOwnedProcesses;
  {$IFDEF MSWINDOWS}
  { A signalled process handle can briefly precede the Job Object's active
    process count reaching zero. Reconcile that accounting before committing
    to a cancellation transaction: an exited forwarding process cannot
    acknowledge CANCEL, while a genuinely surviving descendant remains a
    cancellation target after the bounded descendant window. }
  if Result and ProcessExitedBefore(FProcess.ProcessHandle,
    GetTickCount64) then
    Result := not FWindowsState.WaitUntilEmptyBefore(ADeadline);
  {$ENDIF}
end;

function ForwardedReapDeadline(const AAcknowledgementDeadline: QWord): QWord;
begin
  Result := AAcknowledgementDeadline + ProcessTreeReapTimeoutMilliseconds;
end;

{$IFDEF UNIX}
{ ADR-0071: Darwin can return EPERM between exit and reap. Continue to
  the bounded group check. Only ESRCH proves the group has disappeared. }
function SignalErrorAwaitsGroupCheck(const AErrorCode: Integer): Boolean;
begin
  {$IFDEF DARWIN}
  Result := AErrorCode = ESysEPERM;
  {$ELSE}
  Result := False;
  {$ENDIF}
end;
{$ENDIF}

procedure TLWPTProcessTree.BeginForwardedTermination(
  const ADescendantDeadline, AAcknowledgementDeadline: QWord);
{$IFDEF UNIX}
var
  ErrorCode, ProcessGroupID: Integer;
{$ENDIF}
{$IFDEF MSWINDOWS}
var
  ErrorCode: DWORD;
{$ENDIF}
begin
  InterlockedExchange(FImmediateTerminationRequested, 1);
  EnterCriticalSection(FTerminationCriticalSection);
  try
    if not FCancellationStarted
       and not HasCancellationTargetBefore(ADescendantDeadline) then Exit;
    DrainAcknowledgementFrames;
    if not SendCancellationFrame(ADescendantDeadline,
      AAcknowledgementDeadline) then Exit;
    {$IFDEF UNIX}
    ProcessGroupID := FProcess.ProcessID;
    if ProcessGroupID <= 0 then Exit;
    if FCancellationAcknowledgementRequired then
    begin
      if FpKill(-ProcessGroupID, SIGTERM) = 0 then Exit;
    end
    else if FGroupKillSent or (FpKill(-ProcessGroupID, SIGKILL) = 0) then
    begin
      FGroupKillSent := True;
      Exit;
    end;
    ErrorCode := FpGetErrNo;
    if ErrorCode = ESysESRCH then Exit;
    if SignalErrorAwaitsGroupCheck(ErrorCode) then Exit;
    TryTerminateDirectChild;
    raise EOSError.CreateFmt('could not signal process tree: %s',
      [SysErrorMessage(ErrorCode)]);
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    if not Assigned(FWindowsState) then Exit;
    if not FWindowsState.HasActiveProcesses then Exit;
    if FCancellationAcknowledgementRequired then Exit;
    if not FWindowsState.TryTerminate(ProcessTreeCancellationExitCode,
      ErrorCode) then
    begin
      if not FWindowsState.HasActiveProcesses then Exit;
      TryTerminateDirectChild;
      raise EOSError.CreateFmt('could not terminate process Job Object: %s',
        [SysErrorMessage(ErrorCode)]);
    end;
    {$ENDIF}
  finally
    LeaveCriticalSection(FTerminationCriticalSection);
  end;
end;

{$IFDEF UNIX}
function GroupProbeDetail(const AErrorCode: Integer): string;
begin
  Result := '';
  {$IFDEF DARWIN}
  if AErrorCode = ESysEPERM then
    Result := ' (EPERM: ' + SysErrorMessage(AErrorCode) + ')';
  {$ENDIF}
end;
{$ENDIF}

procedure TLWPTProcessTree.WaitForForwardedTermination(
  const ADeadline, AFinalReapDeadline: QWord);
var
  AcknowledgementDeadline: QWord;
  AcknowledgementFailure: string;
  AcknowledgementFinished, AcknowledgementRegistered,
    AcknowledgementSucceeded: Boolean;
  EffectiveDeadline: QWord;
{$IFDEF UNIX}
  ErrorCode, ProcessGroupID: Integer;
{$ENDIF}
{$IFDEF MSWINDOWS}
  ErrorCode: DWORD;
  State: TWindowsState;
{$ENDIF}
begin
  AcknowledgementFailure := '';
  EffectiveDeadline := ADeadline;
  EnterCriticalSection(FTerminationCriticalSection);
  try
    DrainAcknowledgementFrames;
    AcknowledgementRegistered := FCancellationAcknowledgementRequired;
    AcknowledgementFinished := FAcknowledgementFinished;
    AcknowledgementSucceeded := FAcknowledgementSucceeded;
    AcknowledgementDeadline := FCancellationAcknowledgementDeadline;
  finally
    LeaveCriticalSection(FTerminationCriticalSection);
  end;
  if AcknowledgementRegistered then
  begin
    {$IFDEF PROCESSTREE_TESTING}
    if Assigned(ProcessTreeBeforeAcknowledgementWaitForTesting) then
      ProcessTreeBeforeAcknowledgementWaitForTesting;
    {$ENDIF}
    while (not AcknowledgementFinished)
      and (GetTickCount64 < AcknowledgementDeadline) do
    begin
      Sleep(ProcessTreeTerminatePollMilliseconds);
      EnterCriticalSection(FTerminationCriticalSection);
      try
        DrainAcknowledgementFrames;
        AcknowledgementFinished := FAcknowledgementFinished;
        AcknowledgementSucceeded := FAcknowledgementSucceeded;
        AcknowledgementDeadline := FCancellationAcknowledgementDeadline;
      finally
        LeaveCriticalSection(FTerminationCriticalSection);
      end;
    end;
    if not AcknowledgementFinished then
    begin
      { The deadline bounds waiting, not the age of our last snapshot. The
        child can publish its terminal frame while this thread is descheduled
        between a read and the deadline check. Consume already-buffered status
        before classifying a timeout or killing the child; this never waits
        for more bytes and never extends the acknowledgement deadline. }
      EnterCriticalSection(FTerminationCriticalSection);
      try
        DrainAcknowledgementFrames;
        AcknowledgementFinished := FAcknowledgementFinished;
        AcknowledgementSucceeded := FAcknowledgementSucceeded;
      finally
        LeaveCriticalSection(FTerminationCriticalSection);
      end;
    end;
    if not AcknowledgementFinished then
      AcknowledgementFailure :=
        'nested process termination acknowledgement was not received'
    else if not AcknowledgementSucceeded then
      AcknowledgementFailure :=
        'nested process reported failed process-tree termination';
    EffectiveDeadline := AFinalReapDeadline;
    if AcknowledgementFailure <> '' then
    begin
      EnterCriticalSection(FTerminationCriticalSection);
      try
        {$IFDEF UNIX}
        ProcessGroupID := FProcess.ProcessID;
        if (ProcessGroupID > 0) and (FpKill(-ProcessGroupID, SIGKILL) <> 0)
           and (FpGetErrNo <> ESysESRCH) then
          TryTerminateDirectChild;
        {$ENDIF}
        {$IFDEF MSWINDOWS}
        State := FWindowsState;
        if Assigned(State) and State.HasActiveProcesses
           and not State.TryTerminate(ProcessTreeCancellationExitCode,
             ErrorCode) then
          TryTerminateDirectChild;
        {$ENDIF}
      finally
        LeaveCriticalSection(FTerminationCriticalSection);
      end;
    end;
  end;
  EnterCriticalSection(FTerminationCriticalSection);
  try
    {$IFDEF UNIX}
    ProcessGroupID := FProcess.ProcessID;
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    State := FWindowsState;
    {$ENDIF}
  finally
    LeaveCriticalSection(FTerminationCriticalSection);
  end;
  {$IFDEF UNIX}
  if ProcessGroupID <= 0 then Exit;
  while ProcessGroupExists(ProcessGroupID, ErrorCode)
    and (GetTickCount64 < EffectiveDeadline) do
    Sleep(ProcessTreeTerminatePollMilliseconds);
  if ProcessGroupExists(ProcessGroupID, ErrorCode) then
  begin
    TryTerminateDirectChild;
    raise EOSError.CreateFmt(
      'process group %d still had members after forwarded termination%s',
      [ProcessGroupID, GroupProbeDetail(ErrorCode)]);
  end;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  if not Assigned(State) then Exit;
  if not State.WaitUntilEmptyBefore(EffectiveDeadline) then
  begin
    TryTerminateDirectChild;
    raise EOSError.Create(
      'process Job Object still had active processes after forwarded termination');
  end;
  { ActiveProcesses reaching zero is membership evidence, not a completion
    barrier for the direct child's process object. Wait for the process handle
    too, so callers cannot observe STILL_ACTIVE or retained file handles after
    the forwarding process exits. }
  if not ProcessExitedBefore(FProcess.ProcessHandle, EffectiveDeadline) then
  begin
    TryTerminateDirectChild;
    raise EOSError.Create(
      'direct child was still active after forwarded Job Object termination');
  end;
  {$ENDIF}
  if AcknowledgementFailure <> '' then
    raise EOSError.Create(AcknowledgementFailure);
end;

procedure TLWPTProcessTree.TryTerminateDirectChild;
begin
  if (not Assigned(FProcess)) or (FProcess.ProcessID <= 0) then Exit;
  {$IFDEF UNIX}
  FpKill(FProcess.ProcessID, SIGKILL);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Windows.TerminateProcess(FProcess.ProcessHandle,
    ProcessTreeCancellationExitCode);
  {$ENDIF}
end;

{$IFDEF UNIX}
function ProcessGroupExists(const AProcessGroupID: LongInt;
  out AErrorCode: Integer): Boolean;
begin
  AErrorCode := 0;
  if FpKill(-AProcessGroupID, 0) = 0 then Exit(True);
  AErrorCode := FpGetErrNo;
  if AErrorCode = ESysEPERM then Exit(True);
  if AErrorCode = ESysESRCH then Exit(False);
  raise EOSError.CreateFmt('could not inspect process tree: %s',
    [SysErrorMessage(AErrorCode)]);
end;

procedure WaitForProcessGroupEmpty(const AProcessGroupID: LongInt;
  const ATimeoutMilliseconds: Integer);
var
  ErrorCode, WaitedMilliseconds: Integer;
begin
  WaitedMilliseconds := 0;
  while ProcessGroupExists(AProcessGroupID, ErrorCode)
    and (WaitedMilliseconds < ATimeoutMilliseconds) do
  begin
    Sleep(ProcessTreeTerminatePollMilliseconds);
    Inc(WaitedMilliseconds, ProcessTreeTerminatePollMilliseconds);
  end;
  if ProcessGroupExists(AProcessGroupID, ErrorCode) then
    raise EOSError.CreateFmt(
      'process group %d still had members after termination%s',
      [AProcessGroupID, GroupProbeDetail(ErrorCode)]);
end;
{$ENDIF}

class procedure TLWPTProcessTree.NewTerminationDeadlines(
  out ADescendantDeadline, AAcknowledgementDeadline: QWord);
var
  StartedAt: QWord;
begin
  StartedAt := GetTickCount64;
  ADescendantDeadline := StartedAt + ForwardedReapTimeoutMilliseconds;
  AAcknowledgementDeadline := StartedAt
    + ProcessTreeTerminateGraceMilliseconds;
end;

procedure TLWPTProcessTree.BeginTermination(const ADescendantDeadline,
  AAcknowledgementDeadline: QWord);
{$IFDEF UNIX}
var
  ErrorCode, ProcessGroupID: Integer;
  ImmediateTermination: Boolean;
{$ENDIF}
{$IFDEF MSWINDOWS}
var
  ErrorCode: DWORD;
{$ENDIF}
begin
  EnterCriticalSection(FTerminationCriticalSection);
  try
    if not FCancellationStarted
       and not HasCancellationTargetBefore(ADescendantDeadline) then Exit;
    DrainAcknowledgementFrames;
    if not SendCancellationFrame(ADescendantDeadline,
      AAcknowledgementDeadline) then Exit;
    {$IFDEF UNIX}
    ProcessGroupID := FProcess.ProcessID;
    if ProcessGroupID <= 0 then Exit;
    ImmediateTermination := FImmediateTerminationRequested <> 0;
    if (not ImmediateTermination)
       and (FpKill(-ProcessGroupID, SIGTERM) <> 0) then
    begin
      ErrorCode := FpGetErrNo;
      if ErrorCode = ESysESRCH then Exit;
      if SignalErrorAwaitsGroupCheck(ErrorCode) then Exit;
      TryTerminateDirectChild;
      raise EOSError.CreateFmt('could not terminate process tree: %s',
        [SysErrorMessage(ErrorCode)]);
    end;
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    if not Assigned(FWindowsState) then Exit;
    if not FWindowsState.HasActiveProcesses then Exit;
    if (not FCancellationAcknowledgementRequired)
       and not FWindowsState.TryTerminate(ProcessTreeCancellationExitCode,
         ErrorCode) then
    begin
      if not FWindowsState.HasActiveProcesses then Exit;
      TryTerminateDirectChild;
      raise EOSError.CreateFmt('could not terminate process Job Object: %s',
        [SysErrorMessage(ErrorCode)]);
    end;
    {$ENDIF}
  finally
    LeaveCriticalSection(FTerminationCriticalSection);
  end;
end;

procedure TLWPTProcessTree.CompleteTermination;
var
  AcknowledgementDeadline, FinalReapDeadline: QWord;
  AcknowledgementRegistered: Boolean;
{$IFDEF UNIX}
  ErrorCode, ProcessGroupID, ReapTimeoutMilliseconds,
    WaitedMilliseconds: Integer;
{$ENDIF}
{$IFDEF MSWINDOWS}
  ReapDeadline: QWord;
{$ENDIF}
begin
  EnterCriticalSection(FTerminationCriticalSection);
  try
    AcknowledgementRegistered := FCancellationAcknowledgementRequired;
    AcknowledgementDeadline := FCancellationAcknowledgementDeadline;
  finally
    LeaveCriticalSection(FTerminationCriticalSection);
  end;
  if AcknowledgementRegistered then
  begin
    FinalReapDeadline := ForwardedReapDeadline(AcknowledgementDeadline);
    WaitForForwardedTermination(AcknowledgementDeadline,
      FinalReapDeadline);
    Exit;
  end;
  {$IFDEF UNIX}
  ProcessGroupID := FProcess.ProcessID;
  if ProcessGroupID <= 0 then Exit;
  WaitedMilliseconds := 0;
  while (FImmediateTerminationRequested = 0)
    and ProcessGroupExists(ProcessGroupID, ErrorCode)
    and (WaitedMilliseconds < ProcessTreeTerminateGraceMilliseconds) do
  begin
    Sleep(ProcessTreeTerminatePollMilliseconds);
    Inc(WaitedMilliseconds, ProcessTreeTerminatePollMilliseconds);
  end;
  if not ProcessGroupExists(ProcessGroupID, ErrorCode) then Exit;

  EnterCriticalSection(FTerminationCriticalSection);
  try
    { A watch save can reach both the registry and a scheduler. The
      second caller still waits for the group, but must not signal a
      dying group again. On Darwin this can fail with EPERM. }
    if not FGroupKillSent then
    begin
      FGroupKillSent := FpKill(-ProcessGroupID, SIGKILL) = 0;
      if not FGroupKillSent then
      begin
        ErrorCode := FpGetErrNo;
        if ErrorCode = ESysESRCH then Exit;
        if not SignalErrorAwaitsGroupCheck(ErrorCode) then
        begin
          TryTerminateDirectChild;
          raise EOSError.CreateFmt('could not kill process tree: %s',
            [SysErrorMessage(ErrorCode)]);
        end;
      end;
    end;
  finally
    LeaveCriticalSection(FTerminationCriticalSection);
  end;
  ReapTimeoutMilliseconds := ProcessTreeReapTimeoutMilliseconds;
  if FImmediateTerminationRequested <> 0 then
    ReapTimeoutMilliseconds := ForwardedReapTimeoutMilliseconds;
  try
    WaitForProcessGroupEmpty(ProcessGroupID, ReapTimeoutMilliseconds);
  except
    TryTerminateDirectChild;
    raise;
  end;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  ReapDeadline := GetTickCount64 + ProcessTreeReapTimeoutMilliseconds;
  if not FWindowsState.WaitUntilEmptyBefore(ReapDeadline) then
  begin
    TryTerminateDirectChild;
    raise EOSError.Create(
      'process Job Object still had active processes after termination');
  end;
  if not ProcessExitedBefore(FProcess.ProcessHandle, ReapDeadline) then
  begin
    TryTerminateDirectChild;
    raise EOSError.Create(
      'direct child was still active after Job Object termination');
  end;
  {$ENDIF}
end;

procedure TLWPTProcessTree.Terminate;
var
  AcknowledgementDeadline, DescendantDeadline: QWord;
begin
  NewTerminationDeadlines(DescendantDeadline, AcknowledgementDeadline);
  BeginTermination(DescendantDeadline, AcknowledgementDeadline);
  CompleteTermination;
end;

procedure TerminateRegisteredProcessTrees(const AImmediate: Boolean;
  const AInheritedDescendantDeadline: QWord = 0;
  const AInheritedAcknowledgementDeadline: QWord = 0);
var
  AcknowledgementDeadline, DescendantDeadline, FinalReapDeadline: QWord;
  FirstFailure: string;
  Index: Integer;

  procedure RecordFailure(const AMessage: string);
  begin
    if FirstFailure = '' then FirstFailure := AMessage;
  end;
begin
  FirstFailure := '';
  { This runs on a dedicated forwarding thread, not in an async Unix handler.
    Holding the registry lock pins each object until bounded termination ends.
    Forwarded teardown kills every tree before polling any one of them, and all
    polls share one deadline shorter than the ancestor's graceful window. }
  EnterCriticalSection(ActiveProcessTreesCriticalSection);
  try
    if AImmediate then
    begin
      DescendantDeadline := AInheritedDescendantDeadline;
      if DescendantDeadline = 0 then
        DescendantDeadline := GetTickCount64
          + ForwardedReapTimeoutMilliseconds;
      AcknowledgementDeadline := AInheritedAcknowledgementDeadline;
      if AcknowledgementDeadline = 0 then
        AcknowledgementDeadline := GetTickCount64
          + ProcessTreeTerminateGraceMilliseconds;
      for Index := 0 to ActiveProcessTrees.Count - 1 do
        try
          TLWPTProcessTree(ActiveProcessTrees[Index])
            .BeginForwardedTermination(DescendantDeadline,
              AcknowledgementDeadline);
        except
          on E: Exception do RecordFailure(E.Message);
        end;
      FinalReapDeadline := ForwardedReapDeadline(AcknowledgementDeadline);
      for Index := 0 to ActiveProcessTrees.Count - 1 do
        try
          TLWPTProcessTree(ActiveProcessTrees[Index])
            .WaitForForwardedTermination(DescendantDeadline,
              FinalReapDeadline);
        except
          on E: Exception do RecordFailure(E.Message);
        end;
    end
    else
      for Index := 0 to ActiveProcessTrees.Count - 1 do
        try
          TLWPTProcessTree(ActiveProcessTrees[Index]).Terminate;
        except
          on E: Exception do RecordFailure(E.Message);
        end;
  finally
    LeaveCriticalSection(ActiveProcessTreesCriticalSection);
  end;
  if FirstFailure <> '' then
    raise EOSError.Create(FirstFailure);
end;

{$IF DEFINED(DARWIN) AND DEFINED(PROCESSTREE_TESTING)}
procedure ForwardProcessTreeForTesting(ATree: TLWPTProcessTree;
  AAfterSignal: TAfterForwardSignal);
var
  DescendantDeadline, AcknowledgementDeadline: QWord;
begin
  TLWPTProcessTree.NewTerminationDeadlines(DescendantDeadline,
    AcknowledgementDeadline);
  ATree.BeginForwardedTermination(DescendantDeadline, AcknowledgementDeadline);
  if Assigned(AAfterSignal) then AAfterSignal(ATree.FProcess);
  ATree.WaitForForwardedTermination(DescendantDeadline,
    ForwardedReapDeadline(AcknowledgementDeadline));
end;
{$ENDIF}

procedure CancelWatchedProcesses;
begin
  if not Watching then Exit;
  { An in-flight spawn finishes registering before the sweep. A later
    spawn observes cancellation while still holding the same guard. }
  InvalidateWatchCycle;
  TerminateRegisteredProcessTrees(True);
end;

procedure ReportForwardingFailure(const AMessage: string);
var
  OutputLine: string;
{$IFDEF MSWINDOWS}
  BytesWritten: DWORD;
  StandardError: THandle;
{$ENDIF}
begin
  {$IFDEF UNIX}
  OutputLine := 'process-tree signal forwarding failed: ' + AMessage
    + LineEnding;
  FpWrite(StdErrorHandle, OutputLine[1], Length(OutputLine));
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  OutputLine := 'process-tree console-control forwarding failed: '
    + AMessage + LineEnding;
  StandardError := Windows.GetStdHandle(Windows.STD_ERROR_HANDLE);
  if (StandardError <> 0)
     and (StandardError <> Windows.INVALID_HANDLE_VALUE) then
  begin
    BytesWritten := 0;
    Windows.WriteFile(StandardError, OutputLine[1], Length(OutputLine),
      BytesWritten, nil);
  end;
  {$ENDIF}
end;

function ValidChannelToken(const AToken: string): Boolean;
var
  CharacterIndex: Integer;
begin
  Result := Length(AToken) = 32;
  if not Result then Exit;
  for CharacterIndex := 1 to Length(AToken) do
    if not (AToken[CharacterIndex] in ['0'..'9', 'A'..'F', 'a'..'f']) then
      Exit(False);
end;

procedure ClearInheritedAcknowledgementChannel;
begin
  InheritedStatusWriteHandle := -1;
  InheritedControlReadHandle := -1;
  InheritedChannelToken := '';
  InheritedControlBuffer := '';
  InheritedManagedProcessTree := False;
end;

function CurrentParentProcessID: QWord;
{$IFDEF MSWINDOWS}
var
  Attempt: Integer;
  Entry: TLWPTProcessEntry32W;
  Snapshot: THandle;
{$ENDIF}
begin
  {$IFDEF UNIX}
  Result := QWord(FpGetppid);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Result := 0;
  Snapshot := Windows.INVALID_HANDLE_VALUE;
  for Attempt := 1 to ToolhelpSnapshotAttempts do
  begin
    Snapshot := LWPTCreateToolhelp32Snapshot(ToolhelpSnapshotProcesses, 0);
    if Snapshot <> Windows.INVALID_HANDLE_VALUE then Break;
    if Windows.GetLastError <> Windows.ERROR_BAD_LENGTH then Exit;
    Sleep(ProcessTreeTerminatePollMilliseconds);
  end;
  if Snapshot = Windows.INVALID_HANDLE_VALUE then Exit;
  try
    FillChar(Entry, SizeOf(Entry), 0);
    Entry.Size := SizeOf(Entry);
    if not LWPTProcess32FirstW(Snapshot, Entry) then Exit;
    repeat
      if Entry.ProcessID = Windows.GetCurrentProcessId then
        Exit(Entry.ParentProcessID);
    until not LWPTProcess32NextW(Snapshot, Entry);
  finally
    Windows.CloseHandle(Snapshot);
  end;
  {$ENDIF}
end;

{$IFDEF MSWINDOWS}
function ValidInheritedPipeHandle(const AHandle: PtrInt;
  const ARequiredAccess: LongWord): Boolean;
var
  BytesAvailable, BytesTransferred: DWORD;
  HandleFlags: DWORD;
  PipeFlags: DWORD;
  ProbeByte: Byte;
begin
  if not Windows.GetHandleInformation(THandle(AHandle), @HandleFlags) then
    Exit(False);
  if (HandleFlags and Windows.HANDLE_FLAG_INHERIT) = 0 then Exit(False);
  if not Windows.GetNamedPipeInfo(THandle(AHandle), @PipeFlags, nil, nil,
    nil) then
    Exit(False);
  if (PipeFlags and Windows.PIPE_TYPE_MESSAGE) <> 0 then Exit(False);
  { Probe the capability itself without consuming or producing bytes.
    DuplicateHandle is not a reliable access-direction query for anonymous
    pipes: compatibility layers can duplicate both ends for either narrow
    access mask while retaining the original end's actual capability. }
  BytesAvailable := 0;
  BytesTransferred := 0;
  ProbeByte := 0;
  if ARequiredAccess = Windows.FILE_READ_DATA then
    Result := Windows.PeekNamedPipe(THandle(AHandle), @ProbeByte, 0,
      @BytesTransferred, @BytesAvailable, nil)
  else if ARequiredAccess = Windows.FILE_WRITE_DATA then
    Result := Windows.WriteFile(THandle(AHandle), ProbeByte, 0,
      BytesTransferred, nil)
  else
    Result := False;
end;
{$ENDIF}

{$IFDEF UNIX}
function ValidInheritedPipeHandle(const AHandle: PtrInt;
  const ARequiredAccess: LongInt; out AOpenFlags: LongInt): Boolean;
const
  OpenAccessModeMask = O_WrOnly or O_RdWr;
var
  AccessMode: LongInt;
  FileStatus: Stat;
begin
  AOpenFlags := FpFcntl(AHandle, F_GetFl);
  if AOpenFlags < 0 then
    Exit(False);
  AccessMode := AOpenFlags and OpenAccessModeMask;
  if (AccessMode <> ARequiredAccess) and (AccessMode <> O_RdWr) then
    Exit(False);
  Result := (FpFStat(AHandle, FileStatus) = 0)
    and FpS_ISFIFO(FileStatus.st_mode);
end;
{$ENDIF}

procedure LoadInheritedAcknowledgementChannel;
var
  ManagedParentProcessID: QWord;
  ParsedHandle: Int64;
  {$IFDEF UNIX}
  ControlOpenFlags, StatusOpenFlags: LongInt;
  {$ENDIF}
begin
  ClearInheritedAcknowledgementChannel;
  if not TryStrToQWord(SysUtils.GetEnvironmentVariable(
    ManagedProcessTreeEnvironment), ManagedParentProcessID)
     or (ManagedParentProcessID = 0)
     or (ManagedParentProcessID <> CurrentParentProcessID) then Exit;
  InheritedChannelToken := SysUtils.GetEnvironmentVariable(
    ChannelTokenEnvironment);
  if not ValidChannelToken(InheritedChannelToken) then
  begin
    ClearInheritedAcknowledgementChannel;
    Exit;
  end;
  if not TryStrToInt64(SysUtils.GetEnvironmentVariable(
    StatusHandleEnvironment), ParsedHandle) or (ParsedHandle < 0) then
  begin
    ClearInheritedAcknowledgementChannel;
    Exit;
  end;
  InheritedStatusWriteHandle := PtrInt(ParsedHandle);
  if not TryStrToInt64(SysUtils.GetEnvironmentVariable(
    ControlHandleEnvironment), ParsedHandle) or (ParsedHandle < 0) then
  begin
    ClearInheritedAcknowledgementChannel;
    Exit;
  end;
  InheritedControlReadHandle := PtrInt(ParsedHandle);
  {$IFDEF MSWINDOWS}
  { Environment strings outlive inherited handles when an intermediate
    process forwards its environment without the matching channel. Require
    inheritable pipe handles with the exact access direction before suppressing
    this process's own console handler. }
  if not ValidInheritedPipeHandle(InheritedStatusWriteHandle,
       Windows.FILE_WRITE_DATA)
     or not ValidInheritedPipeHandle(InheritedControlReadHandle,
       Windows.FILE_READ_DATA) then
    ClearInheritedAcknowledgementChannel;
  {$ENDIF}
  {$IFDEF UNIX}
  if not ValidInheritedPipeHandle(InheritedStatusWriteHandle, O_WrOnly,
       StatusOpenFlags)
     or not ValidInheritedPipeHandle(InheritedControlReadHandle, O_RdOnly,
       ControlOpenFlags)
     or (FpFcntl(InheritedControlReadHandle, F_SetFl,
       ControlOpenFlags or O_NONBLOCK) < 0) then
    ClearInheritedAcknowledgementChannel;
  {$ENDIF}
  InheritedManagedProcessTree := InheritedControlReadHandle >= 0;
end;

function SendInheritedAcknowledgement(const AKind: string): Boolean;
begin
  Result := (InheritedStatusWriteHandle >= 0)
    and WriteProtocolFrame(InheritedStatusWriteHandle,
      ProtocolFrame(InheritedChannelToken, AKind));
end;

{$IFDEF MSWINDOWS}
function SendInheritedAcknowledgementWithFailure(const AKind: string;
  out AFailure: string): Boolean;
var
  BytesWritten, ErrorCode: DWORD;
  Frame: string;
begin
  AFailure := '';
  Frame := ProtocolFrame(InheritedChannelToken, AKind);
  Result := (InheritedStatusWriteHandle >= 0)
    and WriteProtocolFrameWithFailure(InheritedStatusWriteHandle, Frame,
      ErrorCode, BytesWritten);
  if Result then Exit;
  AFailure := 'could not send process-tree termination acknowledgement '
    + '(emitter pid ' + UIntToStr(QWord(Windows.GetCurrentProcessId))
    + ', wrote ' + UIntToStr(QWord(BytesWritten)) + '/'
    + UIntToStr(QWord(Length(Frame)))
    + ' bytes, Win32 error ' + UIntToStr(QWord(ErrorCode)) + ': '
    + SysErrorMessage(ErrorCode) + ')';
end;
{$ENDIF}

procedure IncomingCancellationDeadlines(out ADescendantDeadline,
  AAcknowledgementDeadline: QWord);
var
  CancellationLine: string;
  ParsedAcknowledgementDeadline, ParsedDescendantDeadline: QWord;
begin
  ADescendantDeadline := GetTickCount64
    + ForwardedReapTimeoutMilliseconds;
  AAcknowledgementDeadline := GetTickCount64
    + ProcessTreeTerminateGraceMilliseconds;
  if (InheritedControlReadHandle >= 0)
     and ReadProtocolLineBefore(InheritedControlReadHandle,
       GetTickCount64 + ProcessTreeTerminatePollMilliseconds,
       InheritedControlBuffer, CancellationLine) then
    if ParseCancellationFrame(CancellationLine, InheritedChannelToken,
      ParsedDescendantDeadline, ParsedAcknowledgementDeadline) then
    begin
      ADescendantDeadline := ParsedDescendantDeadline;
      AAcknowledgementDeadline := ParsedAcknowledgementDeadline;
    end;
end;

{$IFDEF UNIX}
procedure TLWPTSignalForwarder.Execute;
var
  BytesRead, ReceivedSignal: LongInt;
  AcknowledgementDeadline, DescendantDeadline: QWord;
  SignalSet: sigset_t;
begin
  repeat
    BytesRead := FpRead(SignalPipe[SignalPipeReadEnd], ReceivedSignal,
      SizeOf(ReceivedSignal));
  until BytesRead = SizeOf(ReceivedSignal);
  { Shutdown queues the sentinel only after every admitted handler has
    written, so a signal received before shutdown is still read, and
    forwarded, first. Shutdown never calls Terminate, which would make a
    forwarder that has not started yet skip Execute and its queued signal. }
  if ReceivedSignal = ForwarderStopSentinel then Exit;
  if Watching and not InheritedManagedProcessTree then
  begin
    RequestWatchStop;
    Exit;
  end;
  CommitToForwarding;
  IncomingCancellationDeadlines(DescendantDeadline,
    AcknowledgementDeadline);
  try
    TerminateRegisteredProcessTrees(
      InheritedManagedProcessTree,
      DescendantDeadline, AcknowledgementDeadline);
  except
    on E: Exception do
    begin
      SendInheritedAcknowledgement(AcknowledgementFailed);
      ReportForwardingFailure(E.Message);
      FpExit(ProcessTreeCancellationExitCode);
    end;
  end;
  if (InheritedStatusWriteHandle >= 0)
     and not SendInheritedAcknowledgement(AcknowledgementReaped) then
  begin
    ReportForwardingFailure(
      'could not send process-tree termination acknowledgement');
    FpExit(ProcessTreeCancellationExitCode);
  end;
  { Restore the default disposition before re-sending the original signal so
    shells and ancestor schedulers observe the original form of death. }
  FpSigEmptySet(SignalSet);
  FpSigAddSet(SignalSet, ReceivedSignal);
  FpSigProcMask(SIG_UNBLOCK, @SignalSet, nil);
  CSignal(ReceivedSignal, nil);
  CRaise(ReceivedSignal);
  FpExit(SignalExitCodeBase + ReceivedSignal);
end;

procedure ProcessTreeSignalHandler(ASignal: LongInt); cdecl;
begin
  { A fork copies the dispositions and the pipe. The parent can address
    the new group even before the child's fork callback runs. A signal
    to that child belongs to it alone. Use only async-signal-safe calls
    and leave its parent's forwarding queue untouched. }
  if FpGetPid <> SignalPipeOwner then
  begin
    if SignalHandlerFailed(CSignal(ASignal, nil)) or (CRaise(ASignal) <> 0) then
      FpExit(SignalExitCodeBase + ASignal);
    Exit;
  end;
  { write(2), signal(2), raise(3), and the lock-free interlocked operations
    are async-signal-safe. The pipe is nonblocking, and one complete LongInt
    write is below PIPE_BUF; if repeated signals fill it, an earlier queued
    signal already guarantees that forwarding will run. }
  if AdmitForwardingHandler then
    FpWrite(SignalPipe[SignalPipeWriteEnd], ASignal, SizeOf(ASignal))
  else
  begin
    { Shutdown has stopped the forwarder, which would have forwarded this
      signal and then re-raised it with the default disposition. Owned trees
      are gone by now, so do the same here; the signal stays blocked until
      this handler returns. }
    CSignal(ASignal, nil);
    CRaise(ASignal);
  end;
  ReleaseForwardingHandler;
end;
{$ENDIF}

{$IFDEF MSWINDOWS}
{$IFDEF PROCESSTREE_TESTING}
{ Keeps a synchronisation handle to a forwarder thread so a test can ask the
  operating system, after this unit finalizes, whether the thread ended. }
procedure RetainForwarderForTesting(const AForwarder: TThread);
var
  Duplicate: THandle;
begin
  if ForwarderThreadHandleCount > High(ForwarderThreadHandles) then Exit;
  if not Windows.DuplicateHandle(Windows.GetCurrentProcess, AForwarder.Handle,
    Windows.GetCurrentProcess, @Duplicate, Windows.SYNCHRONIZE, False, 0) then
    RaiseLastOSError;
  ForwarderThreadHandles[ForwarderThreadHandleCount] := Duplicate;
  Inc(ForwarderThreadHandleCount);
end;
{$ENDIF}

procedure TLWPTInheritedControlForwarder.Execute;
var
  AcknowledgementDeadline, DescendantDeadline: QWord;
  AcknowledgementFailure, CancellationBuffer, CancellationLine: string;
  StopRequested: Boolean;
begin
  CancellationBuffer := '';
  { Shutdown uses the stop flag, never Terminate, which would keep a
    not-yet-started forwarder out of Execute and away from a pending CANCEL
    frame; only a failed install terminates this thread. }
  repeat
    StopRequested := Terminated or ForwardingStopped;
    if ReadProtocolLineBefore(InheritedControlReadHandle,
      GetTickCount64 + ProcessTreeTerminatePollMilliseconds,
      CancellationBuffer, CancellationLine)
       and ParseCancellationFrame(CancellationLine, InheritedChannelToken,
         DescendantDeadline, AcknowledgementDeadline) then Break;
    { Stop only after a full read pass that began after the request, so a
      CANCEL frame the parent wrote before shutdown is still forwarded. }
    if StopRequested then Exit;
  until False;
  CommitToForwarding;
  try
    TerminateRegisteredProcessTrees(True, DescendantDeadline,
      AcknowledgementDeadline);
  except
    on E: Exception do
    begin
      SendInheritedAcknowledgement(AcknowledgementFailed);
      ReportForwardingFailure(E.Message);
      Windows.ExitProcess(ProcessTreeCancellationExitCode);
    end;
  end;
  if not SendInheritedAcknowledgementWithFailure(AcknowledgementReaped,
    AcknowledgementFailure) then
  begin
    ReportForwardingFailure(AcknowledgementFailure);
    Windows.ExitProcess(ProcessTreeCancellationExitCode);
  end;
  Windows.ExitProcess(WindowsControlExitCode);
end;

procedure TLWPTConsoleControlForwarder.Execute;
begin
  { A stop request and a control event share one wake-up; only the handler's
    flag means a control event arrived, and it is forwarded even when a stop
    request follows it. }
  repeat
    Windows.WaitForSingleObject(ConsoleControlEvent, Windows.INFINITE);
    ReadWriteBarrier;
    if InterlockedCompareExchange(ConsoleControlReceived, 0, 0) <> 0 then
      Break;
    { Terminate comes only from a failed install; shutdown uses the stop
      flag, which cannot keep a not-yet-started forwarder out of Execute. }
    if Terminated or ForwardingStopped then Exit;
  until False;
  if Watching and not InheritedManagedProcessTree then
  begin
    RequestWatchStop;
    Exit;
  end;
  CommitToForwarding;
  try
    TerminateRegisteredProcessTrees(InheritedManagedProcessTree);
  except
    on E: Exception do
    begin
      ReportForwardingFailure(E.Message);
      Windows.ExitProcess(ProcessTreeCancellationExitCode);
    end;
  end;
  Windows.ExitProcess(WindowsControlExitCode);
end;

function ProcessTreeConsoleControlHandler(AControlType: DWORD): BOOL; stdcall;
begin
  Result := False;
  if (AControlType <> Windows.CTRL_C_EVENT)
     and (AControlType <> Windows.CTRL_BREAK_EVENT) then Exit;
  if InheritedControlReadHandle >= 0 then Exit(True);
  { Windows invokes this callback on an operating-system thread. It may only
    wake the FPC-owned forwarder; registry traversal, Job Object work,
    reporting, and process exit all remain on that dedicated thread. Once
    shutdown has stopped the forwarder, returning False hands the event to
    the default handler, which ends the process with the same
    STATUS_CONTROL_C_EXIT the forwarder uses. }
  if AdmitForwardingHandler and (ConsoleControlEvent <> 0) then
  begin
    InterlockedExchange(ConsoleControlReceived, 1);
    ReadWriteBarrier;
    Result := Windows.SetEvent(ConsoleControlEvent);
  end;
  ReleaseForwardingHandler;
end;
{$ENDIF}

procedure StartForwarder(const AForwarder: TThread);
begin
  {$IFDEF PROCESSTREE_TESTING}
  if ProcessTreeForwarderStartForTesting <> fstImmediate then Exit;
  {$ENDIF}
  AForwarder.Start;
end;

procedure InstallProcessTreeSignalForwardingOnFirstTree;
begin
  SignalForwardingOnFirstTree := True;
  ReadWriteBarrier;
end;

procedure InstallProcessTreeSignalForwarding;
{$IFDEF UNIX}
var
  PreviousInterruptHandler, PreviousPipeHandler,
    PreviousTerminateHandler: Pointer;
  ErrorCode: Integer;
  InterruptHandlerInstalled, SignalPipeCreated,
    TerminateHandlerInstalled: Boolean;
{$ENDIF}
begin
  if SignalForwardingInstalled then Exit;
  LoadInheritedAcknowledgementChannel;
  {$IFDEF UNIX}
  InterruptHandlerInstalled := False;
  SignalPipeCreated := False;
  TerminateHandlerInstalled := False;
  { POSIX fixes SIG_IGN at address 1. Protocol writes report EPIPE instead of
    allowing a vanished nested reader to terminate its ancestor with SIGPIPE. }
  PreviousPipeHandler := CSignal(SIGPIPE, Pointer(1));
  if SignalHandlerFailed(PreviousPipeHandler) then RaiseLastOSError;
  try
    if FpPipe(SignalPipe) = -1 then
    begin
      ErrorCode := FpGetErrNo;
      raise EOSError.CreateFmt(
        'could not create process-tree signal pipe: %s',
        [SysErrorMessage(ErrorCode)]);
    end;
    SignalPipeCreated := True;
    if (FpFcntl(SignalPipe[SignalPipeReadEnd], F_SetFD, FD_CLOEXEC) < 0)
       or (FpFcntl(SignalPipe[SignalPipeWriteEnd], F_SetFD, FD_CLOEXEC) < 0)
       or (FpFcntl(SignalPipe[SignalPipeWriteEnd], F_SetFl, O_NONBLOCK) < 0) then
    begin
      ErrorCode := FpGetErrNo;
      raise EOSError.CreateFmt(
        'could not configure process-tree signal pipe: %s',
        [SysErrorMessage(ErrorCode)]);
    end;
    SignalPipeOwner := FpGetPid;
    PreviousTerminateHandler := CSignal(SIGTERM,
      @ProcessTreeSignalHandler);
    if SignalHandlerFailed(PreviousTerminateHandler) then RaiseLastOSError;
    TerminateHandlerInstalled := True;
    PreviousInterruptHandler := CSignal(SIGINT,
      @ProcessTreeSignalHandler);
    if SignalHandlerFailed(PreviousInterruptHandler) then RaiseLastOSError;
    InterruptHandlerInstalled := True;
    SignalForwarder := TLWPTSignalForwarder.Create(True);
    SignalForwarder.FreeOnTerminate := False;
    StartForwarder(SignalForwarder);
    SignalForwardingInstalled := True;
    if InheritedStatusWriteHandle >= 0 then
      SendInheritedAcknowledgement(AcknowledgementHello);
  except
    if InterruptHandlerInstalled then
      CSignal(SIGINT, PreviousInterruptHandler);
    if TerminateHandlerInstalled then
      CSignal(SIGTERM, PreviousTerminateHandler);
    if SignalPipeCreated then
    begin
      FpClose(SignalPipe[SignalPipeReadEnd]);
      FpClose(SignalPipe[SignalPipeWriteEnd]);
    end;
    CSignal(SIGPIPE, PreviousPipeHandler);
    raise;
  end;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  if SignalForwardingInstalled then Exit;
  { CREATE_NEW_PROCESS_GROUP and SetConsoleCtrlHandler(nil, True) both leave
    an inheritable Ctrl-C-ignore attribute on descendants. LWPT owns its
    cancellation policy, so restore Ctrl-C delivery before registering the
    forwarding handler; Ctrl-Break is delivered regardless of this flag. }
  if not Windows.SetConsoleCtrlHandler(nil, False) then RaiseLastOSError;
  ConsoleControlEvent := Windows.CreateEvent(nil, False, False, nil);
  if ConsoleControlEvent = 0 then RaiseLastOSError;
  if not Windows.SetConsoleCtrlHandler(@ProcessTreeConsoleControlHandler,
    True) then
  begin
    Windows.CloseHandle(ConsoleControlEvent);
    ConsoleControlEvent := 0;
    RaiseLastOSError;
  end;
  try
    ConsoleControlForwarder := TLWPTConsoleControlForwarder.Create(True);
    ConsoleControlForwarder.FreeOnTerminate := False;
    {$IFDEF PROCESSTREE_TESTING}
    RetainForwarderForTesting(ConsoleControlForwarder);
    {$ENDIF}
    StartForwarder(ConsoleControlForwarder);
    if InheritedControlReadHandle >= 0 then
    begin
      InheritedControlForwarder := TLWPTInheritedControlForwarder.Create(True);
      InheritedControlForwarder.FreeOnTerminate := False;
      {$IFDEF PROCESSTREE_TESTING}
      RetainForwarderForTesting(InheritedControlForwarder);
      {$ENDIF}
      StartForwarder(InheritedControlForwarder);
    end;
    SignalForwardingInstalled := True;
    if InheritedStatusWriteHandle >= 0 then
      SendInheritedAcknowledgement(AcknowledgementHello);
  except
    Windows.SetConsoleCtrlHandler(@ProcessTreeConsoleControlHandler, False);
    if Assigned(InheritedControlForwarder) then
    begin
      InheritedControlForwarder.Terminate;
      FreeAndNil(InheritedControlForwarder);
    end;
    if Assigned(ConsoleControlForwarder) then
    begin
      ConsoleControlForwarder.Terminate;
      Windows.SetEvent(ConsoleControlEvent);
      FreeAndNil(ConsoleControlForwarder);
    end;
    Windows.CloseHandle(ConsoleControlEvent);
    ConsoleControlEvent := 0;
    raise;
  end;
  {$ENDIF}
end;

{ Ends the process at once, as a crash would, when a forwarder can be
  neither joined nor safely left running into runtime finalization. It does
  no I/O that could block: the runtime flushed the standard text files
  before unit finalization began. }
procedure AbandonFinalization(const AExitCode: LongInt);
begin
  {$IFDEF UNIX}
  FpExit(AExitCode);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Windows.TerminateProcess(Windows.GetCurrentProcess, UINT(AExitCode));
  {$ENDIF}
end;

{ Waits, within the deadlines, until AForwarder can no longer touch shared
  state: on Windows until its thread object is signalled, which is the
  operating-system thread end; on Unix until FPC has published Finished,
  which it does after Execute and before an epilogue that runs only runtime
  code and takes no lock this thread holds. Past the deadline the process
  exits immediately instead of joining. }
procedure JoinForwarder(const AForwarder: TThread; const AIdleDeadline,
  ACommittedDeadline: QWord);
begin
  if not Assigned(AForwarder) then Exit;
  repeat
    {$IFDEF MSWINDOWS}
    if Windows.WaitForSingleObject(AForwarder.Handle,
      ProcessTreeTerminatePollMilliseconds) = Windows.WAIT_OBJECT_0 then
      Break;
    {$ENDIF}
    {$IFDEF UNIX}
    ReadWriteBarrier;
    if AForwarder.Finished then Break;
    Sleep(ProcessTreeTerminatePollMilliseconds);
    {$ENDIF}
    if ForwardingCommitted then
    begin
      if GetTickCount64 >= ACommittedDeadline then
        AbandonFinalization(ProcessTreeCancellationExitCode);
    end
    else if GetTickCount64 >= AIdleDeadline then
      AbandonFinalization(ExitCode);
  until False;
  {$IFDEF UNIX}
  { pthread_join now waits only for FPC's own thread epilogue. }
  AForwarder.WaitFor;
  {$ENDIF}
  AForwarder.Free;
end;

{$IFDEF PROCESSTREE_TESTING}
procedure StartDeferredForwarder(const AForwarder: TThread);
begin
  if Assigned(AForwarder)
     and (ProcessTreeForwarderStartForTesting = fstAtShutdown) then
    AForwarder.Start;
end;
{$ENDIF}

{ Stops and joins every forwarder before the runtime units it relies on
  (Classes, SysUtils, the heap, thread-local storage) finalize. A forwarder
  left running, or still starting, while they tear down crashed or hung
  short-lived commands (#330). }
procedure StopProcessTreeSignalForwarding;
var
  CommittedDeadline, IdleDeadline: QWord;
  {$IFDEF UNIX}
  Sentinel: LongInt;
  {$ENDIF}
begin
  { A tree started during finalization must not install forwarding again.
    No lock: shutdown keeps every wait bounded. }
  SignalForwardingOnFirstTree := False;
  ReadWriteBarrier;
  if not SignalForwardingInstalled then Exit;
  { Admit no further handler. Once the count drains, every admitted handler
    has queued its wake-up, and shutdown's wake-ups follow them. A handler
    that never releases may still write or signal, so nothing is queued or
    closed behind it: the process exits instead. }
  ReadWriteBarrier;
  InterlockedExchangeAdd(ForwardingState, ForwardingStoppedFlag);
  ReadWriteBarrier;
  IdleDeadline := GetTickCount64 + ForwarderStopTimeoutMilliseconds;
  CommittedDeadline := GetTickCount64
    + ForwardingCompletionTimeoutMilliseconds;
  repeat
    ReadWriteBarrier;
    if (InterlockedCompareExchange(ForwardingState, 0, 0)
      and ForwardingHandlerCountMask) = 0 then Break;
    if GetTickCount64 >= IdleDeadline then AbandonFinalization(ExitCode);
    Sleep(1);
  until False;
  ReadWriteBarrier;
  {$IFDEF UNIX}
  { The forwarder blocks reading the pipe, so the stop request travels
    through it, behind any signal already queued. If a flood of signals has
    filled the pipe, the forwarder is already forwarding one of them. }
  Sentinel := ForwarderStopSentinel;
  FpWrite(SignalPipe[SignalPipeWriteEnd], Sentinel, SizeOf(Sentinel));
  {$IFDEF PROCESSTREE_TESTING}
  StartDeferredForwarder(SignalForwarder);
  {$ENDIF}
  JoinForwarder(SignalForwarder, IdleDeadline, CommittedDeadline);
  SignalForwarder := nil;
  { Keep the forwarder's outcome for a late signal: the default action. }
  CSignal(SIGINT, nil);
  CSignal(SIGTERM, nil);
  FpClose(SignalPipe[SignalPipeReadEnd]);
  FpClose(SignalPipe[SignalPipeWriteEnd]);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  { The inherited-channel forwarder polls its pipe without blocking and sees
    the stop flag within one poll; the console forwarder waits on its event.
    The handler stays registered: once stopped it no longer touches the
    event, and it keeps the managed-child and default-handler behaviour for
    any later control event. }
  Windows.SetEvent(ConsoleControlEvent);
  {$IFDEF PROCESSTREE_TESTING}
  StartDeferredForwarder(InheritedControlForwarder);
  StartDeferredForwarder(ConsoleControlForwarder);
  {$ENDIF}
  JoinForwarder(InheritedControlForwarder, IdleDeadline, CommittedDeadline);
  InheritedControlForwarder := nil;
  JoinForwarder(ConsoleControlForwarder, IdleDeadline, CommittedDeadline);
  ConsoleControlForwarder := nil;
  Windows.CloseHandle(ConsoleControlEvent);
  ConsoleControlEvent := 0;
  {$ENDIF}
  SignalForwardingInstalled := False;
end;

{$IFDEF PROCESSTREE_TESTING}
function ProcessTreeLiveForwardersForTesting: Integer;
{$IFDEF MSWINDOWS}
var
  Index: Integer;
{$ENDIF}
begin
  Result := 0;
  {$IFDEF UNIX}
  if Assigned(SignalForwarder) then Inc(Result);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  for Index := 0 to ForwarderThreadHandleCount - 1 do
    if Windows.WaitForSingleObject(ForwarderThreadHandles[Index], 0)
       <> Windows.WAIT_OBJECT_0 then
      Inc(Result);
  {$ENDIF}
end;

{$IFDEF MSWINDOWS}
function ProcessTreeDeliverConsoleControlForTesting(
  const AControlType: LongWord): Boolean;
begin
  Result := ProcessTreeConsoleControlHandler(AControlType);
end;

function ProcessTreeInheritedControlPendingForTesting: Boolean;
var
  Available: DWORD;
begin
  Available := 0;
  Result := (InheritedControlReadHandle >= 0)
    and Windows.PeekNamedPipe(THandle(InheritedControlReadHandle), nil, 0,
      nil, @Available, nil)
    and (Available > 0);
end;
{$ENDIF}
{$ENDIF}

initialization
  ActiveProcessTrees := TList.Create;
  InitCriticalSection(ActiveProcessTreesCriticalSection);
  {$IFDEF UNIX}
  InitCriticalSection(SpawnExecStateCriticalSection);
  {$ENDIF}

finalization
  StopProcessTreeSignalForwarding;
  {$IFDEF UNIX}
  DoneCriticalSection(SpawnExecStateCriticalSection);
  {$ENDIF}
  DoneCriticalSection(ActiveProcessTreesCriticalSection);
  ActiveProcessTrees.Free;

end.

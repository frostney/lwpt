{ One command owns all foreground workers in a watch cycle. Reset the
  cancellation flag only after the command, observer and jobs have joined. }
unit LWPT.WatchState;

{$I Shared.inc}
{$J-}

interface

uses
  LWPT.Core;

type
  ELWPTWatchCancelled = class(ELWPTError);
  TWatchRefresh = procedure(var AUseCache: Boolean) of object;

{ Only the foreground installs and calls this hook, between starting
  and joining one cycle's observer. }
procedure SetWatchRefresh(const ARefresh: TWatchRefresh);
procedure RefreshWatchInputs(var AUseCache: Boolean);

{ On Windows test discovery temporarily changes the RTL code pages.
  The observer must use the native page for the whole scan. }
procedure LockWatchEncoding; inline;
procedure UnlockWatchEncoding; inline;
procedure BeginWatch;
procedure EndWatch;
procedure BeginWatchCycle;
procedure MarkWatchReady;
procedure RequireFullWatchBuild;
function FullWatchBuild: Boolean;
procedure MarkWatchSetupError;
procedure MarkWatchProgramExit;
procedure RecordWatchCleanupFailure(const AMessage: string);
function WatchCleanupFailure: string;
{ Publish under the same admission guard as launching a process. Only
  a successful admission needs EndWatchPublication. }
function TryBeginWatchPublication: Boolean;
procedure EndWatchPublication;
procedure RequestWatchStop;
procedure InvalidateWatchCycle;
procedure CheckWatchCancellation;
function Watching: Boolean;
function WatchReady: Boolean;
function WatchStopping: Boolean;
function WatchCancelled: Boolean;
function WatchProgramExited: Boolean;

implementation

var
  Active, Stopping, Stale, Ready, SetupError, ProgramExit, CleanupFailed, FullBuild: LongInt;
  CleanupMessage: string;
  Refresh: TWatchRefresh;
  {$IFDEF MSWINDOWS}
  EncodingLock: TRTLCriticalSection;
  {$ENDIF}

procedure SetWatchRefresh(const ARefresh: TWatchRefresh);
begin
  Refresh := ARefresh;
end;

procedure RefreshWatchInputs(var AUseCache: Boolean);
begin
  if not Assigned(Refresh) then Exit;
  CheckWatchCancellation;
  Refresh(AUseCache);
  CheckWatchCancellation;
end;

procedure LockWatchEncoding;
begin
  {$IFDEF MSWINDOWS}
  EnterCriticalSection(EncodingLock);
  {$ENDIF}
end;

procedure UnlockWatchEncoding;
begin
  {$IFDEF MSWINDOWS}
  LeaveCriticalSection(EncodingLock);
  {$ENDIF}
end;

function Watching: Boolean;
begin
  Result := InterlockedCompareExchange(Active, 0, 0) <> 0;
end;

function WatchStopping: Boolean;
begin
  Result := InterlockedCompareExchange(Stopping, 0, 0) <> 0;
end;

function WatchCancelled: Boolean;
begin
  Result := (InterlockedCompareExchange(Stale, 0, 0) <> 0) or WatchStopping;
end;

function WatchReady: Boolean;
begin
  Result := (InterlockedCompareExchange(Ready, 0, 0) <> 0)
    and (InterlockedCompareExchange(SetupError, 0, 0) = 0);
end;

function WatchProgramExited: Boolean;
begin
  Result := InterlockedCompareExchange(ProgramExit, 0, 0) <> 0;
end;

procedure BeginWatch;
begin
  InterlockedExchange(Stopping, 0);
  InterlockedExchange(Active, 1);
end;

procedure EndWatch;
begin
  InterlockedExchange(Active, 0);
  InterlockedExchange(Stopping, 0);
  InterlockedExchange(Stale, 0);
end;

procedure BeginWatchCycle;
begin
  CleanupMessage := '';
  InterlockedExchange(CleanupFailed, 0);
  InterlockedExchange(FullBuild, 0);
  InterlockedExchange(Ready, 0);
  InterlockedExchange(ProgramExit, 0);
  InterlockedExchange(SetupError, 0);
  InterlockedExchange(Stale, 0);
end;

procedure RequireFullWatchBuild;
begin
  if Watching then InterlockedExchange(FullBuild, 1);
end;

function FullWatchBuild: Boolean;
begin
  Result := InterlockedCompareExchange(FullBuild, 0, 0) <> 0;
end;

procedure MarkWatchReady;
begin
  if Watching then InterlockedExchange(Ready, 1);
end;

procedure MarkWatchSetupError;
begin
  if Watching then InterlockedExchange(SetupError, 1);
end;

procedure MarkWatchProgramExit;
begin
  if Watching then InterlockedExchange(ProgramExit, 1);
end;

{ The first writer owns the message. Only the foreground reads it,
  after joining the observer and all workers. }
procedure RecordWatchCleanupFailure(const AMessage: string);
begin
  if Watching and (InterlockedCompareExchange(CleanupFailed, 1, 0) = 0) then
  begin
    CleanupMessage := 'could not finish watch cleanup: ' + AMessage;
    InvalidateWatchCycle;
  end;
end;

function WatchCleanupFailure: string;
begin
  Result := CleanupMessage;
end;

function TryBeginWatchPublication: Boolean;
begin
  if not Watching then Exit(True);
  BeginProcessHandleSetup;
  Result := not WatchCancelled;
  if not Result then EndProcessHandleSetup;
end;

procedure EndWatchPublication;
begin
  if Watching then EndProcessHandleSetup;
end;

{ Called by the forwarding thread or an observer, never a signal handler.
  Close admission between complete spawns, renames and reference commits.
  The foreground joins every worker before EndWatch. }
procedure Cancel(var AFlag: LongInt);
begin
  BeginProcessHandleSetup;
  try
    InterlockedExchange(AFlag, 1);
  finally
    EndProcessHandleSetup;
  end;
end;

procedure RequestWatchStop;
begin
  Cancel(Stopping);
end;

procedure InvalidateWatchCycle;
begin
  Cancel(Stale);
end;

procedure CheckWatchCancellation;
begin
  if WatchCancelled then raise ELWPTWatchCancelled.Create('watch cycle cancelled');
end;

{$IFDEF MSWINDOWS}
initialization
  InitCriticalSection(EncodingLock);
finalization
  DoneCriticalSection(EncodingLock);
{$ENDIF}

end.

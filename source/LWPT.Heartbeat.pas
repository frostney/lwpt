{ A worker request and a cache producer both own a kernel guard. Their
  heartbeats report progress and never decide ownership. }
unit LWPT.Heartbeat;

{$I Shared.inc}
{$J-}

interface

uses
  Classes;

type
  TLWPTHeartbeat = class(TThread)
  private
    FWake: PRTLEvent;
    FInterval: Integer;
    FTouch: TThreadMethod;
  protected
    procedure Execute; override;
  public
    constructor Create(const AStaleSeconds: Integer; const ATouch: TThreadMethod);
    destructor Destroy; override;
  end;

implementation

uses
  SysUtils;

constructor TLWPTHeartbeat.Create(const AStaleSeconds: Integer; const ATouch: TThreadMethod);
begin
  inherited Create(True);
  { Refresh three times per stale window, at most once a second. }
  FInterval := (AStaleSeconds * 1000) div 3;
  if FInterval < 1000 then FInterval := 1000;
  FTouch := ATouch;
  FWake := RTLEventCreate;
  Start;
end;

procedure TLWPTHeartbeat.Execute;
begin
  while not Terminated do
  begin
    RTLEventWaitFor(FWake, FInterval);
    if Terminated then Break;
    try
      FTouch;
    except
      { A transient state-directory or lock failure can wait for the next
        interval. The owner still holds its guard. }
    end;
  end;
end;

destructor TLWPTHeartbeat.Destroy;
begin
  if FWake <> nil then
  begin
    Terminate;
    RTLEventSetEvent(FWake);
    {$IFDEF MSWINDOWS}
    { FPC 3.2.2 sets Finished before calling DoTerminate. Its Windows
      destructor skips the join once Finished is set, so the thread can
      still need Self. Wait for the native thread before freeing it. }
    if not Suspended then WaitFor;
    {$ENDIF}
    {$IFDEF UNIX}
    { FPC 3.2.2 waits in 100 ms CheckSynchronize intervals on the main
      thread. Neither heartbeat synchronizes with it. Let the thread
      finish before the RTL joins it. }
    if GetCurrentThreadID = MainThreadID then
      while not Finished do Sleep(1);
    {$ENDIF}
  end;
  inherited Destroy;
  if FWake <> nil then RTLEventDestroy(FWake);
end;

end.

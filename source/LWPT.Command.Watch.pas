{ LWPT.Command.Watch — the foreground owns every one-shot invocation.
  The observer never starts a command. It can only retire the current
  one, and is joined before a new snapshot or session is admitted. }
unit LWPT.Command.Watch;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,

  LWPT.Core,
  LWPT.OutputRenderer;

type
  TLWPTWatchOptions = record
    Kind, ReportPath: string;
    Selectors, Priorities: TStrings;
    Jobs, Bail: Integer;
    Clean, Release, Verbose, UseCache, Run: Boolean;
    Entries, Arguments: TStringArray;
    ForwardedTail: UnicodeString;
  end;

function CmdWatch(const AOptions: TLWPTWatchOptions;
  const ARenderer: TLWPTOutputRenderer): Integer;

implementation

uses
  SysUtils,

  LWPT.Changes,
  LWPT.Command.Build,
  LWPT.Command.Selection,
  LWPT.Command.Testing,
  LWPT.Manifest,
  LWPT.ProcessTree,
  LWPT.TestReport,
  LWPT.WatchInputs,
  LWPT.WatchState;

const
  InterruptExitCode = 130;
  PollMilliseconds = 400;
  MaximumPollMilliseconds = 1600;
  RestPerScan = 16;
  QuietMilliseconds = 160;
  StopPollMilliseconds = 20;

type
  TLWPTWatchObserver = class(TThread)
  private
    FScope: TLWPTWatchInputs;
    FBefore: TLWPTWatchSnapshot;
    FError: string;
    FDelay: Integer;
    FVerbose: Boolean;
    FInputLock: TRTLCriticalSection;
    function Changed: Boolean;
  protected
    procedure Execute; override;
  public
    constructor Create(const AScope: TLWPTWatchInputs;
      const ABefore: TLWPTWatchSnapshot; const AVerbose: Boolean);
    destructor Destroy; override;
    procedure Refresh(var AUseCache: Boolean);
  end;

{ Bound the idle cost of hashing a large project. A short scan keeps
  the basic interval. A slow one gets up to 1.6 seconds of rest. }
function PollDelay(const ASnapshot: TLWPTWatchSnapshot): Integer;
begin
  if ASnapshot.Elapsed >= MaximumPollMilliseconds div RestPerScan then
    Exit(MaximumPollMilliseconds);
  Result := Integer(ASnapshot.Elapsed) * RestPerScan;
  if Result < PollMilliseconds then Result := PollMilliseconds;
end;

constructor TLWPTWatchObserver.Create(const AScope: TLWPTWatchInputs;
  const ABefore: TLWPTWatchSnapshot; const AVerbose: Boolean);
begin
  inherited Create(True);
  FVerbose := AVerbose;
  InitCriticalSection(FInputLock);
  FScope := AScope;
  FBefore := ABefore;
  FDelay := PollDelay(ABefore);
end;

destructor TLWPTWatchObserver.Destroy;
begin
  inherited;
  DoneCriticalSection(FInputLock);
end;

{ A refresh can add the first reason. The build then only knows that the
  cache is off, so say here why. }
procedure SkipCache(const AScope: TLWPTWatchInputs; const AVerbose: Boolean;
  var AUseCache: Boolean);
begin
  if not AUseCache or (AScope.CacheBypass = '') then Exit;
  AUseCache := False;
  if AVerbose then WriteLn('watch: skipping cache: ' + AScope.CacheBypass);
end;

procedure TLWPTWatchObserver.Refresh(var AUseCache: Boolean);
begin
  EnterCriticalSection(FInputLock);
  try
    FScope.Refresh(FBefore);
    SkipCache(FScope, FVerbose, AUseCache);
  finally
    LeaveCriticalSection(FInputLock);
  end;
end;

function TLWPTWatchObserver.Changed: Boolean;
var
  Snapshot: TLWPTWatchSnapshot;
  Entries: LWPT.Core.TStringArray;
begin
  EnterCriticalSection(FInputLock);
  LockWatchEncoding;
  try
    Snapshot := FScope.Capture;
    try
      FDelay := PollDelay(Snapshot);
      Result := not WatchStopping and FScope.Affected(Snapshot.ChangesSince(FBefore), Entries);
    finally
      Snapshot.Free;
    end;
  finally
    UnlockWatchEncoding;
    LeaveCriticalSection(FInputLock);
  end;
end;

procedure TLWPTWatchObserver.Execute;
var
  Next: QWord;
begin
  try
    Next := GetTickCount64 + FDelay;
    try
      while not Terminated and not WatchStopping do
      begin
        if GetTickCount64 >= Next then
        begin
          if Changed then Break;
          Next := GetTickCount64 + FDelay;
        end;
        Sleep(StopPollMilliseconds);
      end;
      if Terminated then Exit;
    except
      on E: Exception do FError := E.Message;
    end;
    CancelWatchedProcesses;
  except
    on E: Exception do FError := 'could not stop active processes: ' + E.Message;
  end;
end;

function RunCycle(const AOptions: TLWPTWatchOptions; const AScope: TLWPTWatchInputs;
  const ABefore: TLWPTWatchSnapshot; const ASubset: LWPT.Core.TStringArray;
  const AReport: TLWPTTestReport; out AError: string): Integer;
var
  Observer: TLWPTWatchObserver;
  UseCache: Boolean;
  Entries: LWPT.Core.TStringArray;
begin
  AError := '';
  UseCache := AOptions.UseCache;
  Observer := TLWPTWatchObserver.Create(AScope, ABefore, AOptions.Verbose);
  try
    Observer.Start;
    SetWatchRefresh(Observer.Refresh);
    try
      SkipCache(AScope, AOptions.Verbose, UseCache);
      if AOptions.Kind = 'test' then
        Result := RunTestsWithReport(MANIFEST_FILE, AOptions.Jobs, AOptions.Bail,
          AOptions.Verbose, False, AOptions.Selectors, nil, UseCache,
          AReport, AOptions.Priorities, AOptions.Release)
      else
      begin
        Entries := AOptions.Entries;
        if not AOptions.Run and (Length(ASubset) > 0) then Entries := ASubset;
        Result := CmdBuild(MANIFEST_FILE, Entries, AOptions.Release, AOptions.Clean,
          AOptions.Jobs, AOptions.Verbose, UseCache, nil, AOptions.Run,
          AOptions.Arguments, AOptions.ForwardedTail);
      end;
    finally
      SetWatchRefresh(nil);
      Observer.Terminate;
      Observer.WaitFor;
      AError := Observer.FError;
    end;
  finally
    Observer.Free;
  end;
end;

procedure Pause(const AMilliseconds: Integer);
var
  UntilTime: QWord;
begin
  UntilTime := GetTickCount64 + AMilliseconds;
  while not WatchStopping and (GetTickCount64 < UntilTime) do Sleep(StopPollMilliseconds);
end;

{ Keep the prior baseline across the end of the foreground invocation.
  That includes writes during cleanup and saves that raced the final poll.
  Replaying a cancelled cycle uses the complete original selection, even
  if a file changed back before the foreground caught up. }
procedure WaitForSave(const AScope: TLWPTWatchInputs; var ABefore: TLWPTWatchSnapshot;
  const ACancelled, ARetry: Boolean; out AEntries: LWPT.Core.TStringArray;
  out ATrigger: string);
var
  Current, Later: TLWPTWatchSnapshot;
  Changes: TLWPTChanges;
  Change: TLWPTChange;
  Selected: Boolean;
begin
  ATrigger := '';
  AEntries := nil;
  Current := nil;
  try
    while not WatchStopping do
    begin
      Current := AScope.Capture;
      if WatchStopping then Exit;
      Changes := Current.ChangesSince(ABefore);
      if ACancelled or (ARetry and (Length(Changes.Items) > 0))
        or AScope.Affected(Changes, AEntries) then
      begin
        repeat
          Pause(QuietMilliseconds);
          if WatchStopping then Exit;
          Later := AScope.Capture;
          try
            Changes := Later.ChangesSince(Current);
          finally
            Current.Free;
            Current := Later;
          end;
        until (Length(Changes.Items) = 0)
          or not AScope.Affected(Changes, AEntries);
        Changes := Current.ChangesSince(ABefore);
        Selected := AScope.Affected(Changes, AEntries);
        if ACancelled or ARetry then AEntries := nil;
        if ACancelled or (ARetry and (Length(Changes.Items) > 0)) or Selected then
        begin
          for Change in Changes.Items do
          begin
            if ATrigger <> '' then ATrigger := ATrigger + ', ';
            ATrigger := ATrigger + ListingText(Change.Path);
          end;
          if ATrigger = '' then ATrigger := 'restart cancelled work';
          ABefore.Free;
          ABefore := Current;
          Current := nil;
          Exit;
        end;
      end;
      { Irrelevant writes do not wake the command or accumulate forever. }
      ABefore.Free;
      ABefore := Current;
      Current := nil;
      Pause(PollDelay(ABefore));
    end;
  finally
    Current.Free;
  end;
end;

function CmdWatch(const AOptions: TLWPTWatchOptions;
  const ARenderer: TLWPTOutputRenderer): Integer;
var
  Scope, Candidate: TLWPTWatchInputs;
  Before, Snapshot, Check: TLWPTWatchSnapshot;
  Subset: LWPT.Core.TStringArray;
  Trigger, Prefix, Outcome, Fatal, Name, Watched, Selector: string;
  Cycle, Started: QWord;
  Silent, Established, Retry, Cancelled: Boolean;
  Code: Integer;

  procedure ResolveScope(const AReport: TLWPTTestReport);
  var
    Manifest: TManifest;
    ManifestHash: string;
    IgnoredEntries: LWPT.Core.TStringArray;
  begin
    AReport.Phase := PhaseManifest;
    Manifest := LoadManifestSnapshot(MANIFEST_FILE, ManifestHash, AReport.ProtectState);
    AReport.Phase := PhaseSelection;
    Candidate := TLWPTWatchInputs.Create(Manifest, AOptions.Kind, AOptions.Selectors,
      AOptions.ReportPath);
    try
      AReport.Phase := PhaseSetup;
      Candidate.ExcludeFile(ARenderer.JournalPath);
      if Scope <> nil then Scope.ExcludeFile(ARenderer.JournalPath);
      Snapshot := Candidate.Capture;
      try
        { Discovery reads the manifest before scanning the roots it
          selects. If a save raced that scan, resolve from scratch. }
        if not Snapshot.Matches(MANIFEST_FILE, ManifestHash) then
          InvalidateWatchCycle;
        if not WatchCancelled then Candidate.VerifyTrace(Snapshot);
        if Scope <> nil then
        begin
          Check := Scope.Capture;
          try
            if Scope.Affected(Check.ChangesSince(Before), IgnoredEntries) then
              InvalidateWatchCycle;
          finally
            Check.Free;
          end;
        end;
        Before.Free;
        Before := Snapshot;
        Snapshot := nil;
      finally
        Snapshot.Free;
      end;
      Scope.Free;
      Scope := Candidate;
      Candidate := nil;
    finally
      Candidate.Free;
    end;
  end;

  procedure ExecuteCycle;
  var
    Report: TLWPTTestReport;
  begin
    { Errors before test execution still belong to this cycle. Do not leave
      the preceding success in the report after an invalid edit. }
    Report := TLWPTTestReport.Create(AOptions.ReportPath);
    try
      try
        ResolveScope(Report);
      except
        Report.PublishError;
        raise;
      end;
      Retry := False;
      if not WatchCancelled then
        Code := RunCycle(AOptions, Scope, Before, Subset, Report, Fatal);
    finally
      Report.Free;
    end;
  end;

begin
  Scope := nil;
  Before := nil;
  Cycle := 0;
  Established := False;
  Silent := ARenderer.Capturing;
  Trigger := 'initial';
  Subset := nil;
  Name := PROGRAM_NAME + ' ' + AOptions.Kind + ' watch';
  Watched := '';
  for Selector in AOptions.Selectors do
  begin
    if Watched <> '' then Watched := Watched + ', ';
    Watched := Watched + ListingText(Selector);
  end;
  if Watched = '' then
    if AOptions.Kind = 'test' then Watched := 'all tests'
    else Watched := 'default build entries';
  BeginWatch;
  try
    repeat
      BeginWatchCycle;
      Inc(Cycle);
      Started := GetTickCount64;
      Prefix := Name + ' #' + UIntToStr(Cycle);
      if Silent and (Cycle > 1) then ARenderer.BeginSilent(AOptions.Kind);
      if not Silent then
      begin
        WriteLn(Prefix, ' started (', Trigger, ')');
        Flush(Output);
      end;
      Fatal := '';
      Code := 1;
      Retry := True;
      try
        ExecuteCycle;
      except
        on E: ELWPTWatchInputError do Fatal := E.Message;
        on E: Exception do
          if not WatchCancelled then
          begin
            Flush(Output);
            WriteLn(ErrOutput, Prefix, ' error: ', E.Message);
          end;
      end;
      if Fatal = '' then Fatal := WatchCleanupFailure;
      Cancelled := WatchCancelled and (Fatal = '');
      if WatchReady or (Code = 0) then Established := True;
      if Fatal <> '' then
      begin
        WriteLn(ErrOutput, Prefix, ' error: ', Fatal);
        Code := 1;
      end;
      if Cancelled then
      begin
        Outcome := 'cancelled';
        Code := 0;
      end
      else if WatchProgramExited then Outcome := 'program exited ' + IntToStr(Code)
      else if Code = 0 then Outcome := 'passed'
      else Outcome := 'failed (exit ' + IntToStr(Code) + ')';
      if Silent then ARenderer.FinishSilent(Code, GetTickCount64 - Started);
      Flush(ErrOutput);
      WriteLn(Prefix, ' ', Outcome);
      Flush(Output);
      if Fatal <> '' then Exit(1);
      if WatchStopping then Exit(InterruptExitCode);
      if not Established and not Cancelled then Exit(Code);
      if (Scope = nil) or (Before = nil) then Exit(1);
      if not Silent and not Cancelled then
      begin
        WriteLn(Name, ' idle (', Watched, ')');
        Flush(Output);
      end;
      { An independent build batch can withhold every publication
        after a single failure. Retry the complete original selection. }
      if (AOptions.Kind = 'build') and (Code <> 0) and not WatchProgramExited then Retry := True;
      try
        WaitForSave(Scope, Before, Cancelled, Retry, Subset, Trigger);
      except
        on E: Exception do
        begin
          WriteLn(ErrOutput, Name, ' error: ', E.Message);
          Exit(1);
        end;
      end;
    until WatchStopping;
    Result := InterruptExitCode;
  finally
    Before.Free;
    Scope.Free;
    EndWatch;
  end;
end;

end.

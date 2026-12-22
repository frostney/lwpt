{ LWPT.ProducerLease.Test — local cross-process producer coordination. }
program LWPT.ProducerLease.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  cthreads,
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Windows,
  LWPT.Heartbeat,
  {$ENDIF}
  Classes,
  Process,
  SysUtils,

  LWPT.Core,
  LWPT.ProducerLease,
  LWPT.Registry.Writes,
  TestingPascalLibrary,
  Tests.ProcessSupport,
  Tests.Scratch;

const
  CHILD_SWITCH = '--producer-lease-child';
  TEST_KEY = 'build:sha256:0123456789abcdef';
  SECOND_KEY = 'dependency:sha256:fedcba9876543210';
  WAIT_TIMEOUT_MILLISECONDS = 5000;

type
  TProducerLeaseContract = class(TTestSuite)
  private
    FScratch: string;
    FLeaseRoot: string;
    function StartChild(const AMode, AKey, AAcquired,
      ARelease: string): TProcess;
    procedure ArmHooks(const AKeyRoot: string);
    {$IFDEF UNIX}
    procedure AgeDirectory(const APath: string);
    procedure ExpectReplacedGuardIsLocked(
      const ACoordinator: TLWPTProducerLeaseCoordinator);
    {$ENDIF}
    function WaitForFile(const APath: string): Boolean;
    function StatePath(const AKey: string): string;
  protected
    procedure BeforeAll; override;
    procedure BeforeEach; override;
    procedure AfterAll; override;
  public
    procedure SetupTests; override;
    procedure TestOneLocalProducerOwnsAKey;
    procedure TestDifferentKeysProceedIndependently;
    procedure TestWaiterAbandonmentPreservesProducer;
    procedure TestReleasedProducerHandsOffToWaiter;
    procedure TestCrashedProducerIsReclaimable;
    procedure TestStaleHeartbeatDoesNotDisplaceLiveOwner;
    procedure TestRepairLeavesRecentGuardlessContent;
    procedure TestRepairReclaimsAbandonedRemovals;
    procedure TestRepairSkipsKeyDetachedBeforeGuardOpen;
    procedure TestProducerRecreatesKeyDetachedBeforeGuardOpen;
    procedure TestRepairSkipsKeyRecreatedAfterFailedOpen;
    procedure TestProducerStopsWhenKeyKeepsVanishing;
    procedure TestRetireSkipsKeyDetachedBeforeGuardOpen;
    procedure TestRetireRemovesReleasedKey;
    {$IFDEF UNIX}
    procedure TestRepairLeavesRemovalInProgress;
    procedure TestRepairReclaimsOldGuardlessContent;
    procedure TestRepairLeavesOldKeyOlderVersionIsRemoving;
    procedure TestRepairReclaimsKeyWithLinkedGuard;
    procedure TestRepairSkipsKeyReplacedAfterGuardOpen;
    procedure TestProducerLocksReplacedGuard;
    procedure TestRegistryProducerLocksReplacedGuard;
    procedure TestRootSwapIsRejected;
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    procedure TestHeartbeatJoinsBeforeFree;
    {$ENDIF}
  end;

var
  { The guard path a hook acts on once, and where it moves that key. }
  HookGuardPath, HookDetachTo: string;
  { A gated child producer's acquisition marker. }
  HookProducerAcquired: string;
  HookFired: Boolean;

function WaitForMarker(const APath: string): Boolean;
var
  StartedAt: QWord;
begin
  StartedAt := GetTickCount64;
  repeat
    if FileExists(APath) then Exit(True);
    Sleep(10);
  until GetTickCount64 - StartedAt >= WAIT_TIMEOUT_MILLISECONDS;
  Result := False;
end;

function CacheKeyRoot(const ACacheRoot, AObjectKey: string): string;
var
  Digest: string;
begin
  Digest := SHA256Hex(BytesOf(AObjectKey));
  Result := ProducerLeaseRoot(ACacheRoot) + '/sha256/' + Copy(Digest, 1, 2)
    + '/' + Copy(Digest, 3, MaxInt);
end;

{ LWPT and this program may join a path with different separators on
  Windows; expanding makes both the same. }
function IsHookedGuard(const APath: string): Boolean;
begin
  Result := ExpandFileName(APath) = ExpandFileName(HookGuardPath);
end;

{ Another process detaches the key: it renames the whole key directory
  away, as a concurrent repair or retirement does. }
procedure DetachHookedKey;
begin
  HookFired := True;
  if not RenameFile(ExtractFileDir(HookGuardPath), HookDetachTo) then
    raise Exception.Create('failed to detach the hooked producer key');
end;

{ After the guard is open: detach the key and let a producer in another
  process recreate and hold it, whether or not the repair lists the
  recreated directory again. }
procedure ReplaceKeyWithProducerAfterOpen(const APath: string);
begin
  if HookFired or (APath <> HookGuardPath) then Exit;
  DetachHookedKey;
  WriteTextFile(HookProducerAcquired + '.gate', 'go');
  if not WaitForMarker(HookProducerAcquired) then
    raise Exception.Create('the replacement producer did not acquire the key');
end;

procedure DetachKeyBeforeOpen(const AGuardPath: string;
  const AStage: TLWPTProducerGuardTestStage);
begin
  if HookFired or (AStage <> gtsBeforeOpen)
     or not IsHookedGuard(AGuardPath) then Exit;
  DetachHookedKey;
end;

{ A producer creates the key again between the failed open and whatever its
  opener does next. }
procedure DetachThenRecreateKey(const AGuardPath: string;
  const AStage: TLWPTProducerGuardTestStage);
begin
  if not IsHookedGuard(AGuardPath) then Exit;
  if (AStage = gtsBeforeOpen) and not HookFired then DetachHookedKey;
  if AStage = gtsAfterFailedOpen then
    WriteTextFile(ExtractFileDir(HookGuardPath) + '/state', 'recreated');
end;

{ An older version's repair deletes a detached key's guard before the rest. }
procedure DeleteGuardBeforeOpen(const AGuardPath: string;
  const AStage: TLWPTProducerGuardTestStage);
begin
  if HookFired or (AStage <> gtsBeforeOpen)
     or not IsHookedGuard(AGuardPath) then Exit;
  HookFired := True;
  if not SysUtils.DeleteFile(AGuardPath) then
    raise Exception.Create('failed to delete the hooked guard');
end;

procedure RemoveKeyBeforeEveryOpen(const AGuardPath: string;
  const AStage: TLWPTProducerGuardTestStage);
begin
  if AStage = gtsBeforeOpen then WipeDir(ExtractFileDir(AGuardPath));
end;

{ After the guard is open: detach the key and let a new producer recreate
  it, so the open descriptor names a file that is no longer the key's guard. }
procedure ReplaceKeyAfterOpen(const APath: string);
begin
  { The registry storage opens the guard by name, relative to its key. }
  if HookFired or ((APath <> HookGuardPath)
       and (APath <> ExtractFileName(HookGuardPath))) then Exit;
  DetachHookedKey;
  WriteTextFile(HookGuardPath, '');
  WriteTextFile(ExtractFileDir(HookGuardPath) + '/state', 'replacement');
end;

function RunChildMode: Boolean;
var
  AcquiredPath, Key, LeaseRoot, Mode, ReleasePath: string;
  Coordinator: TLWPTProducerLeaseCoordinator;
  Lease: TLWPTProducerLease;
begin
  Result := False;
  if (ParamCount <> 6) or (ParamStr(1) <> CHILD_SWITCH) then Exit;
  LeaseRoot := ParamStr(2);
  Mode := ParamStr(3);
  Key := ParamStr(4);
  AcquiredPath := ParamStr(5);
  ReleasePath := ParamStr(6);
  Coordinator := TLWPTProducerLeaseCoordinator.Create(LeaseRoot);
  Lease := nil;
  try
    { A gated waiter starts trying only once the test writes its gate. }
    if (Mode = 'gated') and not WaitForMarker(AcquiredPath + '.gate') then
      EndProcessAbruptly(75);
    if (Mode = 'wait') or (Mode = 'gated') then
      repeat
        Lease := Coordinator.TryAcquire(Key, 'child waiter');
        if not Assigned(Lease) then Sleep(PRODUCER_LEASE_POLL_MILLISECONDS);
      until Assigned(Lease)
    else
      Lease := Coordinator.TryAcquire(Key, 'child producer');
    { Every early end leaves through EndProcessAbruptly: Halt would
      finalize the runtime beneath the lease's heartbeat thread. }
    if Mode = 'abandon' then
    begin
      if Assigned(Lease) then EndProcessAbruptly(72);
      WriteTextFile(AcquiredPath, 'abandoned');
      Exit(True);
    end;
    if not Assigned(Lease) then EndProcessAbruptly(73);
    WriteTextFile(AcquiredPath, 'acquired');
    if Mode = 'crash' then EndProcessAbruptly(77);
    if not WaitForMarker(ReleasePath) then EndProcessAbruptly(74);
  finally
    Lease.Free;
    Coordinator.Free;
  end;
  Result := True;
end;

function TProducerLeaseContract.WaitForFile(const APath: string): Boolean;
begin
  Result := WaitForMarker(APath);
end;

function TProducerLeaseContract.StatePath(const AKey: string): string;
var
  Digest: string;
begin
  Digest := SHA256Hex(BytesOf(AKey));
  Result := FLeaseRoot + '/sha256/' + Copy(Digest, 1, 2) + '/'
    + Copy(Digest, 3, MaxInt) + '/state';
end;

function TProducerLeaseContract.StartChild(const AMode, AKey,
  AAcquired, ARelease: string): TProcess;
begin
  Result := TProcess.Create(nil);
  Result.Executable := ParamStr(0);
  Result.Parameters.Add(CHILD_SWITCH);
  Result.Parameters.Add(FLeaseRoot);
  Result.Parameters.Add(AMode);
  Result.Parameters.Add(AKey);
  Result.Parameters.Add(AAcquired);
  Result.Parameters.Add(ARelease);
  Result.Options := [poNoConsole];
  Result.Execute;
end;

procedure TProducerLeaseContract.ArmHooks(const AKeyRoot: string);
begin
  HookGuardPath := AKeyRoot + '/owner.guard';
  HookDetachTo := FScratch + '/detached';
  HookFired := False;
end;

procedure TProducerLeaseContract.BeforeAll;
begin
  FScratch := CreateScratchRoot('producer-lease');
end;

procedure TProducerLeaseContract.BeforeEach;
begin
  if DirectoryExists(FScratch) then WipeDir(FScratch);
  ForceDirectories(FScratch);
  FLeaseRoot := FScratch + '/leases';
end;

procedure TProducerLeaseContract.AfterAll;
begin
  if DirectoryExists(FScratch) then WipeDir(FScratch);
end;

procedure TProducerLeaseContract.TestOneLocalProducerOwnsAKey;
var
  Coordinator: TLWPTProducerLeaseCoordinator;
  First, Second: TLWPTProducerLease;
  Snapshot: TLWPTProducerLeaseSnapshot;
begin
  Coordinator := TLWPTProducerLeaseCoordinator.Create(FLeaseRoot);
  First := nil;
  try
    First := Coordinator.TryAcquire(TEST_KEY, 'first producer');
    Expect<Boolean>(Assigned(First)).ToBe(True);
    Second := Coordinator.TryAcquire(TEST_KEY, 'second producer');
    try
      Expect<Boolean>(Assigned(Second)).ToBe(False);
    finally
      Second.Free;
    end;
    Expect<Boolean>(Coordinator.Snapshot(TEST_KEY, Snapshot)).ToBe(True);
    Expect<string>(Snapshot.Description).ToBe('first producer');
    Expect<Integer>(Snapshot.ProcessId).ToBe(GetProcessID);
  finally
    First.Free;
    Coordinator.Free;
  end;
end;

procedure TProducerLeaseContract.TestDifferentKeysProceedIndependently;
var
  Coordinator: TLWPTProducerLeaseCoordinator;
  First, Second: TLWPTProducerLease;
begin
  Coordinator := TLWPTProducerLeaseCoordinator.Create(FLeaseRoot);
  First := nil;
  Second := nil;
  try
    First := Coordinator.TryAcquire(TEST_KEY, 'first key');
    Second := Coordinator.TryAcquire(SECOND_KEY, 'second key');
    Expect<Boolean>(Assigned(First)).ToBe(True);
    Expect<Boolean>(Assigned(Second)).ToBe(True);
  finally
    Second.Free;
    First.Free;
    Coordinator.Free;
  end;
end;

procedure TProducerLeaseContract.TestWaiterAbandonmentPreservesProducer;
var
  Abandoned, ReleasePath: string;
  Child: TProcess;
  Coordinator: TLWPTProducerLeaseCoordinator;
  Owner, Contender: TLWPTProducerLease;
begin
  Abandoned := FScratch + '/abandoned';
  ReleasePath := FScratch + '/unused-release';
  Coordinator := TLWPTProducerLeaseCoordinator.Create(FLeaseRoot);
  Owner := Coordinator.TryAcquire(TEST_KEY, 'live producer');
  try
    Child := StartChild('abandon', TEST_KEY, Abandoned, ReleasePath);
    try
      Expect<Integer>(FinishChild(Child, CHILD_COMPLETION_TIMEOUT_MILLISECONDS,
        'abandoning waiter')).ToBe(0);
      Expect<Boolean>(WaitForFile(Abandoned)).ToBe(True);
    finally
      Child.Free;
    end;
    Contender := Coordinator.TryAcquire(TEST_KEY, 'late contender');
    try
      Expect<Boolean>(Assigned(Contender)).ToBe(False);
    finally
      Contender.Free;
    end;
  finally
    Owner.Free;
    Coordinator.Free;
  end;
end;

procedure TProducerLeaseContract.TestReleasedProducerHandsOffToWaiter;
var
  Acquired, ReleasePath: string;
  Child: TProcess;
  Coordinator: TLWPTProducerLeaseCoordinator;
  Owner: TLWPTProducerLease;
begin
  Acquired := FScratch + '/waiter-acquired';
  ReleasePath := FScratch + '/waiter-release';
  Coordinator := TLWPTProducerLeaseCoordinator.Create(FLeaseRoot);
  Owner := Coordinator.TryAcquire(TEST_KEY, 'initial producer');
  try
    Child := StartChild('wait', TEST_KEY, Acquired, ReleasePath);
    try
      Sleep(200);
      Expect<Boolean>(FileExists(Acquired)).ToBe(False);
      FreeAndNil(Owner);
      Expect<Boolean>(WaitForFile(Acquired)).ToBe(True);
      WriteTextFile(ReleasePath, 'release');
      Expect<Integer>(FinishChild(Child, CHILD_COMPLETION_TIMEOUT_MILLISECONDS,
        'released waiter')).ToBe(0);
    finally
      Child.Free;
    end;
  finally
    Owner.Free;
    Coordinator.Free;
  end;
end;

procedure TProducerLeaseContract.TestCrashedProducerIsReclaimable;
var
  Acquired, ReleasePath: string;
  Child: TProcess;
  Coordinator: TLWPTProducerLeaseCoordinator;
  Takeover: TLWPTProducerLease;
begin
  Acquired := FScratch + '/crash-acquired';
  ReleasePath := FScratch + '/unused-release';
  Child := StartChild('crash', TEST_KEY, Acquired, ReleasePath);
  try
    Expect<Boolean>(WaitForFile(Acquired)).ToBe(True);
    Expect<Integer>(FinishChild(Child, CHILD_COMPLETION_TIMEOUT_MILLISECONDS,
      'crashing producer')).ToBe(77);
  finally
    Child.Free;
  end;
  Coordinator := TLWPTProducerLeaseCoordinator.Create(FLeaseRoot);
  try
    Takeover := Coordinator.TryAcquire(TEST_KEY, 'takeover producer');
    try
      Expect<Boolean>(Assigned(Takeover)).ToBe(True);
    finally
      Takeover.Free;
    end;
  finally
    Coordinator.Free;
  end;
end;

procedure TProducerLeaseContract.TestStaleHeartbeatDoesNotDisplaceLiveOwner;
var
  Coordinator: TLWPTProducerLeaseCoordinator;
  Lines: TStringList;
  Owner, Contender: TLWPTProducerLease;
  Snapshot: TLWPTProducerLeaseSnapshot;
begin
  Coordinator := TLWPTProducerLeaseCoordinator.Create(FLeaseRoot);
  Owner := Coordinator.TryAcquire(TEST_KEY, 'long-running producer');
  try
    Lines := TStringList.Create;
    try
      Lines.LineBreak := #10;
      Lines.Add('schema=1');
      Lines.Add('key=' + SHA256Hex(BytesOf(TEST_KEY)));
      Lines.Add('description=long-running producer');
      Lines.Add('pid=' + IntToStr(GetProcessID));
      Lines.Add('started=1');
      Lines.Add('heartbeat=1');
      AtomicWriteText(StatePath(TEST_KEY), ExtractFileDir(StatePath(TEST_KEY)),
        Lines);
    finally
      Lines.Free;
    end;
    Expect<Boolean>(Coordinator.Snapshot(TEST_KEY, Snapshot)).ToBe(True);
    Expect<Boolean>(Snapshot.HeartbeatStale).ToBe(True);
    Contender := Coordinator.TryAcquire(TEST_KEY, 'stale takeover');
    try
      Expect<Boolean>(Assigned(Contender)).ToBe(False);
    finally
      Contender.Free;
    end;
  finally
    Owner.Free;
    Coordinator.Free;
  end;
end;

procedure TProducerLeaseContract.TestRepairLeavesRecentGuardlessContent;
var
  Cache, Removing: string;
  Live, Reclaimed: Integer;
begin
  { An older version can delete a detached key's guard before the rest. A
    guard created inside would make that version's removal fail. }
  Cache := FScratch + '/cache';
  Removing := CacheKeyRoot(Cache, TEST_KEY) + '.repair-' + StringOfChar('d', 64);
  WriteTextFile(Removing + '/state', 'being removed');
  Reclaimed := RepairProducerLeases(Cache, Live);
  Expect<Integer>(Reclaimed).ToBe(0);
  Expect<Boolean>(FileExists(Removing + '/state')).ToBe(True);
  Expect<Boolean>(FileExists(Removing + '/owner.guard')).ToBe(False);
end;

procedure TProducerLeaseContract.TestRepairReclaimsAbandonedRemovals;
var
  Cache, Crashed, Emptied: string;
  Live, Reclaimed: Integer;
begin
  { What a repair or retirement leaves when it stops part-way is reclaimed:
    state still under an unlocked guard, or an emptied directory. }
  Cache := FScratch + '/cache';
  Crashed := CacheKeyRoot(Cache, TEST_KEY) + '.retire-' + StringOfChar('e', 64);
  WriteTextFile(Crashed + '/owner.guard', '');
  WriteTextFile(Crashed + '/tmp/partial', 'partial');
  WriteTextFile(Crashed + '/state', 'abandoned');
  Emptied := CacheKeyRoot(Cache, SECOND_KEY) + '.repair-' + StringOfChar('f', 64);
  ForceDirectories(Emptied);
  Reclaimed := RepairProducerLeases(Cache, Live);
  Expect<Integer>(Reclaimed).ToBe(2);
  Expect<Boolean>(DirectoryExists(Crashed)).ToBe(False);
  Expect<Boolean>(DirectoryExists(Emptied)).ToBe(False);
end;

procedure TProducerLeaseContract.TestRepairSkipsKeyDetachedBeforeGuardOpen;
var
  Cache, KeyRoot: string;
  Live, Reclaimed: Integer;
begin
  Cache := FScratch + '/cache';
  KeyRoot := CacheKeyRoot(Cache, TEST_KEY);
  WriteTextFile(KeyRoot + '/state', 'abandoned');
  ArmHooks(KeyRoot);
  ProducerGuardOpenTestHook := DetachKeyBeforeOpen;
  try
    Reclaimed := RepairProducerLeases(Cache, Live);
  finally
    ProducerGuardOpenTestHook := nil;
  end;
  Expect<Boolean>(HookFired).ToBe(True);
  Expect<Integer>(Reclaimed).ToBe(0);
  Expect<Integer>(Live).ToBe(0);
  Expect<string>(Trim(ReadBinaryFile(HookDetachTo + '/state'))).ToBe('abandoned');
end;

procedure TProducerLeaseContract.TestProducerRecreatesKeyDetachedBeforeGuardOpen;
var
  Coordinator: TLWPTProducerLeaseCoordinator;
  Lease: TLWPTProducerLease;
  Snapshot: TLWPTProducerLeaseSnapshot;
begin
  ForceDirectories(ExtractFileDir(StatePath(TEST_KEY)));
  ArmHooks(ExtractFileDir(StatePath(TEST_KEY)));
  Coordinator := TLWPTProducerLeaseCoordinator.Create(FLeaseRoot);
  Lease := nil;
  ProducerGuardOpenTestHook := DetachKeyBeforeOpen;
  try
    Lease := Coordinator.TryAcquire(TEST_KEY, 'producer after detach');
    ProducerGuardOpenTestHook := nil;
    Expect<Boolean>(HookFired).ToBe(True);
    Expect<Boolean>(Assigned(Lease)).ToBe(True);
    Expect<Boolean>(Coordinator.Snapshot(TEST_KEY, Snapshot)).ToBe(True);
    Expect<string>(Snapshot.Description).ToBe('producer after detach');
  finally
    ProducerGuardOpenTestHook := nil;
    Lease.Free;
    Coordinator.Free;
  end;
end;

procedure TProducerLeaseContract.TestRepairSkipsKeyRecreatedAfterFailedOpen;
var
  Cache, KeyRoot: string;
  Live, Reclaimed: Integer;
begin
  { The open failed because the key was gone. Finding a key at the path
    afterwards must not turn that into an error. }
  Cache := FScratch + '/cache';
  KeyRoot := CacheKeyRoot(Cache, TEST_KEY);
  WriteTextFile(KeyRoot + '/state', 'abandoned');
  ArmHooks(KeyRoot);
  ProducerGuardOpenTestHook := DetachThenRecreateKey;
  try
    { A filesystem may list the recreated key again, and repair may then
      reclaim it: nothing holds it. }
    Reclaimed := RepairProducerLeases(Cache, Live);
  finally
    ProducerGuardOpenTestHook := nil;
  end;
  Expect<Boolean>(HookFired).ToBe(True);
  Expect<Boolean>((Reclaimed = 0) = FileExists(KeyRoot + '/state')).ToBe(True);
end;

procedure TProducerLeaseContract.TestProducerStopsWhenKeyKeepsVanishing;
var
  Coordinator: TLWPTProducerLeaseCoordinator;
  Lease: TLWPTProducerLease;
  Message: string;
begin
  Coordinator := TLWPTProducerLeaseCoordinator.Create(FLeaseRoot);
  Lease := nil;
  Message := '';
  ProducerGuardOpenTestHook := RemoveKeyBeforeEveryOpen;
  try
    try
      Lease := Coordinator.TryAcquire(TEST_KEY, 'producer without a key');
    except
      on E: ELWPTProducerLeaseError do Message := E.Message;
    end;
    ProducerGuardOpenTestHook := nil;
    Expect<Boolean>(Assigned(Lease)).ToBe(False);
    Expect<Boolean>(Pos('gone again on each of', Message) > 0).ToBe(True);
    { The failed acquisition leaves the key free in this process too. }
    Lease := Coordinator.TryAcquire(TEST_KEY, 'later producer');
    Expect<Boolean>(Assigned(Lease)).ToBe(True);
  finally
    ProducerGuardOpenTestHook := nil;
    Lease.Free;
    Coordinator.Free;
  end;
end;

procedure TProducerLeaseContract.TestRetireSkipsKeyDetachedBeforeGuardOpen;
var
  Coordinator: TLWPTProducerLeaseCoordinator;
begin
  WriteTextFile(StatePath(TEST_KEY), 'abandoned');
  ArmHooks(ExtractFileDir(StatePath(TEST_KEY)));
  Coordinator := TLWPTProducerLeaseCoordinator.Create(FLeaseRoot);
  ProducerGuardOpenTestHook := DetachKeyBeforeOpen;
  try
    Expect<Boolean>(Coordinator.TryRetireKey(TEST_KEY)).ToBe(True);
    Expect<Boolean>(HookFired).ToBe(True);
    Expect<string>(Trim(ReadBinaryFile(HookDetachTo + '/state')))
      .ToBe('abandoned');
  finally
    ProducerGuardOpenTestHook := nil;
    Coordinator.Free;
  end;
end;

procedure TProducerLeaseContract.TestRetireRemovesReleasedKey;
var
  Coordinator: TLWPTProducerLeaseCoordinator;
  KeyRoot: string;
  Lease: TLWPTProducerLease;
begin
  KeyRoot := ExtractFileDir(StatePath(TEST_KEY));
  Coordinator := TLWPTProducerLeaseCoordinator.Create(FLeaseRoot);
  Lease := nil;
  try
    Lease := Coordinator.TryAcquire(TEST_KEY, 'single-use producer');
    Expect<Boolean>(Coordinator.TryRetireKey(TEST_KEY)).ToBe(False);
    FreeAndNil(Lease);
    Expect<Boolean>(Coordinator.TryRetireKey(TEST_KEY)).ToBe(True);
    Expect<Boolean>(DirectoryExists(KeyRoot)).ToBe(False);
    Expect<Integer>(Length(ListDirectoryEntries(ExtractFileDir(KeyRoot), '*',
      faAnyFile))).ToBe(0);
  finally
    Lease.Free;
    Coordinator.Free;
  end;
end;

{$IFDEF UNIX}
procedure TProducerLeaseContract.TestRepairSkipsKeyReplacedAfterGuardOpen;
var
  Cache, KeyRoot, ReleasePath: string;
  Child: TProcess;
  Coordinator: TLWPTProducerLeaseCoordinator;
  Live, Reclaimed: Integer;
  Snapshot: TLWPTProducerLeaseSnapshot;
begin
  { The lock this repair takes is on the detached guard, not on the
    replacement's: removing the replacement would break its producer's
    exclusion. }
  Cache := FScratch + '/cache';
  KeyRoot := CacheKeyRoot(Cache, TEST_KEY);
  WriteTextFile(KeyRoot + '/owner.guard', '');
  WriteTextFile(KeyRoot + '/state', 'abandoned');
  ArmHooks(KeyRoot);
  HookProducerAcquired := FScratch + '/replacement-acquired';
  ReleasePath := FScratch + '/replacement-release';
  FLeaseRoot := ProducerLeaseRoot(Cache);
  Coordinator := TLWPTProducerLeaseCoordinator.Create(FLeaseRoot);
  Child := nil;
  try
    Child := StartChild('gated', TEST_KEY, HookProducerAcquired, ReleasePath);
    ProtectedOpenBeforeProtectionTestHook := ReplaceKeyWithProducerAfterOpen;
    try
      Reclaimed := RepairProducerLeases(Cache, Live);
    finally
      ProtectedOpenBeforeProtectionTestHook := nil;
    end;
    Expect<Boolean>(HookFired).ToBe(True);
    Expect<Integer>(Reclaimed).ToBe(0);
    Expect<Boolean>(Coordinator.Snapshot(TEST_KEY, Snapshot)).ToBe(True);
    Expect<string>(Snapshot.Description).ToBe('child waiter');
    WriteTextFile(ReleasePath, 'release');
    Expect<Integer>(FinishChild(Child, CHILD_COMPLETION_TIMEOUT_MILLISECONDS,
      'replacement producer')).ToBe(0);
  finally
    if not FileExists(ReleasePath) then WriteTextFile(ReleasePath, 'release');
    Coordinator.Free;
    Child.Free;
  end;
end;

procedure TProducerLeaseContract.ExpectReplacedGuardIsLocked(
  const ACoordinator: TLWPTProducerLeaseCoordinator);
var
  Abandoned: string;
  Child: TProcess;
  Lease: TLWPTProducerLease;
begin
  { A producer that opened a guard just before the key was detached must
    end up holding the guard at the key's path; otherwise a second producer
    acquires the same key. }
  Lease := ACoordinator.TryAcquire(TEST_KEY, 'first producer');
  Expect<Boolean>(Assigned(Lease)).ToBe(True);
  FreeAndNil(Lease);
  ArmHooks(ExtractFileDir(StatePath(TEST_KEY)));
  Abandoned := FScratch + '/second-abandoned';
  ProtectedOpenBeforeProtectionTestHook := ReplaceKeyAfterOpen;
  try
    Lease := ACoordinator.TryAcquire(TEST_KEY, 'producer across replacement');
    ProtectedOpenBeforeProtectionTestHook := nil;
    Expect<Boolean>(HookFired).ToBe(True);
    Expect<Boolean>(Assigned(Lease)).ToBe(True);
    Child := StartChild('abandon', TEST_KEY, Abandoned,
      FScratch + '/unused-release');
    try
      Expect<Integer>(FinishChild(Child, CHILD_COMPLETION_TIMEOUT_MILLISECONDS,
        'second producer')).ToBe(0);
      Expect<Boolean>(WaitForFile(Abandoned)).ToBe(True);
    finally
      Child.Free;
    end;
  finally
    ProtectedOpenBeforeProtectionTestHook := nil;
    Lease.Free;
  end;
end;

procedure TProducerLeaseContract.TestProducerLocksReplacedGuard;
var
  Coordinator: TLWPTProducerLeaseCoordinator;
begin
  Coordinator := TLWPTProducerLeaseCoordinator.Create(FLeaseRoot);
  try
    ExpectReplacedGuardIsLocked(Coordinator);
  finally
    Coordinator.Free;
  end;
end;

procedure TProducerLeaseContract.TestRegistryProducerLocksReplacedGuard;
var
  Coordinator: TLWPTProducerLeaseCoordinator;
  RegistryRoot: string;
begin
  RegistryRoot := FScratch + '/registry';
  EnsureScratchDirectories(RegistryRoot);
  Coordinator := RegistryLeaseCoordinator(RegistryRoot);
  try
    FLeaseRoot := RegistryRoot + '/locks';
    ExpectReplacedGuardIsLocked(Coordinator);
  finally
    Coordinator.Free;
  end;
end;

procedure TProducerLeaseContract.TestRepairLeavesRemovalInProgress;
var
  Acquired, Cache, KeyRoot, ReleasePath, Removing: string;
  Child: TProcess;
  Live, Reclaimed: Integer;
begin
  { A remover holds the guard of the directory it detached. }
  Cache := FScratch + '/cache';
  FLeaseRoot := ProducerLeaseRoot(Cache);
  KeyRoot := CacheKeyRoot(Cache, TEST_KEY);
  Removing := KeyRoot + '.repair-' + StringOfChar('a', 64);
  Acquired := FScratch + '/remover-acquired';
  ReleasePath := FScratch + '/remover-release';
  Child := StartChild('hold', TEST_KEY, Acquired, ReleasePath);
  try
    Expect<Boolean>(WaitForFile(Acquired)).ToBe(True);
    Expect<Boolean>(RenameFile(KeyRoot, Removing)).ToBe(True);
    Reclaimed := RepairProducerLeases(Cache, Live);
    Expect<Integer>(Reclaimed).ToBe(0);
    Expect<Boolean>(FileExists(Removing + '/state')).ToBe(True);
    Expect<Boolean>(FileExists(Removing + '/owner.guard')).ToBe(True);
    WriteTextFile(ReleasePath, 'release');
    Expect<Integer>(FinishChild(Child, CHILD_COMPLETION_TIMEOUT_MILLISECONDS,
      'removing process')).ToBe(0);
  finally
    if not FileExists(ReleasePath) then WriteTextFile(ReleasePath, 'release');
    Child.Free;
  end;
end;

procedure TProducerLeaseContract.AgeDirectory(const APath: string);
var
  Stamp: utimbuf;
begin
  Stamp.actime := FpTime - 3 * SecsPerDay;
  Stamp.modtime := Stamp.actime;
  Expect<Integer>(FpUtime(PChar(APath), @Stamp)).ToBe(0);
end;

procedure TProducerLeaseContract.TestRepairReclaimsOldGuardlessContent;
var
  Cache, Leftover: string;
  Live, Reclaimed: Integer;
begin
  { Older versions could stop after deleting the guard but not the rest. }
  Cache := FScratch + '/cache';
  Leftover := CacheKeyRoot(Cache, TEST_KEY) + '.repair-' + StringOfChar('c', 64);
  WriteTextFile(Leftover + '/state', 'abandoned');
  AgeDirectory(Leftover);
  Reclaimed := RepairProducerLeases(Cache, Live);
  Expect<Integer>(Reclaimed).ToBe(1);
  Expect<Boolean>(DirectoryExists(Leftover)).ToBe(False);
end;

procedure TProducerLeaseContract.TestRepairLeavesOldKeyOlderVersionIsRemoving;
var
  Cache, Removing: string;
  Live, Reclaimed: Integer;
begin
  { Renaming a key keeps the age of its directory, so a key that was idle for
    days still looks old while it is listed. Deleting its guard makes it
    recent. }
  Cache := FScratch + '/cache';
  Removing := CacheKeyRoot(Cache, TEST_KEY) + '.repair-' + StringOfChar('b', 64);
  WriteTextFile(Removing + '/owner.guard', '');
  WriteTextFile(Removing + '/state', 'being removed');
  AgeDirectory(Removing);
  ArmHooks(Removing);
  ProducerGuardOpenTestHook := DeleteGuardBeforeOpen;
  try
    Reclaimed := RepairProducerLeases(Cache, Live);
  finally
    ProducerGuardOpenTestHook := nil;
  end;
  Expect<Boolean>(HookFired).ToBe(True);
  Expect<Integer>(Reclaimed).ToBe(0);
  Expect<Boolean>(FileExists(Removing + '/state')).ToBe(True);
  Expect<Boolean>(FileExists(Removing + '/owner.guard')).ToBe(False);
end;

procedure TProducerLeaseContract.TestRepairReclaimsKeyWithLinkedGuard;
var
  Cache, KeyRoot, Outside: string;
  Live, Reclaimed: Integer;
begin
  Cache := FScratch + '/cache';
  KeyRoot := CacheKeyRoot(Cache, TEST_KEY);
  Outside := FScratch + '/outside-guard';
  WriteTextFile(KeyRoot + '/state', 'damaged');
  WriteTextFile(Outside, 'must survive');
  if FpSymlink(PChar(Outside), PChar(KeyRoot + '/owner.guard')) <> 0 then
    raise Exception.Create('failed to create linked guard fixture');
  Reclaimed := RepairProducerLeases(Cache, Live);
  Expect<Integer>(Reclaimed).ToBe(1);
  Expect<Boolean>(DirectoryExists(KeyRoot)).ToBe(False);
  Expect<string>(Trim(ReadBinaryFile(Outside))).ToBe('must survive');
end;

{$ENDIF}

{$IFDEF UNIX}
procedure TProducerLeaseContract.TestRootSwapIsRejected;
var
  Coordinator: TLWPTProducerLeaseCoordinator;
  Lease: TLWPTProducerLease;
  OutsideRoot: string;
  Raised: Boolean;
begin
  ForceDirectories(FLeaseRoot);
  Coordinator := TLWPTProducerLeaseCoordinator.Create(FLeaseRoot);
  Lease := nil;
  try
    WipeDir(FLeaseRoot);
    OutsideRoot := FScratch + '/outside';
    ForceDirectories(OutsideRoot);
    if FpSymlink(PChar(OutsideRoot), PChar(FLeaseRoot)) <> 0 then
      raise Exception.Create('failed to create producer-root symlink fixture');
    Raised := False;
    try
      Lease := Coordinator.TryAcquire(TEST_KEY, 'root swap');
    except
      on ELWPTProducerLeaseError do Raised := True;
    end;
    Expect<Boolean>(Raised).ToBe(True);
    Expect<Boolean>(DirectoryExists(OutsideRoot + '/sha256')).ToBe(False);
  finally
    Lease.Free;
    Coordinator.Free;
  end;
end;
{$ENDIF}

{$IFDEF MSWINDOWS}
type
  TExitingHeartbeat = class(TLWPTHeartbeat)
  private
    FTerminating: THandle;
  protected
    procedure Execute; override;
    procedure DoTerminate; override;
  public
    constructor Create(const ATerminating: THandle);
  end;

constructor TExitingHeartbeat.Create(const ATerminating: THandle);
begin
  FTerminating := ATerminating;
  inherited Create(3, nil);
end;

procedure TExitingHeartbeat.Execute;
begin
  { Reach the RTL's exit path without waiting for a heartbeat interval. }
end;

procedure TExitingHeartbeat.DoTerminate;
begin
  { FPC has already set Finished. Keep the native thread alive briefly
    without touching the object after signalling the owner. }
  Windows.SetEvent(FTerminating);
  Sleep(250);
end;

procedure TProducerLeaseContract.TestHeartbeatJoinsBeforeFree;
var
  Heartbeat: TExitingHeartbeat;
  Terminating, NativeThread: THandle;
  ExitedAtFree: Boolean;
begin
  Terminating := Windows.CreateEvent(nil, True, False, nil);
  if Terminating = 0 then RaiseLastOSError;
  NativeThread := 0;
  try
    Heartbeat := TExitingHeartbeat.Create(Terminating);
    try
      if not Windows.DuplicateHandle(Windows.GetCurrentProcess, Heartbeat.Handle,
        Windows.GetCurrentProcess, @NativeThread, 0, False,
        Windows.DUPLICATE_SAME_ACCESS) then RaiseLastOSError;
      Expect<Boolean>(Windows.WaitForSingleObject(Terminating,
        WAIT_TIMEOUT_MILLISECONDS) = Windows.WAIT_OBJECT_0).ToBe(True);
      Expect<Boolean>(Heartbeat.Finished).ToBe(True);
    finally
      Heartbeat.Free;
    end;
    ExitedAtFree := Windows.WaitForSingleObject(NativeThread, 0) =
      Windows.WAIT_OBJECT_0;
    Expect<Boolean>(ExitedAtFree).ToBe(True);
  finally
    if NativeThread <> 0 then
    begin
      Windows.WaitForSingleObject(NativeThread, WAIT_TIMEOUT_MILLISECONDS);
      Windows.CloseHandle(NativeThread);
    end;
    Windows.CloseHandle(Terminating);
  end;
end;
{$ENDIF}

procedure TProducerLeaseContract.SetupTests;
begin
  Test('one local producer owns an object key',
    TestOneLocalProducerOwnsAKey);
  Test('different object keys proceed independently',
    TestDifferentKeysProceedIndependently);
  Test('waiter abandonment preserves the producer',
    TestWaiterAbandonmentPreservesProducer);
  Test('released producer hands off to a waiter',
    TestReleasedProducerHandsOffToWaiter);
  Test('crashed producer is reclaimable',
    TestCrashedProducerIsReclaimable);
  Test('stale heartbeat does not displace a live owner',
    TestStaleHeartbeatDoesNotDisplaceLiveOwner);
  Test('repair leaves guardless content that may still have a remover',
    TestRepairLeavesRecentGuardlessContent);
  Test('repair reclaims removals that stopped part-way',
    TestRepairReclaimsAbandonedRemovals);
  Test('repair skips a key detached before its guard opens',
    TestRepairSkipsKeyDetachedBeforeGuardOpen);
  Test('a producer recreates a key detached before its guard opens',
    TestProducerRecreatesKeyDetachedBeforeGuardOpen);
  Test('repair skips a key recreated after its guard failed to open',
    TestRepairSkipsKeyRecreatedAfterFailedOpen);
  Test('a producer stops when its key keeps vanishing',
    TestProducerStopsWhenKeyKeepsVanishing);
  Test('retirement skips a key detached before its guard opens',
    TestRetireSkipsKeyDetachedBeforeGuardOpen);
  Test('retirement removes a released key and nothing stays behind',
    TestRetireRemovesReleasedKey);
  {$IFDEF UNIX}
  Test('repair leaves a removal in progress alone',
    TestRepairLeavesRemovalInProgress);
  Test('repair reclaims old content whose guard is gone',
    TestRepairReclaimsOldGuardlessContent);
  Test('repair leaves an old key that an older version is removing',
    TestRepairLeavesOldKeyOlderVersionIsRemoving);
  Test('repair reclaims a key whose guard is a link',
    TestRepairReclaimsKeyWithLinkedGuard);
  Test('repair skips a key replaced after its guard opened',
    TestRepairSkipsKeyReplacedAfterGuardOpen);
  Test('a producer locks the guard that replaced the one it opened',
    TestProducerLocksReplacedGuard);
  Test('a registry producer locks the guard that replaced the one it opened',
    TestRegistryProducerLocksReplacedGuard);
  Test('a producer root swapped to a link is rejected',
    TestRootSwapIsRejected);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Test('freeing the heartbeat joins its Windows thread',
    TestHeartbeatJoinsBeforeFree);
  {$ENDIF}
end;

begin
  if RunChildMode then Halt(0);
  TestRunnerProgram.AddSuite(TProducerLeaseContract.Create(
    'producer lease: local coalescing and recovery'));
  TestRunnerProgram.Run;
end.

{ LWPT.ProducerLease.Test — local cross-process producer coordination. }
program LWPT.ProducerLease.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  cthreads,
  {$ENDIF}
  Classes,
  Process,
  SysUtils,

  LWPT.Core,
  LWPT.ProducerLease,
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
    procedure TestRepairLeavesStateAnotherRepairIsRemoving;
    procedure TestRepairReclaimsAbandonedRemovals;
    procedure TestRepairSkipsKeyDetachedBeforeGuardOpen;
    procedure TestProducerRecreatesKeyDetachedBeforeGuardOpen;
    {$IFDEF UNIX}
    procedure TestRepairSkipsKeyReplacedAfterGuardOpen;
    procedure TestProducerLocksReplacedGuard;
    procedure TestRootSwapIsRejected;
    {$ENDIF}
  end;

var
  { The guard path a hook acts on once, and where it moves that key. }
  HookGuardPath, HookDetachTo: string;
  { A gated child producer's acquisition marker. }
  HookProducerAcquired: string;
  HookFired: Boolean;

function CacheKeyRoot(const ACacheRoot, AObjectKey: string): string;
var
  Digest: string;
begin
  Digest := SHA256Hex(BytesOf(AObjectKey));
  Result := ProducerLeaseRoot(ACacheRoot) + '/sha256/' + Copy(Digest, 1, 2)
    + '/' + Copy(Digest, 3, MaxInt);
end;

{ Another process detaches the key: it renames the whole key directory
  away, as a concurrent repair or retirement does. }
procedure DetachHookedKey;
begin
  HookFired := True;
  if not RenameFile(ExtractFileDir(HookGuardPath), HookDetachTo) then
    raise Exception.Create('failed to detach the hooked producer key');
end;

function WaitForMarker(const APath: string): Boolean; forward;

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

procedure DetachKeyBeforeOpen(const AGuardPath: string);
begin
  if HookFired or (AGuardPath <> HookGuardPath) then Exit;
  DetachHookedKey;
end;

{ After the guard is open: detach the key and let a new producer recreate
  it, so the open descriptor names a file that is no longer the key's guard. }
procedure ReplaceKeyAfterOpen(const APath: string);
begin
  if HookFired or (APath <> HookGuardPath) then Exit;
  DetachHookedKey;
  WriteTextFile(HookGuardPath, '');
  WriteTextFile(ExtractFileDir(HookGuardPath) + '/state', 'replacement');
end;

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

procedure TProducerLeaseContract.TestRepairLeavesStateAnotherRepairIsRemoving;
var
  Cache, Removing: string;
  Live, Reclaimed: Integer;
begin
  { A repair renames an abandoned key aside and then removes it. Once its
    guard is gone, a second repair must neither recreate a guard inside nor
    remove the directory under the first. }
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
  HookGuardPath := KeyRoot + '/owner.guard';
  HookDetachTo := FScratch + '/detached';
  HookFired := False;
  ProducerGuardBeforeOpenTestHook := DetachKeyBeforeOpen;
  try
    Reclaimed := RepairProducerLeases(Cache, Live);
  finally
    ProducerGuardBeforeOpenTestHook := nil;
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
  HookGuardPath := ExtractFileDir(StatePath(TEST_KEY)) + '/owner.guard';
  HookDetachTo := FScratch + '/detached';
  HookFired := False;
  Coordinator := TLWPTProducerLeaseCoordinator.Create(FLeaseRoot);
  Lease := nil;
  ProducerGuardBeforeOpenTestHook := DetachKeyBeforeOpen;
  try
    Lease := Coordinator.TryAcquire(TEST_KEY, 'producer after detach');
    ProducerGuardBeforeOpenTestHook := nil;
    Expect<Boolean>(HookFired).ToBe(True);
    Expect<Boolean>(Assigned(Lease)).ToBe(True);
    Expect<Boolean>(Coordinator.Snapshot(TEST_KEY, Snapshot)).ToBe(True);
    Expect<string>(Snapshot.Description).ToBe('producer after detach');
  finally
    ProducerGuardBeforeOpenTestHook := nil;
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
  HookGuardPath := KeyRoot + '/owner.guard';
  HookDetachTo := FScratch + '/detached';
  HookProducerAcquired := FScratch + '/replacement-acquired';
  HookFired := False;
  ReleasePath := FScratch + '/replacement-release';
  Child := TProcess.Create(nil);
  Coordinator := TLWPTProducerLeaseCoordinator.Create(ProducerLeaseRoot(Cache));
  try
    Child.Executable := ParamStr(0);
    Child.Parameters.Add(CHILD_SWITCH);
    Child.Parameters.Add(ProducerLeaseRoot(Cache));
    Child.Parameters.Add('gated');
    Child.Parameters.Add(TEST_KEY);
    Child.Parameters.Add(HookProducerAcquired);
    Child.Parameters.Add(ReleasePath);
    Child.Options := [poNoConsole];
    Child.Execute;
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

procedure TProducerLeaseContract.TestProducerLocksReplacedGuard;
var
  Abandoned, ReleasePath: string;
  Child: TProcess;
  Coordinator: TLWPTProducerLeaseCoordinator;
  Lease: TLWPTProducerLease;
begin
  { A producer that opened a guard just before the key was detached must
    end up holding the guard at the key's path; otherwise a second producer
    acquires the same key. }
  ForceDirectories(ExtractFileDir(StatePath(TEST_KEY)));
  WriteTextFile(ExtractFileDir(StatePath(TEST_KEY)) + '/owner.guard', '');
  HookGuardPath := ExtractFileDir(StatePath(TEST_KEY)) + '/owner.guard';
  HookDetachTo := FScratch + '/detached';
  HookFired := False;
  Abandoned := FScratch + '/second-abandoned';
  ReleasePath := FScratch + '/unused-release';
  Coordinator := TLWPTProducerLeaseCoordinator.Create(FLeaseRoot);
  Lease := nil;
  ProtectedOpenBeforeProtectionTestHook := ReplaceKeyAfterOpen;
  try
    Lease := Coordinator.TryAcquire(TEST_KEY, 'producer across replacement');
    ProtectedOpenBeforeProtectionTestHook := nil;
    Expect<Boolean>(HookFired).ToBe(True);
    Expect<Boolean>(Assigned(Lease)).ToBe(True);
    Child := StartChild('abandon', TEST_KEY, Abandoned, ReleasePath);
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
    Coordinator.Free;
  end;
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
  Test('repair leaves state another repair is removing',
    TestRepairLeavesStateAnotherRepairIsRemoving);
  Test('repair reclaims removals that stopped part-way',
    TestRepairReclaimsAbandonedRemovals);
  Test('repair skips a key detached before its guard opens',
    TestRepairSkipsKeyDetachedBeforeGuardOpen);
  Test('a producer recreates a key detached before its guard opens',
    TestProducerRecreatesKeyDetachedBeforeGuardOpen);
  {$IFDEF UNIX}
  Test('repair skips a key replaced after its guard opened',
    TestRepairSkipsKeyReplacedAfterGuardOpen);
  Test('a producer locks the guard that replaced the one it opened',
    TestProducerLocksReplacedGuard);
  Test('a producer root swapped to a link is rejected',
    TestRootSwapIsRejected);
  {$ENDIF}
end;

begin
  if RunChildMode then Halt(0);
  TestRunnerProgram.AddSuite(TProducerLeaseContract.Create(
    'producer lease: local coalescing and recovery'));
  TestRunnerProgram.Run;
end.

{ LWPT.ProducerLease — per-object local producer coordination.

  A lease holds an operating-system file lock for the producer lifetime and
  publishes heartbeat metadata only for diagnostics. The guard, rather than
  process identifiers or timestamps, is the liveness authority: a crashed
  process releases it automatically, while a healthy long-running producer
  cannot be displaced because a heartbeat write was delayed. Only a directory
  that an older version detached and left without a guard is judged by age. }
unit LWPT.ProducerLease;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,
  SysUtils,

  LWPT.Core;

const
  PRODUCER_LEASE_STALE_SECONDS_ENV = PROJECT_NAME
    + '_PRODUCER_LEASE_STALE_SECONDS';
  PRODUCER_LEASE_POLL_MILLISECONDS = 100;
  PRODUCER_LEASE_PROGRESS_MILLISECONDS = 5000;

type
  ELWPTProducerLeaseError = class(ELWPTError);

  TLWPTProducerLeaseSnapshot = record
    ObjectKey: string;
    Description: string;
    ProcessId: Integer;
    StartedAt: Int64;
    HeartbeatAt: Int64;
    HeartbeatStale: Boolean;
  end;

  { A data store can require its own handle-relative file operations while
    sharing the same advisory locking, ownership and heartbeat protocol. }
  ILWPTLeaseStorage = interface
    { AAbsent reports, from the failed open itself, that the key or its guard
      was gone. Looking at the path afterwards could find a key that another
      process has created again since. }
    function OpenGuard(const APath: string; const ACreateKey: Boolean;
      out AAbsent: Boolean): THandle;
    { Whether the open guard AHandle is still the file named APath. A key
      detached between the open and the lock leaves the lock on a guard that
      no longer names the key, so the lock proves nothing about the key. }
    function GuardNamesPath(const AHandle: THandle; const APath: string): Boolean;
    procedure WriteState(const APath, ATemporaryRoot: string; ALines: TStringList);
    procedure RemoveState(const APath: string);
    function Detach(const APath, AQuarantine: string): Boolean;
    procedure RemoveRetired(const APath: string);
  end;

  TLWPTProducerLease = class
  private
    FDescription: string;
    FGuard: TObject;
    FHeartbeat: TThread;
    FKeyDigest: string;
    FObjectKey: string;
    FRoot: string;
    FStorage: ILWPTLeaseStorage;
    FStartedAt: Int64;
    FToken: string;
    FClosed: Boolean;
    FCriticalSection: TRTLCriticalSection;
    FCriticalSectionReady: Boolean;
    function IsClosed: Boolean;
    procedure TouchHeartbeat;
    procedure WriteState(const AHeartbeatAt: Int64);
  public
    destructor Destroy; override;
    property Description: string read FDescription;
    property ObjectKey: string read FObjectKey;
  end;

  TLWPTProducerLeaseCoordinator = class
  private
    FRoot: string;
    FStorage: ILWPTLeaseStorage;
    function KeyDigest(const AObjectKey: string): string;
    function KeyRoot(const AKeyDigest: string): string;
  public
    constructor Create(const ARoot: string; const AStorage: ILWPTLeaseStorage = nil);
    function TryAcquireGuard(const AObjectKey: string): TObject;
    function TryAcquire(const AObjectKey,
      ADescription: string): TLWPTProducerLease;
    function Snapshot(const AObjectKey: string;
      out ASnapshot: TLWPTProducerLeaseSnapshot): Boolean;
    { Removes the state of a key whose producer is gone, for single-use keys
      that no later producer will name again. Returns False, leaving the key
      untouched, while any producer holds it. }
    function TryRetireKey(const AObjectKey: string): Boolean;
    property Root: string read FRoot;
  end;

function ProducerLeaseRoot(const ACacheRoot: string): string;
function RepairProducerLeases(const ACacheRoot: string;
  out ALivePreserved: Integer): Integer;

{$IFDEF OBJECTSTORE_TESTING}
type
  TLWPTProducerGuardTestStage = (gtsBeforeOpen, gtsAfterFailedOpen);
  TLWPTProducerGuardTestHook = procedure(const AGuardPath: string;
    const AStage: TLWPTProducerGuardTestStage);

var
  { Test-only: runs in the path storage immediately before a guard file is
    opened, after any key directory is created, and again once an open has
    failed, so a test can detach or recreate the key at exactly that point.
    Production code must leave it nil. }
  ProducerGuardOpenTestHook: TLWPTProducerGuardTestHook;
{$ENDIF}

implementation

uses
  DateUtils,
  LWPT.Heartbeat,
  {$IFDEF UNIX}
  BaseUnix,
  Unix
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Windows
  {$ENDIF};

const
  PRODUCER_LEASE_NAMESPACE = 'producer-leases';
  GUARD_FILE = 'owner.guard';
  STATE_FILE = 'state';
  STATE_SCHEMA = 1;
  STATE_MAX_BYTES = 64 * 1024;
  DEFAULT_STALE_SECONDS = 30;
  { A key is a hexadecimal digest: a prefix directory, then a directory
    named by the rest. }
  KEY_PREFIX_LENGTH = 2;
  KEY_NAME_LENGTH = 2 * SizeOf(TSHA256Digest) - KEY_PREFIX_LENGTH;
  { Each further attempt follows a detach by another process. }
  MAX_GUARD_ATTEMPTS = 8;
  { How long a detached directory without a guard must be unchanged before
    its remaining content counts as abandoned. }
  ABANDONED_REMOVAL_DAYS = 1;
  {$IFDEF UNIX}
  {$IFDEF LINUX}
  F_WRLCK_LWPT = 1;
  F_UNLCK_LWPT = 2;
  {$ELSE}
  F_WRLCK_LWPT = F_WRLCK;
  F_UNLCK_LWPT = F_UNLCK;
  {$ENDIF}
  {$ENDIF}

type
  {$IFDEF UNIX}
  {$IFDEF LINUX}
  TLWPTFlock = BaseUnix.FLock;
  {$ELSE}
  TLWPTFlock = TFlock;
  {$ENDIF}
  {$ENDIF}

  TPathLeaseStorage = class(TInterfacedObject, ILWPTLeaseStorage)
  private
    { Open guards without creating them: inside the directory of a key that
      is being removed, a created guard would keep its remover from deleting
      the directory. }
    FExistingGuardsOnly: Boolean;
  public
    constructor CreateForExistingGuards;
    function OpenGuard(const APath: string; const ACreateKey: Boolean;
      out AAbsent: Boolean): THandle;
    function GuardNamesPath(const AHandle: THandle; const APath: string): Boolean;
    procedure WriteState(const APath, ATemporaryRoot: string; ALines: TStringList);
    procedure RemoveState(const APath: string);
    function Detach(const APath, AQuarantine: string): Boolean;
    procedure RemoveRetired(const APath: string);
  end;

  TLWPTGuardOutcome = (goAcquired, goHeld, goAbsent);

  TLWPTProducerGuard = class
  private
    FPath: string;
    FRegistered: Boolean;
    {$IFDEF UNIX}
    FDescriptor: LongInt;
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    FHandle: THandle;
    {$ENDIF}
    function Open(const AStorage: ILWPTLeaseStorage;
      const ACreateKey: Boolean; out AAbsent: Boolean): Boolean;
    function Lock: Boolean;
    function Handle: THandle;
    procedure Close;
  public
    { goHeld: another owner holds the guard. goAbsent: the key or its guard
      is gone, or was detached between the open and the lock. With ACreateKey
      a detached key is created again, so the outcome is never goAbsent. }
    class function Acquire(const APath: string;
      out AGuard: TLWPTProducerGuard; const AStorage: ILWPTLeaseStorage;
      const ACreateKey: Boolean): TLWPTGuardOutcome;
    class function TryCreate(const APath: string;
      out AGuard: TLWPTProducerGuard; const AStorage: ILWPTLeaseStorage;
      const ACreateKey: Boolean = True): Boolean;
    destructor Destroy; override;
  end;

var
  LocalGuardCriticalSection: TRTLCriticalSection;
  LocalGuardPaths: TStringList;
  TokenCounter: LongInt = 0;

function NowMilliseconds: Int64;
var
  Current: TDateTime;
begin
  Current := Now;
  Result := DateTimeToUnix(Current, False) * 1000
    + MilliSecondOfTheSecond(Current);
end;

function StaleSeconds: Integer;
var
  Raw: string;
begin
  Raw := Trim(SysUtils.GetEnvironmentVariable(
    PRODUCER_LEASE_STALE_SECONDS_ENV));
  if Raw = '' then Exit(DEFAULT_STALE_SECONDS);
  Result := StrToIntDef(Raw, 0);
  if Result < 3 then
    raise ELWPTProducerLeaseError.CreateFmt(
      '%s must be at least 3 seconds, got "%s"',
      [PRODUCER_LEASE_STALE_SECONDS_ENV, Raw]);
end;

function EnsureDirectory(const APath: string): Boolean;
var
  Attempt, Index, MaxAttempts: Integer;
begin
  MaxAttempts := 2;
  for Index := 1 to Length(APath) do
    if IsPathDelimiter(APath, Index) then Inc(MaxAttempts);
  for Attempt := 1 to MaxAttempts do
    if ForceDirectories(APath) or DirectoryExists(APath) then Exit(True);
  Result := False;
end;

function SanitizeDescription(const AValue: string): string;
begin
  Result := StringReplace(AValue, #13, ' ', [rfReplaceAll]);
  Result := StringReplace(Result, #10, ' ', [rfReplaceAll]);
  Result := StringReplace(Result, #9, ' ', [rfReplaceAll]);
end;

function NewToken(const AKeyDigest: string): string;
var
  Sequence: LongInt;
begin
  Sequence := InterlockedIncrement(TokenCounter);
  Result := SHA256Hex(BytesOf(AKeyDigest + ':' + IntToStr(GetProcessID)
    + ':' + IntToStr(NowMilliseconds) + ':' + IntToStr(Sequence)));
end;

function RegisterLocalGuard(const APath: string): Boolean;
begin
  EnterCriticalSection(LocalGuardCriticalSection);
  try
    Result := LocalGuardPaths.IndexOf(APath) < 0;
    if Result then LocalGuardPaths.Add(APath);
  finally
    LeaveCriticalSection(LocalGuardCriticalSection);
  end;
end;

procedure UnregisterLocalGuard(const APath: string);
var
  Index: Integer;
begin
  EnterCriticalSection(LocalGuardCriticalSection);
  try
    Index := LocalGuardPaths.IndexOf(APath);
    if Index >= 0 then LocalGuardPaths.Delete(Index);
  finally
    LeaveCriticalSection(LocalGuardCriticalSection);
  end;
end;

{$IFDEF UNIX}
function AcquireDescriptorLock(const ADescriptor: LongInt;
  const APath: string): Boolean;
var
  ErrorCode: Integer;
  LockSpec: TLWPTFlock;
begin
  FillChar(LockSpec, SizeOf(LockSpec), 0);
  LockSpec.l_type := F_WRLCK_LWPT;
  LockSpec.l_whence := SEEK_SET;
  LockSpec.l_start := 0;
  LockSpec.l_len := 1;
  if FpFcntl(ADescriptor, F_SetLk, LockSpec) = 0 then Exit(True);
  ErrorCode := FpGetErrNo;
  if ErrorCode in [ESysEACCES, ESysEAGAIN] then Exit(False);
  raise ELWPTProducerLeaseError.CreateFmt(
    'failed to acquire producer guard at %s (system error %d)',
    [APath, ErrorCode]);
end;

procedure ReleaseDescriptorLock(const ADescriptor: LongInt);
var
  LockSpec: TLWPTFlock;
begin
  FillChar(LockSpec, SizeOf(LockSpec), 0);
  LockSpec.l_type := F_UNLCK_LWPT;
  LockSpec.l_whence := SEEK_SET;
  LockSpec.l_start := 0;
  LockSpec.l_len := 1;
  FpFcntl(ADescriptor, F_SetLk, LockSpec);
end;
{$ENDIF}

function TLWPTProducerGuard.Open(const AStorage: ILWPTLeaseStorage;
  const ACreateKey: Boolean; out AAbsent: Boolean): Boolean;
begin
  {$IFDEF UNIX}
  FDescriptor := AStorage.OpenGuard(FPath, ACreateKey, AAbsent);
  Result := FDescriptor >= 0;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  FHandle := AStorage.OpenGuard(FPath, ACreateKey, AAbsent);
  Result := FHandle <> THandle(INVALID_HANDLE_VALUE);
  {$ENDIF}
end;

function TLWPTProducerGuard.Lock: Boolean;
{$IFDEF MSWINDOWS}
var
  ErrorCode: DWORD;
  Overlapped: TOverlapped;
{$ENDIF}
begin
  {$IFDEF UNIX}
  Result := AcquireDescriptorLock(FDescriptor, FPath);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  FillChar(Overlapped, SizeOf(Overlapped), 0);
  Result := LockFileEx(FHandle,
    LOCKFILE_EXCLUSIVE_LOCK or LOCKFILE_FAIL_IMMEDIATELY,
    0, 1, 0, Overlapped);
  if Result then Exit;
  ErrorCode := GetLastError;
  if ErrorCode <> ERROR_LOCK_VIOLATION then
    raise ELWPTProducerLeaseError.CreateFmt(
      'failed to acquire producer guard at %s (system error %d)',
      [FPath, ErrorCode]);
  {$ENDIF}
end;

function TLWPTProducerGuard.Handle: THandle;
begin
  {$IFDEF UNIX}
  Result := THandle(FDescriptor);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Result := FHandle;
  {$ENDIF}
end;

procedure TLWPTProducerGuard.Close;
{$IFDEF MSWINDOWS}
var
  Overlapped: TOverlapped;
{$ENDIF}
begin
  {$IFDEF UNIX}
  if FDescriptor >= 0 then
  begin
    ReleaseDescriptorLock(FDescriptor);
    FpClose(FDescriptor);
    FDescriptor := -1;
  end;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  if FHandle <> THandle(INVALID_HANDLE_VALUE) then
  begin
    FillChar(Overlapped, SizeOf(Overlapped), 0);
    UnlockFileEx(FHandle, 0, 1, 0, Overlapped);
    CloseHandle(FHandle);
    FHandle := THandle(INVALID_HANDLE_VALUE);
  end;
  {$ENDIF}
end;

class function TLWPTProducerGuard.Acquire(const APath: string;
  out AGuard: TLWPTProducerGuard; const AStorage: ILWPTLeaseStorage;
  const ACreateKey: Boolean): TLWPTGuardOutcome;
var
  Absent: Boolean;
  Attempt: Integer;
begin
  Result := goHeld;
  AGuard := nil;
  if not RegisterLocalGuard(APath) then Exit;
  AGuard := TLWPTProducerGuard.Create;
  AGuard.FPath := APath;
  AGuard.FRegistered := True;
  {$IFDEF UNIX}
  AGuard.FDescriptor := -1;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  AGuard.FHandle := THandle(INVALID_HANDLE_VALUE);
  {$ENDIF}
  try
    Attempt := 0;
    repeat
      Inc(Attempt);
      if Attempt > MAX_GUARD_ATTEMPTS then
        raise ELWPTProducerLeaseError.CreateFmt(
          'producer key at %s was gone again on each of %d attempts',
          [ExtractFileDir(APath), MAX_GUARD_ATTEMPTS]);
      if not AGuard.Open(AStorage, ACreateKey, Absent) then
      begin
        if not Absent then
          raise ELWPTProducerLeaseError.CreateFmt(
            'failed to open producer guard at %s', [APath]);
        Result := goAbsent;
        Continue;
      end;
      if not AGuard.Lock then
      begin
        Result := goHeld;
        Break;
      end;
      if AStorage.GuardNamesPath(AGuard.Handle, APath) then Exit(goAcquired);
      AGuard.Close;
      Result := goAbsent;
    until not ACreateKey;
  except
    FreeAndNil(AGuard);
    raise;
  end;
  FreeAndNil(AGuard);
end;

class function TLWPTProducerGuard.TryCreate(const APath: string;
  out AGuard: TLWPTProducerGuard; const AStorage: ILWPTLeaseStorage;
  const ACreateKey: Boolean): Boolean;
begin
  Result := Acquire(APath, AGuard, AStorage, ACreateKey) = goAcquired;
end;

destructor TLWPTProducerGuard.Destroy;
begin
  Close;
  if FRegistered then UnregisterLocalGuard(FPath);
  FRegistered := False;
  inherited Destroy;
end;

function ProducerLeaseRoot(const ACacheRoot: string): string;
begin
  Result := IncludeTrailingPathDelimiter(ACacheRoot)
    + PRODUCER_LEASE_NAMESPACE;
end;

function TryDetachAbandonedKey(const AKeyRootPath, AQuarantinePath: string;
  var AGuard: TLWPTProducerGuard; const AStorage: ILWPTLeaseStorage): Boolean;
{$IFDEF MSWINDOWS}
const
  MAX_RENAME_ATTEMPTS = 2;
var
  Attempt: Integer;
{$ENDIF}
begin
  {$IFDEF UNIX}
  Result := AStorage.Detach(AKeyRootPath, AQuarantinePath);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  { Windows refuses to rename a directory while its locked guard child is
    open. Releasing the guard is still race-safe: a producer that acquires it
    first keeps the directory rename from succeeding; a successful rename
    atomically detaches the old key before a producer can recreate its path. }
  AGuard.Free;
  AGuard := nil;
  for Attempt := 1 to MAX_RENAME_ATTEMPTS do
  begin
    if AStorage.Detach(AKeyRootPath, AQuarantinePath) then Exit(True);
    if not TLWPTProducerGuard.TryCreate(
         IncludeTrailingPathDelimiter(AKeyRootPath) + GUARD_FILE,
         AGuard, AStorage, False) then Exit(False);
    if Attempt < MAX_RENAME_ATTEMPTS then
    begin
      AGuard.Free;
      AGuard := nil;
    end;
  end;
  Result := False;
  {$ENDIF}
end;

function IsLeaseKeyName(const AName: string): Boolean;
var
  Index: Integer;
begin
  Result := Length(AName) = KEY_NAME_LENGTH;
  if not Result then Exit;
  for Index := 1 to Length(AName) do
    if not (AName[Index] in ['0'..'9', 'a'..'f']) then Exit(False);
end;

{ Removes everything in a detached key directory except its guard. While
  the guard remains, its lock tells other processes the directory is being
  removed; RemoveLeaseShell deletes it last. }
procedure RemoveLeaseContents(const APath: string);
var
  Entries: TLWPTDirectoryEntries;
  Full: string;
  Index: Integer;
begin
  Entries := ListDirectoryEntries(APath, '*', faAnyFile or faSymLink);
  for Index := 0 to High(Entries) do
  begin
    Full := IncludeTrailingPathDelimiter(APath) + Entries[Index].Name;
    { WipeDir removes a directory link without following it. }
    if (Entries[Index].Attr and faDirectory) <> 0 then
      WipeDir(Full)
    else if Entries[Index].Name = GUARD_FILE then
      Continue
    else if not LongPathDeleteFile(Full) then
      raise ELWPTProducerLeaseError.CreateFmt(
        'failed to remove isolated producer state at %s', [Full]);
  end;
end;

{ Deletes the guard and then the emptied directory. Another repair may be
  reclaiming the same directory, and an older version may put a guard back
  into it, so either step can fail. No state is left by then, and the next
  repair reclaims what stays. }
procedure RemoveLeaseShell(const APath: string);
begin
  LongPathDeleteFile(IncludeTrailingPathDelimiter(APath) + GUARD_FILE);
  LongPathRemoveDir(APath);
end;

{ Removes a detached directory under its guard. On Windows the detach
  released the guard, so AGuard is nil and the removal takes it again first;
  False means another repair is already removing the directory. }
function RemoveDetachedLease(const APath: string;
  var AGuard: TLWPTProducerGuard): Boolean;
var
  Existing: ILWPTLeaseStorage;
begin
  if AGuard = nil then
  begin
    Existing := TPathLeaseStorage.CreateForExistingGuards;
    if TLWPTProducerGuard.Acquire(IncludeTrailingPathDelimiter(APath)
         + GUARD_FILE, AGuard, Existing, False) <> goAcquired then Exit(False);
  end;
  try
    RemoveLeaseContents(APath);
  finally
    FreeAndNil(AGuard);
  end;
  RemoveLeaseShell(APath);
  Result := True;
end;

function UnchangedSinceAbandoned(const APath: string): Boolean;
var
  Search: TSearchRec;
begin
  Result := False;
  if SysUtils.FindFirst(APath, faAnyFile, Search) <> 0 then Exit;
  Result := Now - Search.TimeStamp >= ABANDONED_REMOVAL_DAYS;
  SysUtils.FindClose(Search);
end;

{ Reclaims a directory that is not a key: what a repair or retirement
  detached and has not finished removing. Its remover holds the guard until
  only the guard is left, so a held guard means the removal is in progress
  and a missing one means the directory is empty or about to be. Older
  versions delete in listing order, so theirs can lose the guard before the
  rest. Deleting the guard changed the directory, so its age, read only once
  the guard is known to be missing, tells a removal in progress from one that
  stopped: the content of an unchanged directory is reclaimed under a new
  guard. }
function ReclaimDetachedLease(const APath: string;
  const AStorage: ILWPTLeaseStorage): Boolean;
var
  Existing: ILWPTLeaseStorage;
  Guard: TLWPTProducerGuard;
  GuardPath: string;
  Outcome: TLWPTGuardOutcome;
begin
  Existing := TPathLeaseStorage.CreateForExistingGuards;
  GuardPath := IncludeTrailingPathDelimiter(APath) + GUARD_FILE;
  Guard := nil;
  Outcome := TLWPTProducerGuard.Acquire(GuardPath, Guard, Existing, False);
  if Outcome = goAbsent then
  begin
    if LongPathRemoveDir(APath) then Exit(True);
    if not UnchangedSinceAbandoned(APath) then Exit(False);
    Outcome := TLWPTProducerGuard.Acquire(GuardPath, Guard, AStorage, False);
  end;
  if Outcome <> goAcquired then Exit(False);
  Result := RemoveDetachedLease(APath, Guard);
end;

function RepairProducerLeases(const ACacheRoot: string;
  out ALivePreserved: Integer): Integer;
var
  Guard: TLWPTProducerGuard;
  KeyRootPath, LeaseNamespaceRoot, LeaseRoot, PrefixPath,
    QuarantinePath: string;
  PrefixSearch, KeySearch: TSearchRec;
  Storage: ILWPTLeaseStorage;
begin
  Storage := TPathLeaseStorage.Create;
  Result := 0;
  ALivePreserved := 0;
  LeaseNamespaceRoot := ProducerLeaseRoot(ACacheRoot);
  if IsDirSymlinkOrJunction(LeaseNamespaceRoot) then
  begin
    WipeDir(LeaseNamespaceRoot);
    Inc(Result);
    Exit;
  end;
  if FileExists(LeaseNamespaceRoot) then
  begin
    if not SysUtils.DeleteFile(LeaseNamespaceRoot) then
      raise ELWPTProducerLeaseError.CreateFmt(
        'failed to remove invalid producer lease namespace at %s',
        [LeaseNamespaceRoot]);
    Inc(Result);
    Exit;
  end;
  LeaseRoot := IncludeTrailingPathDelimiter(LeaseNamespaceRoot)
    + 'sha256';
  if IsDirSymlinkOrJunction(LeaseRoot) then
  begin
    WipeDir(LeaseRoot);
    Inc(Result);
    Exit;
  end;
  if FileExists(LeaseRoot) then
  begin
    if not SysUtils.DeleteFile(LeaseRoot) then
      raise ELWPTProducerLeaseError.CreateFmt(
        'failed to remove invalid producer lease root at %s', [LeaseRoot]);
    Inc(Result);
    Exit;
  end;
  if FindFirst(IncludeTrailingPathDelimiter(LeaseRoot) + '*',
       faAnyFile or faSymLink,
       PrefixSearch) <> 0 then Exit;
  try
    repeat
      if (PrefixSearch.Name = '.') or (PrefixSearch.Name = '..') then Continue;
      if ((PrefixSearch.Attr and faSymLink) <> 0)
         or IsDirSymlinkOrJunction(IncludeTrailingPathDelimiter(LeaseRoot)
           + PrefixSearch.Name) then
      begin
        WipeDir(IncludeTrailingPathDelimiter(LeaseRoot) + PrefixSearch.Name);
        Inc(Result);
        Continue;
      end;
      if (PrefixSearch.Attr and faDirectory) = 0 then Continue;
      PrefixPath := IncludeTrailingPathDelimiter(LeaseRoot)
        + PrefixSearch.Name;
      if FindFirst(IncludeTrailingPathDelimiter(PrefixPath) + '*',
           faAnyFile or faSymLink, KeySearch) <> 0 then Continue;
      try
        repeat
          if (KeySearch.Name = '.') or (KeySearch.Name = '..') then Continue;
          if ((KeySearch.Attr and faSymLink) <> 0)
             or IsDirSymlinkOrJunction(
               IncludeTrailingPathDelimiter(PrefixPath) + KeySearch.Name) then
          begin
            WipeDir(IncludeTrailingPathDelimiter(PrefixPath) + KeySearch.Name);
            Inc(Result);
            Continue;
          end;
          if (KeySearch.Attr and faDirectory) = 0 then Continue;
          KeyRootPath := IncludeTrailingPathDelimiter(PrefixPath)
            + KeySearch.Name;
          if not IsLeaseKeyName(KeySearch.Name) then
          begin
            if ReclaimDetachedLease(KeyRootPath, Storage) then Inc(Result);
            Continue;
          end;
          Guard := nil;
          case TLWPTProducerGuard.Acquire(
                 IncludeTrailingPathDelimiter(KeyRootPath) + GUARD_FILE,
                 Guard, Storage, False) of
            goHeld:
              begin
                Inc(ALivePreserved);
                Continue;
              end;
            { Another process detached the key after it was listed. }
            goAbsent: Continue;
          end;
          try
            QuarantinePath := KeyRootPath + '.repair-'
              + NewToken(KeySearch.Name);
            if not TryDetachAbandonedKey(KeyRootPath, QuarantinePath,
                 Guard, Storage) then
            begin
              if Guard = nil then
              begin
                Inc(ALivePreserved);
                Continue;
              end;
              raise ELWPTProducerLeaseError.CreateFmt(
                'failed to isolate abandoned producer state at %s',
                [KeyRootPath]);
            end;
            if IsDirSymlinkOrJunction(QuarantinePath) then
              WipeDir(QuarantinePath)
            else if DirectoryExists(QuarantinePath) then
            begin
              if not RemoveDetachedLease(QuarantinePath, Guard) then Continue;
            end
            else if FileExists(QuarantinePath)
               and not SysUtils.DeleteFile(QuarantinePath) then
              raise ELWPTProducerLeaseError.CreateFmt(
                'failed to remove isolated producer state at %s',
                [QuarantinePath]);
            Inc(Result);
          finally
            Guard.Free;
          end;
        until FindNext(KeySearch) <> 0;
      finally
        SysUtils.FindClose(KeySearch);
      end;
    until FindNext(PrefixSearch) <> 0;
  finally
    SysUtils.FindClose(PrefixSearch);
  end;
end;

constructor TLWPTProducerLeaseCoordinator.Create(const ARoot: string;
  const AStorage: ILWPTLeaseStorage);
begin
  inherited Create;
  if ARoot = '' then
    raise ELWPTProducerLeaseError.Create(
      'producer-lease root cannot be empty');
  if Assigned(AStorage) then FStorage := AStorage
  else FStorage := TPathLeaseStorage.Create;
  FRoot := ExcludeTrailingPathDelimiter(ExpandFileName(ARoot));
  if IsDirSymlinkOrJunction(FRoot) then
    raise ELWPTProducerLeaseError.Create(
      'producer-lease namespace root must not be a link');
end;

function TLWPTProducerLeaseCoordinator.KeyDigest(
  const AObjectKey: string): string;
begin
  if AObjectKey = '' then
    raise ELWPTProducerLeaseError.Create(
      'producer object key cannot be empty');
  Result := SHA256Hex(BytesOf(AObjectKey));
end;

function TLWPTProducerLeaseCoordinator.KeyRoot(
  const AKeyDigest: string): string;
begin
  Result := IncludeTrailingPathDelimiter(FRoot) + 'sha256/'
    + Copy(AKeyDigest, 1, KEY_PREFIX_LENGTH) + '/'
    + Copy(AKeyDigest, KEY_PREFIX_LENGTH + 1, MaxInt);
end;

procedure EnsureLeaseDirectory(const AKeyDirectory: string);
var
  PrefixDirectory, SHA256Directory, Root: string;
begin
  PrefixDirectory := ExtractFileDir(AKeyDirectory);
  SHA256Directory := ExtractFileDir(PrefixDirectory);
  Root := ExtractFileDir(SHA256Directory);
  if IsDirSymlinkOrJunction(Root)
     or IsDirSymlinkOrJunction(SHA256Directory)
     or IsDirSymlinkOrJunction(PrefixDirectory)
     or IsDirSymlinkOrJunction(AKeyDirectory) then
    raise ELWPTProducerLeaseError.Create(
      'producer-lease state must not traverse a link');
  if not EnsureDirectory(AKeyDirectory) then
    raise ELWPTProducerLeaseError.CreateFmt(
      'failed to create producer-lease directory at %s', [AKeyDirectory]);
  if IsDirSymlinkOrJunction(Root)
     or IsDirSymlinkOrJunction(SHA256Directory)
     or IsDirSymlinkOrJunction(PrefixDirectory)
     or IsDirSymlinkOrJunction(AKeyDirectory) then
    raise ELWPTProducerLeaseError.Create(
      'producer-lease state became a link');
end;

constructor TPathLeaseStorage.CreateForExistingGuards;
begin
  inherited Create;
  FExistingGuardsOnly := True;
end;

function TPathLeaseStorage.OpenGuard(const APath: string;
  const ACreateKey: Boolean; out AAbsent: Boolean): THandle;
{$IFDEF MSWINDOWS}
var
  Disposition, ErrorCode: DWORD;
{$ENDIF}
begin
  AAbsent := False;
  if ACreateKey then EnsureLeaseDirectory(ExtractFileDir(APath));
  {$IFDEF OBJECTSTORE_TESTING}
  if Assigned(ProducerGuardOpenTestHook) then
    ProducerGuardOpenTestHook(APath, gtsBeforeOpen);
  {$ENDIF}
  {$IFDEF UNIX}
  if FExistingGuardsOnly then
    Result := OpenProtectedDescriptor(APath, O_RDWR)
  else
    Result := OpenProtectedDescriptor(APath, O_RDWR or O_CREAT);
  if Result >= 0 then Exit;
  AAbsent := FpGetErrNo = ESysENOENT;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  if FExistingGuardsOnly then
    Disposition := OPEN_EXISTING
  else
    Disposition := OPEN_ALWAYS;
  Result := CreateFileW(PWideChar(UnicodeString(APath)),
    GENERIC_READ or GENERIC_WRITE,
    FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE,
    nil, Disposition, FILE_ATTRIBUTE_NORMAL, 0);
  if Result <> THandle(INVALID_HANDLE_VALUE) then Exit;
  ErrorCode := GetLastError;
  { A guard another repair deleted stays visible, but does not open, until
    its last handle closes. }
  AAbsent := (ErrorCode = ERROR_FILE_NOT_FOUND)
    or (ErrorCode = ERROR_PATH_NOT_FOUND)
    or ((ErrorCode = ERROR_ACCESS_DENIED)
      and (LastWindowsNtStatus = StatusDeletePending));
  {$ENDIF}
  {$IFDEF OBJECTSTORE_TESTING}
  if Assigned(ProducerGuardOpenTestHook) then
    ProducerGuardOpenTestHook(APath, gtsAfterFailedOpen);
  {$ENDIF}
end;

function TPathLeaseStorage.GuardNamesPath(const AHandle: THandle;
  const APath: string): Boolean;
{$IFDEF UNIX}
var
  ErrorCode: Integer;
  Opened, Named: Stat;
{$ENDIF}
begin
  {$IFDEF UNIX}
  { stat opens nothing, so it cannot release this process's record lock. It
    follows a linked guard as the open did, so repair can still remove one. }
  if FpStat(APath, Named) <> 0 then
  begin
    ErrorCode := FpGetErrNo;
    if ErrorCode = ESysENOENT then Exit(False);
    raise ELWPTProducerLeaseError.CreateFmt(
      'failed to check producer guard at %s (system error %d)',
      [APath, ErrorCode]);
  end;
  Result := (FpFStat(LongInt(AHandle), Opened) = 0)
    and (Opened.st_dev = Named.st_dev) and (Opened.st_ino = Named.st_ino);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  { Windows refuses to rename a directory while a handle inside it is open,
    so an open guard cannot be detached from its key. }
  Result := True;
  {$ENDIF}
end;

procedure TPathLeaseStorage.WriteState(const APath, ATemporaryRoot: string;
  ALines: TStringList);
begin
  EnsureDirectory(ATemporaryRoot);
  AtomicWriteText(APath, ATemporaryRoot, ALines);
end;

procedure TPathLeaseStorage.RemoveState(const APath: string);
begin
  SysUtils.DeleteFile(APath);
end;

function TPathLeaseStorage.Detach(const APath, AQuarantine: string): Boolean;
begin
  Result := SysUtils.RenameFile(APath, AQuarantine);
end;

procedure TPathLeaseStorage.RemoveRetired(const APath: string);
{$IFDEF MSWINDOWS}
var
  Guard: TLWPTProducerGuard;
{$ENDIF}
begin
  if not DirectoryExists(APath) or IsDirSymlinkOrJunction(APath) then Exit;
  {$IFDEF MSWINDOWS}
  { The detach released the guard. }
  Guard := nil;
  RemoveDetachedLease(APath, Guard);
  {$ENDIF}
  {$IFDEF UNIX}
  { The caller still holds the guard. Opening it again here would release
    that lock when the second descriptor closes. }
  RemoveLeaseContents(APath);
  RemoveLeaseShell(APath);
  {$ENDIF}
end;

function TLWPTProducerLeaseCoordinator.TryAcquireGuard(
  const AObjectKey: string): TObject;
var
  Guard: TLWPTProducerGuard;
  Digest, KeyDirectory: string;
begin
  Result := nil;
  Digest := KeyDigest(AObjectKey);
  KeyDirectory := KeyRoot(Digest);
  Guard := nil;
  if TLWPTProducerGuard.TryCreate(
       IncludeTrailingPathDelimiter(KeyDirectory) + GUARD_FILE,
       Guard, FStorage) then
    Result := Guard;
end;

function TLWPTProducerLeaseCoordinator.TryAcquire(const AObjectKey,
  ADescription: string): TLWPTProducerLease;
var
  Guard: TLWPTProducerGuard;
  KeyDirectory, Digest: string;
begin
  Result := nil;
  Digest := KeyDigest(AObjectKey);
  KeyDirectory := KeyRoot(Digest);
  Guard := nil;
  if not TLWPTProducerGuard.TryCreate(
       IncludeTrailingPathDelimiter(KeyDirectory) + GUARD_FILE,
       Guard, FStorage) then Exit;
  Result := TLWPTProducerLease.Create;
  try
    Result.FStorage := FStorage;
    Result.FRoot := KeyDirectory;
    Result.FKeyDigest := Digest;
    Result.FObjectKey := AObjectKey;
    Result.FDescription := SanitizeDescription(ADescription);
    Result.FGuard := Guard;
    Guard := nil;
    Result.FStartedAt := NowMilliseconds;
    Result.FToken := NewToken(Digest);
    Result.FClosed := False;
    InitCriticalSection(Result.FCriticalSection);
    Result.FCriticalSectionReady := True;
    Result.WriteState(Result.FStartedAt);
    Result.FHeartbeat := TLWPTHeartbeat.Create(StaleSeconds, Result.TouchHeartbeat);
  except
    Result.Free;
    Result := nil;
    Guard.Free;
    raise;
  end;
end;

function TLWPTProducerLeaseCoordinator.TryRetireKey(
  const AObjectKey: string): Boolean;
var
  Guard: TLWPTProducerGuard;
  KeyRootPath, QuarantinePath: string;
begin
  Result := False;
  KeyRootPath := KeyRoot(KeyDigest(AObjectKey));
  if IsDirSymlinkOrJunction(KeyRootPath) then Exit;
  if not DirectoryExists(KeyRootPath) then Exit(True);
  Guard := nil;
  case TLWPTProducerGuard.Acquire(
         IncludeTrailingPathDelimiter(KeyRootPath) + GUARD_FILE,
         Guard, FStorage, False) of
    goHeld: Exit;
    { Another process detached it after the check above; a producer may
      have created the key again since. }
    goAbsent: Exit(not DirectoryExists(KeyRootPath));
  end;
  try
    QuarantinePath := KeyRootPath + '.retire-' + NewToken(KeyDigest(AObjectKey));
    if not TryDetachAbandonedKey(KeyRootPath, QuarantinePath, Guard, FStorage) then Exit;
    FStorage.RemoveRetired(QuarantinePath);
    Result := True;
  finally
    Guard.Free;
  end;
end;

function ReadSmallTextFile(const APath: string; out AText: string): Boolean;
var
  Bytes: TBytes;
  Stream: TLWPTProtectedFileStream;
begin
  Result := False;
  AText := '';
  if not FileExists(APath) then Exit;
  Stream := OpenProtectedFileStream(APath, fmOpenRead or fmShareDenyNone);
  try
    if Stream.Size > STATE_MAX_BYTES then Exit;
    SetLength(Bytes, Stream.Size);
    if Stream.Size > 0 then Stream.ReadBuffer(Bytes[0], Stream.Size);
  finally
    Stream.Free;
  end;
  SetLength(AText, Length(Bytes));
  if Length(Bytes) > 0 then Move(Bytes[0], AText[1], Length(Bytes));
  Result := True;
end;

function TLWPTProducerLeaseCoordinator.Snapshot(const AObjectKey: string;
  out ASnapshot: TLWPTProducerLeaseSnapshot): Boolean;
var
  Digest, StateText: string;
  Lines: TStringList;
begin
  Result := False;
  ASnapshot := Default(TLWPTProducerLeaseSnapshot);
  Digest := KeyDigest(AObjectKey);
  if not ReadSmallTextFile(IncludeTrailingPathDelimiter(KeyRoot(Digest))
       + STATE_FILE, StateText) then Exit;
  Lines := TStringList.Create;
  try
    Lines.Text := StateText;
    if StrToIntDef(Lines.Values['schema'], 0) <> STATE_SCHEMA then Exit;
    if Lines.Values['key'] <> Digest then Exit;
    ASnapshot.ObjectKey := AObjectKey;
    ASnapshot.Description := Lines.Values['description'];
    ASnapshot.ProcessId := StrToIntDef(Lines.Values['pid'], 0);
    ASnapshot.StartedAt := StrToInt64Def(Lines.Values['started'], 0);
    ASnapshot.HeartbeatAt := StrToInt64Def(
      Lines.Values['heartbeat'], 0);
    if (ASnapshot.ProcessId <= 0) or (ASnapshot.StartedAt <= 0)
       or (ASnapshot.HeartbeatAt <= 0) then Exit;
    ASnapshot.HeartbeatStale := NowMilliseconds
      - ASnapshot.HeartbeatAt > Int64(StaleSeconds) * 1000;
    Result := True;
  finally
    Lines.Free;
  end;
end;

function TLWPTProducerLease.IsClosed: Boolean;
begin
  if not FCriticalSectionReady then Exit(FClosed);
  EnterCriticalSection(FCriticalSection);
  try
    Result := FClosed;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

procedure TLWPTProducerLease.WriteState(const AHeartbeatAt: Int64);
var
  Lines: TStringList;
  TemporaryRoot: string;
begin
  TemporaryRoot := IncludeTrailingPathDelimiter(FRoot) + 'tmp';
  Lines := TStringList.Create;
  try
    Lines.LineBreak := #10;
    Lines.Add('schema=' + IntToStr(STATE_SCHEMA));
    Lines.Add('key=' + FKeyDigest);
    Lines.Add('description=' + FDescription);
    Lines.Add('pid=' + IntToStr(GetProcessID));
    Lines.Add('started=' + IntToStr(FStartedAt));
    Lines.Add('heartbeat=' + IntToStr(AHeartbeatAt));
    Lines.Add('token=' + FToken);
    FStorage.WriteState(IncludeTrailingPathDelimiter(FRoot) + STATE_FILE,
      TemporaryRoot, Lines);
  finally
    Lines.Free;
  end;
end;

procedure TLWPTProducerLease.TouchHeartbeat;
begin
  if IsClosed then Exit;
  WriteState(NowMilliseconds);
end;

destructor TLWPTProducerLease.Destroy;
begin
  if FCriticalSectionReady then
  begin
    EnterCriticalSection(FCriticalSection);
    try
      FClosed := True;
    finally
      LeaveCriticalSection(FCriticalSection);
    end;
  end
  else
    FClosed := True;
  FreeAndNil(FHeartbeat);
  if FRoot <> '' then
    FStorage.RemoveState(IncludeTrailingPathDelimiter(FRoot) + STATE_FILE);
  FGuard.Free;
  FGuard := nil;
  if FCriticalSectionReady then
  begin
    DoneCriticalSection(FCriticalSection);
    FCriticalSectionReady := False;
  end;
  inherited Destroy;
end;

initialization
  InitCriticalSection(LocalGuardCriticalSection);
  LocalGuardPaths := TStringList.Create;
  LocalGuardPaths.CaseSensitive := {$IFDEF MSWINDOWS}False{$ELSE}True{$ENDIF};
  LocalGuardPaths.Sorted := True;

finalization
  LocalGuardPaths.Free;
  DoneCriticalSection(LocalGuardCriticalSection);

end.

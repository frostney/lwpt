{ LWPT.ProducerLease — per-object local producer coordination.

  A lease holds an operating-system file lock for the producer lifetime and
  publishes heartbeat metadata only for diagnostics. The guard, rather than
  process identifiers or timestamps, is the liveness authority: a crashed
  process releases it automatically, while a healthy long-running producer
  cannot be displaced because a heartbeat write was delayed. }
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
    function OpenGuard(const APath: string; const ACreateKey: Boolean): THandle;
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
  public
    function OpenGuard(const APath: string; const ACreateKey: Boolean): THandle;
    procedure WriteState(const APath, ATemporaryRoot: string; ALines: TStringList);
    procedure RemoveState(const APath: string);
    function Detach(const APath, AQuarantine: string): Boolean;
    procedure RemoveRetired(const APath: string);
  end;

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
  public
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

class function TLWPTProducerGuard.TryCreate(const APath: string;
  out AGuard: TLWPTProducerGuard; const AStorage: ILWPTLeaseStorage;
  const ACreateKey: Boolean): Boolean;
{$IFDEF MSWINDOWS}
var
  ErrorCode: DWORD;
  Overlapped: TOverlapped;
{$ENDIF}
begin
  Result := False;
  AGuard := nil;
  if not RegisterLocalGuard(APath) then Exit;
  AGuard := TLWPTProducerGuard.Create;
  AGuard.FPath := APath;
  AGuard.FRegistered := True;
  {$IFDEF UNIX}
  AGuard.FDescriptor := -1;
  try
    AGuard.FDescriptor := AStorage.OpenGuard(APath, ACreateKey);
  except
    FreeAndNil(AGuard);
    raise;
  end;
  if AGuard.FDescriptor < 0 then
  begin
    AGuard.Free;
    AGuard := nil;
    raise ELWPTProducerLeaseError.CreateFmt(
      'failed to open producer guard at %s', [APath]);
  end;
  try
    Result := AcquireDescriptorLock(AGuard.FDescriptor, APath);
  except
    AGuard.Free;
    AGuard := nil;
    raise;
  end;
  if not Result then
  begin
    AGuard.Free;
    AGuard := nil;
    Exit;
  end;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  AGuard.FHandle := THandle(INVALID_HANDLE_VALUE);
  try
    AGuard.FHandle := AStorage.OpenGuard(APath, ACreateKey);
  except
    FreeAndNil(AGuard);
    raise;
  end;
  if AGuard.FHandle = THandle(INVALID_HANDLE_VALUE) then
  begin
    AGuard.Free;
    AGuard := nil;
    raise ELWPTProducerLeaseError.CreateFmt(
      'failed to open producer guard at %s', [APath]);
  end;
  FillChar(Overlapped, SizeOf(Overlapped), 0);
  if not LockFileEx(AGuard.FHandle,
    LOCKFILE_EXCLUSIVE_LOCK or LOCKFILE_FAIL_IMMEDIATELY,
    0, 1, 0, Overlapped) then
  begin
    ErrorCode := GetLastError;
    AGuard.Free;
    AGuard := nil;
    if ErrorCode = ERROR_LOCK_VIOLATION then Exit;
    raise ELWPTProducerLeaseError.CreateFmt(
      'failed to acquire producer guard at %s (system error %d)',
      [APath, ErrorCode]);
  end;
  {$ENDIF}
  Result := True;
end;

destructor TLWPTProducerGuard.Destroy;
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
          Guard := nil;
          if not TLWPTProducerGuard.TryCreate(
               IncludeTrailingPathDelimiter(KeyRootPath) + GUARD_FILE,
               Guard, Storage, False) then
          begin
            Inc(ALivePreserved);
            Continue;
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
            if IsDirSymlinkOrJunction(QuarantinePath)
               or DirectoryExists(QuarantinePath) then
              WipeDir(QuarantinePath)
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
    + Copy(AKeyDigest, 1, 2) + '/' + Copy(AKeyDigest, 3, MaxInt);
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

function TPathLeaseStorage.OpenGuard(const APath: string;
  const ACreateKey: Boolean): THandle;
begin
  if ACreateKey then EnsureLeaseDirectory(ExtractFileDir(APath));
  {$IFDEF UNIX}
  Result := OpenProtectedDescriptor(APath, O_RDWR or O_CREAT);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Result := CreateFileW(PWideChar(UnicodeString(APath)),
    GENERIC_READ or GENERIC_WRITE,
    FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE,
    nil, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, 0);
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
begin
  if DirectoryExists(APath) and not IsDirSymlinkOrJunction(APath) then
    WipeDir(APath);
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
  if not TLWPTProducerGuard.TryCreate(
       IncludeTrailingPathDelimiter(KeyRootPath) + GUARD_FILE,
       Guard, FStorage, False) then Exit;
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

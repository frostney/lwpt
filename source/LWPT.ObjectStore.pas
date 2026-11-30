{ LWPT.ObjectStore — per-user cache-root resolution and immutable SHA-256
  object storage. The unit knows nothing about dependency resolution or build
  results: callers select a namespace root and supply the expected digest. }
unit LWPT.ObjectStore;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,
  SysUtils,

  LWPT.CacheLifecycle,
  LWPT.CacheTrust,
  LWPT.Core;

const
  CACHE_DIR_ENV = PROJECT_NAME + '_CACHE_DIR';
  DEPENDENCY_ARCHIVE_NAMESPACE = 'dependency-archives';

type
  ELWPTObjectStoreError = class(ELWPTError);

  TLWPTObjectMaterializeFailure = (
    omfNone,
    omfObjectMissing,
    omfVerificationFailed,
    omfCopyFailed,
    omfStagedHashMismatch
  );

  {$IFDEF OBJECTSTORE_TESTING}
  TLWPTObjectStoreBeforeQuarantineHook = procedure(const APath: string);
  TLWPTObjectStoreAfterStageHook = procedure(const APath: string);
  TLWPTObjectStorePublicationHook = procedure(const AStaged,
    ADestination: string);
  TLWPTObjectStoreMaterializeHook = procedure(const ADigest,
    APath: string);
  TLWPTObjectStoreMaterializeStreamHook = procedure(
    const ADigest: string; const AStream: TStream);
  {$ENDIF}

  TLWPTImmutableObjectStore = class
  private
    FCacheLifecycle: TLWPTCacheLifecycle;
    FNamespaceRoot: string;
    FRoot: string;
    function CanonicalDigest(const ADigest: string): string;
    function StoreRootsHaveLink: Boolean;
    function StagingPathHasLink(const AStagingDirectory: string): Boolean;
    function QuarantinePathHasLink(const APath: string): Boolean;
    function ObjectPathHasLink(const APath: string): Boolean;
    procedure DiscardObjectLocked(const ADigest, APath: string);
    function VerifyObject(const ADigest: string; out APath: string;
      out ACorrupt: Boolean): Boolean;
    function RepairCorruptObjectLocked(const ADigest: string;
      out APath: string; out AFailure:
      TLWPTObjectMaterializeFailure): Boolean;
    function LookupWithObjectGuard(const ADigest: string;
      out APath: string; out AFailure:
      TLWPTObjectMaterializeFailure): Boolean;
    function Quarantine(const APath, ADigest: string;
      out AQuarantinePath: string): Boolean;
  public
    constructor Create(const ARoot, ACacheRoot,
      ANamespace: string);
    destructor Destroy; override;
    function ObjectPath(const ADigest: string): string;
    function Lookup(const ADigest: string; out APath: string): Boolean;
    function Admit(const ASourcePath, AExpectedDigest: string): string;
    function AdmitRetained(const ASourcePath, AExpectedDigest: string;
      out ALease: TObject; out AInserted: Boolean): string;
    procedure DiscardRetained(const ADigest: string);
    function Materialize(const ADigest, ADestination,
      ATmpRoot: string): Boolean; overload;
    function Materialize(const ADigest, ADestination,
      ATmpRoot: string; out AFailure:
      TLWPTObjectMaterializeFailure): Boolean; overload;
    function MaterializeRetained(const ADigest, ADestination,
      ATmpRoot: string; out AFailure: TLWPTObjectMaterializeFailure;
      out ALease: TObject): Boolean;
    property Root: string read FRoot;
  end;

function ResolveCacheRoot: string;
function ResolveCacheRootFromValues(const AOverride, AHome,
  AXDGCacheHome, ALocalAppData: string): string;
function DependencyArchiveStoreRoot(const ACacheRoot: string): string;
function ObjectMaterializeFailureName(
  const AFailure: TLWPTObjectMaterializeFailure): string;

{$IFDEF OBJECTSTORE_TESTING}
var
  ObjectStoreBeforeQuarantineTestHook:
    TLWPTObjectStoreBeforeQuarantineHook;
  ObjectStoreBeforeRestoreTestHook: TLWPTObjectStoreBeforeQuarantineHook;
  ObjectStoreAfterQuarantineTestHook: TLWPTObjectStoreBeforeQuarantineHook;
  ObjectStoreBeforeStageTestHook: TLWPTObjectStoreAfterStageHook;
  ObjectStoreAfterStageTestHook: TLWPTObjectStoreAfterStageHook;
  ObjectStoreBeforePublicationTestHook: TLWPTObjectStorePublicationHook;
  ObjectStoreAfterPublicationTestHook: TLWPTObjectStorePublicationHook;
  ObjectStoreBeforeMaterializeCopyTestHook:
    TLWPTObjectStoreMaterializeHook;
  ObjectStoreAfterMaterializeCopyTestHook:
    TLWPTObjectStoreMaterializeHook;
  ObjectStoreAfterMaterializeCopyStreamTestHook:
    TLWPTObjectStoreMaterializeStreamHook;
{$ENDIF}

implementation

function CopyFileContentAndHash(const ASrc, ADst, ADigest: string;
  out AHash: string): Boolean;
var
  Buffer: TBytes;
  CopyCompleted: Boolean;
  Destination, Source: TLWPTProtectedFileStream;
begin
  Result := False;
  AHash := '';
  if not LongPathFileExists(ASrc) then Exit;
  CopyCompleted := False;
  try
    Source := OpenProtectedFileStream(ASrc, fmOpenRead or fmShareDenyNone);
    try
      Destination := OpenProtectedFileStream(ADst, fmCreate);
      try
        if Source.Size > 0 then
          Destination.CopyFrom(Source, Source.Size);
        CopyCompleted := True;
        { The protected stream creates staged files read-write. Read back
          through the owned handle without a second open. }
      {$IFDEF OBJECTSTORE_TESTING}
        if Assigned(ObjectStoreAfterMaterializeCopyTestHook) then
          ObjectStoreAfterMaterializeCopyTestHook(ADigest, ADst);
        if Assigned(ObjectStoreAfterMaterializeCopyStreamTestHook) then
          ObjectStoreAfterMaterializeCopyStreamTestHook(ADigest,
            Destination);
      {$ENDIF}
        Destination.Position := 0;
        SetLength(Buffer, Destination.Size);
        if Destination.Size > 0 then
          Destination.ReadBuffer(Buffer[0], Destination.Size);
        AHash := SHA256Hex(Buffer);
      finally
        Destination.Free;
      end;
    finally
      Source.Free;
    end;
  except
    if CopyCompleted then raise;
    Exit(False);
  end;
  Result := True;
end;

function ObjectMaterializeFailureName(
  const AFailure: TLWPTObjectMaterializeFailure): string;
begin
  case AFailure of
    omfNone: Result := 'none';
    omfObjectMissing: Result := 'object-missing';
    omfVerificationFailed: Result := 'verification-failed';
    omfCopyFailed: Result := 'copy-failed';
    omfStagedHashMismatch: Result := 'staged-hash-mismatch';
  else
    Result := 'unknown';
  end;
end;

function IsAbsolutePath(const APath: string): Boolean;
begin
  Result := False;
  if APath = '' then Exit;
  {$IFDEF MSWINDOWS}
  Result := ((Length(APath) >= 3) and (APath[1] in ['A'..'Z', 'a'..'z'])
    and (APath[2] = ':') and (APath[3] in ['/', '\']))
    or ((Length(APath) >= 2) and (APath[1] in ['/', '\'])
      and (APath[2] in ['/', '\']));
  {$ELSE}
  Result := APath[1] = '/';
  {$ENDIF}
end;

function NormalizeRoot(const APath: string): string;
begin
  Result := ExcludeTrailingPathDelimiter(ExpandFileName(APath));
end;

procedure EnsureUnlinkedDirectory(const APath, ADescription: string);
const
  DIRECTORY_CREATE_ATTEMPTS = 32;
var
  Attempt: Integer;
begin
  if IsDirSymlinkOrJunction(APath) then
    raise ELWPTObjectStoreError.CreateFmt(
      '%s must not be a link: %s', [ADescription, APath]);
  for Attempt := 1 to DIRECTORY_CREATE_ATTEMPTS do
  begin
    if DirectoryExists(APath) then Break;
    try
      ForceDirectories(APath);
    except
      on E: EInOutError do
        if (Attempt = DIRECTORY_CREATE_ATTEMPTS)
           and not DirectoryExists(APath) then raise;
    end;
    if DirectoryExists(APath) then Break;
    Sleep(1);
  end;
  if not DirectoryExists(APath) then
    raise ELWPTObjectStoreError.CreateFmt(
      'failed to create %s at %s', [ADescription, APath]);
  if IsDirSymlinkOrJunction(APath) then
    raise ELWPTObjectStoreError.CreateFmt(
      '%s became a link: %s', [ADescription, APath]);
end;

function ResolveCacheRootFromValues(const AOverride, AHome,
  AXDGCacheHome, ALocalAppData: string): string;
var
  Base: string;
begin
  if AOverride <> '' then Exit(NormalizeRoot(AOverride));

  {$IFDEF MSWINDOWS}
  Base := ALocalAppData;
  if Base = '' then Base := AHome;
  if Base = '' then
    raise ELWPTObjectStoreError.CreateFmt(
      'cannot resolve the per-user cache root; set %s', [CACHE_DIR_ENV]);
  Result := NormalizeRoot(IncludeTrailingPathDelimiter(Base)
    + LowerCase(PROJECT_NAME) + '/cache');
  {$ELSE}
  {$IFDEF DARWIN}
  Base := AHome;
  if Base = '' then
    raise ELWPTObjectStoreError.CreateFmt(
      'cannot resolve the per-user cache root; set %s', [CACHE_DIR_ENV]);
  Result := NormalizeRoot(IncludeTrailingPathDelimiter(Base)
    + 'Library/Caches/' + LowerCase(PROJECT_NAME));
  {$ELSE}
  Base := AXDGCacheHome;
  { XDG Base Directory 0.8 says relative values are invalid and must be
    ignored. Falling back keeps an inherited bad value from relocating cache
    state relative to whichever worktree invoked LWPT. }
  if (Base = '') or not IsAbsolutePath(Base) then
  begin
    if AHome = '' then
      raise ELWPTObjectStoreError.CreateFmt(
        'cannot resolve the per-user cache root; set %s', [CACHE_DIR_ENV]);
    Base := IncludeTrailingPathDelimiter(AHome) + '.cache';
  end;
  Result := NormalizeRoot(IncludeTrailingPathDelimiter(Base)
    + LowerCase(PROJECT_NAME));
  {$ENDIF}
  {$ENDIF}
end;

function ResolveCacheRoot: string;
var
  UserHome: string;
begin
  UserHome := SysUtils.GetEnvironmentVariable('HOME');
  {$IFDEF MSWINDOWS}
  if UserHome = '' then
    UserHome := SysUtils.GetEnvironmentVariable('USERPROFILE');
  {$ENDIF}
  Result := ResolveCacheRootFromValues(
    SysUtils.GetEnvironmentVariable(CACHE_DIR_ENV),
    UserHome,
    SysUtils.GetEnvironmentVariable('XDG_CACHE_HOME'),
    SysUtils.GetEnvironmentVariable('LOCALAPPDATA'));
end;

function DependencyArchiveStoreRoot(const ACacheRoot: string): string;
begin
  Result := IncludeTrailingPathDelimiter(ACacheRoot)
    + DEPENDENCY_ARCHIVE_NAMESPACE;
end;

constructor TLWPTImmutableObjectStore.Create(const ARoot, ACacheRoot,
  ANamespace: string);
var
  CacheRoot, NamespaceRoot, TrustedRoot: string;
begin
  inherited Create;
  if ARoot = '' then
    raise ELWPTObjectStoreError.Create('object-store root cannot be empty');
  FRoot := NormalizeRoot(ARoot);
  CacheRoot := NormalizeRoot(ACacheRoot);
  { The store works below the resolved, trusted root from here on, so a
    link along the configured spelling cannot be re-pointed later. }
  if Copy(FRoot, 1, Length(CacheRoot) + 1)
     <> IncludeTrailingPathDelimiter(CacheRoot) then
    raise ELWPTObjectStoreError.CreateFmt(
      'object-store root %s is not below the shared cache root %s',
      [FRoot, CacheRoot]);
  TrustedRoot := TrustedCacheRoot(CacheRoot);
  FRoot := IncludeTrailingPathDelimiter(TrustedRoot)
    + Copy(FRoot, Length(CacheRoot) + 2, MaxInt);
  CacheRoot := TrustedRoot;
  NamespaceRoot := IncludeTrailingPathDelimiter(CacheRoot) + ANamespace;
  if IsDirSymlinkOrJunction(NamespaceRoot)
     or IsDirSymlinkOrJunction(FRoot) then
    raise ELWPTObjectStoreError.Create(
      'shared-cache namespace roots must not be links');
  FNamespaceRoot := NamespaceRoot;
  FCacheLifecycle := TLWPTCacheLifecycle.Create(CacheRoot, ANamespace);
end;

destructor TLWPTImmutableObjectStore.Destroy;
begin
  FCacheLifecycle.Free;
  inherited Destroy;
end;

function TLWPTImmutableObjectStore.CanonicalDigest(
  const ADigest: string): string;
var
  Hex: string;
  i: Integer;
begin
  if not SameText(Copy(ADigest, 1, 7), 'sha256:') then
    raise ELWPTObjectStoreError.CreateFmt(
      'object digest must use sha256:<64 lowercase hex> (got "%s")',
      [ADigest]);
  Hex := LowerCase(Copy(ADigest, 8, MaxInt));
  if Length(Hex) <> 64 then
    raise ELWPTObjectStoreError.CreateFmt(
      'object digest must use sha256:<64 lowercase hex> (got "%s")',
      [ADigest]);
  for i := 1 to Length(Hex) do
    if not (Hex[i] in ['0'..'9', 'a'..'f']) then
      raise ELWPTObjectStoreError.CreateFmt(
        'object digest must use sha256:<64 lowercase hex> (got "%s")',
        [ADigest]);
  Result := 'sha256:' + Hex;
end;

function TLWPTImmutableObjectStore.ObjectPath(
  const ADigest: string): string;
var
  Hex: string;
begin
  Hex := Copy(CanonicalDigest(ADigest), 8, MaxInt);
  Result := IncludeTrailingPathDelimiter(FRoot) + 'sha256/'
    + Copy(Hex, 1, 2) + '/' + Copy(Hex, 3, MaxInt);
end;

function TLWPTImmutableObjectStore.StoreRootsHaveLink: Boolean;
begin
  Result := IsDirSymlinkOrJunction(FNamespaceRoot)
    or IsDirSymlinkOrJunction(FRoot);
end;

{ True when a digest's staging directory, the staging root, or a root above
  them is a symlink or junction. Staged bytes are written, hashed, published
  and removed through this path, so each of those steps checks it first. }
function TLWPTImmutableObjectStore.StagingPathHasLink(
  const AStagingDirectory: string): Boolean;
begin
  Result := StoreRootsHaveLink
    or IsDirSymlinkOrJunction(IncludeTrailingPathDelimiter(FRoot) + 'tmp')
    or IsDirSymlinkOrJunction(AStagingDirectory);
end;

{ True when a quarantined entry, the quarantine directory, or a root above
  them is a symlink or junction. }
function TLWPTImmutableObjectStore.QuarantinePathHasLink(
  const APath: string): Boolean;
begin
  Result := StoreRootsHaveLink
    or IsDirSymlinkOrJunction(ExtractFileDir(APath))
    or IsDirSymlinkOrJunction(APath);
end;

{ True when anything from the namespace root down to the object entry, the
  object itself included, is a symlink or junction. The store never reads,
  moves or deletes through such an entry: its target may lie outside the
  cache. The object counts as missing, and `lwpt repair` removes the link
  (ADR-0040). Callers check again right before each read or move, because the
  answer is only as current as the check: like the other link checks on
  per-user cache and project state, this does not bind the later pathname
  operation to the checked directories, so a process that can already write
  the cache and swaps a component in between is not stopped. }
function TLWPTImmutableObjectStore.ObjectPathHasLink(
  const APath: string): Boolean;
begin
  Result := StoreRootsHaveLink
    or IsDirSymlinkOrJunction(IncludeTrailingPathDelimiter(FRoot) + 'sha256')
    or IsDirSymlinkOrJunction(ExtractFileDir(APath))
    or IsDirSymlinkOrJunction(APath);
end;

{ Drops an object's index entry and control manifest, and its payload only
  while no link leads to it; a linked entry is left for repair. }
procedure TLWPTImmutableObjectStore.DiscardObjectLocked(const ADigest,
  APath: string);
begin
  if ObjectPathHasLink(APath) then
    FCacheLifecycle.DiscardObjectLocked(ADigest, '')
  else
    FCacheLifecycle.DiscardObjectLocked(ADigest, APath);
end;

function TLWPTImmutableObjectStore.Quarantine(const APath,
  ADigest: string; out AQuarantinePath: string): Boolean;
var
  QuarantineRoot: string;
begin
  AQuarantinePath := '';
  Result := not FileExists(APath);
  if Result then Exit;
  QuarantineRoot := IncludeTrailingPathDelimiter(FRoot) + 'quarantine';
  EnsureUnlinkedDirectory(QuarantineRoot, 'object quarantine');
  AQuarantinePath := MakeTmpPath(QuarantineRoot,
    Copy(CanonicalDigest(ADigest), 8, 12) + '-corrupt');
  Result := AtomicMoveFile(APath, AQuarantinePath);
  if not Result then AQuarantinePath := '';
end;

function TLWPTImmutableObjectStore.VerifyObject(const ADigest: string;
  out APath: string; out ACorrupt: Boolean): Boolean;
var
  Expected, Actual: string;
begin
  Expected := CanonicalDigest(ADigest);
  ACorrupt := False;
  APath := ObjectPath(Expected);
  if ObjectPathHasLink(APath) then Exit(False);
  if not FileExists(APath) then Exit(False);
  Actual := 'sha256:' + SHA256File(APath);
  if Actual = Expected then Exit(True);
  ACorrupt := True;
  Result := False;
end;

function TLWPTImmutableObjectStore.RepairCorruptObjectLocked(
  const ADigest: string; out APath: string; out AFailure:
  TLWPTObjectMaterializeFailure): Boolean;
var
  Expected, QuarantinePath: string;
begin
  Expected := CanonicalDigest(ADigest);
  APath := ObjectPath(Expected);
  AFailure := omfVerificationFailed;
  {$IFDEF OBJECTSTORE_TESTING}
  if Assigned(ObjectStoreBeforeQuarantineTestHook) then
    ObjectStoreBeforeQuarantineTestHook(APath);
  {$ENDIF}
  { A link that appeared since verification is a miss, never moved: a rename
    through a linked directory would move the file it points at. }
  if ObjectPathHasLink(APath) then
  begin
    APath := '';
    AFailure := omfObjectMissing;
    Exit(False);
  end;
  if not Quarantine(APath, Expected, QuarantinePath) then
    raise ELWPTObjectStoreError.CreateFmt(
      'corrupt object %s could not be quarantined', [Expected]);
  {$IFDEF OBJECTSTORE_TESTING}
  if (QuarantinePath <> '') and Assigned(ObjectStoreAfterQuarantineTestHook)
  then
    ObjectStoreAfterQuarantineTestHook(QuarantinePath);
  {$ENDIF}
  { A link anywhere on the quarantine path, including a link swapped in for
    the object and moved as a link, makes the entry linked, not corrupt: it
    is a miss, stays in quarantine, and nothing is read through it. }
  if (QuarantinePath <> '') and QuarantinePathHasLink(QuarantinePath) then
  begin
    APath := '';
    AFailure := omfObjectMissing;
    Exit(False);
  end;
  { A verified replacement may have won the pathname after the stale hash
    above. Hash the object actually moved, and restore that proven winner
    atomically instead of leaving the content-addressed entry missing. }
  if (QuarantinePath <> '')
     and (('sha256:' + SHA256File(QuarantinePath)) = Expected) then
  begin
    {$IFDEF OBJECTSTORE_TESTING}
    if Assigned(ObjectStoreBeforeRestoreTestHook) then
      ObjectStoreBeforeRestoreTestHook(QuarantinePath);
    {$ENDIF}
    { The move reads the source and writes the destination by path, so both
      must still be free of links after the hash. }
    if QuarantinePathHasLink(QuarantinePath) or ObjectPathHasLink(APath) then
    begin
      APath := '';
      AFailure := omfObjectMissing;
      Exit(False);
    end;
    if not AtomicMoveFile(QuarantinePath, APath) then
      raise ELWPTObjectStoreError.CreateFmt(
        'verified object %s could not be restored after quarantine',
        [Expected]);
    AFailure := omfNone;
    Exit(True);
  end;
  APath := '';
  Result := False;
end;

function TLWPTImmutableObjectStore.LookupWithObjectGuard(
  const ADigest: string; out APath: string; out AFailure:
  TLWPTObjectMaterializeFailure): Boolean;
var
  Corrupt: Boolean;
  MutationLease: TObject;
begin
  AFailure := omfNone;
  Result := VerifyObject(ADigest, APath, Corrupt);
  if not Result and not Corrupt then
  begin
    AFailure := omfObjectMissing;
    Exit;
  end;
  MutationLease := FCacheLifecycle.AcquireMutation;
  try
    if Corrupt then
      Result := RepairCorruptObjectLocked(ADigest, APath, AFailure);
    if Result then FCacheLifecycle.TouchObjectLocked(ADigest);
  finally
    MutationLease.Free;
  end;
end;

function TLWPTImmutableObjectStore.Lookup(const ADigest: string;
  out APath: string): Boolean;
var
  Digest: string;
  Failure: TLWPTObjectMaterializeFailure;
  ObjectLease: TObject;
begin
  Digest := CanonicalDigest(ADigest);
  ObjectLease := FCacheLifecycle.AcquireObject(Digest);
  try
    Result := LookupWithObjectGuard(Digest, APath, Failure);
  finally
    ObjectLease.Free;
  end;
end;

function TLWPTImmutableObjectStore.Admit(const ASourcePath,
  AExpectedDigest: string): string;
var
  Inserted: Boolean;
  Lease: TObject;
begin
  Result := AdmitRetained(ASourcePath, AExpectedDigest, Lease, Inserted);
  Lease.Free;
end;

function TLWPTImmutableObjectStore.AdmitRetained(const ASourcePath,
  AExpectedDigest: string; out ALease: TObject;
  out AInserted: Boolean): string;
var
  Expected, Existing, TmpRoot, Staged, Actual: string;
  Failure: TLWPTObjectMaterializeFailure;
  {$IFDEF OBJECTSTORE_TESTING}
  PublishedStaged: string;
  {$ENDIF}
  MutationLease, ObjectLease: TObject;
  Published: Boolean;
begin
  ALease := nil;
  AInserted := False;
  ObjectLease := nil;
  MutationLease := nil;
  Published := False;
  Staged := '';
  TmpRoot := '';
  Expected := CanonicalDigest(AExpectedDigest);
  if not LongPathFileExists(ASourcePath) then
    raise ELWPTObjectStoreError.CreateFmt(
      'object admission source does not exist: %s', [ASourcePath]);
  Actual := 'sha256:' + SHA256File(ASourcePath);
  if Actual <> Expected then
    raise ELWPTObjectStoreError.CreateFmt(
      'object admission hash mismatch: expected %s, got %s',
      [Expected, Actual]);
  Result := ObjectPath(Expected);
  ObjectLease := FCacheLifecycle.AcquireObject(Expected);
  try
    try
      if LookupWithObjectGuard(Expected, Existing, Failure) then
      begin
        ALease := ObjectLease;
        ObjectLease := nil;
        Exit(Existing);
      end;

      { Each digest owns a staging directory under its object-use guard.
        Repair can reclaim abandoned directories while skipping this one,
        without serializing unrelated large copies behind the index guard. }
      if StoreRootsHaveLink then
        raise ELWPTObjectStoreError.Create(
          'shared-cache namespace roots must not be links');
      TmpRoot := IncludeTrailingPathDelimiter(FRoot) + 'tmp/'
        + Copy(Expected, 8, MaxInt);
      EnsureUnlinkedDirectory(IncludeTrailingPathDelimiter(FRoot) + 'tmp',
        'object staging root');
      EnsureUnlinkedDirectory(TmpRoot, 'object staging directory');
      Staged := MakeTmpPath(TmpRoot, 'object');
      {$IFDEF OBJECTSTORE_TESTING}
      if Assigned(ObjectStoreBeforeStageTestHook) then
        ObjectStoreBeforeStageTestHook(Staged);
      {$ENDIF}
      { The copy creates the staged file by path; a dangling link there would
        make it create and write the link's target instead. }
      if StagingPathHasLink(TmpRoot) or IsDirSymlinkOrJunction(Staged) then
        raise ELWPTObjectStoreError.CreateFmt(
          'object staging path must not contain a link: %s', [Staged]);
      if not CopyFileContent(ASourcePath, Staged) then
        raise ELWPTObjectStoreError.CreateFmt(
          'failed to stage object %s', [Expected]);
      if StagingPathHasLink(TmpRoot) or IsDirSymlinkOrJunction(Staged) then
        raise ELWPTObjectStoreError.CreateFmt(
          'object staging path must not contain a link: %s', [Staged]);
      Actual := 'sha256:' + SHA256File(Staged);
      if Actual <> Expected then
        raise ELWPTObjectStoreError.CreateFmt(
          'staged object hash mismatch: expected %s, got %s',
          [Expected, Actual]);
      {$IFDEF OBJECTSTORE_TESTING}
      if Assigned(ObjectStoreAfterStageTestHook) then
        ObjectStoreAfterStageTestHook(Staged);
      {$ENDIF}

      MutationLease := FCacheLifecycle.AcquireMutation;
      try
        { The roots are checked before creating anything below them, so a
          root that became a link cannot get directories made through it. }
        if StoreRootsHaveLink then
          raise ELWPTObjectStoreError.Create(
            'shared-cache namespace roots must not be links');
        EnsureUnlinkedDirectory(IncludeTrailingPathDelimiter(FRoot)
          + 'sha256', 'object digest root');
        EnsureUnlinkedDirectory(ExtractFileDir(Result),
          'object digest shard');
        { Publication renames into this path, so every directory from the
          namespace root down, and the entry it replaces, must be real. }
        if ObjectPathHasLink(Result) then
          raise ELWPTObjectStoreError.CreateFmt(
            'object path must not contain a link: %s', [Result]);
        { The rename's source is reached through the staging path, which
          must still be the verified staged file. }
        if StagingPathHasLink(TmpRoot) or IsDirSymlinkOrJunction(Staged) then
          raise ELWPTObjectStoreError.CreateFmt(
            'object staging path must not contain a link: %s', [Staged]);
        {$IFDEF OBJECTSTORE_TESTING}
        if Assigned(ObjectStoreBeforePublicationTestHook) then
          ObjectStoreBeforePublicationTestHook(Staged, Result);
        {$ENDIF}
        { Replacement is safe because every competing writer must prove the
          same digest before reaching this point. The object-use guard keeps
          eviction and materialization outside the publication interval. }
        if not AtomicReplaceFile(Staged, Result) then
          raise ELWPTObjectStoreError.CreateFmt(
            'failed to publish object %s', [Expected]);
        {$IFDEF OBJECTSTORE_TESTING}
        PublishedStaged := Staged;
        {$ENDIF}
        Staged := '';
        Published := True;
        {$IFDEF OBJECTSTORE_TESTING}
        if Assigned(ObjectStoreAfterPublicationTestHook) then
          ObjectStoreAfterPublicationTestHook(PublishedStaged, Result);
        {$ENDIF}
        FCacheLifecycle.RecordObjectLocked(Expected, Result);
        if not FCacheLifecycle.MakeRoomLocked(0) then
        begin
          DiscardObjectLocked(Expected, Result);
          Published := False;
          Result := '';
          Exit;
        end;
        AInserted := True;
        ALease := ObjectLease;
        ObjectLease := nil;
      finally
        MutationLease.Free;
        MutationLease := nil;
      end;
    except
      if (Staged <> '') and not StagingPathHasLink(TmpRoot)
         and FileExists(Staged) then
        SysUtils.DeleteFile(Staged);
      if Published then
      begin
        try
          MutationLease := FCacheLifecycle.AcquireMutation;
          try
            DiscardObjectLocked(Expected, Result);
            Published := False;
          finally
            MutationLease.Free;
            MutationLease := nil;
          end;
        except
          { Preserve the publication failure. Repair owns any residue left by
            a rollback failure, and replacing the original exception would
            hide the operation that made the object incomplete. }
          Published := True;
        end;
      end;
      if (TmpRoot <> '') and not StagingPathHasLink(TmpRoot)
         and DirectoryExists(TmpRoot) then WipeDir(TmpRoot);
      raise;
    end;
  finally
    { A linked ancestor would make the wipe empty a directory outside the
      cache; repair removes such residue instead. }
    if (TmpRoot <> '') and not StagingPathHasLink(TmpRoot)
       and DirectoryExists(TmpRoot) then WipeDir(TmpRoot);
    ObjectLease.Free;
  end;
end;

procedure TLWPTImmutableObjectStore.DiscardRetained(
  const ADigest: string);
var
  Digest: string;
  MutationLease: TObject;
begin
  Digest := CanonicalDigest(ADigest);
  MutationLease := FCacheLifecycle.AcquireMutation;
  try
    DiscardObjectLocked(Digest, ObjectPath(Digest));
  finally
    MutationLease.Free;
  end;
end;

function TLWPTImmutableObjectStore.Materialize(const ADigest,
  ADestination, ATmpRoot: string): Boolean;
var
  Failure: TLWPTObjectMaterializeFailure;
begin
  Result := Materialize(ADigest, ADestination, ATmpRoot, Failure);
end;

function TLWPTImmutableObjectStore.Materialize(const ADigest,
  ADestination, ATmpRoot: string; out AFailure:
  TLWPTObjectMaterializeFailure): Boolean;
var
  Lease: TObject;
begin
  Lease := nil;
  try
    Result := MaterializeRetained(ADigest, ADestination, ATmpRoot,
      AFailure, Lease);
  finally
    Lease.Free;
  end;
end;

function TLWPTImmutableObjectStore.MaterializeRetained(const ADigest,
  ADestination, ATmpRoot: string; out AFailure:
  TLWPTObjectMaterializeFailure; out ALease: TObject): Boolean;
var
  Expected, SourcePath, Staged, Actual: string;
  ObjectLease: TObject;
begin
  Result := False;
  AFailure := omfNone;
  ALease := nil;
  Expected := CanonicalDigest(ADigest);
  ObjectLease := FCacheLifecycle.AcquireObject(Expected);
  try
    try
      try
        if not LookupWithObjectGuard(Expected, SourcePath, AFailure) then Exit;
        LongPathForceDirectories(ATmpRoot);
        Staged := MakeTmpPath(ATmpRoot, 'cache-object');
        {$IFDEF OBJECTSTORE_TESTING}
        if Assigned(ObjectStoreBeforeMaterializeCopyTestHook) then
          ObjectStoreBeforeMaterializeCopyTestHook(Expected, SourcePath);
        {$ENDIF}
        if ObjectPathHasLink(SourcePath) then
        begin
          AFailure := omfObjectMissing;
          Exit;
        end;
        try
          if not CopyFileContentAndHash(SourcePath, Staged, Expected,
            Actual) then
          begin
            if LongPathFileExists(Staged) then LongPathDeleteFile(Staged);
            AFailure := omfCopyFailed;
            Exit;
          end;
          Actual := 'sha256:' + Actual;
          if Actual <> Expected then
          begin
            LongPathDeleteFile(Staged);
            AFailure := omfStagedHashMismatch;
            Exit;
          end;
          if not AtomicMoveFile(Staged, ADestination) then
            raise ELWPTObjectStoreError.CreateFmt(
              'failed to materialize object %s at %s',
              [Expected, ADestination]);
          AFailure := omfNone;
          Result := True;
        except
          if LongPathFileExists(Staged) then LongPathDeleteFile(Staged);
          raise;
        end;
      finally
        ALease := ObjectLease;
        ObjectLease := nil;
      end;
    except
      ALease.Free;
      ALease := nil;
      raise;
    end;
  finally
    ObjectLease.Free;
  end;
end;

end.

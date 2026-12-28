{ Registry writes keep directory handles through file creation and publication.
  A pathname check alone cannot authorize a later mutation. }
unit LWPT.Registry.Writes;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,
  SysUtils,

  LWPT.Core,
  LWPT.ProducerLease;

type
  { The stream owns the staging handle and its parent. A failed commit leaves
    the caller in charge of discarding or retaining the reservation. }
  TLWPTRegistryStage = class(THandleStream)
  private
    FRoot, FPath, FLeaf: string;
    FParent: THandle;
    FOwned: Boolean;
    {$IFDEF UNIX}
    FLinkLimit: Integer;
    {$ENDIF}
    procedure FlushWrites(const APrivate: Boolean);
  public
    class function Open(const ARoot, APath: string;
      const AExisting: Boolean = False): TLWPTRegistryStage; static;
    procedure Commit(const ADestination: string; const AReplace: Boolean;
      const AGate: TSHA256Progress = nil);
    function Discard: Boolean;
    procedure StampCompletion;
    destructor Destroy; override;
  end;

procedure RefuseRegistryLink;
procedure EnsureRegistryDirectory(const ARoot, ADirectory: string);
procedure CheckRegistryDirectories(const ARoot: string; const AInitialize: Boolean);
procedure RegistryWriteBytes(const ARoot, ADestination, ATemporaryRoot: string;
  const ABytes: TBytes; const AReplace: Boolean = True;
  const APrivate: Boolean = False; const AGate: TSHA256Progress = nil);
procedure RegistryMoveFile(const ARoot, ASource, ADestination: string);
function TryRemoveRegistryFile(const ARoot, APath: string): Boolean;
procedure RegistryRemoveFile(const ARoot, APath: string);
procedure ClearRegistryDirectory(const ARoot, APath: string;
  const AProgress: TSHA256Progress = nil; const ARemove: Boolean = False);
function RegistryLeaseCoordinator(const ARoot: string): TLWPTProducerLeaseCoordinator;

{$IFDEF REGISTRY_TESTING}
type
  TRegistryBeforeCommit = procedure(const ADestination: string);
threadvar
  RegistryBeforeCommitForTesting: TRegistryBeforeCommit;
{$ENDIF}

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  InitC,
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Windows,
  {$ENDIF}

  LWPT.Registry.Store;

const
  {$I LWPT.FileFlags.inc}
  NoHandle = THandle(-1);
  {$IFDEF UNIX}
  SharedWriteMask = &022;
  PrivateDirectoryMode = &700;
  PrivateFileMode = &600;
  PermissionMask = &777;
  {$ENDIF}

procedure RefuseRegistryLink;
begin
  raise ELWPTRegistryError.CreateStable('registry_path_link',
    'registry paths cannot contain symbolic links or reparse points');
end;

procedure RefusePermissions;
begin
  raise ELWPTRegistryError.CreateStable('registry_directory_permissions',
    'registry directories must be owned by the account running the registry '
    + 'and must not grant write access to other users');
end;

procedure FailWrite;
begin
  raise ELWPTRegistryError.CreateStable('state_write_failed',
    'could not commit the registry file through its verified parent');
end;

function DirectoryName(const APath: string): string;
begin
  Result := ExcludeTrailingPathDelimiter(ExpandFileName(APath));
  if (Result = '') or (Pos(#0, Result) <> 0) then FailWrite;
end;

function LeafName(const APath: string): string;
begin
  Result := ExtractFileName(APath);
  if (Result = '') or (Result = '.') or (Result = '..')
    or (Pos(#0, Result) <> 0) then FailWrite;
  {$IFDEF MSWINDOWS}
  if (Pos(':', Result) <> 0) or (Pos('/', Result) <> 0)
    or (Pos('\', Result) <> 0) then FailWrite;
  {$ENDIF}
end;

procedure CloseOwned(const AHandle: THandle);
begin
  if AHandle = NoHandle then Exit;
  {$IFDEF UNIX}
  FpClose(AHandle);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Windows.CloseHandle(AHandle);
  {$ENDIF}
end;

{$IFDEF UNIX}
function SyncFile(AHandle: cint): cint; cdecl; external 'c' name 'fsync';
function FileMode(AHandle: cint; AMode: mode_t): cint; cdecl; external 'c' name 'fchmod';
function FileTimes(AHandle: cint; ATimes: Pointer): cint; cdecl; external 'c' name 'futimes';

procedure RenameFailure(const AError: Integer);
begin
  raise ELWPTRegistryError.CreateStable('state_write_failed',
    'registry rename failed (errno ' + IntToStr(AError) + ')');
end;

function OpenChild(const AParent: THandle; const ALeaf: string;
  const AFlags: Integer): THandle;
begin
  Result := OpenProtectedDescriptorAt(AParent, ALeaf, AFlags or NoFollowFlag
    or NonBlockingFlag);
end;

{$IFDEF DARWIN}
type
  TAccountUUID = array[0..15] of Byte;

function GetAccessList(AFile: cint; AType: cint): Pointer; cdecl;
  external name 'acl_get_fd_np';
function AccessEntry(AList: Pointer; AIndex: cint; out AEntry: Pointer): cint;
  cdecl; external name 'acl_get_entry';
function AccessTag(AEntry: Pointer; out ATag: cint): cint;
  cdecl; external name 'acl_get_tag_type';
function AccessMask(AEntry: Pointer; out AMask: QWord): cint;
  cdecl; external name 'acl_get_permset_mask_np';
function AccessIdentity(AEntry: Pointer): Pointer;
  cdecl; external name 'acl_get_qualifier';
function FreeAccessData(AData: Pointer): cint; cdecl; external name 'acl_free';
function AccountUUID(AUser: uid_t; out AIdentity: TAccountUUID): cint;
  cdecl; external name 'mbr_uid_to_uuid';

{ A macOS access list can grant write access even on a mode 0700 directory.
  Reject grants to other accounts without relying on membership or deny order. }
procedure CheckExtendedAccess(const ADirectory: THandle);
const
  Extended = $100;
  Allow = 1;
  Mutation = $3574; { add file/directory, delete, attributes, ACL, owner }
var
  List, Entry, Identity: Pointer;
  Tag, Cursor: cint;
  Mask: QWord;
  Owner: TAccountUUID;
begin
  List := GetAccessList(ADirectory, Extended);
  if List = nil then
  begin
    if InitC.cerrno = ESysENOENT then Exit;
    RefusePermissions;
  end;
  try
    Cursor := 0;
    while AccessEntry(List, Cursor, Entry) = 0 do
    begin
      Cursor := -1;
      if AccessTag(Entry, Tag) <> 0 then RefusePermissions;
      if Tag <> Allow then Continue;
      if AccessMask(Entry, Mask) <> 0 then RefusePermissions;
      if (Mask and Mutation) = 0 then Continue;
      Identity := AccessIdentity(Entry);
      if Identity = nil then RefusePermissions;
      try
        if (AccountUUID(FpGetEUid, Owner) <> 0)
          or not CompareMem(Identity, @Owner, SizeOf(Owner)) then RefusePermissions;
      finally
        FreeAccessData(Identity);
      end;
    end;
    { Darwin reports EINVAL when the list has no next entry. }
    if InitC.cerrno <> ESysEINVAL then RefusePermissions;
  finally
    FreeAccessData(List);
  end;
end;
{$ENDIF}

{$IFDEF FREEBSD}
function PathLimit(AFile, AName: cint): clong; cdecl; external 'c' name 'fpathconf';
function GetAccessList(AFile, AType: cint): Pointer; cdecl; external 'c' name 'acl_get_fd_np';
function AccessListIsTrivial(AList: Pointer; out ATrivial: cint): cint; cdecl;
  external 'c' name 'acl_is_trivial_np';
function FreeAccessData(AData: Pointer): cint; cdecl; external 'c' name 'acl_free';

{ An NFSv4 access list, as on ZFS, can grant write access even on a mode 0700
  directory. Accept only a list that says no more than the mode. }
procedure CheckExtendedAccess(const ADirectory: THandle);
const
  SupportsNFS4Lists = 64; { _PC_ACL_NFS4 }
  NFS4List = 4; { ACL_TYPE_NFS4 }
var
  List: Pointer;
  Trivial: cint;
begin
  if PathLimit(ADirectory, SupportsNFS4Lists) = 0 then Exit;
  List := GetAccessList(ADirectory, NFS4List);
  if List = nil then RefusePermissions;
  try
    if (AccessListIsTrivial(List, Trivial) <> 0) or (Trivial = 0) then RefusePermissions;
  finally
    FreeAccessData(List);
  end;
end;
{$ENDIF}

procedure CheckOwner(const AInfo: BaseUnix.Stat);
begin
  if (AInfo.st_uid <> FpGetEUid) or ((AInfo.st_mode and SharedWriteMask) <> 0) then
    RefusePermissions;
end;

function CheckedDirectory(const AParent: THandle; const ALeaf: string;
  const ACreate, AOwned: Boolean): THandle;
var
  Entry, Opened: BaseUnix.Stat;
begin
  if StatusAt(AParent, PChar(ALeaf), Entry, NoFollowStatusFlag) <> 0 then
  begin
    if not ACreate then FailWrite;
    { Another writer can create the directory first. Inspect either result. }
    MakeDirectoryAt(AParent, PChar(ALeaf), PrivateDirectoryMode);
    if StatusAt(AParent, PChar(ALeaf), Entry, NoFollowStatusFlag) <> 0 then
      FailWrite;
  end;
  if FpS_ISLNK(Entry.st_mode) then RefuseRegistryLink;
  if not FpS_ISDIR(Entry.st_mode) then FailWrite;
  if AOwned then CheckOwner(Entry);
  Result := OpenChild(AParent, ALeaf, O_RDONLY or DirectoryFlag);
  if Result = NoHandle then FailWrite;
  try
    if (FpFStat(Result, Opened) <> 0) or not FpS_ISDIR(Opened.st_mode)
      or (Entry.st_dev <> Opened.st_dev) or (Entry.st_ino <> Opened.st_ino) then
      FailWrite;
    if AOwned then
    begin
      CheckOwner(Opened);
      {$IF DEFINED(DARWIN) OR DEFINED(FREEBSD)}
      CheckExtendedAccess(Result);
      {$ENDIF}
    end;
  except
    CloseOwned(Result);
    raise;
  end;
end;

function SameDirectory(const ALeft, ARight: THandle): Boolean;
var
  L, R: BaseUnix.Stat;
begin
  Result := (FpFStat(ALeft, L) = 0) and (FpFStat(ARight, R) = 0)
    and (L.st_dev = R.st_dev) and (L.st_ino = R.st_ino);
end;

const
  { On the BSDs, RenameExclusiveAt gives a file both names for a moment. A
    process that stops there leaves them, and the registry must still be able
    to remove or move that file. }
  ExistingLinkLimit = {$IF DEFINED(LINUX) OR DEFINED(DARWIN)}1{$ELSE}2{$ENDIF};

function SameFile(const AParent: THandle; const ALeaf: string;
  const AHandle: THandle; const ALinkLimit: Integer = 1): Boolean;
var
  Entry, Opened: BaseUnix.Stat;
begin
  Result := (StatusAt(AParent, PChar(ALeaf), Entry, NoFollowStatusFlag) = 0)
    and FpS_ISREG(Entry.st_mode) and (Entry.st_nlink <= ALinkLimit)
    and (FpFStat(AHandle, Opened) = 0)
    and (Opened.st_dev = Entry.st_dev) and (Opened.st_ino = Entry.st_ino);
end;

function OpenStage(const AParent: THandle; const ALeaf: string;
  const ALinkLimit: Integer; const AExisting: Boolean): THandle;
begin
  if AExisting then Result := OpenChild(AParent, ALeaf, O_RDONLY)
  else Result := OpenChild(AParent, ALeaf, O_RDWR or O_CREAT or O_EXCL);
  if Result = NoHandle then FailWrite;
  if not SameFile(AParent, ALeaf, Result, ALinkLimit) then
  begin
    CloseOwned(Result);
    FailWrite;
  end;
end;

procedure TLWPTRegistryStage.FlushWrites(const APrivate: Boolean);
var
  Info: BaseUnix.Stat;
begin
  if not APrivate then Exit;
  if (FileMode(Handle, PrivateFileMode) <> 0) or (FpFStat(Handle, Info) <> 0)
    or ((Info.st_mode and PermissionMask) <> PrivateFileMode) or (SyncFile(Handle) <> 0) then
    FailWrite;
end;

procedure TLWPTRegistryStage.StampCompletion;
begin
  if FileTimes(Handle, nil) <> 0 then FailWrite;
end;

function TLWPTRegistryStage.Discard: Boolean;
begin
  Result := FOwned and SameFile(FParent, FLeaf, Handle, FLinkLimit)
    and (UnlinkAt(FParent, PChar(FLeaf), 0) = 0);
  FOwned := False;
end;
{$ENDIF}

{$IFDEF MSWINDOWS}
{ Native opens accept a parent directory HANDLE and one relative component.
  OPEN_REPARSE_POINT opens the link itself so it can be rejected, and a
  directory we hold cannot be renamed until we release it. }
const
  DirectoryOnly = $00000001;
  ListDirectory = $00000001;
  TraverseDirectory = $00000020;
  RenameInformation = 10;
  RenameInformationEx = 65;
  ReplaceIfExists = $00000001;
  PosixSemantics = $00000002;
  StatusNotImplemented = $C0000002;
  StatusInvalidInfoClass = $C0000003;
  StatusInvalidParameter = $C000000D;
  StatusNotSupported = $C00000BB;
  ReadControlAccess = $00020000;
  SystemSID = 'S-1-5-18';
  AdministratorsSID = 'S-1-5-32-544';
  OwnerRightsSID = 'S-1-3-4';
  SynchronousIO = $00000020;
  NonDirectoryOnly = $00000040;
  ObjectCaseInsensitive = $40;
  OpenOnly = 1;
  CreateOnly = 2;
  OpenOrCreate = 3;
  SDDLRevision = 1;
  FileObject = 1;
  OwnerAndDACL = 5;
  MutatingAccess = $500D0156; { generic all/write, delete, write DAC/owner,
    write attributes/EA, delete child, add file or subdirectory }
  OwnerOnly = 'D:P(A;;FA;;;OW)(A;;FA;;;SY)';
  OwnerDirectory = 'D:P(A;OICI;FA;;;OW)(A;OICI;FA;;;SY)';

type
  TChildPurpose = (cpDirectory, cpMoveDirectory, cpStagedFile, cpGuard);

  {$PUSH}{$PACKRECORDS C}
  TRelativeName = record
    Length, MaximumLength: Word;
    Buffer: PWideChar;
  end;
  TNativeAttributes = record
    Length: DWORD;
    RootDirectory: THandle;
    Name: ^TRelativeName;
    Attributes: DWORD;
    SecurityDescriptor, SecurityQoS: Pointer;
  end;
  TNativeStatus = record
    Status, Information: PtrUInt;
  end;
  TRenameInformation = record
    Flags: DWORD;
    Parent: THandle;
    NameLength: DWORD;
    Name: array[0..255] of WideChar;
  end;
  PGrant = ^TGrant;
  TGrant = record
    Kind, Flags: Byte;
    Size: Word;
    Mask: DWORD;
    StartOfSID: DWORD;
  end;
  {$POP}

function NativeOpen(out AFile: THandle; AAccess: DWORD;
  var AAttributes: TNativeAttributes; out AStatus: TNativeStatus;
  AAllocation: Pointer; AFileAttributes, AShare, ADisposition, AOptions: DWORD;
  AEA: Pointer; AEASize: DWORD): LongInt; stdcall; external 'ntdll' name 'NtCreateFile';
function NativeSetInformation(AFile: THandle; out AStatus: TNativeStatus;
  AInfo: Pointer; ASize, AClass: DWORD): LongInt; stdcall;
  external 'ntdll' name 'NtSetInformationFile';
function SecurityString(AString: PWideChar; ARevision: DWORD; out AData: Pointer;
  ASize: Pointer): BOOL; stdcall; external 'advapi32'
  name 'ConvertStringSecurityDescriptorToSecurityDescriptorW';
function ObjectSecurity(AHandle: THandle; AType, AInfo: DWORD; AOwner, AGroup,
  ADACL, ASACL, ADescriptor: Pointer): DWORD; stdcall; external 'advapi32'
  name 'GetSecurityInfo';
function SIDString(ASID: Pointer; out AText: PWideChar): BOOL; stdcall;
  external 'advapi32' name 'ConvertSidToStringSidW';

{ Keep the path and identity local. The failing operation and status
  distinguish a sharing violation from a denied open or rename. }
procedure WindowsWriteError(const AOperation: string; const AStatus: DWORD);
begin
  raise ELWPTRegistryError.CreateStable('state_write_failed',
    AOperation + ' failed (Windows status 0x' + IntToHex(AStatus, 8) + ')');
end;

function SIDText(const ASID: Pointer): UnicodeString;
var
  Text: PWideChar;
begin
  if (ASID = nil) or not SIDString(ASID, Text) then RefusePermissions;
  try
    Result := UnicodeString(Text);
  finally
    Windows.LocalFree(HLOCAL(Text));
  end;
end;

function TokenSID(const AToken: THandle; const AKind: TTokenInformationClass): UnicodeString;
var
  Buffer: array[0..255] of Byte;
  Count: DWORD;
begin
  if not GetTokenInformation(AToken, AKind, @Buffer, SizeOf(Buffer), Count) then
    RefusePermissions;
  { TOKEN_USER and TOKEN_OWNER both begin with a SID pointer. }
  Result := SIDText(PPointer(@Buffer)^);
end;

procedure CheckOwner(const ADirectory: THandle);
var
  Descriptor, Owner: Pointer;
  DACL: PACL;
  Token: THandle;
  UserSID, OwnerSID, Trustee: UnicodeString;
  I: Integer;
  Grant: PGrant;
begin
  if ObjectSecurity(ADirectory, FileObject, OwnerAndDACL, @Owner, nil,
    @DACL, nil, @Descriptor) <> ERROR_SUCCESS then RefusePermissions;
  try
    if (DACL = nil) or not OpenProcessToken(GetCurrentProcess, TOKEN_QUERY,
      Token) then RefusePermissions;
    try
      UserSID := TokenSID(Token, TokenUser);
      OwnerSID := SIDText(Owner);
      if (OwnerSID <> UserSID) and (OwnerSID <> TokenSID(Token, TokenOwner)) then
        RefusePermissions;
    finally
      CloseOwned(Token);
    end;
    for I := 0 to Integer(DACL^.AceCount) - 1 do
    begin
      if not GetAce(DACL, I, Pointer(Grant)) then RefusePermissions;
      if (Grant^.Flags and INHERIT_ONLY_ACE) <> 0 then Continue;
      if Grant^.Kind = ACCESS_DENIED_ACE_TYPE then Continue;
      if Grant^.Kind <> ACCESS_ALLOWED_ACE_TYPE then RefusePermissions;
      if (Grant^.Mask and MutatingAccess) = 0 then Continue;
      Trustee := SIDText(@Grant^.StartOfSID);
      { SYSTEM and local Administrators have machine-level privileges.
        OWNER RIGHTS refers to the owner verified above. }
      if (Trustee <> UserSID) and (Trustee <> OwnerSID)
        and (Trustee <> SystemSID) and (Trustee <> AdministratorsSID)
        and (Trustee <> OwnerRightsSID) then RefusePermissions;
    end;
  finally
    Windows.LocalFree(HLOCAL(Descriptor));
  end;
end;

function OpenChild(const AParent: THandle; const ALeaf: string;
  const APurpose: TChildPurpose; const ACreate, AOwned: Boolean): THandle;
var
  IsDirectory: Boolean;
  Attributes: TNativeAttributes;
  Name: TRelativeName;
  Status: TNativeStatus;
  Native, Security: UnicodeString;
  Access, Options, Disposition, Share: DWORD;
  OpenStatus: LongInt;
  Information: TByHandleFileInformation;
begin
  Native := UnicodeString(ALeaf);
  if (Length(Native) = 0) or (Length(Native) > 255) then FailWrite;
  Name.Length := Length(Native) * SizeOf(WideChar);
  Name.MaximumLength := Name.Length;
  Name.Buffer := PWideChar(Native);
  FillChar(Attributes, SizeOf(Attributes), 0);
  Attributes.Length := SizeOf(Attributes);
  Attributes.RootDirectory := AParent;
  Attributes.Name := @Name;
  Attributes.Attributes := ObjectCaseInsensitive;
  Access := ReadAttributes or SYNCHRONIZE;
  Share := FILE_SHARE_READ or FILE_SHARE_WRITE;
  Options := OpenReparsePoint or SynchronousIO;
  Disposition := OpenOnly;
  IsDirectory := APurpose in [cpDirectory, cpMoveDirectory];
  if IsDirectory then
  begin
    Options := Options or DirectoryOnly;
    Access := Access or TraverseDirectory;
    if APurpose = cpMoveDirectory then Access := Access or DeleteAccess;
    { A metadata-only open does not participate in normal share checks.
      Request directory read access when holding an owned directory. }
    if AOwned then Access := Access or ReadControlAccess or ListDirectory
    else Share := Share or FILE_SHARE_DELETE;
    if ACreate then Disposition := OpenOrCreate;
    Security := OwnerDirectory;
  end
  else if APurpose = cpGuard then
  begin
    Options := Options or NonDirectoryOnly;
    Access := Access or GENERIC_READ or GENERIC_WRITE;
    Disposition := OpenOrCreate;
    Security := OwnerOnly;
  end
  else
  begin
    Options := Options or NonDirectoryOnly;
    Access := Access or DeleteAccess;
    Share := FILE_SHARE_READ;
    if ACreate then
    begin
      Access := Access or GENERIC_WRITE;
      Disposition := CreateOnly;
    end;
    Security := OwnerOnly;
  end;
  if ACreate and not SecurityString(PWideChar(Security), SDDLRevision,
    Attributes.SecurityDescriptor, nil) then RefusePermissions;
  try
    OpenStatus := NativeOpen(Result, Access, Attributes, Status, nil,
      FILE_ATTRIBUTE_NORMAL, Share, Disposition, Options, nil, 0);
    if OpenStatus < 0 then
    begin
      if IsDirectory then
        WindowsWriteError('opening a registry directory', DWORD(OpenStatus))
      else
        WindowsWriteError('opening a registry file', DWORD(OpenStatus));
    end;
  finally
    if Attributes.SecurityDescriptor <> nil then
      Windows.LocalFree(HLOCAL(Attributes.SecurityDescriptor));
  end;
  try
    if not GetFileInformationByHandle(Result, Information) then
      WindowsWriteError('reading registry file attributes', Windows.GetLastError);
    if (Information.dwFileAttributes and FILE_ATTRIBUTE_REPARSE_POINT) <> 0 then
      RefuseRegistryLink;
    if ((Information.dwFileAttributes and FILE_ATTRIBUTE_DIRECTORY) <> 0)
      <> IsDirectory then FailWrite;
    if IsDirectory and AOwned then CheckOwner(Result);
    if not IsDirectory and (Information.nNumberOfLinks <> 1) then FailWrite;
  except
    CloseOwned(Result);
    raise;
  end;
end;

function CheckedDirectory(const AParent: THandle; const ALeaf: string;
  const ACreate, AOwned: Boolean): THandle;
begin
  Result := OpenChild(AParent, ALeaf, cpDirectory, ACreate, AOwned);
end;

function OpenStage(const AParent: THandle; const ALeaf: string;
  const AExisting: Boolean): THandle;
begin
  Result := OpenChild(AParent, ALeaf, cpStagedFile, not AExisting, True);
end;

procedure MoveStage(const AHandle, ATarget: THandle; const ALeaf: string;
  const AReplace: Boolean);
var
  Info: TRenameInformation;
  Status: TNativeStatus;
  MoveStatus: LongInt;
  Native: UnicodeString;
begin
  Native := UnicodeString(ALeaf);
  if (Length(Native) = 0) or (Length(Native) > High(Info.Name)) then FailWrite;
  FillChar(Info, SizeOf(Info), 0);
  Info.Parent := ATarget;
  Info.NameLength := Length(Native) * SizeOf(WideChar);
  Move(Native[1], Info.Name[0], Info.NameLength);
  if AReplace then
  begin
    { Keep old readers on their original file while new opens see the
      replacement. Only older systems and file systems that reject the
      extended rename need the ordinary handle-relative operation. }
    Info.Flags := ReplaceIfExists or PosixSemantics;
    MoveStatus := NativeSetInformation(AHandle, Status, @Info, SizeOf(Info),
      RenameInformationEx);
    if MoveStatus >= 0 then Exit;
    case DWORD(MoveStatus) of
      StatusNotImplemented, StatusInvalidInfoClass, StatusInvalidParameter,
      StatusNotSupported: Info.Flags := ReplaceIfExists;
    else
      WindowsWriteError('replacing a registry file', DWORD(MoveStatus));
    end;
  end;
  MoveStatus := NativeSetInformation(AHandle, Status, @Info, SizeOf(Info),
    RenameInformation);
  if MoveStatus < 0 then
    WindowsWriteError('renaming a registry file', DWORD(MoveStatus));
end;

procedure TLWPTRegistryStage.FlushWrites(const APrivate: Boolean);
begin
  { Handle-relative renames have no MoveFileEx write-through flag. Flush
    newly staged bytes before publishing the name, including uploads. }
  if not FlushFileBuffers(Handle) then
    WindowsWriteError('flushing a registry file', Windows.GetLastError);
end;

procedure TLWPTRegistryStage.StampCompletion;
var
  NowUTC: TFileTime;
begin
  GetSystemTimeAsFileTime(NowUTC);
  if not SetFileTime(Handle, nil, nil, @NowUTC) then
    WindowsWriteError('updating a registry file time', Windows.GetLastError);
  FlushWrites(False);
end;

function TLWPTRegistryStage.Discard: Boolean;
begin
  Result := FOwned and MarkFileForRemoval(Handle);
  FOwned := False;
end;
{$ENDIF}


function OpenDirectory(const ARoot, APath: string; const ACreate: Boolean;
  const ACreateRoot: Boolean = False): THandle;
var
  Root, Path, Leaf, Prefix: string;
  Current, Next: THandle;
  Start, Index: Integer;
  Owned: Boolean;
begin
  Root := DirectoryName(ARoot);
  Path := DirectoryName(APath);
  if not PathContains(Root, Path) then FailWrite;
  {$IFDEF UNIX}
  Current := OpenProtectedDescriptor('/', O_RDONLY or DirectoryFlag);
  Index := 2;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Prefix := IncludeTrailingPathDelimiter(ExtractFileDrive(Path));
  if (Length(Prefix) < 3) or (Length(Root) < Length(Prefix)) then FailWrite;
  Current := Windows.CreateFileW(PWideChar(UnicodeString(Prefix)),
    ReadAttributes, FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE,
    nil, OPEN_EXISTING, BackupSemantics or OpenReparsePoint, 0);
  Index := Length(Prefix) + 1;
  {$ENDIF}
  if Current = NoHandle then FailWrite;
  try
    while Index <= Length(Path) do
    begin
      Start := Index;
      while (Index <= Length(Path)) and (Path[Index] <> PathDelim) do Inc(Index);
      Prefix := Copy(Path, 1, Index - 1);
      Leaf := Copy(Path, Start, Index - Start);
      if LeafName(Leaf) <> Leaf then FailWrite;
      Owned := Length(Prefix) >= Length(Root);
      Next := CheckedDirectory(Current, Leaf, ACreateRoot or
        (ACreate and (Length(Prefix) > Length(Root))), Owned);
      CloseOwned(Current);
      Current := Next;
      Inc(Index);
    end;
    Result := Current;
  except
    CloseOwned(Current);
    raise;
  end;
end;

procedure EnsureRegistryDirectory(const ARoot, ADirectory: string);
begin
  CloseOwned(OpenDirectory(ARoot, ADirectory, True));
end;

{ Check the directory layout, without enumerating resource files. Only
  audit dates and lease keys have names that are not known in advance. }
procedure CheckRegistryDirectories(const ARoot: string; const AInitialize: Boolean);
const
  Layout: array[0..24] of string = (
    'keys', 'objects', 'objects/sha256', 'records', 'records/sha256',
    'snapshots', 'snapshots/sha256', 'checkpoints', 'checkpoints/renewals',
    'checkpoints/renewals/sha256', 'indexes', 'indexes/sha256', 'state',
    'locks', 'locks/sha256', 'tmp', 'rotations', 'incoming', 'incoming/sha256',
    'auth', 'auth/tokens', 'auth/tmp', 'audit', 'proofs', 'proofs/sha256');
var
  Root, Name, Path: string;

  procedure CheckDirectory(const APath: string; const ADepth: Integer;
    const ALease: Boolean);
  var
    Search: TSearchRec;
  begin
    if IsDirSymlinkOrJunction(APath) then RefuseRegistryLink;
    if not DirectoryExists(APath) then Exit;
    try
      CloseOwned(OpenDirectory(Root, APath, False));
    except
      on E: ELWPTRegistryError do
      begin
        { Single-use upload keys can retire during this scan. }
        if ALease and not DirectoryExists(APath)
          and not IsDirSymlinkOrJunction(APath) then Exit;
        raise;
      end;
    end;
    if ADepth = 0 then Exit;
    if SysUtils.FindFirst(IncludeTrailingPathDelimiter(APath) + '*',
      faAnyFile or faSymLink, Search) <> 0 then Exit;
    try
      repeat
        if (Search.Name = '.') or (Search.Name = '..') then Continue;
        if (Search.Attr and (faDirectory or faSymLink)) = 0 then Continue;
        CheckDirectory(IncludeTrailingPathDelimiter(APath) + Search.Name,
          ADepth - 1, ALease);
      until SysUtils.FindNext(Search) <> 0;
    finally
      SysUtils.FindClose(Search);
    end;
  end;

begin
  Root := DirectoryName(ARoot);
  CloseOwned(OpenDirectory(Root, Root, False, AInitialize));
  for Name in Layout do
  begin
    Path := IncludeTrailingPathDelimiter(Root)
      + StringReplace(Name, '/', PathDelim, [rfReplaceAll]);
    if Name = 'audit' then CheckDirectory(Path, 3, False)
    else if Name = 'locks/sha256' then CheckDirectory(Path, 3, True)
    else CheckDirectory(Path, 0, False);
  end;
end;

class function TLWPTRegistryStage.Open(const ARoot, APath: string;
  const AExisting: Boolean): TLWPTRegistryStage;
var
  Parent, StreamHandle: THandle;
  Path, Leaf: string;
  {$IFDEF UNIX}
  LinkLimit: Integer;
  {$ENDIF}
begin
  Path := ExpandFileName(APath);
  Leaf := LeafName(Path);
  Parent := OpenDirectory(ARoot, ExtractFileDir(Path), not AExisting);
  StreamHandle := NoHandle;
  try
    {$IFDEF UNIX}
    LinkLimit := 1;
    if AExisting then LinkLimit := ExistingLinkLimit;
    StreamHandle := OpenStage(Parent, Leaf, LinkLimit, AExisting);
    {$ELSE}
    StreamHandle := OpenStage(Parent, Leaf, AExisting);
    {$ENDIF}
    Result := TLWPTRegistryStage.Create(StreamHandle);
    {$IFDEF UNIX}
    Result.FLinkLimit := LinkLimit;
    {$ENDIF}
    Result.FParent := Parent;
    Result.FOwned := True;
    Parent := NoHandle;
    StreamHandle := NoHandle;
    Result.FRoot := ARoot;
    Result.FPath := Path;
    Result.FLeaf := Leaf;
  finally
    CloseOwned(StreamHandle);
    CloseOwned(Parent);
  end;
end;

destructor TLWPTRegistryStage.Destroy;
begin
  CloseOwned(Handle);
  CloseOwned(FParent);
  inherited Destroy;
end;

procedure TLWPTRegistryStage.Commit(const ADestination: string;
  const AReplace: Boolean; const AGate: TSHA256Progress);
var
  Destination, TargetLeaf: string;
  Target: THandle;
  {$IFDEF UNIX}
  Existing: BaseUnix.Stat;
  Check: THandle;
  {$ENDIF}
begin
  if not FOwned then FailWrite;
  Destination := ExpandFileName(ADestination);
  TargetLeaf := LeafName(Destination);
  {$IF DEFINED(REGISTRY_TESTING) AND DEFINED(MSWINDOWS)}
  { Opening the Windows directory denies delete sharing, so the junction
    fixture needs to move it before the handle is acquired. }
  if Assigned(RegistryBeforeCommitForTesting) then
    RegistryBeforeCommitForTesting(Destination);
  {$ENDIF}
  Target := OpenDirectory(FRoot, ExtractFileDir(Destination), True);
  try
    {$IFDEF UNIX}
    {$IFDEF REGISTRY_TESTING}
    if Assigned(RegistryBeforeCommitForTesting) then
      RegistryBeforeCommitForTesting(Destination);
    {$ENDIF}
    { A detached directory is still safe to address by descriptor. Refuse
      to report activation if either name has already moved. }
    Check := OpenDirectory(FRoot, ExtractFileDir(FPath), False);
    try
      if not SameDirectory(FParent, Check) then FailWrite;
    finally
      CloseOwned(Check);
    end;
    Check := OpenDirectory(FRoot, ExtractFileDir(Destination), False);
    try
      if not SameDirectory(Target, Check) then FailWrite;
    finally
      CloseOwned(Check);
    end;
    if not SameFile(FParent, FLeaf, Handle, FLinkLimit) then FailWrite;
    if (StatusAt(Target, PChar(TargetLeaf), Existing, NoFollowStatusFlag) = 0)
      and FpS_ISLNK(Existing.st_mode) then RefuseRegistryLink;
    {$ENDIF}
    { The mirror checks its deadline after staging and directory checks,
      immediately before activation. }
    if Assigned(AGate) then AGate;
    {$IFDEF UNIX}
    if AReplace then
    begin
      if RenameAt(FParent, PChar(FLeaf), Target, PChar(TargetLeaf)) <> 0 then
        RenameFailure(InitC.cerrno);
    end
    else if not RenameExclusiveAt(FParent, PChar(FLeaf), Target,
      PChar(TargetLeaf)) then RenameFailure(FpGetErrNo);
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    MoveStage(Handle, Target, TargetLeaf, AReplace);
    {$ENDIF}
    FOwned := False;
  finally
    CloseOwned(Target);
  end;
end;

procedure RegistryWriteBytes(const ARoot, ADestination, ATemporaryRoot: string;
  const ABytes: TBytes; const AReplace, APrivate: Boolean;
  const AGate: TSHA256Progress);
var
  Stage: TLWPTRegistryStage;
  Temporary: string;
begin
  Temporary := MakeSiblingTmpPath(IncludeTrailingPathDelimiter(ATemporaryRoot)
    + 'state', 'registry');
  Stage := TLWPTRegistryStage.Open(ARoot, Temporary);
  try
    try
      if Length(ABytes) > 0 then Stage.WriteBuffer(ABytes[0], Length(ABytes));
      Stage.FlushWrites(APrivate);
      Stage.Commit(ADestination, AReplace, AGate);
    except
      Stage.Discard;
      raise;
    end;
  finally
    Stage.Free;
  end;
end;

procedure RegistryMoveFile(const ARoot, ASource, ADestination: string);
var
  Stage: TLWPTRegistryStage;
begin
  Stage := TLWPTRegistryStage.Open(ARoot, ASource, True);
  try
    Stage.Commit(ADestination, False);
  finally
    Stage.Free;
  end;
end;

function TryRemoveRegistryFile(const ARoot, APath: string): Boolean;
var
  Stage: TLWPTRegistryStage;
  {$IFDEF UNIX}
  Info: BaseUnix.Stat;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Attributes: DWORD;
  {$ENDIF}
begin
  { Only absence counts as successful cleanup. Inspect the entry itself,
    then let the held parent and file handles govern the removal. }
  {$IFDEF UNIX}
  if FpLStat(APath, Info) <> 0 then Exit(FpGetErrNo = ESysENOENT);
  if FpS_ISLNK(Info.st_mode) then RefuseRegistryLink;
  if not FpS_ISREG(Info.st_mode) then Exit(False);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Attributes := Windows.GetFileAttributesW(PWideChar(WindowsExtendedPath(APath)));
  if Attributes = INVALID_FILE_ATTRIBUTES then
    Exit(Windows.GetLastError in [ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND]);
  if (Attributes and FILE_ATTRIBUTE_REPARSE_POINT) <> 0 then RefuseRegistryLink;
  if (Attributes and FILE_ATTRIBUTE_DIRECTORY) <> 0 then Exit(False);
  {$ENDIF}
  try
    Stage := TLWPTRegistryStage.Open(ARoot, APath, True);
    try
      Result := Stage.Discard;
    finally
      Stage.Free;
    end;
  except
    on E: ELWPTRegistryError do
    begin
      if RegistryErrorCode(E.Message) <> 'state_write_failed' then raise;
      Result := False;
    end;
  end;
end;

procedure RegistryRemoveFile(const ARoot, APath: string);
begin
  if not TryRemoveRegistryFile(ARoot, APath) then FailWrite;
end;

procedure ClearRegistryDirectory(const ARoot, APath: string;
  const AProgress: TSHA256Progress; const ARemove: Boolean);
var
  Search: TSearchRec;
  Directory, Child, Leaf: string;
  Parent, Opened: THandle;
begin
  Directory := DirectoryName(APath);
  if IsDirSymlinkOrJunction(Directory) then RefuseRegistryLink;
  if not DirectoryExists(Directory) then Exit;
  Leaf := LeafName(Directory);
  Parent := OpenDirectory(ARoot, ExtractFileDir(Directory), False);
  try
    Opened := CheckedDirectory(Parent, Leaf, False, True);
    try
      if SysUtils.FindFirst(IncludeTrailingPathDelimiter(Directory) + '*',
        faAnyFile or faSymLink, Search) = 0 then
      try
        repeat
          if Assigned(AProgress) then AProgress;
          if (Search.Name = '.') or (Search.Name = '..') then Continue;
          Child := IncludeTrailingPathDelimiter(Directory) + Search.Name;
          if IsDirSymlinkOrJunction(Child) then RefuseRegistryLink;
          if (Search.Attr and faDirectory) <> 0 then
            ClearRegistryDirectory(ARoot, Child, AProgress, True)
          else RegistryRemoveFile(ARoot, Child);
        until SysUtils.FindNext(Search) <> 0;
      finally
        SysUtils.FindClose(Search);
      end;
      if not ARemove then Exit;
      {$IFDEF UNIX}
      if UnlinkAt(Parent, PChar(Leaf), RemoveDirectoryFlag) <> 0 then FailWrite;
      {$ENDIF}
      {$IFDEF MSWINDOWS}
      { Open for deletion only after all children are gone, so traversal
        of their parents can keep denying delete sharing. }
      CloseOwned(Opened);
      Opened := NoHandle;
      Opened := OpenChild(Parent, Leaf, cpMoveDirectory, False, True);
      if not MarkFileForRemoval(Opened) then FailWrite;
      {$ENDIF}
    finally
      CloseOwned(Opened);
    end;
  finally
    CloseOwned(Parent);
  end;
end;

type
  TRegistryLeaseStorage = class(TInterfacedObject, ILWPTLeaseStorage)
  private
    FRoot: string;
  public
    function OpenGuard(const APath: string; const ACreateKey: Boolean;
      out AAbsent: Boolean): THandle;
    function GuardNamesPath(const AHandle: THandle; const APath: string): Boolean;
    procedure WriteState(const APath, ATemporaryRoot: string; ALines: TStringList);
    procedure RemoveState(const APath: string);
    function Detach(const APath, AQuarantine: string): Boolean;
    procedure RemoveRetired(const APath: string);
  end;

function RegistryLeaseCoordinator(const ARoot: string): TLWPTProducerLeaseCoordinator;
var
  Storage: TRegistryLeaseStorage;
begin
  Storage := TRegistryLeaseStorage.Create;
  Storage.FRoot := ARoot;
  Result := TLWPTProducerLeaseCoordinator.Create(
    IncludeTrailingPathDelimiter(ARoot) + 'locks', Storage);
end;

function TRegistryLeaseStorage.OpenGuard(const APath: string;
  const ACreateKey: Boolean; out AAbsent: Boolean): THandle;
var
  Parent: THandle;
  Leaf: string;
begin
  { A missing key raises here, like every other refusal of this storage. }
  AAbsent := False;
  Leaf := LeafName(APath);
  Parent := OpenDirectory(FRoot, ExtractFileDir(APath), ACreateKey);
  try
    {$IFDEF UNIX}
    Result := OpenChild(Parent, Leaf, O_RDWR or O_CREAT);
    if (Result = NoHandle) or not SameFile(Parent, Leaf, Result) then
    begin
      CloseOwned(Result);
      FailWrite;
    end;
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    Result := OpenChild(Parent, Leaf, cpGuard, True, True);
    {$ENDIF}
  finally
    CloseOwned(Parent);
  end;
end;

function TRegistryLeaseStorage.GuardNamesPath(const AHandle: THandle;
  const APath: string): Boolean;
{$IFDEF UNIX}
var
  Parent: THandle;
{$ENDIF}
begin
  {$IFDEF UNIX}
  { A key detached and created again after the open leaves the handle on a
    guard the key no longer names. }
  try
    Parent := OpenDirectory(FRoot, ExtractFileDir(APath), False);
  except
    { The key is gone. A directory permission or link refusal must still
      reach the operator. }
    on E: ELWPTRegistryError do
    begin
      if RegistryErrorCode(E.Message) <> 'state_write_failed' then raise;
      Exit(False);
    end;
  end;
  try
    Result := SameFile(Parent, LeafName(APath), AHandle);
  finally
    CloseOwned(Parent);
  end;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  { Windows refuses to move a directory while a handle inside it is open,
    so an open guard cannot be detached from its key. }
  Result := True;
  {$ENDIF}
end;

procedure TRegistryLeaseStorage.WriteState(const APath, ATemporaryRoot: string;
  ALines: TStringList);
begin
  RegistryWriteBytes(FRoot, APath, ATemporaryRoot, BytesOf(ALines.Text));
end;

procedure TRegistryLeaseStorage.RemoveState(const APath: string);
begin
  try
    TryRemoveRegistryFile(FRoot, APath);
  except
    { Diagnostic residue cannot keep the kernel guard locked. }
  end;
end;

function TRegistryLeaseStorage.Detach(const APath, AQuarantine: string): Boolean;
var
  Parent: THandle;
  FromName, ToName: string;
  {$IFDEF MSWINDOWS}
  Held: THandle;
  {$ENDIF}
begin
  FromName := LeafName(APath);
  ToName := LeafName(AQuarantine);
  if ExtractFileDir(APath) <> ExtractFileDir(AQuarantine) then FailWrite;
  Parent := OpenDirectory(FRoot, ExtractFileDir(APath), False);
  try
    {$IFDEF UNIX}
    if not RenameExclusiveAt(Parent, PChar(FromName), Parent, PChar(ToName)) then
      Exit(False);
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    try
      Held := OpenChild(Parent, FromName, cpMoveDirectory, False, True);
      try
        MoveStage(Held, Parent, ToName, False);
      finally
        CloseOwned(Held);
      end;
    except
      { Let the coordinator reacquire the guard on contention. A directory
        permission or link refusal must still reach the operator. }
      on E: ELWPTRegistryError do
      begin
        if RegistryErrorCode(E.Message) <> 'state_write_failed' then raise;
        Exit(False);
      end;
    end;
    {$ENDIF}
  finally
    CloseOwned(Parent);
  end;
  Result := True;
end;

procedure TRegistryLeaseStorage.RemoveRetired(const APath: string);
begin
  ClearRegistryDirectory(FRoot, APath, nil, True);
end;

end.

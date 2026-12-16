{ LWPT.Scaffold — reserve init's destinations before changing any contents.
  Parent handles stay open through writes and rollback. }
unit LWPT.Scaffold;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,
  SysUtils,

  LWPT.Core;

type
  TLWPTScaffoldFiles = class
  private type
    TLWPTReservation = record
      Path: string;
      Parent: Integer;
      Directory, Created, Modified, AppendOnly, Ready: Boolean;
      Stream: TLWPTProtectedFileStream;
      Original, Expected: string;
    end;
  private
    FRoot: string;
    FItems: array of TLWPTReservation;
    FCommitted: Boolean;
    function OpenItem(const APath: string; AParent: Integer;
      ADirectory, ACreate, AAppend, AReadOnly: Boolean): Integer;
    function DirectoryIndex(const APath: string): Integer;
    function StillOurs(AIndex: Integer): Boolean;
    procedure WriteContents(AStream: TStream; const AText: string;
      AAppend: Boolean);
    {$IFDEF UNIX}
    function RemoveOwned(AIndex: Integer): Boolean;
    {$ENDIF}
    procedure Rollback(AIndex: Integer);
  public
    constructor Create(const AProjectRoot: string);
    destructor Destroy; override;
    procedure EnsureDirectory(const APath: string);
    function ReserveInput(const APath: string): string;
    function Reserve(const APath: string; AExisted: Boolean;
      AAppend: Boolean = False; AReadOnly: Boolean = False): TStream;
    procedure CheckReservations(const ALast: TStream = nil);
    procedure Replace(AStream: TStream; const AText: string);
    procedure Append(AStream: TStream; const AText: string);
    procedure CommitNewManifest(const AName, AText: string);
    procedure Commit;
  end;

{$IF defined(INSTALL_TESTING) and defined(UNIX)}
type
  TLWPTScaffoldStage = (ssDirectoryCreated, ssChecked, ssReserved);
var
  ScaffoldTestHook: procedure(const APath: string; const AStage: TLWPTScaffoldStage);
{$ENDIF}

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$IFDEF LINUX}
  Syscall,
  {$ENDIF}
  Unix;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Windows;
  {$ENDIF}

const
  {$I LWPT.FileFlags.inc}
  {$IFDEF UNIX}
  CloseOnExec = 1;
  { The destination must be absent at the instant of the rename. }
  {$IFDEF DARWIN}
  NoReplaceFlag = $00000004;  { RENAME_EXCL }

function RenameExclusive(AFrom: cint; AName: PChar; ATo: cint; ATarget: PChar;
  AFlags: cuint): cint; cdecl; external 'c' name 'renameatx_np';
  {$ELSE}
  NoReplaceFlag = 1;  { RENAME_NOREPLACE }

  {$IF defined(LINUX) and (defined(CPUAARCH64) or defined(CPUX86_64))}
{ The arm64 cross sysroot predates the libc wrapper for renameat2. The
  FPC 3.2.2 Linux x86-64 syscall unit also predates its syscall constant. }
function RenameExclusive(AFrom: cint; AName: PChar; ATo: cint; ATarget: PChar;
  AFlags: cuint): cint;
const
  {$IF declared(syscall_nr_renameat2)}
  RenameNumber = syscall_nr_renameat2;
  {$ELSE}
  RenameNumber = 316;  { Linux x86-64 }
  {$ENDIF}
begin
  Result := Do_SysCall(RenameNumber, AFrom, TSysParam(AName), ATo,
    TSysParam(ATarget), AFlags);
end;
  {$ELSE}
function RenameExclusive(AFrom: cint; AName: PChar; ATo: cint; ATarget: PChar;
  AFlags: cuint): cint; cdecl; external 'c' name 'renameat2';
  {$ENDIF}
  {$ENDIF}

function OpenAt(ADirectory: cint; APath: PChar; AFlags: cint): cint;
  cdecl; varargs; external 'c' name 'openat';
function MakeDirectoryAt(ADirectory: cint; APath: PChar; AMode: mode_t): cint;
  cdecl; external 'c' name 'mkdirat';
function UnlinkAt(ADirectory: cint; APath: PChar; AFlags: cint): cint;
  cdecl; external 'c' name 'unlinkat';
function RenameAt(AFrom: cint; AName: PChar; ATo: cint; ATarget: PChar): cint;
  cdecl; external 'c' name 'renameat';
function StatusAt(ADirectory: cint; AName: PChar; var AInfo: BaseUnix.Stat;
  AFlags: cint): cint; cdecl; external 'c' name 'fstatat';
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  DeleteAccess = $00010000;
  FileRenameInfoClass = 3;
  FileDispositionInfoClass = 4;

function SetDisposition(AFile: THandle; AClass: DWORD; AInfo: Pointer;
  ASize: DWORD): BOOL; stdcall; external 'kernel32' name 'SetFileInformationByHandle';
  {$ENDIF}

constructor TLWPTScaffoldFiles.Create(const AProjectRoot: string);
begin
  inherited Create;
  FRoot := ExcludeTrailingPathDelimiter(ExpandFileName(AProjectRoot));
  OpenItem(FRoot, -1, True, False, False, True);
end;

function ReadContents(AStream: TStream): string;
begin
  AStream.Position := 0;
  SetLength(Result, AStream.Size);
  if Result <> '' then AStream.ReadBuffer(Result[1], Length(Result));
  AStream.Position := 0;
end;

{ Confirm both the type and number of names on the opened file. Truncating
  or appending through a second hard link would also edit the other name. }
function TLWPTScaffoldFiles.StillOurs(AIndex: Integer): Boolean;
var
  Item: TLWPTReservation;
  {$IFDEF UNIX}
  Info, Named: BaseUnix.Stat;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Info: TByHandleFileInformation;
  {$ENDIF}
begin
  Item := FItems[AIndex];
  if (Item.Parent >= 0) and not StillOurs(Item.Parent) then Exit(False);
  {$IFDEF UNIX}
  Result := (FpFStat(Item.Stream.Handle, Info) = 0)
    and (FpLstat(Item.Path, Named) = 0)
    and (Named.st_dev = Info.st_dev) and (Named.st_ino = Info.st_ino)
    and ((Item.Directory and FpS_ISDIR(Info.st_mode))
      or (not Item.Directory and FpS_ISREG(Info.st_mode)
        and (Info.st_nlink = 1)));
  if Result and (Item.Parent >= 0) then
    Result := (StatusAt(FItems[Item.Parent].Stream.Handle,
      PChar(ExtractFileName(Item.Path)), Named, NoFollowStatusFlag) = 0)
      and (Named.st_dev = Info.st_dev) and (Named.st_ino = Info.st_ino);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  { Parent and file handles deny rename/delete sharing until released. }
  Result := Windows.GetFileInformationByHandle(Item.Stream.Handle, Info)
    and ((Info.dwFileAttributes and FILE_ATTRIBUTE_REPARSE_POINT) = 0)
    and (((Info.dwFileAttributes and FILE_ATTRIBUTE_DIRECTORY) <> 0)
      = Item.Directory)
    and (Item.Directory or ((Info.nNumberOfLinks = 1)
      and (Windows.GetFileType(Item.Stream.Handle) = FILE_TYPE_DISK)));
  {$ENDIF}
  if Result and Item.Ready and not Item.Directory then
    Result := (Item.Stream.Size = Length(Item.Expected))
      and (ReadContents(Item.Stream) = Item.Expected);
end;

function TLWPTScaffoldFiles.OpenItem(const APath: string; AParent: Integer;
  ADirectory, ACreate, AAppend, AReadOnly: Boolean): Integer;
var
  Handle: THandle;
  {$IFDEF UNIX}
  Flags, ParentHandle: cint;
  Leaf: string;
  Before, Opened: BaseUnix.Stat;
  CreatedDirectory: Boolean;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Access, Mode, Flags, Sharing: DWORD;
  Native: UnicodeString;
  {$ENDIF}

  procedure Refuse;
  begin
    raise EManifestError.CreateFmt(
      'cannot reserve "%s" for initialization. Check permissions, links and concurrent edits.',
      [APath]);
  end;

begin
  {$IFDEF UNIX}
  CreatedDirectory := False;
  if AParent < 0 then
    Handle := OpenProtectedDescriptor(FRoot, O_RDONLY or DirectoryFlag or NoFollowFlag)
  else
  begin
    ParentHandle := FItems[AParent].Stream.Handle;
    Leaf := ExtractFileName(APath);
    if not ACreate and (FpLstat(APath, Before) <> 0) then Refuse;
    Flags := NoFollowFlag or NonBlockingFlag;
    if ADirectory then
    begin
      Flags := Flags or O_RDONLY or DirectoryFlag;
      if ACreate then
      begin
        if MakeDirectoryAt(ParentHandle, PChar(Leaf), &777) <> 0 then Refuse;
        CreatedDirectory := StatusAt(ParentHandle, PChar(Leaf), Before,
          NoFollowStatusFlag) = 0;
        if not CreatedDirectory then
        begin
          WriteLn(StdErr, 'warning: inspect new directory "', APath, '"');
          Refuse;
        end;
        {$IFDEF INSTALL_TESTING}
        if Assigned(ScaffoldTestHook) then ScaffoldTestHook(APath, ssDirectoryCreated);
        {$ENDIF}
      end;
    end
    else
    begin
      if AReadOnly then Flags := Flags or O_RDONLY
      else Flags := Flags or O_RDWR;
      if ACreate then Flags := Flags or O_CREAT or O_EXCL;
      if AAppend then Flags := Flags or O_APPEND;
    end;
    BeginProcessHandleSetup;
    try
      Handle := OpenAt(ParentHandle, PChar(Leaf), Flags, cint(&666));
      if (Handle < 0) and AAppend and not ACreate then
      begin
        AReadOnly := True;
        Handle := OpenAt(ParentHandle, PChar(Leaf),
          NoFollowFlag or NonBlockingFlag or O_RDONLY);
      end;
      if (Handle >= 0) and (FpFcntl(Handle, F_SETFD, CloseOnExec) <> 0) then
      begin
        FpClose(Handle);
        Handle := -1;
      end;
    finally
      EndProcessHandleSetup;
    end;
  end;
  if Handle = -1 then
  begin
    if CreatedDirectory then
      if (StatusAt(ParentHandle, PChar(Leaf), Opened, NoFollowStatusFlag) <> 0)
         or (Before.st_dev <> Opened.st_dev) or (Before.st_ino <> Opened.st_ino)
         or (UnlinkAt(ParentHandle, PChar(Leaf), RemoveDirectoryFlag) <> 0) then
        WriteLn(StdErr, 'warning: inspect new directory "', APath, '"');
    Refuse;
  end;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Native := WindowsExtendedPath(APath);
  Flags := OpenReparsePoint;
  Mode := OPEN_EXISTING;
  Sharing := FILE_SHARE_READ;
  if ADirectory then
  begin
    if ACreate and not Windows.CreateDirectoryW(PWideChar(Native), nil) then
      Refuse;
    Flags := Flags or BackupSemantics;
    Access := ReadAttributes;
    Sharing := Sharing or FILE_SHARE_WRITE;
  end
  else
  begin
    Access := GENERIC_READ;
    if not AReadOnly then Access := Access or GENERIC_WRITE;
    if ACreate then Mode := CREATE_NEW;
  end;
  if ACreate then Access := Access or DeleteAccess;
  Handle := Windows.CreateFileW(PWideChar(Native), Access, Sharing, nil,
    Mode, Flags, 0);
  if (Handle = THandle(INVALID_HANDLE_VALUE)) and AAppend and not ACreate then
    Handle := Windows.CreateFileW(PWideChar(Native), GENERIC_READ, Sharing, nil,
      Mode, Flags, 0);
  if Handle = THandle(INVALID_HANDLE_VALUE) then
  begin
    if ACreate and ADirectory then
      WriteLn(StdErr, 'warning: inspect new directory "', APath, '"');
    Refuse;
  end;
  {$ENDIF}
  Result := Length(FItems);
  SetLength(FItems, Result + 1);
  FItems[Result].Stream := TLWPTProtectedFileStream.Create(Handle);
  FItems[Result].Path := APath;
  FItems[Result].Parent := AParent;
  FItems[Result].Directory := ADirectory;
  {$IFDEF UNIX}
  { A replacement opened between mkdir and openat is never ours to
    roll back, even when the name now points at that same handle. }
  if (not ACreate or CreatedDirectory) and (AParent >= 0) then
    if (FpFStat(Handle, Opened) <> 0) or (Before.st_dev <> Opened.st_dev)
       or (Before.st_ino <> Opened.st_ino) then Refuse;
  {$ENDIF}
  FItems[Result].Created := ACreate;
  if not StillOurs(Result) then Refuse;
  {$IFDEF UNIX}
  { Serialize read/append and forced replacement with other init writers.
    O_APPEND additionally preserves unrelated appends between read and write. }
  if not ADirectory then
  begin
    if AReadOnly then Flags := LOCK_SH else Flags := LOCK_EX;
    if FpFlock(Handle, Flags or LOCK_NB) <> 0 then Refuse;
  end;
  {$ENDIF}
  if not ADirectory and not ACreate then
    FItems[Result].Original := ReadContents(FItems[Result].Stream);
  FItems[Result].Expected := FItems[Result].Original;
  FItems[Result].Ready := True;
  if not StillOurs(Result) then Refuse;
end;

function TLWPTScaffoldFiles.DirectoryIndex(const APath: string): Integer;
var
  Parent, i: Integer;
begin
  if not PathContains(FRoot, APath) then
    raise EManifestError.CreateFmt('cannot create directory outside "%s"', [FRoot]);
  for i := 0 to High(FItems) do
    if SameFileName(FItems[i].Path, APath) then
    begin
      if not FItems[i].Directory then
        raise EManifestError.CreateFmt('"%s" is reserved for a file', [APath]);
      Exit(i);
    end;
  if ExtractFileDir(APath) = APath then
    raise EManifestError.CreateFmt('invalid scaffold path "%s"', [APath]);
  Parent := DirectoryIndex(ExtractFileDir(APath));
  Result := OpenItem(APath, Parent, True, not DirectoryExists(APath), False, True);
end;

procedure TLWPTScaffoldFiles.EnsureDirectory(const APath: string);
begin
  DirectoryIndex(ExcludeTrailingPathDelimiter(ExpandFileName(APath)));
end;

function TLWPTScaffoldFiles.Reserve(const APath: string; AExisted: Boolean;
  AAppend, AReadOnly: Boolean): TStream;
var
  Full: string;
  Parent, Index: Integer;
begin
  Full := ExpandFileName(APath);
  Parent := DirectoryIndex(ExtractFileDir(Full));
  Index := OpenItem(Full, Parent, False, not AExisted, AAppend, AReadOnly);
  Result := FItems[Index].Stream;
  {$IF defined(INSTALL_TESTING) and defined(UNIX)}
  if Assigned(ScaffoldTestHook) then ScaffoldTestHook(Full, ssReserved);
  {$ENDIF}
end;

function TLWPTScaffoldFiles.ReserveInput(const APath: string): string;
begin
  { Reserve opens the leaf last. Use the bytes CheckReservations will
    compare with the opened file, including at commit. }
  Reserve(APath, True, False, True);
  Result := FItems[High(FItems)].Original;
end;

procedure TLWPTScaffoldFiles.CheckReservations(const ALast: TStream);
var
  i, Last: Integer;

  procedure Verify(const AIndex: Integer);
  begin
    if not StillOurs(AIndex) then
      raise EManifestError.CreateFmt('"%s" changed during initialization',
        [FItems[AIndex].Path]);
  end;

begin
  Last := -1;
  for i := 0 to High(FItems) do
    if FItems[i].Stream = ALast then Last := i
    else
    begin
      Verify(i);
      {$IF defined(INSTALL_TESTING) and defined(UNIX)}
      if Assigned(ScaffoldTestHook) then ScaffoldTestHook(FItems[i].Path, ssChecked);
      {$ENDIF}
    end;
  if Last >= 0 then Verify(Last);
end;

procedure TLWPTScaffoldFiles.WriteContents(AStream: TStream;
  const AText: string; AAppend: Boolean);
var
  i, Written: Integer;
begin
  for i := 0 to High(FItems) do
    if FItems[i].Stream = AStream then
    begin
      { Check the target last. Other reservations may be large, and
        editors need not participate in advisory locking on Unix. }
      CheckReservations(AStream);
      if AAppend then
        AStream.Seek(0, soEnd)
      else
      begin
        AStream.Position := 0;
        AStream.Size := 0;
        FItems[i].Expected := '';
      end;
      FItems[i].Modified := True;
      FItems[i].AppendOnly := AAppend;
      if AText = '' then Exit;
      Written := AStream.Write(AText[1], Length(AText));
      if Written > 0 then
        FItems[i].Expected := FItems[i].Expected + Copy(AText, 1, Written);
      if Written <> Length(AText) then
        raise EWriteError.CreateFmt('failed to write "%s"', [FItems[i].Path]);
      Exit;
    end;
  raise EManifestError.Create('unreserved scaffold file');
end;

procedure TLWPTScaffoldFiles.Replace(AStream: TStream; const AText: string);
begin
  WriteContents(AStream, AText, False);
end;

procedure TLWPTScaffoldFiles.Append(AStream: TStream; const AText: string);
begin
  if AText <> '' then WriteContents(AStream, AText, True);
end;

{$IFDEF UNIX}
{ Unix has no portable delete-by-handle operation. Move the entry to a
  private directory first, then decide whether the moved object is ours.
  A conflicting rename never authorizes deletion of the replacement. }
function TLWPTScaffoldFiles.RemoveOwned(AIndex: Integer): Boolean;
var
  Item: TLWPTReservation;
  Parent, Holding, Flags: cint;
  Leaf, Temporary, Folder: string;
  Opened, Moved: BaseUnix.Stat;
begin
  Result := False;
  Item := FItems[AIndex];
  if Item.Directory and (Length(ListDirectoryEntries(Item.Path, '*',
    faAnyFile or faSymLink)) <> 0) then Exit;
  Parent := FItems[Item.Parent].Stream.Handle;
  Leaf := ExtractFileName(Item.Path);
  { A legal leaf can already fill a complete filesystem component. }
  Folder := MakeSiblingTmpPath(ExtractFilePath(Item.Path) + '.init', 'rollback');
  Temporary := ExtractFileName(Folder);
  if MakeDirectoryAt(Parent, PChar(Temporary), &700) <> 0 then Exit;
  try
    BeginProcessHandleSetup;
    try
      Holding := OpenAt(Parent, PChar(Temporary),
        DirectoryFlag or NoFollowFlag or O_RDONLY);
      if (Holding >= 0) and (FpFcntl(Holding, F_SETFD, CloseOnExec) <> 0) then
      begin
        FpClose(Holding);
        Holding := -1;
      end;
    finally
      EndProcessHandleSetup;
    end;
    if Holding = -1 then Exit;
    try
      if not StillOurs(AIndex) then Exit;
      if RenameAt(Parent, PChar(Leaf), Holding, 'item') <> 0 then Exit;
      Flags := 0;
      if Item.Directory then Flags := RemoveDirectoryFlag;
      Result := (FpFStat(Item.Stream.Handle, Opened) = 0)
        and (StatusAt(Holding, 'item', Moved, NoFollowStatusFlag) = 0)
        and (Opened.st_dev = Moved.st_dev) and (Opened.st_ino = Moved.st_ino)
        and (Item.Directory or ((Opened.st_nlink = 1)
          and (ReadContents(Item.Stream) = Item.Expected)))
        and (UnlinkAt(Holding, 'item', Flags) = 0);
    finally
      FpClose(Holding);
    end;
  finally
    if UnlinkAt(Parent, PChar(Temporary), RemoveDirectoryFlag) <> 0 then
      WriteLn(StdErr, 'warning: inspect retained initialization files in "', Folder, '"');
  end;
end;
{$ENDIF}

procedure TLWPTScaffoldFiles.Rollback(AIndex: Integer);
var
  Item: TLWPTReservation;
  Removed: Boolean;
  {$IFDEF MSWINDOWS}
  DeleteFileOnClose: Byte;
  {$ENDIF}
begin
  Item := FItems[AIndex];
  if not Item.Created and not Item.Modified then Exit;
  Removed := False;
  if StillOurs(AIndex) then
  begin
    if not Item.Created then
    begin
      if Item.AppendOnly then
        Item.Stream.Size := Length(Item.Original)
      else
      begin
        Item.Stream.Position := 0;
        Item.Stream.Size := 0;
        if Item.Original <> '' then
          Item.Stream.WriteBuffer(Item.Original[1], Length(Item.Original));
      end;
      Exit;
    end;
    {$IFDEF UNIX}
    Removed := RemoveOwned(AIndex);
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    DeleteFileOnClose := 1;
    Removed := SetDisposition(Item.Stream.Handle, FileDispositionInfoClass,
      @DeleteFileOnClose, SizeOf(DeleteFileOnClose));
    {$ENDIF}
  end;
  if not Removed then
    WriteLn(StdErr, 'warning: could not roll back "', Item.Path,
      '" safely. Inspect it before retrying.');
end;

{ A reader can open the manifest without taking an advisory lock. Give it
  the public name only once its complete contents and all inputs are ready.
  Creation is exclusive even if another command won after preflight. }
procedure TLWPTScaffoldFiles.CommitNewManifest(const AName, AText: string);
{$IFDEF MSWINDOWS}
type
  TLWPTFileRename = record
    ReplaceIfExists: DWORD;
    RootDirectory: THandle;
    NameLength: DWORD;
    Name: array[0..32767] of WideChar;
  end;
{$ENDIF}
var
  Staged: TStream;
  Leaf: string;
  Published: Boolean;
  {$IFDEF UNIX}
  Parent: cint;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Info: TLWPTFileRename;
  Native: UnicodeString;
  {$ENDIF}
begin
  if (AName = '') or (ExtractFileName(AName) <> AName) then
    raise EManifestError.Create('expected a manifest filename');
  Leaf := ExtractFileName(MakeSiblingTmpPath('.init', 'manifest'));
  Staged := Reserve(IncludeTrailingPathDelimiter(FRoot) + Leaf, False);
  Replace(Staged, AText);
  CheckReservations(Staged);
  {$IFDEF UNIX}
  Parent := FItems[0].Stream.Handle;
  Published := RenameExclusive(Parent, PChar(Leaf), Parent, PChar(AName),
    NoReplaceFlag) = 0;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Native := WindowsExtendedPath(IncludeTrailingPathDelimiter(FRoot) + AName);
  if Length(Native) > High(Info.Name) then
    raise EManifestError.Create('manifest path is too long');
  FillChar(Info, SizeOf(Info), 0);
  Info.NameLength := Length(Native) * SizeOf(WideChar);
  Move(Native[1], Info.Name[0], Info.NameLength);
  Published := SetDisposition(FItems[High(FItems)].Stream.Handle,
    FileRenameInfoClass, @Info, SizeOf(Info) - SizeOf(Info.Name) +
    Info.NameLength + SizeOf(WideChar));
  {$ENDIF}
  if not Published then
    raise EManifestError.CreateFmt('cannot create "%s" without overwriting another file',
      [AName]);
  FCommitted := True;
end;

procedure TLWPTScaffoldFiles.Commit;
begin
  CheckReservations;
  FCommitted := True;
end;

destructor TLWPTScaffoldFiles.Destroy;
var i: Integer;
begin
  for i := High(FItems) downto 0 do
  begin
    if not FCommitted then
      try
        Rollback(i);
      except
        on E: Exception do WriteLn(StdErr, 'warning: cannot roll back "',
          FItems[i].Path, '": ', E.Message);
      end;
    FItems[i].Stream.Free;
  end;
  inherited Destroy;
end;

end.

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
  TScaffoldFiles = class
  private type
    TReservation = record
      Path: string;
      Parent: Integer;
      Directory, Created: Boolean;
      Stream: TLWPTProtectedFileStream;
      Original: TMemoryStream;
    end;
  private
    FRoot: string;
    FItems: array of TReservation;
    FCommitted: Boolean;
    function OpenItem(const APath: string; AParent: Integer;
      ADirectory, ACreate, AAppend: Boolean): Integer;
    function DirectoryIndex(const APath: string): Integer;
    function StillOurs(AIndex: Integer): Boolean;
    procedure Rollback(AIndex: Integer);
  public
    constructor Create(const AProjectRoot: string);
    destructor Destroy; override;
    procedure EnsureDirectory(const APath: string);
    function Reserve(const APath: string; AExisted: Boolean;
      AAppend: Boolean = False): TStream;
    procedure CheckReservations;
    procedure Replace(AStream: TStream; const AText: string);
    procedure Commit;
  end;

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  Unix;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Windows;
  {$ENDIF}

const
  {$IFDEF UNIX}
  CloseOnExec = 1;
  {$IFDEF DARWIN}
  DirectoryFlag = $00100000;
  NoFollow = $00000100;
  RemoveDirectoryFlag = $00000080;
  {$ELSE}
  {$IFDEF CPUAARCH64}
  DirectoryFlag = $00004000;
  NoFollow = $00008000;
  {$ELSE}
  DirectoryFlag = $00010000;
  NoFollow = $00020000;
  {$ENDIF}
  RemoveDirectoryFlag = $00000200;
  {$ENDIF}

function OpenAt(ADirectory: cint; APath: PChar; AFlags: cint): cint;
  cdecl; varargs; external 'c' name 'openat';
function MakeDirectoryAt(ADirectory: cint; APath: PChar; AMode: mode_t): cint;
  cdecl; external 'c' name 'mkdirat';
function UnlinkAt(ADirectory: cint; APath: PChar; AFlags: cint): cint;
  cdecl; external 'c' name 'unlinkat';
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  OpenReparsePoint = $00200000;
  BackupSemantics = $02000000;
  ReadAttributes = $00000080;
  DeleteAccess = $00010000;
  FileDispositionInfoClass = 4;

function SetDisposition(AFile: THandle; AClass: DWORD; AInfo: Pointer;
  ASize: DWORD): BOOL; stdcall; external 'kernel32' name 'SetFileInformationByHandle';
  {$ENDIF}

constructor TScaffoldFiles.Create(const AProjectRoot: string);
begin
  inherited Create;
  FRoot := ExcludeTrailingPathDelimiter(ExpandFileName(AProjectRoot));
  OpenItem(FRoot, -1, True, False, False);
end;

{ Confirm both the type and number of names on the opened file. Truncating
  or appending through a second hard link would also edit the other name. }
function TScaffoldFiles.StillOurs(AIndex: Integer): Boolean;
var
  Item: TReservation;
  {$IFDEF UNIX}
  Info, Named: BaseUnix.Stat;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Info: TByHandleFileInformation;
  {$ENDIF}
begin
  Item := FItems[AIndex];
  {$IFDEF UNIX}
  Result := (FpFStat(Item.Stream.Handle, Info) = 0)
    and (FpLstat(Item.Path, Named) = 0)
    and (Named.st_dev = Info.st_dev) and (Named.st_ino = Info.st_ino)
    and ((Item.Directory and FpS_ISDIR(Info.st_mode))
      or (not Item.Directory and FpS_ISREG(Info.st_mode)
        and (Info.st_nlink = 1)));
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
end;

function TScaffoldFiles.OpenItem(const APath: string; AParent: Integer;
  ADirectory, ACreate, AAppend: Boolean): Integer;
var
  Handle: THandle;
  {$IFDEF UNIX}
  Flags, ParentHandle: cint;
  Leaf: string;
  Before, Opened: BaseUnix.Stat;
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
  if AParent < 0 then
    Handle := OpenProtectedDescriptor(FRoot, O_RDONLY or DirectoryFlag or NoFollow)
  else
  begin
    ParentHandle := FItems[AParent].Stream.Handle;
    Leaf := ExtractFileName(APath);
    if not ACreate and (FpLstat(APath, Before) <> 0) then Refuse;
    Flags := NoFollow or O_NONBLOCK;
    if ADirectory then
    begin
      Flags := Flags or O_RDONLY or DirectoryFlag;
      if ACreate and (MakeDirectoryAt(ParentHandle, PChar(Leaf), &777) <> 0) then
        Refuse;
    end
    else
    begin
      Flags := Flags or O_RDWR;
      if ACreate then Flags := Flags or O_CREAT or O_EXCL;
      if AAppend then Flags := Flags or O_APPEND;
    end;
    BeginProcessHandleSetup;
    try
      Handle := OpenAt(ParentHandle, PChar(Leaf), Flags, cint(&666));
      if (Handle >= 0) and (FpFcntl(Handle, F_SETFD, CloseOnExec) <> 0) then
      begin
        FpClose(Handle);
        Handle := -1;
      end;
    finally
      EndProcessHandleSetup;
    end;
  end;
  if Handle = -1 then Refuse;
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
    Access := GENERIC_READ or GENERIC_WRITE;
    if ACreate then Mode := CREATE_NEW;
  end;
  if ACreate then Access := Access or DeleteAccess;
  Handle := Windows.CreateFileW(PWideChar(Native), Access, Sharing, nil,
    Mode, Flags, 0);
  if Handle = THandle(INVALID_HANDLE_VALUE) then Refuse;
  {$ENDIF}
  Result := Length(FItems);
  SetLength(FItems, Result + 1);
  FItems[Result].Stream := TLWPTProtectedFileStream.Create(Handle);
  FItems[Result].Path := APath;
  FItems[Result].Parent := AParent;
  FItems[Result].Directory := ADirectory;
  FItems[Result].Created := ACreate;
  if not StillOurs(Result) then Refuse;
  {$IFDEF UNIX}
  if not ACreate and (AParent >= 0) then
    if (FpFStat(Handle, Opened) <> 0) or (Before.st_dev <> Opened.st_dev)
       or (Before.st_ino <> Opened.st_ino) then Refuse;
  { Serialize read/append and forced replacement with other init writers.
    O_APPEND additionally preserves unrelated appends between read and write. }
  if not ADirectory and (FpFlock(Handle, LOCK_EX or LOCK_NB) <> 0) then Refuse;
  {$ENDIF}
end;

function TScaffoldFiles.DirectoryIndex(const APath: string): Integer;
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
  Result := OpenItem(APath, Parent, True, not DirectoryExists(APath), False);
end;

procedure TScaffoldFiles.EnsureDirectory(const APath: string);
begin
  DirectoryIndex(ExcludeTrailingPathDelimiter(ExpandFileName(APath)));
end;

function TScaffoldFiles.Reserve(const APath: string; AExisted: Boolean;
  AAppend: Boolean): TStream;
var
  Full: string;
  Parent, Index: Integer;
begin
  Full := ExpandFileName(APath);
  Parent := DirectoryIndex(ExtractFileDir(Full));
  Index := OpenItem(Full, Parent, False, not AExisted, AAppend);
  Result := FItems[Index].Stream;
end;

procedure TScaffoldFiles.CheckReservations;
var i: Integer;
begin
  for i := 0 to High(FItems) do
    if not StillOurs(i) then
      raise EManifestError.CreateFmt('"%s" changed during initialization',
        [FItems[i].Path]);
end;

procedure TScaffoldFiles.Replace(AStream: TStream; const AText: string);
var
  i: Integer;
  CopyOfOriginal: TMemoryStream;
begin
  CheckReservations;
  for i := 0 to High(FItems) do
    if FItems[i].Stream = AStream then
    begin
      if not FItems[i].Created then
      begin
        CopyOfOriginal := TMemoryStream.Create;
        try
          CopyOfOriginal.LoadFromStream(AStream);
        except
          CopyOfOriginal.Free;
          raise;
        end;
        FItems[i].Original := CopyOfOriginal;
      end;
      AStream.Position := 0;
      AStream.Size := 0;
      if AText <> '' then AStream.WriteBuffer(AText[1], Length(AText));
      Exit;
    end;
  raise EManifestError.Create('unreserved scaffold file');
end;

procedure TScaffoldFiles.Rollback(AIndex: Integer);
var
  Item: TReservation;
  Removed: Boolean;
  {$IFDEF UNIX}
  Flags: cint;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  DeleteFileOnClose: Byte;
  {$ENDIF}

  procedure Warn;
  begin
    WriteLn(StdErr, 'warning: could not roll back "', Item.Path,
      '" safely. Inspect it before retrying.');
  end;

begin
  Item := FItems[AIndex];
  if not Item.Created and (Item.Original = nil) then Exit;
  if not StillOurs(AIndex) then
  begin
    Warn;
    Exit;
  end;
  if Item.Original <> nil then
  begin
    try
      Item.Stream.Position := 0;
      Item.Stream.Size := 0;
      Item.Original.SaveToStream(Item.Stream);
    except
      Warn;
    end;
    Exit;
  end;
  {$IFDEF UNIX}
  Flags := 0;
  if Item.Directory then Flags := RemoveDirectoryFlag;
  Removed := UnlinkAt(FItems[Item.Parent].Stream.Handle,
    PChar(ExtractFileName(Item.Path)), Flags) = 0;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  DeleteFileOnClose := 1;
  Removed := SetDisposition(Item.Stream.Handle, FileDispositionInfoClass,
    @DeleteFileOnClose, SizeOf(DeleteFileOnClose));
  {$ENDIF}
  if not Removed then Warn;
end;

procedure TScaffoldFiles.Commit;
begin
  CheckReservations;
  FCommitted := True;
end;

destructor TScaffoldFiles.Destroy;
var i: Integer;
begin
  for i := High(FItems) downto 0 do
  begin
    if not FCommitted then Rollback(i);
    FItems[i].Original.Free;
    FItems[i].Stream.Free;
  end;
  inherited Destroy;
end;

end.

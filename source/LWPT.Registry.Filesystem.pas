{ LWPT.Registry.Filesystem - retained no-follow registry file access. }
unit LWPT.Registry.Filesystem;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,
  SysUtils;

type
  ELWPTRegistryFileOpenError = class(Exception)
  private
    FStateCode: string;
  public
    constructor InvalidFile(const AMessage: string);
    constructor Unavailable(const AMessage: string);
    property StateCode: string read FStateCode;
  end;

function OpenRegistryFileWithoutFollowingLinks(const APath: string): TStream;

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  InitC;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Windows;
  {$ENDIF}

const
  {$I LWPT.FileFlags.inc}

type
  {$IFDEF MSWINDOWS}
  TRegistryHandleArray = array of THandle;
  {$ENDIF}

  TOwnedHandleStream = class(THandleStream)
  public
    destructor Destroy; override;
  end;

constructor ELWPTRegistryFileOpenError.InvalidFile(const AMessage: string);
begin
  inherited Create(AMessage);
  FStateCode := 'state_missing';
end;

constructor ELWPTRegistryFileOpenError.Unavailable(const AMessage: string);
begin
  inherited Create(AMessage);
  FStateCode := 'state_unavailable';
end;

{ A failed lookup alone does not establish that a required component is
  missing. Preserve the OS result before constructing the exception. }
function LookupFailure(const AMessage: string;
  const AMissing: Boolean): ELWPTRegistryFileOpenError;
begin
  if AMissing then Result := ELWPTRegistryFileOpenError.InvalidFile(AMessage)
  else Result := ELWPTRegistryFileOpenError.Unavailable(AMessage);
end;

{$IFDEF UNIX}
function RegistryOpenAt(ADirectoryDescriptor: cint; APath: PChar;
  AFlags: cint): cint; cdecl; external 'c' name 'openat';
function RegistryFileStatusAt(ADirectoryDescriptor: cint; APath: PChar;
  var AFileStatus: BaseUnix.Stat; AFlags: cint): cint; cdecl;
  external 'c' name 'fstatat';
{$ENDIF}

destructor TOwnedHandleStream.Destroy;
begin
  {$IFDEF UNIX}
  FpClose(Handle);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Windows.CloseHandle(Handle);
  {$ENDIF}
  inherited Destroy;
end;

{$IFDEF UNIX}
function OpenRegistryFileWithoutFollowingLinks(const APath: string): TStream;
var
  Component: string;
  CurrentDescriptor, NextDescriptor, OpenFlags: cint;
  IsFinal, OpenedComponent: Boolean;
  LinkInfo, OpenInfo: BaseUnix.Stat;
  Position, Start: Integer;
begin
  if (APath = '') or (APath[1] <> '/') then
    raise ELWPTRegistryFileOpenError.InvalidFile(
      'registry file path must be absolute');
  CurrentDescriptor := FpOpen(PChar('/'), O_RDONLY or DirectoryFlag
    or NonBlockingFlag);
  if CurrentDescriptor < 0 then
    raise ELWPTRegistryFileOpenError.Unavailable(
      'registry filesystem root could not be opened safely');
  try
    Position := 1;
    OpenedComponent := False;
    while Position <= Length(APath) do
    begin
      while (Position <= Length(APath)) and (APath[Position] = '/') do
        Inc(Position);
      if Position > Length(APath) then Break;
      Start := Position;
      while (Position <= Length(APath)) and (APath[Position] <> '/') do
        Inc(Position);
      Component := Copy(APath, Start, Position - Start);
      if (Component = '.') or (Component = '..') then
        raise ELWPTRegistryFileOpenError.InvalidFile(
          'registry file path is not canonical');
      while (Position <= Length(APath)) and (APath[Position] = '/') do
        Inc(Position);
      IsFinal := Position > Length(APath);
      if RegistryFileStatusAt(CurrentDescriptor, PChar(Component), LinkInfo,
        NoFollowStatusFlag) <> 0 then
        { fstatat is a direct libc call. Its errno can differ from fpGetErrno. }
        raise LookupFailure('registry file component could not be inspected safely',
          InitC.cerrno in [ESysENOENT, ESysENOTDIR]);
      if (LinkInfo.st_mode and S_IFMT) = S_IFLNK then
        raise ELWPTRegistryFileOpenError.InvalidFile(
          'registry file path contains a link');
      if IsFinal then
      begin
        if (LinkInfo.st_mode and S_IFMT) <> S_IFREG then
          raise ELWPTRegistryFileOpenError.InvalidFile(
            'registry file is not a regular file');
        OpenFlags := O_RDONLY or NoFollowFlag or NonBlockingFlag;
      end
      else
      begin
        if (LinkInfo.st_mode and S_IFMT) <> S_IFDIR then
          raise ELWPTRegistryFileOpenError.InvalidFile(
            'registry file parent is not a directory');
        OpenFlags := O_RDONLY or NoFollowFlag or NonBlockingFlag
          or DirectoryFlag;
      end;
      NextDescriptor := RegistryOpenAt(CurrentDescriptor, PChar(Component),
        OpenFlags);
      if NextDescriptor < 0 then
        raise ELWPTRegistryFileOpenError.Unavailable(
          'registry file component could not be opened safely');
      if FpFStat(NextDescriptor, OpenInfo) <> 0 then
      begin
        FpClose(NextDescriptor);
        raise ELWPTRegistryFileOpenError.Unavailable(
          'registry file handle could not be inspected');
      end;
      if (OpenInfo.st_dev <> LinkInfo.st_dev)
        or (OpenInfo.st_ino <> LinkInfo.st_ino)
        or ((OpenInfo.st_mode and S_IFMT)
        <> (LinkInfo.st_mode and S_IFMT)) then
      begin
        FpClose(NextDescriptor);
        raise ELWPTRegistryFileOpenError.Unavailable(
          'registry file component changed while opening');
      end;
      FpClose(CurrentDescriptor);
      CurrentDescriptor := NextDescriptor;
      OpenedComponent := True;
    end;
    if not OpenedComponent or ((OpenInfo.st_mode and S_IFMT) <> S_IFREG) then
      raise ELWPTRegistryFileOpenError.InvalidFile(
        'registry file is not a regular file');
    try
      Result := TOwnedHandleStream.Create(CurrentDescriptor);
    except
      FpClose(CurrentDescriptor);
      CurrentDescriptor := -1;
      raise;
    end;
    CurrentDescriptor := -1;
  finally
    if CurrentDescriptor >= 0 then FpClose(CurrentDescriptor);
  end;
end;
{$ENDIF}

{$IFDEF MSWINDOWS}
procedure CloseRegistryHandles(var AHandles: TRegistryHandleArray);
var
  Index: Integer;
begin
  for Index := High(AHandles) downto 0 do
    if AHandles[Index] <> THandle(Windows.INVALID_HANDLE_VALUE) then
      Windows.CloseHandle(AHandles[Index]);
  SetLength(AHandles, 0);
end;

function RegistryWindowsRootLength(const APath: UnicodeString): Integer;
var
  Position: Integer;
begin
  if (Length(APath) >= 3) and (APath[2] = ':') and (APath[3] = '\') then
    Exit(3);
  if (Length(APath) < 5) or (Copy(APath, 1, 2) <> '\\') then Exit(0);
  Position := 3;
  while (Position <= Length(APath)) and (APath[Position] <> '\') do
    Inc(Position);
  if Position > Length(APath) then Exit(0);
  Inc(Position);
  while (Position <= Length(APath)) and (APath[Position] <> '\') do
    Inc(Position);
  if Position > Length(APath) then Result := Length(APath)
  else Result := Position;
end;

function OpenRegistryFileWithoutFollowingLinks(const APath: string): TStream;
var
  Attributes, OpenError: DWORD;
  ComponentEnd, ComponentStart: Integer;
  ExpectedPath, ParentPath: UnicodeString;
  FileInfo: TByHandleFileInformation;
  Handle, ParentHandle: THandle;
  ParentHandles: TRegistryHandleArray;
  RootLength: Integer;
begin
  ExpectedPath := UnicodeString(ExpandFileName(APath));
  ExpectedPath := StringReplace(ExpectedPath, '/', '\', [rfReplaceAll]);
  RootLength := RegistryWindowsRootLength(ExpectedPath);
  if RootLength = 0 then
    raise ELWPTRegistryFileOpenError.InvalidFile(
      'registry file path must be absolute');
  SetLength(ParentHandles, 0);
  Handle := THandle(Windows.INVALID_HANDLE_VALUE);
  try
    ComponentStart := RootLength + 1;
    while ComponentStart <= Length(ExpectedPath) do
    begin
      ComponentEnd := ComponentStart;
      while (ComponentEnd <= Length(ExpectedPath))
        and (ExpectedPath[ComponentEnd] <> '\') do Inc(ComponentEnd);
      if ComponentEnd > Length(ExpectedPath) then Break;
      ParentPath := Copy(ExpectedPath, 1, ComponentEnd - 1);
      ParentHandle := Windows.CreateFileW(PWideChar(ParentPath),
        ReadAttributes, Windows.FILE_SHARE_READ, nil,
        Windows.OPEN_EXISTING, BackupSemantics
          or OpenReparsePoint, 0);
      if ParentHandle = THandle(Windows.INVALID_HANDLE_VALUE) then
        raise LookupFailure('registry file parent could not be opened safely',
          Windows.GetLastError in [ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND]);
      if not Windows.GetFileInformationByHandle(ParentHandle, FileInfo) then
      begin
        Windows.CloseHandle(ParentHandle);
        raise ELWPTRegistryFileOpenError.Unavailable(
          'registry file parent could not be inspected');
      end;
      if ((FileInfo.dwFileAttributes
        and Windows.FILE_ATTRIBUTE_DIRECTORY) = 0)
        or ((FileInfo.dwFileAttributes
        and Windows.FILE_ATTRIBUTE_REPARSE_POINT) <> 0) then
      begin
        Windows.CloseHandle(ParentHandle);
        raise ELWPTRegistryFileOpenError.InvalidFile(
          'registry file parent is not a regular directory');
      end;
      SetLength(ParentHandles, Length(ParentHandles) + 1);
      ParentHandles[High(ParentHandles)] := ParentHandle;
      ComponentStart := ComponentEnd + 1;
    end;
    Handle := Windows.CreateFileW(PWideChar(ExpectedPath),
      Windows.GENERIC_READ, Windows.FILE_SHARE_READ or Windows.FILE_SHARE_WRITE
        or Windows.FILE_SHARE_DELETE, nil, Windows.OPEN_EXISTING,
      OpenReparsePoint, 0);
    if Handle = THandle(Windows.INVALID_HANDLE_VALUE) then
    begin
      OpenError := Windows.GetLastError;
      { A directory in the final slot also gives ACCESS_DENIED. Inspect
        its type only to classify the refused open. Never read through it. }
      if OpenError = ERROR_ACCESS_DENIED then
      begin
        Attributes := Windows.GetFileAttributesW(PWideChar(ExpectedPath));
        if (Attributes <> Windows.INVALID_FILE_ATTRIBUTES)
          and ((Attributes and Windows.FILE_ATTRIBUTE_DIRECTORY) <> 0) then
          raise ELWPTRegistryFileOpenError.InvalidFile(
            'registry file is a directory');
      end;
      raise LookupFailure('registry file could not be opened safely',
        OpenError in [ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND]);
    end;
    if not Windows.GetFileInformationByHandle(Handle, FileInfo) then
      raise ELWPTRegistryFileOpenError.Unavailable(
        'registry file handle could not be inspected');
    if ((FileInfo.dwFileAttributes
      and Windows.FILE_ATTRIBUTE_REPARSE_POINT) <> 0)
      or ((FileInfo.dwFileAttributes
      and Windows.FILE_ATTRIBUTE_DIRECTORY) <> 0) then
      raise ELWPTRegistryFileOpenError.InvalidFile(
        'registry file is not a regular non-reparse file');
    Result := TOwnedHandleStream.Create(Handle);
    Handle := THandle(Windows.INVALID_HANDLE_VALUE);
  finally
    if Handle <> THandle(Windows.INVALID_HANDLE_VALUE) then
      Windows.CloseHandle(Handle);
    CloseRegistryHandles(ParentHandles);
  end;
end;
{$ENDIF}

end.

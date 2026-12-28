{ Narrow an already resolved source inventory without discovering any
  new paths. A bad last selector must not leave the first file edited. }
unit LWPT.SourceSelection;

{$I Shared.inc}
{$J-}
{$modeswitch nestedcomments+}

interface

uses
  Classes,

  LWPT.Core;

function SourceDirectory(const ADir: string): string;
function SourceEntries(const ADir: string; const AFollowLinks: Boolean): TLWPTDirectoryEntries;

type
  TLWPTSourceCommand = function(const AManifestPath: string;
    const ASelectors: TStrings; const AFlag: Boolean): Integer;

function RunWithSourceSelectors(const ACommand, AManifestPath: string;
  const ASelectors: TStrings; const AFlag: Boolean;
  const ARun: TLWPTSourceCommand): Integer;

{ Shared by selected source files and manifest-local lint inputs. }
function InSourceRoot(const ARoot, AFile: string): Boolean;
function IsLocalSource(const ARoot, AFile: string): Boolean;

type
  TLWPTLocalSourceRead = (lsrNotLocal, lsrTooLarge, lsrRead);

{ Only read regular, unlinked files under ARoot. Stream errors propagate
  so that each command can report them in its own terms. }
function ReadLocalSource(const ARoot, AFile: string; const AMaxBytes: Int64;
  out AContents: string): TLWPTLocalSourceRead;

{ Files are absolute. The caller owns discovery, exclusions and whether
  toolkit paths explicitly included by the manifest may be selected. }
procedure NarrowSourceFiles(const ACommand, ARoot: string;
  const ASelectors: TStrings; const AFiles: TStringList);

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Windows,
  LWPT.WatchState,
  {$ENDIF}
  SysUtils;

function SourceDirectory(const ADir: string): string;
begin
  Result := ADir;
  if (Result <> '') and (Result[Length(Result)] <> PathDelim) then
    Result := Result + PathDelim;
end;

{ FindFirst in FPC 3.2.2 drops the part of a Unix name before the last
  backslash. Preserve raw names in the inventory used by selectors. }
function SourceEntries(const ADir: string; const AFollowLinks: Boolean): TLWPTDirectoryEntries;
var
  Name, Base: string;
  Attr, Count, Error: Integer;
  {$IFDEF UNIX}
  Dir: pDir;
  Entry: pDirent;
  Info: BaseUnix.Stat;
  {$ELSE}
  Handle: THandle;
  Data: TWin32FindDataW;
  Wide: UnicodeString;
  {$ENDIF}

  procedure Refuse(const ACode: Integer);
  begin
    raise ELWPTError.CreateFmt('cannot scan source directory "%s": %s',
      [ADir, SysErrorMessage(ACode)]);
  end;

  procedure Add;
  begin
    if Count >= Length(Result) then SetLength(Result, Count * 2 + 16);
    Result[Count].Name := Name;
    Result[Count].Attr := Attr;
    Inc(Count);
  end;

begin
  if AFollowLinks then Exit(ListDirectoryEntries(ADir, '*', faAnyFile));
  Result := nil;
  Count := 0;
  Base := SourceDirectory(ADir);
  {$IFDEF UNIX}
  Dir := FpOpenDir(PChar(ADir));
  if Dir = nil then
  begin
    Error := OpenDirectoryError(ADir);
    if Error in [ESysENOENT, ESysENOTDIR] then Exit;
    Refuse(Error);
  end;
  try
    repeat
      FpSetErrno(0);
      Entry := FpReadDir(Dir^);
      if Entry = nil then
      begin
        Error := FpGetErrno;
        if Error <> 0 then Refuse(Error);
        Break;
      end;
      Name := StrPas(PChar(@Entry^.d_name[0]));
      if (Name = '.') or (Name = '..') then Continue;
      if FpLStat(PChar(Base + Name), Info) <> 0 then
      begin
        Error := FpGetErrno;
        if Error in [ESysENOENT, ESysENOTDIR] then Continue;
        Refuse(Error);
      end;
      if FpS_ISDIR(Info.st_mode) then Attr := faDirectory
      else if FpS_ISLNK(Info.st_mode) then Attr := faSymLink
      else Attr := 0;
      Add;
    until False;
  finally
    FpCloseDir(Dir^);
  end;
  {$ELSE}
  Handle := Windows.FindFirstFileW(PWideChar(WindowsExtendedPath(Base + '*')), Data);
  if Handle = INVALID_HANDLE_VALUE then
  begin
    Error := Windows.GetLastError;
    if Error in [ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND] then Exit;
    Refuse(Error);
  end;
  try
    repeat
      Wide := UnicodeString(PWideChar(@Data.cFileName[0]));
      Name := string(Wide);
      if UnicodeString(Name) <> Wide then
        raise ELWPTError.Create('cannot represent source path in ' + ADir);
      if (Name <> '.') and (Name <> '..') then
      begin
        Attr := Data.dwFileAttributes;
        if (Attr and FILE_ATTRIBUTE_REPARSE_POINT) <> 0 then Attr := Attr or faSymLink;
        Add;
      end;
      if not Windows.FindNextFileW(Handle, Data) then
      begin
        Error := Windows.GetLastError;
        if Error <> ERROR_NO_MORE_FILES then Refuse(Error);
        Break;
      end;
    until False;
  finally
    Windows.FindClose(Handle);
  end;
  {$ENDIF}
  SetLength(Result, Count);
end;

function RunWithSourceSelectors(const ACommand, AManifestPath: string;
  const ASelectors: TStrings; const AFlag: Boolean;
  const ARun: TLWPTSourceCommand): Integer;
{$IFDEF MSWINDOWS}
var
  AnsiPage, FilePage, RTLPage, OutputPage: TSystemCodePage;
  Manifest: UnicodeString;
  NativeCommand: RawByteString;
  Selectors: array of UnicodeString;
  Choices: TStringList;
  I: Integer;
begin
  { The registry obtains ParamStr from the ANSI command line. Never
    interpret a replacement '?' as a wildcard, or a best-fit replacement
    as a different literal filename. }
  NativeCommand := Windows.GetCommandLineA;
  SetCodePage(NativeCommand, Windows.GetACP, False);
  if UnicodeString(NativeCommand) <> UnicodeString(Windows.GetCommandLineW) then
    raise ELWPTError.Create(ACommand + ' selector cannot be represented by the current Windows code page');
  { Keep discovery, comparison and file access in the same encoding.
    A DBCS directory name can end in a backslash byte in the native
    code page. Convert the caller's arguments before changing pages. }
  Manifest := UnicodeString(AManifestPath);
  if ASelectors <> nil then SetLength(Selectors, ASelectors.Count);
  for I := 0 to High(Selectors) do Selectors[I] := UnicodeString(ASelectors[I]);
  Choices := TStringList.Create;
  LockWatchEncoding;
  OutputPage := GetTextCodePage(Output);
  AnsiPage := DefaultSystemCodePage;
  FilePage := DefaultFileSystemCodePage;
  RTLPage := DefaultRTLFileSystemCodePage;
  try
    SetMultiByteConversionCodePage(CP_UTF8);
    SetMultiByteFileSystemCodePage(CP_UTF8);
    SetMultiByteRTLFileSystemCodePage(CP_UTF8);
    SetTextCodePage(Output, CP_UTF8);
    for I := 0 to High(Selectors) do Choices.Add(string(Selectors[I]));
    Result := ARun(string(Manifest), Choices, AFlag);
  finally
    SetTextCodePage(Output, OutputPage);
    SetMultiByteRTLFileSystemCodePage(RTLPage);
    SetMultiByteFileSystemCodePage(FilePage);
    SetMultiByteConversionCodePage(AnsiPage);
    UnlockWatchEncoding;
    Choices.Free;
  end;
end;
{$ELSE}
begin
  Result := ARun(AManifestPath, ASelectors, AFlag);
end;
{$ENDIF}

function MatchBytes(const AName: string): string;
{$IFDEF MSWINDOWS}
var
  Bytes: RawByteString;
begin
  { Compare UTF-8 bytes. A trail byte in a native character can itself be
    a backslash. Retag without conversion, as ProjectRelativePath does. }
  Bytes := UTF8Encode(UnicodeString(AName));
  SetCodePage(Bytes, DefaultSystemCodePage, False);
  Result := Bytes;
end;
{$ELSE}
begin
  Result := AName;
end;
{$ENDIF}

function SelectorPath(const ACommand, ARoot, AValue: string;
  out ADirectoryOnly: Boolean): string;
var
  Path, Part: string;
  I, First: Integer;
  {$IFDEF UNIX}
  Info: BaseUnix.Stat;
  {$ENDIF}
begin
  if AValue = '' then
    raise ELWPTError.Create(ACommand + ' selector must not be empty');
  Path := MatchBytes(AValue);
  {$IFDEF UNIX}
  { Check the directory entry itself, including dangling links, before
    accepting portable separator spelling. Validate the chosen components. }
  if (Pos('\', Path) = 0) or (Path[1] = '/')
     or (FpLStat(IncludeTrailingPathDelimiter(ARoot) + Path, Info) <> 0) then
  {$ENDIF}
    Path := CanonicalPathGlob(Path);
  ADirectoryOnly := (Path[Length(Path)] = '/')
    or ((Length(Path) >= 2) and (Copy(Path, Length(Path) - 1, 2) = '/.'));
  Result := '';
  First := 1;
  for I := 1 to Length(Path) + 1 do
    if (I > Length(Path)) or (Path[I] = '/') then
    begin
      Part := Copy(Path, First, I - First);
      First := I + 1;
      if (I = 1) or (Part = '..')
         or ((Result = '') and (Length(Part) >= 2) and (Part[2] = ':')) then
        raise ELWPTError.CreateFmt(
          '%s selector "%s" must be project-root-relative', [ACommand, AValue]);
      if (Part = '') or (Part = '.') then Continue;
      if Result <> '' then Result := Result + '/';
      Result := Result + Part;
    end;
  if Result = '' then Result := '.';
end;

function InSourceRoot(const ARoot, AFile: string): Boolean;
{$IFDEF UNIX}
var
  Prefix: string;
begin
  { Inventory paths are already absolute and normalized. Re-expansion
    here could interpret a backslash in a Unix basename as a slash. }
  Prefix := SourceDirectory(ARoot);
  Result := (Copy(AFile, 1, Length(Prefix)) = Prefix)
    and (Pos('/../', AFile + '/') = 0);
end;
{$ELSE}
begin
  Result := PathContains(ARoot, AFile);
end;
{$ENDIF}

function IsLocalSource(const ARoot, AFile: string): Boolean;
var
  Current, Relative: string;
  I: Integer;
  {$IFDEF UNIX}
  Info: BaseUnix.Stat;
  {$ENDIF}
begin
  {$IFDEF UNIX}
  if (FpLStat(AFile, Info) <> 0) or not FpS_ISREG(Info.st_mode) then Exit(False);
  {$ENDIF}
  if not InSourceRoot(ARoot, AFile) or not LongPathFileExists(AFile)
     or IsDirSymlinkOrJunction(AFile) or HasMultipleFileLinks(AFile) then Exit(False);
  Relative := ProjectRelativePath(ARoot, AFile);
  for I := 1 to Length(Relative) do
    if Relative[I] = '/' then
    begin
      Current := IncludeTrailingPathDelimiter(ARoot) + NativePath(Copy(Relative, 1, I - 1));
      if IsDirSymlinkOrJunction(Current) then Exit(False);
    end;
  Result := True;
end;

function OpenLocalSource(const AFile: string): TLWPTProtectedFileStream;
const
  {$I LWPT.FileFlags.inc}
var
  Handle: THandle;
  {$IFDEF UNIX}
  Descriptor: LongInt;
  Info: BaseUnix.Stat;
  {$ELSE}
  Info: TByHandleFileInformation;
  ErrorCode, NtStatus: LongWord;
  {$ENDIF}
begin
  {$IFDEF UNIX}
  Descriptor := OpenProtectedDescriptor(AFile, O_RDONLY or NoFollowFlag or NonBlockingFlag, 0);
  if Descriptor < 0 then raise EFOpenError.Create(SysErrorMessage(FpGetErrNo));
  if (FpFStat(Descriptor, Info) <> 0) or not FpS_ISREG(Info.st_mode) or (Info.st_nlink <> 1) then
  begin
    FpClose(Descriptor);
    raise EFOpenError.Create('expected a regular file with a single link');
  end;
  Handle := THandle(Descriptor);
  {$ELSE}
  Handle := OpenSharedReadHandleStatus(WindowsExtendedPath(AFile), AFile,
    ErrorCode, NtStatus, OpenReparsePoint);
  if Handle = INVALID_HANDLE_VALUE then raise EFOpenError.Create(SysErrorMessage(ErrorCode));
  if not Windows.GetFileInformationByHandle(Handle, Info) or (Info.nNumberOfLinks <> 1)
    or ((Info.dwFileAttributes and (FILE_ATTRIBUTE_DIRECTORY or FILE_ATTRIBUTE_REPARSE_POINT)) <> 0)
    or (Windows.GetFileType(Handle) <> FILE_TYPE_DISK) then
  begin
    Windows.CloseHandle(Handle);
    raise EFOpenError.Create('expected a regular file with a single link');
  end;
  {$ENDIF}
  Result := TLWPTProtectedFileStream.Create(Handle);
end;

function ReadLocalSource(const ARoot, AFile: string; const AMaxBytes: Int64;
  out AContents: string): TLWPTLocalSourceRead;
var
  Stream: TLWPTProtectedFileStream;
  Size: Int64;
begin
  if not IsLocalSource(ARoot, AFile) then Exit(lsrNotLocal);
  Stream := OpenLocalSource(AFile);
  try
    Size := Stream.Size;
    if (Size < 0) or (Size > AMaxBytes) then Exit(lsrTooLarge);
    SetLength(AContents, Size);
    if Size > 0 then Stream.ReadBuffer(AContents[1], Size);
    Result := lsrRead;
  finally
    Stream.Free;
  end;
end;

procedure NarrowSourceFiles(const ACommand, ARoot: string;
  const ASelectors: TStrings; const AFiles: TStringList);
var
  Names: array of string;
  Selected: array of Boolean;
  I, J, Count: Integer;
  Pattern, Value: string;
  Glob, DirectoryOnly, Matched, AnyMatch: Boolean;
begin
  if (ASelectors = nil) or (ASelectors.Count = 0) then Exit;
  SetLength(Names, AFiles.Count);
  SetLength(Selected, AFiles.Count);
  for J := 0 to AFiles.Count - 1 do
    if InSourceRoot(ARoot, AFiles[J]) then
      Names[J] := MatchBytes(ProjectRelativePath(ARoot, AFiles[J]));

  for I := 0 to ASelectors.Count - 1 do
  begin
    Value := ASelectors[I];
    Pattern := SelectorPath(ACommand, ARoot, Value, DirectoryOnly);
    Glob := (Pos('*', Pattern) > 0) or (Pos('?', Pattern) > 0);
    AnyMatch := False;
    for J := 0 to High(Names) do
    begin
      if Names[J] = '' then Continue;
      if Glob then
        Matched := not DirectoryOnly and MatchPathGlob(Names[J], Pattern)
      else
        Matched := (Pattern = '.') or (not DirectoryOnly and (Names[J] = Pattern))
          or (Copy(Names[J], 1, Length(Pattern) + 1) = Pattern + '/');
      if not Matched then Continue;
      if not Selected[J] and not IsLocalSource(ARoot, AFiles[J]) then
        raise ELWPTError.CreateFmt('%s selector "%s" selected a missing or linked source "%s"',
          [ACommand, Value, Names[J]]);
      Selected[J] := True;
      AnyMatch := True;
    end;
    if not AnyMatch then
      raise ELWPTError.CreateFmt(
        '%s selector "%s" matched no eligible source files in the project',
        [ACommand, Value]);
  end;

  Count := 0;
  for J := 0 to High(Names) do
    if Selected[J] then
    begin
      if Count <> J then AFiles[Count] := AFiles[J];
      Inc(Count);
    end;
  while AFiles.Count > Count do AFiles.Delete(AFiles.Count - 1);
end;

end.

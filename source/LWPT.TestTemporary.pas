{ LWPT.TestTemporary — the private temporary directory of one running test
  program (ADR-0078). }
unit LWPT.TestTemporary;

{$I Shared.inc}
{$J-}

interface

const
  { Every variable a program may take its temporary directory from. }
  TEMPORARY_DIRECTORY_VARIABLES: array[0..2] of string = (
    'TMPDIR', 'TMP', 'TEMP');

{ The directory to create them in: the system's temporary directory, or
  AFallback when that one is not safe to use; AWarning then says why and is
  '' otherwise. The names stay short, because
  a socket's or a compiler's path limit applies to what a test puts below
  them. Call before starting workers, as for TrustedTemporaryParent. }
function TestTemporaryParent(const AFallback: string;
  out AWarning: string): string;
{ A new, empty directory. On Unix only this user can enter it; on Windows it
  has the access of its parent, which is private in a user profile. }
function CreateTestTemporaryDirectory(const AParent: string): string;
{ What lies directly in ADirectory, sorted, on one terminal-safe line and a
  directory with a trailing slash; '' when it is empty. }
function TestLeftovers(const ADirectory: string): string;
{ Removes ADirectory with everything in it and returns '', or why that was
  not possible. Links are removed, never followed. }
function RemoveTestTemporaryDirectory(const ADirectory: string): string;

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  Classes,
  SysUtils,

  LWPT.CacheTrust,
  LWPT.Core;

const
  CREATE_ATTEMPTS = 16;
  NAME_DIGITS = 8;
  REMOVE_ATTEMPTS = 10;
  REMOVE_RETRY_MILLISECONDS = 100;
  LISTED_LEFTOVERS = 10;
  LEFTOVER_NAME_LENGTH = 120;

function TestTemporaryParent(const AFallback: string;
  out AWarning: string): string;
begin
  AWarning := '';
  try
    Result := TrustedTemporaryParent(GetTempDir(False));
  except
    on E: ELWPTError do
    begin
      AWarning := 'test programs get temporary directories in "' + AFallback
        + '" because the system''s is not usable: ' + E.Message;
      Result := AFallback;
    end;
  end;
end;

function RandomName: string;
var
  Identity: TGUID;
begin
  if CreateGUID(Identity) <> 0 then
    raise ELWPTError.Create('cannot create an identifier for a temporary '
      + 'directory');
  Result := PROGRAM_NAME + '-' + LowerCase(IntToHex(Identity.D1, NAME_DIGITS));
end;

function CreateTestTemporaryDirectory(const AParent: string): string;
var
  Attempt, ErrorCode: Integer;
begin
  ErrorCode := 0;
  for Attempt := 1 to CREATE_ATTEMPTS do
  begin
    Result := IncludeTrailingPathDelimiter(AParent) + RandomName;
    {$IFDEF UNIX}
    if FpMkDir(PChar(Result), &700) = 0 then Exit;
    {$ELSE}
    if CreateDir(Result) then Exit;
    {$ENDIF}
    ErrorCode := GetLastOSError;
    if not DirectoryExists(Result) and not FileExists(Result) then Break;
  end;
  raise ELWPTError.CreateFmt(
    'cannot create a temporary directory for a test program in "%s": %s',
    [AParent, SysErrorMessage(ErrorCode)]);
end;

function IsOwnEntry(const ASearch: TSearchRec): Boolean;
begin
  Result := (ASearch.Name <> '.') and (ASearch.Name <> '..');
end;

function TestLeftovers(const ADirectory: string): string;
var
  i: Integer;
  Names: TStringList;
  Search: TSearchRec;
begin
  Result := '';
  Names := TStringList.Create;
  try
    if FindFirst(ADirectory + '/*', faAnyFile or faSymLink, Search) = 0 then
    try
      repeat
        if not IsOwnEntry(Search) then Continue;
        if ((Search.Attr and faDirectory) <> 0)
           and ((Search.Attr and faSymLink) = 0) then
          Names.Add(Search.Name + '/')
        else Names.Add(Search.Name);
      until FindNext(Search) <> 0;
    finally
      FindClose(Search);
    end;
    Names.Sort;
    for i := 0 to Names.Count - 1 do
    begin
      if i = LISTED_LEFTOVERS then
        Exit(Result + ' and ' + IntToStr(Names.Count - i) + ' more');
      if i > 0 then Result := Result + ', ';
      Result := Result + BoundedSingleLine(Names[i], LEFTOVER_NAME_LENGTH);
    end;
  finally
    Names.Free;
  end;
end;

{ A test can take permissions away from what it created. The owner needs
  them back on each directory to list and empty it on Unix, and on each
  file to delete it on Windows. }
procedure MakeRemovable(const ADirectory: string);
var
  Path: string;
  Search: TSearchRec;
begin
  { What still runs can put a link in the place of a directory. }
  if IsDirSymlinkOrJunction(ADirectory) then Exit;
  {$IFDEF UNIX}
  FpChmod(ADirectory, &700);
  {$ENDIF}
  if FindFirst(ADirectory + '/*', faAnyFile or faSymLink, Search) <> 0 then
    Exit;
  try
    repeat
      if not IsOwnEntry(Search)
         or ((Search.Attr and faSymLink) <> 0) then Continue;
      Path := ADirectory + '/' + Search.Name;
      {$IFDEF MSWINDOWS}
      { The attribute belongs to every name of a hard-linked file. }
      if ((Search.Attr and faReadOnly) <> 0)
         and not HasMultipleFileLinks(Path) then
        FileSetAttr(Path, Search.Attr and not faReadOnly);
      {$ENDIF}
      if (Search.Attr and faDirectory) <> 0 then MakeRemovable(Path);
    until FindNext(Search) <> 0;
  finally
    FindClose(Search);
  end;
end;

function RemoveTestTemporaryDirectory(const ADirectory: string): string;
var
  Attempt: Integer;
begin
  Result := '';
  for Attempt := 1 to REMOVE_ATTEMPTS do
  begin
    { A process the program left running can still write here, and Windows
      releases a file only some time after its last user has gone. }
    if Attempt > 1 then Sleep(REMOVE_RETRY_MILLISECONDS);
    try
      if Attempt > 1 then MakeRemovable(ADirectory);
      WipeDir(ADirectory);
      Exit('');
    except
      on E: Exception do Result := E.Message;
    end;
  end;
end;

end.

{ Narrow an already resolved source inventory without discovering any
  new paths. A bad last selector must not leave the first file edited. }
unit LWPT.SourceSelection;

{$I Shared.inc}
{$J-}
{$modeswitch nestedcomments+}

interface

uses
  Classes;

{ Shared by selected source files and manifest-local lint inputs. }
function IsLocalSource(const ARoot, AFile: string): Boolean;

{ Files are absolute. The caller owns discovery, exclusions and whether
  toolkit paths explicitly included by the manifest may be selected. }
procedure NarrowSourceFiles(const ACommand, ARoot: string;
  const ASelectors: TStrings; const AFiles: TStringList);

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  SysUtils,

  LWPT.Core;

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
  Prefix := IncludeTrailingPathDelimiter(ARoot);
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

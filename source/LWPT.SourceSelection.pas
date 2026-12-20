{ Narrow an already resolved source inventory without discovering any
  new paths. A bad last selector must not leave the first file edited. }
unit LWPT.SourceSelection;

{$I Shared.inc}
{$J-}
{$modeswitch nestedcomments+}

interface

uses
  Classes;

{ Files are absolute. The caller owns discovery, exclusions and whether
  toolkit paths explicitly included by the manifest may be selected. }
procedure NarrowSourceFiles(const ACommand, ARoot: string;
  const ASelectors: TStrings; const AFiles: TStringList);

implementation

uses
  SysUtils,

  LWPT.Core;

function SelectorPath(const ACommand, AValue: string): string;
var
  Path, Part: string;
  I, First: Integer;
begin
  if AValue = '' then
    raise ELWPTError.Create(ACommand + ' selector must not be empty');
  Path := CanonicalPathGlob(AValue);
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

function IsLocalSource(const ARoot, AFile: string): Boolean;
var
  Current: string;
begin
  if not PathContains(ARoot, AFile) then Exit(False);
  Current := AFile;
  while not SameFileName(Current, ARoot) do
  begin
    if IsDirSymlinkOrJunction(Current) then Exit(False);
    if ExtractFileDir(Current) = Current then Exit(False);
    Current := ExtractFileDir(Current);
  end;
  Result := FileExists(AFile);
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
    if PathContains(ARoot, AFiles[J]) then
      Names[J] := ProjectRelativePath(ARoot, AFiles[J]);

  for I := 0 to ASelectors.Count - 1 do
  begin
    Value := ASelectors[I];
    Pattern := SelectorPath(ACommand, Value);
    Glob := (Pos('*', Pattern) > 0) or (Pos('?', Pattern) > 0);
    DirectoryOnly := (Value[Length(Value)] in ['/', '\'])
      or ((Length(Value) >= 2) and (Value[Length(Value)] = '.')
          and (Value[Length(Value) - 1] in ['/', '\']));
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

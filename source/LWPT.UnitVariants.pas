{ LWPT.UnitVariants — target-qualified Pascal siblings, independent of
  the host filesystem and compiler command line. }
unit LWPT.UnitVariants;

{$I Shared.inc}
{$J-}

interface

uses
  LWPT.Core;

type
  TLWPTUnitQualifier = (uqGeneric, uqUnix, uqDarwin, uqWindows);
  TLWPTUnitFamily = record
    Directory, Name: string;
    Files: array[TLWPTUnitQualifier] of string;
  end;
  TLWPTUnitFamilies = array of TLWPTUnitFamily;

function PascalUnitStem(const AFileName: string): string;
function SplitQualifier(const AStem: string; out ABase: string): TLWPTUnitQualifier;
function DiscoverUnitFamilies(const ADirectories: array of string): TLWPTUnitFamilies;
function SelectedUnitFile(const AFamily: TLWPTUnitFamily; const AOS: string): string;
function UnitQualifierForOS(const AOS: string): TLWPTUnitQualifier;

implementation

uses
  Classes,
  SysUtils,

  LWPT.Analysis.Pascal,
  LWPT.BuildRequest,
  LWPT.BuildSession;

const
  Qualifiers: array[TLWPTUnitQualifier] of string = (
    '', '.Unix', '.Darwin', '.Windows');

function PascalUnitStem(const AFileName: string): string;
var
  Ext: string;
begin
  Ext := ExtractFileExt(AFileName);
  if SameText(Ext, '.pas') or SameText(Ext, '.pp') or SameText(Ext, '.p') then
    Result := ChangeFileExt(AFileName, '')
  else Result := '';
end;

function SplitQualifier(const AStem: string; out ABase: string): TLWPTUnitQualifier;
var
  Suffix: string;
  Q: TLWPTUnitQualifier;
begin
  Suffix := ExtractFileExt(AStem);
  for Q := uqUnix to High(Q) do
    if SameText(Suffix, Qualifiers[Q]) then
    begin
      ABase := ChangeFileExt(AStem, '');
      Exit(Q);
    end;
  ABase := AStem;
  Result := uqGeneric;
end;

function UnitQualifierForOS(const AOS: string): TLWPTUnitQualifier;
const
  UnixSystems: array[0..12] of string = ('linux', 'freebsd', 'netbsd',
    'openbsd', 'dragonfly', 'solaris', 'aix', 'android', 'haiku',
    'qnx', 'beos', 'unix', 'illumos');
var
  OS: string;
begin
  if IsWindowsOperatingSystem(AOS) then Exit(uqWindows);
  if SameText(AOS, 'darwin') or SameText(AOS, 'macos') then Exit(uqDarwin);
  for OS in UnixSystems do
    if SameText(OS, AOS) then Exit(uqUnix);
  Result := uqGeneric;
end;

function SelectedUnitFile(const AFamily: TLWPTUnitFamily; const AOS: string): string;
var
  Q: TLWPTUnitQualifier;
begin
  Q := UnitQualifierForOS(AOS);
  if (Q = uqDarwin) and (AFamily.Files[Q] = '') then Q := uqUnix;
  if AFamily.Files[Q] = '' then Q := uqGeneric;
  Result := AFamily.Files[Q];
end;

function DeclaredUnitName(const APath: string; out AProgram: Boolean): string;
var
  Source: string;
  Tokens: TLWPTPascalTokenArray;
  Token: TLWPTPascalToken;
  Header, NeedName, LeadingInclude: Boolean;
begin
  AProgram := False;
  if CaptureInputFile(GetCurrentDir, APath, Source) = 'missing' then
    raise EManifestError.CreateFmt('cannot read Pascal unit "%s"', [APath]);
  if Copy(Source, 1, 3) = #$EF#$BB#$BF then Delete(Source, 1, 3);
  Tokens := TokenizePascal(Source, APath, False, True);
  Result := '';
  Header := True;
  LeadingInclude := False;
  NeedName := True;
  for Token in Tokens do
  begin
    if Token.Kind = ptDirective then
    begin
      if PascalConditionalDirectiveDelta(Token) <> 0 then Exit('');
      if PascalIncludeDirective(Token) then
      begin
        if not Header then Exit('');
        LeadingInclude := True;
      end;
      Continue;
    end;
    if Header then
    begin
      if not SameText(Token.Text, 'unit') then
      begin
        { Ordinary programs, including headerless sources, remain
          exact-path inputs even if their filenames look related. }
        AProgram := SameText(Token.Text, 'program') or SameText(Token.Text, 'library')
          or SameText(Token.Text, 'uses') or SameText(Token.Text, 'begin')
          or SameText(Token.Text, 'const') or SameText(Token.Text, 'var')
          or SameText(Token.Text, 'type') or SameText(Token.Text, 'procedure')
          or SameText(Token.Text, 'function');
        Exit('');
      end;
      { A settings include can precede an explicit program. It cannot
        establish an unconditional unit declaration. }
      if LeadingInclude then Exit('');
      Header := False;
      Continue;
    end;
    if NeedName then
    begin
      if not (Token.Kind in [ptIdentifier, ptKeyword]) then Exit('');
      Result := Result + Token.Text;
    end
    else if Token.Text = ';' then Exit
    else if Token.Text = '.' then Result := Result + '.'
    else Exit('');
    NeedName := not NeedName;
  end;
  Result := ''; { No terminating semicolon. }
end;

function CheckFamily(var AFamily: TLWPTUnitFamily): Boolean;
var
  Q: TLWPTUnitQualifier;
  FileName, Expected, Path: string;
  Declared: array[TLWPTUnitQualifier] of string;
  IsProgram: Boolean;
begin
  Result := False;
  for Q := Low(Q) to High(Q) do
  begin
    FileName := AFamily.Files[Q];
    if FileName = '' then Continue;
    Path := IncludeTrailingPathDelimiter(AFamily.Directory) + FileName;
    Declared[Q] := DeclaredUnitName(Path, IsProgram);
    if IsProgram then
    begin
      if Q = uqGeneric then Exit;
      AFamily.Files[Q] := '';
      Continue;
    end;
    if Q <> uqGeneric then Result := True;
  end;
  { A qualified program next to a plain Pascal source does not create a
    unit family. Only a surviving qualified unit requires plain headers. }
  if not Result then Exit;
  for Q := Low(Q) to High(Q) do
  begin
    FileName := AFamily.Files[Q];
    if FileName = '' then Continue;
    Path := IncludeTrailingPathDelimiter(AFamily.Directory) + FileName;
    Expected := AFamily.Name + Qualifiers[Q]
      + ExtractFileExt(AFamily.Files[uqGeneric]);
    if FileName <> Expected then
      raise EManifestError.CreateFmt(
        'ambiguous Pascal unit variant "%s": use the spelling "%s"',
        [Path, Expected]);
    if not SameText(Declared[Q], AFamily.Name) then
      raise EManifestError.CreateFmt(
        'Pascal unit variant "%s" must declare "unit %s;" to match "%s"',
        [Path, AFamily.Name, AFamily.Files[uqGeneric]]);
  end;
end;

{ Search one directory at a time. A unit in an earlier directory wins
  over every sibling in a later directory, including a qualified one.
  A lone dotted file does not start a family. }
procedure InspectDirectory(const ADirectory: string; const ASeen, AExisting,
  ASelected: TStrings;
  var AFamilies: TLWPTUnitFamilies);
var
  Entries: TLWPTDirectoryEntries;
  Entry: TLWPTDirectoryEntry;
  Stems, Candidates: TStringList;
  FileName, Stem, Base, Key: string;
  Q: TLWPTUnitQualifier;
  Index, Count, I, J: Integer;
  Family: TLWPTUnitFamily;
begin
  Entries := ListDirectoryEntries(ADirectory, '*', faAnyFile);
  Stems := TStringList.Create;
  Candidates := TStringList.Create;
  try
    Candidates.Sorted := True;
    Candidates.Duplicates := dupIgnore;
    for I := 0 to High(Entries) do
    begin
      Entry := Entries[I];
      if Entry.Attr and faDirectory <> 0 then Continue;
      Stem := PascalUnitStem(Entry.Name);
      if Stem = '' then Continue;
      Stems.AddObject(Stem, TObject(PtrInt(I)));
      if (SplitQualifier(Stem, Base) <> uqGeneric) and (Base <> '') then
        Candidates.Add(Base);
    end;
    for Key in Candidates do
    begin
      Index := Stems.IndexOf(Key);
      if Index < 0 then Continue;
      Family := Default(TLWPTUnitFamily);
      Family.Directory := ADirectory;
      Family.Name := Stems[Index];
      Count := 0;
      for J := 0 to Stems.Count - 1 do
      begin
        Stem := Stems[J];
        if SameText(Stem, Key) then Q := uqGeneric
        else
        begin
          Q := SplitQualifier(Stem, Base);
          if (Q = uqGeneric) or not SameText(Base, Key) then Continue;
        end;
        FileName := Entries[PtrInt(Stems.Objects[J])].Name;
        if Family.Files[Q] <> '' then
          raise EManifestError.CreateFmt(
            'ambiguous unit "%s" in "%s": both "%s" and "%s" exist',
            [Key, ADirectory, Family.Files[Q], FileName]);
        Family.Files[Q] := FileName;
        Inc(Count);
      end;
      if Count < 2 then Continue;
      if not CheckFamily(Family) then Continue;
      if ASelected.IndexOf(Key) >= 0 then Continue;
      Index := ASeen.IndexOf(Key);
      if Index >= 0 then
      begin
        { A plain unit in an earlier directory also needs a forwarding
          file: FPC reads response-file paths in reverse order. }
        FileName := AExisting[PtrInt(ASeen.Objects[Index])];
        Family := Default(TLWPTUnitFamily);
        Family.Directory := ExtractFileDir(FileName);
        Family.Name := ASeen[Index];
        Family.Files[uqGeneric] := ExtractFileName(FileName);
      end;
      ASelected.Add(Key);
      SetLength(AFamilies, Length(AFamilies) + 1);
      AFamilies[High(AFamilies)] := Family;
    end;
    for I := 0 to Stems.Count - 1 do
    begin
      Stem := Stems[I];
      if ASeen.IndexOf(Stem) >= 0 then Continue;
      FileName := Entries[PtrInt(Stems.Objects[I])].Name;
      ASeen.AddObject(Stem, TObject(PtrInt(AExisting.Add(
        IncludeTrailingPathDelimiter(ADirectory) + FileName))));
    end;
  finally
    Stems.Free;
    Candidates.Free;
  end;
end;

function DiscoverUnitFamilies(const ADirectories: array of string): TLWPTUnitFamilies;
var
  Seen, Visited, Existing, Selected: TStringList;
  Directory, FullPath: string;
begin
  Result := nil;
  Seen := TStringList.Create;
  Visited := TStringList.Create;
  Existing := TStringList.Create;
  Selected := TStringList.Create;
  try
    Seen.Sorted := True;
    Seen.Duplicates := dupIgnore;
    Visited.CaseSensitive := True;
    for Directory in ADirectories do
    begin
      if Directory = '' then Continue;
      FullPath := ExcludeTrailingPathDelimiter(ExpandFileName(Directory));
      if Visited.IndexOf(FullPath) >= 0 then Continue;
      Visited.Add(FullPath);
      InspectDirectory(FullPath, Seen, Existing, Selected, Result);
    end;
  finally
    Visited.Free;
    Existing.Free;
    Selected.Free;
    Seen.Free;
  end;
end;

end.

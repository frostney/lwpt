{ LWPT.LinkFiles — the linker map and object files of one program, kept with
  its cached result for the hooks and steps that ask for them (ADR-0077).

  A map names the object files by the paths the linker read them from, which
  lie in the private staging of the invocation that linked. A reused result
  is restored into another invocation's staging, and possibly into another
  checkout, so those paths are rewritten after a restore. A note stored
  beside the map holds the two directories they start with. }
unit LWPT.LinkFiles;

{$I Shared.inc}
{$J-}

interface

uses
  LWPT.BuildRequest,
  LWPT.Core;

const
  { The cached form of an executable stored with its link files. }
  LINKED_ARTIFACT_SET_KIND = 'linked-executable-set';
  { Hook variables; empty when the hook's program keeps no link files. }
  BUILD_LINK_MAP_ENV = PROJECT_NAME + '_BUILD_LINK_MAP';
  BUILD_OBJECT_DIR_ENV = PROJECT_NAME + '_BUILD_OBJECT_DIR';

type
  { AStagingRoot holds everything one program's compile writes. The map
    lies in its executable directory. }
  TLWPTLinkStaging = record
    ProjectRoot: string;
    StagingRoot: string;
    ExecutableDirectory: string;
    ObjectDirectory: string;
  end;

procedure AddArtifact(var AArtifacts: TLWPTArtifactArray;
  const AKind, APath: string);
{ The map of the program linked into the executable directory. Raises
  ELWPTError when the linker left none. }
function RequireLinkMap(const AStaging: TLWPTLinkStaging): string;
{ Every link file to store beside the executable, the note included. }
function CollectLinkFiles(const AStaging: TLWPTLinkStaging):
  TLWPTArtifactArray;
{ Whether CollectLinkFiles added AArtifact, not the compiler driver. }
function IsLinkArtifact(const AArtifact: TLWPTArtifact): Boolean;
{ Points a restored map at this staging and removes the note. Raises when
  the map still names the staging it came from, spelled another way. }
procedure RelocateLinkFiles(const AStaging: TLWPTLinkStaging);
{ The environment entries for a hook. AMap may be ''. }
function LinkFileEnvironment(const AMap, AObjectDirectory: string):
  LWPT.Core.TStringArray;
{ AText with each path below AOld[i] moved below ANew[i]. The first match
  wins at each position. }
function RelocatePaths(const AText: RawByteString;
  const AOld, ANew: array of RawByteString;
  const AWindowsPaths: Boolean): RawByteString;

implementation

uses
  Classes,
  SysUtils;

const
  LINK_MAP_KIND = 'link-map';
  LINK_OBJECT_KIND = 'link-object';
  LINK_ROOTS_KIND = 'link-roots';
  LINK_ROOTS_NAME = 'link-roots';
  { <session>/jobs/<job>, with a program's own directory in a test run. }
  STAGING_TAIL_NAMES = 4;
  {$IFDEF MSWINDOWS}
  WINDOWS_PATHS = True;
  {$ELSE}
  WINDOWS_PATHS = False;
  {$ENDIF}

function ReadRawFile(const APath: string): RawByteString;
var
  Stream: TLWPTProtectedFileStream;
begin
  Result := '';
  Stream := OpenProtectedFileStream(APath, fmOpenRead or fmShareDenyNone);
  try
    SetLength(Result, Stream.Size);
    if Length(Result) > 0 then
      Stream.ReadBuffer(Result[1], Length(Result));
  finally
    Stream.Free;
  end;
end;

procedure WriteRawFile(const APath: string; const AContent: RawByteString);
var
  Stream: TLWPTProtectedFileStream;
begin
  Stream := OpenProtectedFileStream(APath, fmCreate);
  try
    if Length(AContent) > 0 then
      Stream.WriteBuffer(AContent[1], Length(AContent));
  finally
    Stream.Free;
  end;
end;

function RelocatePaths(const AText: RawByteString;
  const AOld, ANew: array of RawByteString;
  const AWindowsPaths: Boolean): RawByteString;
var
  Position, CopiedTo, Used, i: Integer;
  Named: array of Boolean;

  function Folded(const AValue: AnsiChar): AnsiChar;
  begin
    Result := AValue;
    if not AWindowsPaths then Exit;
    if Result = '\' then Result := '/'
    else if Result in ['A'..'Z'] then Inc(Result, 32);
  end;

  function MatchesAt(const ARoot: RawByteString): Boolean;
  var
    j, After: Integer;
  begin
    Result := False;
    After := Position + Length(ARoot);
    if (ARoot = '') or (After > Length(AText)) then Exit;
    for j := 1 to Length(ARoot) do
      if Folded(AText[Position + j - 1]) <> Folded(ARoot[j]) then Exit;
    if not (AText[After] in ['/', '\']) then Exit;
    { The tail of a longer path or name is another path. }
    Result := (Position = 1)
      or not (AText[Position - 1] in ['A'..'Z', 'a'..'z', '0'..'9', '_',
        '-', '.', '/', '\', #128..#255]);
  end;

  procedure Append(const AValue: PAnsiChar; const ACount: Integer);
  begin
    if ACount <= 0 then Exit;
    if Used + ACount > Length(Result) then
      SetLength(Result, (Used + ACount) * 2);
    Move(AValue^, Result[Used + 1], ACount);
    Inc(Used, ACount);
  end;

begin
  Result := '';
  SetLength(Result, Length(AText));
  Used := 0;
  Position := 1;
  CopiedTo := 0;
  { 'D:' starts every path on that drive, not only the project's. }
  Named := nil;
  SetLength(Named, Length(AOld));
  for i := 0 to High(AOld) do
    Named[i] := LastDelimiter('/\', string(AOld[i])) > 0;
  while Position <= Length(AText) do
  begin
    for i := 0 to High(AOld) do
      if Named[i] and MatchesAt(AOld[i]) then
      begin
        Append(@AText[CopiedTo + 1], Position - 1 - CopiedTo);
        if ANew[i] <> '' then Append(@ANew[i][1], Length(ANew[i]));
        Inc(Position, Length(AOld[i]) - 1);
        CopiedTo := Position;
        Break;
      end;
    Inc(Position);
  end;
  if CopiedTo < Length(AText) then
    Append(@AText[CopiedTo + 1], Length(AText) - CopiedTo);
  SetLength(Result, Used);
end;

{ One spelling for all that name the same path on this platform. }
function Comparable(const APath: RawByteString): RawByteString;
begin
  Result := APath;
  {$IFDEF MSWINDOWS}
  Result := LowerCase(StringReplace(Result, '\', '/', [rfReplaceAll]));
  {$ENDIF}
end;

function FindLinkMap(const ADirectory: string): string;
var
  Entry: TLWPTDirectoryEntry;
begin
  Result := '';
  for Entry in ListDirectoryEntries(ADirectory, '*.map', faAnyFile) do
    if (Entry.Attr and faDirectory) = 0 then
      Exit(ADirectory + '/' + Entry.Name);
end;

function RequireLinkMap(const AStaging: TLWPTLinkStaging): string;
begin
  Result := FindLinkMap(AStaging.ExecutableDirectory);
  if Result = '' then
    raise ELWPTError.Create('the program must keep its link files, but the '
      + 'compiler left no linker map beside it');
end;

procedure AddArtifact(var AArtifacts: TLWPTArtifactArray;
  const AKind, APath: string);
var
  Count: Integer;
begin
  Count := Length(AArtifacts);
  SetLength(AArtifacts, Count + 1);
  AArtifacts[Count] := Default(TLWPTArtifact);
  AArtifacts[Count].Kind := AKind;
  AArtifacts[Count].Path := APath;
end;

function IsLinkObject(const AName: string): Boolean;
var
  Extension: string;
begin
  Extension := LowerCase(ExtractFileExt(AName));
  Result := (Extension = '.o') or (Extension = '.obj')
    or (Extension = '.or') or (Extension = '.a');
end;

function IsLinkArtifact(const AArtifact: TLWPTArtifact): Boolean;
begin
  Result := (AArtifact.Kind = LINK_MAP_KIND)
    or (AArtifact.Kind = LINK_OBJECT_KIND)
    or (AArtifact.Kind = LINK_ROOTS_KIND);
end;

{ The staging root comes first: it can lie below the project root. }
function LinkRoots(const AStaging: TLWPTLinkStaging): LWPT.Core.TStringArray;
begin
  Result := nil;
  SetLength(Result, 2);
  Result[0] := ExcludeTrailingPathDelimiter(
    ExpandFileName(AStaging.StagingRoot));
  Result[1] := ExcludeTrailingPathDelimiter(
    ExpandFileName(AStaging.ProjectRoot));
end;

function CollectLinkFiles(const AStaging: TLWPTLinkStaging):
  TLWPTArtifactArray;
var
  Entry: TLWPTDirectoryEntry;
  Note: string;
  Roots: LWPT.Core.TStringArray;
begin
  Result := nil;
  AddArtifact(Result, LINK_MAP_KIND, RequireLinkMap(AStaging));
  for Entry in ListDirectoryEntries(AStaging.ObjectDirectory, '*',
    faAnyFile) do
    if ((Entry.Attr and faDirectory) = 0) and IsLinkObject(Entry.Name) then
      AddArtifact(Result, LINK_OBJECT_KIND,
        AStaging.ObjectDirectory + '/' + Entry.Name);
  Roots := LinkRoots(AStaging);
  Note := AStaging.StagingRoot + '/' + LINK_ROOTS_NAME;
  WriteRawFile(Note, RawByteString(Roots[0]) + #0 + RawByteString(Roots[1]));
  AddArtifact(Result, LINK_ROOTS_KIND, Note);
end;

{ The end of a staging path that names its session and program, however the
  linker spelled the directories above it. }
function StagingTail(const ARoot: RawByteString): RawByteString;
var
  Names, Position: Integer;
begin
  Names := 0;
  Position := Length(ARoot);
  while Position > 0 do
  begin
    if ARoot[Position] in ['/', '\'] then Inc(Names);
    if Names = STAGING_TAIL_NAMES then Break;
    Dec(Position);
  end;
  Result := Comparable(Copy(ARoot, Position + 1, Length(ARoot)));
end;

procedure RelocateLinkFiles(const AStaging: TLWPTLinkStaging);
var
  Map, Note: string;
  Roots: LWPT.Core.TStringArray;
  Separator: Integer;
  Content, Stored, Tail: RawByteString;
begin
  Map := RequireLinkMap(AStaging);
  Note := AStaging.StagingRoot + '/' + LINK_ROOTS_NAME;
  Stored := ReadRawFile(Note);
  Separator := Pos(#0, Stored);
  if Separator = 0 then
    raise ELWPTError.Create('stored link files name no origin');
  Roots := LinkRoots(AStaging);
  Content := RelocatePaths(ReadRawFile(Map),
    [Copy(Stored, 1, Separator - 1),
     Copy(Stored, Separator + 1, Length(Stored))],
    [RawByteString(Roots[0]), RawByteString(Roots[1])], WINDOWS_PATHS);
  Tail := StagingTail(Copy(Stored, 1, Separator - 1));
  if (Tail <> StagingTail(RawByteString(Roots[0])))
     and (Pos(Tail + '/', Comparable(Content)) > 0) then
    raise ELWPTError.Create('the stored linker map names files of another '
      + 'build session');
  WriteRawFile(Map, Content);
  SysUtils.DeleteFile(Note);
end;

function LinkFileEnvironment(const AMap, AObjectDirectory: string):
  LWPT.Core.TStringArray;
begin
  Result := nil;
  SetLength(Result, 2);
  Result[0] := BUILD_LINK_MAP_ENV + '=' + AMap;
  if AMap = '' then Result[1] := BUILD_OBJECT_DIR_ENV + '='
  else Result[1] := BUILD_OBJECT_DIR_ENV + '=' + AObjectDirectory;
end;

end.

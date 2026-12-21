{ LWPT.PackageFiles — one selection policy for every staged package. }
unit LWPT.PackageFiles;

{$I Shared.inc}
{$J-}

interface

uses
  LWPT.Core;

const
  PackageIgnoreFile = LWPT_DIR + 'ignore';

type
  TLWPTSelectionReason = (srDefault, srProtected, srAuthor,
    srNotIncluded, srExcluded, srIncluded, srPatch);

  TLWPTPackageFile = record
    Path, Pattern: string;
    Reason: TLWPTSelectionReason;
    Included, EscapedPath: Boolean;
  end;
  TLWPTPackageFileArray = array of TLWPTPackageFile;

  TLWPTPackagePreview = record
    Name, ResolvedRef, ComputedHash, ArchiveHash: string;
    HasAuthorRules, RequiresMigration: Boolean;
    Files: TLWPTPackageFileArray;
  end;
  PLWPTPackagePreview = ^TLWPTPackagePreview;

{$IFDEF INSTALL_TESTING}
var
  LocalSnapshotCopiedTestHook: procedure(const ATarget: string);
{$ENDIF}

function PackageWouldSelect(const ASource, AFile: string;
  const AIncludes, AExcludes: LWPT.Core.TStringArray): Boolean;
procedure CopyPackageTree(const ASource, ATarget: string;
  const AIncludes, AExcludes: LWPT.Core.TStringArray;
  const APreview: PLWPTPackagePreview; const AName: string);
procedure ApplyIncludeExclude(const ARoot: string;
  const AIncludes, AExcludes: LWPT.Core.TStringArray;
  const APreview: PLWPTPackagePreview = nil; const AName: string = '');

implementation

uses
  Classes,
  contnrs,
  SysUtils;

type
  TLWPTPackageFilter = class
  private
    FAuthor, FIncludes, FExcludes: LWPT.Core.TStringArray;
    FHasAuthorRules: Boolean;
    FManifestPath: string;
    FPreview: PLWPTPackagePreview;
    FSkipped: TFPStringHashTable;
    FCount: Integer;
    function CopyContents(const ARelative: string): Boolean;
    procedure LoadAuthorRules(const ARoot: string);
    procedure RecordChoice(const AFile: TLWPTPackageFile);
    function Walk(const ADirectory, ARelative: string): Integer;
  public
    constructor Create(const ARoot: string;
      const AIncludes, AExcludes: LWPT.Core.TStringArray);
    function Select(const APath, AFull: string): TLWPTPackageFile;
    procedure Apply(const ARoot: string; const APreview: PLWPTPackagePreview;
      const ASkipped: TFPStringHashTable);
  end;

constructor TLWPTPackageFilter.Create(const ARoot: string;
  const AIncludes, AExcludes: LWPT.Core.TStringArray);
begin
  inherited Create;
  FIncludes := AIncludes;
  FExcludes := AExcludes;
  FManifestPath := IncludeTrailingPathDelimiter(ARoot) + MANIFEST_FILE;
  LoadAuthorRules(ARoot);
end;

procedure TLWPTPackageFilter.LoadAuthorRules(const ARoot: string);
var
  Entries: TLWPTDirectoryEntries;
  Index, Count: Integer;
  Lines: TStringList;
  Stream: TLWPTProtectedFileStream;
  Pattern, Path, Content: string;
  Size: Int64;
begin
  Path := IncludeTrailingPathDelimiter(ARoot) + PackageIgnoreFile;
  if not LongPathFileExists(Path) then Exit;
  { Keep case significant on a case-insensitive filesystem too. }
  Entries := ListDirectoryEntries(ARoot, '*', faAnyFile);
  for Index := 0 to High(Entries) do
    if Entries[Index].Name = PackageIgnoreFile then
    begin
      FHasAuthorRules := True;
      Break;
    end;
  if not FHasAuthorRules then Exit;

  Lines := TStringList.Create;
  try
    Stream := OpenProtectedFileStream(Path, fmOpenRead or fmShareDenyNone);
    try
      Size := Stream.Size;
      if Size > High(Integer) then
        raise EExtractError.CreateFmt('%s is too large', [PackageIgnoreFile]);
      SetLength(Content, Size);
      if Size > 0 then Stream.ReadBuffer(Content[1], Size);
      if (Content <> '') and not IsWellFormedTreePath(Content) then
        raise EExtractError.CreateFmt('%s requires UTF-8 text without NUL bytes',
          [PackageIgnoreFile]);
      if Copy(Content, 1, 3) = #$EF#$BB#$BF then Delete(Content, 1, 3);
      Lines.Text := Content;
    finally
      Stream.Free;
    end;
    Count := 0;
    SetLength(FAuthor, Lines.Count);
    for Index := 0 to Lines.Count - 1 do
    begin
      Pattern := Trim(Lines[Index]);
      if (Pattern = '') or (Pattern[1] = '#') then Continue;
      if Pattern[1] = '!' then
        raise EExtractError.CreateFmt(
          '%s line %d: negated patterns are unsupported',
          [PackageIgnoreFile, Index + 1]);
      FAuthor[Count] := CanonicalPathGlob(Pattern);
      Inc(Count);
    end;
    SetLength(FAuthor, Count);
  finally
    Lines.Free;
  end;
end;

function Matches(const APath: string; const AGlobs: LWPT.Core.TStringArray;
  out APattern: string): Boolean;
var
  Index: Integer;
begin
  for Index := 0 to High(AGlobs) do
    if MatchPathGlob(APath, AGlobs[Index]) then
    begin
      APattern := AGlobs[Index];
      Exit(True);
    end;
  APattern := '';
  Result := False;
end;

function PackagePath(const APath: string): string;
{$IFDEF MSWINDOWS}
var Bytes: RawByteString;
{$ENDIF}
begin
  {$IFDEF MSWINDOWS}
  Bytes := UTF8Encode(UnicodeString(APath));
  SetCodePage(Bytes, DefaultSystemCodePage, False);
  Result := Bytes;
  {$ELSE}
  Result := APath;
  {$ENDIF}
end;

function TLWPTPackageFilter.Select(const APath, AFull: string): TLWPTPackageFile;
var
  ExcludedBy: string;
  IsManifest: Boolean;
begin
  Result := Default(TLWPTPackageFile);
  Result.Path := PackagePath(APath);
  IsManifest := (APath = MANIFEST_FILE) or (FHasAuthorRules
    and SameText(APath, MANIFEST_FILE) and PathsReferToSameObject(AFull, FManifestPath));
  if FHasAuthorRules and (IsManifest or (APath = PackageIgnoreFile)) then
  begin
    if IsManifest and
       (((Length(FIncludes) > 0) and not Matches(APath, FIncludes, ExcludedBy))
         or Matches(APath, FExcludes, ExcludedBy)) then
    begin
      if FPreview = nil then
        raise EExtractError.CreateFmt(
          '%s protects %s. Adjust the dependency include/exclude patterns '
          + 'to keep %s, then run %s install again.',
          [PackageIgnoreFile, MANIFEST_FILE, MANIFEST_FILE, PROGRAM_NAME]);
      FPreview^.RequiresMigration := True;
    end;
    Result.Reason := srProtected;
  end
  else if Matches(Result.Path, FAuthor, Result.Pattern) then
    Result.Reason := srAuthor
  else if (Length(FIncludes) > 0) and not Matches(APath, FIncludes,
    Result.Pattern) then
    Result.Reason := srNotIncluded
  else if Matches(APath, FExcludes, ExcludedBy) then
  begin
    Result.Reason := srExcluded;
    Result.Pattern := ExcludedBy;
  end
  else if Length(FIncludes) > 0 then Result.Reason := srIncluded
  else Result.Reason := srDefault;
  Result.Included := Result.Reason in [srDefault, srProtected, srIncluded];
  { Only selected names enter the portable tree. Report excluded names
    with an explicit byte encoding, even when the author supplied rules. }
  if not IsWellFormedTreePath(Result.Path) then
  begin
    if Result.Included then
      raise EExtractError.CreateFmt('invalid UTF-8 package path "%s"',
        [EscapeTreePath(Result.Path)]);
    if FPreview <> nil then
    begin
      Result.Path := EscapeTreePath(Result.Path);
      Result.EscapedPath := True;
    end;
  end;
end;

function TLWPTPackageFilter.CopyContents(const ARelative: string): Boolean;
begin
  { Reserve all spellings of the control files for the staged decision.
    Every other file can use the same policy without manifest checks. }
  Result := SameText(ARelative, MANIFEST_FILE)
    or SameText(ARelative, PackageIgnoreFile) or Select(ARelative, '').Included;
  if not Result then FSkipped.Add(ARelative, '');
end;

{ Apply the same rules to a file about to be created inside a live
  local package. Its inclusion would invalidate the install snapshot. }
function PackageWouldSelect(const ASource, AFile: string;
  const AIncludes, AExcludes: LWPT.Core.TStringArray): Boolean;
var
  Root, Path, Relative: string;
  Filter: TLWPTPackageFilter;
begin
  Root := IncludeTrailingPathDelimiter(ResolvedOutputPath(ASource, 'local dependency'));
  Path := ResolvedOutputPath(AFile, 'patch destination');
  if not PathContains(Root, Path) then Exit(False);
  Relative := Copy(Path, Length(Root) + 1, MaxInt);
  {$IFDEF MSWINDOWS}
  Relative := StringReplace(Relative, '\', '/', [rfReplaceAll]);
  {$ENDIF}
  Filter := TLWPTPackageFilter.Create(ASource, AIncludes, AExcludes);
  try
    Result := Filter.Select(Relative, Path).Included;
  finally
    Filter.Free;
  end;
end;

procedure TLWPTPackageFilter.RecordChoice(const AFile: TLWPTPackageFile);
begin
  if FPreview = nil then Exit;
  if FCount = Length(FPreview^.Files) then
    SetLength(FPreview^.Files, 2 * FCount + 16);
  FPreview^.Files[FCount] := AFile;
  Inc(FCount);
end;

function TLWPTPackageFilter.Walk(const ADirectory, ARelative: string): Integer;
var
  Entries: TLWPTDirectoryEntries;
  Index: Integer;
  Base, Relative, Full: string;
  Choice: TLWPTPackageFile;
begin
  Result := 0;
  Base := IncludeTrailingPathDelimiter(ADirectory);
  Entries := ListDirectoryEntries(ADirectory, '*', faAnyFile);
  for Index := 0 to High(Entries) do
  begin
    { Legacy consumer globs match native bytes. Even ill-formed POSIX
      names can be removed before the final tree digest. }
    Relative := ARelative + Entries[Index].Name;
    Full := Base + Entries[Index].Name;
    if (Entries[Index].Attr and faDirectory) <> 0 then
    begin
      if Walk(Full, Relative + '/') > 0 then Inc(Result)
      else if not LongPathRemoveDir(Full) then
        raise EExtractError.CreateFmt('cannot remove empty directory "%s"',
          [Relative]);
    end
    else
    begin
      Choice := Select(Relative, Full);
      RecordChoice(Choice);
      if Choice.Included then Inc(Result)
      else if not LongPathDeleteFile(Full) then
        raise EExtractError.CreateFmt('cannot exclude "%s"', [Relative])
      else if Assigned(FSkipped) then FSkipped.Delete(Relative);
    end;
  end;
end;

procedure TLWPTPackageFilter.Apply(const ARoot: string;
  const APreview: PLWPTPackagePreview; const ASkipped: TFPStringHashTable);
begin
  FSkipped := ASkipped;
  FPreview := APreview;
  FCount := 0;
  if APreview <> nil then
  begin
    APreview^.HasAuthorRules := FHasAuthorRules;
    APreview^.RequiresMigration := False;
  end
  else if not FHasAuthorRules and (Length(FIncludes) = 0)
    and (Length(FExcludes) = 0)
    and ((FSkipped = nil) or (FSkipped.Count = 0)) then Exit;
  Walk(ARoot, '');
  { Every omitted payload must correspond to a file that was actually
    removed from this snapshot. Never publish an empty placeholder if
    the rules changed or two filenames collapsed at the destination. }
  if Assigned(FSkipped) and (FSkipped.Count <> 0) then
    raise EExtractError.Create('selection changed while copying. Retry the install');
  if APreview <> nil then SetLength(APreview^.Files, FCount);
end;

procedure SelectPackageTree(const ASource, ATarget: string;
  const AIncludes, AExcludes: LWPT.Core.TStringArray;
  const APreview: PLWPTPackagePreview; const AName: string);
var
  Filter: TLWPTPackageFilter;
  Skipped: TFPStringHashTable;

  procedure StageLocalFiles;
  const
    SkippedPathBucketCount = 1021;
  var
    Hint: TLWPTPackageFilter;
  begin
    if (Length(AIncludes) = 0) and (Length(AExcludes) = 0)
      and not LongPathFileExists(IncludeTrailingPathDelimiter(ASource) + PackageIgnoreFile) then
    begin
      CopyDirTree(ASource, ATarget);
      Exit;
    end;
    Hint := TLWPTPackageFilter.Create(ASource, AIncludes, AExcludes);
    try
      if not Hint.FHasAuthorRules and (Length(AIncludes) = 0)
        and (Length(AExcludes) = 0) then
      begin
        CopyDirTree(ASource, ATarget);
        Exit;
      end;
      { Compare native names byte for byte, including non-UTF-8 POSIX
        names. The default table allocates 196613 buckets per dependency. }
      Skipped := TFPStringHashTable.CreateWith(SkippedPathBucketCount, RSHash);
      Hint.FSkipped := Skipped;
      CopyDirTree(ASource, ATarget, Hint.CopyContents);
    finally
      Hint.Free;
    end;
    {$IFDEF INSTALL_TESTING}
    if Assigned(LocalSnapshotCopiedTestHook) then LocalSnapshotCopiedTestHook(ATarget);
    {$ENDIF}
  end;

begin
  Skipped := nil;
  try
    try
      if ASource <> '' then StageLocalFiles;
      Filter := TLWPTPackageFilter.Create(ATarget, AIncludes, AExcludes);
      try
        Filter.Apply(ATarget, APreview, Skipped);
      finally
        Filter.Free;
      end;
    except
      on E: EExtractError do
      begin
        if AName = '' then raise;
        raise EExtractError.CreateFmt('dependency "%s": %s', [AName, E.Message]);
      end;
    end;
  finally
    Skipped.Free;
  end;
end;

procedure CopyPackageTree(const ASource, ATarget: string;
  const AIncludes, AExcludes: LWPT.Core.TStringArray;
  const APreview: PLWPTPackagePreview; const AName: string);
begin
  SelectPackageTree(ASource, ATarget, AIncludes, AExcludes, APreview, AName);
end;

procedure ApplyIncludeExclude(const ARoot: string;
  const AIncludes, AExcludes: LWPT.Core.TStringArray;
  const APreview: PLWPTPackagePreview; const AName: string);
begin
  SelectPackageTree('', ARoot, AIncludes, AExcludes, APreview, AName);
end;

end.

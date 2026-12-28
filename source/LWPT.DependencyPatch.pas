{ Dependency edits live outside the installed tree. Only the resolver
  applies them to its private, filtered snapshot before hashing it. }
unit LWPT.DependencyPatch;

{$I Shared.inc}
{$J-}
{$modeswitch nestedcomments+}

interface

uses
  SysUtils,

  LWPT.Core,
  LWPT.Manifest,
  LWPT.PackageFiles;

function ProjectPatchFile(const ADep: TDependency): string;
function PatchFilePath(const ARoot, ARelative: string): string;
procedure RequirePatchLayout(const ARoot: string; const AMan: TManifest);
procedure RequirePatchStorage(const ARoot: string; const AMan: TManifest; const APath: string);
function CapturePatch(const AReference, AEdited: string): string;
function PatchBytes(const AText: string): TBytes;
procedure PreparePatch(const ARoot: string; const AMan: TManifest; var ADep: TDependency);
procedure CheckPatchSnapshot(const ARoot: string; const ADep: TDependency);
procedure ApplyDependencyPatch(const ATree, ATmpRoot: string;
  const ADep: TDependency;
  const APreview: PLWPTPackagePreview = nil);

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  Classes,

  LWPT.Archive,
  LWPT.BuildSession,
  LWPT.UnifiedDiff;

function PatchBytes(const AText: string): TBytes;
begin
  Result := nil;
  SetLength(Result, Length(AText));
  if Length(AText) > 0 then Move(AText[1], Result[0], Length(AText));
end;

function ReservedComponent(const AName: string): Boolean;
var
  Stem: string;
  I: Integer;
begin
  Stem := UpperCase(Trim(Copy(AName, 1, Pos('.', AName + '.') - 1)));
  Result := (Stem = 'NUL') or (Stem = 'AUX') or (Stem = 'CON') or (Stem = 'PRN')
    or ((Length(Stem) = 4) and (Stem[4] in ['0'..'9'])
      and ((Copy(Stem, 1, 3) = 'COM') or (Copy(Stem, 1, 3) = 'LPT')));
  for I := 1 to Length(AName) do
    if AName[I] in ['\', ':', '<', '>', '"', '|', '?', '*'] then Exit(True);
end;

{ Only regular files beneath real directories. Validate before creating
  a parent, reading a file, removing anything or interpreting a hunk. }
function TreeFilePath(const ARoot, ARelative: string; const ATarget: Boolean): string;
var
  Parts: LWPT.Core.TStringArray;
  I: Integer;
  Part: string;
  {$IFDEF UNIX}
  Info: BaseUnix.Stat;
  {$ENDIF}

  procedure Invalid(const AReason: string);
  begin
    raise EManifestError.CreateFmt('invalid patch path "%s": %s', [ARelative, AReason]);
  end;

begin
  if (ARelative = '') or (ATarget and (LooksLikeAbsoluteArchivePath(ARelative)
     or not IsStrictUTF8WithoutControls(ARelative) or (Length(ARelative) > 4096)
     or (ArchivePathPlatformAlias(ARelative) <> ''))) then Invalid('expected a portable relative path');
  Result := ExpandFileName(ARoot);
  if IsDirSymlinkOrJunction(Result) then Invalid('linked root');
  Parts := ARelative.Split(['/']);
  for I := 0 to High(Parts) do
  begin
    Part := Parts[I];
    if (Part = '') or (Part = '.') or (Part = '..') or (ATarget and
       ((Length(Part) > 255) or (Part[Length(Part)] in ['.', ' '])
        or SameText(Part, '.git') or ReservedComponent(Part))) then
      Invalid('unsafe path component');
    {$IFDEF MSWINDOWS}
    { Patch paths are UTF-8 on every platform. Filesystem operations
      accept native strings, never a best-fit spelling. }
    Part := string(UTF8Decode(Parts[I]));
    if UnicodeString(Part) <> UTF8Decode(Parts[I]) then
      Invalid('name is not representable in the active code page');
    {$ENDIF}
    Result := DirectoryPrefix(Result) + Part;
    if IsDirSymlinkOrJunction(Result) then Invalid('linked path');
    {$IFDEF UNIX}
    if FpLStat(Result, Info) = 0 then
    begin
      if (I < High(Parts)) and not FpS_ISDIR(Info.st_mode) then Invalid('expected directory');
      if (I = High(Parts)) and not FpS_ISREG(Info.st_mode) then Invalid('expected regular file');
    end
    else if FpGetErrNo <> ESysENOENT then Invalid('cannot inspect path');
    {$ELSE}
    if (I < High(Parts)) and LongPathFileExists(Result) then Invalid('expected directory');
    if (I = High(Parts)) and LongPathDirectoryExists(Result) then Invalid('expected regular file');
    {$ENDIF}
  end;
  { PathContains reads a backslash in a Unix name as a separator. Only a
    patch target needs it: tree names have no other way out of the root. }
  {$IF DEFINED(BSD) AND NOT DEFINED(DARWIN)}
  if ATarget then RemoveLeftoverName(Result);
  {$ENDIF}
  if (ATarget and not PathContains(ARoot, Result))
     or HasMultipleFileLinks(Result) then
    Invalid('expected an unlinked file inside its root');
end;

function ProjectPatchFile(const ADep: TDependency): string;
begin
  Result := ADep.PatchFile;
  if Result = '' then Result := 'patches/' + ADep.Name + '.patch';
end;

function PatchFilePath(const ARoot, ARelative: string): string;
begin
  Result := TreeFilePath(ARoot, ARelative, True);
end;

function ReadText(const APath: string): string;
var
  Stream: TLWPTProtectedFileStream;
  Data: TBytes;
begin
  Stream := OpenProtectedFileStream(APath, fmOpenRead or fmShareDenyNone);
  try
    if (Stream.Size < 0) or (Stream.Size > PATCH_MAX_BYTES) then
      raise EManifestError.Create('patch input exceeds 16 MiB: ' + APath);
    SetLength(Data, Stream.Size);
    if Length(Data) > 0 then Stream.ReadBuffer(Data[0], Length(Data));
  finally
    Stream.Free;
  end;
  Data := NormalizeTreeHashContent(Data);
  if Length(Data) = 0 then Exit('');
  SetString(Result, PAnsiChar(@Data[0]), Length(Data));
  if Pos(#0, Result) <> 0 then
    raise EManifestError.Create('cannot patch binary file: ' + APath);
end;

function SessionStorage(const ARoot: string; const AMan: TManifest): string;
begin
  Result := BuildSessionsProjectRoot(ARoot,
    ResolveBuildSessionsRoot(ARoot, ResolveSessionsDir(AMan), ARoot));
end;

function Inside(const ADirectory, APath: string): Boolean;
begin
  Result := PathContains(ADirectory, APath)
    or PathContains(ResolvedOutputPath(ADirectory, 'patch storage'),
      ResolvedOutputPath(APath, 'patch storage'));
end;

procedure RequirePatchStorage(const ARoot: string; const AMan: TManifest; const APath: string);
begin
  if SameText(ExtractFileName(APath), MANIFEST_FILE)
     or SameText(ExtractFileName(APath), LOCKFILE)
     or SameText(ExtractFileName(APath), PackageIgnoreFile)
     or Inside(ResolveStoragePath(ARoot, LWPT_DIR), APath)
     or Inside(ResolveStoragePath(ARoot, ResolveModulesDir(AMan)), APath)
     or Inside(ResolveStoragePath(ARoot, ResolveArchivesDir(AMan)), APath)
     or Inside(ResolveStoragePath(ARoot, ResolveTmpDir(AMan)), APath)
     or Inside(SessionStorage(ARoot, AMan), APath)
     or Inside(ResolveStoragePath(ARoot, ResolveCfgFile(AMan)), APath)
     or PathsReferToSameObject(ResolveStoragePath(ARoot, ResolveCfgFile(AMan)), APath) then
    raise EManifestError.Create('store patches outside toolkit state: ' + APath);
end;

{ Check the authored and editable trees before install recovery or
  repair can sweep a redirected temporary root. The session base may
  be shared. Only the project-specific directory is toolkit storage. }
procedure RequirePatchLayout(const ARoot: string; const AMan: TManifest);
var
  Edits, Tmp: string;
  Dep: TDependency;

  procedure ProtectEdits(const AStorage: string);
  begin
    if Inside(AStorage, Edits) or Inside(Edits, AStorage) then
      raise EManifestError.Create('patch edits cannot overlap toolkit state: ' + AStorage);
  end;

begin
  Tmp := ResolveStoragePath(ARoot, ResolveTmpDir(AMan));
  Edits := ResolveStoragePath(ARoot, PATCH_EDITS_DIR);
  ProtectEdits(Tmp);
  if Inside(Tmp, ResolveStoragePath(ARoot, 'patches')) then
    raise EManifestError.Create('store patches outside toolkit state: ' + Tmp);
  { Reserve the same storage before the first edit and on every replay. }
  ProtectEdits(ResolveStoragePath(ARoot, ResolveModulesDir(AMan)));
  ProtectEdits(ResolveStoragePath(ARoot, ResolveArchivesDir(AMan)));
  ProtectEdits(ResolveStoragePath(ARoot, ResolveCfgFile(AMan)));
  ProtectEdits(SessionStorage(ARoot, AMan));
  for Dep in AMan.Deps do
    if Dep.PatchFile <> '' then
      RequirePatchStorage(ARoot, AMan, PatchFilePath(ARoot, Dep.PatchFile));
end;

procedure PreparePatch(const ARoot: string; const AMan: TManifest; var ADep: TDependency);
var
  Path: string;
begin
  if ADep.PatchFile = '' then Exit;
  Path := PatchFilePath(ARoot, ADep.PatchFile);
  RequirePatchStorage(ARoot, AMan, Path);
  if not LongPathFileExists(Path) then
    raise EManifestError.CreateFmt('dependency "%s": missing patch "%s"',
      [ADep.Name, ADep.PatchFile]);
  ADep.PatchText := ReadText(Path);
  if ADep.PatchText = '' then
    raise EManifestError.Create('empty patch for dependency ' + ADep.Name);
  ADep.PatchHash := SHA256BytesPrefixed(PatchBytes(ADep.PatchText));
end;

procedure CheckPatchSnapshot(const ARoot: string; const ADep: TDependency);
begin
  if (ADep.PatchFile <> '') and
     (ReadText(PatchFilePath(ARoot, ADep.PatchFile)) <> ADep.PatchText) then
    raise EConcurrencyError.Create('patch changed during installation: ' + ADep.PatchFile);
end;

function CapturePatch(const AReference, AEdited: string): string;
var
  Files, Lines: TStringList;
  Name, OldPath, NewPath, BeforeText, AfterText: string;
  WasPresent, IsPresent: Boolean;
  I, J, First: Integer;
  Size: Int64;
begin
  Files := TStringList.Create;
  Lines := TStringList.Create;
  try
    Files.CaseSensitive := True;

    Lines.LineBreak := #10;
    CollectTreeEntries(AReference, Files);
    CollectTreeEntries(AEdited, Files);
    for I := 0 to Files.Count - 1 do
      if PtrInt(Files.Objects[I]) <> Ord(tekFile) then
        raise EManifestError.Create('patch cannot contain links: ' + Files[I]);
    Files.CustomSort(@TreeHashPathCompare);
    Size := 0;
    for I := 0 to Files.Count - 1 do
    begin
      Name := Files[I];
      if (I > 0) and (Files[I - 1] = Name) then Continue;
      { Entries came from the strict, link-free tree walk. A name
        unsuitable for a portable patch can still be left unchanged. }
      OldPath := TreeFilePath(AReference, Name, False);
      NewPath := TreeFilePath(AEdited, Name, False);
      WasPresent := LongPathFileExists(OldPath);
      IsPresent := LongPathFileExists(NewPath);
      if WasPresent and IsPresent and (SHA256File(OldPath) = SHA256File(NewPath)) then
        Continue;
      OldPath := PatchFilePath(AReference, Name);
      NewPath := PatchFilePath(AEdited, Name);
      BeforeText := '';
      AfterText := '';
      if WasPresent then BeforeText := ReadText(OldPath);
      if IsPresent then AfterText := ReadText(NewPath);
      First := Lines.Count;
      AppendUnifiedDiff(Lines, Name, BeforeText, AfterText, WasPresent, IsPresent);
      for J := First to Lines.Count - 1 do Inc(Size, Length(Lines[J]) + 1);
      if (Size > PATCH_MAX_BYTES) or (Lines.Count > PATCH_MAX_LINES) then
        raise EManifestError.Create('patch exceeds 16 MiB or 250000 lines');
    end;
    Result := Lines.Text;
  finally
    Lines.Free;
    Files.Free;
  end;
end;

procedure ApplyDependencyPatch(const ATree, ATmpRoot: string;
  const ADep: TDependency;
  const APreview: PLWPTPackagePreview);
var
  Reader: TLWPTPatchReader;
  Seen: TStringList;
  Path, Content: string;
  Target: string;

  procedure RecordPreview;
  var
    I: Integer;
  begin
    if APreview = nil then Exit;
    I := 0;
    while (I < Length(APreview^.Files)) and (APreview^.Files[I].Path <> Reader.Name) do Inc(I);
    if I = Length(APreview^.Files) then SetLength(APreview^.Files, I + 1);
    APreview^.Files[I].Path := Reader.Name;
    APreview^.Files[I].Reason := srPatch;
    APreview^.Files[I].Pattern := ADep.PatchFile;
    APreview^.Files[I].Included := not Reader.Deletion;
  end;

begin
  if ADep.PatchFile = '' then Exit;
  Target := '';
  try
    Reader := TLWPTPatchReader.Create(ADep.PatchText);
    try
      Seen := TStringList.Create;
      try
        Seen.Sorted := True;
        while Reader.NextFile do
        begin
          Target := Reader.Name;
          Path := PatchFilePath(ATree, Reader.Name);
          { A text delta changes the selected source. It cannot replace
            the package's filtering policy or its dependency declarations. }
          if SameText(ExtractFileName(Path), MANIFEST_FILE)
             or SameText(ExtractFileName(Path), PackageIgnoreFile) then
            raise EManifestError.Create('cannot patch package metadata: ' + Reader.Name);
          if Seen.IndexOf(Reader.Name) >= 0 then
            raise EManifestError.Create('duplicate patch target: ' + Reader.Name);
          Seen.Add(Reader.Name);
          if LongPathFileExists(Path) = Reader.Addition then
            raise EManifestError.CreateFmt('patch "%s" hunk 1: unexpected file presence',
              [Reader.Name]);
          if Reader.Addition then Content := ''
          else Content := ReadText(Path);
          Target := '';
          Content := Reader.Apply(Content);
          RecordPreview;
          if Reader.Deletion then
          begin
            if not LongPathDeleteFile(Path) then
              raise EManifestError.Create('cannot remove patch target: ' + Reader.Name);
          end
          else
          begin
            if not LongPathForceDirectories(ExtractFileDir(Path)) then
              raise EManifestError.Create('cannot create patch directory: ' + Reader.Name);
            AtomicWriteBytes(Path, ATmpRoot, PatchBytes(Content));
          end;
        end;
        Seen.Clear;
        CollectTreeEntries(ATree, Seen);
        if Seen.Count = 0 then
          raise EManifestError.Create('patch would leave an empty module. '
            + 'Keep at least one file for a fresh checkout');
      finally
        Seen.Free;
      end;
    finally
      Reader.Free;
    end;
  except
    on E: Exception do
    begin
      if Target <> '' then Target := 'target "' + Target + '" hunk 1: ';
      raise EManifestError.CreateFmt('dependency "%s", patch "%s": %s%s',
        [ADep.Name, ADep.PatchFile, Target, E.Message]);
    end;
  end;
end;

end.

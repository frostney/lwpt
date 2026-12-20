{ LWPT.Command.Format — format subcommand entrypoint and scope expansion. }
unit LWPT.Command.Format;

{$I Shared.inc}
{$J-}
{$modeswitch nestedcomments+}

interface

uses
  Classes;

function CmdFormat(const AManifestPath: string; ACheckOnly: Boolean;
  const ASelectors: TStrings = nil): Integer;
procedure ExpandFormatPattern(const APattern: string; AList: TStringList;
  AErrorOnMissingLiteral: Boolean; const AFollowLinks: Boolean = True);

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  SysUtils,

  LWPT.BuildSession,
  LWPT.Core,
  LWPT.Formatter,
  LWPT.Manifest,
  LWPT.OutputRenderer,
  LWPT.SourceSelection;

{ Wraps the LWPT.Formatter unit (converted from GocciaScript format.pas).
  `lwpt format`         rewrites files in place
  `lwpt format --check` reports files that need formatting, exits 1 if any
  =========================================================================== }

{ ===========================================================================
  Format scope resolution — ADR-0007.

  The scope is composed declaratively from the manifest:
    seed     = [package].units (each as plain dir, non-recursive)
    add      = [format].include (globs)
    protect  = toolkit state (.lwpt/** plus any [lwpt] modules-dir /
               archives-dir / tmp-dir / cfg-file override paths, and the
               project-owned namespace below a sessions-dir override)
               unless matched by an explicit include
    subtract = [format].exclude (globs)

  Glob syntax:
    *   matches one path segment (no /)
    **  matches any depth (recursion is explicit)
    ?   matches one non-/ character
    literal (no glob chars) → either a file or a dir-shorthand expansion

  Plain dir shorthand: `tests` ≡ `tests/` ≡ `tests/*.{pas,inc,dpr,lpr}`
  (top-level only). Hidden files / dirs (leading `.`) are skipped by
  wildcard segments; a segment that itself starts with `.` names the
  hidden entry explicitly and matches it (shell glob convention —
  needed so `exclude = [".lwpt/**"]` can carve out units entries that
  point into .lwpt/).

  Missing literal paths → EManifestError. Missing glob matches → silent.
  =========================================================================== }
const
  FORMATTABLE_EXTS: array[0..3] of string = ('.pas', '.inc', '.dpr', '.lpr');

function IsFormattableExt(const AName: string): Boolean; inline;
var
  Ext: string;
  i: Integer;
begin
  Ext := LowerCase(ExtractFileExt(AName));
  for i := Low(FORMATTABLE_EXTS) to High(FORMATTABLE_EXTS) do
    if Ext = FORMATTABLE_EXTS[i] then Exit(True);
  Result := False;
end;

function IsHiddenName(const AName: string): Boolean; inline;
begin
  Result := (Length(AName) > 0) and (AName[1] = '.');
end;

function PatternHasGlobChars(const APattern: string): Boolean; inline;
begin
  Result := (Pos('*', APattern) > 0) or (Pos('?', APattern) > 0);
end;

{ Single-segment glob match: * matches any sequence of non-'/' chars,
  ? matches exactly one non-'/' char, anything else is literal. The
  segment has no '/' by construction (we split first). Case-sensitive
  per ADR-0007. Standard iterative-star-backtracking algorithm — no
  recursion, O(N*M) worst case but the M (pattern length) is tiny. }
function MatchSegment(const APattern, AName: string): Boolean;
var
  P, N, StarP, StarN: Integer;
begin
  P := 1; N := 1;
  StarP := 0; StarN := 0;
  while N <= Length(AName) do
  begin
    if (P <= Length(APattern)) and (APattern[P] = '?') then
    begin Inc(P); Inc(N); end
    else if (P <= Length(APattern)) and (APattern[P] = '*') then
    begin StarP := P; Inc(P); StarN := N; end
    else if (P <= Length(APattern)) and (APattern[P] = AName[N]) then
    begin Inc(P); Inc(N); end
    else if StarP <> 0 then
    begin P := StarP + 1; Inc(StarN); N := StarN; end
    else
      Exit(False);
  end;
  while (P <= Length(APattern)) and (APattern[P] = '*') do Inc(P);
  Result := P > Length(APattern);
end;

procedure SplitGlobSegments(const APattern: string; ASegments: TStringList);
var
  i, Start: Integer;
begin
  ASegments.Clear;
  Start := 1;
  for i := 1 to Length(APattern) do
    if APattern[i] = '/' then
    begin
      if i > Start then
        ASegments.Add(Copy(APattern, Start, i - Start));
      Start := i + 1;
    end;
  if Start <= Length(APattern) then
    ASegments.Add(Copy(APattern, Start, MaxInt));
end;

{ FindFirst in FPC 3.2.2 drops the part of a Unix name before the last
  backslash. Preserve raw names in the inventory used by selectors. }
function FormatEntries(const ADir: string; const AFollowLinks: Boolean): TLWPTDirectoryEntries;
{$IFDEF UNIX}
var
  Dir: pDir;
  Entry: pDirent;
  Name, Base: string;
  Attr, Count: Integer;
begin
  if AFollowLinks then Exit(ListDirectoryEntries(ADir, '*', faAnyFile));
  Result := nil;
  Count := 0;
  Dir := FpOpenDir(PChar(ADir));
  if Dir = nil then Exit;
  try
    Base := IncludeTrailingPathDelimiter(ADir);
    repeat
      Entry := FpReadDir(Dir^);
      if Entry = nil then Break;
      Name := StrPas(PChar(@Entry^.d_name[0]));
      if (Name = '.') or (Name = '..') then Continue;
      Attr := FileGetAttr(Base + Name);
      if Attr = -1 then Continue;
      if Count >= Length(Result) then SetLength(Result, Count * 2 + 16);
      Result[Count].Name := Name;
      Result[Count].Attr := Attr;
      Inc(Count);
    until False;
    SetLength(Result, Count);
  finally
    FpCloseDir(Dir^);
  end;
end;
{$ELSE}
begin
  Result := ListDirectoryEntries(ADir, '*', faAnyFile);
end;
{$ENDIF}

{ Non-recursive walk for a unit root or manifest directory shorthand. }
procedure CollectFormattableInDir(const ADir: string; AList: TStringList;
  const AFollowLinks: Boolean);
var
  Entry: TLWPTDirectoryEntry;
  Base: string;
begin
  if not DirectoryExists(ADir) then Exit;
  { Expand only manifest roots. ExpandFileName would turn a backslash
    inside a discovered Unix name into a directory boundary. }
  Base := ADir;
  if (Base = '') or (Base[1] <> PathDelim) then Base := ExpandFileName(Base);
  if Base[Length(Base)] <> PathDelim then Base := Base + PathDelim;
  for Entry in FormatEntries(Base, AFollowLinks) do
    if not IsHiddenName(Entry.Name) and ((Entry.Attr and faDirectory) = 0)
       and IsFormattableExt(Entry.Name) then
    begin
      if AFollowLinks then AList.Add(ExpandFileName(Base + Entry.Name))
      else AList.Add(Base + Entry.Name);
    end;
end;

{ Recursive glob walker. ASegments is the glob split on '/'. AIndex is
  the current segment index. ABase is the current directory. Adds every
  matching file to AList (only files, only formattable extensions).
  Handles `**` as zero-or-more directory levels. }
procedure WalkSegments(const ABase: string; ASegments: TStringList;
  AIndex: Integer; AList: TStringList; const AFollowLinks: Boolean);
var
  Entry: TLWPTDirectoryEntry;
  Seg, EntryPath: string;
  Recursive, Last: Boolean;
begin
  if AIndex >= ASegments.Count then
  begin
    CollectFormattableInDir(ABase, AList, AFollowLinks);
    Exit;
  end;

  Seg := ASegments[AIndex];
  Recursive := Seg = '**';
  Last := AIndex = ASegments.Count - 1;
  if Recursive then
    WalkSegments(ABase, ASegments, AIndex + 1, AList, AFollowLinks);

  for Entry in FormatEntries(ABase, AFollowLinks) do
  begin
    { A leading dot opts into hidden entries for this segment only. }
    if IsHiddenName(Entry.Name) and not IsHiddenName(Seg) then Continue;
    if not Recursive and not MatchSegment(Seg, Entry.Name) then Continue;
    EntryPath := IncludeTrailingPathDelimiter(ABase) + Entry.Name;
    if (Entry.Attr and faDirectory) = 0 then
    begin
      if Last and not Recursive and IsFormattableExt(Entry.Name) then
      begin
        if AFollowLinks then AList.Add(ExpandFileName(EntryPath))
        else AList.Add(EntryPath);
      end;
      Continue;
    end;
    if not AFollowLinks and IsDirSymlinkOrJunction(EntryPath) then Continue;
    if Recursive then
      WalkSegments(EntryPath, ASegments, AIndex, AList, AFollowLinks)
    else if not Last then
      WalkSegments(EntryPath, ASegments, AIndex + 1, AList, AFollowLinks);
  end;
end;

{ Expand one [format] include/exclude entry into AList. Literal paths
  either resolve to a file (added if formattable) or a dir (expanded
  via the plain-dir shorthand). Glob patterns are walked via the
  algorithm above. AErrorOnMissingLiteral controls behavior when the
  entry has no glob chars and resolves to nothing (per ADR-0007:
  literals assert presence; globs are silent on zero match). }
procedure ExpandFormatPattern(const APattern: string; AList: TStringList;
  AErrorOnMissingLiteral: Boolean; const AFollowLinks: Boolean);
var
  Cleaned: string;
  Segments: TStringList;
begin
  if APattern = '' then Exit;

  Cleaned := APattern;
  if Cleaned[Length(Cleaned)] = '/' then
    Delete(Cleaned, Length(Cleaned), 1);
  if Cleaned = '' then Exit;

  if not PatternHasGlobChars(Cleaned) then
  begin
    if FileExists(Cleaned) then
    begin
      if IsFormattableExt(Cleaned) then
        AList.Add(ExpandFileName(Cleaned));
    end
    else if DirectoryExists(Cleaned) then
      CollectFormattableInDir(Cleaned, AList, AFollowLinks)
    else if AErrorOnMissingLiteral then
      raise EManifestError.CreateFmt(
        '[format] literal path "%s" does not exist', [APattern]);
    Exit;
  end;

  Segments := TStringList.Create;
  try
    SplitGlobSegments(Cleaned, Segments);
    if Segments.Count > 0 then
      WalkSegments(ExpandFileName('.'), Segments, 0, AList, AFollowLinks);
  finally
    Segments.Free;
  end;
end;

procedure DedupAbsolutePaths(AList: TStringList);
var i: Integer;
begin
  AList.Sort;
  i := AList.Count - 1;
  while i > 0 do
  begin
    if AList[i] = AList[i - 1] then AList.Delete(i);
    Dec(i);
  end;
end;

function CmdFormat(const AManifestPath: string; ACheckOnly: Boolean;
  const ASelectors: TStrings): Integer;
var
  Man : TManifest;
  Files, ExplicitIncludeSet, ExcludeSet, FinalFiles : TStringList;
  ProtectedRoots : TStringList;
  i, Changed, Skipped : Integer;
  Path, ProtectedCfgFile, SkipReason : string;
  RunMode : TRunMode;
  Focused: Boolean;

  procedure AddProtectedRoot(const ADir: string);
  begin
    if ADir = '' then Exit;
    ProtectedRoots.Add(IncludeTrailingPathDelimiter(ExpandFileName(ADir)));
  end;

  function IsToolkitStatePath(const AAbsPath: string): Boolean;
  var r: Integer;
  begin
    if AAbsPath = ProtectedCfgFile then Exit(True);
    for r := 0 to ProtectedRoots.Count - 1 do
      if Copy(AAbsPath, 1, Length(ProtectedRoots[r])) = ProtectedRoots[r] then
        Exit(True);
    Result := False;
  end;

begin
  Man := LoadManifest(AManifestPath);
  Focused := (ASelectors <> nil) and (ASelectors.Count > 0);

  if ACheckOnly then
    RunMode := rmCheck
  else
    RunMode := rmFormat;

  Files              := TStringList.Create;
  ExplicitIncludeSet := TStringList.Create;
  ExcludeSet         := TStringList.Create;
  FinalFiles         := TStringList.Create;
  ProtectedRoots     := TStringList.Create;
  try
    { Paths and globs are case-sensitive on every platform (ADR-0007).
      TStringList defaults to case-insensitive lookup, so make the
      membership sets match the format-scope contract explicitly. }
    Files.CaseSensitive              := True;
    ExplicitIncludeSet.CaseSensitive := True;
    ExcludeSet.CaseSensitive         := True;
    FinalFiles.CaseSensitive         := True;
    ProtectedRoots.CaseSensitive     := True;

    { Seed: [package].units (non-recursive — see ADR-0007). }
    for i := 0 to High(Man.Units) do
      CollectFormattableInDir(Man.Units[i], Files, not Focused);

    { Add: [format].include. Keep the resolved set separately because
      explicit includes override the default toolkit-state exclusion. }
    for i := 0 to High(Man.FormatIncludes) do
      ExpandFormatPattern(Man.FormatIncludes[i], ExplicitIncludeSet, True, not Focused);
    Files.AddStrings(ExplicitIncludeSet);

    { Fallback: both sources empty → walk cwd non-recursively. Lets
      single-file scripts work without manifest ceremony. }
    if (Length(Man.Units) = 0) and (Length(Man.FormatIncludes) = 0) then
      CollectFormattableInDir('.', Files, not Focused);

    { Subtract: [format].exclude. Same expansion rules as include. }
    for i := 0 to High(Man.FormatExcludes) do
      ExpandFormatPattern(Man.FormatExcludes[i], ExcludeSet, True, not Focused);

    DedupAbsolutePaths(Files);
    DedupAbsolutePaths(ExplicitIncludeSet);
    DedupAbsolutePaths(ExcludeSet);

    { [lwpt] can redirect any of these outside .lwpt/, so each resolved
      path is protected individually alongside the fixed root. }
    AddProtectedRoot(LWPT_DIR);
    AddProtectedRoot(ResolveModulesDir(Man));
    AddProtectedRoot(ResolveArchivesDir(Man));
    AddProtectedRoot(ResolveTmpDir(Man));
    Path := ExtractFileDir(ExpandFileName(AManifestPath));
    AddProtectedRoot(BuildSessionsProjectRoot(Path,
      ResolveBuildSessionsRoot(Path, ResolveSessionsDir(Man),
        GetCurrentDir)));
    ProtectedCfgFile := ExpandFileName(ResolveCfgFile(Man));

    for i := 0 to Files.Count - 1 do
    begin
      Path := Files[i];
      if ExcludeSet.IndexOf(Path) >= 0 then Continue;
      if IsToolkitStatePath(Path)
         and (ExplicitIncludeSet.IndexOf(Path) < 0) then Continue;
      FinalFiles.Add(Path);
    end;

    NarrowSourceFiles('format', ExtractFileDir(ExpandFileName(AManifestPath)),
      ASelectors, FinalFiles);
    if FinalFiles.Count = 0 then
    begin
      if ACheckOnly then
        WriteCommandResultLine('no source files in scope')
      else
        WriteLn('no source files in scope');
      Exit(0);
    end;

    Changed := 0;
    Skipped := 0;
    for i := 0 to FinalFiles.Count - 1 do
      if FormatFile(FinalFiles[i], RunMode, SkipReason, Man.FormatSortUses) then
      begin
        Inc(Changed);
        if ACheckOnly then
          WriteCommandResultLine('  needs formatting: '
            + ExtractFileName(FinalFiles[i]))
        else
          WriteLn('  formatted: ', ExtractFileName(FinalFiles[i]));
      end
      else if SkipReason <> '' then
      begin
        { Not lexically valid Pascal: left untouched rather than guessed
          at, and never counted as correctly formatted. }
        Inc(Skipped);
        if ACheckOnly then
          WriteCommandResultLine('  could not check: ' + SkipReason)
        else
          WriteLn('  left unformatted: ', SkipReason);
      end;

    if ACheckOnly then
    begin
      WriteCommandResultLine('');
      if (ExcludeSet.Count > 0) and not Focused then
        WriteCommandResultLine(IntToStr(ExcludeSet.Count)
          + ' file(s) skipped via [format] exclude');
      if Skipped > 0 then
        WriteCommandResultLine(IntToStr(Skipped) + ' of '
          + IntToStr(FinalFiles.Count)
          + ' file(s) could not be checked: not lexically valid Pascal');
      if Changed > 0 then
        WriteCommandResultLine(IntToStr(Changed) + ' of '
          + IntToStr(FinalFiles.Count) + ' file(s) need formatting');
      if (Changed = 0) and (Skipped = 0) then
      begin
        WriteCommandResultLine(IntToStr(FinalFiles.Count)
          + ' file(s) checked — all correctly formatted');
        Result := 0;
      end
      else
        Result := 1;
    end
    else
    begin
      WriteLn;
      if (ExcludeSet.Count > 0) and not Focused then
        WriteLn(ExcludeSet.Count, ' file(s) skipped via [format] exclude');
      if Skipped > 0 then
        WriteLn(Skipped, ' of ', FinalFiles.Count,
                ' file(s) left unformatted: not lexically valid Pascal');
      WriteLn(Changed, ' of ', FinalFiles.Count,
              ' file(s) formatted');
      Result := 0;
    end;
  finally
    Files.Free;
    ExplicitIncludeSet.Free;
    ExcludeSet.Free;
    FinalFiles.Free;
    ProtectedRoots.Free;
  end;
end;

end.

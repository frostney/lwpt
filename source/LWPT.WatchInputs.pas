{ LWPT.WatchInputs — freeze the eligible targets for a cycle. Poll the
  bytes of the original scope even when only part of it is running. }
unit LWPT.WatchInputs;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,

  LWPT.Changes,
  LWPT.Core,
  LWPT.DependencyGraph,
  LWPT.Manifest;

type
  ELWPTWatchInputError = class(ELWPTError);

  TLWPTWatchSnapshot = class
  private
    FFiles: TStringList;
    FDigests: TStringArray;
    FElapsed: QWord;
  public
    constructor Create;
    destructor Destroy; override;
    property Elapsed: QWord read FElapsed;
    function Matches(const APath, ADigest: string): Boolean;
    function ChangesSince(const APrevious: TLWPTWatchSnapshot): TLWPTChanges;
  end;

  TLWPTWatchInputs = class
  private
    FRoot, FKind: string;
    FManifest: TManifest;
    FGraphs: TLWPTDependencyGraphs;
    FExcluded, FRoots: TStringList;
    procedure IncludePath(const APath: string);
    procedure ExcludePath(const APath: string);
    procedure Hooks(const AItems: THookArray);
    function IsExcluded(const APath: string): Boolean;
  public
    constructor Create(const AManifest: TManifest; const AKind: string;
      const ASelectors: TStrings; const AReport: string);
    destructor Destroy; override;
    function Capture: TLWPTWatchSnapshot;
    function Affected(const AChanges: TLWPTChanges;
      out AEntries: TStringArray): Boolean;
  end;

implementation

uses
  StrUtils,
  SysUtils,

  LWPT.BuildSession,
  LWPT.Command.Common,
  LWPT.Command.Dependencies,
  LWPT.GitIgnore,
  LWPT.Impact,
  LWPT.ObjectStore,
  LWPT.TestInventory,
  LWPT.WatchState,
  LWPT.WorkerBudget;

function UniqueNames: TStringList;
begin
  Result := TStringList.Create;
  { Case-only changes are events even on a case-insensitive volume. }
  Result.CaseSensitive := True;
  Result.UseLocale := False;
  Result.Sorted := True;
  Result.Duplicates := dupIgnore;
end;

constructor TLWPTWatchSnapshot.Create;
begin
  inherited Create;
  FFiles := UniqueNames;
end;

destructor TLWPTWatchSnapshot.Destroy;
begin
  FFiles.Free;
  inherited;
end;

function TLWPTWatchSnapshot.Matches(const APath, ADigest: string): Boolean;
var
  Index: Integer;
begin
  Index := FFiles.IndexOf(ExpandFileName(APath));
  Result := (Index >= 0) and (FDigests[Index] = ADigest);
end;

function TLWPTWatchSnapshot.ChangesSince(const APrevious: TLWPTWatchSnapshot): TLWPTChanges;
var
  I, Previous: Integer;
begin
  Result := Default(TLWPTChanges);
  for I := 0 to APrevious.FFiles.Count - 1 do
    if FFiles.IndexOf(APrevious.FFiles[I]) < 0 then
      AddChange(Result, ckDeleted, APrevious.FFiles[I]);
  for I := 0 to FFiles.Count - 1 do
  begin
    Previous := APrevious.FFiles.IndexOf(FFiles[I]);
    if Previous < 0 then AddChange(Result, ckAdded, FFiles[I])
    else if FDigests[I] <> APrevious.FDigests[Previous] then
      AddChange(Result, ckModified, FFiles[I]);
  end;
end;

procedure TLWPTWatchInputs.IncludePath(const APath: string);
var
  Full: string;
begin
  if APath = '' then Exit;
  Full := ExcludeTrailingPathDelimiter(ExpandFileName(APath));
  if SameFileName(FRoot, Full) then Exit;
  { A compiler option can name an entire volume or an ancestor
    directory. Do not turn that into an implicit scan of the whole disk. }
  if (Full = '') or PathContains(Full, FRoot) then
    raise ELWPTWatchInputError.Create('watch input contains the project root: ' + APath);
  FRoots.Add(Full);
end;

procedure TLWPTWatchInputs.ExcludePath(const APath: string);
var
  Full: string;
begin
  if APath = '' then Exit;
  Full := ExcludeTrailingPathDelimiter(ExpandFileName(APath));
  if (Full = '') or PathContains(Full, FRoot) then
    raise ELWPTWatchInputError.Create('watch output contains the project root: ' + APath);
  FExcluded.Add(Full);
end;

procedure TLWPTWatchInputs.Hooks(const AItems: THookArray);
var
  Hook: THook;
  Pattern: string;
begin
  for Hook in AItems do
  begin
    ExcludePath(Hook.Output);
    IncludePath(Hook.Runnable.Command);
    for Pattern in Hook.Inputs do
      IncludePath(StaticGlobPrefix(CanonicalPathGlob(Pattern)));
  end;
end;

function TLWPTWatchInputs.IsExcluded(const APath: string): Boolean;
var
  Path: string;
begin
  Path := APath;
  while Path <> '' do
  begin
    if FExcluded.IndexOf(Path) >= 0 then Exit(True);
    if (Path = FRoot) or (Path = ExtractFileDir(Path)) then Break;
    Path := ExtractFileDir(Path);
  end;
  Result := False;
end;

constructor TLWPTWatchInputs.Create(const AManifest: TManifest; const AKind: string;
  const ASelectors: TStrings; const AReport: string);
var
  Graph: TLWPTDependencyGraph;
  Entry: TLWPTBuildEntry;
  Dependency: TDependency;
  Member: TWorkspace;
  Path: string;
begin
  inherited Create;
  FRoot := GetCurrentDir;
  FKind := AKind;
  FExcluded := UniqueNames;
  {$IFDEF MSWINDOWS}
  FExcluded.CaseSensitive := False;
  {$ENDIF}
  FRoots := UniqueNames;
  FManifest := AManifest;
  FGraphs := DependencyGraphs(FManifest, ASelectors, nil, True, AKind);
  ExcludePath(BuildSessionsProjectRoot(FRoot,
    ResolveBuildSessionsRoot(FRoot, ResolveSessionsDir(FManifest), FRoot)));
  ExcludePath(BUILD_SESSIONS_DIR);
  ExcludePath(ResolveTmpDir(FManifest));
  ExcludePath(ResolveArchivesDir(FManifest));
  ExcludePath(AReport);
  ExcludePath(FManifest.VersionIncOut);
  ExcludePath(GetEnvironmentVariable(WORKER_STATE_DIR_ENV));
  try
    ExcludePath(ResolveCacheRoot);
  except
    { As for a one-shot build, an unavailable cache is optional. }
    on ELWPTObjectStoreError do;
  end;
  IncludePath(MANIFEST_FILE);
  IncludePath(LOCKFILE);
  if AKind = 'test' then IncludePath(TEST_INVENTORY_PATH);
  IncludePath(ResolveCfgFile(FManifest));
  IncludePath(ResolveModulesDir(FManifest));
  for Dependency in FManifest.Deps do
    if Dependency.SrcKind = skLocal then IncludePath(Dependency.SrcLocator);
  for Member in FManifest.Workspaces do
  begin
    IncludePath(Member.Path);
    for Dependency in Member.Deps do
      if Dependency.SrcKind = skLocal then IncludePath(Dependency.SrcLocator);
  end;
  Hooks(FManifest.PreBuild);
  Hooks(FManifest.PostBuild);
  Hooks(FManifest.PreTest);
  Hooks(FManifest.PostTest);
  for Entry in FManifest.BuildEntries do
  begin
    Path := DeclaredOutputBase(Entry);
    ExcludePath(Path);
    if ExtractFileExt(Path) = '' then ExcludePath(Path + '.exe');
    Hooks(Entry.PreBuild);
    Hooks(Entry.PostBuild);
  end;
  for Graph in FGraphs do
  begin
    IncludePath(Graph.Inputs.Entry);
    for Path in Graph.Files do IncludePath(Path);
    for Path in Graph.Inputs.Configurations do IncludePath(Path);
    for Path in Graph.Inputs.CompilerInputs do IncludePath(Path);
    for Path in Graph.Inputs.View.Paths do IncludePath(Path);
    for Path in Graph.Inputs.View.Search.IncludePaths do IncludePath(Path);
    for Path in Graph.Inputs.View.Search.WildcardRoots do IncludePath(Path);
    for Path in Graph.Inputs.ForwardingPaths do IncludePath(Path);
  end;
end;

destructor TLWPTWatchInputs.Destroy;
begin
  FRoots.Free;
  FExcluded.Free;
  inherited;
end;

function TLWPTWatchInputs.Capture: TLWPTWatchSnapshot;
var
  Ignore: TLWPTGitIgnore;
  I: Integer;
  Started: QWord;
  Root: string;
  Seen: TStringList;

  procedure Scan(const ADirectory: string; const AExplicit: Boolean);
  var
    Entry: TSearchRec;
    Base, Full: string;
    IsDir: Boolean;
  begin
    if WatchStopping or (Seen.IndexOf(ADirectory) >= 0) then Exit;
    Seen.Add(ADirectory);
    Base := IncludeTrailingPathDelimiter(ADirectory);
    if SysUtils.FindFirst(Base + '*', faAnyFile or faSymLink, Entry) <> 0 then Exit;
    try
      repeat
        if WatchStopping then Exit;
        if (Entry.Name = '.') or (Entry.Name = '..') or SameText(Entry.Name, '.git')
          or SameText(Entry.Name, LWPT_DIR) then Continue;
        Full := Base + Entry.Name;
        if IsExcluded(Full) then Continue;
        IsDir := (Entry.Attr and faDirectory <> 0)
          or ((Entry.Attr and faSymLink <> 0) and DirectoryExists(Full));
        if not AExplicit and (Ignore.IsIgnored(Full, IsDir)
          or (IsDir and (ADirectory = FRoot) and SameText(Entry.Name, 'build'))) then
          Continue;
        if IsDir then
        begin
          { Do not follow directory cycles into generated state. Inputs
            reached by a link are polled by their explicit graph paths. }
          if not IsDirSymlinkOrJunction(Full) then Scan(Full, AExplicit);
        end
        else if not (EndsText(TmpPathExtension, Entry.Name)
          and (IsOwnTempName(Entry.Name) or IsRetiredExecutableName(Entry.Name))) then
          Result.FFiles.Add(Full);
      until SysUtils.FindNext(Entry) <> 0;
    finally
      SysUtils.FindClose(Entry);
    end;
  end;

begin
  Started := GetTickCount64;
  if not LongPathDirectoryExists(FRoot) or not SameFileName(FRoot, GetCurrentDir) then
    raise ELWPTWatchInputError.Create('watch project directory disappeared: ' + FRoot);
  Result := TLWPTWatchSnapshot.Create;
  try
    Ignore := TLWPTGitIgnore.Create(FRoot);
    try
      Seen := UniqueNames;
      try
        for Root in FRoots do
          if not IsExcluded(Root) then
          begin
            if LongPathDirectoryExists(Root) then Scan(Root, True)
            else if LongPathFileExists(Root) then Result.FFiles.Add(Root);
          end;
        Scan(FRoot, False);
      finally
        Seen.Free;
      end;
    finally
      Ignore.Free;
    end;
    SetLength(Result.FDigests, Result.FFiles.Count);
    for I := 0 to Result.FFiles.Count - 1 do
    begin
      if WatchStopping then Break;
      Result.FDigests[I] := SnapshotFileState(Result.FFiles[I]);
      if StartsStr('unreadable', Result.FDigests[I]) and LongPathFileExists(Result.FFiles[I])
        then raise ELWPTWatchInputError.Create('cannot read watch input: ' + Result.FFiles[I]);
    end;
    Result.FElapsed := GetTickCount64 - Started;
  except
    Result.Free;
    raise;
  end;
end;

function TLWPTWatchInputs.Affected(const AChanges: TLWPTChanges;
  out AEntries: LWPT.Core.TStringArray): Boolean;
var
  Impact: TLWPTImpact;
  I, Count: Integer;
begin
  AEntries := nil;
  Result := (Length(AChanges.Items) > 0) or (AChanges.Fallback <> '');
  { Arbitrary test programs can open fixtures, tools or other sources.
    The original selectors are the narrowest proven runtime boundary. }
  if not Result or (FKind = 'test') or (Length(FGraphs) = 0) then Exit;
  Impact := AnalyzeImpact(FManifest, FGraphs, AChanges, nil);
  if Impact.Fallback <> '' then Exit;
  SetLength(AEntries, Length(FGraphs));
  Count := 0;
  for I := 0 to High(Impact.Items) do
    if Impact.Items[I].Run.Reason <> '' then
    begin
      AEntries[Count] := FGraphs[I].Inputs.Name;
      Inc(Count);
    end;
  SetLength(AEntries, Count);
  Result := Count > 0;
end;

end.

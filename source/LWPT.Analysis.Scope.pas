{ LWPT.Analysis.Scope — effective root/workspace source ownership. }
unit LWPT.Analysis.Scope;

{$I Shared.inc}
{$J-}

interface

uses
  LWPT.Analysis.Includes,
  LWPT.Core,
  LWPT.Manifest;

type
  TLWPTAnalysisConfiguration = record
    Includes: TStringArray;
    Excludes: TStringArray;
    Policies: array[TLWPTAnalysisCommand] of TLWPTAnalysisPolicy;
    FromRoot: set of TLWPTAnalysisCommand;
  end;

  TLWPTAnalysisFile = record
    ProjectIndex: Integer;
    Values: TLWPTAnalysisValues;
    Patterns: array[TLWPTAnalysisSetting] of string;
    ProjectName: string;
    AbsolutePath: string;
    ProjectRelativePath: string;
    RootRelativePath: string;
  end;
  TLWPTAnalysisFileArray = array of TLWPTAnalysisFile;

  TLWPTAnalysisProject = record
    Name: string;
    Version: string;
    Root: string;
    RelativeRoot: string;
    ManifestPath: string;
    Search: TLWPTProjectSearch;
    Lint: TLWPTLintPolicy;
    Configuration: TLWPTAnalysisConfiguration;
    Files: TLWPTAnalysisFileArray;
  end;
  TLWPTAnalysisProjectArray = array of TLWPTAnalysisProject;

  TLWPTAnalysisScope = record
    Root: string;
    ManifestPath: string;
    ProjectName: string;
    ProjectVersion: string;
    Projects: TLWPTAnalysisProjectArray;
    Files: TLWPTAnalysisFileArray;
  end;

function CommandFiles(const AScope: TLWPTAnalysisScope;
  const ACommand: TLWPTAnalysisCommand): TLWPTAnalysisFileArray;
function ResolveAnalysisScope(const AManifestPath: string):
  TLWPTAnalysisScope;
function IsPascalAnalysisSource(const APath: string): Boolean;

implementation

uses
  Classes,
  SysUtils,

  LWPT.Analysis.Pascal,
  LWPT.BuildSession,
  LWPT.SourceSelection;

function IsPascalAnalysisSource(const APath: string): Boolean;
var
  Extension: string;
begin
  Extension := LowerCase(ExtractFileExt(APath));
  Result := (Extension = '.pas') or (Extension = '.pp')
    or (Extension = INCLUDE_EXTENSION) or (Extension = '.dpr')
    or (Extension = '.lpr');
end;

function CopyStrings(const AValues: TStringArray): TStringArray;
begin
  Result := Copy(AValues, 0, Length(AValues));
end;

function EffectiveConfiguration(const ARoot, AProject: TManifest;
  const AIsRoot: Boolean): TLWPTAnalysisConfiguration;
var
  Command: TLWPTAnalysisCommand;
begin
  Result := Default(TLWPTAnalysisConfiguration);
  for Command := Low(Command) to High(Command) do
    if AIsRoot or AProject.AnalysisPolicies[Command].Configured then
      Result.Policies[Command] := AProject.AnalysisPolicies[Command]
    else
    begin
      Include(Result.FromRoot, Command);
      Result.Policies[Command] := ARoot.AnalysisPolicies[Command];
    end;
  if AIsRoot or AProject.AnalysisConfigured then
  begin
    Result.Includes := CopyStrings(AProject.AnalysisIncludes);
    Result.Excludes := CopyStrings(AProject.AnalysisExcludes);
  end
  else
  begin
    Result.Includes := CopyStrings(ARoot.AnalysisIncludes);
    Result.Excludes := CopyStrings(ARoot.AnalysisExcludes);
  end;
end;

function PatternHasGlob(const APattern: string): Boolean;
begin
  Result := (Pos('*', APattern) > 0) or (Pos('?', APattern) > 0);
end;

function IsAbsoluteFilesystemPath(const APath: string): Boolean;
begin
  Result := (APath <> '') and ((APath[1] = '/') or (APath[1] = '\'));
  if not Result then
    Result := (Length(APath) >= 3) and (APath[1] in ['A'..'Z', 'a'..'z'])
      and (APath[2] = ':') and (APath[3] in ['/', '\']);
end;

function CleanPathPattern(const APattern: string): string;
begin
  Result := CanonicalPathGlob(APattern);
  while (Result <> '') and (Result[Length(Result)] = '/') do
    Delete(Result, Length(Result), 1);
end;

function PatternMatches(const ARelativePath, APattern: string): Boolean;
begin
  if APattern = '' then Exit(False);
  if MatchPathGlob(ARelativePath, APattern) then Exit(True);
  Result := not PatternHasGlob(APattern)
    and (Copy(ARelativePath, 1, Length(APattern) + 1) = APattern + '/');
end;

procedure ApplyRules(var AFile: TLWPTAnalysisFile;
  const APolicy: TLWPTAnalysisPolicy; const AInherited: Boolean);
var
  Exact: set of TLWPTAnalysisSetting;
  IsExact: Boolean;
  Path, Pattern: string;
  Rule: TLWPTAnalysisPathRule;
  Setting: TLWPTAnalysisSetting;
begin
  AFile.Values := APolicy.Defaults;
  if AInherited then Path := AFile.RootRelativePath
  else Path := AFile.ProjectRelativePath;
  Exact := [];
  for Rule in APolicy.Rules do
  begin
    Pattern := CleanPathPattern(Rule.Pattern);
    if not PatternMatches(Path, Pattern) then Continue;
    IsExact := not PatternHasGlob(Pattern) and (Pattern = Path);
    { Each field is independent. A later folder can supply a different
      limit without undoing an exact filename's exception. }
    for Setting := Low(Setting) to High(Setting) do
      if (Rule.Values[Setting] >= 0) and (IsExact or not (Setting in Exact)) then
      begin
        AFile.Values[Setting] := Rule.Values[Setting];
        AFile.Patterns[Setting] := Rule.Pattern;
        if IsExact then Include(Exact, Setting);
      end;
  end;
end;

function CommandFiles(const AScope: TLWPTAnalysisScope;
  const ACommand: TLWPTAnalysisCommand): TLWPTAnalysisFileArray;
var
  Count, FileIndex: Integer;
  Item: TLWPTAnalysisFile;
begin
  Result := nil;
  SetLength(Result, Length(AScope.Files));
  Count := 0;
  for FileIndex := 0 to High(AScope.Files) do
  begin
    Item := AScope.Files[FileIndex];
    with AScope.Projects[Item.ProjectIndex].Configuration do
      ApplyRules(Item, Policies[ACommand], ACommand in FromRoot);
    if Item.Values[alsExclude] = 1 then Continue;
    Result[Count] := Item;
    Inc(Count);
  end;
  SetLength(Result, Count);
end;

function MatchesAny(const ARelativePath: string;
  const APatterns: TStringArray): Boolean;
var
  PatternIndex: Integer;
begin
  for PatternIndex := 0 to High(APatterns) do
    if PatternMatches(ARelativePath, CleanPathPattern(APatterns[PatternIndex])) then
      Exit(True);
  Result := False;
end;

function PathIsSeeded(const AManifest: TManifest;
  const AProjectRoot, AAbsolutePath: string): Boolean;
var
  EntryIndex, UnitIndex: Integer;
  SeedPath: string;
begin
  for UnitIndex := 0 to High(AManifest.Units) do
  begin
    SeedPath := AManifest.Units[UnitIndex];
    if not IsAbsoluteFilesystemPath(SeedPath) then
      SeedPath := IncludeTrailingPathDelimiter(AProjectRoot) + SeedPath;
    SeedPath := ExpandFileName(SeedPath);
    if (AAbsolutePath = SeedPath) or InSourceRoot(SeedPath, AAbsolutePath) then
      Exit(True);
  end;
  for EntryIndex := 0 to High(AManifest.BuildEntries) do
  begin
    SeedPath := AManifest.BuildEntries[EntryIndex].Source;
    if not IsAbsoluteFilesystemPath(SeedPath) then
      SeedPath := IncludeTrailingPathDelimiter(AProjectRoot) + SeedPath;
    SeedPath := ExpandFileName(SeedPath);
    if AAbsolutePath = SeedPath then Exit(True);
  end;
  Result := False;
end;

function OwnedByWorkspace(const AAbsolutePath: string;
  const AWorkspaces: TWorkspaceArray): Boolean;
var
  WorkspaceIndex: Integer;
  WorkspaceRoot: string;
begin
  for WorkspaceIndex := 0 to High(AWorkspaces) do
  begin
    WorkspaceRoot := ExpandFileName(AWorkspaces[WorkspaceIndex].Path);
    if (AAbsolutePath = WorkspaceRoot)
      or InSourceRoot(WorkspaceRoot, AAbsolutePath) then
      Exit(True);
  end;
  Result := False;
end;

procedure SortFiles(var AFiles: TLWPTAnalysisFileArray);
var
  Temporary: TLWPTAnalysisFileArray;

  procedure MergeSort(const ALow, AHigh: Integer);
  var
    LeftIndex, MiddleIndex, OutputIndex, RightIndex: Integer;
  begin
    if ALow >= AHigh then Exit;
    MiddleIndex := ALow + ((AHigh - ALow) div 2);
    MergeSort(ALow, MiddleIndex);
    MergeSort(MiddleIndex + 1, AHigh);
    LeftIndex := ALow;
    RightIndex := MiddleIndex + 1;
    OutputIndex := ALow;
    while (LeftIndex <= MiddleIndex) and (RightIndex <= AHigh) do
    begin
      if AFiles[LeftIndex].RootRelativePath
        <= AFiles[RightIndex].RootRelativePath then
      begin
        Temporary[OutputIndex] := AFiles[LeftIndex];
        Inc(LeftIndex);
      end
      else
      begin
        Temporary[OutputIndex] := AFiles[RightIndex];
        Inc(RightIndex);
      end;
      Inc(OutputIndex);
    end;
    while LeftIndex <= MiddleIndex do
    begin
      Temporary[OutputIndex] := AFiles[LeftIndex];
      Inc(LeftIndex);
      Inc(OutputIndex);
    end;
    while RightIndex <= AHigh do
    begin
      Temporary[OutputIndex] := AFiles[RightIndex];
      Inc(RightIndex);
      Inc(OutputIndex);
    end;
    for OutputIndex := ALow to AHigh do
      AFiles[OutputIndex] := Temporary[OutputIndex];
  end;

begin
  if Length(AFiles) < 2 then Exit;
  SetLength(Temporary, Length(AFiles));
  MergeSort(0, High(AFiles));
end;

procedure AddFile(var AFiles: TLWPTAnalysisFileArray;
  const AProjectName, AProjectRoot, ARoot, AAbsolutePath: string);
var
  FileCount: Integer;
begin
  FileCount := Length(AFiles);
  SetLength(AFiles, FileCount + 1);
  AFiles[FileCount].ProjectName := AProjectName;
  AFiles[FileCount].AbsolutePath := AAbsolutePath;
  AFiles[FileCount].ProjectRelativePath := LWPT.Core.ProjectRelativePath(
    AProjectRoot, AAbsolutePath);
  AFiles[FileCount].RootRelativePath := LWPT.Core.ProjectRelativePath(ARoot,
    AAbsolutePath);
end;

procedure AddProtectedPaths(const AProjectManifest: TManifest;
  const AProjectRoot: string; const ARoots: TStrings);
  procedure Protect(const APath: string);
  var
    Identity: string;
  begin
    if APath = '' then Exit;
    Identity := FilesystemIdentity(ResolveStoragePath(AProjectRoot, APath));
    if Identity <> '' then ARoots.Add(Identity);
  end;

begin
  Protect(LWPT_DIR);
  Protect(ResolveModulesDir(AProjectManifest));
  Protect(ResolveArchivesDir(AProjectManifest));
  Protect(ResolveTmpDir(AProjectManifest));
  Protect(ResolveCfgFile(AProjectManifest));
  Protect(BuildSessionsProjectRoot(AProjectRoot,
    ResolveBuildSessionsRoot(AProjectRoot,
      ResolveSessionsDir(AProjectManifest), GetCurrentDir)));
end;

procedure CollectProjectFiles(const AProjectManifest: TManifest;
  const AProjectRoot, ARoot: string; const AConfiguration:
  TLWPTAnalysisConfiguration; const AProtectedRoots: TStrings;
  var AFiles: TLWPTAnalysisFileArray);
var
  Parent: string;

  function IsProtectedToolkitPath(const APath: string): Boolean;
  begin
    Result := (AProtectedRoots.Count > 0)
      and (AProtectedRoots.IndexOf(FilesystemIdentity(APath)) >= 0);
  end;

  procedure Walk(const ADirectory: string);
  var
    AbsolutePath, RelativePath: string;
    Entry: TLWPTDirectoryEntry;
  begin
    for Entry in SourceEntries(ADirectory, False) do
    begin
      if (Length(Entry.Name) > 0) and (Entry.Name[1] = '.') then Continue;
      AbsolutePath := SourceDirectory(ADirectory)
        + Entry.Name;
      if (Entry.Attr and faSymLink) <> 0 then Continue;
      if (Entry.Attr and faDirectory) <> 0 then
      begin
        if IsDirSymlinkOrJunction(AbsolutePath) or IsProtectedToolkitPath(AbsolutePath) then Continue;
        Walk(AbsolutePath);
        Continue;
      end;
      if not IsPascalAnalysisSource(AbsolutePath) or IsProtectedToolkitPath(AbsolutePath) then Continue;
      if OwnedByWorkspace(AbsolutePath, AProjectManifest.Workspaces) then
        Continue;
      RelativePath := LWPT.Core.ProjectRelativePath(AProjectRoot, AbsolutePath);
      if not PathIsSeeded(AProjectManifest, AProjectRoot, AbsolutePath)
        and not MatchesAny(RelativePath, AConfiguration.Includes) then
        Continue;
      if MatchesAny(RelativePath, AConfiguration.Excludes) then Continue;
      AddFile(AFiles, AProjectManifest.Name, AProjectRoot, ARoot,
        AbsolutePath);
    end;
  end;

begin
  SetLength(AFiles, 0);
  { A redirect in any member can cover an entire project. Check its
    ancestors once and prune matching directory identities as we walk. }
  Parent := AProjectRoot;
  while Parent <> '' do
  begin
    if IsProtectedToolkitPath(Parent) then Exit;
    if ExtractFileDir(Parent) = Parent then Break;
    Parent := ExtractFileDir(Parent);
  end;
  Walk(AProjectRoot);
  SortFiles(AFiles);
end;

procedure AppendFiles(var ADestination: TLWPTAnalysisFileArray;
  const ASource: TLWPTAnalysisFileArray);
var
  DestinationCount, SourceIndex: Integer;
begin
  DestinationCount := Length(ADestination);
  SetLength(ADestination, DestinationCount + Length(ASource));
  for SourceIndex := 0 to High(ASource) do
    ADestination[DestinationCount + SourceIndex] := ASource[SourceIndex];
end;

procedure ApplyDeepestProjectOwnership(var AScope: TLWPTAnalysisScope);
var
  CandidateIndex, FileIndex, KeepCount, OwnerIndex, ProjectIndex: Integer;
  CandidateRoot, FilePath, OwnerRoot: string;
begin
  SetLength(AScope.Files, 0);
  for ProjectIndex := 0 to High(AScope.Projects) do
  begin
    KeepCount := 0;
    for FileIndex := 0 to High(AScope.Projects[ProjectIndex].Files) do
    begin
      FilePath := AScope.Projects[ProjectIndex].Files[FileIndex].AbsolutePath;
      OwnerIndex := ProjectIndex;
      OwnerRoot := AScope.Projects[OwnerIndex].Root;
      for CandidateIndex := 0 to High(AScope.Projects) do
      begin
        CandidateRoot := AScope.Projects[CandidateIndex].Root;
        if (Length(CandidateRoot) > Length(OwnerRoot))
          and ((FilePath = CandidateRoot)
            or InSourceRoot(CandidateRoot, FilePath)) then
        begin
          OwnerIndex := CandidateIndex;
          OwnerRoot := CandidateRoot;
        end;
      end;
      if OwnerIndex <> ProjectIndex then Continue;
      AScope.Projects[ProjectIndex].Files[FileIndex].ProjectIndex := ProjectIndex;
      AScope.Projects[ProjectIndex].Files[KeepCount] :=
        AScope.Projects[ProjectIndex].Files[FileIndex];
      Inc(KeepCount);
    end;
    SetLength(AScope.Projects[ProjectIndex].Files, KeepCount);
    SortFiles(AScope.Projects[ProjectIndex].Files);
    AppendFiles(AScope.Files, AScope.Projects[ProjectIndex].Files);
  end;
  SortFiles(AScope.Files);
end;

function ResolveAnalysisScope(const AManifestPath: string):
  TLWPTAnalysisScope;
var
  Project: TLWPTAnalysisProject;
  ProjectCount, ProjectIndex: Integer;
  RootManifest: TManifest;
  Manifests: array of TManifest;
  ProtectedRoots, VisitedManifests: TStringList;

  procedure AddProject(const AProjectManifest: TManifest;
    const AProjectRoot, AProjectManifestPath: string;
    const AIsRoot: Boolean);
  var
    ChildManifest: TManifest;
    CanonicalManifestPath: string;
    WorkspaceIndex: Integer;
    WorkspaceManifestPath, WorkspaceRoot: string;
  begin
    CanonicalManifestPath := ExpandFileName(AProjectManifestPath);
    if VisitedManifests.IndexOf(CanonicalManifestPath) >= 0 then Exit;
    VisitedManifests.Add(CanonicalManifestPath);
    Project := Default(TLWPTAnalysisProject);
    Project.Name := AProjectManifest.Name;
    Project.Version := AProjectManifest.Version;
    Project.Root := ExpandFileName(AProjectRoot);
    Project.ManifestPath := ExpandFileName(AProjectManifestPath);
    Project.RelativeRoot := ExtractFileDir(LWPT.Core.ProjectRelativePath(
      Result.Root, Project.ManifestPath));
    if Project.RelativeRoot = '' then Project.RelativeRoot := '.';
    Project.Search := DescribeProjectSearch(AProjectManifest, Project.Root);
    Project.Lint := AProjectManifest.Lint;
    Project.Configuration := EffectiveConfiguration(RootManifest,
      AProjectManifest, AIsRoot);
    AddProtectedPaths(AProjectManifest, Project.Root, ProtectedRoots);
    ProjectCount := Length(Result.Projects);
    SetLength(Manifests, ProjectCount + 1);
    Manifests[ProjectCount] := AProjectManifest;
    SetLength(Result.Projects, ProjectCount + 1);
    Result.Projects[ProjectCount] := Project;
    for WorkspaceIndex := 0 to High(AProjectManifest.Workspaces) do
    begin
      WorkspaceRoot := ExpandFileName(
        AProjectManifest.Workspaces[WorkspaceIndex].Path);
      WorkspaceManifestPath := IncludeTrailingPathDelimiter(WorkspaceRoot)
        + MANIFEST_FILE;
      { A workspace is an analyzed project, not an untrusted dependency
        manifest. Project semantics expand supported build-source placeholders
        while AddProject still applies root analysis inheritance separately. }
      try
        ChildManifest := LoadManifest(WorkspaceManifestPath);
      except
        on E: EManifestError do
          raise EManifestError.CreateFmt('%s: %s',
            [WorkspaceManifestPath, E.Message]);
      end;
      AddProject(ChildManifest, WorkspaceRoot, WorkspaceManifestPath, False);
    end;
  end;

begin
  Result := Default(TLWPTAnalysisScope);
  VisitedManifests := TStringList.Create;
  VisitedManifests.CaseSensitive := True;
  ProtectedRoots := TStringList.Create;
  ProtectedRoots.Sorted := True;
  ProtectedRoots.Duplicates := dupIgnore;
  try
    Result.ManifestPath := ExpandFileName(AManifestPath);
    Result.Root := ExtractFileDir(Result.ManifestPath);
    RootManifest := LoadManifest(Result.ManifestPath);
    Result.ProjectName := RootManifest.Name;
    Result.ProjectVersion := RootManifest.Version;
    AddProject(RootManifest, Result.Root, Result.ManifestPath, True);
    for ProjectIndex := 0 to High(Result.Projects) do
      CollectProjectFiles(Manifests[ProjectIndex], Result.Projects[ProjectIndex].Root,
        Result.Root, Result.Projects[ProjectIndex].Configuration, ProtectedRoots,
        Result.Projects[ProjectIndex].Files);
    ApplyDeepestProjectOwnership(Result);
  finally
    ProtectedRoots.Free;
    VisitedManifests.Free;
  end;
end;

end.

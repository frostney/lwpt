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
    FExcluded, FRoots, FFilesOnly, FOutputNames: TStringList;
    FPhysicalRoot: string;
    FGenerated, FBypassCache: Boolean;
    function GeneratedFile(const APath: string): Boolean;
    procedure IncludePath(const APath: string);
    procedure ExcludePath(const APath: string);
    procedure Hooks(const AItems: THookArray);
    function IsExcluded(const APath: string): Boolean;
  public
    constructor Create(const AManifest: TManifest; const AKind: string;
      const ASelectors: TStrings; const AReport: string);
    destructor Destroy; override;
    procedure ExcludeFile(const APath: string);
    procedure Trace(const ASelectors: TStrings);
    property BypassCache: Boolean read FBypassCache;
    function Capture: TLWPTWatchSnapshot;
    function Affected(const AChanges: TLWPTChanges;
      out AEntries: TStringArray): Boolean;
  end;

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ELSE}
  Windows,
  {$ENDIF}
  StrUtils,
  SysUtils,

  LWPT.BuildSession,
  LWPT.Command.Common,
  LWPT.Command.Dependencies,
  LWPT.Command.Testing,
  LWPT.CompilerDriver,
  LWPT.GitIgnore,
  LWPT.Impact,
  LWPT.ObjectStore,
  LWPT.TestInventory,
  LWPT.TestReport,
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
  Full := ResolvedOutputPath(Full, 'watch');
  if (Full = '') or PathContains(Full, FPhysicalRoot) then
    raise ELWPTWatchInputError.Create('watch output contains the project root: ' + APath);
  FExcluded.Add(Full);
end;

procedure TLWPTWatchInputs.ExcludeFile(const APath: string);
var
  Full, Resolved: string;
begin
  if APath = '' then Exit;
  Full := ExpandFileName(APath);
  Resolved := ResolvedOutputPath(Full, 'watch');
  FFilesOnly.Add(Full);
  FFilesOnly.Add(Resolved);
  FOutputNames.Add(ExtractFileName(Full));
  FOutputNames.Add(ExtractFileName(Resolved));
end;

function TLWPTWatchInputs.GeneratedFile(const APath: string): Boolean;
var
  Name: string;
begin
  if FFilesOnly.IndexOf(APath) >= 0 then Exit(True);
  Name := ExtractFileName(APath);
  if EndsText(TmpPathExtension, Name)
    and (IsOwnTempName(Name) or IsRetiredExecutableName(Name)) then Exit(True);
  { Resolve aliases only for plausible output leaves. No extra
    filesystem operation is needed for an ordinary source file. }
  Result := (FOutputNames.IndexOf(Name) >= 0)
    and (FFilesOnly.IndexOf(ResolvedOutputPath(APath, 'watch')) >= 0);
end;

procedure TLWPTWatchInputs.Hooks(const AItems: THookArray);
var
  Hook: THook;
  Pattern: string;
begin
  for Hook in AItems do
  begin
    ExcludeFile(Hook.Output);
    if Hook.Output <> '' then ExcludeFile(HookOutputCoordinationPath(ExpandFileName(Hook.Output)));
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
  Ignore: TLWPTGitIgnore;
  Entry: TLWPTBuildEntry;
  Dependency: TDependency;
  Member: TWorkspace;
  Path: string;
begin
  inherited Create;
  FRoot := GetCurrentDir;
  FPhysicalRoot := ResolvedDirectory(FRoot);
  if FPhysicalRoot = '' then
    raise ELWPTWatchInputError.Create('cannot resolve watch root: ' + FRoot);
  FKind := AKind;
  FExcluded := UniqueNames;
  FFilesOnly := UniqueNames;
  FOutputNames := UniqueNames;
  {$IFDEF MSWINDOWS}
  FExcluded.CaseSensitive := False;
  FFilesOnly.CaseSensitive := False;
  FOutputNames.CaseSensitive := False;
  {$ENDIF}
  FRoots := UniqueNames;
  FManifest := AManifest;
  ExcludePath(BuildSessionsProjectRoot(FRoot,
    ResolveBuildSessionsRoot(FRoot, ResolveSessionsDir(FManifest), FRoot)));
  ExcludePath(BUILD_SESSIONS_DIR);
  ExcludePath(ResolveTmpDir(FManifest));
  ExcludePath(ResolveArchivesDir(FManifest));
  if AReport <> '' then
  begin
    ExcludeFile(AReport);
    {$IFDEF MSWINDOWS}
    ExcludeFile(ReportLockPath(AReport));
    {$ENDIF}
  end;
  ExcludeFile(FManifest.VersionIncOut);
  ExcludePath(WorkerStateRoot);
  try
    ExcludePath(ResolveCacheRoot);
  except
    { As for a one-shot build, an unavailable cache is optional. }
    on ELWPTObjectStoreError do;
  end;
  IncludePath(MANIFEST_FILE);
  IncludePath(LWPT.Core.LOCKFILE);
  if AKind = 'test' then
  begin
    IncludePath(TEST_INVENTORY_PATH);
    Ignore := TLWPTGitIgnore.Create(FRoot);
    try
      for Path in TestDiscoveryRoots(FManifest, FRoot, Ignore) do IncludePath(Path);
    finally
      Ignore.Free;
    end;
  end;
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
    if Entry.HasTarget then ExcludeFile(TargetArtifactPath(Path, Entry.Target.OS))
    else
    begin
      { Do not probe a compiler before its prerequisite hooks. Either
        spelling may be a binary, but a directory is always an input. }
      ExcludeFile(Path);
      ExcludeFile(TargetArtifactPath(Path, 'windows'));
    end;
    Hooks(Entry.PreBuild);
    Hooks(Entry.PostBuild);
  end;
  Trace(ASelectors);
end;

procedure TLWPTWatchInputs.Trace(const ASelectors: TStrings);
var
  Graph: TLWPTDependencyGraph;
  Edge: TLWPTDependencyEdge;
  Path: string;
begin
  FGraphs := DependencyGraphs(FManifest, ASelectors, nil, True, FKind);
  for Graph in FGraphs do
  begin
    { Hooks may replace a generated include after this trace. The next
      reader can differ even if the generator itself has not changed. }
    if Length(Graph.Inputs.Generated) > 0 then FGenerated := True;
    IncludePath(Graph.Inputs.Entry);
    for Path in Graph.Files do IncludePath(Path);
    { The ordinary cache fingerprints search roots, not arbitrary
      paths in source directives. Even an unresolved candidate could
      otherwise revive a success from before an external deletion. }
    if Graph.TraceFailed then FBypassCache := True;
    for Edge in Graph.Edges do
    begin
      if Length(Edge.Candidates) > 0 then FBypassCache := True;
      for Path in Edge.Candidates do IncludePath(Path);
    end;
    for Path in Graph.Inputs.CompilerDirectories do IncludePath(Path);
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
  FFilesOnly.Free;
  FOutputNames.Free;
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
  IsDirectory: Boolean;

  { Missing roots are normal during an edit. Other metadata failures
    would make an unreadable input look like a successful deletion. }
  function Probe(const APath: string; out ADirectory: Boolean): Boolean;
  var
    Error: Integer;
    {$IFDEF UNIX}
    Info: BaseUnix.Stat;
    {$ELSE}
    Attributes: DWORD;
    {$ENDIF}
  begin
    {$IFDEF UNIX}
    if FpStat(PChar(APath), Info) = 0 then
    begin
      ADirectory := FpS_ISDIR(Info.st_mode);
      Exit(True);
    end;
    Error := FpGetErrno;
    if Error in [ESysENOENT, ESysENOTDIR] then Exit(False);
    {$ELSE}
    Attributes := Windows.GetFileAttributesW(PWideChar(WindowsExtendedPath(APath)));
    if Attributes <> INVALID_FILE_ATTRIBUTES then
    begin
      ADirectory := (Attributes and FILE_ATTRIBUTE_DIRECTORY) <> 0;
      Exit(True);
    end;
    Error := Windows.GetLastError;
    if Error in [ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND] then Exit(False);
    {$ENDIF}
    raise ELWPTWatchInputError.CreateFmt('cannot inspect watch input "%s": %s',
      [APath, SysErrorMessage(Error)]);
  end;

  procedure Scan(const ADirectory: string; const AExplicit: Boolean);
  var
    Base, Identity, Physical, Name: string;
    Error: Integer;
    {$IFDEF UNIX}
    Directory: pDir;
    Entry: pDirent;
    Info: BaseUnix.Stat;
    {$ELSE}
    Handle: THandle;
    Data: TWin32FindDataW;
    Wide: UnicodeString;
    {$ENDIF}

    procedure Refuse(const ACode: Integer);
    begin
      raise ELWPTWatchInputError.CreateFmt('cannot scan watch inputs under "%s": %s',
        [ADirectory, SysErrorMessage(ACode)]);
    end;

    procedure Visit(const AName: string; const ADirectoryEntry, ALink: Boolean);
    var
      Full: string;
      IsDir: Boolean;
    begin
      if (AName = '.') or (AName = '..') then Exit;
      Full := Base + AName;
      if AName = '.git' then
      begin
        { Its existence changes test selection. Its contents do not. }
        if (FKind = 'test') and Ignore.IsNestedRepository(ADirectory) then
          Result.FFiles.Add(Full);
        Exit;
      end;
      if IsExcluded(Full) then Exit;
      IsDir := ADirectoryEntry;
      if ALink and not Probe(Full, IsDir) then Exit;
      if IsDir and TestDiscoveryExcludesDirectory(AName)
        and ((AName = LWPT_DIR) or (not AExplicit and (ADirectory = FRoot))) then Exit;
      if not AExplicit and Ignore.IsIgnored(Full, IsDir) then Exit;
      if IsDir then
      begin
        if not ALink or AExplicit then Scan(Full, AExplicit);
      end
      else if not GeneratedFile(Full) then Result.FFiles.Add(Full);
    end;

  begin
    if WatchStopping then Exit;
    Identity := FilesystemIdentity(ADirectory);
    if (Identity <> '') and (Seen.IndexOf(Identity) >= 0) then Exit;
    Physical := ResolvedDirectory(ADirectory);
    if (Identity = '') or (Physical = '') then
    begin
      if not Probe(ADirectory, IsDirectory) or not IsDirectory then Exit;
      raise ELWPTWatchInputError.Create('cannot identify watch directory: ' + ADirectory);
    end;
    if (ADirectory <> FRoot) and PathContains(Physical, FPhysicalRoot) then
    begin
      if SameFileName(Physical, FPhysicalRoot) then Exit;
      raise ELWPTWatchInputError.Create('watch input contains the project root: ' + ADirectory);
    end;
    if IsExcluded(Physical) then Exit;
    Seen.Add(Identity);
    Base := IncludeTrailingPathDelimiter(ADirectory);
    { The name must survive literally on Unix, even if it contains a
      backslash. An unreadable subtree cannot become an empty snapshot. }
    {$IFDEF UNIX}
    Directory := FpOpenDir(PChar(ADirectory));
    if Directory = nil then
    begin
      Error := FpGetErrno;
      if Error in [ESysENOENT, ESysENOTDIR] then Exit;
      Refuse(Error);
    end;
    try
      while not WatchStopping do
      begin
        FpSetErrno(0);
        Entry := FpReadDir(Directory^);
        if Entry = nil then
        begin
          Error := FpGetErrno;
          if Error <> 0 then Refuse(Error);
          Break;
        end;
        Name := StrPas(PChar(@Entry^.d_name[0]));
        if (Name = '.') or (Name = '..') then Continue;
        if FpLStat(PChar(Base + Name), Info) <> 0 then
        begin
          Error := FpGetErrno;
          if Error in [ESysENOENT, ESysENOTDIR] then Continue;
          Refuse(Error);
        end;
        Visit(Name, FpS_ISDIR(Info.st_mode), FpS_ISLNK(Info.st_mode));
      end;
    finally
      FpCloseDir(Directory^);
    end;
    {$ELSE}
    Handle := Windows.FindFirstFileW(PWideChar(WindowsExtendedPath(Base + '*')), Data);
    if Handle = INVALID_HANDLE_VALUE then
    begin
      Error := Windows.GetLastError;
      if Error in [ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND] then Exit;
      Refuse(Error);
    end;
    try
      while not WatchStopping do
      begin
        Wide := UnicodeString(PWideChar(@Data.cFileName[0]));
        Name := string(Wide);
        if UnicodeString(Name) <> Wide then
          raise ELWPTWatchInputError.Create('cannot represent watch path in ' + ADirectory
            + ': ' + EscapeUTF16Name(Wide));
        Visit(Name, (Data.dwFileAttributes and FILE_ATTRIBUTE_DIRECTORY) <> 0,
          (Data.dwFileAttributes and FILE_ATTRIBUTE_REPARSE_POINT) <> 0);
        if not Windows.FindNextFileW(Handle, Data) then
        begin
          Error := Windows.GetLastError;
          if Error <> ERROR_NO_MORE_FILES then Refuse(Error);
          Break;
        end;
      end;
    finally
      Windows.FindClose(Handle);
    end;
    {$ENDIF}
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
          if not IsExcluded(Root) and Probe(Root, IsDirectory) then
          begin
            if IsDirectory then Scan(Root, True)
            else if not GeneratedFile(Root) and not IsExcluded(ResolvedOutputPath(Root, 'watch')) then
              Result.FFiles.Add(Root);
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
      if ExtractFileName(Result.FFiles[I]) = '.git' then
        Result.FDigests[I] := 'repository boundary'
      else
        Result.FDigests[I] := SnapshotFileState(Result.FFiles[I]);
      if StartsStr('unreadable', Result.FDigests[I]) and Probe(Result.FFiles[I], IsDirectory)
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
  if not Result or (FKind = 'test') or FGenerated or FullWatchBuild
    or (Length(FGraphs) = 0) then Exit;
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

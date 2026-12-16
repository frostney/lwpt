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
    FExcluded, FRoots, FFilesOnly: TStringList;
    FReport, FReportName: string;
    FGenerated: Boolean;
    function GeneratedFile(const APath: string): Boolean;
    procedure ExcludeFile(const APath: string);
    procedure IncludePath(const APath: string);
    procedure ExcludePath(const APath: string);
    procedure Hooks(const AItems: THookArray);
    function IsExcluded(const APath: string): Boolean;
  public
    constructor Create(const AManifest: TManifest; const AKind: string;
      const ASelectors: TStrings; const AReport: string);
    destructor Destroy; override;
    procedure Trace(const ASelectors: TStrings);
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
end;

procedure TLWPTWatchInputs.ExcludeFile(const APath: string);
begin
  if APath <> '' then FFilesOnly.Add(ExpandFileName(APath));
end;

function TLWPTWatchInputs.GeneratedFile(const APath: string): Boolean;
var
  Name: string;
begin
  if FFilesOnly.IndexOf(APath) >= 0 then Exit(True);
  Name := ExtractFileName(APath);
  if EndsText(TmpPathExtension, Name)
    and (IsOwnTempName(Name) or IsRetiredExecutableName(Name)) then Exit(True);
  Result := False;
  if FReport = '' then Exit;
  { An explicit search root and the report can reach the same directory
    through different links. Resolve only matching leaf names. }
  if SameFileName(Name, FReportName) then
    Exit(SameFileName(ReportPhysicalPath(APath), FReport));
  {$IFDEF MSWINDOWS}
  if SameFileName(Name, ReportLockPath(FReportName)) then
    Result := SameFileName(ReportPhysicalPath(APath), ReportLockPath(FReport));
  {$ENDIF}
end;

procedure TLWPTWatchInputs.Hooks(const AItems: THookArray);
var
  Hook: THook;
  Pattern: string;
begin
  for Hook in AItems do
  begin
    ExcludeFile(Hook.Output);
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
  FKind := AKind;
  FExcluded := UniqueNames;
  FFilesOnly := UniqueNames;
  {$IFDEF MSWINDOWS}
  FExcluded.CaseSensitive := False;
  FFilesOnly.CaseSensitive := False;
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
    FReport := ReportPhysicalPath(ExpandFileName(AReport));
    FReportName := ExtractFileName(FReport);
    ExcludeFile(AReport);
    ExcludeFile(FReport);
    {$IFDEF MSWINDOWS}
    ExcludeFile(ReportLockPath(AReport));
    ExcludeFile(ReportLockPath(FReport));
    {$ENDIF}
  end;
  ExcludeFile(FManifest.VersionIncOut);
  ExcludePath(GetEnvironmentVariable(WORKER_STATE_DIR_ENV));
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
    Base: string;
    Error: Integer;
    {$IFDEF UNIX}
    Directory: pDir;
    Entry: pDirent;
    Info: BaseUnix.Stat;
    Name: string;
    {$ELSE}
    Handle: THandle;
    Data: TWin32FindDataW;
    Name: RawByteString;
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
      if (AName = '.') or (AName = '..') or SameText(AName, '.git')
        or SameText(AName, LWPT_DIR) then Exit;
      Full := Base + AName;
      if IsExcluded(Full) then Exit;
      IsDir := ADirectoryEntry or (ALink and LongPathDirectoryExists(Full));
      if not AExplicit and (Ignore.IsIgnored(Full, IsDir)
        or (IsDir and (ADirectory = FRoot) and SameText(AName, 'build'))) then Exit;
      if IsDir then
      begin
        { Explicit roots can point through links. Never recurse through
          a link into another root, a cycle or our own outputs. }
        if not ALink then Scan(Full, AExplicit);
      end
      else if not GeneratedFile(Full) then Result.FFiles.Add(Full);
    end;

  begin
    if WatchStopping or (Seen.IndexOf(ADirectory) >= 0) then Exit;
    Seen.Add(ADirectory);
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
        if not StrictUTF16ToUTF8(UnicodeString(PWideChar(@Data.cFileName[0])), Name) then
          raise ELWPTWatchInputError.Create('cannot represent watch path in ' + ADirectory);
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
          if not IsExcluded(Root) then
          begin
            if LongPathDirectoryExists(Root) then Scan(Root, True)
            else if LongPathFileExists(Root) and not GeneratedFile(Root) then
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

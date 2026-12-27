{ LWPT.Command.Testing — test subcommand entrypoint. }
unit LWPT.Command.Testing;

{$I Shared.inc}
{$J-}
{$modeswitch nestedcomments+}

interface

uses
  Classes,
  SysUtils,

  LWPT.BuildRequest,
  LWPT.CompilerRegistry,
  LWPT.Core,
  LWPT.GitIgnore,
  LWPT.Manifest,
  LWPT.TestReport;

const
  TEST_TIMING_ENV = PROJECT_NAME + '_TIMING_TESTS';

type
  TLWPTTestClaimOrder = array of Integer;

{ Return an index permutation over the selection. Hints cannot
  introduce a discovered but unselected program. }
function TestClaimOrder(const ASelected: array of string;
  const APriorities: TStrings): TLWPTTestClaimOrder;
function TestRelativePath(const AProjectRoot, ATestPath: string): string;
function CacheUnavailableDiagnostic(const AExceptionClass,
  AExceptionMessage: string): string;
function TestOutputTail(const AOutput: string): string;
function CmdTest(const AManifestPath: string;
  const AJobs, ABail: Integer; const AVerbose, AInventory: Boolean;
  const ASelectors: TStrings; const AUseCache: Boolean = True): Integer;
  overload;
function CmdTest(const AManifestPath: string;
  const AJobs, ABail: Integer; const AVerbose, AInventory: Boolean;
  const ASelectors: TStrings;
  const ACompilerHost: TLWPTCompilerHost;
  const AUseCache: Boolean = True; const AReportPath: string = '';
  const APriorities: TStrings = nil;
  const ARelease: Boolean = False): Integer; overload;
{ Watch prepares the destination before selection. The same report
  retains that snapshot until the cycle publishes its result. }
function RunTestsWithReport(const AManifestPath: string;
  const AJobs, ABail: Integer; const AVerbose, AInventory: Boolean;
  const ASelectors: TStrings; const ACompilerHost: TLWPTCompilerHost;
  const AUseCache: Boolean; const AReport: TLWPTTestReport;
  const APriorities: TStrings; const ARelease: Boolean): Integer;

function ListTests(const AManifestPath: string;
  const ASelectors: TStrings; const AJSON: Boolean): Integer;

procedure ChooseRunnableTests(const AManifest: TManifest; const AProjectRoot: string;
  const ASelectors: TStrings; const ADiscovered, ATests: TStringList);
function TestUnitPaths(const AManifest: TManifest): TStringArray;
function TestDiscoveryExcludesDirectory(const AName: string): Boolean;
function TestDiscoveryRoots(const AManifest: TManifest; const AProjectRoot: string;
  const AIgnore: TLWPTGitIgnore): TStringArray;

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  Process,
  StrUtils,

  LWPT.Analysis.JSON,
  LWPT.BuildCache,
  {$IFDEF INSTALL_TESTING}
  LWPT.BuildResultManifest,
  {$ENDIF}
  LWPT.BuildSession,
  LWPT.CompilerOptions,
  LWPT.Command.Common,
  LWPT.Command.Selection,
  LWPT.CompilerDriver,
  LWPT.CompilerDriver.FPC,
  LWPT.LinkFiles,
  LWPT.Observability,
  LWPT.ProcessRunner,
  LWPT.ProcessTree,
  LWPT.ProducerLease,
  LWPT.ProgressReporter,
  LWPT.TestArtifactSet,
  LWPT.TestInventory,
  LWPT.TestTemporary,
  LWPT.Timing,
  LWPT.ToolProcess,
  LWPT.UnitCache,
  LWPT.WatchState,
  LWPT.WorkerBudget,
  Platform,
  TestingPascalLibrary.Protocol;

function TestTargetIsHost(const ATarget: TLWPTTarget): Boolean;
begin
  Result := TargetRunsOnHost(ATarget, Platform.GetBuildOS,
    Platform.GetBuildArch);
end;

type
  TLWPTTestCacheContext = record
    Cache: TLWPTBuildCache;
    UseCache: Boolean;
    Release: Boolean;
    ManifestPath: string;
    ManifestContentHash: string;
    ConfigurationPath: string;
    ModulesPath: string;
    CompilerImplicitInputs: TStringArray;
    PreTestOutputs: TStringArray;
    WorkspacePaths: TStringArray;
    ExcludedPaths: TStringArray;
  end;

  TTestPhase = (tpWorker, tpUnits, tpCompiler, tpExecution);
  TTestPhaseTimes = array[TTestPhase] of QWord;

  TTestJob = record
    Source: string;
    Binary: string;
    CompileOutput: string;
    RunOutput: string;
    ErrorMessage: string;
    ExitCode, ProcessResult: Integer;
    HasProcessResult: Boolean;
    Status: TLWPTTestJobStatus;
    StartedAt: QWord;
    Times: TTestPhaseTimes;
    ActiveProcessRunner: TLWPTDuplexProcessRunner;
    InventorySuites: Integer;
    InventoryCases: Integer;
  end;

  TTestProgressKind = (tpkStart, tpkTerminal);

  TTestProgressEvent = record
    Kind: TTestProgressKind;
    Source: string;
    CompileOutput: string;
    RunOutput: string;
    ErrorMessage: string;
    ExitCode: Integer;
    HasProcessResult: Boolean;
    Status: TLWPTTestJobStatus;
    StartedAt: QWord;
    Times: TTestPhaseTimes;
    RunVoided: Boolean;
  end;

  TTestScheduler = class;

  TTestWorker = class(TThread)
  private
    FScheduler: TTestScheduler;
  protected
    procedure Execute; override;
  public
    constructor Create(const AScheduler: TTestScheduler);
  end;

  TTestScheduler = class
  private
    FJobs: array of TTestJob;
    FUnitPaths: TStringArray;
    FCompilerArguments: TStringArray;
    FBuildRoot: string;
    FBail: Integer;
    FNextIndex: Integer;
    FClaimOrder: TLWPTTestClaimOrder;
    FFailureCount: Integer;
    FCancelled: Boolean;
    FInternalError: string;
    FCriticalSection: TRTLCriticalSection;
    FBudgetSession: TLWPTWorkerBudgetSession;
    FWorkers: TList;
    FSession: TLWPTBuildSession;
    FCompilerDriver: TLWPTCompilerDriver;
    FProjectRoot: string;
    FVerbose: Boolean;
    FInventory: Boolean;
    FShowTimings: Boolean;
    FExpectedInventory: TLWPTTestInventory;
    FCompleteDiscovery: Boolean;
    FReporter: TLWPTProgressReporter;
    FCacheContext: TLWPTTestCacheContext;
    FUnitPool: TLWPTUnitPool;
    FStartedReported: array of Boolean;
    FTerminalReported: array of Boolean;
    FRunInputs: TLWPTInputSnapshot;
    FVoidedInput: string;
    { The run's own copy of the compiler configuration file as the input
      snapshot recorded it, or '' when the project has none. Jobs read this
      copy, never the live file. }
    FRunConfigurationPath: string;
    FTimeoutSeconds: Integer;
    FFailOnLeftovers: Boolean;
    FTemporaryParent: string;
    FPostBuild: THookArray;
    FTarget: TLWPTTarget;
    procedure CaptureRunInputs;
    function ChangedRunInput(const ARequest: TLWPTBuildPublicationRequest): string;
    function VoidRun(const AIndex: Integer; const AChanged: string): Boolean;
    function VoidIfInputsChanged(const AIndex: Integer;
      const ARequest: TLWPTBuildPublicationRequest): Boolean;
    procedure Prioritize(const APaths: TStrings);
    function ClaimJob(out AIndex: Integer): Boolean;
    procedure RecordTime(const AIndex: Integer; const APhase: TTestPhase;
      const AMilliseconds: QWord);
    function AcquireLease(const AIndex: Integer): TLWPTWorkerLease;
    function StartProcess(const AIndex: Integer;
      const AProcessRunner: TLWPTDuplexProcessRunner;
      const AOptions: TLWPTProcessRunOptions): Boolean;
    procedure FinishProcess(const AIndex: Integer;
      const AProcessRunner: TLWPTDuplexProcessRunner;
      const APhase: TTestPhase; const AStartedAt: QWord);
    function RunProcess(const AIndex: Integer; const APhase: TTestPhase;
      const AProcess: TProcess;
      const AStandardInput: string; const ASeparateStandardError: Boolean;
      const ATimeoutMilliseconds: QWord; const AOperationName: string;
      out AStandardOutput, AStandardError: string): Integer;
    procedure SetJobStage(const AIndex: Integer;
      const AStatus: TLWPTTestJobStatus;
      const ABinary: string = '');
    procedure SetJobOutput(const AIndex: Integer;
      const ACompileStage: Boolean;
      const AOutput: string);
    procedure CompleteJob(const AIndex: Integer;
      const AStatus: TLWPTTestJobStatus; const AExitCode: Integer = 0);
    procedure FailJob(const AIndex: Integer; const AStatus: TLWPTTestJobStatus;
      const AExitCode: Integer; const AMessage: string = '');
    procedure SetInventoryCounts(const AIndex, ASuites, ACases: Integer);
    procedure AbortWithError(const AIndex: Integer; const AMessage: string);
    procedure CancelPendingAndActiveLocked;
    function IsCancelled: Boolean;
    function RunPostBuild(const AIndex: Integer; const AHook: THook;
      const AProgram, ASource: string; const AStaging: TLWPTLinkStaging;
      const ALinkMap: string; const ALease: TLWPTWorkerLease): Boolean;
    procedure RunOne(const AIndex: Integer;
      var ALease: TLWPTWorkerLease);
    function AllJobsTerminal: Boolean;
    function NextProgressEvent(out AEvent: TTestProgressEvent): Boolean;
    procedure PrintProgressEvent(const AEvent: TTestProgressEvent);
  public
    constructor Create(const ATests: TStringList;
      const AUnitPaths: TStringArray;
      const ACompilerArguments: TStringArray; const ABuildRoot: string;
      const AJobs, ABail: Integer;
      const ASession: TLWPTBuildSession; const AProjectRoot: string;
      const AVerbose, AInventory, ACompleteDiscovery: Boolean;
      const AInventoryPath: string;
      const ACompilerDriver: TLWPTCompilerDriver;
      const ACacheContext: TLWPTTestCacheContext);
    destructor Destroy; override;
    procedure Run;
    procedure PrintResults(const AProjectRoot: string; out APassed,
      AFailed, ACompileFailed, ACancelled, AVoided: Integer);
    function InventoryJSON(const AProjectRoot: string): string;
    procedure ValidateInventory(const AProjectRoot: string);
    procedure CaptureResults(const AReport: TLWPTTestReport);
    property InternalError: string read FInternalError;
    { The project-relative input that voided the run, or ''. }
    property VoidedInput: string read FVoidedInput;
    function EffectiveWorkerCount: Integer;
    { Set before Run. Zero sets no limit. }
    property TimeoutSeconds: Integer write FTimeoutSeconds;
    property FailOnLeftovers: Boolean write FFailOnLeftovers;
    property TemporaryParent: string write FTemporaryParent;
    { The [test.postbuild] hooks and the target they are told. }
    property PostBuild: THookArray write FPostBuild;
    property Target: TLWPTTarget write FTarget;
  end;

{ Standard set of directories the discovery walks must NOT descend into. }
function TestDiscoveryExcludesDirectory(const AName: string): Boolean; inline;
begin
  Result := (AName = LWPT_DIR) or (AName = 'build') or (AName = '.git');
end;

function IsTestSourcePath(const APath: string): Boolean; inline;
begin
  Result := (Length(APath) > 9)
    and SameText(Copy(APath, Length(APath) - 8, 9), '.Test.pas');
end;

{ Walks ADir for *.Test.pas files, pruning the built-in toolkit and Git
  directories, every nested Git repository (a nested checkout, submodule or
  linked worktree, which Git does not descend into either), and every path
  the project's Git ignore rules ignore. }
procedure CollectTestFiles(const ADir: string; AList: TStringList;
  const AIgnore: TLWPTGitIgnore);
var
  Base: string;
  {$IFDEF UNIX}
  Directory: pDir;
  Entry: pDirent;
  Attr: LongInt;
  Name: string;
  {$ELSE}
  Entry: TUnicodeSearchRec;
  UTF8Name: RawByteString;
  Name: string;
  {$ENDIF}

  procedure Visit(const AName: string; const AAttr: LongInt);
  var Path: string;
  begin
    Path := Base + AName;
    if (AAttr and faDirectory) <> 0 then
    begin
      if not TestDiscoveryExcludesDirectory(AName)
         and not AIgnore.IsNestedRepository(Path)
         and not AIgnore.IsIgnored(Path, True) then
        CollectTestFiles(Path, AList, AIgnore);
    end
    else if IsTestSourcePath(AName) and not AIgnore.IsIgnored(Path, False) then
      AList.Add(Path);
  end;

begin
  Base := IncludeTrailingPathDelimiter(ADir);
  {$IFDEF UNIX}
  { FindFirst trims through the last backslash in a Unix name in FPC
    3.2.2. Read native directory entries without changing the process-wide
    directory separator set. }
  Directory := FpOpenDir(PChar(ADir));
  if Directory = nil then Exit;
  try
    repeat
      Entry := FpReadDir(Directory^);
      if Entry = nil then Break;
      Name := StrPas(PChar(@Entry^.d_name[0]));
      if (Name = '.') or (Name = '..') then Continue;
      Attr := FileGetAttr(Base + Name);
      if Attr <> -1 then Visit(Name, Attr);
    until False;
  finally
    FpCloseDir(Directory^);
  end;
  {$ELSE}
  if SysUtils.FindFirst(WindowsExtendedPath(Base + '*'), faAnyFile,
       Entry) <> 0 then Exit;
  try
    repeat
      if (Entry.Name = '.') or (Entry.Name = '..') then Continue;
      if not StrictUTF16ToUTF8(Entry.Name, UTF8Name) then
        raise ELWPTError.Create('test path cannot be represented as UTF-8: '
          + EscapeUTF16Name(Entry.Name));
      Name := UTF8Name;
      Visit(Name, Entry.Attr);
    until SysUtils.FindNext(Entry) <> 0;
  finally
    SysUtils.FindClose(Entry);
  end;
  {$ENDIF}
end;

function SelectorEscapesProject(const ASelector: string): Boolean; inline;
begin
  Result := Pos('/../', '/' + ASelector + '/') > 0;
end;

function TestRelativePath(const AProjectRoot, ATestPath: string): string;
begin
  Result := ProjectRelativePath(AProjectRoot, ATestPath);
end;

procedure SelectTestFiles(const AProjectRoot: string;
  const ADiscovered: TStringList; const ASelectors: TStrings;
  const ASelected: TStringList; const AIgnore: TLWPTGitIgnore);
var
  Rule: TLWPTIgnoreRule;
  Canonical, FullPath, RelativePath, Repository, Selector: string;
  i, j, MatchCount: Integer;
  IsDirectory, IsFile, IsGlob: Boolean;
begin
  ASelected.CaseSensitive := True;
  if (ASelectors = nil) or (ASelectors.Count = 0) then
  begin
    ASelected.AddStrings(ADiscovered);
    Exit;
  end;

  for i := 0 to ASelectors.Count - 1 do
  begin
    Selector := ASelectors[i];
    {$IFDEF UNIX}
    { Try a listed name literally before interpreting a backslash as a
      portable separator. Only an in-project discovery can match here. }
    if Pos('\', Selector) <> 0 then
    begin
      Canonical := Selector;
      while Copy(Canonical, 1, 2) = './' do Delete(Canonical, 1, 2);
      if (Copy(Canonical, 1, 1) <> '/') and not SelectorEscapesProject(Canonical) then
      begin
        FullPath := IncludeTrailingPathDelimiter(AProjectRoot) + Canonical;
        j := ADiscovered.IndexOf(FullPath);
        if j >= 0 then
        begin
          if ASelected.IndexOf(ADiscovered[j]) < 0 then ASelected.Add(ADiscovered[j]);
          Continue;
        end;
      end;
    end;
    {$ENDIF}
    Canonical := CanonicalPathGlob(Selector);
    while Copy(Canonical, 1, 2) = './' do Delete(Canonical, 1, 2);
    if Canonical = '' then
      raise ELWPTError.Create('test selector must not be empty');
    if IsAbsoluteFilesystemPath(Canonical)
       or SelectorEscapesProject(Canonical) then
      raise ELWPTError.CreateFmt(
        'test selector "%s" must be project-root-relative', [Selector]);

    IsGlob := PatternHasGlob(Canonical);
    IsDirectory := False;
    IsFile := False;
    FullPath := '';
    if not IsGlob then
    begin
      FullPath := ResolveProjectPath(AProjectRoot, Canonical);
      if not PathContains(AProjectRoot, FullPath) then
        raise ELWPTError.CreateFmt(
          'test selector "%s" must be project-root-relative', [Selector]);
      IsDirectory := DirectoryExists(FullPath);
      IsFile := FileExists(FullPath);
      if not IsDirectory and not IsFile then
        raise ELWPTError.CreateFmt(
          'test selector "%s" does not exist', [Selector]);
      if IsFile and not IsTestSourcePath(FullPath) then
        raise ELWPTError.CreateFmt(
          'test selector "%s" is not a *.Test.pas file', [Selector]);
    end;

    MatchCount := 0;
    for j := 0 to ADiscovered.Count - 1 do
    begin
      RelativePath := TestRelativePath(AProjectRoot, ADiscovered[j]);
      if (IsGlob and MatchPathGlob(RelativePath, Canonical))
         or (IsDirectory and PathContains(FullPath, ADiscovered[j]))
         or (IsFile and SameFileName(FullPath, ADiscovered[j])) then
      begin
        if ASelected.IndexOf(ADiscovered[j]) < 0 then
          ASelected.Add(ADiscovered[j]);
        Inc(MatchCount);
      end;
    end;
    if MatchCount = 0 then
    begin
      { Discovery stops at a nested repository before it judges any
        ignore rule, so the boundary is the reason reported for a path
        inside one, and no ignore file below it is read. }
      if not IsGlob and AIgnore.FindNestedRepository(FullPath, Repository)
      then
        raise ELWPTError.CreateFmt(
          'test selector "%s" is in the nested Git repository "%s"; test '
          + 'discovery skips nested repositories, submodules and linked '
          + 'worktrees', [Selector, Repository]);
      { A selector narrows discovery and never widens it, so naming an
        ignored path is refused with the pattern that ignores it. }
      if not IsGlob and AIgnore.FindRule(FullPath, IsDirectory, Rule) then
        raise ELWPTError.CreateFmt(
          'test selector "%s" is ignored by %s:%d (%s); test discovery '
          + 'skips Git-ignored paths', [Selector, Rule.Source, Rule.Line,
          Rule.Pattern]);
      if IsGlob then
        raise ELWPTError.CreateFmt(
          'test selector "%s" matched no discovered test files', [Selector])
      else if IsDirectory then
        raise ELWPTError.CreateFmt(
          'test selector "%s" contains no discovered test files', [Selector])
      else
        raise ELWPTError.CreateFmt(
          'test selector "%s" is outside the discovered test inventory',
          [Selector]);
    end;
  end;
  { Match the complete-discovery path's established case-insensitive
    deterministic order after exact-path deduplication. }
  ASelected.CustomSort(@TreeHashPathCompare);
end;

procedure CopyCurrentEnvironment(AEnvironment: TStrings);
begin
  { Concurrent scheduler workers copy here; a direct sweep raced the RTL's
    unsynchronised lazy env count and could hand a test binary a truncated
    environment (see LWPT.Core). }
  AppendProcessEnvironment(AEnvironment);
end;

function TestDisplayPath(const AProjectRoot, ASource: string): string;
  forward;

constructor TTestWorker.Create(const AScheduler: TTestScheduler);
begin
  FScheduler := AScheduler;
  FreeOnTerminate := False;
  inherited Create(True);
end;

procedure TTestWorker.Execute;
var
  Index: Integer;
  Lease: TLWPTWorkerLease;
begin
  Index := -1;
  try
    while FScheduler.ClaimJob(Index) do
    begin
      Lease := FScheduler.AcquireLease(Index);
      if Lease = nil then
      begin
        FScheduler.CompleteJob(Index, tjsCancelled);
        Break;
      end;
      try
        FScheduler.RunOne(Index, Lease);
      finally
        Lease.Free;
      end;
      Index := -1;
    end;
  except
    on E: ELWPTWatchCancelled do
      FScheduler.CompleteJob(Index, tjsCancelled);
    on E: Exception do
      FScheduler.AbortWithError(Index, E.Message);
  end;
end;

constructor TTestScheduler.Create(const ATests: TStringList;
  const AUnitPaths: TStringArray;
  const ACompilerArguments: TStringArray; const ABuildRoot: string;
  const AJobs, ABail: Integer;
  const ASession: TLWPTBuildSession; const AProjectRoot: string;
  const AVerbose, AInventory, ACompleteDiscovery: Boolean;
  const AInventoryPath: string;
  const ACompilerDriver: TLWPTCompilerDriver;
  const ACacheContext: TLWPTTestCacheContext);
var
  i, Runnable, RequestedWorkers: Integer;
begin
  inherited Create;
  InitCriticalSection(FCriticalSection);
  FCompilerDriver := ACompilerDriver;
  FCacheContext := ACacheContext;
  FUnitPool := TLWPTUnitPool.Create;
  FWorkers := TList.Create;
  FBuildRoot := ABuildRoot;
  FSession := ASession;
  FProjectRoot := AProjectRoot;
  FVerbose := AVerbose;
  FInventory := AInventory;
  FShowTimings := not AInventory and (GetEnvironmentVariable(TEST_TIMING_ENV) = '1');
  FCompleteDiscovery := ACompleteDiscovery;
  if AInventoryPath <> '' then
    FExpectedInventory := TLWPTTestInventory.Create(AInventoryPath);
  FReporter := TLWPTProgressReporter.Create(ASession, lpsTest);
  FBail := ABail;
  FNextIndex := 0;
  FFailureCount := 0;
  FCancelled := False;
  SetLength(FUnitPaths, Length(AUnitPaths));
  for i := 0 to High(AUnitPaths) do FUnitPaths[i] := AUnitPaths[i];
  SetLength(FCompilerArguments, Length(ACompilerArguments));
  for i := 0 to High(ACompilerArguments) do
    FCompilerArguments[i] := ACompilerArguments[i];
  SetLength(FJobs, ATests.Count);
  SetLength(FStartedReported, ATests.Count);
  SetLength(FTerminalReported, ATests.Count);
  Runnable := 0;
  for i := 0 to ATests.Count - 1 do
  begin
    FJobs[i].Source := ATests[i];
    FReporter.RegisterJob(ObservabilityTestIdentityNamespace + ATests[i],
      TestDisplayPath(AProjectRoot, ATests[i]));
    FJobs[i].Status := tjsPending;
    Inc(Runnable);
  end;
  if Runnable = 0 then Exit;
  if AJobs = 0 then RequestedWorkers := Runnable
  else if AJobs < Runnable then RequestedWorkers := AJobs
  else RequestedWorkers := Runnable;
  FBudgetSession := TLWPTWorkerBudgetSession.Create(NewWorkerSessionId,
    RequestedWorkers);
  for i := 1 to FBudgetSession.RequestedWorkers do
    FWorkers.Add(TTestWorker.Create(Self));
end;

destructor TTestScheduler.Destroy;
var
  i: Integer;
begin
  { Workers use the reporter, inventory, and budget session, so join them
    before freeing anything they share. }
  for i := 0 to FWorkers.Count - 1 do TTestWorker(FWorkers[i]).Free;
  FWorkers.Free;
  FUnitPool.Free;
  FExpectedInventory.Free;
  FReporter.Free;
  FBudgetSession.Free;
  DoneCriticalSection(FCriticalSection);
  inherited Destroy;
end;

function InputDisplayPath(const AProjectRoot, APath: string): string;
begin
  if PathContains(AProjectRoot, APath) then
    Result := TestRelativePath(AProjectRoot, APath)
  else
    Result := APath;
  {$IFDEF UNIX}
  if not IsWellFormedTreePath(Result) then Result := EscapeTreePath(Result);
  {$ENDIF}
end;

{ One fingerprint of everything any selected job's compile can read, taken
  after pretest and before any job compiles or reuses a cached result: the
  union of the per-program cache fingerprint's paths plus every directory
  the compiler's search options can name, each hashed once. }
procedure TTestScheduler.CaptureRunInputs;
var
  Options, Paths: TStringArray;

  procedure AddPath(const APath: string);
  begin
    SetLength(Paths, Length(Paths) + 1);
    Paths[High(Paths)] := APath;
  end;

  procedure AddOption(const AOption: string);
  begin
    SetLength(Options, Length(Options) + 1);
    Options[High(Options)] := AOption;
  end;

  { Every option that can reach the compiler: the configuration file's
    lines, the request's unit and include paths (the manifest's units, its
    modules and LWPT_FPC_UNIT_PATHS), [test] flags and the selected
    profile's own arguments. }
  procedure CollectOptions(const AConfiguration: string);
  var
    IncludeSearchPaths, UnitSearchPaths: TStringArray;
    Lines: TStringList;
    i: Integer;
  begin
    SetLength(Options, 0);
    Lines := TStringList.Create;
    try
      Lines.Text := AConfiguration;
      if ((FCompilerDriver is TLWPTFPCCompilerDriver) and (AConfiguration <> ''))
        or HasConfigurationDirectives(Lines) then
        AddOption('@' + FCacheContext.ConfigurationPath)
      else
      begin
        InlineSearchOrder(Lines);
        for i := 0 to Lines.Count - 1 do AddOption(Lines[i]);
      end;
    finally
      Lines.Free;
    end;
    UnitSearchPaths := Copy(FUnitPaths, 0, Length(FUnitPaths));
    IncludeSearchPaths := Copy(FUnitPaths, 0, Length(FUnitPaths));
    AppendCompilerEnvironmentSearchPaths(UnitSearchPaths, IncludeSearchPaths);
    for i := 0 to High(UnitSearchPaths) do
      AddOption('-Fu' + UnitSearchPaths[i]);
    for i := 0 to High(IncludeSearchPaths) do
      AddOption('-Fi' + IncludeSearchPaths[i]);
    for i := 0 to High(FCompilerArguments) do
      AddOption(FCompilerArguments[i]);
    Options := FCompilerDriver.InvocationArguments(Options);
  end;

  { The run's copy of the configuration bytes the snapshot recorded. }
  procedure PublishRunConfiguration(const AState, AContent: string);
  var
    Stream: TLWPTProtectedFileStream;
  begin
    if AState = 'missing' then
    begin
      FRunConfigurationPath := '';
      Exit;
    end;
    ForceDirectories(FBuildRoot);
    FRunConfigurationPath := IncludeTrailingPathDelimiter(FBuildRoot)
      + 'run-configuration.cfg';
    Stream := OpenProtectedFileStream(FRunConfigurationPath, fmCreate);
    try
      if AContent <> '' then Stream.WriteBuffer(AContent[1], Length(AContent));
    finally
      Stream.Free;
    end;
  end;

const
  CONFIGURATION_CAPTURE_ATTEMPTS = 3;
var
  ConfigurationContent, ConfigurationState, Recorded, SourceDirectory: string;
  CommandInputs: TStringArray;
  Request: TLWPTBuildRequest;
  Files: TLWPTOptionFiles;
  Attempt, i: Integer;
  Coherent: Boolean;
begin
  { All tests share the host target already probed before pretest. Track
    FPC's configuration even if no job will use the build cache. }
  Request := DefaultBuildRequest;
  if FCompilerDriver is TLWPTFPCCompilerDriver then
  begin
    Request.Compiler.ID := FCompilerDriver.CompilerID;
    Request.Target := FCompilerDriver.DefaultTarget;
    Request.Compiler.VersionIdentity :=
      FCompilerDriver.ProbeCapabilities(Request.Target).VersionIdentity;
  end;
  { One read of the configuration file gives the bytes its search options
    come from and the state they hash to; the capture holds only when the
    snapshot recorded that same state, so the watched directories and the
    recorded file always describe one version of it. Option files that
    those options name are held to the same rule. Jobs then compile from
    the run's copy of the configuration bytes and never read the live file,
    which the snapshot keeps watching. }
  for Attempt := 1 to CONFIGURATION_CAPTURE_ATTEMPTS do
  begin
    ConfigurationState := CaptureInputFile(FProjectRoot,
      FCacheContext.ConfigurationPath, ConfigurationContent);
    CollectOptions(ConfigurationContent);
    Files := CaptureCompilerOptions(FProjectRoot, Options, Request,
      DefaultFPCConfigurations(Request, FCompilerDriver.ExecutableName, Options));
    SetLength(Paths, 0);
    AddPath(FCacheContext.ManifestPath);
    AddPath(FCacheContext.ConfigurationPath);
    AddPath(LOCKFILE);
    AddPath(FCacheContext.ModulesPath);
    for i := 0 to High(FCacheContext.CompilerImplicitInputs) do
      AddPath(FCacheContext.CompilerImplicitInputs[i]);
    CommandInputs := FCompilerDriver.CacheInputs;
    for i := 0 to High(CommandInputs) do AddPath(CommandInputs[i]);
    for i := 0 to High(FCacheContext.WorkspacePaths) do
      AddPath(FCacheContext.WorkspacePaths[i]);
    for i := 0 to High(Files.Directories) do AddPath(Files.Directories[i]);
    for i := 0 to High(FJobs) do
    begin
      AddPath(FJobs[i].Source);
      { The source directory as the cache fingerprint derives it: from the
        project-relative path, so a program at the project root adds no
        directory rather than the whole project. }
      SourceDirectory := ExtractFileDir(TestRelativePath(FProjectRoot,
        FJobs[i].Source));
      if SourceDirectory <> '' then AddPath(SourceDirectory);
    end;
    FRunInputs := CaptureInputSnapshot(FProjectRoot, Paths,
      FCacheContext.ExcludedPaths);
    Recorded := InputSnapshotState(FProjectRoot, FRunInputs,
      FCacheContext.ConfigurationPath);
    { A missing file is recorded as missing, or as excluded or a directory,
      none of which a compile reads as its configuration. }
    Coherent := InputStateMatchesCapture(Recorded, ConfigurationState);
    for i := 0 to High(Files.Names) do
      if not InputStateMatchesCapture(InputSnapshotState(FProjectRoot,
           FRunInputs, Files.Names[i]), Files.States[i]) then
        Coherent := False;
    if Coherent then
    begin
      PublishRunConfiguration(ConfigurationState, ConfigurationContent);
      Exit;
    end;
  end;
  raise ELWPTError.Create('the compiler configuration or an option file it '
    + 'names kept changing while this test run started; rerun '
    + PROGRAM_NAME + ' test');
end;

{ The first run input that differs from the snapshot, as a display path,
  or ''. The snapshot sees a recorded file change or disappear; a file that
  appears at the project root is a new implicit compiler input. A root
  file only counts for ARequest when its compile could read the file.
  Without a request every root file counts. }
function TTestScheduler.ChangedRunInput(const ARequest: TLWPTBuildPublicationRequest): string;
var
  RootFiles: TStringArray;
  Ignored: TStringList;

  function Find: string;
  var
    Name: string;
  begin
    Result := FirstChangedInput(FProjectRoot, FRunInputs, FCacheContext.ExcludedPaths, Ignored);
    if Result <> '' then Exit;
    for Name in RootFiles do
    begin
      if MatchStr(Name, FCacheContext.CompilerImplicitInputs) then Continue;
      Result := IncludeTrailingPathDelimiter(FProjectRoot) + Name;
      if Ignored.IndexOf(Result) < 0 then Exit;
    end;
    Result := '';
  end;

  { These count for every program. }
  function Fixed(const AName: string): Boolean;
  var
    Path: string;
  begin
    for Path in TStringArray.Create(FCacheContext.ManifestPath, FCacheContext.ConfigurationPath, LOCKFILE) do
      if SameFileName(ExpandFileName(Path), IncludeTrailingPathDelimiter(FProjectRoot) + AName) then Exit(True);
    Result := False;
  end;

  procedure Ignore;
  var
    Name: string;
    Candidates: TStringArray;
  begin
    Candidates := nil;
    for Name in FCacheContext.CompilerImplicitInputs do
      if not Fixed(Name) then Insert(Name, Candidates, Length(Candidates));
    for Name in RootFiles do
      if not Fixed(Name) and not MatchStr(Name, Candidates) then
        Insert(Name, Candidates, Length(Candidates));
    for Name in UnreadRootFiles(FProjectRoot, ARequest, Candidates) do
      Ignored.Add(IncludeTrailingPathDelimiter(FProjectRoot) + Name);
  end;

begin
  Ignored := TStringList.Create;
  try
    {$IFNDEF MSWINDOWS}
    Ignored.CaseSensitive := True;
    {$ENDIF}
    RootFiles := ProjectRootCompilerInputs(FProjectRoot, FCacheContext.ExcludedPaths);
    Result := Find;
    { Trace the sources again only when a root file did change. }
    if SameFileName(ExtractFileDir(Result), ExcludeTrailingPathDelimiter(FProjectRoot)) then
    begin
      try
        Ignore;
      except
        { An input that cannot be read now is a change of its own. }
        on E: Exception do Ignored.Clear;
      end;
      if Ignored.Count > 0 then Result := Find;
    end;
  finally
    Ignored.Free;
  end;
  if Result <> '' then Result := InputDisplayPath(FProjectRoot, Result);
end;

{ Voids the run because of AChanged: results from before and after a change
  must not be reported together. The first detector is VOID; a sibling that
  detects the same change afterwards is one of the programs the void
  cancelled. Always True, so callers can exit on it. }
function TTestScheduler.VoidRun(const AIndex: Integer;
  const AChanged: string): Boolean;
begin
  Result := True;
  EnterCriticalSection(FCriticalSection);
  try
    if FVoidedInput <> '' then
    begin
      if FJobs[AIndex].Status <> tjsWorkerError then
        FJobs[AIndex].Status := tjsCancelled;
      Exit;
    end;
    if FJobs[AIndex].Status <> tjsWorkerError then
    begin
      FJobs[AIndex].Status := tjsVoided;
      FJobs[AIndex].ExitCode := 1;
      FJobs[AIndex].ErrorMessage := 'compiler inputs changed after this '
        + 'test run started (' + AChanged + '); its results are void; rerun '
        + PROGRAM_NAME + ' test';
    end;
    FVoidedInput := AChanged;
    if not FCancelled then CancelPendingAndActiveLocked;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

{ Called by every job once its executable exists (compiled or reused) and
  before it runs, and when its compile or compile preparation fails. }
function TTestScheduler.VoidIfInputsChanged(const AIndex: Integer;
  const ARequest: TLWPTBuildPublicationRequest): Boolean;
var
  Changed: string;
begin
  Changed := ChangedRunInput(ARequest);
  Result := Changed <> '';
  if Result then VoidRun(AIndex, Changed);
end;

function TestClaimOrder(const ASelected: array of string;
  const APriorities: TStrings): TLWPTTestClaimOrder;
var
  Paths: TStringList;
  Taken: array of Boolean;
  I, J, N: Integer;
  Path: string;
begin
  Result := nil;
  Paths := TStringList.Create;
  try
    Paths.CaseSensitive := True;
    Paths.UseLocale := False;
    Paths.Capacity := Length(ASelected);
    for I := 0 to High(ASelected) do
      Paths.AddObject(ASelected[I], TObject(PtrInt(I)));
    Paths.Sorted := True;
    SetLength(Taken, Length(ASelected));
    SetLength(Result, Length(ASelected));
    N := 0;
    if APriorities <> nil then
      for Path in APriorities do
      begin
        J := Paths.IndexOf(Path);
        if J < 0 then Continue;
        I := PtrInt(Paths.Objects[J]);
        if Taken[I] then Continue;
        Taken[I] := True;
        Result[N] := I;
        Inc(N);
      end;
    for I := 0 to High(ASelected) do
      if not Taken[I] then
      begin
        Result[N] := I;
        Inc(N);
      end;
  finally
    Paths.Free;
  end;
end;

{ Keep FJobs in canonical order. Only the queue consumed under the
  scheduler lock changes. Every selected job receives exactly one slot. }
procedure TTestScheduler.Prioritize(const APaths: TStrings);
var
  Selected: TStringArray;
  I: Integer;
begin
  if (APaths = nil) or (APaths.Count = 0) or FInventory or (FBail <> 0)
    or (EffectiveWorkerCount < 2) then Exit;
  SetLength(Selected, Length(FJobs));
  for I := 0 to High(FJobs) do
    Selected[I] := TestRelativePath(FProjectRoot, FJobs[I].Source);
  FClaimOrder := TestClaimOrder(Selected, APaths);
end;

function TTestScheduler.ClaimJob(out AIndex: Integer): Boolean;
begin
  Result := False;
  AIndex := -1;
  EnterCriticalSection(FCriticalSection);
  try
    if FCancelled or WatchCancelled then Exit;
    while FNextIndex <= High(FJobs) do
    begin
      if Length(FClaimOrder) = 0 then AIndex := FNextIndex
      else AIndex := FClaimOrder[FNextIndex];
      Inc(FNextIndex);
      if FJobs[AIndex].Status = tjsPending then
      begin
        FJobs[AIndex].Status := tjsCompiling;
        FJobs[AIndex].StartedAt := TimingMilliseconds;
        Exit(True);
      end;
    end;
    AIndex := -1;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

procedure TTestScheduler.RecordTime(const AIndex: Integer;
  const APhase: TTestPhase; const AMilliseconds: QWord);
begin
  if not FShowTimings then Exit;
  EnterCriticalSection(FCriticalSection);
  try
    Inc(FJobs[AIndex].Times[APhase], AMilliseconds);
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

function TTestScheduler.AcquireLease(const AIndex: Integer): TLWPTWorkerLease;
var
  StartedAt: QWord;
begin
  StartedAt := TimingMilliseconds;
  try
    Result := nil;
    { One ticket holds the scheduler's place for the whole wait. A finite
      Acquire withdraws its ticket on timeout, so looping on it would re-queue
      at the back on every pass. }
    while not IsCancelled do
    begin
      Result := FBudgetSession.PollAcquire(100);
      if Result <> nil then Exit;
    end;
    FBudgetSession.CancelPendingAcquire;
  finally
    RecordTime(AIndex, tpWorker, TimingMilliseconds - StartedAt);
  end;
end;

function TTestScheduler.StartProcess(const AIndex: Integer;
  const AProcessRunner: TLWPTDuplexProcessRunner;
  const AOptions: TLWPTProcessRunOptions): Boolean;
begin
  Result := False;
  EnterCriticalSection(FCriticalSection);
  try
    if FCancelled or WatchCancelled then Exit;
    FJobs[AIndex].ActiveProcessRunner := AProcessRunner;
    try
      AProcessRunner.Start(AOptions);
    except
      FJobs[AIndex].ActiveProcessRunner := nil;
      raise;
    end;
    Result := True;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

procedure TTestScheduler.FinishProcess(const AIndex: Integer;
  const AProcessRunner: TLWPTDuplexProcessRunner;
  const APhase: TTestPhase; const AStartedAt: QWord);
begin
  EnterCriticalSection(FCriticalSection);
  try
    if FShowTimings then
      Inc(FJobs[AIndex].Times[APhase], TimingMilliseconds - AStartedAt);
    if FJobs[AIndex].ActiveProcessRunner = AProcessRunner then
      FJobs[AIndex].ActiveProcessRunner := nil;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

function TTestScheduler.RunProcess(const AIndex: Integer;
  const APhase: TTestPhase;
  const AProcess: TProcess; const AStandardInput: string;
  const ASeparateStandardError: Boolean; const ATimeoutMilliseconds: QWord;
  const AOperationName: string; out AStandardOutput, AStandardError: string):
  Integer;
var
  ProcessRunner: TLWPTDuplexProcessRunner;
  Options: TLWPTProcessRunOptions;
  StartedAt: QWord;
begin
  Result := 1;
  AStandardOutput := '';
  AStandardError := '';
  Options := DefaultProcessRunOptions(AOperationName);
  Options.SeparateStandardError := ASeparateStandardError;
  Options.TimeoutMilliseconds := ATimeoutMilliseconds;
  StartedAt := TimingMilliseconds;
  ProcessRunner := TLWPTDuplexProcessRunner.Create(AProcess);
  try
    if not StartProcess(AIndex, ProcessRunner, Options) then Exit;
    Result := ProcessRunner.Communicate(AStandardInput, Options,
      AStandardOutput, AStandardError);
  finally
    FinishProcess(AIndex, ProcessRunner, APhase, StartedAt);
    ProcessRunner.Free;
  end;
end;

procedure TTestScheduler.SetJobStage(const AIndex: Integer;
  const AStatus: TLWPTTestJobStatus; const ABinary: string);
begin
  EnterCriticalSection(FCriticalSection);
  try
    if FJobs[AIndex].Status = tjsWorkerError then Exit;
    if FCancelled or WatchCancelled then
      FJobs[AIndex].Status := tjsCancelled
    else
    begin
      FJobs[AIndex].Status := AStatus;
      if ABinary <> '' then FJobs[AIndex].Binary := ABinary;
    end;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

procedure TTestScheduler.SetJobOutput(const AIndex: Integer;
  const ACompileStage: Boolean; const AOutput: string);
begin
  EnterCriticalSection(FCriticalSection);
  try
    if ACompileStage then FJobs[AIndex].CompileOutput := AOutput
    else FJobs[AIndex].RunOutput := AOutput;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

procedure TTestScheduler.CompleteJob(const AIndex: Integer;
  const AStatus: TLWPTTestJobStatus; const AExitCode: Integer);
begin
  if AIndex < 0 then Exit;
  EnterCriticalSection(FCriticalSection);
  try
    { A real process-tree termination failure is a worker error, not a clean
      cancellation. Preserve it when the reaped worker unwinds afterward. }
    if FJobs[AIndex].Status <> tjsWorkerError then
    begin
      FJobs[AIndex].Status := AStatus;
      FJobs[AIndex].ExitCode := AExitCode;
    end;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

procedure TTestScheduler.CancelPendingAndActiveLocked;
var
  AcknowledgementDeadline, DescendantDeadline: QWord;
  i: Integer;

  procedure RecordCancellationFailure(const AIndex: Integer;
    const AMessage: string);
  begin
    RecordWatchCleanupFailure(AMessage);
    { BeginCancel can fail after forwarding termination. CompleteCancel must
      still run for that runner, but a secondary reap error must not replace
      the first failure that explains why cancellation became unhealthy. }
    if (FJobs[AIndex].Status <> tjsWorkerError)
       or (FJobs[AIndex].ErrorMessage = '') then
    begin
      FJobs[AIndex].Status := tjsWorkerError;
      FJobs[AIndex].ExitCode := ObservabilityInternalErrorExitCode;
      FJobs[AIndex].ErrorMessage := 'process-tree termination failed: '
        + AMessage;
    end;
    if FInternalError = '' then
      FInternalError := FJobs[AIndex].ErrorMessage;
  end;
begin
  FCancelled := True;
  TLWPTProcessTree.NewTerminationDeadlines(DescendantDeadline,
    AcknowledgementDeadline);
  for i := 0 to High(FJobs) do
  begin
    if FJobs[i].Status = tjsPending then
      FJobs[i].Status := tjsCancelled;
    if FJobs[i].ActiveProcessRunner <> nil then
      try
        FJobs[i].ActiveProcessRunner.BeginCancel(DescendantDeadline,
          AcknowledgementDeadline);
      except
        on E: Exception do RecordCancellationFailure(i, E.Message);
      end;
  end;
  for i := 0 to High(FJobs) do
    if FJobs[i].ActiveProcessRunner <> nil then
      try
        FJobs[i].ActiveProcessRunner.CompleteCancel;
      except
        on E: Exception do RecordCancellationFailure(i, E.Message);
      end;
end;

procedure TTestScheduler.FailJob(const AIndex: Integer;
  const AStatus: TLWPTTestJobStatus; const AExitCode: Integer;
  const AMessage: string);
begin
  EnterCriticalSection(FCriticalSection);
  try
    if FJobs[AIndex].Status = tjsWorkerError then Exit;
    if WatchCancelled then
    begin
      FJobs[AIndex].Status := tjsCancelled;
      Exit;
    end;
    FJobs[AIndex].Status := AStatus;
    { A compiler driver can report a semantic failure after its process exits
      successfully, for example when the requested artifact is missing. Failed
      observability events require a nonzero code, so reserve the internal
      error code for that zero-exit failure while preserving real child exits. }
    FJobs[AIndex].ExitCode := NormalizeFailureExitCode(AExitCode);
    FJobs[AIndex].ErrorMessage := AMessage;
    Inc(FFailureCount);
    if (FBail > 0) and (FFailureCount >= FBail) then
      CancelPendingAndActiveLocked;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

procedure TTestScheduler.SetInventoryCounts(const AIndex, ASuites,
  ACases: Integer);
begin
  EnterCriticalSection(FCriticalSection);
  try
    FJobs[AIndex].InventorySuites := ASuites;
    FJobs[AIndex].InventoryCases := ACases;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

procedure TTestScheduler.AbortWithError(const AIndex: Integer;
  const AMessage: string);
begin
  EnterCriticalSection(FCriticalSection);
  try
    if (AIndex >= 0) and (AIndex <= High(FJobs)) then
    begin
      FJobs[AIndex].Status := tjsWorkerError;
      FJobs[AIndex].ExitCode := ObservabilityInternalErrorExitCode;
      FJobs[AIndex].ErrorMessage := AMessage;
    end;
    if FInternalError = '' then FInternalError := AMessage;
    CancelPendingAndActiveLocked;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

function TTestScheduler.IsCancelled: Boolean;
begin
  EnterCriticalSection(FCriticalSection);
  try
    Result := FCancelled or WatchCancelled;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

procedure SetChildEnvironmentEntry(const AEnvironment: TStrings;
  const AName, AValue: string);
var
  i, Separator: Integer;
  ExistingName: string;
begin
  for i := AEnvironment.Count - 1 downto 0 do
  begin
    Separator := Pos('=', AEnvironment[i]);
    if Separator = 0 then ExistingName := AEnvironment[i]
    else ExistingName := Copy(AEnvironment[i], 1, Separator - 1);
    {$IFDEF MSWINDOWS}
    if SameText(ExistingName, AName) then AEnvironment.Delete(i);
    {$ELSE}
    if ExistingName = AName then AEnvironment.Delete(i);
    {$ENDIF}
  end;
  AEnvironment.Add(AName + '=' + AValue);
end;

function ParseInventoryOutput(const AOutput: string; out ASuites,
  ACases: Integer): Boolean;
var
  Fields, Lines: TStringList;
  Found: Boolean;
  Cases, Suites, i: Integer;
begin
  Result := False;
  ASuites := 0;
  ACases := 0;
  Found := False;
  Fields := TStringList.Create;
  Lines := TStringList.Create;
  try
    Lines.Text := AOutput;
    Fields.StrictDelimiter := True;
    Fields.Delimiter := #9;
    for i := 0 to Lines.Count - 1 do
      if Copy(Lines[i], 1, Length(TEST_INVENTORY_PREFIX))
         = TEST_INVENTORY_PREFIX then
      begin
        Fields.DelimitedText := Copy(Lines[i],
          Length(TEST_INVENTORY_PREFIX) + 1, MaxInt);
        if (Fields.Count <> 2)
           or not TryStrToInt(Fields[0], Suites)
           or not TryStrToInt(Fields[1], Cases)
           or (Suites < 0) or (Cases < 0) then Exit;
        if Found and ((Suites <> ASuites) or (Cases <> ACases)) then Exit;
        ASuites := Suites;
        ACases := Cases;
        Found := True;
      end;
    Result := Found;
  finally
    Lines.Free;
    Fields.Free;
  end;
end;

function CacheMissDiagnostic(const AReason: string): string;
begin
  if (AReason = 'invalid-reference')
     or (AReason = 'result-manifest-object-missing')
     or (AReason = 'result-manifest-verification-failed')
     or (AReason = 'result-manifest-invalid')
     or (AReason = 'artifact-object-missing')
     or (AReason = 'artifact-verification-failed')
     or (AReason = 'artifact-mode-failed')
     or (AReason = 'artifact-set-invalid')
     or (Pos('artifact-set-invalid: ', AReason) = 1)
     or (AReason = 'result-kind-mismatch') then
    Result := 'cache corruption: ' + AReason
  else
    Result := 'cache miss: ' + AReason;
end;

function CacheUnavailableDiagnostic(const AExceptionClass,
  AExceptionMessage: string): string;
const
  MaximumClassLength = 64;
  MaximumMessageLength = 256;
begin
  Result := 'cache bypass: unavailable ('
    + BoundedSingleLine(AExceptionClass, MaximumClassLength) + ': '
    + BoundedSingleLine(AExceptionMessage, MaximumMessageLength) + ')';
end;

{ Whether AHook, a [test.postbuild] hook, runs on the program built from
  ASource, a project-relative path. }
function RunsOnProgram(const AHook: THook; const ASource: string): Boolean;
var
  Pattern: string;
begin
  Result := Length(AHook.Programs) = 0;
  for Pattern in AHook.Programs do
    if MatchPathGlob(ASource, Pattern) then Exit(True);
end;

{ A pattern that selects no program is a mistake that would otherwise leave
  a program silently unprocessed. }
procedure RequirePostBuildPrograms(const AHooks: THookArray;
  const AProjectRoot: string; const ADiscovered: TStringList);
var
  Hook: THook;
  Pattern, Source: string;
  Found: Boolean;
begin
  for Hook in AHooks do
    for Pattern in Hook.Programs do
    begin
      Found := False;
      for Source in ADiscovered do
        if MatchPathGlob(TestRelativePath(AProjectRoot, Source), Pattern) then
        begin
          Found := True;
          Break;
        end;
      if not Found then
        raise ELWPTError.CreateFmt('[test.postbuild] "%s": "%s" matches no '
          + 'discovered test program', [Hook.Name, Pattern]);
    end;
end;

{ Runs one hook on a linked test program that nothing has run yet. False
  means that the job has its final state. The stored result was taken
  before, so a reused program reaches the hook as the linker left it. }
function TTestScheduler.RunPostBuild(const AIndex: Integer;
  const AHook: THook; const AProgram, ASource: string;
  const AStaging: TLWPTLinkStaging; const ALinkMap: string;
  const ALease: TLWPTWorkerLease): Boolean;
var
  Command: TLWPTToolProcess;
  Code: Integer;
  Environment: LWPT.Core.TStringArray;
  Failure, HookLabel, Output, Unused: string;
  Status: TLWPTTestJobStatus;
begin
  HookLabel := 'postbuild "' + AHook.Name + '"';
  Environment := BuildHookContext(BuildModeName(FCacheContext.Release), FTarget);
  AppendStrings(Environment, LinkFileEnvironment(ALinkMap,
    AStaging.ObjectDirectory));
  AppendStrings(Environment, [BUILD_ENTRY_ENV + '=' + ASource,
    BUILD_OUTPUT_ENV + '=' + AProgram, BUILD_PUBLIC_OUTPUT_ENV + '=']);
  Code := 0;
  Failure := '';
  Output := '';
  Status := tjsRunFailed;
  Command := nil;
  try
    try
      Command := CreateHookProcess(AHook, FProjectRoot, Environment,
        FSession.SessionRoot);
      Command.PrepareBeforeSpawn;
    except
      on E: ELWPTError do Failure := E.Message;
    end;
    if Failure = '' then
    begin
      { A command that runs LWPT works on this job's worker. }
      AppendWorkerLeaseEnvironment(Command.Environment, ALease);
      try
        try
          Code := RunProcess(AIndex, tpExecution, Command, '', False,
            QWord(FTimeoutSeconds) * 1000, HookLabel, Output, Unused);
        except
          on E: ELWPTProcessStartError do
            Failure := 'start failed: ' + SysErrorMessage(E.ErrorCode)
              + ' (' + E.Executable + ')';
          on E: ELWPTProcessRunnerTimeout do
          begin
            Status := tjsTimedOut;
            Failure := Format('timed out after %d s', [FTimeoutSeconds]);
            Output := Output + LineEnding + E.Message + LineEnding;
          end;
        end;
      finally
        ALease.CancelPendingDelegation;
      end;
      if (Failure = '') and (Code <> 0) then
        Failure := 'exit ' + IntToStr(Code);
    end;
  finally
    Command.Free;
  end;
  if Output <> '' then
    SetJobOutput(AIndex, True, FJobs[AIndex].CompileOutput + HookLabel + ':'
      + LineEnding + Output);
  Result := (Failure = '') and not IsCancelled;
  if Result then Exit;
  if IsCancelled then CompleteJob(AIndex, tjsCancelled)
  else FailJob(AIndex, Status, NormalizeFailureExitCode(Code),
    HookLabel + ': ' + Failure);
end;

procedure TTestScheduler.RunOne(const AIndex: Integer;
  var ALease: TLWPTWorkerLease);
const
  { Room for the whole list of inputs that prevented reuse. }
  MaximumReasonsLength = 4096;
var
  CompilerArguments: TStringArray;
  Hook: THook;
  KeepLinkFiles: Boolean;
  LinkMap: string;
  LinkStaging: TLWPTLinkStaging;
  CompilerProcess, TestProcess: TProcess;
  ArtifactSetPath, Binary, CacheDiagnostic, CacheFingerprint, CacheReason,
    CleanupFailure, Details, InventoryMode, Leftovers, Output, RelativeSource,
    StandardOutput, StandardError, StartFailureLog, StartFailureReason,
    TemporaryDirectory, TimeoutReason, Variable: string;
  BuildRequest, NeutralRequest: TLWPTBuildRequest;
  CompilerInput: TLWPTCompilerInput;
  UnitInputs: TLWPTUnitInputs;
  UnitRun: TLWPTUnitRun;
  BuildResult: TLWPTBuildResult;
  CachedResult: TLWPTCachedBuildResult;
  ProducerLease: TLWPTProducerLease;
  ProducerSnapshot: TLWPTProducerLeaseSnapshot;
  PublicationRequest: TLWPTBuildPublicationRequest;
  Code, InventorySuites, InventoryCases: Integer;
  LastProgressAt, WaitNow, WaitStartedAt: QWord;
  ArtifactStaged, ReleasingWorkerForWait, WaitedForProducer: Boolean;
  {$IFDEF INSTALL_TESTING}
  InitialMiss: string;
  {$ENDIF}

  procedure PrepareCompiler;
  var
    OptionIndex: Integer;
  begin
    CompilerProcess := CreatePascalCompilerProcess(FJobs[AIndex].Source,
      FUnitPaths, CompilerArguments, Binary, BuildRequest, FBuildRoot,
      FCompilerDriver, FCacheContext.Release, FRunConfigurationPath,
      @CompilerInput);
    PublicationRequest.UnitViewKey := CompilerInput.UnitViewKey;
    PublicationRequest.ProjectSearch := CompilerInput.ProjectSearch;
    PublicationRequest.CheckUnitView := True;
    PublicationRequest.UnitViewSearchesRoot := FCompilerDriver.SearchesProjectRoot;
    NeutralRequest := BuildRequest;
    NeutralRequest.Inputs.EntryPoint := RelativeSource;
    SetLength(NeutralRequest.Inputs.Sources, 1);
    NeutralRequest.Inputs.Sources[0] := RelativeSource;
    NeutralRequest := NeutralBuildCacheRequest(NeutralRequest,
      'test-programs/' + RelativeSource);
    PublicationRequest.BuildRequest := NeutralRequest;
    PublicationRequest.CompilerExecutable := FCompilerDriver.ExecutableName;
    PublicationRequest.ConfiguredCompiler := FCompilerDriver.CanChangeOptions;
    PublicationRequest.ProgramIndependent := FCompilerDriver.ProgramIndependent;
    PublicationRequest.CompilerCommandInputs := FCompilerDriver.CacheInputs;
    PublicationRequest.CompilerArguments :=
      FCompilerDriver.InvocationArguments(FCompilerDriver.BuildArguments(
        NeutralRequest, PascalSourceCompilerInvocationOptions(
          FRunConfigurationPath)));
    { The compiler reads the run's copy. The cache and revalidation use
      the stable logical path already watched by the input snapshot. }
    if FRunConfigurationPath <> '' then
      for OptionIndex := 0 to High(PublicationRequest.CompilerArguments) do
        if PublicationRequest.CompilerArguments[OptionIndex] = '@' + FRunConfigurationPath then
          PublicationRequest.CompilerArguments[OptionIndex] := '@' + FCacheContext.ConfigurationPath;
  end;

  function CaptureFingerprint(const AUnits: PLWPTUnitInputs = nil): string;
  begin
    Result := CaptureBuildCacheFingerprint(FProjectRoot,
      FCacheContext.ManifestPath, FCacheContext.ConfigurationPath, LOCKFILE,
      FCacheContext.ModulesPath, PublicationRequest,
      BUILD_CACHE_OPERATION_TEST_PROGRAM, AUnits);
  end;

  { The cache fingerprint taken when this job started no longer matches,
    so its compile read inputs that moved, even if they have moved back and
    the run check no longer sees it. }
  procedure VoidForMovedInputs;
  var
    Changed: string;
  begin
    Changed := ChangedRunInput(PublicationRequest);
    if Changed = '' then
      Changed := 'an input of ' + RelativeSource + ' changed while it '
        + 'compiled';
    VoidRun(AIndex, Changed);
  end;

  function PrepareRetry: Boolean;
  begin
    FreeAndNil(CompilerProcess);
    if IsCancelled then
    begin
      CompleteJob(AIndex, tjsCancelled);
      Exit(False);
    end;
    PrepareCompiler;
    { The retry probes the driver again. Recheck its identity, translated
      arguments and current files before producing anything under the lease. }
    Result := CaptureFingerprint = CacheFingerprint;
    if not Result then VoidForMovedInputs;
  end;

  function ReacquireWorkerLease: Boolean;
  begin
    Result := False;
    while not Assigned(ALease) do
    begin
      if IsCancelled then Exit;
      ALease := AcquireLease(AIndex);
    end;
    Result := True;
  end;

  procedure StageCachedResult;
  begin
    ArtifactStaged := FCacheContext.Cache.Materialize(CacheFingerprint,
      ArtifactSetPath, ExtractFileDir(Binary) + '/cache-tmp', CachedResult,
      CacheReason);
  end;

  procedure DiscardStagedResult;
  begin
    if not ArtifactStaged then Exit;
    SysUtils.DeleteFile(ArtifactSetPath);
    ArtifactStaged := False;
  end;

  { Points the restored map at this staging and leaves the compiler's own
    artifacts in BuildResult. A set without usable link files is a miss. }
  function TakeLinkFiles: Boolean;
  var
    All: TLWPTArtifactArray;
    i, Kept: Integer;
  begin
    All := BuildResult.Artifacts;
    BuildResult.Artifacts := nil;
    try
      RelocateLinkFiles(LinkStaging);
      Result := True;
    except
      on E: Exception do
      begin
        Result := False;
        CacheReason := 'link-files-invalid';
        for i := 0 to High(All) do SysUtils.DeleteFile(All[i].Path);
      end;
    end;
    if not Result then Exit;
    Kept := 0;
    SetLength(BuildResult.Artifacts, Length(All));
    for i := 0 to High(All) do
      if not IsLinkArtifact(All[i]) then
      begin
        BuildResult.Artifacts[Kept] := All[i];
        Inc(Kept);
      end;
    SetLength(BuildResult.Artifacts, Kept);
  end;

  { What the cached form of this program holds. }
  function StoredArtifacts: TLWPTArtifactArray;
  var
    LinkFiles: TLWPTArtifactArray;
    i, Start: Integer;
  begin
    Result := Copy(BuildResult.Artifacts, 0, Length(BuildResult.Artifacts));
    if not KeepLinkFiles then Exit;
    LinkFiles := CollectLinkFiles(LinkStaging);
    Start := Length(Result);
    SetLength(Result, Start + Length(LinkFiles));
    for i := 0 to High(LinkFiles) do Result[Start + i] := LinkFiles[i];
  end;

  function AcceptCachedResult(const ADiagnostic: string): Boolean;
  var
    i: Integer;
  begin
    Result := False;
    try
      if CachedResult.ArtifactKind <> TEST_ARTIFACT_SET_KIND then
      begin
        CacheReason := 'result-kind-mismatch';
        Exit;
      end;
      BuildResult := DefaultBuildResult;
      BuildResult.Success := True;
      if not MaterializeTestArtifactSet(ArtifactSetPath,
        ExtractFileDir(Binary), BuildResult.Artifacts, CacheReason) then Exit;
      if KeepLinkFiles and not TakeLinkFiles then Exit;
    finally
      DiscardStagedResult;
    end;
    try
      ValidateBuildResult(BuildResult);
      ValidateReportedArtifacts(FCompilerDriver.CompilerID, BuildRequest,
        BuildResult);
    except
      for i := 0 to High(BuildResult.Artifacts) do
        SysUtils.DeleteFile(BuildResult.Artifacts[i].Path);
      raise;
    end;
    CacheDiagnostic := ADiagnostic + ': ' + CacheFingerprint + LineEnding;
    Result := True;
  end;
begin
  ProducerLease := nil;
  UnitRun := nil;
  ArtifactStaged := False;
  ReleasingWorkerForWait := False;
  CompilerProcess := nil;
  RelativeSource := TestRelativePath(FProjectRoot, FJobs[AIndex].Source);
  KeepLinkFiles := False;
  for Hook in FPostBuild do
    if Hook.LinkFiles and RunsOnProgram(Hook, RelativeSource) then
      KeepLinkFiles := True;
  CompilerArguments := Copy(FCompilerArguments, 0, Length(FCompilerArguments));
  try
  try
    if KeepLinkFiles then
      AppendStrings(CompilerArguments, FCompilerDriver.LinkMapArguments);
    PublicationRequest := Default(TLWPTBuildPublicationRequest);
    PrepareCompiler;
  except
    { A staging path over the compiler's budget fails this one test with
      the explanatory message instead of aborting the whole scheduler. }
    on E: Exception do
    begin
      FreeAndNil(CompilerProcess);
      { Preparation reads the search directories, so a changed input
        explains its failure, whatever it raised. Otherwise a staging-path
        budget error fails this one test, and anything else stays a
        scheduler error. }
      if VoidIfInputsChanged(AIndex, PublicationRequest) then
      begin
        SetJobOutput(AIndex, True, E.Message);
        Exit;
      end;
      if not (E is ELWPTError) then raise;
      SetJobOutput(AIndex, True, E.Message);
      FailJob(AIndex, tjsCompileFailed, 1, E.Message);
      Exit;
    end;
  end;

  LinkStaging := Default(TLWPTLinkStaging);
  LinkStaging.ProjectRoot := FProjectRoot;
  LinkStaging.StagingRoot := ExtractFileDir(Binary);
  LinkStaging.ExecutableDirectory := BuildRequest.Outputs.ExecutableDirectory;
  LinkStaging.ObjectDirectory := BuildRequest.Outputs.ObjectDirectory;
  ArtifactSetPath := ExtractFileDir(Binary) + '/cache-tmp/artifact-set';
  PublicationRequest.ManifestContentHash :=
    FCacheContext.ManifestContentHash;
  PublicationRequest.PublicOutput := 'test-programs/' + RelativeSource;
  PublicationRequest.PrerequisiteOutputs := FCacheContext.PreTestOutputs;
  PublicationRequest.CompilerImplicitInputs :=
    Copy(FCacheContext.CompilerImplicitInputs, 0,
      Length(FCacheContext.CompilerImplicitInputs));
  SetLength(PublicationRequest.Environment, 1);
  PublicationRequest.Environment[0] := PROJECT_NAME + '_FPC_UNIT_PATHS='
    + GetEnvironmentVariable(PROJECT_NAME + '_FPC_UNIT_PATHS');
  { A result with link files is stored in another form than one without. }
  if KeepLinkFiles then
    AppendStrings(PublicationRequest.Environment,
      [LINKED_ARTIFACT_SET_KIND + '=1']);
  PublicationRequest.WorkspacePaths :=
    Copy(FCacheContext.WorkspacePaths, 0,
      Length(FCacheContext.WorkspacePaths));
  PublicationRequest.ExcludedPaths :=
    Copy(FCacheContext.ExcludedPaths, 0,
      Length(FCacheContext.ExcludedPaths));
  if not FCacheContext.UseCache then
    CacheDiagnostic := 'cache bypass: disabled' + LineEnding
  else if not Assigned(FCacheContext.Cache) then
    CacheDiagnostic := 'cache bypass: unavailable' + LineEnding
  else
  begin
    try
      if FCompilerDriver is TLWPTFPCCompilerDriver then
        CacheFingerprint := CaptureFingerprint(@UnitInputs)
      else CacheFingerprint := CaptureFingerprint;
      {$IFDEF INSTALL_TESTING}
      { Replay a miss at the current key or, if the source has since
        changed, at the key captured before the edit. The lease, second
        lookup and input check all run normally. }
      InitialMiss := TestSeamValue('MISS_INITIAL_TEST_RESULT');
      if InitialMiss <> '1' then
        InitialMiss := CanonicalBuildCacheDigest(InitialMiss);
      if InitialMiss <> '' then
      begin
        if InitialMiss <> '1' then CacheFingerprint := InitialMiss;
        CacheReason := 'no-result';
      end
      else
      {$ENDIF}
        StageCachedResult;
      if ArtifactStaged and AcceptCachedResult('cache hit') then
      begin
        CompilerProcess.Free;
        CompilerProcess := nil;
      end
      else
      begin
        CacheDiagnostic := CacheMissDiagnostic(CacheReason) + ': '
          + CacheFingerprint + LineEnding;
        ProducerLease := FCacheContext.Cache.TryAcquireProducer(
          CacheFingerprint, 'test program "' + RelativeSource + '"');
        WaitedForProducer := not Assigned(ProducerLease);
        if WaitedForProducer then
        begin
          ReleasingWorkerForWait := True;
          ALease.Release;
          ReleasingWorkerForWait := False;
          FreeAndNil(ALease);
          WaitStartedAt := GetTickCount64;
          LastProgressAt := WaitStartedAt;
          WriteLn('cache wait: test program "', RelativeSource, '" ',
            CacheFingerprint);
          repeat
            if IsCancelled then
            begin
              CompilerProcess.Free;
              CompleteJob(AIndex, tjsCancelled);
              Exit;
            end;
            Sleep(PRODUCER_LEASE_POLL_MILLISECONDS);
            StageCachedResult;
            if ArtifactStaged then
            begin
              if not ReacquireWorkerLease then
              begin
                CompilerProcess.Free;
                CompleteJob(AIndex, tjsCancelled);
                Exit;
              end;
              if CaptureFingerprint <> CacheFingerprint then
              begin
                CompilerProcess.Free;
                VoidForMovedInputs;
                Exit;
              end;
              if AcceptCachedResult('cache wait hit') then
              begin
                CompilerProcess.Free;
                CompilerProcess := nil;
                Break;
              end;
            end;
            ProducerLease := FCacheContext.Cache.TryAcquireProducer(
              CacheFingerprint, 'test program "' + RelativeSource + '"');
            if Assigned(ProducerLease) then Break;
            WaitNow := GetTickCount64;
            if WaitNow - LastProgressAt >=
               PRODUCER_LEASE_PROGRESS_MILLISECONDS then
            begin
              if FCacheContext.Cache.ProducerSnapshot(CacheFingerprint,
                   ProducerSnapshot) then
                WriteLn('cache wait: ', ProducerSnapshot.Description,
                  ' (owner ', ProducerSnapshot.ProcessId, ', ',
                  WaitNow - WaitStartedAt, 'ms)')
              else
                WriteLn('cache wait: test program "', RelativeSource, '" (',
                  WaitNow - WaitStartedAt, 'ms)');
              LastProgressAt := WaitNow;
            end;
          until False;
        end;
        { A producer can finish between the first miss and our very first
          attempt at the lease. Check again under the guard in both cases. }
        if Assigned(ProducerLease) then
        begin
          if not ReacquireWorkerLease then
          begin
            CompilerProcess.Free;
            FreeAndNil(ProducerLease);
            CompleteJob(AIndex, tjsCancelled);
            Exit;
          end;
          StageCachedResult;
          { Revalidate after a wait and before using a late result. A cold
            miss with no contention needs no extra input scan. }
          if (WaitedForProducer or ArtifactStaged)
            and (CaptureFingerprint <> CacheFingerprint) then
          begin
            CompilerProcess.Free;
            FreeAndNil(ProducerLease);
            VoidForMovedInputs;
            Exit;
          end;
          if ArtifactStaged and AcceptCachedResult('cache takeover hit') then
          begin
            FreeAndNil(CompilerProcess);
            FreeAndNil(ProducerLease);
          end;
        end;
      end;
    except
      on E: Exception do
      begin
        if ReleasingWorkerForWait then raise;
        FreeAndNil(ProducerLease);
        if not ReacquireWorkerLease then
        begin
          CompilerProcess.Free;
          CompleteJob(AIndex, tjsCancelled);
          Exit;
        end;
        if FVerbose and (E is ELWPTUnboundedCompilerInputs) then
          CacheDiagnostic := 'cache bypass: unavailable ('
            + BoundedSingleLine(E.Message, MaximumReasonsLength) + ')' + LineEnding
        else CacheDiagnostic := CacheUnavailableDiagnostic(E.ClassName,
          E.Message) + LineEnding;
      end;
    end;
  end;

  if not Assigned(CompilerProcess) then
    SetJobOutput(AIndex, True, CacheDiagnostic)
  else
  try
    try
      if not Assigned(ProducerLease) then UnitInputs := Default(TLWPTUnitInputs);
      UnitRun := TLWPTUnitRun.Create(FCacheContext.Cache, UnitInputs, PublicationRequest,
        BuildRequest.Outputs.UnitDirectory, Binary, FUnitPool, FRunConfigurationPath,
        FCacheContext.ConfigurationPath);
      RecordTime(AIndex, tpUnits, UnitRun.GroupWaitMilliseconds);
      repeat
        if IsCancelled then
        begin
          CompleteJob(AIndex, tjsCancelled);
          Exit;
        end;
        if UnitRun.Trace then CompilerProcess.Parameters.Insert(
          CompilerProcess.Parameters.Count - 1, UnitTraceOption);
        try
          Code := RunProcess(AIndex, tpCompiler, CompilerProcess,
            CompilerInput.StandardInput,
            FCompilerDriver.SeparateStandardError,
            FCompilerDriver.CompilationTimeoutMilliseconds,
            'compiler "' + FCompilerDriver.CompilerID + '" compile',
            StandardOutput, StandardError);
        except
          on ELWPTStandardOutputLimit do
          begin
            if not UnitRun.Trace then raise;
            UnitRun.TraceOverflow;
            if not PrepareRetry then Exit;
            Continue;
          end;
        end;
        FJobs[AIndex].ProcessResult := Code;
        FJobs[AIndex].HasProcessResult := True;
        UnitRun.Observe(StandardOutput);
        { A failing test prints its whole log, also without --verbose. }
        Details := '';
        if FVerbose then Details := UnitRun.Details;
        Output := CacheDiagnostic + UnitRun.Diagnostic + Details
          + FCompilerDriver.DisplayOutput(StandardOutput, StandardError);
        SetJobOutput(AIndex, True, Output);
        { A cancelled compiler has no result to interpret or retry. }
        if IsCancelled then
        begin
          CompleteJob(AIndex, tjsCancelled);
          Exit;
        end;
        BuildResult := FCompilerDriver.NormalizeExecutionResult(BuildRequest, Code,
          StandardOutput, StandardError);
        if not UnitRun.Retry(BuildResult) then Break;
        if not PrepareRetry then Exit;
      until False;
    finally
      CompilerProcess.Free;
    end;
    ValidateReportedArtifacts(FCompilerDriver.CompilerID, BuildRequest,
      BuildResult);
  except
    on E: ELWPTProcessStartError do
    begin
      FreeAndNil(ProducerLease);
      StartFailureReason := 'start failed: ' + SysErrorMessage(E.ErrorCode);
      SetJobOutput(AIndex, True,
        StartFailureReason + ' (' + E.Executable + ')' + LineEnding);
      if IsCancelled then CompleteJob(AIndex, tjsCancelled)
      else if not VoidIfInputsChanged(AIndex, PublicationRequest) then
        FailJob(AIndex, tjsCompileFailed, 1, StartFailureReason);
      Exit;
    end;
    on E: ELWPTError do
    begin
      FreeAndNil(ProducerLease);
      SetJobOutput(AIndex, True, E.Message);
      if IsCancelled then CompleteJob(AIndex, tjsCancelled)
      else if not VoidIfInputsChanged(AIndex, PublicationRequest) then
        FailJob(AIndex, tjsCompileFailed, 1, E.Message);
      Exit;
    end;
  end;
  if IsCancelled then
  begin
    FreeAndNil(ProducerLease);
    CompleteJob(AIndex, tjsCancelled);
    Exit;
  end;
  { The executable now exists, compiled or reused, and nothing has run it.
    A compile that failed on a half-edited file is void, not a failure. }
  if VoidIfInputsChanged(AIndex, PublicationRequest) then
  begin
    FreeAndNil(ProducerLease);
    Exit;
  end;
  if not BuildResult.Success then
  begin
    FreeAndNil(ProducerLease);
    FailJob(AIndex, tjsCompileFailed, Code,
      BuildResultErrorMessage(BuildResult));
    Exit;
  end;

  if Assigned(ProducerLease) then
  begin
    try
      if CaptureFingerprint <> CacheFingerprint then
      begin
        SetJobOutput(AIndex, True, Output
          + 'cache store skipped: inputs changed during compilation'
          + LineEnding);
        { This program's inputs moved while it compiled, so its executable
          may mix states even if they have moved back since the check. }
        VoidForMovedInputs;
        FreeAndNil(ProducerLease);
        Exit;
      end
      else
      begin
        Details := '';
        UnitRun.PublishUnits(FCacheContext.Cache, Output, Details);
        if FVerbose then Output := Output + Details;
        WriteTestArtifactSet(ExtractFileDir(Binary), ArtifactSetPath,
          StoredArtifacts);
        if FCacheContext.Cache.Store(CacheFingerprint, ArtifactSetPath,
          TEST_ARTIFACT_SET_KIND, BuildArtifactUnixMode(ArtifactSetPath)) then
          SetJobOutput(AIndex, True, Output + 'cache stored: '
            + CacheFingerprint + LineEnding)
        else
          SetJobOutput(AIndex, True, Output
            + 'cache store skipped: shared cache budget cannot admit '
            + 'the complete result' + LineEnding);
        SysUtils.DeleteFile(ArtifactSetPath);
      end;
    except
      on E: Exception do
      begin
        SysUtils.DeleteFile(ArtifactSetPath);
        SetJobOutput(AIndex, True, Output
          + 'cache store skipped: unavailable' + LineEnding);
      end;
    end;
    FreeAndNil(ProducerLease);
  end;
  FreeAndNil(UnitRun);

  FJobs[AIndex].HasProcessResult := False;
  SetJobStage(AIndex, tjsRunning, Binary);
  if IsCancelled then
  begin
    CompleteJob(AIndex, tjsCancelled);
    Exit;
  end;
  LinkMap := '';
  if KeepLinkFiles then
    try
      LinkMap := RequireLinkMap(LinkStaging);
    except
      on E: ELWPTError do
      begin
        FailJob(AIndex, tjsRunFailed, 1, E.Message);
        Exit;
      end;
    end;
  for Hook in FPostBuild do
  begin
    if not RunsOnProgram(Hook, RelativeSource) then Continue;
    if not RunPostBuild(AIndex, Hook, Binary, RelativeSource, LinkStaging,
      LinkMap, ALease) then Exit;
    { A lease can be delegated once, and the command had it. }
    ALease.Release;
    FreeAndNil(ALease);
    if not ReacquireWorkerLease then
    begin
      CompleteJob(AIndex, tjsCancelled);
      Exit;
    end;
  end;
  try
    TemporaryDirectory := CreateTestTemporaryDirectory(FTemporaryParent);
  except
    on E: ELWPTError do
    begin
      FailJob(AIndex, tjsRunFailed, 1, E.Message);
      Exit;
    end;
  end;
  CleanupFailure := '';
  Leftovers := '';
  TimeoutReason := '';
  TestProcess := TProcess.Create(nil);
  try
    TestProcess.Executable := Binary;
    CopyCurrentEnvironment(TestProcess.Environment);
    AppendWorkerLeaseEnvironment(TestProcess.Environment, ALease);
    for Variable in TEMPORARY_DIRECTORY_VARIABLES do
      SetChildEnvironmentEntry(TestProcess.Environment, Variable,
        TemporaryDirectory);
    if FInventory or (FExpectedInventory <> nil) then
    begin
      if FInventory then InventoryMode := TEST_INVENTORY_MODE_ONLY
      else InventoryMode := TEST_INVENTORY_MODE_REPORT;
      SetChildEnvironmentEntry(TestProcess.Environment,
        TEST_INVENTORY_ENVIRONMENT, InventoryMode);
      SetChildEnvironmentEntry(TestProcess.Environment,
        TEST_INVENTORY_EXECUTABLE_ENVIRONMENT, Binary);
    end;
    StartFailureReason := '';
    StartFailureLog := '';
    try
      Code := RunProcess(AIndex, tpExecution, TestProcess, '', False,
        QWord(FTimeoutSeconds) * 1000, 'test executable', Output,
        StandardError);
      FJobs[AIndex].ProcessResult := Code;
      FJobs[AIndex].HasProcessResult := True;
    except
      on E: ELWPTProcessStartError do
      begin
        StartFailureReason := 'start failed: ' + SysErrorMessage(E.ErrorCode);
        StartFailureLog := StartFailureReason + ' (' + Binary + ')'
          + LineEnding;
      end;
      { The runner has ended the program's process tree. When it could not,
        it raises another error, which is a worker error here. }
      on E: ELWPTProcessRunnerTimeout do
      begin
        TimeoutReason := Format('timed out after %d s', [FTimeoutSeconds]);
        Output := Output + LineEnding + E.Message + LineEnding;
      end;
      on E: Exception do
      begin
        try
          ALease.CancelPendingDelegation;
        except
          { Preserve the process failure already unwinding this worker. Session
            teardown remains the bounded fallback for a failed cancellation. }
        end;
        CleanupFailure := RemoveTestTemporaryDirectory(TemporaryDirectory);
        if CleanupFailure <> '' then
        begin
          CleanupFailure := E.Message + '; temporary directory "'
            + TemporaryDirectory + '" is left: ' + CleanupFailure;
          TemporaryDirectory := '';
          raise ELWPTProcessRunnerError.Create(CleanupFailure);
        end;
        raise;
      end;
    end;
    { A child normally consumes the one-shot token during startup. If it never
      does, return the still-pending grant before this live scheduler asks for
      another worker. On a normal process return, cancellation failure remains
      a worker error so a live session cannot strand its remaining queue. }
    ALease.CancelPendingDelegation;
    if FFailOnLeftovers and not FInventory then
      Leftovers := TestLeftovers(TemporaryDirectory);
  finally
    TestProcess.Free;
    if TemporaryDirectory <> '' then
      CleanupFailure := RemoveTestTemporaryDirectory(TemporaryDirectory);
  end;
  if CleanupFailure <> '' then
  begin
    CleanupFailure := 'could not remove temporary directory "'
      + TemporaryDirectory + '": ' + CleanupFailure + LineEnding;
    Output := Output + LineEnding + CleanupFailure;
    StartFailureLog := StartFailureLog + CleanupFailure;
  end;
  if StartFailureReason <> '' then
  begin
    SetJobOutput(AIndex, False, StartFailureLog);
    if IsCancelled then CompleteJob(AIndex, tjsCancelled)
    else FailJob(AIndex, tjsRunFailed, 1, StartFailureReason);
    Exit;
  end;
  SetJobOutput(AIndex, False, Output);
  if TimeoutReason <> '' then
  begin
    if IsCancelled then CompleteJob(AIndex, tjsCancelled)
    else FailJob(AIndex, tjsTimedOut, 1, TimeoutReason);
    Exit;
  end;
  if Code = 0 then
  begin
    if ParseInventoryOutput(Output, InventorySuites, InventoryCases) then
      SetInventoryCounts(AIndex, InventorySuites, InventoryCases)
    else if FInventory or (FExpectedInventory <> nil) then
    begin
      FailJob(AIndex, tjsRunFailed, 1,
        'test executable did not emit one valid inventory record');
      Exit;
    end;
  end;
  if IsCancelled then
    CompleteJob(AIndex, tjsCancelled)
  else if (Code = 0) and (Leftovers <> '') then
    FailJob(AIndex, tjsRunFailed, 1,
      'left in its temporary directory: ' + Leftovers)
  else if Code = 0 then
    CompleteJob(AIndex, tjsPassed)
  else
    FailJob(AIndex, tjsRunFailed, Code);
  finally
    { A cancellation or changed input can reject a late hit before
      AcceptCachedResult consumes its temporary copy. }
    DiscardStagedResult;
    UnitRun.Free;
    FreeAndNil(ProducerLease);
  end;
end;

function TestDisplayPath(const AProjectRoot, ASource: string): string;
begin
  Result := ExtractRelativePath(
    IncludeTrailingPathDelimiter(AProjectRoot), ASource);
end;

function IsTerminalTestStatus(const AStatus: TLWPTTestJobStatus): Boolean; inline;
begin
  Result := AStatus in [tjsPassed, tjsCompileFailed, tjsRunFailed,
    tjsCancelled, tjsWorkerError, tjsVoided, tjsTimedOut];
end;

function TTestScheduler.AllJobsTerminal: Boolean;
var
  i: Integer;
begin
  Result := False;
  EnterCriticalSection(FCriticalSection);
  try
    for i := 0 to High(FJobs) do
      if not IsTerminalTestStatus(FJobs[i].Status) then Exit;
    Result := True;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

function TTestScheduler.NextProgressEvent(
  out AEvent: TTestProgressEvent): Boolean;
var
  i: Integer;
begin
  AEvent := Default(TTestProgressEvent);
  EnterCriticalSection(FCriticalSection);
  try
    for i := 0 to High(FJobs) do
      if (FJobs[i].StartedAt <> 0)
         and not FStartedReported[i] then
      begin
        FStartedReported[i] := True;
        AEvent.Kind := tpkStart;
        AEvent.Source := FJobs[i].Source;
        AEvent.StartedAt := FJobs[i].StartedAt;
        Exit(True);
      end;
    for i := 0 to High(FJobs) do
      if IsTerminalTestStatus(FJobs[i].Status)
         { Cancellation can report a worker error before the process returns.
           Take the timing snapshot after it has recorded its final phase. }
         and (not FShowTimings or (FJobs[i].ActiveProcessRunner = nil))
         and not FTerminalReported[i] then
      begin
        FTerminalReported[i] := True;
        AEvent.Kind := tpkTerminal;
        AEvent.Source := FJobs[i].Source;
        AEvent.CompileOutput := FJobs[i].CompileOutput;
        AEvent.RunOutput := FJobs[i].RunOutput;
        AEvent.ErrorMessage := FJobs[i].ErrorMessage;
        AEvent.ExitCode := FJobs[i].ExitCode;
        AEvent.HasProcessResult := FJobs[i].HasProcessResult;
        AEvent.Status := FJobs[i].Status;
        AEvent.StartedAt := FJobs[i].StartedAt;
        AEvent.Times := FJobs[i].Times;
        AEvent.RunVoided := FVoidedInput <> '';
        Exit(True);
      end;
    Result := False;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

procedure TTestScheduler.PrintProgressEvent(
  const AEvent: TTestProgressEvent);
var
  CancelReason, Detail, LogOutput, LogReference: string;
  JobEvent: TLWPTJobEvent;
  JobState: TLWPTJobState;
begin
  if AEvent.RunVoided then CancelReason := 'run void: inputs changed'
  else if WatchCancelled then CancelReason := 'watch cycle cancelled'
  else CancelReason := 'bail threshold reached';
  LogReference := FSession.JobLogReference(
    ObservabilityTestIdentityNamespace + AEvent.Source);
  if AEvent.Kind = tpkStart then
  begin
    JobEvent := TLWPTJobEvent.Create(
      ObservabilityTestIdentityNamespace + AEvent.Source,
      FSession.SessionID, ojsStarted, 0, 0, '', LogReference);
    try
      FReporter.ReportJob(JobEvent, '', '', FVerbose, AEvent.StartedAt);
    finally
      JobEvent.Free;
    end;
    Exit;
  end;
  if (AEvent.Status = tjsCancelled) and (AEvent.StartedAt = 0) then
  begin
    JobEvent := TLWPTJobEvent.Create(
      ObservabilityTestIdentityNamespace + AEvent.Source,
      FSession.SessionID, ojsSkipped, 0, 0,
      CancelReason + ' before start', '');
    try
      FReporter.ReportJob(JobEvent, '', '', FVerbose);
    finally
      JobEvent.Free;
    end;
    Exit;
  end;
  LogOutput := AEvent.CompileOutput + AEvent.RunOutput;
  case AEvent.Status of
    tjsPassed:
      begin
        JobState := ojsPassed;
        Detail := '';
      end;
    tjsCompileFailed:
      begin
        JobState := ojsFailed;
        Detail := 'compile exit ' + IntToStr(AEvent.ExitCode);
      end;
    tjsRunFailed, tjsTimedOut:
      begin
        JobState := ojsFailed;
        if AEvent.ErrorMessage <> '' then
          Detail := AEvent.ErrorMessage
        else
          Detail := 'exit ' + IntToStr(AEvent.ExitCode);
      end;
    tjsCancelled:
      begin
        JobState := ojsSkipped;
        Detail := CancelReason;
      end;
    tjsWorkerError:
      begin
        JobState := ojsFailed;
        Detail := 'scheduler error';
      end;
    tjsVoided:
      begin
        JobState := ojsFailed;
        Detail := 'inputs changed';
      end;
  end;
  JobEvent := TLWPTJobEvent.Create(
    ObservabilityTestIdentityNamespace + AEvent.Source,
    FSession.SessionID, JobState, TimingMilliseconds - AEvent.StartedAt,
    AEvent.ExitCode, Detail, LogReference);
  try
    FReporter.ReportJob(JobEvent, LogOutput, AEvent.ErrorMessage, FVerbose);
    if FShowTimings then
    begin
      WriteLn('TIMING test worker_ms=', AEvent.Times[tpWorker],
        ' unit_wait_ms=', AEvent.Times[tpUnits],
        ' compiler_ms=', AEvent.Times[tpCompiler],
        ' execute_ms=', AEvent.Times[tpExecution],
        ' elapsed_ms=', JobEvent.ElapsedMilliseconds, ' ',
        TestDisplayPath(FProjectRoot, AEvent.Source));
      Flush(Output);
    end;
  finally
    JobEvent.Free;
  end;
end;

function TTestScheduler.EffectiveWorkerCount: Integer;
begin
  Result := FWorkers.Count;
end;

procedure TTestScheduler.Run;
var
  i, Started: Integer;
  Event: TTestProgressEvent;
  InvocationStartedAt, NowTick: QWord;
  HeartbeatEvent: TLWPTHeartbeatEvent;
begin
  CaptureRunInputs;
  InvocationStartedAt := TimingMilliseconds;
  FReporter.StartHeartbeatClock(InvocationStartedAt, InvocationStartedAt);
  Started := 0;
  try
    while Started < FWorkers.Count do
    begin
      TTestWorker(FWorkers[Started]).Start;
      Inc(Started);
    end;
  except
    { A worker that failed to start must not leave its started siblings
      running the queue unobserved: cancel and join them first. }
    EnterCriticalSection(FCriticalSection);
    try
      CancelPendingAndActiveLocked;
    finally
      LeaveCriticalSection(FCriticalSection);
    end;
    for i := 0 to Started - 1 do TTestWorker(FWorkers[i]).WaitFor;
    raise;
  end;
  try
    repeat
      if WatchCancelled then
      begin
        EnterCriticalSection(FCriticalSection);
        try
          if not FCancelled then CancelPendingAndActiveLocked;
        finally
          LeaveCriticalSection(FCriticalSection);
        end;
        Break;
      end;
      while NextProgressEvent(Event) do
        if not FInventory then PrintProgressEvent(Event);
      if AllJobsTerminal then Break;
      NowTick := TimingMilliseconds;
      if (not FInventory) and FReporter.HeartbeatDue(NowTick) then
      begin
        HeartbeatEvent := TLWPTHeartbeatEvent.Create('test',
          FSession.SessionID, NowTick - InvocationStartedAt);
        try
          FReporter.ReportHeartbeat(HeartbeatEvent);
        finally
          HeartbeatEvent.Free;
        end;
      end;
      Sleep(10);
    until False;
  except
    EnterCriticalSection(FCriticalSection);
    try
      CancelPendingAndActiveLocked;
    finally
      LeaveCriticalSection(FCriticalSection);
    end;
    for i := 0 to FWorkers.Count - 1 do TTestWorker(FWorkers[i]).WaitFor;
    raise;
  end;
  for i := 0 to FWorkers.Count - 1 do TTestWorker(FWorkers[i]).WaitFor;
  while NextProgressEvent(Event) do
    if not FInventory then PrintProgressEvent(Event);
end;

procedure TTestScheduler.PrintResults(const AProjectRoot: string;
  out APassed, AFailed, ACompileFailed, ACancelled, AVoided: Integer);
var
  i: Integer;
  CancelReason, DisplayPath: string;
begin
  APassed := 0;
  AFailed := 0;
  ACompileFailed := 0;
  ACancelled := 0;
  AVoided := 0;
  if FVoidedInput <> '' then CancelReason := 'run void: inputs changed'
  else if WatchCancelled then CancelReason := 'watch cycle cancelled'
  else CancelReason := 'bail threshold reached';
  for i := 0 to High(FJobs) do
  begin
    DisplayPath := ExtractRelativePath(
      IncludeTrailingPathDelimiter(AProjectRoot), FJobs[i].Source);
    Write('  ', DisplayPath, ' ... ');
    case FJobs[i].Status of
      tjsPassed:
        begin
          WriteLn('pass');
          Inc(APassed);
        end;
      tjsCompileFailed:
        begin
          WriteLn('COMPILE FAILED');
          Inc(ACompileFailed);
        end;
      tjsRunFailed, tjsTimedOut:
        begin
          if FJobs[i].ErrorMessage <> '' then
            WriteLn('FAIL (', FJobs[i].ErrorMessage, ')')
          else
            WriteLn('FAIL (exit ', FJobs[i].ExitCode, ')');
          Inc(AFailed);
        end;
      tjsCancelled:
        begin
          WriteLn('cancelled (', CancelReason, ')');
          Inc(ACancelled);
        end;
      tjsWorkerError:
        begin
          WriteLn('ERROR (', FJobs[i].ErrorMessage, ')');
          Inc(AFailed);
        end;
      tjsVoided:
        begin
          WriteLn('VOID (', FJobs[i].ErrorMessage, ')');
          Inc(AVoided);
        end;
    else
      begin
        WriteLn('cancelled');
        Inc(ACancelled);
      end;
    end;
  end;
end;

{ The last ten non-blank lines of a job's captured output, in order, one
  indented terminal-safe line each, so a child's control sequences cannot
  rewrite the diagnostic. }
function TestOutputTail(const AOutput: string): string;
const
  MaximumLines = 10;
  MaximumLineLength = 200;
var
  Kept, i: Integer;
  Lines: TStringList;
begin
  Result := '';
  Kept := 0;
  Lines := TStringList.Create;
  try
    Lines.Text := AOutput;
    for i := Lines.Count - 1 downto 0 do
    begin
      if Kept = MaximumLines then Break;
      if Trim(Lines[i]) = '' then Continue;
      Result := LineEnding + '    '
        + BoundedSingleLine(Lines[i], MaximumLineLength) + Result;
      Inc(Kept);
    end;
  finally
    Lines.Free;
  end;
end;

{ Why a job produced no inventory record. A program that exits nonzero has no
  scheduler message of its own, so the reason is its exit code plus the tail
  of what it printed. }
function TestJobFailureReason(const AJob: TTestJob): string;
var
  Output, Tail: string;
begin
  Output := AJob.RunOutput;
  case AJob.Status of
    tjsCompileFailed:
      begin
        Result := 'compilation failed';
        if AJob.ErrorMessage <> '' then
          { Its further lines, what a linker wrote, are in the output too. }
          Result := Result + ': ' + Copy(AJob.ErrorMessage, 1,
            Pos(LineEnding, AJob.ErrorMessage + LineEnding) - 1);
        Output := AJob.CompileOutput;
      end;
    tjsRunFailed, tjsTimedOut:
      if AJob.ErrorMessage <> '' then Result := AJob.ErrorMessage
      else
        Result := 'test executable exited with code '
          + IntToStr(AJob.ExitCode);
    tjsCancelled:
      Result := 'cancelled before its inventory record was read';
    tjsWorkerError, tjsVoided:
      Result := AJob.ErrorMessage;
  else
    Result := 'did not complete';
  end;
  if Result = '' then Result := 'unknown failure';
  Tail := TestOutputTail(Output);
  if Tail <> '' then Result := Result + '; last output lines:' + Tail;
end;

function TTestScheduler.InventoryJSON(const AProjectRoot: string): string;
var
  i: Integer;
  DisplayPath, Separator: string;
begin
  Result := '{"schema":"' + PROGRAM_NAME
    + '.test-inventory","version":2,"platform":{"os":'
    + JSONString(Platform.GetBuildOS) + ',"architecture":'
    + JSONString(Platform.GetBuildArch) + '},"programs":[';
  Separator := '';
  for i := 0 to High(FJobs) do
  begin
    DisplayPath := TestRelativePath(AProjectRoot, FJobs[i].Source);
    if FJobs[i].Status <> tjsPassed then
      raise ELWPTError.CreateFmt(
        'test inventory failed for "%s": %s',
        [DisplayPath, TestJobFailureReason(FJobs[i])]);
    Result := Result + Separator + '{"path":' + JSONString(DisplayPath)
      + ',"suites":' + IntToStr(FJobs[i].InventorySuites)
      + ',"cases":' + IntToStr(FJobs[i].InventoryCases) + '}';
    Separator := ',';
  end;
  Result := Result + ']}';
end;

{ Called after all workers have joined, before inventory validation or
  teardown can fail. Keep only scheduler data, never captured child output. }
procedure TTestScheduler.CaptureResults(const AReport: TLWPTTestReport);
var
  i: Integer;
  Log: string;
begin
  AReport.VoidedInput := FVoidedInput;
  if FInternalError <> '' then AReport.ErrorPhase := PhaseScheduler;
  for i := 0 to High(FJobs) do
  begin
    Log := '';
    if FJobs[i].StartedAt <> 0 then
      Log := FSession.JobLogReference(
        ObservabilityTestIdentityNamespace + FJobs[i].Source);
    AReport.RecordJob(i, Log, FJobs[i].Status, FJobs[i].HasProcessResult,
      FJobs[i].ProcessResult);
  end;
end;

procedure TTestScheduler.ValidateInventory(const AProjectRoot: string);
var
  ExpectedPaths, SeenPaths: TStringList;
  Architecture, DisplayPath, OSName: string;
  ExpectedCases, ExpectedSuites, i: Integer;
begin
  if FExpectedInventory = nil then Exit;
  OSName := Platform.GetBuildOS;
  Architecture := Platform.GetBuildArch;
  FExpectedInventory.ValidatePlatform(OSName, Architecture);
  ExpectedPaths := TStringList.Create;
  SeenPaths := TStringList.Create;
  try
    SeenPaths.CaseSensitive := True;
    for i := 0 to High(FJobs) do
    begin
      DisplayPath := TestRelativePath(AProjectRoot, FJobs[i].Source);
      SeenPaths.Add(DisplayPath);
      if not FExpectedInventory.Resolve(DisplayPath, OSName, Architecture,
        ExpectedSuites, ExpectedCases) then
        raise ELWPTError.CreateFmt(
          'test inventory is stale: add "%s" for platform %s/%s',
          [DisplayPath, OSName, Architecture]);
      if FJobs[i].Status = tjsPassed then
      begin
        if (FJobs[i].InventorySuites <> ExpectedSuites)
           or (FJobs[i].InventoryCases <> ExpectedCases) then
          raise ELWPTError.CreateFmt(
            'test inventory is stale for "%s" on %s/%s: expected %d '
            + 'suites/%d cases, got %d suites/%d cases; update %s',
            [DisplayPath, OSName, Architecture, ExpectedSuites,
             ExpectedCases, FJobs[i].InventorySuites,
             FJobs[i].InventoryCases, TEST_INVENTORY_PATH]);
      end;
    end;
    if FCompleteDiscovery then
    begin
      FExpectedInventory.Paths(ExpectedPaths);
      for i := 0 to ExpectedPaths.Count - 1 do
        if SeenPaths.IndexOf(ExpectedPaths[i]) < 0 then
          raise ELWPTError.CreateFmt(
            'test inventory is stale: "%s" is not a discovered test program',
            [ExpectedPaths[i]]);
    end;
  finally
    SeenPaths.Free;
    ExpectedPaths.Free;
  end;
end;

{ Test sources become session staging keys the same way build entries do.
  Distinct sources sharing one key would silently share compiler staging —
  the interference the private-session design exists to rule out — so the
  scheduler refuses the run before any worker starts, mirroring the build
  path's FindArtefactDirCollision. }
function FindTestStagingKeyCollision(const ATests: TStringList;
  out AFirst, ASecond: string): Boolean;
var
  i, j: Integer;
begin
  for i := 0 to ATests.Count - 1 do
    for j := i + 1 to ATests.Count - 1 do
      if SameText(BuildSessionPathKey(ATests[i]),
                  BuildSessionPathKey(ATests[j])) then
      begin
        AFirst := ATests[i];
        ASecond := ATests[j];
        Exit(True);
      end;
  Result := False;
end;

function NeutralProjectPath(const AProjectRoot, APath: string): string;
begin
  if PathContains(AProjectRoot, APath) then
    Result := CanonicalPathGlob(ExtractRelativePath(
      IncludeTrailingPathDelimiter(AProjectRoot), ExpandFileName(APath)))
  else
    Result := APath;
end;

{ The summary's void clause; empty for a run whose inputs held still, so
  its summary line keeps the established format. }
function RunVoidSummary(const AVoided: Integer;
  const AVoidedInput: string): string;
begin
  if AVoidedInput = '' then Exit('');
  Result := ', ' + IntToStr(AVoided) + ' void; run void: compiler inputs '
    + 'changed after it started (' + AVoidedInput + ')';
end;

function CanWalkUnitRoot(const AProjectRoot, AUnitRoot: string;
  const AIgnore: TLWPTGitIgnore): Boolean;
var
  Current, Parent, Repository: string;
begin
  { The project walk already covers descendants. For a sibling root,
    check each directory below the common ancestor, even when a unit
    declaration points directly inside an excluded directory. }
  if PathContains(AProjectRoot, AUnitRoot) then Exit(False);
  Current := ExcludeTrailingPathDelimiter(AUnitRoot);
  while (Current <> '') and not PathContains(Current, AProjectRoot) do
  begin
    if TestDiscoveryExcludesDirectory(ExtractFileName(Current)) then Exit(False);
    Parent := ExtractFileDir(Current);
    if Parent = Current then Break;
    Current := Parent;
  end;
  { A separately checked-out sibling can be a declared source. Stop at
    a repository inside our worktree before consulting its ignore files. }
  Result := not AIgnore.FindNestedRepository(AUnitRoot, Repository)
    and not AIgnore.IsIgnored(AUnitRoot, True);
end;

function TestDiscoveryRoots(const AManifest: TManifest; const AProjectRoot: string;
  const AIgnore: TLWPTGitIgnore): TStringArray;
var
  Count, I: Integer;
  UnitRoot: string;
begin
  Result := nil;
  SetLength(Result, Length(AManifest.Units));
  Count := 0;
  for I := 0 to High(AManifest.Units) do
  begin
    UnitRoot := ResolveProjectPath(AProjectRoot, AManifest.Units[I]);
    if not CanWalkUnitRoot(AProjectRoot, UnitRoot, AIgnore) then Continue;
    Result[Count] := UnitRoot;
    Inc(Count);
  end;
  SetLength(Result, Count);
end;

procedure ChooseTests(const AManifest: TManifest; const AProjectRoot: string;
  const ASelectors: TStrings; const ADiscovered, ATests: TStringList);
var
  Ignore: TLWPTGitIgnore;
  UnitRoot: string;
  i: Integer;
begin
  Ignore := TLWPTGitIgnore.Create(AProjectRoot);
  try
    { One project walk enforces every ancestor's exclusions. Starting a
      second walk inside build/ or an ignored parent would bypass them.
      A declared sibling unit directory still needs its own walk. }
    ADiscovered.CaseSensitive := True;
    CollectTestFiles(AProjectRoot, ADiscovered, Ignore);
    for UnitRoot in TestDiscoveryRoots(AManifest, AProjectRoot, Ignore) do
      CollectTestFiles(UnitRoot, ADiscovered, Ignore);
    ADiscovered.CustomSort(@TreeHashPathCompare);
    for i := ADiscovered.Count - 1 downto 1 do
      if ADiscovered[i] = ADiscovered[i - 1] then ADiscovered.Delete(i);
    SelectTestFiles(AProjectRoot, ADiscovered, ASelectors, ATests, Ignore);
  finally
    Ignore.Free;
  end;
end;

function TestUnitPaths(const AManifest: TManifest): TStringArray;
const
  TESTS_SUPPORT_DIR = 'tests/support';
var
  N: Integer;
begin
  N := Length(AManifest.Units);
  Result := Copy(AManifest.Units, 0, N);
  SetLength(Result, N + 1);
  Result[N] := ResolveModulesDir(AManifest);
  if DirectoryExists(TESTS_SUPPORT_DIR) then
  begin
    SetLength(Result, N + 2);
    Result[N + 1] := TESTS_SUPPORT_DIR;
  end;
end;

{ Discovery on Windows needs the exact entry names until both ignore
  and selection rules have run. Convert only the selected paths back to
  the runner's native code page before any compiler or worker starts.
  A report and a plain run must select the very same programs. }
procedure ChooseRunnableTests(const AManifest: TManifest; const AProjectRoot: string;
  const ASelectors: TStrings; const ADiscovered, ATests: TStringList);
{$IFDEF MSWINDOWS}
var
  AnsiPage, FilePage, RTLPage: TSystemCodePage;
  WideRoot: UnicodeString;
  Units, Selectors, Selected: array of UnicodeString;
  DiscoveryManifest: TManifest;
  Choices: TStringList;
  i: Integer;
  NativeName: string;
begin
  WideRoot := UnicodeString(AProjectRoot);
  SetLength(Units, Length(AManifest.Units));
  for i := 0 to High(Units) do Units[i] := UnicodeString(AManifest.Units[i]);
  if Assigned(ASelectors) then
  begin
    SetLength(Selectors, ASelectors.Count);
    for i := 0 to High(Selectors) do Selectors[i] := UnicodeString(ASelectors[i]);
  end;
  AnsiPage := DefaultSystemCodePage;
  FilePage := DefaultFileSystemCodePage;
  RTLPage := DefaultRTLFileSystemCodePage;
  Choices := TStringList.Create;
  LockWatchEncoding;
  try
    SetMultiByteConversionCodePage(CP_UTF8);
    SetMultiByteFileSystemCodePage(CP_UTF8);
    SetMultiByteRTLFileSystemCodePage(CP_UTF8);
    DiscoveryManifest := Default(TManifest);
    SetLength(DiscoveryManifest.Units, Length(Units));
    for i := 0 to High(Units) do DiscoveryManifest.Units[i] := string(Units[i]);
    for i := 0 to High(Selectors) do Choices.Add(string(Selectors[i]));
    ChooseTests(DiscoveryManifest, string(WideRoot), Choices, ADiscovered, ATests);
    SetLength(Selected, ATests.Count);
    for i := 0 to ATests.Count - 1 do Selected[i] := UnicodeString(ATests[i]);
  finally
    SetMultiByteRTLFileSystemCodePage(RTLPage);
    SetMultiByteFileSystemCodePage(FilePage);
    SetMultiByteConversionCodePage(AnsiPage);
    UnlockWatchEncoding;
    Choices.Free;
  end;
  for i := 0 to High(Selected) do
  begin
    NativeName := string(Selected[i]);
    if UnicodeString(NativeName) <> Selected[i] then
      raise ELWPTError.Create('selected test path cannot be represented by the current code page: '
        + EscapeUTF16Name(Selected[i]));
    ATests[i] := NativeName;
  end;
end;
{$ELSE}
begin
  ChooseTests(AManifest, AProjectRoot, ASelectors, ADiscovered, ATests);
end;
{$ENDIF}

function WriteTestList(const AManifestPath: string;
  const ASelectors: TStrings; const AJSON: Boolean): Integer;
var
  Man: TManifest;
  ProjectRoot: string;
  DiscoveredTests, Tests: TStringList;
  i: Integer;
begin
  Man := LoadManifest(AManifestPath);
  ProjectRoot := ExtractFileDir(ExpandFileName(AManifestPath));
  DiscoveredTests := TStringList.Create;
  Tests := nil;
  try
    Tests := TStringList.Create;
    ChooseTests(Man, ProjectRoot, ASelectors, DiscoveredTests, Tests);
    RequirePostBuildPrograms(Man.TestPostBuild, ProjectRoot,
      DiscoveredTests);
    for i := 0 to Tests.Count - 1 do
      Tests[i] := TestRelativePath(ProjectRoot, Tests[i]);
    ShowTestSelection(Man, DiscoveredTests.Count, Tests, AJSON);
    Result := 0;
  finally
    Tests.Free;
    DiscoveredTests.Free;
  end;
end;

function ListTests(const AManifestPath: string;
  const ASelectors: TStrings; const AJSON: Boolean): Integer;
var
  Query: TLWPTQueryEncoding;
  ManifestPath: UnicodeString;
  Selectors: TStrings;
begin
  Query := TLWPTQueryEncoding.Create;
  try
    ManifestPath := UnicodeString(AManifestPath);
    Selectors := Query.Arguments(ASelectors);
    Query.Enter;
    Result := WriteTestList(string(ManifestPath), Selectors, AJSON);
  finally
    Query.Free;
  end;
end;

function CmdTest(const AManifestPath: string;
  const AJobs, ABail: Integer; const AVerbose, AInventory: Boolean;
  const ASelectors: TStrings; const AUseCache: Boolean): Integer;
begin
  Result := CmdTest(AManifestPath, AJobs, ABail, AVerbose,
    AInventory, ASelectors, nil, AUseCache);
end;

function RunTests(const AManifestPath: string;
  const AJobs, ABail: Integer; const AVerbose, AInventory: Boolean;
  const ASelectors: TStrings;
  const ACompilerHost: TLWPTCompilerHost; const AUseCache: Boolean;
  const AReport: TLWPTTestReport; const APriorities: TStrings;
  const ARelease: Boolean): Integer;
var
  Man: TManifest;
  DiscoveredTests, Tests: TStringList;
  UnitPaths: TStringArray;
  ModulesRoot, ProjectRoot, CollisionFirst, CollisionSecond,
    InventoryPath, ManifestContentHash, TemporaryWarning,
    VoidedInput: string;
  i, n, Passed, Failed, CompileFailed, Cancelled, Voided,
    EffectiveBail: Integer;
  Session: TLWPTBuildSession;
  Scheduler: TTestScheduler;
  ExpectedInventory: TLWPTTestInventory;
  CompilerSelection: TLWPTCompilerSelection;
  CompilerDriver: TLWPTCompilerDriver;
  TestTarget: TLWPTTarget;
  StartedAt: QWord;
  Cache: TLWPTBuildCache;
  CacheContext: TLWPTTestCacheContext;

  procedure FinishTests(ASuccess: Boolean; const ADetail: string);
  var
    WarningIndex: Integer;
  begin
    AReport.Phase := PhasePosttest;
    if not AInventory and not WatchCancelled then
      RunHooks('posttest', Man.PostTest, ProjectRoot, ResolveTmpDir(Man),
        Session.SessionRoot, BuildHookContext(BuildModeName(ARelease), TestTarget));
    AReport.Phase := PhaseCleanup;
    Session.Finish(ASuccess, ADetail);
    for WarningIndex := 0 to Session.CleanupWarnings.Count - 1 do
      WriteLn(ErrOutput, PROGRAM_NAME, ' test: warning: ',
        Session.CleanupWarnings[WarningIndex]);
  end;

begin
  StartedAt := TimingMilliseconds;
  Passed := 0;
  Failed := 0;
  CompileFailed := 0;
  Cancelled := 0;
  Voided := 0;
  VoidedInput := '';
  CompilerSelection := nil;
  DiscoveredTests := nil;
  Tests := nil;
  Cache := nil;
  CacheContext := Default(TLWPTTestCacheContext);
  CacheContext.UseCache := AUseCache;
  CacheContext.Release := ARelease;
  try
    try
      Result := 1;
      AReport.Phase := PhaseManifest;
      Man := LoadManifestSnapshot(AManifestPath, ManifestContentHash,
        AReport.ProtectState);
      if ABail < 0 then EffectiveBail := Man.TestBail
      else EffectiveBail := ABail;
      ProjectRoot := ExtractFileDir(ExpandFileName(AManifestPath));
      InventoryPath := IncludeTrailingPathDelimiter(ProjectRoot)
        + TEST_INVENTORY_PATH;
      if not FileExists(InventoryPath) then InventoryPath := '';

      { Freeze discovery and selection before pretest. A hook may prepare
        inputs for the selected programs, but cannot add programs to this
        invocation after the user-visible scope has been resolved. }
      DiscoveredTests := TStringList.Create;
      Tests := TStringList.Create;
      AReport.Phase := PhaseSelection;
      ChooseRunnableTests(Man, ProjectRoot, ASelectors, DiscoveredTests, Tests);
      RequirePostBuildPrograms(Man.TestPostBuild, ProjectRoot,
        DiscoveredTests);
      if AReport.Enabled then
      begin
        AReport.Select(Tests.Count);
        for i := 0 to Tests.Count - 1 do
          AReport.Prepare(i, TestRelativePath(ProjectRoot, Tests[i]));
      end;
      AReport.Phase := PhaseSetup;
      CompilerSelection := TLWPTCompilerSelection.Create(Man, ProjectRoot,
        ACompilerHost);
      CompilerDriver := CompilerSelection.DriverFor('');
      Session := TLWPTBuildSession.Create(ProjectRoot,
        ResolveBuildSessionsRoot(ProjectRoot, ResolveSessionsDir(Man),
          GetCurrentDir));
      try
        CompilerDriver.SessionRoot := Session.SessionRoot;
        AReport.Session := Session.SessionID;
        if not AInventory then
          CompilerDriver.ProbeLogger := Session.WriteCompilerProbeLog;
        { The compile completes the configured target the same way, so an
          environment that selects a foreign one stops here. }
        TestTarget := CompilerDriver.CreateBuildRequest('', '').Target;
        if not TestTargetIsHost(TestTarget) then
          raise ELWPTError.CreateFmt(
            'generic test runner requires a host artifact; selected compiler '
            + 'target is "%s/%s" but host is "%s/%s"',
            [TestTarget.OS, TestTarget.Architecture, Platform.GetBuildOS,
             Platform.GetBuildArch]);
        if not AInventory then
        begin
          WriteLn('test session: ', Session.SessionID, ' (',
            Session.SessionReference, ')');
          AReport.Phase := PhasePretest;
          RunHooks('pretest', Man.PreTest, ProjectRoot, ResolveTmpDir(Man),
            Session.SessionRoot, BuildHookContext(BuildModeName(ARelease), TestTarget));
          AReport.Phase := PhaseSetup;
          if Length(Man.PreTest) > 0 then RefreshWatchInputs(CacheContext.UseCache);
        end;

    ModulesRoot := ResolveModulesDir(Man);
    UnitPaths := TestUnitPaths(Man);

      if Tests.Count = 0 then
      begin
        if InventoryPath <> '' then
        begin
          AReport.Phase := PhaseInventory;
          ExpectedInventory := TLWPTTestInventory.Create(InventoryPath);
          try
            ExpectedInventory.ValidatePlatform(Platform.GetBuildOS,
              Platform.GetBuildArch);
            ExpectedInventory.ValidateEmptyDiscovery;
          finally
            ExpectedInventory.Free;
          end;
        end;
        if AInventory then
          WriteLn('{"schema":"' + PROGRAM_NAME
            + '.test-inventory","version":2,"platform":{"os":'
            + JSONString(Platform.GetBuildOS) + ',"architecture":'
            + JSONString(Platform.GetBuildArch) + '},"programs":[]}')
        else
          WriteLn('no *.Test.pas files found');
        Result := 0;
        FinishTests(True, '');
        Exit;
      end;

      if FindTestStagingKeyCollision(Tests, CollisionFirst,
        CollisionSecond) then
      begin
        WriteLn(ErrOutput, PROGRAM_NAME, ' test: test sources "',
          CollisionFirst, '" and "', CollisionSecond,
          '" map to the same session staging key ',
          BuildSessionPathKey(CollisionFirst), ' — rename one');
        Result := 1;
        Inc(Failed);
        AReport.ErrorPhase := PhaseStaging;
        FinishTests(False, 'test staging key collision');
        Exit;
      end;

      CacheContext.ManifestPath := ExpandFileName(AManifestPath);
      CacheContext.ManifestContentHash := ManifestContentHash;
      CacheContext.ConfigurationPath := ResolveCfgFile(Man);
      CacheContext.ModulesPath := ModulesRoot;
      AppendHookOutputs(Man.PreTest, CacheContext.PreTestOutputs);
      if Length(Man.BuildEntries) > 0 then
        AddDeclaredOutputs(Man, CompilerSelection, '',
          CompilerDriver.DefaultArtifactOS(TestTarget), CacheContext.ExcludedPaths);
      n := Length(CacheContext.ExcludedPaths);
      SetLength(CacheContext.ExcludedPaths, n + 1);
      CacheContext.ExcludedPaths[n] := Session.SessionsRoot;
      { A declared output at the project root is published by builds, not
        read by compiles, so neither the cache fingerprint nor the run's
        input check treats it as an implicit input. }
      CacheContext.CompilerImplicitInputs := ProjectRootCompilerInputs(
        ProjectRoot, CacheContext.ExcludedPaths);
      SetLength(CacheContext.WorkspacePaths, Length(Man.Workspaces));
      for i := 0 to High(Man.Workspaces) do
        CacheContext.WorkspacePaths[i] := NeutralProjectPath(ProjectRoot,
          Man.Workspaces[i].Path);
      if CacheContext.UseCache then
        try
          Cache := TLWPTBuildCache.CreateDefault;
        except
          { ADR-0036: an unavailable cache, an untrusted root included,
            is a warning and an uncached run, never a failure. }
          on E: Exception do
          begin
            Cache := nil;
            WriteLn(ErrOutput, 'warning: shared build cache is unavailable: ',
              E.Message, '; compiling tests without it');
          end;
        end;
      CacheContext.Cache := Cache;

      if not AInventory then
      begin
        if (ASelectors <> nil) and (ASelectors.Count > 0) then
          WriteLn('selected ', Tests.Count, ' of ', DiscoveredTests.Count,
            ' discovered test file(s)')
        else
          WriteLn('discovered ', Tests.Count, ' test file(s)');
      end;
      AReport.Phase := PhaseScheduler;
      Scheduler := TTestScheduler.Create(Tests, UnitPaths,
        Man.TestFlags, Session.ProgramJobsRoot('tests'), AJobs, EffectiveBail,
        Session,
        ProjectRoot, AVerbose, AInventory,
        (ASelectors = nil) or (ASelectors.Count = 0), InventoryPath,
        CompilerDriver, CacheContext);
      try
        Scheduler.Prioritize(APriorities);
        Scheduler.PostBuild := Man.TestPostBuild;
        Scheduler.Target := TestTarget;
        Scheduler.TimeoutSeconds := Man.TestTimeoutSeconds;
        Scheduler.FailOnLeftovers := Man.TestFailOnLeftovers;
        Scheduler.TemporaryParent := TestTemporaryParent(
          Session.SessionRoot, TemporaryWarning);
        if TemporaryWarning <> '' then
          WriteLn(ErrOutput, 'warning: ', TemporaryWarning);
        MarkWatchReady;
        if not AInventory then
        begin
          WriteLn('test mode: ', BuildModeName(ARelease));
          WriteLn('effective workers: ', Scheduler.EffectiveWorkerCount);
        end;
        try
          Scheduler.Run;
        except
          { Run has joined the workers. Keep completed jobs without
            replacing the original scheduler error if a log is unavailable. }
          if AReport.Enabled then
          try
            Scheduler.CaptureResults(AReport);
          except
            on E: Exception do
              WriteLn(ErrOutput, PROGRAM_NAME, ' test: cannot capture results: ',
                E.Message);
          end;
          raise;
        end;
        if AReport.Enabled then Scheduler.CaptureResults(AReport);
        VoidedInput := Scheduler.VoidedInput;
        if VoidedInput <> '' then
          WriteLn(ErrOutput, PROGRAM_NAME, ' test: compiler inputs changed ',
            'after this test run started (', VoidedInput, '); its results ',
            'are void; rerun ', PROGRAM_NAME, ' test');
        AReport.Phase := PhaseInventory;
        if not WatchCancelled then Scheduler.ValidateInventory(ProjectRoot);
        AReport.Phase := PhaseResults;
        if AInventory then
        begin
          WriteLn(Scheduler.InventoryJSON(ProjectRoot));
          Passed := Tests.Count;
        end
        else
          Scheduler.PrintResults(ProjectRoot, Passed, Failed, CompileFailed,
            Cancelled, Voided);
        if Scheduler.InternalError <> '' then
          WriteLn(ErrOutput, PROGRAM_NAME, ' test: scheduler error: ',
            Scheduler.InternalError);
      finally
        Scheduler.Free;
      end;

      if (Failed = 0) and (CompileFailed = 0) and (Cancelled = 0)
         and (Voided = 0) and (VoidedInput = '') and not WatchCancelled then
        Result := 0
      else
        Result := 1;
      FinishTests(Result = 0, IntToStr(Failed) + ' failed, '
        + IntToStr(CompileFailed) + ' did not compile, '
        + IntToStr(Cancelled) + ' cancelled' + RunVoidSummary(Voided,
          VoidedInput));
      finally
        Session.Free;
      end;
    except
      on E: Exception do
      begin
        if not WatchCancelled then Inc(Failed);
        raise;
      end;
    end;
  finally
    Tests.Free;
    DiscoveredTests.Free;
    Cache.Free;
    CompilerSelection.Free;
    if not AInventory then
      WriteLn('summary: ', Passed, ' passed, ', Failed, ' failed, ',
        CompileFailed, ' did not compile, ', Cancelled, ' cancelled',
        RunVoidSummary(Voided, VoidedInput), '; elapsed ',
        FormatElapsedMilliseconds(TimingMilliseconds - StartedAt));
  end;
end;

function RunTestsWithReport(const AManifestPath: string;
  const AJobs, ABail: Integer; const AVerbose, AInventory: Boolean;
  const ASelectors: TStrings; const ACompilerHost: TLWPTCompilerHost;
  const AUseCache: Boolean; const AReport: TLWPTTestReport;
  const APriorities: TStrings; const ARelease: Boolean): Integer;
begin
  try
    Result := RunTests(AManifestPath, AJobs, ABail, AVerbose, AInventory,
      ASelectors, ACompilerHost, AUseCache, AReport, APriorities, ARelease);
  except
    on E: Exception do
    begin
      if E is ELWPTTestInventoryError then AReport.Phase := PhaseInventory;
      AReport.PublishError;
      raise;
    end;
  end;
  AReport.Publish(Result);
end;

function CmdTest(const AManifestPath: string;
  const AJobs, ABail: Integer; const AVerbose, AInventory: Boolean;
  const ASelectors: TStrings;
  const ACompilerHost: TLWPTCompilerHost; const AUseCache: Boolean;
  const AReportPath: string; const APriorities: TStrings;
  const ARelease: Boolean): Integer;
var
  Report: TLWPTTestReport;
begin
  Report := TLWPTTestReport.Create(AReportPath);
  try
    Result := RunTestsWithReport(AManifestPath, AJobs, ABail, AVerbose, AInventory,
      ASelectors, ACompilerHost, AUseCache, Report, APriorities, ARelease);
  finally
    Report.Free;
  end;
end;

end.

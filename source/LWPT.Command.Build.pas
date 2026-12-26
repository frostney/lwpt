{ LWPT.Command.Build — build subcommand entrypoint. }
unit LWPT.Command.Build;

{$I Shared.inc}
{$J-}
{$modeswitch nestedcomments+}

interface

uses
  Classes,
  Process,
  SysUtils,

  LWPT.BuildRequest,
  LWPT.BuildSession,
  LWPT.CompilerDriver,
  LWPT.CompilerRegistry,
  LWPT.Core,
  LWPT.Manifest,
  LWPT.ProcessRunner,
  LWPT.ProcessTree;

type
  TLWPTBooleanArray = array of Boolean;

  { Public so the cross-platform cancellation/reaping contract can be tested
    directly without launching a full build scheduler. }
  TLWPTCompilerProcess = class
  private
    FExecutable: string;
    FWorkingDirectory: string;
    FSessionRoot: string;
    FRunner: TLWPTDuplexProcessRunner;
    FCancelled: Boolean;
    FCriticalSection: TRTLCriticalSection;
  public
    constructor Create(const AExecutable: string = '';
      const AWorkingDirectory: string = ''; const ASessionRoot: string = '');
    destructor Destroy; override;
    function Run(const AArgs: LWPT.Core.TStringArray;
      out AOutput: string): Integer; overload;
    function Run(const AArgs: LWPT.Core.TStringArray;
      const AStandardInput: string; const ASeparateStandardError: Boolean;
      out AStandardOutput, AStandardError: string): Integer; overload;
    function Run(const AArgs: LWPT.Core.TStringArray;
      const AStandardInput: string; const ASeparateStandardError: Boolean;
      const ATimeoutMilliseconds: QWord; const AOperationName: string;
      out AStandardOutput, AStandardError: string): Integer; overload;
    procedure BeginCancel(const ADescendantDeadline,
      AAcknowledgementDeadline: QWord);
    procedure Cancel;
    procedure CompleteCancel;
    function IsCancelled: Boolean;
  end;

{ Write the manifest's [version] include under the project's build-
  coordination lock. Exposed for the concurrency regression test. }
procedure GenerateVersionInclude(const AProjectRoot: string;
  const AMan: TManifest; const AReport: Boolean = True);

function CmdBuild(const AManifestPath: string;
  const AEntryNames: array of string; const ARelease, AClean: Boolean;
  const AJobs: Integer): Integer; overload;
function CmdBuild(const AManifestPath: string;
  const AEntryNames: array of string; const ARelease, AClean: Boolean;
  const AJobs: Integer; const AVerbose: Boolean): Integer; overload;
function CmdBuild(const AManifestPath: string;
  const AEntryNames: array of string; const ARelease, AClean: Boolean;
  const AJobs: Integer; const AVerbose: Boolean;
  const ACompilerHost: TLWPTCompilerHost): Integer; overload;
function CmdBuild(const AManifestPath: string;
  const AEntryNames: array of string; const ARelease, AClean: Boolean;
  const AJobs: Integer; const AVerbose, AUseCache: Boolean;
  const ACompilerHost: TLWPTCompilerHost): Integer; overload;
function CmdBuild(const AManifestPath: string;
  const AEntryNames: array of string; const ARelease, AClean: Boolean;
  const AJobs: Integer; const AVerbose, AUseCache: Boolean;
  const ACompilerHost: TLWPTCompilerHost; const ARun: Boolean;
  const AArguments: array of string; const AForwardedTail: UnicodeString): Integer; overload;

function ListBuild(const AManifestPath: string;
  const AEntryNames: array of string; const AJSON: Boolean): Integer;

function FindBuildEntryIndex(const AEntries: array of TLWPTBuildEntry;
  const AName: string): Integer;
{ False when a build that names no entries has nothing to build. }
function HasDefaultBuildEntry(const AManifest: TManifest): Boolean;
function ChooseBuild(const AManifestPath: string; const AManifest: TManifest;
  const AEntryNames: array of string; var ASelected: TLWPTBooleanArray): Integer;
function ConfigureBuildInputs(var ARequest: TLWPTBuildRequest;
  const AMan: TManifest; const T: TLWPTBuildEntry;
  const ADriver: TLWPTCompilerDriver): TLWPTProjectSearchState;

implementation

uses
  LWPT.Analysis.Pascal,
  LWPT.BuildCache,
  LWPT.BuildOutput,
  LWPT.Command.Common,
  LWPT.Command.Selection,
  LWPT.CompilerDriver.FPC,
  LWPT.LinkFiles,
  LWPT.Observability,
  LWPT.ProducerLease,
  LWPT.ProgressReporter,
  LWPT.TestArtifactSet,
  LWPT.ToolProcess,
  LWPT.UnitCache,
  LWPT.UnitView,
  LWPT.WatchState,
  LWPT.WorkerBudget,
  Platform;

type
  TLWPTEntryPlan = record
    Request: TLWPTBuildRequest;
    Outputs: TStringArray;
  end;

  TLWPTCompiledEntry = record
    Name: string;
    CandidateBin: string;
    OutBin: string;
    Fingerprint: string;
    CacheFingerprint: string;
    CacheSnapshot: string;
    UnitCandidate: TLWPTUnitCandidate;
    CacheDiagnostic: string;
    CacheUnixMode: Integer;
    { The kind CacheSnapshot is stored as. }
    CacheKind: string;
    { Set for an entry whose hooks ask for link files (ADR-0077). }
    LinkMap: string;
    ProducerLease: TLWPTProducerLease;
    ProjectRoot: string;
    CfgPath: string;
    ModulesPath: string;
    Request: TLWPTBuildPublicationRequest;
    PostBuild: THookArray;
  end;

  TLWPTCompiledEntryArray = array of TLWPTCompiledEntry;

  TLWPTBuildJob = class(TThread)
  private
    FManifestPath: string;
    FManifest: TManifest;
    FManifestContentHash: string;
    FEntry: TLWPTBuildEntry;
    FPlan: TLWPTEntryPlan;
    FRelease: Boolean;
    FClean: Boolean;
    FSession: TLWPTBuildSession;
    FWorkerSession: TLWPTWorkerBudgetSession;
    FLease: TLWPTWorkerLease;
    FDriver: TLWPTCompilerDriver;
    FCompiler: TLWPTCompilerProcess;
    FCache: TLWPTBuildCache;
    FUseCache: Boolean;
    FVerbose: Boolean;
    FCompiled: TLWPTCompiledEntry;
    FBuildResult: TLWPTBuildResult;
    FCompilerExitCode: Integer;
    FOutput: string;
    FFailureOutput: string;
    FError: string;
    FCancellationError: string;
    FSucceeded: Boolean;
    FDone: Boolean;
    FDoneCriticalSection: TRTLCriticalSection;
  protected
    procedure Execute; override;
  public
    constructor Create(const AManifestPath: string;
      const AManifest: TManifest; const AManifestContentHash: string;
      const AEntry: TLWPTBuildEntry; const APlan: TLWPTEntryPlan;
      const ARelease, AClean: Boolean;
      const ASession: TLWPTBuildSession;
      const AWorkerSession: TLWPTWorkerBudgetSession;
      const ALease: TLWPTWorkerLease;
      const ADriver: TLWPTCompilerDriver; const ACache: TLWPTBuildCache;
      const AUseCache, AVerbose: Boolean);
    destructor Destroy; override;
    procedure BeginCancel(const ADescendantDeadline,
      AAcknowledgementDeadline: QWord);
    procedure Cancel;
    procedure CompleteCancel;
    function IsDone: Boolean;
    function TakeCompiled: TLWPTCompiledEntry;
    property BuildResult: TLWPTBuildResult read FBuildResult;
    property CompilerExitCode: Integer read FCompilerExitCode;
    property CapturedOutput: string read FOutput;
    property FailureOutput: string read FFailureOutput;
    property CancellationError: string read FCancellationError;
    property ErrorMessage: string read FError;
    property Succeeded: Boolean read FSucceeded;
  end;

  TLWPTBuildEntryState = (besUnselected, besPending, besRunning, besCompiled,
    besSucceeded, besFailed, besBlocked);

  TLWPTBuildEntryStateArray = array of TLWPTBuildEntryState;
  TLWPTBuildJobArray = array of TLWPTBuildJob;
  TLWPTBuildResultArray = array of TLWPTBuildResult;
  TLWPTStringArray = array of string;

constructor TLWPTCompilerProcess.Create(const AExecutable,
  AWorkingDirectory: string; const ASessionRoot: string);
begin
  inherited Create;
  FExecutable := AExecutable;
  FWorkingDirectory := AWorkingDirectory;
  FSessionRoot := ASessionRoot;
  FRunner := nil;
  FCancelled := False;
  InitCriticalSection(FCriticalSection);
end;

destructor TLWPTCompilerProcess.Destroy;
begin
  try
    Cancel;
  except
    { Destructors cannot surface cancellation errors safely. The scheduler's
      explicit Cancel path records them before ownership reaches this point. }
  end;
  DoneCriticalSection(FCriticalSection);
  inherited Destroy;
end;

{ Each worker owns one compiler process tree. Output is drained while the
  direct process runs and retained by the worker so the scheduler can replay
  it in manifest order. Cancel terminates the whole tree; Run always waits
  before clearing FProcess, so both platforms reap the direct process before
  the worker ends. }
function TLWPTCompilerProcess.Run(const AArgs: LWPT.Core.TStringArray;
  out AOutput: string): Integer;
var
  StandardError: string;
begin
  Result := Run(AArgs, '', False, AOutput, StandardError);
end;

function TLWPTCompilerProcess.Run(const AArgs: LWPT.Core.TStringArray;
  const AStandardInput: string; const ASeparateStandardError: Boolean;
  out AStandardOutput, AStandardError: string): Integer;
begin
  Result := Run(AArgs, AStandardInput, ASeparateStandardError, 0,
    'compiler process', AStandardOutput, AStandardError);
end;

function TLWPTCompilerProcess.Run(const AArgs: LWPT.Core.TStringArray;
  const AStandardInput: string; const ASeparateStandardError: Boolean;
  const ATimeoutMilliseconds: QWord; const AOperationName: string;
  out AStandardOutput, AStandardError: string): Integer;
var
  P: TLWPTToolProcess;
  Runner: TLWPTDuplexProcessRunner;
  Options: TLWPTProcessRunOptions;
  ArgumentIndex: Integer;
begin
  AStandardOutput := '';
  AStandardError := '';
  P := TLWPTToolProcess.Create(nil);
  P.SessionRoot := FSessionRoot;
  Runner := nil;
  try
    if FExecutable <> '' then
      P.Executable := FExecutable
    else
      P.Executable := FPCExecutable;
    if FWorkingDirectory <> '' then
      P.CurrentDirectory := FWorkingDirectory;
    for ArgumentIndex := 0 to High(AArgs) do
      P.Parameters.Add(AArgs[ArgumentIndex]);
    Options := DefaultProcessRunOptions(AOperationName);
    Options.SeparateStandardError := ASeparateStandardError;
    Options.TimeoutMilliseconds := ATimeoutMilliseconds;
    Runner := TLWPTDuplexProcessRunner.Create(P);
    EnterCriticalSection(FCriticalSection);
    try
      if FCancelled then
        raise ELWPTError.Create('compiler process cancelled');
      FRunner := Runner;
      try
        Runner.Start(Options);
      except
        FRunner := nil;
        raise;
      end;
    finally
      LeaveCriticalSection(FCriticalSection);
    end;
    Result := Runner.Communicate(AStandardInput, Options,
      AStandardOutput, AStandardError);
    EnterCriticalSection(FCriticalSection);
    try
      if FCancelled then Result := 1;
    finally
      LeaveCriticalSection(FCriticalSection);
    end;
  finally
    EnterCriticalSection(FCriticalSection);
    try
      if FRunner = Runner then FRunner := nil;
    finally
      LeaveCriticalSection(FCriticalSection);
    end;
    Runner.Free;
    P.Free;
  end;
end;

procedure TLWPTCompilerProcess.Cancel;
var
  AcknowledgementDeadline, DescendantDeadline: QWord;
begin
  TLWPTProcessTree.NewTerminationDeadlines(DescendantDeadline,
    AcknowledgementDeadline);
  BeginCancel(DescendantDeadline, AcknowledgementDeadline);
  CompleteCancel;
end;

procedure TLWPTCompilerProcess.BeginCancel(const ADescendantDeadline,
  AAcknowledgementDeadline: QWord);
begin
  EnterCriticalSection(FCriticalSection);
  try
    FCancelled := True;
    if Assigned(FRunner) then FRunner.BeginCancel(ADescendantDeadline,
      AAcknowledgementDeadline);
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

procedure TLWPTCompilerProcess.CompleteCancel;
begin
  EnterCriticalSection(FCriticalSection);
  try
    if Assigned(FRunner) then FRunner.CompleteCancel;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

function TLWPTCompilerProcess.IsCancelled: Boolean;
begin
  EnterCriticalSection(FCriticalSection);
  try
    Result := FCancelled;
  finally
    LeaveCriticalSection(FCriticalSection);
  end;
end;

{ Optional version-baking: write a generated .inc with the manifest version.
  Mirrors build.pas GenerateVersionInclude but path + constant prefix come
  from the [version] manifest section. }

function VersionIncludeHoldsText(const APath, AExpectedText: string): Boolean;
var
  Existing: TStringList;
begin
  Result := False;
  if not FileExists(APath) then Exit;
  Existing := TStringList.Create;
  try
    try
      Existing.LoadFromFile(APath);
      Result := Existing.Text = AExpectedText;
    except
      { Destination may still be held by a compiler; caller retries. }
      Result := False;
    end;
  finally
    Existing.Free;
  end;
end;

procedure GenerateVersionInclude(const AProjectRoot: string;
  const AMan: TManifest; const AReport: Boolean);
const
  ReplaceAttempts = 32;
var
  Lines: TStringList;
  Destination, Pfx, Tmp: string;
  Attempt: Integer;
  Coordination: TObject;
  Published: Boolean;
begin
  if AMan.VersionIncOut = '' then Exit;   { [version] not configured }
  Destination := AMan.VersionIncOut;
  if (Destination[1] <> '/') and (Destination[1] <> '\')
    and not ((Length(Destination) >= 2) and (Destination[2] = ':')) then
    Destination := ExpandFileName(
      IncludeTrailingPathDelimiter(AProjectRoot) + Destination);
  Pfx := AMan.VersionPrefix;
  if Pfx = '' then Pfx := 'BAKED';
  Tmp := '';
  Lines := TStringList.Create;
  try
    if AMan.VersionConstantOnly then
      Lines.Add('{ Auto-generated. Do not hand-edit. }')
    else
    begin
      Lines.Add('// Auto-generated by ' + PROGRAM_NAME
        + ' build — do not edit');
      Lines.Add('const');
    end;
    Lines.Add('  ' + Pfx + '_VERSION = ' + QuotedStr(AMan.Version) + ';');
    if not AMan.VersionConstantOnly then
      Lines.Add('  ' + Pfx + '_BUILD_DATE = '''
        + FormatDateTime('yyyy-mm-dd', Now) + ''';');
    { Two `lwpt build` processes in the same project both write this include
      before compile. Unserialized, their replacements interleave: on Windows
      ReplaceFileW error 1177 leaves one writer's old include at its backup
      name while a peer publishes into the emptied path, and that writer
      cannot restore it and aborts before compiling. The project's build
      coordination lock, which every build's publication already takes while
      it fingerprints its inputs, serializes the write across processes and
      relocated session roots. Nothing is created beside the include before
      the lock is held, so a peer's publication fingerprint never sees our
      staging file, and an include that already holds the expected text is
      left alone, so a peer compiling against it sees no input change. The
      retry covers a compiler that still holds the include open. Dest-exists
      or same version alone is not success: a locked stale include can keep
      yesterday's BUILD_DATE. }
    Published := False;
    Coordination := AcquireBuildCoordinationLock(AProjectRoot);
    try
      Published := VersionIncludeHoldsText(Destination, Lines.Text);
      if not Published then
      begin
        { Stage beside the include so AtomicReplaceFile can replace it in one
          filesystem operation. Shared .lwpt/tmp is both potentially
          cross-device and may be reclaimed by a concurrent repair. }
        Tmp := MakeTmpPath(ExtractFileDir(Destination),
          '.' + ExtractFileName(Destination) + '-version');
        Lines.SaveToFile(Tmp);
        for Attempt := 1 to ReplaceAttempts do
        begin
          if AtomicReplaceFile(Tmp, Destination) then
          begin
            Published := True;
            Break;
          end;
          if VersionIncludeHoldsText(Destination, Lines.Text) then
          begin
            Published := True;
            Break;
          end;
          Sleep(1);
        end;
      end;
    finally
      if (Tmp <> '') and FileExists(Tmp) then SysUtils.DeleteFile(Tmp);
      Coordination.Free;
    end;
    if not Published then
      raise ELWPTError.CreateFmt(
        'could not atomically generate version include "%s"',
        [Destination]);
  finally
    Lines.Free;
  end;
  if AReport then WriteLn('  generated ', AMan.VersionIncOut);
end;

function IsPathReferenceCharacter(AValue: Char): Boolean;
begin
  Result := AValue in ['a'..'z', 'A'..'Z', '0'..'9',
    '_', '-', '.', '/', '\'];
end;

function ReplaceOneOutputReference(const AValue, APublicOutput,
  ACandidateOutput: string): string;
var
  AfterMatch, MatchAt, SearchAt: Integer;
  Prefix, Remaining: string;
begin
  Result := '';
  if (AValue = '') or (APublicOutput = '') then Exit(AValue);
  SearchAt := 1;
  while SearchAt <= Length(AValue) do
  begin
    Remaining := Copy(AValue, SearchAt, MaxInt);
    MatchAt := Pos(APublicOutput, Remaining);
    if MatchAt = 0 then
    begin
      Result := Result + Remaining;
      Exit;
    end;
    Inc(MatchAt, SearchAt - 1);
    AfterMatch := MatchAt + Length(APublicOutput);
    Prefix := Copy(AValue, SearchAt, MatchAt - SearchAt);
    Result := Result + Prefix;
    if ((MatchAt = 1)
        or not IsPathReferenceCharacter(AValue[MatchAt - 1]))
       and ((AfterMatch > Length(AValue))
        or not IsPathReferenceCharacter(AValue[AfterMatch])) then
      Result := Result + ACandidateOutput
    else
      Result := Result + APublicOutput;
    SearchAt := AfterMatch;
  end;
end;

function ReplaceOutputReference(const AValue, APublicOutput,
  ADeclaredOutput, ACandidateOutput: string): string;
{$IFDEF MSWINDOWS}
var
  PublicWithoutExtension: string;
{$ENDIF}
begin
  Result := ReplaceOneOutputReference(
    AValue, APublicOutput, ACandidateOutput);
  { The manifest's own spelling, without the ending or the library name that
    the target adds. }
  if ADeclaredOutput <> APublicOutput then
    Result := ReplaceOneOutputReference(Result, ADeclaredOutput,
      ACandidateOutput);
  {$IFDEF MSWINDOWS}
  if SameText(ExtractFileExt(APublicOutput), '.exe') then
  begin
    PublicWithoutExtension := ChangeFileExt(APublicOutput, '');
    Result := ReplaceOneOutputReference(Result, PublicWithoutExtension,
      ACandidateOutput);
  end;
  {$ENDIF}
end;

function RetargetPostBuildHooks(const AHooks: THookArray;
  const APublicOutput, ADeclaredOutput, ACandidateOutput: string): THookArray;
var
  i, j: Integer;
begin
  SetLength(Result, Length(AHooks));
  for i := 0 to High(AHooks) do
  begin
    Result[i] := AHooks[i];
    Result[i].Runnable.Command := ReplaceOutputReference(
      AHooks[i].Runnable.Command,
      APublicOutput, ADeclaredOutput, ACandidateOutput);
    Result[i].Output := ReplaceOutputReference(AHooks[i].Output,
      APublicOutput, ADeclaredOutput, ACandidateOutput);
    Result[i].SessionPrivateOutput := AHooks[i].SessionPrivateOutput
      or (Result[i].Output <> AHooks[i].Output);
    Result[i].Runnable.Args := Copy(AHooks[i].Runnable.Args, 0,
      Length(AHooks[i].Runnable.Args));
    for j := 0 to High(Result[i].Runnable.Args) do
      Result[i].Runnable.Args[j] := ReplaceOutputReference(
        Result[i].Runnable.Args[j],
        APublicOutput, ADeclaredOutput, ACandidateOutput);
    Result[i].Inputs := Copy(AHooks[i].Inputs, 0, Length(AHooks[i].Inputs));
    for j := 0 to High(Result[i].Inputs) do
      Result[i].Inputs[j] := ReplaceOutputReference(Result[i].Inputs[j],
        APublicOutput, ADeclaredOutput, ACandidateOutput);
  end;
end;

procedure AddHookPublicationInputs(const AHooks: THookArray;
  var ARequest: TLWPTBuildPublicationRequest);
var
  i, j, Count: Integer;

  procedure AddDefinition(const AValue: string);
  begin
    Count := Length(ARequest.HookDefinition);
    SetLength(ARequest.HookDefinition, Count + 1);
    ARequest.HookDefinition[Count] := AValue;
  end;

  procedure AddInput(const AValue: string);
  begin
    if AValue = '' then Exit;
    Count := Length(ARequest.HookInputs);
    SetLength(ARequest.HookInputs, Count + 1);
    ARequest.HookInputs[Count] := AValue;
  end;

begin
  for i := 0 to High(AHooks) do
  begin
    AddDefinition(AHooks[i].Name);
    AddDefinition(AHooks[i].Runnable.Command);
    AddDefinition(AHooks[i].Output);
    if AHooks[i].LinkFiles then AddDefinition('link-files');
    AddInput(AHooks[i].Runnable.Command);
    for j := 0 to High(AHooks[i].Runnable.Args) do
      AddDefinition(AHooks[i].Runnable.Args[j]);
    for j := 0 to High(AHooks[i].Inputs) do
    begin
      AddDefinition(AHooks[i].Inputs[j]);
      AddInput(AHooks[i].Inputs[j]);
    end;
  end;
end;

{ Build-entry names become session job-directory segments. Reject traversal
  and detect collisions before creating a session. }
function BuildEntryJobSegment(const AEntryName: string): string;
var Safe: string;
begin
  Safe := SanitisePathSegment(AEntryName);
  if (Safe = '') or (Safe = '.') or (Safe = '..') then
    raise ELWPTError.CreateFmt(
      'unsafe build entry name "%s"', [AEntryName]);
  Result := BuildSessionPathKey(AEntryName);
end;

function ConfigureBuildInputs(var ARequest: TLWPTBuildRequest;
  const AMan: TManifest; const T: TLWPTBuildEntry;
  const ADriver: TLWPTCompilerDriver): TLWPTProjectSearchState;
begin
  ARequest.Inputs.UnitPaths :=
    Copy(AMan.Units, 0, Length(AMan.Units));
  ARequest.Inputs.IncludePaths :=
    Copy(AMan.Includes, 0, Length(AMan.Includes));
  ARequest.Inputs.ExtraArguments :=
    Copy(T.Flags, 0, Length(T.Flags));
  Result := ConfigureProjectSearch(ARequest, ResolveCfgFile(AMan), ADriver, False);
end;

{ The target the entry will compile for, asked before its prebuild hooks
  run. One of those hooks may still create or replace the compiler, so a
  selection of its own answers: the build's shared driver caches the
  answer it takes afterwards. What nothing can name yet stays empty, and
  the compile reports what is wrong. }
function PreBuildTarget(const AManifest: TManifest;
  const AEntry: TLWPTBuildEntry; const AProjectRoot: string;
  const ASession: TLWPTBuildSession;
  const AHost: TLWPTCompilerHost): TLWPTTarget;
var
  Selection: TLWPTCompilerSelection;
  Driver: TLWPTCompilerDriver;
begin
  if AEntry.HasTarget then Exit(AEntry.Target);
  Result := Default(TLWPTTarget);
  Selection := nil;
  try
    try
      Selection := TLWPTCompilerSelection.Create(AManifest, AProjectRoot,
        AHost);
      Driver := Selection.DriverFor(AEntry.CompilerProfile);
      Driver.SessionRoot := ASession.SessionRoot;
      Driver.ProbeLogger := ASession.WriteCompilerProbeLog;
      Result := Driver.ConfiguredTarget;
      Result := Driver.CreateBuildRequest('', '').Target;
    except
      on E: Exception do;
    end;
  finally
    Selection.Free;
  end;
end;

function PlanBuildEntry(const AManifest: TManifest; const AIndex: Integer;
  const ASelection: TLWPTCompilerSelection; const ADriver: TLWPTCompilerDriver;
  var AKnownOutputs: TStringArray): TLWPTEntryPlan;
var
  Entry: TLWPTBuildEntry;
  DefaultOS: string;
begin
  Entry := AManifest.BuildEntries[AIndex];
  Result.Request := CreateEntryRequest(ADriver, Entry);
  if Entry.HasTarget then DefaultOS := ''
  else DefaultOS := Result.Request.Target.OS;
  AKnownOutputs[AIndex] := Result.Request.Outputs.Artifact;
  { Later workers know the actual output of every earlier job, including
    siblings still compiling. No worker observes a changing exclusion set. }
  Result.Outputs := Copy(AKnownOutputs, 0, Length(AKnownOutputs));
  AddDeclaredOutputs(AManifest, ASelection, Entry.CompilerProfile,
    DefaultOS, Result.Outputs);
end;

procedure AddPrerequisiteOutputs(const AMan: TManifest;
  const AEntry: TLWPTBuildEntry; const ASelectedOutputs: TStringArray;
  var APaths: TStringArray);
var
  DependencyIndex, i: Integer;
begin
  SetLength(APaths, Length(AEntry.Depends));
  for i := 0 to High(AEntry.Depends) do
  begin
    DependencyIndex := FindBuildEntryIndex(AMan.BuildEntries,
      AEntry.Depends[i]);
    if (DependencyIndex < 0) or (ASelectedOutputs[DependencyIndex] = '') then
      raise ELWPTError.Create('missing published prerequisite ' + AEntry.Depends[i]);
    APaths[i] := ASelectedOutputs[DependencyIndex];
  end;
end;

function MatchesWatchHost(const ADriver: TLWPTCompilerDriver;
  const ATarget: TLWPTTarget): Boolean;
var
  Host: TLWPTTarget;
begin
  Host := Default(TLWPTTarget);
  Host.OS := Platform.GetBuildOS;
  Host.Architecture := Platform.GetBuildArch;
  { The trace uses windows/x86 where FPC reports win32/i386.
    Execution under WOW64 is possible but its compiler inputs can differ. }
  if ADriver is TLWPTFPCCompilerDriver then
    Exit(MatchesFPCTarget(Host, ATarget.OS, ATarget.Architecture));
  Result := (ATarget.OS = Host.OS) and (ATarget.Architecture = Host.Architecture);
end;

procedure RequireHostTarget(const ATarget: TLWPTTarget);
begin
  if not TargetRunsOnHost(ATarget, Platform.GetBuildOS, Platform.GetBuildArch)
     or (ATarget.ABI <> '') or (ATarget.Environment <> '') then
    raise ELWPTError.CreateFmt(
      '--run requires a host executable (%s/%s). Selected %s/%s '
      + 'with ABI "%s" and environment "%s".',
      [Platform.GetBuildOS, Platform.GetBuildArch, ATarget.OS,
       ATarget.Architecture, ATarget.ABI, ATarget.Environment]);
end;

procedure CheckConfiguredTarget(const AEntry: TLWPTBuildEntry;
  const ADriver: TLWPTCompilerDriver);
var
  Target: TLWPTTarget;
begin
  if AEntry.HasTarget then RequireHostTarget(AEntry.Target)
  else
  begin
    { Check only declared dimensions. The eventual compiler probe belongs
      to the worker lease after prerequisites and setup have finished. }
    Target := ADriver.ConfiguredTarget;
    if Target.OS = '' then Target.OS := Platform.GetBuildOS;
    if Target.Architecture = '' then
      Target.Architecture := Platform.GetBuildArch;
    RequireHostTarget(Target);
  end;
end;

procedure RefuseRunKind(const AKind, ASource: string);
begin
  raise ELWPTError.CreateFmt('--run needs a program, found %s in "%s"',
    [AKind, ASource]);
end;

{ A library built as a program would get no library name, and a program built
  as a library would get one. The compiler reports a missing source. }
procedure CheckEntryKind(const AProjectRoot: string;
  const AEntry: TLWPTBuildEntry);
var
  Content, Word: string;
  Header: TLWPTPascalStart;
begin
  if CaptureInputFile(AProjectRoot, AEntry.Source, Content) = 'missing' then
    Exit;
  Header := ReadPascalHeader(Content, AEntry.Source, Word);
  if Header in [psMissing, psConditional] then Exit;
  if AEntry.Kind <> BUILD_OUTPUT_LIBRARY then
  begin
    if Word = 'library' then
      raise ELWPTError.CreateFmt('"%s" is a library; add kind = "library" to '
        + 'build entry "%s"', [AEntry.Source, AEntry.Name]);
  end
  else if (Word <> 'library') and ((Header = psPlain) or (Word = 'program')
       or (Word = 'unit') or (Word = 'package')) then
    raise ELWPTError.CreateFmt('build entry "%s" has kind = "library", '
      + 'but "%s" is not a library', [AEntry.Name, AEntry.Source]);
end;

procedure CheckProgramSource(const AProjectRoot, ASource: string);
var
  Content, Word: string;
begin
  if (ASource = '') or (CaptureInputFile(AProjectRoot, ASource, Content) = 'missing') then
    raise ELWPTError.CreateFmt('--run needs a program source at "%s"', [ASource]);
  case ReadPascalHeader(Content, ASource, Word) of
    psMissing:
      raise ELWPTError.CreateFmt('--run needs a program source at "%s"', [ASource]);
    psAfterInclude:
      raise ELWPTError.CreateFmt(
        '--run needs a program declaration before an include in "%s"', [ASource]);
    psConditional:
      raise ELWPTError.CreateFmt(
        '--run needs an unconditional program declaration in "%s"', [ASource]);
  end;
  { FPC accepts headerless programs. Leave the body to the driver. }
  if (Word = 'unit') or (Word = 'library') or (Word = 'package') then
    RefuseRunKind(Word, ASource);
end;

procedure RequireRunnableBuild(const ARequest: TLWPTBuildRequest);
begin
  RequireHostTarget(ARequest.Target);
  if ARequest.OutputKind <> BUILD_OUTPUT_EXECUTABLE then
    raise ELWPTError.CreateFmt('--run requires a host executable, got %s',
      [ARequest.OutputKind]);
end;

{ An error or a file name can contain anything. A diagnostic is one line. }
function CacheText(const AReason: string): string;
const
  MaximumLength = 4096;
begin
  Result := BoundedSingleLine(AReason, MaximumLength);
end;

function NeedsLinkFiles(const AHooks: THookArray): Boolean;
var
  i: Integer;
begin
  Result := False;
  for i := 0 to High(AHooks) do
    if AHooks[i].LinkFiles then Exit(True);
end;

function BuildOneEntry(const AManifestPath: string; const AMan: TManifest;
  const AManifestContentHash: string;
  const T: TLWPTBuildEntry; const APlan: TLWPTEntryPlan;
  ARelease, AClean: Boolean;
  ASession: TLWPTBuildSession; AWorkerSession: TLWPTWorkerBudgetSession;
  var AWorkerLease: TLWPTWorkerLease; ACompiler: TLWPTCompilerProcess;
  ADriver: TLWPTCompilerDriver; ACache: TLWPTBuildCache;
  const AUseCache, AVerbose: Boolean; out ACompiled: TLWPTCompiledEntry;
  out ABuildResult: TLWPTBuildResult; out AOutput: string;
  out AFailureOutput: string; out ACompilerExitCode: Integer): Boolean;
var
  FpcArgs : TStringArray;
  OutBin, JobRoot, BinDir, CandidateBin, UnitOutDir, StandardOutput,
    StandardError,
    CacheFingerprint, CacheReason, CacheSnapshot, CacheOutput,
    Fingerprint, ProjectRoot, CfgPath, ModulesPath : string;
  i, FpcExit : Integer;
  Capabilities: TLWPTCompilerCapabilities;
  CachedResult: TLWPTCachedBuildResult;
  ProducerSnapshot: TLWPTProducerLeaseSnapshot;
  Failure: TLWPTCompilerFailure;
  Request: TLWPTBuildPublicationRequest;
  CacheRequest, Invocation: TLWPTBuildRequest;
  View: TLWPTUnitView;
  InvocationOptions: TLWPTCompilerInvocationOptions;
  Initial: TLWPTBuildFingerprints;
  UnitInputs: TLWPTUnitInputs;
  UnitSnapshot: PLWPTUnitInputs;
  UnitRun: TLWPTUnitRun;
  ScanDirs: LWPT.Core.TStringArray;
  LastProgressAt, WaitNow, WaitStartedAt: QWord;
  ReleasingWorkerForWait, KeepLinkFiles: Boolean;
  LinkStaging: TLWPTLinkStaging;

  { Copies the reusable result into this entry's staging, with its link
    files when a hook asks for them. A result that cannot be used leaves
    nothing behind and counts as a miss. }
  function MaterializeCached: Boolean;
  var
    ArtifactIndex: Integer;
    BundlePath: string;
    Restored: TLWPTArtifactArray;
  begin
    if not KeepLinkFiles then
      Exit(ACache.Materialize(CacheFingerprint, CandidateBin,
        JobRoot + '/cache-tmp', CachedResult, CacheReason));
    BundlePath := JobRoot + '/cache-tmp/' + LINKED_ARTIFACT_SET_KIND;
    Result := ACache.Materialize(CacheFingerprint, BundlePath,
      JobRoot + '/cache-tmp', CachedResult, CacheReason);
    if not Result then Exit;
    try
      if CachedResult.ArtifactKind <> LINKED_ARTIFACT_SET_KIND then
      begin
        CacheReason := 'result-kind-mismatch';
        Exit(False);
      end;
      Result := MaterializeTestArtifactSet(BundlePath, JobRoot, Restored,
        CacheReason);
    finally
      SysUtils.DeleteFile(BundlePath);
    end;
    if not Result then Exit;
    Result := False;
    try
      for ArtifactIndex := 0 to High(Restored) do
        if Restored[ArtifactIndex].Kind
           = Request.BuildRequest.OutputKind then
        begin
          CachedResult.ArtifactKind := Restored[ArtifactIndex].Kind;
          CachedResult.ArtifactDigest := Restored[ArtifactIndex].Digest;
          Result := FileExists(CandidateBin);
        end;
      if Result then RelocateLinkFiles(LinkStaging)
      else CacheReason := 'executable-missing';
    except
      on E: Exception do
      begin
        Result := False;
        CacheReason := 'link-files-invalid';
      end;
    end;
    if not Result then
      for ArtifactIndex := 0 to High(Restored) do
        SysUtils.DeleteFile(Restored[ArtifactIndex].Path);
  end;

  procedure RecordLinkFiles;
  begin
    if KeepLinkFiles then ACompiled.LinkMap := RequireLinkMap(LinkStaging);
  end;

  { Bundles what the compile left before any hook can change it. Without a
    bundle the entry still builds; only its result is not reused. }
  procedure SnapshotLinkedArtifacts;
  var
    Artifacts: TLWPTArtifactArray;
  begin
    try
      Artifacts := CollectLinkFiles(LinkStaging);
      AddArtifact(Artifacts, Request.BuildRequest.OutputKind, CandidateBin);
      CacheSnapshot := JobRoot + '/cache-artifact/'
        + LINKED_ARTIFACT_SET_KIND;
      WriteTestArtifactSet(JobRoot, CacheSnapshot, Artifacts);
      ACompiled.CacheKind := LINKED_ARTIFACT_SET_KIND;
      ACompiled.CacheUnixMode := BuildArtifactUnixMode(CacheSnapshot);
      ACompiled.CacheSnapshot := CacheSnapshot;
    except
      on E: Exception do
        AOutput := AOutput + 'cache store skipped: link files: '
          + E.Message + LineEnding;
    end;
  end;

  function RevalidateWaitedFingerprint: Boolean;
  var
    Current: TLWPTBuildFingerprints;
  begin
    { An equivalent producer may have changed the previous output while
      we waited. Never pair a new baseline with a key from another scan. }
    Current := CaptureBuildFingerprints(ProjectRoot, AManifestPath,
      CfgPath, LOCKFILE, ModulesPath, Request);
    Result := Current.Cache = CacheFingerprint;
    if Result then Fingerprint := Current.Publication;
  end;

  function AcceptCachedResult(const ADiagnostic: string): Boolean;
  begin
    Result := False;
    if CachedResult.ArtifactKind <> Request.BuildRequest.OutputKind then
    begin
      SysUtils.DeleteFile(CandidateBin);
      CacheReason := 'result-kind-mismatch';
      Exit;
    end;
    ABuildResult := DefaultBuildResult;
    ABuildResult.Success := True;
    SetLength(ABuildResult.Artifacts, 1);
    ABuildResult.Artifacts[0].Kind := CachedResult.ArtifactKind;
    ABuildResult.Artifacts[0].Path := CandidateBin;
    ABuildResult.Artifacts[0].Digest := CachedResult.ArtifactDigest;
    ValidateBuildResult(ABuildResult);
    ValidateReportedArtifacts(ADriver.CompilerID,
      Request.BuildRequest, ABuildResult);
    ACompilerExitCode := 0;
    AOutput := ADiagnostic + ': ' + CacheFingerprint + LineEnding;
    ACompiled.Name := T.Name;
    ACompiled.CandidateBin := CandidateBin;
    ACompiled.OutBin := OutBin;
    ACompiled.Fingerprint := Fingerprint;
    ACompiled.CacheFingerprint := CacheFingerprint;
    ACompiled.CacheDiagnostic := ADiagnostic;
    ACompiled.ProjectRoot := ProjectRoot;
    ACompiled.CfgPath := CfgPath;
    ACompiled.ModulesPath := ModulesPath;
    ACompiled.Request := Request;
    ACompiled.PostBuild := RetargetPostBuildHooks(T.PostBuild,
      OutBin, DeclaredOutputBase(T), CandidateBin);
    RecordLinkFiles;
    Result := True;
  end;

  function ReacquireWorkerLease: Boolean;
  begin
    Result := False;
    while not Assigned(AWorkerLease) do
    begin
      if ACompiler.IsCancelled then
      begin
        AOutput := 'cache wait abandoned: ' + CacheFingerprint
          + LineEnding;
        Exit;
      end;
      AWorkerLease := AWorkerSession.Acquire(
        PRODUCER_LEASE_POLL_MILLISECONDS);
    end;
    Result := True;
  end;
begin
  ACompiled := Default(TLWPTCompiledEntry);
  ABuildResult := DefaultBuildResult;
  ReleasingWorkerForWait := False;
  AOutput := '';
  AFailureOutput := '';
  ACompilerExitCode := ObservabilityInternalErrorExitCode;
  if T.Source = '' then
    Exit(False);

  Request := Default(TLWPTBuildPublicationRequest);
  Request.BuildRequest := APlan.Request;
  OutBin := Request.BuildRequest.Outputs.Artifact;
  { Every invocation writes compiler outputs below its unique session.
    The public output path is touched only by PublishBuildArtifact after
    compilation succeeds and the input snapshot is revalidated. }
  if ARelease then
    JobRoot := ASession.JobRoot(T.Name + '-release')
  else
    JobRoot := ASession.JobRoot(T.Name + '-dev');
  BinDir := JobRoot + '/bin';
  UnitOutDir := JobRoot + '/units';
  CandidateBin := BinDir + '/' + CandidateFileName(Request.BuildRequest);
  ForceDirectories(BinDir);
  ForceDirectories(UnitOutDir);

  ProjectRoot := ExtractFileDir(ExpandFileName(AManifestPath));
  CfgPath := ResolveCfgFile(AMan);
  ModulesPath := ResolveModulesDir(AMan);
  Request.CompilerExecutable := ADriver.ExecutableName;
  Request.ConfiguredCompiler := ADriver.CanChangeOptions;
  Request.ProgramIndependent := ADriver.ProgramIndependent;
  Request.SearchesProjectRoot := ADriver.SearchesProjectRoot;
  Request.CompilerCommandInputs := ADriver.CacheInputs;
  Request.CompilerArguments := ADriver.InvocationArguments([]);
  Request.ManifestContentHash := AManifestContentHash;
  Request.PublicOutput := OutBin;
  if ARelease then
  begin
    Request.BuildRequest.Mode := BUILD_MODE_RELEASE;
    SetLength(Request.BuildRequest.Inputs.Defines, 1);
    Request.BuildRequest.Inputs.Defines[0] := 'PRODUCTION';
  end
  else
    Request.BuildRequest.Mode := BUILD_MODE_DEV;
  Request.BuildRequest.Outputs.Artifact := CandidateBin;
  Request.BuildRequest.Outputs.ExecutableDirectory := BinDir;
  Request.BuildRequest.Outputs.UnitDirectory := UnitOutDir;
  Request.BuildRequest.Outputs.ObjectDirectory := UnitOutDir;
  { Only environment that changes the effective compiler request belongs in
    the reusable fingerprint. Scheduler leases, terminal state, temporary
    directories, and other inherited process state must not turn every build
    into a cache miss. Target selection is already represented by the neutral
    target tuple and compiler discovery by the executable plus live version. }
  SetLength(Request.Environment, 1);
  Request.Environment[0] := PROJECT_NAME + '_FPC_UNIT_PATHS='
    + GetEnvironmentVariable(PROJECT_NAME + '_FPC_UNIT_PATHS');
  Request.ProjectSearch := ConfigureBuildInputs(Request.BuildRequest, AMan, T, ADriver);
  KeepLinkFiles := NeedsLinkFiles(T.PostBuild);
  LinkStaging := Default(TLWPTLinkStaging);
  LinkStaging.ProjectRoot := ProjectRoot;
  LinkStaging.StagingRoot := JobRoot;
  LinkStaging.ExecutableDirectory := BinDir;
  LinkStaging.ObjectDirectory := UnitOutDir;
  if KeepLinkFiles then
  begin
    AppendStrings(Request.BuildRequest.Inputs.ExtraArguments,
      ADriver.LinkMapArguments);
    { A result with link files is stored in another form than one without,
      also when the entry's own flags ask for a map. }
    AppendStrings(Request.Environment, [LINKED_ARTIFACT_SET_KIND + '=1']);
  end;
  SetLength(Request.WorkspacePaths, Length(AMan.Workspaces));
  for i := 0 to High(AMan.Workspaces) do
    Request.WorkspacePaths[i] := AMan.Workspaces[i].Path;
  AddPrerequisiteOutputs(AMan, T, APlan.Outputs, Request.PrerequisiteOutputs);
  AppendHookOutputs(AMan.PreBuild, Request.PrerequisiteOutputs);
  AppendHookOutputs(T.PreBuild, Request.PrerequisiteOutputs);
  AddHookPublicationInputs(T.PostBuild, Request);
  AddHookPublicationInputs(AMan.PostBuild, Request);
  ACompiled.PostBuild := RetargetPostBuildHooks(T.PostBuild,
    OutBin, DeclaredOutputBase(T), CandidateBin);
  Request.ExcludedPaths := APlan.Outputs;
  i := Length(Request.ExcludedPaths);
  SetLength(Request.ExcludedPaths, i + 1);
  Request.ExcludedPaths[i] := ASession.SessionsRoot;
  { A cached default-target discovery never substitutes for live validation
    of the concrete operation. }
  try
    ValidateBuildRequest(Request.BuildRequest);
    Capabilities := ADriver.ProbeCapabilities(Request.BuildRequest.Target, True);
    EnsureBuildRequestCompatible(Request.BuildRequest, Capabilities);
    Request.BuildRequest.Compiler.VersionIdentity :=
      Capabilities.VersionIdentity;
    Request.BuildRequest.Compiler.BuildIdentity := Capabilities.BuildIdentity;
    InvocationOptions := BuildCompilerInvocationOptions(CfgPath, False);
    if ADriver.ConfigurationUnits <> cuNative then
      Request.ProjectSearch.FileState := ConfigureBuildUnitPaths(ADriver.ConfigurationUnits,
        Request.BuildRequest, InvocationOptions);
    CacheRequest := NeutralBuildCacheRequest(Request.BuildRequest, OutBin);
    Request.CompilerArguments := ADriver.InvocationArguments(
      ADriver.BuildArguments(CacheRequest, InvocationOptions));
    View := ResolveUnitView(Request.BuildRequest, Request.SearchesProjectRoot,
      Request.CompilerArguments, CaptureCompilerOptions(ProjectRoot, Request.CompilerArguments, Request.BuildRequest));
    Request.UnitViewKey := View.Key;
    Request.CheckUnitView := True;
    Request.UnitViewSearchesRoot := Request.SearchesProjectRoot;
    ScanDirs := View.Paths;
    EnsureCompilerPathBudget(UnitOutDir, BinDir,
      LongestCompiledBaseNameLength(ScanDirs, T.Source));
    UnitSnapshot := nil;
    if AUseCache and not AClean and (ADriver is TLWPTFPCCompilerDriver) then
      UnitSnapshot := @UnitInputs;
    Initial := CaptureBuildFingerprints(ProjectRoot, AManifestPath,
      CfgPath, LOCKFILE, ModulesPath, Request, UnitSnapshot);
    Fingerprint := Initial.Publication;
    CacheFingerprint := Initial.Cache;
    MarkWatchReady;
  except
    MarkWatchSetupError;
    raise;
  end;

  if not AUseCache then CacheReason := 'disabled'
  else if AClean then CacheReason := 'clean'
  else if CacheFingerprint = '' then
  begin
    CacheReason := 'unbounded-inputs';
    { A failing entry prints its log, also without --verbose. }
    if AVerbose then CacheReason := CacheReason + ': ' + CacheText(Initial.CacheBypass);
  end
  else if AUseCache and Assigned(ACache) then
    try
      if MaterializeCached
         and AcceptCachedResult('cache hit') then
        Exit(True);

      ACompiled.ProducerLease := ACache.TryAcquireProducer(
        CacheFingerprint, 'build result "' + T.Name + '"');
      if not Assigned(ACompiled.ProducerLease) then
      begin
        { A cache waiter does not consume compile capacity. The producer may
          need that capacity to run hooks and publish this result. }
        { Release is fallible: its destructor deliberately suppresses a
          coordination failure because destruction cannot be retried. A
          waiter must observe that failure and stop before it starts polling,
          or it can retain scarce capacity while pretending to have yielded
          it to the producer. }
        ReleasingWorkerForWait := True;
        AWorkerLease.Release;
        ReleasingWorkerForWait := False;
        FreeAndNil(AWorkerLease);
        WaitStartedAt := GetTickCount64;
        LastProgressAt := WaitStartedAt;
        if AVerbose then
          WriteLn('cache wait: build result "', T.Name, '" ',
            CacheFingerprint)
        else
          WriteLn('cache wait: build result "', T.Name, '"');
        repeat
          if ACompiler.IsCancelled then
          begin
            AOutput := 'cache wait abandoned: ' + CacheFingerprint
              + LineEnding;
            Exit(False);
          end;
          Sleep(PRODUCER_LEASE_POLL_MILLISECONDS);
          if MaterializeCached then
          begin
            if not RevalidateWaitedFingerprint then
            begin
              SysUtils.DeleteFile(CandidateBin);
              AOutput := 'inputs changed while waiting for cached build '
                + 'result ' + CacheFingerprint + LineEnding;
              Exit(False);
            end;
            if AcceptCachedResult('cache wait hit') then Exit(True);
          end;
          ACompiled.ProducerLease := ACache.TryAcquireProducer(
            CacheFingerprint, 'build result "' + T.Name + '"');
          if Assigned(ACompiled.ProducerLease) then Break;
          WaitNow := GetTickCount64;
          if WaitNow - LastProgressAt >=
             PRODUCER_LEASE_PROGRESS_MILLISECONDS then
          begin
            if AVerbose then
            begin
              if ACache.ProducerSnapshot(CacheFingerprint,
                   ProducerSnapshot) then
                WriteLn('cache wait: ', ProducerSnapshot.Description,
                  ' (owner ', ProducerSnapshot.ProcessId, ', ',
                  WaitNow - WaitStartedAt, 'ms)')
              else
                WriteLn('cache wait: build result "', T.Name, '" (',
                  WaitNow - WaitStartedAt, 'ms)');
            end
            else
              WriteLn('cache wait: build result "', T.Name, '" (waiting)');
            LastProgressAt := WaitNow;
          end;
        until False;
      end;

      if not ReacquireWorkerLease then
      begin
        FreeAndNil(ACompiled.ProducerLease);
        Exit(False);
      end;

      if not RevalidateWaitedFingerprint then
      begin
        FreeAndNil(ACompiled.ProducerLease);
        AOutput := 'inputs changed while waiting for cached build result '
          + CacheFingerprint + LineEnding;
        Exit(False);
      end;
      { The prior producer may have published immediately before releasing
        its guard. Re-check the verified fingerprint after becoming owner so
        takeover never recompiles a result that is already complete. }
      if MaterializeCached
         and AcceptCachedResult('cache takeover hit') then
      begin
        FreeAndNil(ACompiled.ProducerLease);
        Exit(True);
      end;
    except
      on E: Exception do
      begin
        if ReleasingWorkerForWait then raise;
        FreeAndNil(ACompiled.ProducerLease);
        if not Assigned(AWorkerLease) then
          if not ReacquireWorkerLease then Exit(False);
        CacheFingerprint := '';
        CacheReason := 'unavailable';
        if AVerbose then CacheReason := CacheReason + ' (' + CacheText(E.Message) + ')';
      end;
    end
  else if AUseCache then CacheReason := 'unavailable';
  CacheOutput := 'cache miss: ' + CacheReason + LineEnding;

  if AClean then InvocationOptions.RebuildPolicy := crpForce;
  Invocation := PrepareUnitView(View, Request.BuildRequest, JobRoot,
    InvocationOptions, ACompiler.FWorkingDirectory);
  FpcArgs := ADriver.InvocationArguments(ADriver.BuildArguments(
    Invocation, InvocationOptions));
  PrepareUnitArguments(View, InvocationOptions, ADriver.ExecutableName, FpcArgs);

  if CacheFingerprint = '' then UnitInputs := Default(TLWPTUnitInputs);
  UnitRun := TLWPTUnitRun.Create(ACache, UnitInputs, Request, UnitOutDir, CandidateBin);
  try
    if UnitRun.Trace then Insert(UnitTraceOption, FpcArgs, High(FpcArgs));
    repeat
      try
        FpcExit := ACompiler.Run(FpcArgs,
          ADriver.BuildStandardInput(Invocation),
          ADriver.SeparateStandardError,
          ADriver.CompilationTimeoutMilliseconds,
          'compiler "' + ADriver.CompilerID + '" compile',
          StandardOutput, StandardError);
      except
        on ELWPTStandardOutputLimit do
        begin
          if not UnitRun.Trace then raise;
          UnitRun.TraceOverflow;
          Delete(FpcArgs, High(FpcArgs) - 1, 1);
          Continue;
        end;
      end;
      UnitRun.Observe(StandardOutput);
      ABuildResult := ADriver.NormalizeExecutionResult(Request.BuildRequest,
        FpcExit, StandardOutput, StandardError);
      if not UnitRun.Retry(ABuildResult) then Break;
    until False;
    ACompilerExitCode := FpcExit;
    AOutput := CacheOutput + UnitRun.Diagnostic;
    if AVerbose then AOutput := AOutput + UnitRun.Details;
    AOutput := AOutput + ADriver.DisplayOutput(StandardOutput, StandardError);
    if ABuildResult.Success then ACompiled.UnitCandidate := UnitRun.Candidate;
  finally
    UnitRun.Free;
  end;
  ValidateReportedArtifacts(ADriver.CompilerID, Request.BuildRequest,
    ABuildResult);
  Result := ABuildResult.Success;

  if not Result then
  begin
    FreeAndNil(ACompiled.ProducerLease);
    Failure := ADriver.ClassifyFailure(FpcExit, AOutput);
    AOutput := AOutput + LineEnding + Failure.Summary + LineEnding;
    AFailureOutput := BuildResultErrorMessage(ABuildResult);
    if AFailureOutput = '' then AFailureOutput := Failure.Summary;
    AFailureOutput := AFailureOutput + LineEnding;
  end;

  if Result then
  begin
    ACompiled.Name := T.Name;
    ACompiled.CandidateBin := CandidateBin;
    ACompiled.OutBin := OutBin;
    ACompiled.Fingerprint := Fingerprint;
    ACompiled.CacheFingerprint := CacheFingerprint;
    ACompiled.CacheDiagnostic := 'cache miss: ' + CacheReason;
    ACompiled.CacheUnixMode := BuildArtifactUnixMode(CandidateBin);
    ACompiled.CacheKind := Request.BuildRequest.OutputKind;
    RecordLinkFiles;
    CacheSnapshot := JobRoot + '/cache-artifact/'
      + ExtractFileName(CandidateBin);
    ForceDirectories(ExtractFileDir(CacheSnapshot));
    if KeepLinkFiles then
    begin
      if (CacheFingerprint <> '') and AUseCache and Assigned(ACache) then
        SnapshotLinkedArtifacts;
    end
    else if (CacheFingerprint <> '')
       and CopyFileContent(CandidateBin, CacheSnapshot) then
      ACompiled.CacheSnapshot := CacheSnapshot;
    ACompiled.ProjectRoot := ProjectRoot;
    ACompiled.CfgPath := CfgPath;
    ACompiled.ModulesPath := ModulesPath;
    ACompiled.Request := Request;
  end;

  if (not Result) and (not AClean)
     and (Failure.Kind = cfkStaleArtefact) then
  begin
    AOutput := AOutput + LineEnding
      + '  ' + Failure.Recovery
      + LineEnding + '  retry with: ' + PROGRAM_NAME + ' build '
      + T.Name + ' --clean' + LineEnding;
    AFailureOutput := AFailureOutput + LineEnding
      + '  ' + Failure.Recovery
      + LineEnding + '  retry with: ' + PROGRAM_NAME + ' build '
      + T.Name + ' --clean' + LineEnding;
  end;
end;

constructor TLWPTBuildJob.Create(const AManifestPath: string;
  const AManifest: TManifest; const AManifestContentHash: string;
  const AEntry: TLWPTBuildEntry; const APlan: TLWPTEntryPlan;
  const ARelease, AClean: Boolean;
  const ASession: TLWPTBuildSession;
  const AWorkerSession: TLWPTWorkerBudgetSession;
  const ALease: TLWPTWorkerLease;
  const ADriver: TLWPTCompilerDriver; const ACache: TLWPTBuildCache;
  const AUseCache, AVerbose: Boolean);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FManifestPath := AManifestPath;
  FManifest := AManifest;
  FManifestContentHash := AManifestContentHash;
  FEntry := AEntry;
  FPlan := APlan;
  FRelease := ARelease;
  FClean := AClean;
  FSession := ASession;
  FWorkerSession := AWorkerSession;
  FLease := ALease;
  FDriver := ADriver;
  FCache := ACache;
  FUseCache := AUseCache;
  FVerbose := AVerbose;
  FCompiler := TLWPTCompilerProcess.Create(FDriver.ExecutableName,
    FDriver.WorkingDirectory, FSession.SessionRoot);
  FCompiled := Default(TLWPTCompiledEntry);
  FBuildResult := DefaultBuildResult;
  FCompilerExitCode := ObservabilityInternalErrorExitCode;
  FOutput := '';
  FError := '';
  FSucceeded := False;
  FDone := False;
  InitCriticalSection(FDoneCriticalSection);
end;

destructor TLWPTBuildJob.Destroy;
begin
  { A completed result transfers its producer lease through TakeCompiled.
    Any lease still attached here belongs to a failed, cancelled, or
    never-consumed job and must not outlive that job. }
  FreeAndNil(FCompiled.ProducerLease);
  { Execute releases and nils FLease at the end of every run, so a lease
    still attached here belongs to a job whose thread never started.
    Destroying it returns the worker grant. }
  FLease.Free;
  FCompiler.Free;
  DoneCriticalSection(FDoneCriticalSection);
  inherited Destroy;
end;

function TLWPTBuildJob.TakeCompiled: TLWPTCompiledEntry;
begin
  Result := FCompiled;
  FCompiled.ProducerLease := nil;
end;

procedure TLWPTBuildJob.Execute;
begin
  try
    try
      FSucceeded := BuildOneEntry(FManifestPath, FManifest,
        FManifestContentHash, FEntry, FPlan, FRelease, FClean, FSession,
        FWorkerSession, FLease, FCompiler, FDriver, FCache, FUseCache,
        FVerbose, FCompiled, FBuildResult, FOutput, FFailureOutput,
        FCompilerExitCode);
      if (not FSucceeded) and (FError = '') then
        if FEntry.Source = '' then
          FError := 'build entry has no source'
        else
          FError := 'compiler failed';
    except
      on E: Exception do
      begin
        FSucceeded := False;
        FError := E.Message;
      end;
    end;
  finally
    if not FSucceeded then FreeAndNil(FCompiled.ProducerLease);
    if Assigned(FLease) then
    begin
      try
        try
          FLease.Release;
        except
          on E: Exception do
          begin
            FSucceeded := False;
            if FError = '' then
              FError := 'worker lease release failed: ' + E.Message;
          end;
        end;
        try
          FreeAndNil(FLease);
        except
          on E: Exception do
          begin
            FSucceeded := False;
            if FError = '' then
              FError := 'worker lease cleanup failed: ' + E.Message;
          end;
        end;
      finally
        FLease := nil;
      end;
    end;
    EnterCriticalSection(FDoneCriticalSection);
    try
      FDone := True;
    finally
      LeaveCriticalSection(FDoneCriticalSection);
    end;
  end;
end;

procedure TLWPTBuildJob.Cancel;
var
  AcknowledgementDeadline, DescendantDeadline: QWord;
begin
  TLWPTProcessTree.NewTerminationDeadlines(DescendantDeadline,
    AcknowledgementDeadline);
  BeginCancel(DescendantDeadline, AcknowledgementDeadline);
  CompleteCancel;
end;

procedure TLWPTBuildJob.BeginCancel(const ADescendantDeadline,
  AAcknowledgementDeadline: QWord);
var
  CancellationMessage: string;
begin
  Terminate;
  try
    FCompiler.BeginCancel(ADescendantDeadline, AAcknowledgementDeadline);
  except
    on E: Exception do
    begin
      CancellationMessage := 'process-tree termination failed: ' + E.Message;
      EnterCriticalSection(FDoneCriticalSection);
      try
        FCancellationError := CancellationMessage;
        RecordWatchCleanupFailure(CancellationMessage);
        FSucceeded := False;
        if FError = '' then FError := CancellationMessage;
      finally
        LeaveCriticalSection(FDoneCriticalSection);
      end;
    end;
  end;
end;

procedure TLWPTBuildJob.CompleteCancel;
var
  CancellationMessage: string;
begin
  try
    FCompiler.CompleteCancel;
  except
    on E: Exception do
    begin
      CancellationMessage := 'process-tree termination failed: ' + E.Message;
      EnterCriticalSection(FDoneCriticalSection);
      try
        FCancellationError := CancellationMessage;
        RecordWatchCleanupFailure(CancellationMessage);
        FSucceeded := False;
        if FError = '' then FError := CancellationMessage;
      finally
        LeaveCriticalSection(FDoneCriticalSection);
      end;
    end;
  end;
end;

function TLWPTBuildJob.IsDone: Boolean;
begin
  EnterCriticalSection(FDoneCriticalSection);
  try
    Result := FDone;
  finally
    LeaveCriticalSection(FDoneCriticalSection);
  end;
end;

{ Two build-entry names that sanitise to the same session job segment would
  share private output within one invocation. }
function FindArtefactDirCollision(const AEntries: array of TLWPTBuildEntry;
  out AFirst, ASecond: string): Boolean;
var i, j: Integer;
begin
  for i := 0 to High(AEntries) do
    for j := i + 1 to High(AEntries) do
      if SameText(BuildEntryJobSegment(AEntries[i].Name),
                  BuildEntryJobSegment(AEntries[j].Name)) then
      begin
        AFirst  := AEntries[i].Name;
        ASecond := AEntries[j].Name;
        Exit(True);
      end;
  Result := False;
end;

function FindBuildEntryIndex(const AEntries: array of TLWPTBuildEntry;
  const AName: string): Integer;
var i: Integer;
begin
  for i := 0 to High(AEntries) do
    if SameText(AEntries[i].Name, AName) then Exit(i);
  Result := -1;
end;

procedure ValidateBuildGraph(const AEntries: array of TLWPTBuildEntry);
var
  VisitState: array of Byte;
  i: Integer;

  procedure Visit(AIndex: Integer);
  var j, DependencyIndex: Integer;
  begin
    if VisitState[AIndex] = 2 then Exit;
    if VisitState[AIndex] = 1 then
      raise EManifestError.CreateFmt(
        '[build] dependency cycle reaches entry "%s"',
        [AEntries[AIndex].Name]);
    VisitState[AIndex] := 1;
    for j := 0 to High(AEntries[AIndex].Depends) do
    begin
      DependencyIndex := FindBuildEntryIndex(AEntries,
        AEntries[AIndex].Depends[j]);
      if DependencyIndex < 0 then
        raise EManifestError.CreateFmt(
          '[build] entry "%s" depends on unknown entry "%s"',
          [AEntries[AIndex].Name, AEntries[AIndex].Depends[j]]);
      Visit(DependencyIndex);
    end;
    VisitState[AIndex] := 2;
  end;

begin
  SetLength(VisitState, Length(AEntries));
  for i := 0 to High(AEntries) do Visit(i);
end;

procedure SelectBuildEntryClosure(const AEntries: array of TLWPTBuildEntry;
  const ARequestedNames: array of string; var ASelected: TLWPTBooleanArray);
var i: Integer;

  procedure Select(AIndex: Integer);
  var j, DependencyIndex: Integer;
  begin
    if ASelected[AIndex] then Exit;
    ASelected[AIndex] := True;
    for j := 0 to High(AEntries[AIndex].Depends) do
    begin
      DependencyIndex := FindBuildEntryIndex(AEntries,
        AEntries[AIndex].Depends[j]);
      Select(DependencyIndex);
    end;
  end;

begin
  SetLength(ASelected, Length(AEntries));
  if Length(ARequestedNames) = 0 then
  begin
    for i := 0 to High(AEntries) do
      if not AEntries[i].OnRequest then Select(i);
  end
  else
    for i := 0 to High(ARequestedNames) do
      Select(FindBuildEntryIndex(AEntries, ARequestedNames[i]));
end;

function SelectedGraphHasEdges(const AEntries: array of TLWPTBuildEntry;
  const ASelected: TLWPTBooleanArray): Boolean;
var i: Integer;
begin
  for i := 0 to High(AEntries) do
    if ASelected[i] and (Length(AEntries[i].Depends) > 0) then Exit(True);
  Result := False;
end;

function DependenciesSucceeded(const AEntry: TLWPTBuildEntry;
  const AEntries: array of TLWPTBuildEntry;
  const AStates: TLWPTBuildEntryStateArray): Boolean;
var i, DependencyIndex: Integer;
begin
  for i := 0 to High(AEntry.Depends) do
  begin
    DependencyIndex := FindBuildEntryIndex(AEntries, AEntry.Depends[i]);
    if AStates[DependencyIndex] <> besSucceeded then Exit(False);
  end;
  Result := True;
end;

function FailedDependency(const AEntry: TLWPTBuildEntry;
  const AEntries: array of TLWPTBuildEntry;
  const AStates: TLWPTBuildEntryStateArray; out AName: string): Boolean;
var i, DependencyIndex: Integer;
begin
  for i := 0 to High(AEntry.Depends) do
  begin
    DependencyIndex := FindBuildEntryIndex(AEntries, AEntry.Depends[i]);
    if AStates[DependencyIndex] in [besFailed, besBlocked] then
    begin
      AName := AEntries[DependencyIndex].Name;
      Exit(True);
    end;
  end;
  Result := False;
end;

function RunEntryIndex(const AEntries: array of TLWPTBuildEntry;
  const ANames: array of string): Integer;
var
  Candidates, Index: Integer;
begin
  Result := -1;
  Candidates := Length(ANames);
  if Candidates = 0 then
    for Index := 0 to High(AEntries) do
      if not AEntries[Index].OnRequest then
      begin
        Inc(Candidates);
        Result := Index;
      end;
  if Candidates <> 1 then
    raise ELWPTError.Create('--run needs exactly one build entry. '
      + 'Name it before -- and pass program arguments after --.');
  if Length(ANames) = 1 then
  begin
    Result := -1;
    for Index := 0 to High(AEntries) do
      if SameText(AEntries[Index].Name, ANames[0]) then
      begin
        if Result >= 0 then
          raise ELWPTError.CreateFmt(
            '--run cannot distinguish build entries "%s" and "%s"',
            [AEntries[Result].Name, AEntries[Index].Name]);
        Result := Index;
      end;
  end;
  if Result < 0 then Exit;
  if AEntries[Result].Source = '' then
    raise ELWPTError.Create('--run needs a program source');
  if AEntries[Result].Kind = BUILD_OUTPUT_LIBRARY then
    RefuseRunKind(BuildKindName(AEntries[Result]), AEntries[Result].Source);
end;

function HasDefaultBuildEntry(const AManifest: TManifest): Boolean;
var
  Index: Integer;
begin
  for Index := 0 to High(AManifest.BuildEntries) do
    if not AManifest.BuildEntries[Index].OnRequest then Exit(True);
  Result := False;
end;

function ChooseBuild(const AManifestPath: string; const AManifest: TManifest;
  const AEntryNames: array of string; var ASelected: TLWPTBooleanArray): Integer;
var
  i: Integer;
  First, Second: string;
begin
  if Length(AManifest.BuildEntries) = 0 then
  begin
    WriteLn(ErrOutput, 'no [build] entries defined in ', AManifestPath);
    Exit(1);
  end;

  { Report every typo before any hook, probe, compile or listing. }
  Result := 0;
  for i := 0 to High(AEntryNames) do
    if FindBuildEntryIndex(AManifest.BuildEntries, AEntryNames[i]) < 0 then
    begin
      WriteLn(ErrOutput, 'no build entry named "', AEntryNames[i], '" in ',
        AManifestPath);
      Inc(Result);
    end;
  if Result > 0 then Exit;

  ValidateBuildGraph(AManifest.BuildEntries);
  if (Length(AEntryNames) = 0) and not HasDefaultBuildEntry(AManifest) then
  begin
    WriteLn(ErrOutput, 'every [build] entry in ', AManifestPath,
      ' has default = false; name the entries to build');
    Exit(1);
  end;
  SelectBuildEntryClosure(AManifest.BuildEntries, AEntryNames, ASelected);
  if FindArtefactDirCollision(AManifest.BuildEntries, First, Second) then
  begin
    WriteLn(ErrOutput, 'build entries "', First, '" and "', Second,
      '" map to the same session job directory ', BuildEntryJobSegment(First),
      ' — rename one');
    Exit(1);
  end;
end;

function ListBuild(const AManifestPath: string;
  const AEntryNames: array of string; const AJSON: Boolean): Integer;
var
  Man: TManifest;
  Selected: TLWPTBooleanArray;
begin
  Man := LoadManifest(AManifestPath);
  if ChooseBuild(AManifestPath, Man, AEntryNames, Selected) <> 0 then Exit(1);
  ShowBuildSelection(Man, Selected, AEntryNames, AJSON);
  Result := 0;
end;

function CmdBuild(const AManifestPath: string;
  const AEntryNames: array of string; const ARelease, AClean: Boolean;
  const AJobs: Integer): Integer;
begin
  Result := CmdBuild(AManifestPath, AEntryNames, ARelease, AClean,
    AJobs, False);
end;

function CmdBuild(const AManifestPath: string;
  const AEntryNames: array of string; const ARelease, AClean: Boolean;
  const AJobs: Integer; const AVerbose: Boolean): Integer;
begin
  Result := CmdBuild(AManifestPath, AEntryNames, ARelease, AClean,
    AJobs, AVerbose, nil);
end;

function CmdBuild(const AManifestPath: string;
  const AEntryNames: array of string; const ARelease, AClean: Boolean;
  const AJobs: Integer; const AVerbose: Boolean;
  const ACompilerHost: TLWPTCompilerHost): Integer;
begin
  Result := CmdBuild(AManifestPath, AEntryNames, ARelease, AClean,
    AJobs, AVerbose, True, ACompilerHost);
end;

function CmdBuild(const AManifestPath: string;
  const AEntryNames: array of string; const ARelease, AClean: Boolean;
  const AJobs: Integer; const AVerbose, AUseCache: Boolean;
  const ACompilerHost: TLWPTCompilerHost): Integer;
begin
  Result := CmdBuild(AManifestPath, AEntryNames, ARelease, AClean,
    AJobs, AVerbose, AUseCache, ACompilerHost, False, [], '');
end;

function CmdBuild(const AManifestPath: string;
  const AEntryNames: array of string; const ARelease, AClean: Boolean;
  const AJobs: Integer; const AVerbose, AUseCache: Boolean;
  const ACompilerHost: TLWPTCompilerHost; const ARun: Boolean;
  const AArguments: array of string; const AForwardedTail: UnicodeString): Integer;
var
  Man : TManifest;
  UseCache: Boolean;
  i, Built, Failed, Skipped, SelectedCount, MaxJobs, Running,
    Completed : Integer;
  ModeStr, DependencyName, ProjectRoot : string;
  ManifestContentHash: string;
  Session: TLWPTBuildSession;
  WorkerSession: TLWPTWorkerBudgetSession;
  Lease: TLWPTWorkerLease;
  Selected: TLWPTBooleanArray;
  States: TLWPTBuildEntryStateArray;
  Jobs: TLWPTBuildJobArray;
  BuildResults: TLWPTBuildResultArray;
  CompilerExitCodes: array of Integer;
  Compiled: TLWPTCompiledEntryArray;
  CapturedOutputs, Errors: TLWPTStringArray;
  UnitDetails: string;
  FailureOutputs: TLWPTStringArray;
  PublicationRequest: TLWPTBuildPublicationRequest;
  PublicationResult: TLWPTBuildPublicationResult;
  RunIndex: Integer;
  Receipt: TLWPTPublishedBuild;
  ProgramStarted: Boolean;
  CompilerSelection: TLWPTCompilerSelection;
  EntryDrivers: array of TLWPTCompilerDriver;
  Plan: TLWPTEntryPlan;
  SelectedOutputs: TStringArray;
  CurrentCompilerCapabilities: TLWPTCompilerCapabilities;
  WholePostBuild: THookArray;
  HookEnvironment: LWPT.Core.TStringArray;
  HasEdges, MadeProgress, AwaitingCapacity: Boolean;
  StartedAt, NowTick: QWord;
  StartTicks: array of QWord;
  Reported: array of Boolean;
  Reporter: TLWPTProgressReporter;
  HeartbeatEvent: TLWPTHeartbeatEvent;
  Cache: TLWPTBuildCache;

  function LogIdentity(const AIndex: Integer): string;
  begin
    Result := ObservabilityBuildIdentityNamespace + Man.BuildEntries[AIndex].Name;
  end;

  procedure PrintStart(const AIndex: Integer);
  var
    Event: TLWPTJobEvent;
  begin
    StartTicks[AIndex] := GetTickCount64;
    Event := TLWPTJobEvent.Create(LogIdentity(AIndex), Session.SessionID,
      ojsStarted, 0, 0, Man.BuildEntries[AIndex].Source,
      Session.JobLogReference(LogIdentity(AIndex)));
    try
      Reporter.ReportJob(Event, '', '', AVerbose, StartTicks[AIndex]);
    finally
      Event.Free;
    end;
  end;

  procedure PrintTerminal(const AIndex: Integer);
  var
    Detail, LogOutput, LogReference: string;
    Event: TLWPTJobEvent;
    EventState: TLWPTJobState;
    EventExitCode: Integer;
  begin
    if Reported[AIndex] then Exit;
    if not (States[AIndex] in [besSucceeded, besFailed, besBlocked]) then Exit;
    Reported[AIndex] := True;
    LogOutput := CapturedOutputs[AIndex];
    if (LogOutput = '') and (Errors[AIndex] <> '') then
      LogOutput := Errors[AIndex] + LineEnding;
    LogReference := Session.JobLogReference(LogIdentity(AIndex));
    case States[AIndex] of
      besSucceeded:
        begin
          EventState := ojsPassed;
          EventExitCode := 0;
          Detail := Compiled[AIndex].OutBin;
        end;
      besFailed:
        begin
          EventState := ojsFailed;
          EventExitCode := NormalizeFailureExitCode(
            CompilerExitCodes[AIndex]);
          Detail := '';
        end;
      besBlocked:
        begin
          EventState := ojsSkipped;
          EventExitCode := 0;
          Detail := Errors[AIndex];
        end;
    end;
    Event := TLWPTJobEvent.Create(LogIdentity(AIndex), Session.SessionID,
      EventState, GetTickCount64 - StartTicks[AIndex], EventExitCode, Detail,
      LogReference);
    try
      Reporter.ReportJob(Event, LogOutput, Errors[AIndex], AVerbose, 0,
        FailureOutputs[AIndex]);
    finally
      Event.Free;
    end;
  end;

  procedure RunEntryPostBuild(const AIndex: Integer);
  begin
    HookEnvironment := LinkFileEnvironment(Compiled[AIndex].LinkMap,
      Compiled[AIndex].Request.BuildRequest.Outputs.ObjectDirectory);
    AppendStrings(HookEnvironment, [
      BUILD_ENTRY_ENV + '=' + Compiled[AIndex].Name,
      BUILD_OUTPUT_ENV + '=' + Compiled[AIndex].CandidateBin,
      BUILD_PUBLIC_OUTPUT_ENV + '=' + Compiled[AIndex].OutBin]);
    RunHooksWithEnvironment('postbuild:' + Man.BuildEntries[AIndex].Name,
      Compiled[AIndex].PostBuild, ProjectRoot, ResolveTmpDir(Man),
      HookEnvironment, Session.SessionRoot, BuildHookContext(ModeStr,
        Compiled[AIndex].Request.BuildRequest.Target));
  end;

  function AcquireWorkerLease: TLWPTWorkerLease;
  var
    LastWaitReport, WaitStartedAt, WaitTick: QWord;
    WaitEvent: TLWPTHeartbeatEvent;
  begin
    Result := nil;
    WaitStartedAt := GetTickCount64;
    LastWaitReport := WaitStartedAt;
    while Result = nil do
    begin
      { Keep one ticket for the whole wait, as the build scheduler's polls do. }
      Result := WorkerSession.PollAcquire(100);
      if Assigned(Result) then Break;
      WaitTick := GetTickCount64;
      if WaitTick - LastWaitReport >=
         Reporter.HeartbeatIntervalMilliseconds then
      begin
        WaitEvent := TLWPTHeartbeatEvent.Create('build:postbuild-capacity',
          Session.SessionID, WaitTick - WaitStartedAt);
        try
          Reporter.ReportWaitHeartbeat(WaitEvent,
            'waiting for postbuild worker capacity', WaitTick);
        finally
          WaitEvent.Free;
        end;
        LastWaitReport := WaitTick;
      end;
    end;
  end;

  procedure RunEntryPostBuildWithLease(const AIndex: Integer);
  var
    PostBuildLease: TLWPTWorkerLease;
  begin
    if Length(Compiled[AIndex].PostBuild) = 0 then Exit;
    PostBuildLease := AcquireWorkerLease;
    try
      RunEntryPostBuild(AIndex);
    finally
      PostBuildLease.Free;
    end;
  end;

  procedure RunWholePostBuildWithLease(const AHooks: THookArray);
  var
    PostBuildLease: TLWPTWorkerLease;
  begin
    if Length(AHooks) = 0 then Exit;
    PostBuildLease := AcquireWorkerLease;
    try
      RunHooks('postbuild', AHooks, ProjectRoot, ResolveTmpDir(Man),
        Session.SessionRoot,
        BuildHookContext(ModeStr, Default(TLWPTTarget)));
    finally
      PostBuildLease.Free;
    end;
  end;

  procedure FinalizeEntry(const AIndex: Integer;
    const ARunPostBuild: Boolean);
  var
    FinalizationLease: TLWPTWorkerLease;
    EntryReceipt: TLWPTPublishedBuild;
  begin
    FinalizationLease := nil;
    try
      FinalizationLease := AcquireWorkerLease;
      try
        if ARunPostBuild then RunEntryPostBuild(AIndex);
        PublicationRequest := Compiled[AIndex].Request;
        CurrentCompilerCapabilities := EntryDrivers[AIndex].ProbeCapabilities(
          PublicationRequest.BuildRequest.Target, True);
        EnsureBuildRequestCompatible(PublicationRequest.BuildRequest,
          CurrentCompilerCapabilities);
        EntryReceipt := nil;
        if AIndex = RunIndex then
        begin
          RequireRunnableBuild(PublicationRequest.BuildRequest);
          EntryReceipt := Receipt;
        end;
        CheckWatchCancellation;
        PublicationResult := PublishBuildArtifact(
          Compiled[AIndex].ProjectRoot, Compiled[AIndex].CandidateBin,
          Compiled[AIndex].OutBin, Compiled[AIndex].Fingerprint,
          AManifestPath, Compiled[AIndex].CfgPath, LOCKFILE,
          Compiled[AIndex].ModulesPath, PublicationRequest,
          Session.SessionsRoot, EntryReceipt);
        if PublicationResult = bprStale then
        begin
          States[AIndex] := besFailed;
          Errors[AIndex] := 'inputs changed during compilation; private '
            + 'result was not published';
          Inc(Failed);
        end
        else
        begin
          if UseCache and Assigned(Cache)
             and (Compiled[AIndex].CacheFingerprint <> '') then
            try
              UnitDetails := '';
              StoreUnitCandidate(Cache, Compiled[AIndex].UnitCandidate, CapturedOutputs[AIndex],
                UnitDetails);
              if AVerbose then CapturedOutputs[AIndex] := CapturedOutputs[AIndex] + UnitDetails;
              { A program without a snapshot still leaves reusable units. }
              if Compiled[AIndex].CacheSnapshot <> '' then
              begin
                if Cache.Store(Compiled[AIndex].CacheFingerprint,
                     Compiled[AIndex].CacheSnapshot,
                     Compiled[AIndex].CacheKind,
                     Compiled[AIndex].CacheUnixMode) then
                  CapturedOutputs[AIndex] := CapturedOutputs[AIndex]
                    + 'cache stored: ' + Compiled[AIndex].CacheFingerprint
                    + LineEnding
                else
                  CapturedOutputs[AIndex] := CapturedOutputs[AIndex]
                    + 'cache store skipped: shared cache budget cannot admit '
                    + 'the complete result' + LineEnding;
              end;
            except
              on E: Exception do
                CapturedOutputs[AIndex] := CapturedOutputs[AIndex]
                  + 'cache store skipped: unavailable' + LineEnding;
            end;
          States[AIndex] := besSucceeded;
          Inc(Built);
        end;
      except
        on E: Exception do
        begin
          States[AIndex] := besFailed;
          Errors[AIndex] := E.Message;
          Inc(Failed);
        end;
      end;
    finally
      FreeAndNil(Compiled[AIndex].ProducerLease);
      FinalizationLease.Free;
    end;
  end;

  procedure StopAndFreeJobs;
  var
    AcknowledgementDeadline, DescendantDeadline: QWord;
    CancellationFailure: string;
    CancellationStarted: array of Boolean;
    JobIndex: Integer;
  begin
    CancellationFailure := '';
    SetLength(CancellationStarted, Length(Jobs));
    TLWPTProcessTree.NewTerminationDeadlines(DescendantDeadline,
      AcknowledgementDeadline);
    for JobIndex := 0 to High(Jobs) do
      if Assigned(Jobs[JobIndex])
         and (not Jobs[JobIndex].IsDone) then
      begin
        Jobs[JobIndex].BeginCancel(DescendantDeadline,
          AcknowledgementDeadline);
        CancellationStarted[JobIndex] := True;
      end;
    for JobIndex := 0 to High(Jobs) do
      if CancellationStarted[JobIndex] then
        Jobs[JobIndex].CompleteCancel;
    for JobIndex := 0 to High(Jobs) do
      if Assigned(Jobs[JobIndex]) then
      begin
        Jobs[JobIndex].WaitFor;
        if Jobs[JobIndex].CancellationError <> '' then
        begin
          if States[JobIndex] <> besFailed then Inc(Failed);
          States[JobIndex] := besFailed;
          Errors[JobIndex] := Jobs[JobIndex].CancellationError;
          if CancellationFailure = '' then
            CancellationFailure := Jobs[JobIndex].CancellationError;
        end;
        FreeAndNil(Jobs[JobIndex]);
      end;
    if CancellationFailure <> '' then
      raise ELWPTError.Create(CancellationFailure);
  end;
begin
  StartedAt := GetTickCount64;
  UseCache := AUseCache;
  Built := 0;
  Failed := 0;
  Skipped := 0;
  Result := 1;
  CompilerSelection := nil;
  Reporter := nil;
  Cache := nil;
  RunIndex := -1;
  Receipt := nil;
  ProgramStarted := False;
  try
    try
      if not FileExists(AManifestPath) then
        raise EManifestError.CreateFmt(
          'manifest not found at %s', [AManifestPath]);
      Man := LoadManifestSnapshot(AManifestPath, ManifestContentHash);
      if ARun then RunIndex := RunEntryIndex(Man.BuildEntries, AEntryNames);
      Failed := ChooseBuild(AManifestPath, Man, AEntryNames, Selected);
      if Failed > 0 then Exit(1);
      if ARun then Receipt := TLWPTPublishedBuild.Create;
      ProjectRoot := ExtractFileDir(ExpandFileName(AManifestPath));
      CompilerSelection := TLWPTCompilerSelection.Create(Man, ProjectRoot, ACompilerHost);
      SetLength(EntryDrivers, Length(Man.BuildEntries));
      for i := 0 to High(Man.BuildEntries) do
        if Selected[i] then
          EntryDrivers[i] := CompilerSelection.DriverFor(
            Man.BuildEntries[i].CompilerProfile);
      if ARun then
        CheckConfiguredTarget(Man.BuildEntries[RunIndex], EntryDrivers[RunIndex]);
      if AUseCache then
        try
          Cache := TLWPTBuildCache.CreateDefault;
        except
          { ADR-0036: an unavailable cache, an untrusted root included,
            is a warning and an uncached run, never a failure. }
          on E: Exception do
          begin
            Cache := nil;
            WriteLn(ErrOutput, 'warning: shared build cache is unavailable: ',
              E.Message, '; building without it');
          end;
        end;

  SelectedCount := 0;
  for i := 0 to High(Selected) do
    if Selected[i] then Inc(SelectedCount);
  ModeStr := '';
  for i := 0 to High(Man.BuildEntries) do
    if Selected[i] then
    begin
      if ModeStr <> '' then ModeStr := ModeStr + ', ';
      ModeStr := ModeStr + Man.BuildEntries[i].Name;
    end;
  WriteLn('build entries: ', ModeStr);
  if AVerbose then
    WriteLn('discovered ', SelectedCount, ' build entry(s)');

  if ARelease then ModeStr := BUILD_MODE_RELEASE else ModeStr := BUILD_MODE_DEV;
  MaxJobs := SelectedCount;
  if (AJobs > 0) and (AJobs < MaxJobs) then MaxJobs := AJobs;
  if MaxJobs < 1 then MaxJobs := 1;
  WriteLn('build mode: ', ModeStr);
  if AVerbose and AClean then WriteLn('build clean: yes');
  Session := TLWPTBuildSession.Create(ProjectRoot,
    ResolveBuildSessionsRoot(ProjectRoot, ResolveSessionsDir(Man),
      GetCurrentDir));
  try
    for i := 0 to High(EntryDrivers) do
      if Assigned(EntryDrivers[i]) then
      begin
        EntryDrivers[i].SessionRoot := Session.SessionRoot;
        EntryDrivers[i].ProbeLogger := Session.WriteCompilerProbeLog;
      end;
    Reporter := TLWPTProgressReporter.Create(Session, lpsBuild, AVerbose);
    if AVerbose then
      WriteLn('build session: ', Session.SessionID, ' (',
        Session.SessionReference, ')');
    { --clean means a forced compile in fresh private staging. It never
      deletes the last successful public output or another live session. }
    { Hooks may read the version include, and one that cleans generated
      files must not leave the compile without it. }
    GenerateVersionInclude(ProjectRoot, Man);
    if Length(Man.PreBuild) > 0 then
    begin
      RunHooks('prebuild', Man.PreBuild, ProjectRoot, ResolveTmpDir(Man),
        Session.SessionRoot,
        BuildHookContext(ModeStr, Default(TLWPTTarget)));
      GenerateVersionInclude(ProjectRoot, Man, False);
    end;
    if (Length(Man.PreBuild) > 0) or (Man.VersionIncOut <> '') then
      RefreshWatchInputs(UseCache);

    SetLength(SelectedOutputs, Length(Man.BuildEntries));
    Running := 0;
    Completed := 0;
    HasEdges := SelectedGraphHasEdges(Man.BuildEntries, Selected);
    SetLength(States, Length(Man.BuildEntries));
    SetLength(Jobs, Length(Man.BuildEntries));
    SetLength(BuildResults, Length(Man.BuildEntries));
    SetLength(CompilerExitCodes, Length(Man.BuildEntries));
    SetLength(Compiled, Length(Man.BuildEntries));
    SetLength(CapturedOutputs, Length(Man.BuildEntries));
    SetLength(FailureOutputs, Length(Man.BuildEntries));
    SetLength(Errors, Length(Man.BuildEntries));
    SetLength(StartTicks, Length(Man.BuildEntries));
    SetLength(Reported, Length(Man.BuildEntries));
    Reporter.StartHeartbeatClock(StartedAt, GetTickCount64);
    for i := 0 to High(Man.BuildEntries) do
      if Selected[i] then States[i] := besPending
      else States[i] := besUnselected;
    for i := 0 to High(Man.BuildEntries) do
      if Selected[i] then Reporter.RegisterJob(LogIdentity(i),
        Man.BuildEntries[i].Name);

    WorkerSession := TLWPTWorkerBudgetSession.Create(
      NewWorkerSessionId, MaxJobs);
    try
      { A delegated nested invocation owns exactly one transferred lease,
        regardless of its local --jobs ceiling. Honour the coordinator's
        effective request so a second ready entry waits instead of trying
        to acquire beyond the inherited grant. }
      MaxJobs := WorkerSession.RequestedWorkers;
      if AVerbose then
      begin
        WriteLn('build jobs: ', MaxJobs);
        WriteLn('effective workers: ', MaxJobs);
      end;
      try
        while Completed < SelectedCount do
        begin
          CheckWatchCancellation;
          MadeProgress := False;
          AwaitingCapacity := False;

          for i := 0 to High(Man.BuildEntries) do
            if (States[i] = besPending)
               and FailedDependency(Man.BuildEntries[i], Man.BuildEntries, States,
                 DependencyName) then
            begin
              States[i] := besBlocked;
              Errors[i] := 'blocked by failed prerequisite "'
                + DependencyName + '"';
              Inc(Skipped);
              Inc(Completed);
              StartTicks[i] := GetTickCount64;
              PrintTerminal(i);
              MadeProgress := True;
            end;

          for i := 0 to High(Man.BuildEntries) do
          begin
            CheckWatchCancellation;
            if Running >= MaxJobs then Break;
            if (States[i] <> besPending)
               or not DependenciesSucceeded(Man.BuildEntries[i], Man.BuildEntries,
                 States) then Continue;
            { Never block the scheduler waiting for a machine slot: an
              already-running entry may be the work that returns it. }
            Lease := WorkerSession.PollAcquire;
            if not Assigned(Lease) then
            begin
              AwaitingCapacity := True;
              Break;
            end;
            try
              try
                PrintStart(i);
                if Length(Man.BuildEntries[i].PreBuild) > 0 then
                begin
                  RunHooks('prebuild:' + Man.BuildEntries[i].Name,
                    Man.BuildEntries[i].PreBuild, ProjectRoot,
                    ResolveTmpDir(Man), Session.SessionRoot,
                    BuildHookContext(ModeStr, PreBuildTarget(Man,
                      Man.BuildEntries[i], ProjectRoot, Session,
                      ACompilerHost)));
                  RefreshWatchInputs(UseCache);
                end;
                { A default-target probe can run the compiler. Its wrapper
                  may itself come from a prerequisite or this entry's hook. }
                Plan := PlanBuildEntry(Man, i, CompilerSelection,
                  EntryDrivers[i], SelectedOutputs);
                { A static query fills unspecified dimensions from the host.
                  Check the actual default here. A compiler probe cannot
                  run before the hooks that prepare its wrapper. }
                if Watching and not Man.BuildEntries[i].HasTarget and
                  not MatchesWatchHost(EntryDrivers[i], Plan.Request.Target) then
                  RequireFullWatchBuild;
                if i = RunIndex then
                begin
                  RequireRunnableBuild(Plan.Request);
                  CheckProgramSource(ProjectRoot, Plan.Request.Inputs.EntryPoint);
                end
                else CheckEntryKind(ProjectRoot, Man.BuildEntries[i]);
                Jobs[i] := TLWPTBuildJob.Create(AManifestPath, Man,
                  ManifestContentHash, Man.BuildEntries[i], Plan, ARelease, AClean,
                  Session, WorkerSession, Lease, EntryDrivers[i], Cache,
                  UseCache, AVerbose);
                Lease := nil;
                States[i] := besRunning;
                Inc(Running);
                try
                  Jobs[i].Start;
                except
                  { A never-started thread cannot release its lease in
                    Execute or report through the IsDone poll. Return the
                    scheduler slot and free the job (its destructor frees
                    the still-attached lease); the outer handler records
                    the failure. }
                  Dec(Running);
                  FreeAndNil(Jobs[i]);
                  raise;
                end;
              finally
                Lease.Free;
              end;
            except
              on E: Exception do
              begin
                MarkWatchSetupError;
                States[i] := besFailed;
                CompilerExitCodes[i] := ObservabilityInternalErrorExitCode;
                Errors[i] := E.Message;
                Inc(Failed);
                Inc(Completed);
                PrintTerminal(i);
              end;
            end;
            MadeProgress := True;
          end;

          if not AwaitingCapacity then WorkerSession.CancelPendingAcquire;

          for i := 0 to High(Jobs) do
            if Assigned(Jobs[i]) and Jobs[i].IsDone then
            begin
              Jobs[i].WaitFor;
              CapturedOutputs[i] := Jobs[i].CapturedOutput;
              FailureOutputs[i] := Jobs[i].FailureOutput;
              BuildResults[i] := Jobs[i].BuildResult;
              CompilerExitCodes[i] := Jobs[i].CompilerExitCode;
              if Jobs[i].Succeeded then
              begin
                Compiled[i] := Jobs[i].TakeCompiled;
                States[i] := besCompiled;
                Reporter.MarkJobInactive(LogIdentity(i));
              end
              else
              begin
                States[i] := besFailed;
                Errors[i] := BuildResultErrorMessage(BuildResults[i]);
                if Errors[i] = '' then Errors[i] := Jobs[i].ErrorMessage;
                Inc(Failed);
              end;
              FreeAndNil(Jobs[i]);
              Dec(Running);
              Inc(Completed);
              if States[i] = besCompiled then
                if HasEdges then
                begin
                  FinalizeEntry(i, True);
                  PrintTerminal(i);
                end
                else
                  try
                    RunEntryPostBuildWithLease(i);
                  except
                    on E: Exception do
                    begin
                      States[i] := besFailed;
                      Errors[i] := E.Message;
                      Inc(Failed);
                      PrintTerminal(i);
                    end;
                  end;
              if States[i] = besFailed then PrintTerminal(i);
              MadeProgress := True;
            end;

          NowTick := GetTickCount64;
          if Reporter.HeartbeatDue(NowTick) then
          begin
            HeartbeatEvent := TLWPTHeartbeatEvent.Create('build',
              Session.SessionID, NowTick - StartedAt);
            try
              Reporter.ReportHeartbeat(HeartbeatEvent);
            finally
              HeartbeatEvent.Free;
            end;
          end;
          if not MadeProgress then Sleep(10);
        end;
      except
        StopAndFreeJobs;
        raise;
      end;

      { With no dependency edges, retain ADR-0020's whole-build postbuild
        gate and publish only after every private candidate succeeds. }
      if (not HasEdges) and (Failed = 0) then
      begin
        WholePostBuild := Man.PostBuild;
        for i := 0 to High(Man.BuildEntries) do
          if States[i] = besCompiled then
            WholePostBuild := RetargetPostBuildHooks(WholePostBuild,
              Compiled[i].OutBin, DeclaredOutputBase(Man.BuildEntries[i]),
              Compiled[i].CandidateBin);
        RunWholePostBuildWithLease(WholePostBuild);
        for i := 0 to High(Man.BuildEntries) do
          if States[i] = besCompiled then
          begin
            FinalizeEntry(i, False);
            PrintTerminal(i);
          end;
      end
      else if HasEdges and (Failed = 0) then
        { Graph builds publish prerequisites before dependants start. The
          once-per-build posthook therefore observes the published outputs. }
        try
          RunWholePostBuildWithLease(Man.PostBuild);
        except
          on E: Exception do
          begin
            Inc(Failed);
            WriteLn(ErrOutput, '  whole-build postbuild failed after '
              + 'graph publication: ', E.Message);
          end;
        end;
    finally
      try
        StopAndFreeJobs;
      finally
        for i := 0 to High(Compiled) do
          FreeAndNil(Compiled[i].ProducerLease);
        WorkerSession.Free;
      end;
    end;

    { Any candidate withheld by the whole-build publication gate is a
      deterministic skip, not a second copy of the entry that failed. }
    for i := 0 to High(Man.BuildEntries) do
      if Selected[i] and (States[i] = besCompiled) then
      begin
        States[i] := besBlocked;
        Errors[i] := 'compiled; not published because the build failed';
        Inc(Skipped);
        PrintTerminal(i);
      end;
    Result := Ord(Failed <> 0);
    Session.Finish(Failed = 0,
      IntToStr(Failed) + ' build entry(s) failed or became stale');
    for i := 0 to Session.CleanupWarnings.Count - 1 do
      WriteLn(ErrOutput, PROGRAM_NAME, ' build: warning: ',
        Session.CleanupWarnings[i]);
  finally
    Reporter.Free;
    Session.Free;
  end;
      if (Result = 0) and ARun then
      begin
        CheckWatchCancellation;
        Result := RunPublishedBuild(Receipt, AArguments, AForwardedTail);
        MarkWatchProgramExit;
        ProgramStarted := True;
      end;
    except
      on E: Exception do
      begin
        Result := 1;
        if not WatchCancelled then Inc(Failed);
        raise;
      end;
    end;
  finally
    Receipt.Free;
    Cache.Free;
    CompilerSelection.Free;
    if not WatchCancelled then
    begin
      if Result = 0 then ModeStr := 'PASS' else ModeStr := 'FAIL';
      Write('RESULT ', ModeStr, ' (', Built, ' built, ', Failed,
        ' failed, ', Skipped, ' skipped');
      if ProgramStarted then Write('; program exit ', Result);
      if AVerbose then Write('; elapsed ',
        FormatElapsedMilliseconds(GetTickCount64 - StartedAt));
      WriteLn(')');
    end;
  end;
end;

end.

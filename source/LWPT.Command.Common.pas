{ LWPT.Command.Common — shared command helpers. }
unit LWPT.Command.Common;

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
  LWPT.HookRuns,
  LWPT.Manifest,
  LWPT.ToolProcess;

{ Exit code of a finished TProcess, tolerant of which call reaped it.
  On Unix (FPC 3.2.2) WaitOnExit stores the already-decoded exit code,
  and ExitCode then re-applies wifexited/wexitstatus to that value —
  most nonzero exits (and every signal death) collapse to 0. When a
  Running poll reaps the child instead, the raw waitpid status is
  stored and ExitCode decodes correctly, so which value is trustworthy
  depends on a race. ExitStatus returns the stored word verbatim, so
  genuine failure is nonzero there on either path. Prefer ExitCode
  (correct on Windows and on the raw-status path), and trust ExitStatus
  whenever ExitCode claims success but the stored status disagrees. }
function  NormalisedExitCode(const AProcess: TProcess): Integer;
function  IsAbsoluteFilesystemPath(const APath: string): Boolean;
function  PatternHasGlob(const APattern: string): Boolean;
function  StaticGlobPrefix(const APattern: string): string;
function  ResolveProjectPath(const AProjectRoot, APath: string): string;
function  ResolveRunnableCommand(const AProjectRoot,
  ACommand: string): string;

const
  { What a build or test hook runs for. The target variables are empty when
    no single target applies or the compiler cannot name it yet. }
  BUILD_MODE_ENV = PROJECT_NAME + '_BUILD_MODE';
  BUILD_TARGET_OS_ENV = PROJECT_NAME + '_BUILD_TARGET_OS';
  BUILD_TARGET_ARCHITECTURE_ENV = PROJECT_NAME + '_BUILD_TARGET_ARCHITECTURE';
  BUILD_TARGET_ABI_ENV = PROJECT_NAME + '_BUILD_TARGET_ABI';
  BUILD_TARGET_ENVIRONMENT_ENV = PROJECT_NAME + '_BUILD_TARGET_ENVIRONMENT';
  { The program a hook of one entry or test program runs on. }
  BUILD_ENTRY_ENV = PROJECT_NAME + '_BUILD_ENTRY';
  BUILD_OUTPUT_ENV = PROJECT_NAME + '_BUILD_OUTPUT';
  BUILD_PUBLIC_OUTPUT_ENV = PROJECT_NAME + '_BUILD_PUBLIC_OUTPUT';

type
  PLWPTCompilerInput = ^TLWPTCompilerInput;
  TLWPTCompilerInput = record
    UnitViewKey, StandardInput: string;
    ProjectSearch: TLWPTProjectSearchState;
  end;

{ The mode and what it defines, the same for a build and for a test. }
procedure SetBuildMode(var ARequest: TLWPTBuildRequest; const ARelease: Boolean);
function ConfigureProjectSearch(var ARequest: TLWPTBuildRequest;
  const AConfigurationFile: string; const ADriver: TLWPTCompilerDriver;
  const APascalSource: Boolean): TLWPTProjectSearchState;
function ConfigurePascalSourceInputs(var ARequest: TLWPTBuildRequest;
  const AUnitPaths, AExtraArguments: array of string;
  const AConfigurationFile: string; const ADriver: TLWPTCompilerDriver): TLWPTProjectSearchState;
function  CreatePascalCompilerProcess(const ASrcFile: string;
  const AUnitPaths, AExtraArguments: array of string; out AOutBin: string;
  out ARequest: TLWPTBuildRequest; const ABuildRoot: string;
  const ADriver: TLWPTCompilerDriver; const ARelease: Boolean = False;
  const AConfigurationFile: string = CFG_FILE;
  const AInput: PLWPTCompilerInput = nil): TProcess;
procedure AddDeclaredOutputs(const AMan: TManifest;
  const ASelection: TLWPTCompilerSelection; const AProfile, ADefaultOS: string;
  var APaths: TStringArray);
procedure AppendHookOutputs(const AHooks: THookArray; var APaths: TStringArray);
procedure AppendCompilerEnvironmentSearchPaths(
  var AUnitPaths, AIncludePaths: TStringArray);
{ True when AHook must run: it declares no staleness gate (inputs plus
  output), its output is missing, an input is not older than the output,
  or the inputs or output differ in content from the last successful run's
  record. Times are compared at full filesystem resolution; see HookIsStale
  in the implementation for why an input as new as the output counts as
  stale, and why times alone are not enough. AInputDigest receives the
  digest of the resolved inputs for RecordHookRun ('' when ungated).
  AContext, the mode and target the command is given, is part of the
  declaration the record is made for. }
function  HookIsStale(const AHook: THook;
  const AProjectRoot: string): Boolean; overload;
function  HookIsStale(const AHook: THook; const AProjectRoot: string;
  out AInputDigest: string; const AContext: TStringArray = nil): Boolean;
  overload;
function  HookOutputCoordinationPath(const APath: string): string;
{ Registers a run of AHook's output that is about to start (#442), or
  returns nil for a hook that keeps no record: an ungated hook, or a
  postbuild output retargeted to its session's private candidate. The
  command's environment must carry the result's ChildEnvironment. Raises
  when the run cannot be registered. The caller frees the result. }
function  BeginHookRun(const AHook: THook;
  const AProjectRoot: string): TLWPTHookRun;
{ Records that AHook just succeeded on inputs with AInputDigest (taken
  before it ran), together with the content of the output it left. The
  record is staged through ATmpRoot, the project's temporary root (the
  manifest's resolved tmp-dir). ARun, the run BeginHookRun registered, is
  finished after the output is read, and nothing is recorded when another
  run of the same output overlapped it. }
procedure RecordHookRun(const AHook: THook;
  const AProjectRoot, ATmpRoot, AInputDigest: string;
  ARun: TLWPTHookRun = nil; const AContext: TStringArray = nil);
function RunPublishedBuild(const AReceipt: TLWPTPublishedBuild;
  const AArgs: array of string; const AForwardedTail: UnicodeString): Integer;
function  RunUserTask(const ATask: THook;
  const AProjectRoot, ATmpRoot: string): Integer;
{ The watcher must continue observing expressions with no current matches.
  Normal hook execution still requires every expression to match. }
function CollectHookInputs(const AHook: THook; const AProjectRoot: string;
  const AAllowMissing: Boolean = False): TStringList;
{ The unstarted command of AHook. AEnvironment replaces inherited entries
  of the same names. The caller frees the result. }
function CreateHookProcess(const AHook: THook; const AProjectRoot: string;
  const AEnvironment: array of string; const ASessionRoot: string):
  TLWPTToolProcess;
{ The environment entries that tell a hook its mode and target. }
function BuildHookContext(const AMode: string;
  const ATarget: TLWPTTarget): TStringArray;
{ A gated hook runs again when AContext differs from its last run's.
  AEnvironment may name session-private paths and never affects that. }
procedure RunHooks(const APhase: string; const AHooks: THookArray;
  const AProjectRoot, ATmpRoot: string; const ASessionRoot: string = '';
  const AContext: TStringArray = nil);
procedure RunHooksWithEnvironment(const APhase: string;
  const AHooks: THookArray; const AProjectRoot, ATmpRoot: string;
  const AEnvironment: array of string; const ASessionRoot: string = '';
  const AContext: TStringArray = nil);

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  LWPT.BuildOutput,
  LWPT.CompilerDriver.FPC,
  LWPT.CompilerOptions,
  LWPT.UnitView,
  LWPT.OutputRenderer,
  LWPT.ProcessRunner,
  LWPT.ProcessTree,
  LWPT.ProgramProcess,
  LWPT.WatchState;

procedure CaptureSilentProcessChunk(const AData: RawByteString;
  const AStandardError: Boolean);
begin
  if AStandardError then CaptureSilentChildOutput('', AData)
  else CaptureSilentChildOutput(AData, '');
end;

function NormalisedExitCode(const AProcess: TProcess): Integer;
begin
  Result := AProcess.ExitCode;
  if (Result = 0) and (AProcess.ExitStatus <> 0) then
    Result := AProcess.ExitStatus;
end;

procedure AppendHookOutputs(const AHooks: THookArray; var APaths: TStringArray);
var
  Hook: THook;
begin
  for Hook in AHooks do
    if Hook.Output <> '' then
    begin
      SetLength(APaths, Length(APaths) + 1);
      APaths[High(APaths)] := Hook.Output;
    end;
end;

procedure AddDeclaredOutputs(const AMan: TManifest;
  const ASelection: TLWPTCompilerSelection; const AProfile, ADefaultOS: string;
  var APaths: TStringArray);
var
  i: Integer;
  Entry: TLWPTBuildEntry;
  TargetOS, Profile, Active: string;
begin
  Active := ASelection.ResolveProfileName(AProfile);
  SetLength(APaths, Length(AMan.BuildEntries));
  for i := 0 to High(AMan.BuildEntries) do
  begin
    { Jobs already dispatched carry their actual driver outputs. }
    if APaths[i] <> '' then Continue;
    Entry := AMan.BuildEntries[i];
    if Entry.HasTarget then TargetOS := Entry.Target.OS
    else
    begin
      Profile := ASelection.ResolveProfileName(Entry.CompilerProfile);
      TargetOS := '';
      if SameText(Active, Profile) then TargetOS := ADefaultOS;
      { Never probe another profile or a blocked entry to guess its suffix.
        When that suffix is unknown, retain every possible input. }
      if (TargetOS = '') and OutputNeedsTarget(Entry) then Continue;
    end;
    APaths[i] := PublishedOutputPath(Entry, TargetOS);
  end;
end;

procedure AppendCompilerEnvironmentSearchPaths(
  var AUnitPaths, AIncludePaths: TStringArray);
var
  Raw, Part: string;
  StartAt, i, Count: Integer;
begin
  Raw := GetEnvironmentVariable(PROJECT_NAME + '_FPC_UNIT_PATHS');
  if Raw = '' then Exit;
  StartAt := 1;
  for i := 1 to Length(Raw) + 1 do
    if (i > Length(Raw)) or (Raw[i] = PathSeparator) then
    begin
      Part := Copy(Raw, StartAt, i - StartAt);
      if Part <> '' then
      begin
        Count := Length(AUnitPaths);
        SetLength(AUnitPaths, Count + 1);
        AUnitPaths[Count] := Part;
        Count := Length(AIncludePaths);
        SetLength(AIncludePaths, Count + 1);
        AIncludePaths[Count] := Part;
      end;
      StartAt := i + 1;
    end;
end;

procedure SetBuildMode(var ARequest: TLWPTBuildRequest; const ARelease: Boolean);
begin
  ARequest.Mode := BuildModeName(ARelease);
  if ARelease then AppendStrings(ARequest.Inputs.Defines, ['PRODUCTION']);
end;

function ConfigureProjectSearch(var ARequest: TLWPTBuildRequest;
  const AConfigurationFile: string; const ADriver: TLWPTCompilerDriver;
  const APascalSource: Boolean): TLWPTProjectSearchState;
var
  Content: string;
  Lines: TStringList;
  FPC, Directives: Boolean;

  function IncludedOptions: string;
  var
    Arguments: TStringArray;
    Options: TLWPTCompilerInvocationOptions;
    Files: TLWPTOptionFiles;
  begin
    { Include release defines, profile arguments and user flags through
      the same translation that describes the actual operation. }
    if APascalSource then Options := PascalSourceCompilerInvocationOptions(AConfigurationFile)
    else Options := BuildCompilerInvocationOptions(AConfigurationFile, False);
    Arguments := ADriver.InvocationArguments(TLWPTFPCCompilerDriver(ADriver).InputArguments(
      ARequest, Options));
    Files := CaptureCompilerOptions(GetCurrentDir, Arguments, ARequest);
    Result := GeneratedOptions(CompilerSearch(ARequest, Arguments, Files),
      AConfigurationFile);
  end;
begin
  Result := Default(TLWPTProjectSearchState);
  { External drivers also use cuNative, but their request protocol
    passes no FPC response file. Keep every serialized root for them. }
  FPC := ADriver is TLWPTFPCCompilerDriver;
  if (FPC or APascalSource) and (AConfigurationFile <> '') then
  begin
    Result.FileState := CaptureInputFile(GetCurrentDir, AConfigurationFile, Content);
    if Result.FileState <> 'missing' then
    begin
      Lines := TStringList.Create;
      try
        Lines.Text := Content;
        Directives := HasConfigurationDirectives(Lines);
        if FPC and (GeneratedSearchPaths(Lines) or Directives) then
        begin
          if Directives then
          begin
            Result.CheckIncludes := True;
            Result.GeneratedOptions := IncludedOptions;
            Lines.Text := Result.GeneratedOptions;
          end;
          RemoveGeneratedPaths(Lines, ARequest.Inputs.UnitPaths,
            ARequest.Inputs.IncludePaths);
        end
        else if not FPC and APascalSource and not Directives then
        begin
          InlineSearchOrder(Lines);
          AppendUnitDirsFromOptions(Lines, ARequest.Inputs.UnitPaths);
          AppendUnitDirsFromOptions(Lines, ARequest.Inputs.IncludePaths);
        end;
      finally
        Lines.Free;
      end;
    end;
  end;
  { Explicit environment paths are separate even when the project names
    the same directory. They take priority over response-file options. }
  AppendCompilerEnvironmentSearchPaths(ARequest.Inputs.UnitPaths,
    ARequest.Inputs.IncludePaths);
end;

function ConfigurePascalSourceInputs(var ARequest: TLWPTBuildRequest;
  const AUnitPaths, AExtraArguments: array of string;
  const AConfigurationFile: string; const ADriver: TLWPTCompilerDriver): TLWPTProjectSearchState;
var
  i: Integer;
begin
  SetLength(ARequest.Inputs.UnitPaths, Length(AUnitPaths));
  SetLength(ARequest.Inputs.IncludePaths, Length(AUnitPaths));
  for i := 0 to High(AUnitPaths) do
  begin
    ARequest.Inputs.UnitPaths[i] := AUnitPaths[i];
    ARequest.Inputs.IncludePaths[i] := AUnitPaths[i];
  end;
  SetLength(ARequest.Inputs.ExtraArguments, Length(AExtraArguments));
  for i := 0 to High(AExtraArguments) do
    ARequest.Inputs.ExtraArguments[i] := AExtraArguments[i];
  Result := ConfigureProjectSearch(ARequest, AConfigurationFile, ADriver, True);
end;

function CreatePascalCompilerProcess(const ASrcFile: string;
  const AUnitPaths, AExtraArguments: array of string; out AOutBin: string;
  out ARequest: TLWPTBuildRequest; const ABuildRoot: string;
  const ADriver: TLWPTCompilerDriver; const ARelease: Boolean;
  const AConfigurationFile: string; const AInput: PLWPTCompilerInput): TProcess;
var
  Invocation: TLWPTBuildRequest;
  View: TLWPTUnitView;
  ProjectSearch: TLWPTProjectSearchState;
  Options: TLWPTCompilerInvocationOptions;
  Directory: string;
  Arguments: LWPT.Core.TStringArray;
  BuildDir: string;
  Capabilities: TLWPTCompilerCapabilities;
  i: Integer;
  ScanDirs: TStringArray;

  function SourceBuildKey(const APath: string): string;
  begin
    { Keep compiler paths bounded while distinguishing equal basenames and
      sanitisation collisions by the canonical source path. }
    Result := BuildSessionPathKey(ExpandFileName(APath));
  end;

begin
  if not Assigned(ADriver) then
    raise ELWPTCompilerDriverError.Create('compiler driver is required');
  Result := TLWPTToolProcess.Create(nil);
  try
    TLWPTToolProcess(Result).SessionRoot := ADriver.SessionRoot;
    if ABuildRoot <> '' then
      BuildDir := IncludeTrailingPathDelimiter(ABuildRoot)
        + SourceBuildKey(ASrcFile)
    else
      BuildDir := MakeTmpPath(TMP_DIR,
        'script-' + SourceBuildKey(ASrcFile));
    ForceDirectories(BuildDir);
    ForceDirectories(BuildDir + '/units');
    AOutBin := IncludeTrailingPathDelimiter(BuildDir)
             + ChangeFileExt(ExtractFileName(ASrcFile), '');

    { Describe the compilation before the selected driver adapts it. }
    ARequest := ADriver.CreateBuildRequest(ASrcFile, AOutBin);
    AOutBin := ARequest.Outputs.Artifact;
    SetBuildMode(ARequest, ARelease);
    ProjectSearch := ConfigurePascalSourceInputs(ARequest, AUnitPaths, AExtraArguments,
      AConfigurationFile, ADriver);
    ARequest.Outputs.ExecutableDirectory := BuildDir;
    ARequest.Outputs.UnitDirectory := BuildDir + '/units';
    ARequest.Outputs.ObjectDirectory := BuildDir + '/units';
    ValidateBuildRequest(ARequest);
    { A cached discovery result may shape the request, but every concrete
      compile revalidates live capabilities immediately before translation. }
    Capabilities := ADriver.ProbeCapabilities(ARequest.Target, True);
    EnsureBuildRequestCompatible(ARequest, Capabilities);
    ARequest.Compiler.VersionIdentity := Capabilities.VersionIdentity;
    ARequest.Compiler.BuildIdentity := Capabilities.BuildIdentity;
    Options := PascalSourceCompilerInvocationOptions(AConfigurationFile);
    Arguments := ADriver.InvocationArguments(ADriver.BuildArguments(ARequest, Options));
    View := ResolveUnitView(ARequest, ADriver.SearchesProjectRoot,
      Arguments, CaptureCompilerOptions(GetCurrentDir, Arguments, ARequest));
    Directory := ADriver.WorkingDirectory;
    Invocation := PrepareUnitView(View, ARequest, BuildDir, Options, Directory);
    if AInput <> nil then
    begin
      AInput^.UnitViewKey := View.Key;
      AInput^.ProjectSearch := ProjectSearch;
      AInput^.StandardInput := ADriver.BuildStandardInput(Invocation);
    end;
    if (View.Key <> '') or View.HasInstalledView then
    begin
      Arguments := ADriver.InvocationArguments(ADriver.BuildArguments(Invocation, Options));
      PrepareUnitArguments(View, Options, ADriver.ExecutableName, Arguments);
    end;
    Result.Executable := ADriver.ExecutableName;
    if Directory <> '' then Result.CurrentDirectory := Directory;
    for i := 0 to High(Arguments) do
      Result.Parameters.Add(Arguments[i]);

    ScanDirs := View.Paths;
    EnsureCompilerPathBudget(BuildDir + '/units', BuildDir,
      LongestCompiledBaseNameLength(ScanDirs, ASrcFile));
  except
    MarkWatchSetupError;
    Result.Free;
    raise;
  end;
end;

function CompilePascal(const ASrcFile: string; const AUnitPaths: array of string;
  out AOutBin: string; out ABuildResult: TLWPTBuildResult;
  out ARawOutput: string; const ABuildRoot: string): Boolean;
var
  Buffer: array[0..PROCESS_OUTPUT_BUFFER_SIZE - 1] of Byte;
  BytesRead, ExitCode: Integer;
  Driver: TLWPTCompilerDriver;
  P: TProcess;
  Request: TLWPTBuildRequest;
begin
  ABuildResult := DefaultBuildResult;
  ARawOutput := '';
  Driver := TLWPTFPCCompilerDriver.Create;
  try
    P := CreatePascalCompilerProcess(ASrcFile, AUnitPaths, [], AOutBin,
      Request, ABuildRoot, Driver);
    try
      P.Options := [poUsePipes, poStderrToOutPut];
      ExecuteUnmanagedProcess(P);
      repeat
        BytesRead := P.Output.Read(Buffer[0], SizeOf(Buffer));
        if BytesRead > 0 then
          AppendRawBytes(ARawOutput, Buffer[0], BytesRead);
      until BytesRead <= 0;
      P.WaitOnExit;
      ExitCode := NormalisedExitCode(P);
      ABuildResult := Driver.NormalizeResult(Request, ExitCode, ARawOutput);
      Result := ABuildResult.Success;
    finally
      P.Free;
    end;
  finally
    Driver.Free;
  end;
end;

function IsAbsoluteFilesystemPath(const APath: string): Boolean;
begin
  Result := (APath <> '') and (APath[1] in ['/', '\']);
  if not Result then
    Result := (Length(APath) >= 3) and (APath[2] = ':')
      and (APath[3] in ['/', '\']);
end;

function ResolveProjectPath(const AProjectRoot, APath: string): string;
begin
  if IsAbsoluteFilesystemPath(APath) then Exit(ExpandFileName(APath));
  Result := ExpandFileName(IncludeTrailingPathDelimiter(AProjectRoot) + APath);
end;

function ResolveRunnableCommand(const AProjectRoot, ACommand: string): string;
{$IFDEF WINDOWS}
var
  SearchPath: string;
{$ENDIF}
begin
  if (Pos('/', ACommand) > 0) or (Pos('\', ACommand) > 0) then
  begin
    Result := ResolveProjectPath(AProjectRoot, ACommand);
    {$IFDEF WINDOWS}
    if (ExtractFileExt(Result) = '') and not FileExists(Result) then
    begin
      if FileExists(Result + '.exe') then Result := Result + '.exe'
      else if FileExists(Result + '.com') then Result := Result + '.com';
    end;
    {$ENDIF}
    Exit;
  end;

  {$IFDEF WINDOWS}
  { A drive-relative command already selects a path. Never replace it
    with an override or search for it on other drives. }
  if ExtractFileDrive(ACommand) <> '' then Exit(ACommand);
  { TProcess.Executable does not apply PATH or PATHEXT when it passes an
    application name directly to CreateProcess. Search only the inherited
    PATH (never the implicit current directory), without involving a shell. }
  if IsInstantFPCCommand(ACommand) then
  begin
    Result := GetEnvironmentVariable(PROJECT_NAME + '_INSTANTFPC');
    if Result <> '' then Exit;
  end;
  SearchPath := GetEnvironmentVariable('PATH');
  Result := FileSearch(ACommand, SearchPath, [sfoStripQuotes]);
  if (Result = '') and (ExtractFileExt(ACommand) = '') then
  begin
    Result := FileSearch(ACommand + '.exe', SearchPath, [sfoStripQuotes]);
    if Result = '' then
      Result := FileSearch(ACommand + '.com', SearchPath, [sfoStripQuotes]);
  end;
  if Result = '' then Result := ACommand;
  {$ELSE}
  { TProcess checks the current directory, then searches PATH. }
  Result := ACommand;
  {$ENDIF}
end;

function PatternHasGlob(const APattern: string): Boolean;
begin
  Result := (Pos('*', APattern) > 0) or (Pos('?', APattern) > 0);
end;

function StaticGlobPrefix(const APattern: string): string;
var
  Segment: string;
  SlashAt, StartAt: Integer;
begin
  Result := '';
  StartAt := 1;
  while StartAt <= Length(APattern) do
  begin
    SlashAt := Pos('/', Copy(APattern, StartAt, MaxInt));
    if SlashAt = 0 then Segment := Copy(APattern, StartAt, MaxInt)
    else Segment := Copy(APattern, StartAt, SlashAt - 1);
    if PatternHasGlob(Segment) then Exit;
    if Result <> '' then Result := Result + '/';
    Result := Result + Segment;
    if SlashAt = 0 then Exit;
    Inc(StartAt, SlashAt);
  end;
end;

procedure CollectGlobFiles(const AProjectRoot, ADirectory, APattern: string;
  const AFiles: TStringList);
var
  Search: TSearchRec;
  FullPath, RelativePath: string;
begin
  if FindFirst(IncludeTrailingPathDelimiter(ADirectory) + '*',
    faAnyFile or faSymLink, Search) <> 0 then Exit;
  try
    repeat
      if (Search.Name = '.') or (Search.Name = '..') then Continue;
      if (Search.Name <> '') and (Search.Name[1] = '.') then Continue;
      FullPath := IncludeTrailingPathDelimiter(ADirectory) + Search.Name;
      if (Search.Attr and faDirectory) <> 0 then
      begin
        if ((Search.Attr and faSymLink) = 0)
           and not IsDirSymlinkOrJunction(FullPath) then
          CollectGlobFiles(AProjectRoot, FullPath, APattern, AFiles);
      end
      else
      begin
        RelativePath := ExtractRelativePath(
          IncludeTrailingPathDelimiter(AProjectRoot), FullPath);
        RelativePath := StringReplace(RelativePath, '\', '/', [rfReplaceAll]);
        if MatchPathGlob(RelativePath, APattern) then AFiles.Add(FullPath);
      end;
    until FindNext(Search) <> 0;
  finally
    FindClose(Search);
  end;
end;

procedure ResolveInputExpression(const AHook: THook;
  const AProjectRoot, AExpression: string; const AFiles: TStringList;
  const AAllowMissing: Boolean);
var
  i: Integer;
  Canonical, Prefix, SearchRoot: string;
  Matches: TStringList;
begin
  Matches := TStringList.Create;
  try
  Canonical := CanonicalPathGlob(AExpression);
  if IsAbsoluteFilesystemPath(Canonical) or (Canonical = '..')
     or (Copy(Canonical, 1, 3) = '../') then
    raise EManifestError.CreateFmt(
      'runnable "%s": input "%s" must be project-root-relative',
      [AHook.Name, AExpression]);
  if not PatternHasGlob(Canonical) then
  begin
    SearchRoot := ResolveProjectPath(AProjectRoot, Canonical);
    if not PathContains(AProjectRoot, SearchRoot) then
      raise EManifestError.CreateFmt(
        'runnable "%s": input "%s" must be project-root-relative',
        [AHook.Name, AExpression]);
    if FileExists(SearchRoot) then Matches.Add(SearchRoot);
  end
  else
  begin
    Prefix := StaticGlobPrefix(Canonical);
    if Prefix = '' then SearchRoot := AProjectRoot
    else
    begin
      SearchRoot := ResolveProjectPath(AProjectRoot, Prefix);
      if not PathContains(AProjectRoot, SearchRoot) then
        raise EManifestError.CreateFmt(
          'runnable "%s": input "%s" must be project-root-relative',
          [AHook.Name, AExpression]);
      if not DirectoryExists(SearchRoot) then
        SearchRoot := ExtractFileDir(SearchRoot);
    end;
    if DirectoryExists(SearchRoot) then
      CollectGlobFiles(AProjectRoot, SearchRoot, Canonical, Matches);
  end;
  if (Matches.Count = 0) and not AAllowMissing then
    raise EManifestError.CreateFmt(
      'runnable "%s": input expression "%s" matched no files',
      [AHook.Name, AExpression]);
  for i := 0 to Matches.Count - 1 do AFiles.Add(Matches[i]);
  finally
    Matches.Free;
  end;
end;

const
  HOOK_RUN_RECORD_DIR = BUILD_SESSIONS_DIR + '/hook-runs';
  HOOK_RUN_RECORD_SCHEMA = 'lwpt-hook-run-v1';
  HOOK_DIGEST_BUFFER_BYTES = 65536;

function HookTextDigest(const AText: string): string;
var
  Bytes: TBytes;
begin
  SetLength(Bytes, Length(AText));
  if Length(AText) > 0 then Move(AText[1], Bytes[0], Length(AText));
  Result := SHA256BytesPrefixed(Bytes);
end;

{ A project-relative path in the record's spelling. Only the platform's
  own separator maps to '/': on Unix a backslash is an ordinary filename
  character, so a\b and a/b stay distinct. }
function HookRecordPath(const APath: string): string;
begin
  Result := APath;
  {$IFDEF MSWINDOWS}
  Result := StringReplace(Result, '\', '/', [rfReplaceAll]);
  {$ENDIF}
end;

{ The record belongs to the output path: one hook writes one output, so
  the number of records stays bounded by the number of gated outputs. It
  lives below the default sessions directory, which repair never sweeps
  (repair reclaims only session directories). A lost record only makes the
  hook run once more. }
function HookRunStatePrefix(const AHook: THook;
  const AProjectRoot: string): string;
var
  Key: string;
begin
  Key := HookTextDigest(HookRecordPath(AHook.Output));
  Result := ResolveProjectPath(AProjectRoot, HOOK_RUN_RECORD_DIR) + '/'
    + Copy(Key, Length('sha256:') + 1, 32);
end;

function HookRunRecordPath(const AHook: THook;
  const AProjectRoot: string): string;
begin
  Result := HookRunStatePrefix(AHook, AProjectRoot) + '.record';
end;

{ The declaration the record was made for. A changed command, argument,
  input expression, output, mode or target makes an older record
  inapplicable. Every field is length-prefixed, so no field can spell
  another. }
function HookDefinitionDigest(const AHook: THook;
  const AContext: TStringArray): string;
var
  Fields: TStringList;
  i: Integer;
begin
  Fields := TStringList.Create;
  try
    Fields.Add('command=' + IntToStr(Length(AHook.Runnable.Command)) + ':'
      + AHook.Runnable.Command);
    for i := 0 to High(AHook.Runnable.Args) do
      Fields.Add('arg=' + IntToStr(Length(AHook.Runnable.Args[i])) + ':'
        + AHook.Runnable.Args[i]);
    for i := 0 to High(AHook.Inputs) do
      Fields.Add('input=' + IntToStr(Length(AHook.Inputs[i])) + ':'
        + AHook.Inputs[i]);
    Fields.Add('output=' + IntToStr(Length(AHook.Output)) + ':'
      + AHook.Output);
    if AHook.LinkFiles then Fields.Add('link-files');
    for i := 0 to High(AContext) do
      Fields.Add('context=' + IntToStr(Length(AContext[i])) + ':'
        + AContext[i]);
    Fields.LineBreak := #10;
    Result := HookTextDigest(Fields.Text);
  finally
    Fields.Free;
  end;
end;

{ A regular file opened for reading, validated through the opened handle:
  a FIFO, device or directory, even one swapped in after the path was
  matched, is refused before any read. On Unix the descriptor is opened
  without blocking and close-on-exec (through the spawn guard), so neither
  a FIFO nor a concurrently started compiler can hold it. Reads keep errors
  apart from end of file, which TStream.Read does not. }
{$IFDEF MSWINDOWS}
{ Declared here rather than through the Windows unit, whose names would
  shadow SysUtils routines this unit calls. }
function HookGetFileType(AHandle: THandle): LongWord; stdcall;
  external 'kernel32' name 'GetFileType';

const
  HOOK_FILE_TYPE_DISK = 1;

type
  { BY_HANDLE_FILE_INFORMATION; FILETIME fields are two DWORDs each. }
  THookFileInformation = packed record
    FileAttributes: LongWord;
    CreationTime, LastAccessTime, LastWriteTime: QWord;
    VolumeSerialNumber, FileSizeHigh, FileSizeLow, NumberOfLinks,
      FileIndexHigh, FileIndexLow: LongWord;
  end;

function HookGetFileInformationByHandle(AHandle: THandle;
  out AInformation: THookFileInformation): LongBool; stdcall;
  external 'kernel32' name 'GetFileInformationByHandle';
{$ENDIF}

type
  THookRegularFile = record
    {$IFDEF UNIX}
    Descriptor: LongInt;
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    Stream: TLWPTProtectedFileStream;
    {$ENDIF}
  end;

function OpenHookRegularFile(const APath: string;
  out AFile: THookRegularFile): Boolean;
{$IFDEF UNIX}
var
  Info: Stat;
{$ENDIF}
begin
  Result := False;
  {$IFDEF UNIX}
  AFile.Descriptor := OpenProtectedDescriptor(APath, O_RDONLY or O_NONBLOCK,
    0);
  if AFile.Descriptor < 0 then Exit;
  if (FpFStat(AFile.Descriptor, Info) <> 0)
    or not FpS_ISREG(Info.st_mode) then
  begin
    FpClose(AFile.Descriptor);
    Exit;
  end;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  try
    AFile.Stream := OpenProtectedFileStream(APath,
      fmOpenRead or fmShareDenyNone);
  except
    on E: Exception do Exit;
  end;
  if HookGetFileType(AFile.Stream.Handle) <> HOOK_FILE_TYPE_DISK then
  begin
    FreeAndNil(AFile.Stream);
    Exit;
  end;
  {$ENDIF}
  Result := True;
end;

{ Bytes read, 0 at end of file, or -1 on a read error. }
function ReadHookRegularFile(var AFile: THookRegularFile; var ABuffer;
  const ACount: LongInt): LongInt;
begin
  {$IFDEF UNIX}
  repeat
    Result := FpRead(AFile.Descriptor, ABuffer, ACount);
  until (Result >= 0) or (FpGetErrNo <> ESysEINTR);
  if Result < 0 then Result := -1;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Result := FileRead(AFile.Stream.Handle, ABuffer, ACount);
  if Result < 0 then Result := -1;
  {$ENDIF}
end;

procedure CloseHookRegularFile(var AFile: THookRegularFile);
begin
  {$IFDEF UNIX}
  FpClose(AFile.Descriptor);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  FreeAndNil(AFile.Stream);
  {$ENDIF}
end;

{ SHA-256 of a regular file's content, or '' when it is not a regular file
  or any open or read fails. '' always means stale, so an unreadable input
  runs the command and an unreadable output after a run only skips the
  record. }
function HookFileDigest(const APath: string): string;
var
  Buffer: array[0..HOOK_DIGEST_BUFFER_BYTES - 1] of Byte;
  Context: TSHA256Context;
  Digest: TSHA256Digest;
  Count: LongInt;
  HookFile: THookRegularFile;
begin
  Result := '';
  if not OpenHookRegularFile(APath, HookFile) then Exit;
  try
    SHA256Init(Context);
    repeat
      Count := ReadHookRegularFile(HookFile, Buffer[0], SizeOf(Buffer));
      if Count < 0 then Exit;
      if Count > 0 then SHA256Update(Context, Buffer[0], Count);
    until Count = 0;
    SHA256Final(Context, Digest);
    Result := SHA256DigestHex(Digest);
  finally
    {$IFDEF MSWINDOWS}
    SHA256Discard(Context);
    {$ENDIF}
    CloseHookRegularFile(HookFile);
  end;
end;

{ True when the regular file at APath has more than one name (hard link),
  or when that cannot be established. Another name can be another hook's
  output, whose runs this output's runs do not see. }
function HookFileHasOtherNames(const APath: string): Boolean;
var
  HookFile: THookRegularFile;
  {$IFDEF UNIX}
  Info: Stat;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Information: THookFileInformation;
  {$ENDIF}
begin
  Result := True;
  if not OpenHookRegularFile(APath, HookFile) then Exit;
  try
    {$IFDEF UNIX}
    if FpFStat(HookFile.Descriptor, Info) = 0 then
      Result := Info.st_nlink > 1;
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    if HookGetFileInformationByHandle(HookFile.Stream.Handle, Information)
    then
      Result := Information.NumberOfLinks > 1;
    {$ENDIF}
  finally
    CloseHookRegularFile(HookFile);
  end;
end;

{ The path a write to APath reaches: a symbolic link in the last component
  is followed to what it names, even when that does not exist yet, so a
  hook whose output is a link to another hook's output shares its runs.
  Links in the directories above are covered by the directory identity.
  On Windows a linked output is refused instead. }
function HookOutputCoordinationPath(const APath: string): string;
{$IFDEF UNIX}
const
  MAX_LINKS = 32;
var
  Buffer: array[0..4095] of Char;
  Count: ssize_t;
  Hops: Integer;
  Target: string;
begin
  Result := APath;
  for Hops := 1 to MAX_LINKS do
  begin
    if not IsDirSymlinkOrJunction(Result) then Exit;
    Count := FpReadLink(PChar(Result), @Buffer[0], SizeOf(Buffer));
    if (Count <= 0) or (Count = SizeOf(Buffer)) then Break;
    SetString(Target, PAnsiChar(@Buffer[0]), Count);
    if not IsAbsoluteFilesystemPath(Target) then
      Target := IncludeTrailingPathDelimiter(ExtractFileDir(Result)) + Target;
    Result := ExpandFileName(Target);
  end;
  raise ELWPTError.CreateFmt('could not follow the links of output %s',
    [APath]);
end;
{$ENDIF}
{$IFDEF MSWINDOWS}
begin
  if IsDirSymlinkOrJunction(APath) then
    raise ELWPTError.CreateFmt(
      'a staleness-gated output must not be a link: %s', [APath]);
  Result := APath;
end;
{$ENDIF}

{ A key for the run registry: the first 32 hex digits of its digest. }
function HookRunRegistryKey(const AText: string): string;
begin
  Result := Copy(HookTextDigest(AText), Length('sha256:') + 1, 32);
end;

{ A registry key's text, folded to lower case where the filesystem usually
  ignores case. }
function HookFoldedPath(const APath: string): string;
begin
  Result := APath;
  {$IF DEFINED(MSWINDOWS) OR DEFINED(DARWIN)}
  Result := LowerCase(Result);
  {$ENDIF}
end;

{ The output's in-flight runs live in hook-runs/active/<key>.runs/,
  registered under the short lock <key>.lock (see LWPT.HookRuns). Unlike the
  record's key, which follows the declared spelling, each run registers
  under three keys, and runs that share any of them see each other:
  - the output's normalised path, so spellings such as out.inc and
    ./out.inc meet even while a command replaces the output's directory
    or link;
  - the file's identity (its parent directory's identity and its name), so
    a path through a linked directory or a linked output meets the file it
    reaches;
  - the path with every link resolved, so a path through a linked
    directory still meets the real path after a command replaces the
    directory it reaches.
  An output that already has another name (a hard link) when its run
  registers keeps no record for that whole run, even if the other name is
  removed before the run finishes. }
function BeginHookRun(const AHook: THook;
  const AProjectRoot: string): TLWPTHookRun;
var
  Active, LinkedPath, OutputPath, Resolved: string;
  Keys: array[0..2] of string;
  Directories, Guards: array[0..2] of string;
  i: Integer;
begin
  if (AHook.Output = '') or (Length(AHook.Inputs) = 0)
    or AHook.SessionPrivateOutput then Exit(nil);
  Active := ResolveProjectPath(AProjectRoot, HOOK_RUN_RECORD_DIR)
    + '/active/';
  OutputPath := ResolveProjectPath(AProjectRoot, AHook.Output);
  LinkedPath := HookOutputCoordinationPath(OutputPath);
  Keys[0] := 'path-' + HookRunRegistryKey(HookFoldedPath(
    ExpandFileName(OutputPath)));
  { BuildOutputIdentity creates the parent directory, which the resolved
    path below needs. }
  Keys[1] := 'file-' + HookRunRegistryKey(BuildOutputIdentity(LinkedPath));
  Resolved := ResolvedDirectory(ExtractFileDir(ExpandFileName(
    LinkedPath)));
  if Resolved = '' then
    raise ELWPTError.CreateFmt(
      'could not resolve the directory of output %s', [OutputPath]);
  Keys[2] := 'real-' + HookRunRegistryKey(HookFoldedPath(
    IncludeTrailingPathDelimiter(Resolved) + ExtractFileName(LinkedPath)));
  for i := 0 to High(Keys) do
  begin
    Directories[i] := Active + Keys[i] + '.runs';
    Guards[i] := Active + Keys[i] + '.lock';
  end;
  Result := TLWPTHookRun.Create(Directories, Guards,
    GetEnvironmentVariable(HOOK_RUN_ANCESTORS_ENV));
  if FileExists(OutputPath) and HookFileHasOtherNames(OutputPath) then
    Result.KeepNoRecord;
end;

{ A regular file's whole content, for the small run records. }
function ReadHookRegularText(const APath: string; out AText: string): Boolean;
var
  Buffer: array[0..HOOK_DIGEST_BUFFER_BYTES - 1] of Byte;
  Count: LongInt;
  HookFile: THookRegularFile;
begin
  Result := False;
  AText := '';
  if not OpenHookRegularFile(APath, HookFile) then Exit;
  try
    repeat
      Count := ReadHookRegularFile(HookFile, Buffer[0], SizeOf(Buffer));
      if Count < 0 then Exit;
      if Count > 0 then AppendRawBytes(AText, Buffer[0], Count);
    until Count = 0;
    Result := True;
  finally
    CloseHookRegularFile(HookFile);
  end;
end;

{ A collected input's path relative to the project root, in the record's
  spelling. Collected paths start with the root, so on Unix the prefix is
  stripped without reparsing the rest, where a backslash is an ordinary
  filename character that ExtractRelativePath would treat as a separator. }
function HookRelativeInputPath(const AProjectRoot, APath: string): string;
var
  Prefix: string;
begin
  Prefix := IncludeTrailingPathDelimiter(AProjectRoot);
  if Copy(APath, 1, Length(Prefix)) = Prefix then
    Result := Copy(APath, Length(Prefix) + 1, MaxInt)
  else
    Result := ExtractRelativePath(Prefix, APath);
  Result := HookRecordPath(Result);
end;

{ The files AHook's input expressions match, sorted and case-sensitive,
  so Foo.pas and foo.pas on a case-sensitive filesystem are two inputs
  rather than one. The gate and the post-run check use this one collector
  so their snapshots cover the same set. Raises as ResolveInputExpression
  does; the caller owns the list. }
function CollectHookInputs(const AHook: THook; const AProjectRoot: string;
  const AAllowMissing: Boolean): TStringList;
var
  i: Integer;
begin
  Result := TStringList.Create;
  try
    Result.CaseSensitive := True;
    Result.Sorted := True;
    Result.Duplicates := dupIgnore;
    for i := 0 to High(AHook.Inputs) do
      ResolveInputExpression(AHook, AProjectRoot, AHook.Inputs[i], Result, AAllowMissing);
  except
    Result.Free;
    raise;
  end;
end;

{ Content digest of the resolved input set: each file's project-relative
  path and SHA-256, in sorted order. A file that cannot be read gives ''
  so the hook counts as stale. }
function HookInputsDigest(const AProjectRoot: string;
  const AFiles: TStringList): string;
var
  Fields: TStringList;
  i: Integer;
  Content, Relative: string;
begin
  Result := '';
  Fields := TStringList.Create;
  try
    for i := 0 to AFiles.Count - 1 do
    begin
      Content := HookFileDigest(AFiles[i]);
      if Content = '' then Exit;
      Relative := HookRelativeInputPath(AProjectRoot, AFiles[i]);
      Fields.Add(IntToStr(Length(Relative)) + ':' + Relative + '=' + Content);
    end;
    Fields.LineBreak := #10;
    Result := HookTextDigest(Fields.Text);
  finally
    Fields.Free;
  end;
end;

function ReadHookRunRecord(const APath: string; out ADefinition, AInputs,
  AOutput: string): Boolean;
var
  Lines: TStringList;
  Text: string;
begin
  Result := False;
  ADefinition := '';
  AInputs := '';
  AOutput := '';
  if not ReadHookRegularText(APath, Text) then Exit;
  Lines := TStringList.Create;
  try
    Lines.Text := Text;
    if (Lines.Count <> 4) or (Lines[0] <> HOOK_RUN_RECORD_SCHEMA) then Exit;
    ADefinition := Lines[1];
    AInputs := Lines[2];
    AOutput := Lines[3];
    Result := (ADefinition <> '') and (AInputs <> '') and (AOutput <> '');
  finally
    Lines.Free;
  end;
end;

{ Modification times alone cannot say whether an output was generated from
  the inputs present now. A version-control checkout, merge resolution or
  copy can write an output from another generation after the inputs, so it
  is newer than every input and yet stale. The gate therefore also compares
  content with the record of the last successful run: the declaration, the
  digest of the resolved inputs, and the digest of the output it left. A
  missing or unreadable record, or any difference, runs the command.

  The time comparison stays, at full resolution (#367), so that making an
  input newer (touch) still forces a run. FileAge rounds to whole seconds on
  Unix and to 2-second DOS time on Windows, so an input edited in the same
  tick as the output's last write looked as old as the output and the edit
  was skipped. An input exactly as new as the output is stale: equal times
  are rare at full resolution but common on filesystems that keep coarse
  ones (FAT, some network filesystems, HFS+ at one second), where an edit
  can carry the output's own time. The command therefore re-runs until its
  output is strictly newer than every input: usually once, but again on
  each invocation while the equality persists, as when several invocations
  land in one coarse tick or a generator leaves an unchanged output's time
  alone. An input that vanishes before it is read is stale too. }
function HookIsStale(const AHook: THook; const AProjectRoot: string;
  out AInputDigest: string; const AContext: TStringArray): Boolean;
var
  OutputStamp, InputStamp: TLWPTModificationStamp;
  i: Integer;
  Files: TStringList;
  OutputPath, RecordedDefinition, RecordedInputs, RecordedOutput: string;
begin
  AInputDigest := '';
  { Always-run hooks (no inputs/output declared) never short-circuit. }
  if (AHook.Output = '') or (Length(AHook.Inputs) = 0) then Exit(True);
  Files := CollectHookInputs(AHook, AProjectRoot);
  try
    AInputDigest := HookInputsDigest(AProjectRoot, Files);
    OutputPath := ResolveProjectPath(AProjectRoot, AHook.Output);
    if not LongPathModificationStamp(OutputPath, OutputStamp) then
      Exit(True);
    for i := 0 to Files.Count - 1 do
      if not LongPathModificationStamp(Files[i], InputStamp)
        or (CompareModificationStamps(InputStamp, OutputStamp) >= 0) then
        Exit(True);
    if AInputDigest = '' then Exit(True);
    if not ReadHookRunRecord(HookRunRecordPath(AHook, AProjectRoot),
      RecordedDefinition, RecordedInputs, RecordedOutput) then
      Exit(True);
    Result := (RecordedDefinition <> HookDefinitionDigest(AHook, AContext))
      or (RecordedInputs <> AInputDigest)
      or (RecordedOutput <> HookFileDigest(OutputPath));
  finally
    Files.Free;
  end;
end;

function HookIsStale(const AHook: THook;
  const AProjectRoot: string): Boolean;
var
  InputDigest: string;
begin
  Result := HookIsStale(AHook, AProjectRoot, InputDigest);
end;

{ The inputs' digest now, or '' when they can no longer be collected. }
function CurrentHookInputsDigest(const AHook: THook;
  const AProjectRoot: string): string;
var
  Files: TStringList;
begin
  try
    Files := CollectHookInputs(AHook, AProjectRoot);
  except
    on E: Exception do Exit('');
  end;
  try
    Result := HookInputsDigest(AProjectRoot, Files);
  finally
    Files.Free;
  end;
end;

procedure RecordHookRun(const AHook: THook;
  const AProjectRoot, ATmpRoot, AInputDigest: string; ARun: TLWPTHookRun;
  const AContext: TStringArray);
var
  Lines: TStringList;
  OutputDigest, RecordPath: string;
  InputsUnchanged: Boolean;
begin
  if (AHook.Output = '') or (Length(AHook.Inputs) = 0)
    or (AInputDigest = '') or AHook.SessionPrivateOutput then
  begin
    if ARun <> nil then ARun.Finish;
    Exit;
  end;
  OutputDigest := HookFileDigest(
    ResolveProjectPath(AProjectRoot, AHook.Output));
  { Inputs whose digest after the command differs from the one taken
    before it may or may not have reached the output, so nothing is
    recorded. Two snapshots cannot see a change that was reverted while
    the command ran. }
  { An output with another name may be written through it by a run that
    registered under that name, unseen by this one. }
  InputsUnchanged := (OutputDigest <> '')
    and not HookFileHasOtherNames(
      ResolveProjectPath(AProjectRoot, AHook.Output))
    and (CurrentHookInputsDigest(AHook, AProjectRoot) = AInputDigest);
  { The run finishes only after the output is read: another run of this
    output that wrote it before then has overlapped this one, and the
    output may be its generation, from other inputs. }
  if (ARun <> nil) and not ARun.Finish then Exit;
  if not InputsUnchanged then Exit;
  RecordPath := HookRunRecordPath(AHook, AProjectRoot);
  Lines := TStringList.Create;
  try
    Lines.Add(HOOK_RUN_RECORD_SCHEMA);
    Lines.Add(HookDefinitionDigest(AHook, AContext));
    Lines.Add(AInputDigest);
    Lines.Add(OutputDigest);
    Lines.LineBreak := #10;
    try
      { Staged through the project temporary root, like every multi-step
        write to toolkit state, so repair sweeps what an interrupted write
        leaves behind. }
      AtomicWriteText(RecordPath, ResolveProjectPath(AProjectRoot, ATmpRoot),
        Lines);
    except
      { The record only lets a later invocation skip the command. Without
        it the command runs again, which is always safe, so a write
        failure must not fail the command that just succeeded. }
      on E: Exception do;
    end;
  finally
    Lines.Free;
  end;
end;

function RunForeground(const P: TProcess; const AOperation: string): Integer;
var
  CapturedError, CapturedOutput: string;
  ChildFailed: Boolean;
  ProcessOptions: TLWPTProcessRunOptions;
  ProcessRunner: TLWPTDuplexProcessRunner;
  Tree: TLWPTProcessTree;
begin
  ProcessRunner := nil;
  ChildFailed := True;
  try
    if SilentOutputActive then
    begin
      ProcessRunner := TLWPTDuplexProcessRunner.Create(P);
      ProcessOptions := DefaultProcessRunOptions(AOperation);
      ProcessOptions.SeparateStandardError := True;
      ProcessOptions.DiscardCapturedOutput := True;
      ProcessOptions.OnOutputChunk := @CaptureSilentProcessChunk;
      BeginSilentChildOperation;
    end;
    try
      if Assigned(ProcessRunner) then
        Result := ProcessRunner.Run('', ProcessOptions, CapturedOutput,
          CapturedError)
      else
      begin
        Tree := nil;
        try
          if Watching then
          begin
            Tree := TLWPTProcessTree.Create(P);
            Tree.Execute;
          end
          else ExecuteUnmanagedProcess(P);
          P.WaitOnExit;
          Result := NormalisedExitCode(P);
        finally
          Tree.Free;
        end;
      end;
      ChildFailed := Result <> 0;
    finally
      if Assigned(ProcessRunner) then FinishSilentChildOperation(ChildFailed);
    end;
  finally
    ProcessRunner.Free;
  end;
end;

function RunPublishedBuild(const AReceipt: TLWPTPublishedBuild;
  const AArgs: array of string; const AForwardedTail: UnicodeString): Integer;
var
  Running: TLWPTRunningProgram;
  Capture: TLWPTProcessOutputHandler;
begin
  Result := 1;
  Capture := nil;
  if SilentOutputActive then
  begin
    Capture := @CaptureSilentProcessChunk;
    BeginSilentChildOperation;
  end;
  try
    Running := TLWPTRunningProgram.Create(AReceipt, AArgs, Capture, AForwardedTail);
    try
      Result := Running.Wait;
    finally
      Running.Free;
    end;
  finally
    if Assigned(Capture) then FinishSilentChildOperation(Result <> 0);
  end;
end;

function CreateHookProcess(const AHook: THook; const AProjectRoot: string;
  const AEnvironment: array of string; const ASessionRoot: string):
  TLWPTToolProcess;
var
  InheritedEnvironment: TStringList;
  i, j, SeparatorAt: Integer;
  Existing, ExistingName, ExtraName: string;
begin
  Result := TLWPTToolProcess.Create(nil);
  try
    Result.SessionRoot := ASessionRoot;
    {$IFDEF WINDOWS}
    Result.InstantFPC := IsInstantFPCCommand(AHook.Runnable.Command);
    {$ENDIF}
    Result.Executable := ResolveRunnableCommand(AProjectRoot,
      AHook.Runnable.Command);
    Result.CurrentDirectory := AProjectRoot;
    if Length(AEnvironment) > 0 then
    begin
      { Hooks run on the scheduler thread while build jobs materialise
        their own child environments; sweep via the shared snapshot so
        this walk cannot race the RTL's lazy env count (see LWPT.Core). }
      InheritedEnvironment := TStringList.Create;
      try
        AppendProcessEnvironment(InheritedEnvironment);
        for i := 0 to InheritedEnvironment.Count - 1 do
        begin
          Existing := InheritedEnvironment[i];
          SeparatorAt := Pos('=', Existing);
          if SeparatorAt > 0 then
            ExistingName := Copy(Existing, 1, SeparatorAt - 1)
          else
            ExistingName := Existing;
          for j := 0 to High(AEnvironment) do
          begin
            SeparatorAt := Pos('=', AEnvironment[j]);
            if SeparatorAt > 0 then
              ExtraName := Copy(AEnvironment[j], 1, SeparatorAt - 1)
            else
              ExtraName := AEnvironment[j];
            if SameText(ExistingName, ExtraName) then
            begin
              Existing := '';
              Break;
            end;
          end;
          if Existing <> '' then Result.Environment.Add(Existing);
        end;
      finally
        InheritedEnvironment.Free;
      end;
      for i := 0 to High(AEnvironment) do
        Result.Environment.Add(AEnvironment[i]);
    end;
    for j := 0 to High(AHook.Runnable.Args) do
      Result.Parameters.Add(AHook.Runnable.Args[j]);
  except
    Result.Free;
    raise;
  end;
end;

function RunRunnableWithEnvironment(const AHook: THook;
  out AError: string; const AProjectRoot: string;
  const AEnvironment: array of string; const ASessionRoot: string): Integer;
var
  P: TLWPTToolProcess;
begin
  AError := '';
  P := CreateHookProcess(AHook, AProjectRoot, AEnvironment, ASessionRoot);
  try
    try
      Result := RunForeground(P, 'runnable "' + AHook.Name + '"');
    except
      on E: ELWPTError do
      begin
        AError := 'command preparation failed (' + E.Message + ')';
        Exit(1);
      end;
      on E: Exception do
      begin
        AError := 'command unavailable (' + E.Message + ')';
        Exit(127);
      end;
    end;
  finally
    P.Free;
  end;
end;

function BuildHookContext(const AMode: string;
  const ATarget: TLWPTTarget): TStringArray;
begin
  Result := nil;
  SetLength(Result, 5);
  Result[0] := BUILD_MODE_ENV + '=' + AMode;
  Result[1] := BUILD_TARGET_OS_ENV + '=' + ATarget.OS;
  Result[2] := BUILD_TARGET_ARCHITECTURE_ENV + '=' + ATarget.Architecture;
  Result[3] := BUILD_TARGET_ABI_ENV + '=' + ATarget.ABI;
  Result[4] := BUILD_TARGET_ENVIRONMENT_ENV + '=' + ATarget.Environment;
end;

{ AEnvironment and AContext plus the registered run's ancestry for the
  command. }
function RunEnvironment(const AEnvironment, AContext: array of string;
  ARun: TLWPTHookRun): TStringArray;
var
  i: Integer;
begin
  Result := nil;
  SetLength(Result, Length(AEnvironment) + Length(AContext));
  for i := 0 to High(AEnvironment) do Result[i] := AEnvironment[i];
  for i := 0 to High(AContext) do
    Result[Length(AEnvironment) + i] := AContext[i];
  if ARun <> nil then
  begin
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)] := ARun.ChildEnvironment;
  end;
end;

procedure RunHooksWithEnvironment(const APhase: string;
  const AHooks: THookArray; const AProjectRoot, ATmpRoot: string;
  const AEnvironment: array of string; const ASessionRoot: string;
  const AContext: TStringArray);
var
  i, Code: Integer;
  H: THook;
  InputDigest, RunnableError: string;
  Run: TLWPTHookRun;
begin
  if Length(AHooks) = 0 then Exit;
  for i := 0 to High(AHooks) do
  begin
    H := AHooks[i];

    if not HookIsStale(H, AProjectRoot, InputDigest, AContext) then
    begin
      WriteLn('  [', APhase, '] ', H.Name, ' (skipped — output fresh)');
      Continue;
    end;

    WriteLn('  [', APhase, '] ', H.Name);

    Run := BeginHookRun(H, AProjectRoot);
    try
      Code := RunRunnableWithEnvironment(H, RunnableError, AProjectRoot,
        RunEnvironment(AEnvironment, AContext, Run), ASessionRoot);
      if RunnableError <> '' then
        raise ELWPTError.CreateFmt(
          '[%s] %s: %s while running %s',
          [APhase, H.Name, RunnableError, H.Runnable.Command]);

      if Code <> 0 then
        raise ELWPTError.CreateFmt(
          '[%s] %s: command exited %d while running %s',
          [APhase, H.Name, Code, H.Runnable.Command]);
      RecordHookRun(H, AProjectRoot, ATmpRoot, InputDigest, Run, AContext);
    finally
      Run.Free;
    end;
  end;
end;

procedure RunHooks(const APhase: string; const AHooks: THookArray;
  const AProjectRoot, ATmpRoot: string; const ASessionRoot: string;
  const AContext: TStringArray);
begin
  RunHooksWithEnvironment(APhase, AHooks, AProjectRoot, ATmpRoot, [],
    ASessionRoot, AContext);
end;

function RunUserTask(const ATask: THook;
  const AProjectRoot, ATmpRoot: string): Integer;
var
  InputDigest, TaskError: string;
  Run: TLWPTHookRun;
begin
  if not HookIsStale(ATask, AProjectRoot, InputDigest) then Exit(0);
  Run := BeginHookRun(ATask, AProjectRoot);
  try
    Result := RunRunnableWithEnvironment(ATask, TaskError, AProjectRoot,
      RunEnvironment([], [], Run), '');
    if (Result = 0) and (TaskError = '') then
      RecordHookRun(ATask, AProjectRoot, ATmpRoot, InputDigest, Run);
  finally
    Run.Free;
  end;
  if TaskError <> '' then
  begin
    WriteLn(ErrOutput, PROGRAM_NAME, ' run: ', TaskError, '.');
    if Result = 0 then Result := 1;
  end;
end;

end.

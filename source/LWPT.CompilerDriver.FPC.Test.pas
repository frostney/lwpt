program LWPT.CompilerDriver.FPC.Test;

{$I Shared.inc}
{$J-}

uses
  {$IFDEF UNIX}
  cthreads,
  BaseUnix,
  {$ENDIF}
  Classes,
  Process,
  SysUtils,
  {$IFDEF MSWINDOWS}
  Windows,
  {$ENDIF}

  LWPT.BuildRequest,
  LWPT.BuildSession,
  LWPT.Command.Common,
  LWPT.CompilerDriver,
  LWPT.CompilerDriver.FPC,
  LWPT.Core,
  Platform,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.PayloadHandoff,
  Tests.ProcessSupport,
  Tests.Scratch,
  Tests.SpawnGuardProbe;

const
  IsolatedCompilerDriverOption = '--' + PROGRAM_NAME
    + '-isolated-compiler-driver';
  IsolatedDefaultTargetCase = 'default-target';
  IsolatedExplicitProcessorCase = 'explicit-processor';
  IsolatedUnitPathsCase = 'unit-paths';
  IsolatedProbeDeadlineDefaultCase = 'probe-deadline-default';
  IsolatedProbeDeadlineOverrideCase = 'probe-deadline-override';
  IsolatedProbeDeadlineOverride = '1234';
  ProbeTimeoutGrandchildOption = '--' + PROGRAM_NAME
    + '-probe-timeout-grandchild';
  ProbeTimeoutProxyOption = '--' + PROGRAM_NAME + '-probe-timeout-proxy';
  ProbeFloodProxyOption = '--' + PROGRAM_NAME + '-probe-flood-proxy';
  ProbeNoisyStallProxyOption = '--' + PROGRAM_NAME + '-probe-noisy-stall-proxy';
  { Past the 16 MiB probe capture budget. }
  ProbeFloodBytes = 17 * 1024 * 1024;
  ProbeTimeoutSleepMilliseconds = 30000;
  TestProbeTimeoutMilliseconds = 1000;
  TestProbeCompletionTimeoutSeconds = 10;

type
  TMockFPCCompilerDriver = class(TLWPTFPCCompilerDriver)
  private
    FProbeCount: Integer;
    FProbeExitCode: Integer;
    FProbeOutput: string;
    FBareProbeOutput: string;
    FDispatchedProbeOutput: string;
    FDirectCompiler: Boolean;
    FLastArguments: LWPT.Core.TStringArray;
  protected
    function ExecuteProbe(const AArguments: LWPT.Core.TStringArray;
      out AOutput: string): Integer; override;
    function StartsLauncher: Boolean; override;
  public
    property DirectCompiler: Boolean read FDirectCompiler
      write FDirectCompiler;
    property BareProbeOutput: string read FBareProbeOutput
      write FBareProbeOutput;
    property DispatchedProbeOutput: string read FDispatchedProbeOutput
      write FDispatchedProbeOutput;
    property LastArguments: LWPT.Core.TStringArray read FLastArguments;
    property ProbeCount: Integer read FProbeCount;
    property ProbeExitCode: Integer read FProbeExitCode
      write FProbeExitCode;
    property ProbeOutput: string read FProbeOutput write FProbeOutput;
  end;

  TTimeoutFPCCompilerDriver = class(TLWPTFPCCompilerDriver)
  private
    FGrandchildPIDPath: string;
  protected
    function ExecuteProbe(const AArguments: LWPT.Core.TStringArray;
      out AOutput: string): Integer; override;
    function ProbeTimeoutMilliseconds: QWord; override;
  public
    property GrandchildPIDPath: string read FGrandchildPIDPath
      write FGrandchildPIDPath;
  end;

  { Runs this test program as a probe that writes more than the capture
    budget and then exits successfully. }
  TFloodFPCCompilerDriver = class(TLWPTFPCCompilerDriver)
  protected
    function ExecuteProbe(const AArguments: LWPT.Core.TStringArray;
      out AOutput: string): Integer; override;
  end;

  { Runs this test program as a probe that prints a line and then stalls
    past a short test deadline. }
  TNoisyStallFPCCompilerDriver = class(TLWPTFPCCompilerDriver)
  protected
    function ExecuteProbe(const AArguments: LWPT.Core.TStringArray;
      out AOutput: string): Integer; override;
  public
    function ProbeTimeoutMilliseconds: QWord; override;
  end;

  TLWPTFPCCompilerDriverTests = class(TTestSuite)
  private
    function FixtureRequest(const ASource, AArtifact: string):
      TLWPTBuildRequest;
    procedure ExpectArguments(const AActual: LWPT.Core.TStringArray;
      const AExpected: array of string);
    function ArgumentsContain(const AArguments: LWPT.Core.TStringArray;
      const AExpected: string): Boolean;
    function RunCompiler(const ADriver: TLWPTCompilerDriver;
      const ARequest: TLWPTBuildRequest; out AOutput: string): Integer;
    procedure RunIsolatedCase(const ACase: string); overload;
    procedure RunIsolatedCase(const ACase: string;
      const AExtraEnvironment: array of string); overload;
    procedure AssertDefaultBuildRequestUsesBareProbeTarget;
    procedure AssertExplicitProcessorOverrideStillDispatches;
    procedure AssertBuildArgumentsPreserveTestCompileFlagSet;
    {$IFDEF UNIX}
    procedure TestConfigurationCaptureKeepsChildrenOut;
    {$ENDIF}
  public
    procedure SetupTests; override;
    procedure TestProbeCachesPerTargetAndRefreshesOnDemand;
    procedure TestProbeRecordsCompilerBuildIdentity;
    procedure TestTargetAliases;
    procedure TestProbeDispatchesOperatingSystemAndMapsWindows;
    procedure TestBareProbeSatisfactionLeavesDispatchOut;
    procedure TestDefaultBuildRequestUsesBareProbeTarget;
    procedure TestExplicitProcessorOverrideStillDispatches;
    procedure TestProbeFailureNamesCompilerAndTargetRequirement;
    procedure TestProbeTimeoutTerminatesProcessTree;
    procedure TestProbeDeadlineIsTheCompileDeadline;
    procedure TestProbeOutputPastBudgetFails;
    procedure TestTimeoutReasonLeadsProbeOutput;
    procedure TestFailedLinkShowsTheLinkersMessage;
    procedure TestLinkerOutputIsBounded;
    procedure AssertProbeDeadlineIsTheCompileDeadline(
      const AExpected: QWord);
    procedure TestProbeRejectsUnexpectedTargetTuple;
    procedure TestCapabilitiesAreDefensiveAndDoNotAdvertiseUnits;
    procedure TestBuildArgumentsPreserveBuildFlagSet;
    procedure TestExtraArgumentValidation;
    procedure TestReleaseKeepsStripping;
    procedure TestLibraryArguments;
    procedure TestBuildArgumentsPreserveTestCompileFlagSet;
    procedure TestIncompatibleVersionNamesCompilerAndRequirement;
    procedure TestFailureClassification;
    procedure TestFailingCompileProducesStructuredErrorDiagnostic;
    procedure TestSuccessfulCompileProducesNoErrorDiagnostics;
    procedure TestDiagnosticGrammarRejectsSeverityFalsePositives;
    procedure TestIncludeTraceMatchesEveryCompilerWording;
    procedure TestWindowsExecutableArtifactPathIsNormalized;
    procedure TestWindowsBareRunnableResolvesFromInheritedPath;
    procedure TestNilDriverBuildRequestIsRejected;
  end;

procedure TerminateTestProcess(const APID: Integer);
{$IFDEF MSWINDOWS}
var
  ProcessHandle: THandle;
{$ENDIF}
begin
  if not ProcessIsRunning(APID) then Exit;
  {$IFDEF UNIX}
  FpKill(APID, SIGKILL);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  ProcessHandle := Windows.OpenProcess(Windows.PROCESS_TERMINATE, False,
    DWORD(APID));
  if ProcessHandle = 0 then Exit;
  try
    Windows.TerminateProcess(ProcessHandle, 1);
  finally
    Windows.CloseHandle(ProcessHandle);
  end;
  {$ENDIF}
end;

function RunProbeTimeoutGrandchild: Integer;
begin
  {$IFDEF UNIX}
  FpSignal(SIGTERM, SignalHandler(SIG_IGN));
  {$ENDIF}
  PublishReadablePayload(ParamStr(2), IntToStr(GetProcessID));
  Sleep(ProbeTimeoutSleepMilliseconds);
  Result := 0;
end;

function RunProbeNoisyStallProxy: Integer;
begin
  WriteLn('probe noise before the stall');
  Flush(Output);
  Sleep(ProbeTimeoutSleepMilliseconds);
  Result := 0;
end;

function RunProbeFloodProxy: Integer;
var
  Chunk: string;
  Written: Int64;
begin
  Chunk := StringOfChar('x', 65535) + #10;
  Written := 0;
  while Written < ProbeFloodBytes do
  begin
    Write(Chunk);
    Inc(Written, Length(Chunk));
  end;
  WriteLn('3.2.2 linux x86_64');
  Flush(Output);
  Result := 0;
end;

function RunProbeTimeoutProxy(const AGrandchildPIDPath: string): Integer;
var
  Grandchild: TProcess;
  StartedAt: QWord;
begin
  {$IFDEF UNIX}
  FpSignal(SIGTERM, SignalHandler(SIG_IGN));
  {$ENDIF}
  Grandchild := TProcess.Create(nil);
  try
    Grandchild.Executable := ExpandFileName(ParamStr(0));
    Grandchild.Parameters.Add(ProbeTimeoutGrandchildOption);
    Grandchild.Parameters.Add(AGrandchildPIDPath);
    Grandchild.Execute;
    { A safety bound only: the probe timeout under test ends this proxy
      long before its own sleep, which is as long. }
    StartedAt := GetTickCount64;
    while not PayloadIsReadable(AGrandchildPIDPath) and Grandchild.Running
      and (GetTickCount64 - StartedAt < ProbeTimeoutSleepMilliseconds) do
      Sleep(ProcessPollMilliseconds);
    Sleep(ProbeTimeoutSleepMilliseconds);
  finally
    Grandchild.Free;
  end;
  Result := 0;
end;

function FixtureFPCOperatingSystem(const ATarget: TLWPTTarget): string;
begin
  Result := ATarget.OS;
  if ATarget.OS <> 'windows' then Exit;
  if (ATarget.Architecture = 'x86')
     or (ATarget.Architecture = 'i386') then
    Result := 'win32'
  else
    Result := 'win64';
end;

function FixtureFPCProcessor(const ATarget: TLWPTTarget): string;
begin
  Result := ATarget.Architecture;
  if Result = 'x86' then Result := 'i386';
end;

function FixtureProbeOutput(const AVersion: string;
  const ATarget: TLWPTTarget): string;
begin
  Result := AVersion + ' ' + FixtureFPCOperatingSystem(ATarget) + ' '
    + FixtureFPCProcessor(ATarget);
end;

function FixtureArtifactPath(const ARequest: TLWPTBuildRequest): string;
begin
  Result := ARequest.Outputs.Artifact;
  if (ARequest.Target.OS = 'windows') or (ARequest.Target.OS = 'win32')
     or (ARequest.Target.OS = 'win64') then
    if ExtractFileExt(Result) = '' then Result := Result + '.exe';
end;

function TMockFPCCompilerDriver.StartsLauncher: Boolean;
begin
  Result := not FDirectCompiler;
end;

function TMockFPCCompilerDriver.ExecuteProbe(
  const AArguments: LWPT.Core.TStringArray; out AOutput: string): Integer;
var
  Dispatched: Boolean;
  I: Integer;
begin
  Inc(FProbeCount);
  FLastArguments := Copy(AArguments, 0, Length(AArguments));
  { A dispatched probe names its processor (-P) or operating system (-T);
    the probe's own -i flags never start that way. }
  Dispatched := False;
  for I := 0 to High(AArguments) do
    if (Copy(AArguments[I], 1, 2) = '-P')
      or (Copy(AArguments[I], 1, 2) = '-T') then
      Dispatched := True;
  if Dispatched and (FDispatchedProbeOutput <> '') then
    AOutput := FDispatchedProbeOutput
  else if (not Dispatched) and (FBareProbeOutput <> '') then
    AOutput := FBareProbeOutput
  else
    AOutput := FProbeOutput;
  Result := FProbeExitCode;
end;

function TTimeoutFPCCompilerDriver.ExecuteProbe(
  const AArguments: LWPT.Core.TStringArray; out AOutput: string): Integer;
var
  Arguments: LWPT.Core.TStringArray;
  I: Integer;
begin
  SetLength(Arguments, Length(AArguments) + 2);
  Arguments[0] := ProbeTimeoutProxyOption;
  Arguments[1] := FGrandchildPIDPath;
  for I := 0 to High(AArguments) do
    Arguments[I + 2] := AArguments[I];
  Result := inherited ExecuteProbe(Arguments, AOutput);
end;

function TTimeoutFPCCompilerDriver.ProbeTimeoutMilliseconds: QWord;
begin
  Result := TestProbeTimeoutMilliseconds;
end;

function TFloodFPCCompilerDriver.ExecuteProbe(
  const AArguments: LWPT.Core.TStringArray; out AOutput: string): Integer;
var
  Arguments: LWPT.Core.TStringArray;
  I: Integer;
begin
  SetLength(Arguments, Length(AArguments) + 1);
  Arguments[0] := ProbeFloodProxyOption;
  for I := 0 to High(AArguments) do
    Arguments[I + 1] := AArguments[I];
  Result := inherited ExecuteProbe(Arguments, AOutput);
end;

function TNoisyStallFPCCompilerDriver.ExecuteProbe(
  const AArguments: LWPT.Core.TStringArray; out AOutput: string): Integer;
var
  Arguments: LWPT.Core.TStringArray;
  I: Integer;
begin
  SetLength(Arguments, Length(AArguments) + 1);
  Arguments[0] := ProbeNoisyStallProxyOption;
  for I := 0 to High(AArguments) do
    Arguments[I + 1] := AArguments[I];
  Result := inherited ExecuteProbe(Arguments, AOutput);
end;

function TNoisyStallFPCCompilerDriver.ProbeTimeoutMilliseconds: QWord;
begin
  Result := TestProbeTimeoutMilliseconds;
end;

function TLWPTFPCCompilerDriverTests.ArgumentsContain(
  const AArguments: LWPT.Core.TStringArray;
  const AExpected: string): Boolean;
var
  ArgumentIndex: Integer;
begin
  for ArgumentIndex := 0 to High(AArguments) do
    if AArguments[ArgumentIndex] = AExpected then Exit(True);
  Result := False;
end;

function TLWPTFPCCompilerDriverTests.FixtureRequest(
  const ASource, AArtifact: string): TLWPTBuildRequest;
begin
  Result := DefaultBuildRequest;
  Result.Compiler.ID := FPC_COMPILER_ID;
  Result.Compiler.VersionConstraint := '*';
  Result.Target.OS := GetBuildOS;
  Result.Target.Architecture := GetBuildArch;
  Result.OutputKind := BUILD_OUTPUT_EXECUTABLE;
  Result.Mode := BUILD_MODE_DEV;
  Result.Inputs.EntryPoint := ASource;
  SetLength(Result.Inputs.Sources, 1);
  Result.Inputs.Sources[0] := ASource;
  Result.Outputs.Artifact := AArtifact;
  Result.Outputs.ExecutableDirectory := ExtractFileDir(AArtifact);
  Result.Outputs.UnitDirectory := ExtractFileDir(AArtifact) + '/units';
  Result.Outputs.ObjectDirectory := Result.Outputs.UnitDirectory;
end;

procedure TLWPTFPCCompilerDriverTests.ExpectArguments(
  const AActual: LWPT.Core.TStringArray;
  const AExpected: array of string);
var
  ArgumentIndex: Integer;
begin
  Expect<Integer>(Length(AActual)).ToBe(Length(AExpected));
  for ArgumentIndex := 0 to High(AExpected) do
    Expect<string>(AActual[ArgumentIndex]).ToBe(AExpected[ArgumentIndex]);
end;

function TLWPTFPCCompilerDriverTests.RunCompiler(
  const ADriver: TLWPTCompilerDriver; const ARequest: TLWPTBuildRequest;
  out AOutput: string): Integer;
var
  Arguments: LWPT.Core.TStringArray;
  ArgumentIndex: Integer;
  CompilerProcess: TProcess;
  MergedIntoOutput: string;
begin
  Arguments := ADriver.BuildArguments(ARequest,
    PascalSourceCompilerInvocationOptions(''));
  AOutput := '';
  CompilerProcess := TProcess.Create(nil);
  try
    CompilerProcess.Executable := ADriver.ExecutableName;
    for ArgumentIndex := 0 to High(Arguments) do
      CompilerProcess.Parameters.Add(Arguments[ArgumentIndex]);
    CompilerProcess.Options := [poUsePipes, poStderrToOutPut];
    CompilerProcess.Execute;
    { Standard error is merged into the output the wait drains. }
    MergedIntoOutput := '';
    Result := FinishChild(CompilerProcess, AOutput, MergedIntoOutput,
      CHILD_COMPLETION_TIMEOUT_MILLISECONDS, 'compiler');
  finally
    CompilerProcess.Free;
  end;
end;

procedure TLWPTFPCCompilerDriverTests.RunIsolatedCase(const ACase: string);
begin
  RunIsolatedCase(ACase, []);
end;

procedure TLWPTFPCCompilerDriverTests.RunIsolatedCase(const ACase: string;
  const AExtraEnvironment: array of string);
var
  Environment: array of string;
  i: Integer;
  Run: TLwptResult;
begin
  SetLwptBinaryPath(ExpandFileName(ParamStr(0)));
  SetLength(Environment, 4 + Length(AExtraEnvironment));
  Environment[0] := 'FPC_TARGET_OS=';
  Environment[1] := 'FPC_TARGET_CPU=';
  Environment[2] := PROJECT_NAME + '_FPC_UNIT_PATHS=';
  Environment[3] := PROJECT_NAME + '_WORKER_LEASE_TOKEN=';
  for i := 0 to High(AExtraEnvironment) do
    Environment[4 + i] := AExtraEnvironment[i];
  Run := RunLwpt([IsolatedCompilerDriverOption, ACase], '', Environment);
  if Run.ExitCode <> 0 then
  begin
    WriteLn('ISOLATED COMPILER-DRIVER TEST FAILURE: ', ACase);
    if Run.Stdout <> '' then WriteLn(Run.Stdout);
    if Run.Stderr <> '' then WriteLn(Run.Stderr);
  end;
  Expect<Integer>(Run.ExitCode).ToBe(0);
end;

procedure TLWPTFPCCompilerDriverTests.
  TestProbeCachesPerTargetAndRefreshesOnDemand;
var
  Capabilities: TLWPTCompilerCapabilities;
  Driver: TMockFPCCompilerDriver;
  Target: TLWPTTarget;
begin
  Target := Default(TLWPTTarget);
  Target.OS := GetBuildOS;
  Target.Architecture := GetBuildArch;
  Driver := TMockFPCCompilerDriver.Create('mock-fpc');
  try
    Driver.ProbeOutput := FixtureProbeOutput('3.2.2', Target);
    Capabilities := Driver.ProbeCapabilities(Target);
    Expect<string>(Capabilities.VersionIdentity).ToBe('3.2.2');
    Capabilities.Targets[0].Architecture := 'mutated';
    Capabilities.OutputKinds[0] := BUILD_OUTPUT_UNIT;
    Capabilities := Driver.ProbeCapabilities(Target);
    Expect<Integer>(Driver.ProbeCount).ToBe(1);
    Expect<string>(Capabilities.Targets[0].Architecture).ToBe(
      Target.Architecture);
    Expect<string>(Capabilities.OutputKinds[0]).ToBe(BUILD_OUTPUT_EXECUTABLE);
    Driver.ProbeOutput := FixtureProbeOutput('3.3.1', Target);
    Capabilities := Driver.ProbeCapabilities(Target, True);
    Expect<Integer>(Driver.ProbeCount).ToBe(2);
    Expect<string>(Capabilities.VersionIdentity).ToBe('3.3.1');
    Expect<string>(Capabilities.Targets[0].Architecture).ToBe(
      Target.Architecture);
    Expect<string>(Driver.LastArguments[
      High(Driver.LastArguments) - 4]).ToBe('-iV');
    Expect<string>(Driver.LastArguments[
      High(Driver.LastArguments) - 3]).ToBe('-iTO');
    Expect<string>(Driver.LastArguments[
      High(Driver.LastArguments) - 2]).ToBe('-iTP');
    Expect<string>(Driver.LastArguments[
      High(Driver.LastArguments) - 1]).ToBe('-iW');
    Expect<string>(Driver.LastArguments[
      High(Driver.LastArguments)]).ToBe('-iD');
  finally
    Driver.Free;
  end;
end;

procedure TLWPTFPCCompilerDriverTests.TestProbeRecordsCompilerBuildIdentity;
var
  Capabilities: TLWPTCompilerCapabilities;
  Driver: TMockFPCCompilerDriver;
  Target: TLWPTTarget;
begin
  Target := Default(TLWPTTarget);
  Target.OS := GetBuildOS;
  Target.Architecture := GetBuildArch;
  Driver := TMockFPCCompilerDriver.Create('mock-fpc');
  try
    { Two builds of one release: -iV agrees, -iW and -iD do not. }
    Driver.ProbeOutput := FixtureProbeOutput('3.2.4', Target)
      + ' 3.2.4-rc2+1 2026/10/23';
    Capabilities := Driver.ProbeCapabilities(Target);
    Expect<string>(Capabilities.VersionIdentity).ToBe('3.2.4');
    Expect<string>(Capabilities.BuildIdentity).ToBe(
      '3.2.4-rc2+1 2026/10/23');
    Driver.ProbeOutput := FixtureProbeOutput('3.2.4', Target)
      + ' 3.2.4-rc2+3 2026/12/01';
    Capabilities := Driver.ProbeCapabilities(Target, True);
    Expect<string>(Capabilities.VersionIdentity).ToBe('3.2.4');
    Expect<string>(Capabilities.BuildIdentity).ToBe(
      '3.2.4-rc2+3 2026/12/01');
    { Only the two fields the probe asks for count. }
    Driver.ProbeOutput := FixtureProbeOutput('3.2.4', Target)
      + ' 3.2.4-rc2+3 2026/12/01 trailing noise';
    Capabilities := Driver.ProbeCapabilities(Target, True);
    Expect<string>(Capabilities.BuildIdentity).ToBe(
      '3.2.4-rc2+3 2026/12/01');
    { A wrapper that answers only version and target still probes, with no
      build identity. }
    Driver.ProbeOutput := FixtureProbeOutput('3.2.4', Target);
    Capabilities := Driver.ProbeCapabilities(Target, True);
    Expect<string>(Capabilities.VersionIdentity).ToBe('3.2.4');
    Expect<string>(Capabilities.BuildIdentity).ToBe('');
    { A notice such a wrapper prints after its answers is no build: a full
      version starts with the version. }
    Driver.ProbeOutput := FixtureProbeOutput('3.2.4', Target)
      + ' using cached toolchain';
    Capabilities := Driver.ProbeCapabilities(Target, True);
    Expect<string>(Capabilities.VersionIdentity).ToBe('3.2.4');
    Expect<string>(Capabilities.BuildIdentity).ToBe('');
  finally
    Driver.Free;
  end;
  { The default target's probe records the build too, and a later probe of
    that target reuses it without asking again. }
  Driver := TMockFPCCompilerDriver.Create('mock-fpc');
  try
    Driver.ProbeOutput := FixtureProbeOutput('3.2.4', Target)
      + ' 3.2.4-rc2+3 2026/12/01';
    Target := Driver.DefaultTarget;
    Capabilities := Driver.ProbeCapabilities(Target);
    Expect<Integer>(Driver.ProbeCount).ToBe(1);
    Expect<string>(Capabilities.BuildIdentity).ToBe(
      '3.2.4-rc2+3 2026/12/01');
  finally
    Driver.Free;
  end;
end;

procedure TLWPTFPCCompilerDriverTests.TestTargetAliases;
var
  Host: TLWPTTarget;
begin
  Host := Default(TLWPTTarget);
  Host.OS := 'windows';
  Host.Architecture := 'x86';
  Expect<Boolean>(MatchesFPCTarget(Host, 'win32', 'i386')).ToBe(True);
  Expect<Boolean>(MatchesFPCTarget(Host, 'win64', 'i386')).ToBe(False);
  Host.Architecture := 'x86_64';
  Expect<Boolean>(MatchesFPCTarget(Host, 'win64', 'x86_64')).ToBe(True);
  Expect<Boolean>(MatchesFPCTarget(Host, 'win32', 'i386')).ToBe(False);
  Expect<Boolean>(MatchesFPCTarget(Host, 'win32', 'x86_64')).ToBe(False);
  Expect<Boolean>(MatchesFPCTarget(Host, 'linux', 'x86_64')).ToBe(False);
  Host.Architecture := 'aarch64';
  Expect<Boolean>(MatchesFPCTarget(Host, 'win64', 'aarch64')).ToBe(True);
  Expect<Boolean>(MatchesFPCTarget(Host, 'win64', 'x86_64')).ToBe(False);
end;

procedure TLWPTFPCCompilerDriverTests.
  TestProbeDispatchesOperatingSystemAndMapsWindows;
var
  Arguments: LWPT.Core.TStringArray;
  Capabilities: TLWPTCompilerCapabilities;
  Driver: TMockFPCCompilerDriver;
  InvocationOptions: TLWPTCompilerInvocationOptions;
  Raised: Boolean;
  Request: TLWPTBuildRequest;
  Target: TLWPTTarget;
begin
  Target := Default(TLWPTTarget);
  Target.OS := 'windows';
  Target.Architecture := 'x86_64';
  Driver := TMockFPCCompilerDriver.Create('mock-fpc');
  try
    Driver.BareProbeOutput := '3.2.2 win32 i386';
    Driver.DispatchedProbeOutput := '3.2.2 win64 x86_64';
    Capabilities := Driver.ProbeCapabilities(Target);
    Expect<string>(Capabilities.Targets[0].OS).ToBe('windows');
    Expect<Integer>(Driver.ProbeCount).ToBe(2);
    Expect<Boolean>(ArgumentsContain(Driver.LastArguments, '-Px86_64'))
      .ToBe(True);
    Expect<Boolean>(ArgumentsContain(Driver.LastArguments, '-Twin64'))
      .ToBe(True);
    Request := FixtureRequest('source/example.pas', 'build/example');
    Request.Target := Target;
    InvocationOptions := BuildCompilerInvocationOptions('', False);
    Arguments := Driver.BuildArguments(Request, InvocationOptions);
    Expect<Boolean>(ArgumentsContain(Arguments, '-Px86_64')).ToBe(True);
    Expect<Boolean>(ArgumentsContain(Arguments, '-Twin64')).ToBe(True);
    Expect<Integer>(Driver.ProbeCount).ToBe(2);

    Target.OS := 'windows';
    Target.Architecture := 'x86';
    Driver.BareProbeOutput := '3.2.2 linux x86_64';
    Driver.DispatchedProbeOutput := '3.2.2 win32 i386';
    Capabilities := Driver.ProbeCapabilities(Target);
    Expect<Boolean>(ArgumentsContain(Driver.LastArguments, '-Pi386'))
      .ToBe(True);
    Expect<Boolean>(ArgumentsContain(Driver.LastArguments, '-Twin32'))
      .ToBe(True);

    Target.Architecture := 'arm';
    Driver.BareProbeOutput := '3.2.2 linux x86_64';
    Raised := False;
    try
      Driver.ProbeCapabilities(Target);
    except
      on E: ELWPTCompilerDriverError do
        Raised := Pos('Windows target architecture "arm"', E.Message) > 0;
    end;
    Expect<Boolean>(Raised).ToBe(True);

  finally
    Driver.Free;
  end;
end;

procedure TLWPTFPCCompilerDriverTests.
  TestBareProbeSatisfactionLeavesDispatchOut;
var
  Arguments: LWPT.Core.TStringArray;
  Driver: TMockFPCCompilerDriver;
  InvocationOptions: TLWPTCompilerInvocationOptions;
  Request: TLWPTBuildRequest;
  Target: TLWPTTarget;
begin
  Target := Default(TLWPTTarget);
  Target.OS := 'windows';
  Target.Architecture := 'x86_64';
  Driver := TMockFPCCompilerDriver.Create('mock-fpc');
  try
    Driver.BareProbeOutput := '3.2.2 win64 x86_64';
    Driver.ProbeCapabilities(Target);
    Expect<Integer>(Driver.ProbeCount).ToBe(1);
    Expect<Boolean>(ArgumentsContain(Driver.LastArguments, '-Px86_64'))
      .ToBe(False);
    Expect<Boolean>(ArgumentsContain(Driver.LastArguments, '-Twin64'))
      .ToBe(False);
    Request := FixtureRequest('source/example.pas', 'build/example');
    Request.Target := Target;
    InvocationOptions := BuildCompilerInvocationOptions('', False);
    Arguments := Driver.BuildArguments(Request, InvocationOptions);
    Expect<Boolean>(ArgumentsContain(Arguments, '-Px86_64')).ToBe(False);
    Expect<Boolean>(ArgumentsContain(Arguments, '-Twin64')).ToBe(False);
    Expect<Integer>(Driver.ProbeCount).ToBe(1);
  finally
    Driver.Free;
  end;
end;

procedure TLWPTFPCCompilerDriverTests.
  TestDefaultBuildRequestUsesBareProbeTarget;
begin
  RunIsolatedCase(IsolatedDefaultTargetCase);
end;

procedure TLWPTFPCCompilerDriverTests.
  AssertDefaultBuildRequestUsesBareProbeTarget;
var
  Arguments: LWPT.Core.TStringArray;
  Driver: TMockFPCCompilerDriver;
  ExpectedOperatingSystem, ExpectedProcessor: string;
  InvocationOptions: TLWPTCompilerInvocationOptions;
  Request: TLWPTBuildRequest;
begin
  Driver := TMockFPCCompilerDriver.Create('mock-fpc');
  try
    if (GetBuildOS = 'windows') and ((GetBuildArch = 'x86')
       or (GetBuildArch = 'i386')) then
    begin
      ExpectedOperatingSystem := 'linux';
      ExpectedProcessor := 'x86_64';
    end
    else
    begin
      ExpectedOperatingSystem := 'win32';
      ExpectedProcessor := 'i386';
    end;
    Driver.BareProbeOutput := '3.2.2 ' + ExpectedOperatingSystem + ' '
      + ExpectedProcessor;
    Request := CreateFPCBuildRequest('source/example.pas',
      'build/example', Driver);
    Expect<Boolean>((Request.Target.OS <> GetBuildOS)
      or (Request.Target.Architecture <> GetBuildArch)).ToBe(True);
    Expect<string>(Request.Target.OS).ToBe(ExpectedOperatingSystem);
    Expect<string>(Request.Target.Architecture).ToBe(ExpectedProcessor);
    Expect<Integer>(Driver.ProbeCount).ToBe(1);
    InvocationOptions := BuildCompilerInvocationOptions('', False);
    Arguments := Driver.BuildArguments(Request, InvocationOptions);
    Expect<Boolean>(ArgumentsContain(Arguments,
      '-P' + Request.Target.Architecture)).ToBe(False);
    Expect<Boolean>(ArgumentsContain(Arguments,
      '-T' + Request.Target.OS)).ToBe(False);
    Expect<Integer>(Driver.ProbeCount).ToBe(1);
  finally
    Driver.Free;
  end;
end;

procedure TLWPTFPCCompilerDriverTests.
  TestExplicitProcessorOverrideStillDispatches;
begin
  RunIsolatedCase(IsolatedExplicitProcessorCase);
end;

procedure TLWPTFPCCompilerDriverTests.
  AssertExplicitProcessorOverrideStillDispatches;
var
  Arguments: LWPT.Core.TStringArray;
  Driver: TMockFPCCompilerDriver;
  InvocationOptions: TLWPTCompilerInvocationOptions;
  Request: TLWPTBuildRequest;
begin
  Driver := TMockFPCCompilerDriver.Create('mock-fpc');
  try
    Driver.BareProbeOutput := '3.2.2 linux x86_64';
    Driver.DispatchedProbeOutput := '3.2.2 linux aarch64';
    { The env-to-request wiring is one GetEnvironmentVariable line,
      integration-covered by BuildEntries with real subprocess
      environment; faking process env here is not portable (on Linux
      the RTL reads its startup snapshot, so setenv is invisible).
      Apply the override to the request directly -- the exact value an
      explicit FPC_TARGET_CPU produces -- and assert the driver
      validates and dispatches it. }
    Request := CreateFPCBuildRequest('source/example.pas',
      'build/example', Driver);
    Expect<string>(Request.Target.OS).ToBe('linux');
    Expect<string>(Request.Target.Architecture).ToBe('x86_64');
    Request.Target.Architecture := 'aarch64';
    InvocationOptions := BuildCompilerInvocationOptions('', False);
    Arguments := Driver.BuildArguments(Request, InvocationOptions);
    Expect<Boolean>(ArgumentsContain(Arguments, '-Paarch64')).ToBe(True);
    Expect<Boolean>(ArgumentsContain(Arguments, '-Tlinux')).ToBe(True);
    Expect<Integer>(Driver.ProbeCount).ToBe(2);
  finally
    Driver.Free;
  end;
end;

procedure TLWPTFPCCompilerDriverTests.TestProbeTimeoutTerminatesProcessTree;
var
  Driver: TTimeoutFPCCompilerDriver;
  ElapsedMilliseconds, StartedAt: QWord;
  GrandchildPID: Integer;
  ErrorMessage, GrandchildPIDPath, Scratch: string;
  Raised: Boolean;
begin
  Scratch := ExpandFileName('build/tests/tmp/compiler-driver-probe-timeout');
  GrandchildPIDPath := Scratch + '/grandchild-pid';
  RecursiveDelete(Scratch);
  ForceDirectories(Scratch);
  { Reuse the executable already running this suite. A newly copied image can
    spend the entire probe deadline in OS startup before creating its child,
    especially when the machine's full worker budget is active. }
  Driver := TTimeoutFPCCompilerDriver.Create(ExpandFileName(ParamStr(0)));
  Driver.GrandchildPIDPath := GrandchildPIDPath;
  GrandchildPID := 0;
  try
    Raised := False;
    ErrorMessage := '';
    StartedAt := GetTickCount64;
    try
      Driver.DefaultTarget;
    except
      on E: ELWPTCompilerDriverError do
      begin
        ErrorMessage := E.Message;
        Raised := (Pos('failed (exit 124)', E.Message) > 0)
          and (Pos('probe timed out after '
            + IntToStr(TestProbeTimeoutMilliseconds) + ' ms', E.Message) > 0);
      end;
    end;
    ElapsedMilliseconds := GetTickCount64 - StartedAt;
    if not Raised then
      WriteLn('PROBE-TIMEOUT TEST FAILURE: elapsed=', ElapsedMilliseconds,
        ' error="', ErrorMessage, '" pidFile=',
        PayloadIsReadable(GrandchildPIDPath));
    Expect<Boolean>(Raised).ToBe(True);
    Expect<Boolean>(ElapsedMilliseconds
      < QWord(TestProbeCompletionTimeoutSeconds * 1000)).ToBe(True);
    Expect<Boolean>(PayloadIsReadable(GrandchildPIDPath)).ToBe(True);
    if PayloadIsReadable(GrandchildPIDPath) then
    begin
      GrandchildPID := StrToInt(Trim(ReadPayloadText(GrandchildPIDPath)));
      Expect<Boolean>(ProcessIsRunning(GrandchildPID)).ToBe(False);
    end;
  finally
    Driver.Free;
    TerminateTestProcess(GrandchildPID);
    RecursiveDelete(Scratch);
  end;
end;

{ Failure messages show only the probe's first output line, so a probe
  that printed something before it stalled must still report why it
  failed. }
procedure TLWPTFPCCompilerDriverTests.TestTimeoutReasonLeadsProbeOutput;
var
  Driver: TNoisyStallFPCCompilerDriver;
  ErrorMessage: string;
begin
  Driver := TNoisyStallFPCCompilerDriver.Create(ExpandFileName(ParamStr(0)));
  try
    ErrorMessage := '';
    try
      Driver.DefaultTarget;
    except
      on E: ELWPTCompilerDriverError do ErrorMessage := E.Message;
    end;
    Expect<Boolean>(Pos('(exit 124): probe timed out after '
      + IntToStr(TestProbeTimeoutMilliseconds) + ' ms', ErrorMessage) > 0)
      .ToBe(True);
  finally
    Driver.Free;
  end;
end;

{ A probe sees the compile's long deadline, so its output is bounded by
  the shared capture budget instead: a flood past it fails the probe with
  an explicit reason even when the process exits successfully. }
procedure TLWPTFPCCompilerDriverTests.TestProbeOutputPastBudgetFails;
var
  Driver: TFloodFPCCompilerDriver;
  ErrorMessage: string;
begin
  Driver := TFloodFPCCompilerDriver.Create(ExpandFileName(ParamStr(0)));
  try
    ErrorMessage := '';
    try
      Driver.DefaultTarget;
    except
      on E: ELWPTCompilerDriverError do ErrorMessage := E.Message;
    end;
    Expect<Boolean>(Pos('probe output exceeded 16777216 bytes',
      ErrorMessage) > 0).ToBe(True);
  finally
    Driver.Free;
  end;
end;

{ A probe is a compiler process under the same machine load as the
  compile it gates, so each probe process gets the compile's per-process
  deadline: 30 minutes by default, LWPT_COMPILER_TIMEOUT_MS when set. The
  cases run in a child started with the setting in its environment, so the
  production lookup reads it as a real invocation would. }
procedure TLWPTFPCCompilerDriverTests.TestProbeDeadlineIsTheCompileDeadline;
begin
  RunIsolatedCase(IsolatedProbeDeadlineDefaultCase,
    [COMPILER_TIMEOUT_ENVIRONMENT + '=']);
  RunIsolatedCase(IsolatedProbeDeadlineOverrideCase,
    [COMPILER_TIMEOUT_ENVIRONMENT + '=' + IsolatedProbeDeadlineOverride]);
end;

procedure TLWPTFPCCompilerDriverTests.AssertProbeDeadlineIsTheCompileDeadline(
  const AExpected: QWord);
var
  Driver: TLWPTFPCCompilerDriver;
begin
  Driver := TLWPTFPCCompilerDriver.Create;
  try
    Expect<QWord>(Driver.ProbeTimeoutMilliseconds).ToBe(AExpected);
    Expect<QWord>(Driver.ProbeTimeoutMilliseconds)
      .ToBe(Driver.CompilationTimeoutMilliseconds);
  finally
    Driver.Free;
  end;
end;

procedure TLWPTFPCCompilerDriverTests.
  TestProbeFailureNamesCompilerAndTargetRequirement;
var
  Driver: TMockFPCCompilerDriver;
  Raised: Boolean;
  Target: TLWPTTarget;
begin
  Target := Default(TLWPTTarget);
  Target.OS := GetBuildOS;
  if GetBuildArch = 'aarch64' then
    Target.Architecture := 'x86_64'
  else
    Target.Architecture := 'aarch64';
  Driver := TMockFPCCompilerDriver.Create('mock-fpc');
  try
    Driver.ProbeExitCode := 1;
    Driver.ProbeOutput := 'cross compiler is unavailable';
    Raised := False;
    try
      Driver.ProbeCapabilities(Target);
    except
      on E: ELWPTCompilerDriverError do
      begin
        Raised := (Pos('compiler "' + FPC_COMPILER_ID + '"', E.Message) > 0)
          and (Pos(Target.OS + '/' + Target.Architecture, E.Message) > 0)
          and (Pos('cross compiler is unavailable', E.Message) > 0);
      end;
    end;
    if not Raised then Fail('probe failure did not name its requirement');
    Expect<string>(Driver.LastArguments[0]).ToBe(
      '-P' + Target.Architecture);
    Expect<Integer>(Driver.ProbeCount).ToBe(2);
    try
      Driver.ProbeCapabilities(Target);
    except
      on E: ELWPTCompilerDriverError do;
    end;
    Expect<Integer>(Driver.ProbeCount).ToBe(2);
  finally
    Driver.Free;
  end;
end;

procedure TLWPTFPCCompilerDriverTests.TestProbeRejectsUnexpectedTargetTuple;
var
  Driver: TMockFPCCompilerDriver;
  Raised: Boolean;
  Target: TLWPTTarget;
begin
  Target := Default(TLWPTTarget);
  Target.OS := 'windows';
  Target.Architecture := 'x86_64';
  Driver := TMockFPCCompilerDriver.Create('mock-fpc');
  try
    Driver.BareProbeOutput := '3.2.2 win32 i386';
    Driver.DispatchedProbeOutput := '3.2.2 win32 i386';
    Raised := False;
    try
      Driver.ProbeCapabilities(Target);
    except
      on E: ELWPTCompilerDriverError do
        Raised := (Pos('compiler "' + FPC_COMPILER_ID + '"', E.Message) > 0)
          and (Pos(Target.OS + '/' + Target.Architecture, E.Message) > 0)
          and (Pos('returned target "win32/i386"', E.Message) > 0);
    end;
    Expect<Boolean>(Raised).ToBe(True);
    Expect<Integer>(Driver.ProbeCount).ToBe(2);
  finally
    Driver.Free;
  end;
end;

procedure TLWPTFPCCompilerDriverTests.
  TestCapabilitiesAreDefensiveAndDoNotAdvertiseUnits;
var
  Capabilities: TLWPTCompilerCapabilities;
  Driver: TMockFPCCompilerDriver;
  Raised: Boolean;
  Request: TLWPTBuildRequest;
  Target: TLWPTTarget;
begin
  Target := Default(TLWPTTarget);
  Target.OS := GetBuildOS;
  Target.Architecture := GetBuildArch;
  Driver := TMockFPCCompilerDriver.Create('mock-fpc');
  try
    Driver.ProbeOutput := FixtureProbeOutput('3.2.2', Target);
    Capabilities := Driver.ProbeCapabilities(Target);
    Expect<Integer>(Length(Capabilities.OutputKinds)).ToBe(2);
    Expect<Boolean>(ArgumentsContain(Capabilities.OutputKinds,
      BUILD_OUTPUT_UNIT)).ToBe(False);
    Request := FixtureRequest('source/example.pas', 'build/example');
    Request.OutputKind := BUILD_OUTPUT_UNIT;
    Raised := False;
    try
      EnsureBuildRequestCompatible(Request, Capabilities);
    except
      on E: ELWPTCompilerDriverError do
        Raised := (Pos('output "unit"', E.Message) > 0)
          and (Pos('output kind is not supported', E.Message) > 0);
    end;
    Expect<Boolean>(Raised).ToBe(True);

  finally
    Driver.Free;
  end;
end;

procedure TLWPTFPCCompilerDriverTests.TestBuildArgumentsPreserveBuildFlagSet;
var
  Arguments: LWPT.Core.TStringArray;
  BootstrapSource, CrossProcessor: string;
  Driver: TMockFPCCompilerDriver;
  InvocationOptions: TLWPTCompilerInvocationOptions;
  Request: TLWPTBuildRequest;
  NativeTarget: TLWPTTarget;
begin
  Request := FixtureRequest('source/app.pas', 'session/bin/app');
  NativeTarget := Request.Target;
  if GetBuildArch = 'aarch64' then CrossProcessor := 'x86_64'
  else CrossProcessor := 'aarch64';
  Request.Target.Architecture := CrossProcessor;
  Request.Mode := BUILD_MODE_RELEASE;
  SetLength(Request.Inputs.Defines, 1);
  Request.Inputs.Defines[0] := 'PRODUCTION';
  SetLength(Request.Inputs.UnitPaths, 1);
  Request.Inputs.UnitPaths[0] := 'source';
  SetLength(Request.Inputs.IncludePaths, 1);
  Request.Inputs.IncludePaths[0] := 'include';
  SetLength(Request.Inputs.ExtraArguments, 2);
  Request.Inputs.ExtraArguments[0] := '-dISSUE95_FLAG';
  Request.Inputs.ExtraArguments[1] := '-k-ld_classic';
  InvocationOptions := BuildCompilerInvocationOptions('lwpt.cfg', False);
  Driver := TMockFPCCompilerDriver.Create('fpc-under-test');
  try
    Driver.BareProbeOutput := FixtureProbeOutput('3.2.2', NativeTarget);
    Driver.DispatchedProbeOutput := FixtureProbeOutput('3.2.2',
      Request.Target);
    Arguments := Driver.BuildArguments(Request, InvocationOptions);
    ExpectArguments(Arguments, ['-P' + CrossProcessor,
      '-T' + FixtureFPCOperatingSystem(Request.Target),
      '-FEsession/bin', '-FUsession/bin/units',
      '@lwpt.cfg', '-Fusource', '-Fiinclude',
      '-Sh', '-O4', '-dPRODUCTION', '-Xs', '-CX', '-XX', '-B',
      '-dISSUE95_FLAG', '-k-ld_classic',
      '-osession/bin/app', 'source/app.pas']);

    Request.Target.Architecture := GetBuildArch;
    Request.Mode := BUILD_MODE_DEV;
    SetLength(Request.Inputs.Defines, 0);
    InvocationOptions := BuildCompilerInvocationOptions('lwpt.cfg', True);
    Arguments := Driver.BuildArguments(Request, InvocationOptions);
    ExpectArguments(Arguments, ['-FEsession/bin', '-FUsession/bin/units',
      '@lwpt.cfg', '-Fusource', '-Fiinclude', '-Sh', '-O-', '-gw',
      '-godwarfsets', '-gl', '-Ct', '-Cr', '-Sa', '-B',
      '-dISSUE95_FLAG', '-k-ld_classic', '-osession/bin/app',
      'source/app.pas']);
    BootstrapSource := ReadBinaryFile('scripts/bootstrap.pas');
    Expect<Boolean>(Pos('''-O-''', BootstrapSource) > 0)
      .ToBe(True);
    Expect<Boolean>(Pos('''-gw''', BootstrapSource) > 0)
      .ToBe(True);
    Expect<Boolean>(Pos('''-godwarfsets''', BootstrapSource) > 0).ToBe(True);
    Expect<Boolean>(Pos('''-gl''', BootstrapSource) > 0)
      .ToBe(True);
    Expect<Boolean>(Pos('''-Ct''', BootstrapSource) > 0)
      .ToBe(True);
    Expect<Boolean>(Pos('''-Cr''', BootstrapSource) > 0)
      .ToBe(True);
    Expect<Boolean>(Pos('''-Sa''', BootstrapSource) > 0)
      .ToBe(True);

    Request.Mode := BUILD_MODE_RELEASE;
    InvocationOptions := PascalSourceCompilerInvocationOptions('');
    InvocationOptions.RebuildPolicy := crpForce;
    Arguments := Driver.BuildArguments(Request, InvocationOptions);
    Expect<Boolean>(ArgumentsContain(Arguments, '-B')).ToBe(True);
  finally
    Driver.Free;
  end;
end;

procedure TLWPTFPCCompilerDriverTests.TestLibraryArguments;
var
  Arguments: LWPT.Core.TStringArray;
  Driver: TMockFPCCompilerDriver;
  i, Own, Recorded: Integer;
  Raised: string;
  Request: TLWPTBuildRequest;
begin
  Request := FixtureRequest('source/probe.pas', 'session/bin/libprobe.dylib');
  Request.Target.OS := 'darwin';
  Request.Target.Architecture := 'aarch64';
  Request.OutputKind := BUILD_OUTPUT_LIBRARY;
  Request.Outputs.LinkedName := '@rpath/libprobe.dylib';
  Request.Inputs.ExtraArguments := ['-k-own_option'];
  Driver := TMockFPCCompilerDriver.Create('fpc-under-test');
  try
    Driver.ProbeOutput := FixtureProbeOutput('3.2.2', Request.Target);
    Arguments := Driver.BuildArguments(Request,
      BuildCompilerInvocationOptions('', False));
    Recorded := -1;
    Own := -1;
    for i := 1 to High(Arguments) do
      if (Arguments[i] = '-k@rpath/libprobe.dylib')
         and (Arguments[i - 1] = '-k-install_name') then Recorded := i
      else if Arguments[i] = '-k-own_option' then Own := i;
    Expect<Boolean>(Recorded > 0).ToBe(True);
    { The entry's flags follow, so its own linker options win. }
    Expect<Boolean>(Own > Recorded).ToBe(True);

    { FPC itself passes the soname, taken from the -o file. }
    Request.Target.OS := 'linux';
    Request.Outputs.Artifact := 'session/bin/libprobe.so.1';
    Request.Outputs.LinkedName := 'libprobe.so.1';
    Driver.ProbeOutput := FixtureProbeOutput('3.2.2', Request.Target);
    Arguments := Driver.BuildArguments(Request,
      BuildCompilerInvocationOptions('', False));
    Expect<Boolean>(ArgumentsContain(Arguments,
      '-osession/bin/libprobe.so.1')).ToBe(True);
    Expect<Boolean>(ArgumentsContain(Arguments, '-k-install_name'))
      .ToBe(False);
    Request.Outputs.LinkedName := 'lib' + StringOfChar('x', 70);
    Raised := '';
    try
      Driver.BuildArguments(Request,
        BuildCompilerInvocationOptions('', False));
    except
      on E: ELWPTCompilerDriverError do Raised := E.Message;
    end;
    Expect<Boolean>(Pos('at most 72 characters of a soname', Raised) > 0)
      .ToBe(True);
  finally
    Driver.Free;
  end;
end;

procedure TLWPTFPCCompilerDriverTests.TestExtraArgumentValidation;
const
  ManagedOverrideArguments: array[0..7] of string = (
    '-FUshared-output',
    '-Vunprobed',
    '-CaEABI',
    '-FCalternate-rc',
    '-FDalternate-tools',
    '-FLalternate-linker',
    '-FRalternate-resource-linker',
    '-XPalternate-prefix-'
  );
var
  Arguments: LWPT.Core.TStringArray;
  ArgumentIndex: Integer;
  Driver: TMockFPCCompilerDriver;
  ErrorMessage: string;
  Request: TLWPTBuildRequest;
begin
  Request := FixtureRequest('source/app.pas', 'session/bin/app');
  Driver := TMockFPCCompilerDriver.Create('fpc-under-test');
  try
    Driver.ProbeOutput := FixtureProbeOutput('3.2.2', Request.Target);
    SetLength(Request.Inputs.ExtraArguments, 1);
    Request.Inputs.ExtraArguments[0] := '@project.fpc.cfg';
    ErrorMessage := '';
    try
      Arguments := Driver.BuildArguments(Request,
        BuildCompilerInvocationOptions('', False));
    except
      on E: ELWPTCompilerDriverError do
        ErrorMessage := E.Message;
    end;
    Expect<string>(ErrorMessage).ToBe(
      'compiler "fpc" extra argument 0 must be an option beginning with "-"; '
      + 'positional and response-file arguments are not allowed');

    for ArgumentIndex := Low(ManagedOverrideArguments) to
      High(ManagedOverrideArguments) do
    begin
      Request.Inputs.ExtraArguments[0] :=
        ManagedOverrideArguments[ArgumentIndex];
      ErrorMessage := '';
      try
        Arguments := Driver.BuildArguments(Request,
          BuildCompilerInvocationOptions('', False));
      except
        on E: ELWPTCompilerDriverError do
          ErrorMessage := E.Message;
      end;
      Expect<string>(ErrorMessage).ToBe(
        'compiler "fpc" extra argument "'
        + ManagedOverrideArguments[ArgumentIndex] + '" is managed by LWPT '
        + 'and cannot override the selected compiler, requested target, or '
        + 'private compiler outputs');
    end;
  finally
    Driver.Free;
  end;
end;

{ FPC reads -XX- as -XX followed by -X-, which clears stripping: the release
  build then kept its symbol table. }
procedure TLWPTFPCCompilerDriverTests.TestReleaseKeepsStripping;

  function Refusal(const AMode: string; const AFlags: array of string;
    const AOS: string = ''; const AArchitecture: string = '';
    const ADirectCompiler: Boolean = False): string;
  var
    Driver: TMockFPCCompilerDriver;
    FlagIndex: Integer;
    NativeTarget: TLWPTTarget;
    Request: TLWPTBuildRequest;
  begin
    Result := '';
    Request := FixtureRequest('source/app.pas', 'session/bin/app');
    NativeTarget := Request.Target;
    if AOS <> '' then
    begin
      Request.Target.OS := AOS;
      Request.Target.Architecture := AArchitecture;
    end;
    Request.Mode := AMode;
    SetLength(Request.Inputs.ExtraArguments, Length(AFlags));
    for FlagIndex := 0 to High(AFlags) do
      Request.Inputs.ExtraArguments[FlagIndex] := AFlags[FlagIndex];
    Driver := TMockFPCCompilerDriver.Create('fpc-under-test');
    try
      Driver.DirectCompiler := ADirectCompiler;
      Driver.BareProbeOutput := FixtureProbeOutput('3.2.2', NativeTarget);
      Driver.DispatchedProbeOutput := FixtureProbeOutput('3.2.2',
        Request.Target);
      try
        Driver.BuildArguments(Request,
          BuildCompilerInvocationOptions('', False));
      except
        on E: ELWPTCompilerDriverError do Result := E.Message;
      end;
    finally
      Driver.Free;
    end;
  end;

  function Expected(const AFlag: string): string;
  begin
    Result := 'compiler "fpc" extra argument "' + AFlag + '" turns off the '
      + '-Xs of a release build, because FPC reads its "-" as the option -X-, '
      + 'which clears stripping and restores the default link type; write -XS '
      + 'to link without smart linking, or -Xs- to keep the symbol table';
  end;

begin
  Expect<string>(Refusal(BUILD_MODE_RELEASE, ['-CX-', '-XX-']))
    .ToBe(Expected('-XX-'));
  Expect<string>(Refusal(BUILD_MODE_RELEASE, ['-X-'])).ToBe(Expected('-X-'));
  Expect<string>(Refusal(BUILD_MODE_RELEASE, ['-XD-'])).ToBe(Expected('-XD-'));
  Expect<string>(Refusal(BUILD_MODE_RELEASE, ['-Xs', '-XtX-']))
    .ToBe(Expected('-XtX-'));
  Expect<string>(Refusal(BUILD_MODE_RELEASE, ['-Xs-', '-XX-']))
    .ToBe(Expected('-XX-'));

  { The way to leave smart linking out, a later -Xs and an explicit -Xs-. }
  Expect<string>(Refusal(BUILD_MODE_RELEASE, ['-CX-', '-XS'])).ToBe('');
  Expect<string>(Refusal(BUILD_MODE_RELEASE, ['-XX-', '-Xs'])).ToBe('');
  Expect<string>(Refusal(BUILD_MODE_RELEASE, ['-XX-s'])).ToBe('');
  Expect<string>(Refusal(BUILD_MODE_RELEASE, ['-XX-', '-Xs-'])).ToBe('');
  Expect<string>(Refusal(BUILD_MODE_RELEASE, ['-Xm-'])).ToBe('');
  Expect<string>(Refusal(BUILD_MODE_RELEASE, ['-Xe-'])).ToBe('');
  Expect<string>(Refusal(BUILD_MODE_RELEASE, ['-Xs+'])).ToBe('');
  { FPC takes a sign after "u" only on its UF2 targets. }
  Expect<string>(Refusal(BUILD_MODE_RELEASE, ['-Xu-'])).ToBe(Expected('-Xu-'));
  Expect<string>(Refusal(BUILD_MODE_RELEASE, ['-Xu-'], 'embedded', 'arm'))
    .ToBe('');
  Expect<string>(Refusal(BUILD_MODE_RELEASE, ['-XX-'], 'embedded', 'arm'))
    .ToBe(Expected('-XX-'));
  { A value is not read as letters, and the launcher takes -Xp for itself. }
  Expect<string>(Refusal(BUILD_MODE_RELEASE, ['-XRsys-root', '-XMmain-',
    '-XLAc=c-alias', '-Xp/opt/fpc-bin'])).ToBe('');
  Expect<string>(Refusal(BUILD_MODE_RELEASE, ['-XX-', '-Xp/opt/tools']))
    .ToBe(Expected('-XX-'));
  { The compiler skips a "p", also at the start when no launcher reads it. }
  Expect<string>(Refusal(BUILD_MODE_RELEASE, ['-XXp-'])).ToBe(Expected('-XXp-'));
  Expect<string>(Refusal(BUILD_MODE_RELEASE, ['-XX-ps'])).ToBe('');
  Expect<string>(Refusal(BUILD_MODE_RELEASE, ['-Xp-'], '', '', True))
    .ToBe(Expected('-Xp-'));
  Expect<string>(Refusal(BUILD_MODE_RELEASE, ['-XX-', '-Xps'], '', '', True))
    .ToBe('');
  Expect<string>(Refusal(BUILD_MODE_RELEASE, ['-Xp-'])).ToBe('');
  { A dev build adds no -Xs. }
  Expect<string>(Refusal(BUILD_MODE_DEV, ['-CX-', '-XX-'])).ToBe('');
end;

procedure TLWPTFPCCompilerDriverTests.
  TestBuildArgumentsPreserveTestCompileFlagSet;
begin
  RunIsolatedCase(IsolatedUnitPathsCase);
end;

procedure TLWPTFPCCompilerDriverTests.
  AssertBuildArgumentsPreserveTestCompileFlagSet;
var
  Arguments: LWPT.Core.TStringArray;
  ConfigurationPath, Scratch: string;
  Driver: TMockFPCCompilerDriver;
  InvocationOptions: TLWPTCompilerInvocationOptions;
  Request: TLWPTBuildRequest;
begin
  Scratch := ExpandFileName('build/tests/tmp/compiler-driver-arguments');
  RecursiveDelete(Scratch);
  ForceDirectories(Scratch);
  ConfigurationPath := Scratch + '/test.cfg';
  WriteTextFile(ConfigurationPath, '# comment' + LineEnding
    + '-Fuconfig/unit' + LineEnding + '-Ficonfig/include' + LineEnding);
  Request := FixtureRequest('source/example.pas', 'session/example');
  SetLength(Request.Inputs.UnitPaths, 1);
  Request.Inputs.UnitPaths[0] := 'source';
  SetLength(Request.Inputs.IncludePaths, 1);
  Request.Inputs.IncludePaths[0] := 'source';
  InvocationOptions := PascalSourceCompilerInvocationOptions(
    ConfigurationPath);
  Driver := TMockFPCCompilerDriver.Create('fpc-under-test');
  try
    Driver.ProbeOutput := FixtureProbeOutput('3.2.2', Request.Target);
    Arguments := Driver.BuildArguments(Request, InvocationOptions);
    ExpectArguments(Arguments, ['-FEsession',
      '-FUsession/units', '@' + ConfigurationPath, '-Fusource',
      '-Fisource', '-Sh', '-O-', '-gw', '-godwarfsets', '-gl', '-Ct', '-Cr',
      '-Sa', '-osession/example', 'source/example.pas']);
    Request.Mode := BUILD_MODE_RELEASE;
    Arguments := Driver.BuildArguments(Request, InvocationOptions);
    ExpectArguments(Arguments, ['-FEsession',
      '-FUsession/units', '@' + ConfigurationPath, '-Fusource',
      '-Fisource', '-Sh', '-O4', '-Xs', '-CX', '-XX',
      '-osession/example', 'source/example.pas']);
  finally
    Driver.Free;
    RecursiveDelete(Scratch);
  end;
end;

{$IFDEF UNIX}
{ Test workers capture lwpt.cfg while sibling workers launch compilers. A
  child spawned inside that read must neither start in the open window nor
  keep the configuration descriptor. }
procedure TLWPTFPCCompilerDriverTests.
  TestConfigurationCaptureKeepsChildrenOut;
const
  PROBE_MAXIMUM_SPAWNS = 2;
var
  ConfigurationPath, Scratch: string;
  Driver: TMockFPCCompilerDriver;
  Request: TLWPTBuildRequest;
begin
  Scratch := ExpandFileName('build/tests/tmp/compiler-driver-cfg-guard-'
    + IntToStr(GetProcessID) + '-' + IntToStr(GetTickCount64));
  ForceDirectories(Scratch);
  ConfigurationPath := Scratch + '/guarded.cfg';
  WriteTextFile(ConfigurationPath, '-Fuconfig/unit' + LineEnding);
  Request := FixtureRequest('source/example.pas', 'session/example');
  Driver := TMockFPCCompilerDriver.Create('fpc-under-test');
  try
    Driver.ProbeOutput := FixtureProbeOutput('3.2.2', Request.Target);
    ArmSpawnGuardProbe(ConfigurationPath, Scratch + '/probe',
      PROBE_MAXIMUM_SPAWNS);
    try
      CaptureCompilerOptions(GetCurrentDir, Driver.BuildArguments(Request,
        PascalSourceCompilerInvocationOptions(ConfigurationPath)), Request);
    finally
      DisarmSpawnGuardProbe;
    end;
    Expect<string>(SpawnGuardProbeError).ToBe('');
    Expect<Boolean>(SpawnGuardProbeAttempts >= 1).ToBe(True);
    Expect<Integer>(SpawnGuardProbeEscapes).ToBe(0);
    Expect<Integer>(SpawnGuardProbeUnprotectedDescriptors).ToBe(0);
    Expect<Integer>(SpawnGuardProbeLiveChildren)
      .ToBe(SpawnGuardProbeAttempts);
    Expect<Integer>(SpawnGuardProbeInheritedPublications).ToBe(0);
    Expect<string>(SpawnGuardProbeError).ToBe('');
  finally
    ReleaseSpawnGuardProbeChildren;
    Driver.Free;
    RecursiveDelete(Scratch);
  end;
end;
{$ENDIF}

procedure TLWPTFPCCompilerDriverTests.
  TestIncompatibleVersionNamesCompilerAndRequirement;
var
  Capabilities: TLWPTCompilerCapabilities;
  Raised: Boolean;
  Request: TLWPTBuildRequest;
begin
  Request := FixtureRequest('source/example.pas', 'build/example');
  Request.Compiler.VersionConstraint := '^4.0.0';
  Capabilities := DefaultCompilerCapabilities;
  Capabilities.CompilerID := FPC_COMPILER_ID;
  Capabilities.VersionIdentity := '3.2.2';
  SetLength(Capabilities.Targets, 1);
  Capabilities.Targets[0] := Request.Target;
  SetLength(Capabilities.OutputKinds, 1);
  Capabilities.OutputKinds[0] := BUILD_OUTPUT_EXECUTABLE;
  SetLength(Capabilities.Modes, 1);
  Capabilities.Modes[0] := BUILD_MODE_DEV;
  Raised := False;
  try
    EnsureBuildRequestCompatible(Request, Capabilities);
  except
    on E: ELWPTCompilerDriverError do
      Raised := (Pos('compiler "' + FPC_COMPILER_ID + '"', E.Message) > 0)
        and (Pos('version "^4.0.0"', E.Message) > 0)
        and (Pos('compiler version constraint is not satisfied',
          E.Message) > 0);
  end;
  if not Raised then
    Fail('version incompatibility did not name compiler and requirement');
  Expect<Boolean>(Raised).ToBe(True);
end;

procedure TLWPTFPCCompilerDriverTests.TestFailureClassification;
var
  Driver: TLWPTFPCCompilerDriver;
  Failure: TLWPTCompilerFailure;
begin
  Driver := TLWPTFPCCompilerDriver.Create;
  try
    Failure := Driver.ClassifyFailure(1,
      'Fatal: Compilation raised exception internally');
    Expect<Integer>(Ord(Failure.Kind)).ToBe(Ord(cfkStaleArtefact));
    Expect<string>(Failure.Summary).ToBe('FAILED (fpc exit 1)');
    Expect<Boolean>(Pos('stale FPC build artefacts', Failure.Recovery) > 0)
      .ToBe(True);

    Failure := Driver.ClassifyFailure(1,
      'bad.pas(3,3) Error: Identifier not found');
    Expect<Integer>(Ord(Failure.Kind)).ToBe(Ord(cfkCompilation));
    Expect<string>(Failure.Recovery).ToBe('');

    Failure := Driver.ClassifyFailure(1,
      'Error while compiling resources -> compile with -vd');
    Expect<Integer>(Ord(Failure.Kind)).ToBe(Ord(cfkStaleArtefact));

    Failure := Driver.ClassifyFailure(1,
      'fpcres: Error: Cannot open file build/app.reslst');
    Expect<Integer>(Ord(Failure.Kind)).ToBe(Ord(cfkStaleArtefact));

    Failure := Driver.ClassifyFailure(1,
      'Writing resource list build/app.reslst');
    Expect<Integer>(Ord(Failure.Kind)).ToBe(Ord(cfkCompilation));

    Failure := Driver.ClassifyFailure(0, '');
    Expect<Integer>(Ord(Failure.Kind)).ToBe(Ord(cfkNone));
  finally
    Driver.Free;
  end;
end;

procedure TLWPTFPCCompilerDriverTests.
  TestFailingCompileProducesStructuredErrorDiagnostic;
var
  BuildResult: TLWPTBuildResult;
  Driver: TLWPTFPCCompilerDriver;
  ErrorDiagnosticFound, OriginExpected, OriginFound,
    OriginSound: Boolean;
  ExitCode, DiagnosticIndex: Integer;
  Output, Scratch, SourcePath: string;
  Request: TLWPTBuildRequest;
begin
  Scratch := ExpandFileName('build/tests/tmp/compiler-driver-failure');
  RecursiveDelete(Scratch);
  ForceDirectories(Scratch + '/bin/units');
  SourcePath := Scratch + '/Broken.pas';
  WriteTextFile(SourcePath, 'program Broken;' + LineEnding + LineEnding
    + '{$mode delphi}{$H+}' + LineEnding + LineEnding + 'begin' + LineEnding
    + '  MissingIdentifier;' + LineEnding + 'end.' + LineEnding);
  Request := FixtureRequest(SourcePath, Scratch + '/bin/broken');
  Driver := TLWPTFPCCompilerDriver.Create;
  try
    ExitCode := RunCompiler(Driver, Request, Output);
    BuildResult := Driver.NormalizeResult(Request, ExitCode, Output);
    ErrorDiagnosticFound := False;
    OriginFound := False;
    OriginSound := True;
    for DiagnosticIndex := 0 to High(BuildResult.Diagnostics) do
      if BuildResult.Diagnostics[DiagnosticIndex].Severity
        = DIAGNOSTIC_ERROR then
      begin
        ErrorDiagnosticFound := True;
        if Pos('Broken.pas', BuildResult.Diagnostics[DiagnosticIndex].Path)
          > 0 then
        begin
          OriginFound := True;
          OriginSound := OriginSound
            and (BuildResult.Diagnostics[DiagnosticIndex].Line > 0)
            and (BuildResult.Diagnostics[DiagnosticIndex].MessageText <> '');
        end;
      end;
    { The file-origin expectation holds only when the compiler reached the
      semantic error; a config-level Fatal without a source origin is an
      environment shape, not a parser defect. }
    { No banner assertion: verbosity config (e.g. choco's fpc.cfg on
      Windows) legitimately suppresses the compiler banner; the exit
      code and parsed diagnostics already prove the real compiler ran. }
    OriginExpected := Pos('Broken.pas(', Output) > 0;
    if (not BuildResult.Success) and ErrorDiagnosticFound
       and ((not OriginExpected) or (OriginFound and OriginSound)) then
      Expect<Boolean>(True).ToBe(True)
    else
    begin
      { Self-diagnose: name the failed condition and dump the evidence. }
      WriteLn('STRUCTURED-DIAGNOSTIC TEST FAILURE: success=',
        BuildResult.Success, ' errorFound=', ErrorDiagnosticFound,
        ' originExpected=', OriginExpected, ' originFound=', OriginFound,
        ' originSound=', OriginSound, ' exit=', ExitCode);
      WriteLn('parsed diagnostics (', Length(BuildResult.Diagnostics), '):');
      for DiagnosticIndex := 0 to High(BuildResult.Diagnostics) do
        WriteLn('  [', BuildResult.Diagnostics[DiagnosticIndex].Severity,
          '] path="', BuildResult.Diagnostics[DiagnosticIndex].Path,
          '" line=', BuildResult.Diagnostics[DiagnosticIndex].Line,
          ' message="',
          BuildResult.Diagnostics[DiagnosticIndex].MessageText, '"');
      WriteLn('raw compiler output follows:');
      WriteLn(Output);
      Expect<Boolean>(False).ToBe(True);
    end;
  finally
    Driver.Free;
    RecursiveDelete(Scratch);
  end;
end;

procedure TLWPTFPCCompilerDriverTests.TestFailedLinkShowsTheLinkersMessage;
const
  MISSING_SYMBOL = 'lwpt_symbol_not_there';
var
  BuildResult: TLWPTBuildResult;
  Driver: TLWPTFPCCompilerDriver;
  ErrorText, Output, Scratch, SourcePath: string;
  ExitCode: Integer;
  Request: TLWPTBuildRequest;
begin
  Scratch := ExpandFileName('build/tests/tmp/compiler-driver-link-failure');
  RecursiveDelete(Scratch);
  ForceDirectories(Scratch + '/bin/units');
  SourcePath := Scratch + '/Unlinked.pas';
  WriteTextFile(SourcePath, 'program Unlinked;' + LineEnding
    + 'procedure Missing; cdecl; external name ''' + MISSING_SYMBOL + ''';'
    + LineEnding + 'begin' + LineEnding + '  Missing;' + LineEnding + 'end.'
    + LineEnding);
  Request := FixtureRequest(SourcePath, Scratch + '/bin/unlinked');
  Driver := TLWPTFPCCompilerDriver.Create;
  try
    ExitCode := RunCompiler(Driver, Request, Output);
    BuildResult := Driver.NormalizeResult(Request, ExitCode, Output);
    ErrorText := BuildResultErrorMessage(BuildResult);
    if Pos(MISSING_SYMBOL, ErrorText) = 0 then
      Fail('the error does not name the symbol: ' + ErrorText + LineEnding
        + 'raw compiler output follows:' + LineEnding + Output);
    Expect<Boolean>(BuildResult.Success).ToBe(False);
  finally
    Driver.Free;
    RecursiveDelete(Scratch);
  end;
end;

procedure TLWPTFPCCompilerDriverTests.TestLinkerOutputIsBounded;
const
  LINKER_LINES = 23;
  { With -vt, -vx, -l without -vi, and -vq the compiler writes such lines. }
  COMPILER_LINES: array[0..3] of string = (
    'Searching file /usr/lib/crti.o... found',
    'Executing "/usr/bin/ld" with command line "-b elf64-x86-64"',
    'Free Pascal Compiler version 3.2.4 [2026/12/20] for x86_64',
    'Copyright (c) 1993-2026 by Florian Klaempfl and others');
  NUMBERED_ERROR = 'works.pas(3,16) Error: (9013) Error while linking';
var
  CompilerLine, Output: string;
  Driver: TLWPTFPCCompilerDriver;
  LineIndex: Integer;

  function ErrorText(const AOutput: string): string;
  begin
    Result := BuildResultErrorMessage(Driver.NormalizeResult(
      FixtureRequest('source/works.pas', 'build/works'), 1, AOutput));
  end;

begin
  Driver := TLWPTFPCCompilerDriver.Create('fpc-under-test');
  try
    Expect<string>(ErrorText('Compiling works.pas' + LineEnding
      + 'works.pas(2,1) Note: a note' + LineEnding
      + 'Linking build/works' + LineEnding
      + 'wasm-ld: error: --compress-relocations is incompatible' + LineEnding
      + 'works.pas(3,16) Error: Error while linking' + LineEnding
      + 'Fatal: Compilation aborted')).ToBe(
      'works.pas(3,16): Error while linking' + LineEnding
      + 'wasm-ld: error: --compress-relocations is incompatible');
    Expect<string>(ErrorText('(9015) Linking build/works' + LineEnding
      + 'ld: cannot find -lmissing' + LineEnding + NUMBERED_ERROR)).ToBe(
      'works.pas(3,16): (9013) Error while linking' + LineEnding
      + 'ld: cannot find -lmissing');
    for CompilerLine in COMPILER_LINES do
      Expect<string>(ErrorText(CompilerLine + LineEnding
        + 'ld: cannot find -lmissing' + LineEnding + NUMBERED_ERROR)).ToBe(
        'works.pas(3,16): (9013) Error while linking' + LineEnding
        + 'ld: cannot find -lmissing');
    { The linker wrote nothing. }
    Expect<string>(ErrorText('Linking build/works' + LineEnding
      + 'Error: Error while linking')).ToBe('Error while linking');
    Output := 'Linking build/works' + LineEnding;
    for LineIndex := 1 to LINKER_LINES do
      Output := Output + 'ld: line ' + IntToStr(LineIndex) + LineEnding;
    Output := ErrorText(Output + 'Error: Error while linking');
    Expect<Boolean>(Pos('ld: line 10' + LineEnding
      + '(3 more lines in the log)' + LineEnding + 'ld: line 14' + LineEnding,
      Output) > 0).ToBe(True);
    Expect<Boolean>(Pos('ld: line 23', Output) > 0).ToBe(True);
  finally
    Driver.Free;
  end;
end;

procedure TLWPTFPCCompilerDriverTests.
  TestSuccessfulCompileProducesNoErrorDiagnostics;
var
  BuildResult: TLWPTBuildResult;
  Driver: TLWPTFPCCompilerDriver;
  ExitCode, DiagnosticIndex: Integer;
  Output, Scratch, SourcePath: string;
  Request: TLWPTBuildRequest;
begin
  Scratch := ExpandFileName('build/tests/tmp/compiler-driver-success');
  RecursiveDelete(Scratch);
  ForceDirectories(Scratch + '/bin/units');
  SourcePath := Scratch + '/Works.pas';
  WriteTextFile(SourcePath, 'program Works;' + LineEnding + LineEnding
    + '{$mode delphi}{$H+}' + LineEnding + LineEnding + 'begin' + LineEnding
    + 'end.' + LineEnding);
  Request := FixtureRequest(SourcePath, Scratch + '/bin/works');
  Driver := TLWPTFPCCompilerDriver.Create;
  try
    ExitCode := RunCompiler(Driver, Request, Output);
    BuildResult := Driver.NormalizeResult(Request, ExitCode, Output);
    Expect<Boolean>(BuildResult.Success).ToBe(True);
    for DiagnosticIndex := 0 to High(BuildResult.Diagnostics) do
      Expect<Boolean>(BuildResult.Diagnostics[DiagnosticIndex].Severity
        = DIAGNOSTIC_ERROR).ToBe(False);
    Expect<Integer>(Length(BuildResult.Artifacts)).ToBe(1);
    Expect<string>(BuildResult.Artifacts[0].Path).ToBe(
      FixtureArtifactPath(Request));
  finally
    Driver.Free;
    RecursiveDelete(Scratch);
  end;
end;

procedure TLWPTFPCCompilerDriverTests.
  TestDiagnosticGrammarRejectsSeverityFalsePositives;
var
  BuildResult: TLWPTBuildResult;
  Driver: TLWPTFPCCompilerDriver;
  Request: TLWPTBuildRequest;
begin
  Request := FixtureRequest('source/works.pas', 'build/works');
  Driver := TLWPTFPCCompilerDriver.Create('fpc-under-test');
  try
    BuildResult := Driver.NormalizeResult(Request, 0,
      '/tmp/Error: directory/works.pas(4,2) Note: compiled despite path text'
      + LineEnding
      + 'works.pas(5,3) Note: message mentions Error: as plain text'
      + LineEnding
      + 'ordinary output contains Warning: but has no diagnostic origin');
    Expect<Boolean>(BuildResult.Success).ToBe(True);
    Expect<Integer>(Length(BuildResult.Diagnostics)).ToBe(2);
    Expect<string>(BuildResult.Diagnostics[0].Severity).ToBe(DIAGNOSTIC_INFO);
    Expect<Boolean>(Pos('/tmp/Error: directory/works.pas',
      BuildResult.Diagnostics[0].Path) > 0).ToBe(True);
    Expect<string>(BuildResult.Diagnostics[1].Severity).ToBe(DIAGNOSTIC_INFO);
    Expect<string>(BuildResult.Diagnostics[1].MessageText).ToBe(
      'message mentions Error: as plain text');
  finally
    Driver.Free;
  end;
end;

{ The lines are copied from fpc -vt. The Windows path is composed. }
procedure TLWPTFPCCompilerDriverTests.
  TestIncludeTraceMatchesEveryCompilerWording;
var
  Path: string;
begin
  { FPC 3.2 }
  Expect<Boolean>(IsFPCIncludeRead(
    'u.pas(1,20)  Start reading includefile src/value.inc', Path)).ToBe(True);
  Expect<string>(Path).ToBe('src/value.inc');
  Expect<Boolean>(IsFPCIncludeReturn('value.inc(2)  Back in u.pas')).ToBe(True);
  { FPC 3.3.1 }
  Expect<Boolean>(IsFPCIncludeRead(
    'u.pas(1,20) Start reading include file src/value.inc', Path)).ToBe(True);
  Expect<string>(Path).ToBe('src/value.inc');
  Expect<Boolean>(IsFPCIncludeReturn('value.inc(2) Back in u.pas')).ToBe(True);
  { The rest of the line is the path, spaces included. }
  Expect<Boolean>(IsFPCIncludeRead(
    'C:\My App\u.pas(12) Start reading include file C:\My App\my value.inc',
    Path)).ToBe(True);
  Expect<string>(Path).ToBe('C:\My App\my value.inc');
  { Without a source position it is not a compiler trace line. }
  Expect<Boolean>(IsFPCIncludeRead(
    'hook: Start reading include file src/value.inc', Path)).ToBe(False);
  Expect<string>(Path).ToBe('');
  Expect<Boolean>(IsFPCIncludeReturn('hook (2 of 3): Back in u.pas')).ToBe(False);
  Expect<Boolean>(IsFPCIncludeReturn(
    'u.pas(1,20) Start reading include file src/value.inc')).ToBe(False);
end;

procedure TLWPTFPCCompilerDriverTests.
  TestWindowsExecutableArtifactPathIsNormalized;
var
  BuildResult: TLWPTBuildResult;
  Driver: TLWPTFPCCompilerDriver;
  Request: TLWPTBuildRequest;
begin
  Request := FixtureRequest('source/works.pas', 'build/works');
  Request.Target.OS := 'windows';
  Request.Target.Architecture := 'x86_64';
  Driver := TLWPTFPCCompilerDriver.Create('fpc-under-test');
  try
    BuildResult := Driver.NormalizeResult(Request, 0, '');
    Expect<Boolean>(BuildResult.Success).ToBe(True);
    Expect<string>(BuildResult.Artifacts[0].Path).ToBe('build/works.exe');

    { Concrete FPC OS names get the same normalization as the neutral
      "windows" -- a direct win64/win32 cross-build must not record a
      nonexistent extensionless artifact. }
    Request.Target.OS := 'win64';
    BuildResult := Driver.NormalizeResult(Request, 0, '');
    Expect<string>(BuildResult.Artifacts[0].Path).ToBe('build/works.exe');
    Request.Target.OS := 'win32';
    Request.Target.Architecture := 'i386';
    BuildResult := Driver.NormalizeResult(Request, 0, '');
    Expect<string>(BuildResult.Artifacts[0].Path).ToBe('build/works.exe');
  finally
    Driver.Free;
  end;
end;

procedure TLWPTFPCCompilerDriverTests.TestNilDriverBuildRequestIsRejected;
var
  Raised: Boolean;
begin
  Raised := False;
  try
    CreateFPCBuildRequest('source/app.pas', 'build/app', nil);
  except
    on E: ELWPTCompilerDriverError do
      Raised := Pos('without a compiler driver', E.Message) > 0;
  end;
  Expect<Boolean>(Raised).ToBe(True);
end;

procedure TLWPTFPCCompilerDriverTests.
  TestWindowsBareRunnableResolvesFromInheritedPath;
{$IFDEF MSWINDOWS}
var
  Resolved: string;
{$ENDIF}
begin
  {$IFDEF MSWINDOWS}
  Resolved := ResolveRunnableCommand(GetCurrentDir, 'instantfpc');
  if (ExtractFileDrive(Resolved) = '') or not FileExists(Resolved) then
    Fail('bare instantfpc did not resolve to an existing absolute executable; '
      + 'resolved="' + Resolved + '"; LWPT_INSTANTFPC="'
      + SysUtils.GetEnvironmentVariable('LWPT_INSTANTFPC') + '"; PATH="'
      + SysUtils.GetEnvironmentVariable('PATH') + '"');
  Expect<Boolean>(FileExists(Resolved)).ToBe(True);
  {$ELSE}
  Expect<Boolean>(True).ToBe(True);
  {$ENDIF}
end;

procedure TLWPTFPCCompilerDriverTests.SetupTests;
begin
  Test('capability probes cache per target and refresh on demand',
    TestProbeCachesPerTargetAndRefreshesOnDemand);
  Test('capability probes record the compiler build identity',
    TestProbeRecordsCompilerBuildIdentity);
  Test('compiler target aliases keep the Windows architecture exact',
    TestTargetAliases);
  Test('capability probes dispatch operating systems and map Windows',
    TestProbeDispatchesOperatingSystemAndMapsWindows);
  Test('a satisfying bare probe leaves dispatch flags out',
    TestBareProbeSatisfactionLeavesDispatchOut);
  Test('default build request uses the compiler bare-probe target',
    TestDefaultBuildRequestUsesBareProbeTarget);
  Test('explicit processor override still validates and dispatches',
    TestExplicitProcessorOverrideStillDispatches);
  Test('probe failure names compiler and target requirement',
    TestProbeFailureNamesCompilerAndTargetRequirement);
  Test('probe timeout terminates the isolated process tree',
    TestProbeTimeoutTerminatesProcessTree);
  Test('probe deadline is the compile deadline and its override',
    TestProbeDeadlineIsTheCompileDeadline);
  Test('probe output past the capture budget fails the probe',
    TestProbeOutputPastBudgetFails);
  Test('a timeout reason leads output the probe printed before it stalled',
    TestTimeoutReasonLeadsProbeOutput);
  Test('probe rejects a successful response for the wrong target tuple',
    TestProbeRejectsUnexpectedTargetTuple);
  Test('capabilities are defensive and do not advertise unit outputs',
    TestCapabilitiesAreDefensiveAndDoNotAdvertiseUnits);
  Test('build argument translation preserves the build flag set',
    TestBuildArgumentsPreserveBuildFlagSet);
  Test('extra arguments cannot replace driver-owned request fields',
    TestExtraArgumentValidation);
  Test('a release build refuses flags that reset its -Xs',
    TestReleaseKeepsStripping);
  Test('a library records the requested name, not its private path',
    TestLibraryArguments);
  Test('build argument translation preserves the test-compile flag set',
    TestBuildArgumentsPreserveTestCompileFlagSet);
  {$IFDEF UNIX}
  Test('configuration capture keeps concurrent children out',
    TestConfigurationCaptureKeepsChildrenOut);
  {$ENDIF}
  Test('version mismatch names compiler and requirement',
    TestIncompatibleVersionNamesCompilerAndRequirement);
  Test('failure classification owns stale-artifact and exit shaping',
    TestFailureClassification);
  Test('failing compile produces a structured error diagnostic',
    TestFailingCompileProducesStructuredErrorDiagnostic);
  Test('a failed link names the missing symbol in its error',
    TestFailedLinkShowsTheLinkersMessage);
  Test('an error shows the linker''s lines alone and both ends of a long output',
    TestLinkerOutputIsBounded);
  Test('successful compile produces no error diagnostics',
    TestSuccessfulCompileProducesNoErrorDiagnostics);
  Test('diagnostic grammar rejects path and message false positives',
    TestDiagnosticGrammarRejectsSeverityFalsePositives);
  Test('include trace lines match the FPC 3.2 and 3.3.1 wording',
    TestIncludeTraceMatchesEveryCompilerWording);
  Test('Windows executable artifact paths include the emitted extension',
    TestWindowsExecutableArtifactPathIsNormalized);
  Test('Windows bare runnable resolves from the inherited PATH',
    TestWindowsBareRunnableResolvesFromInheritedPath);
  Test('nil FPC drivers fail with the compiler-driver error contract',
    TestNilDriverBuildRequestIsRejected);
end;

function RunIsolatedCompilerDriverCase(const ACase: string): Integer;
var
  Suite: TLWPTFPCCompilerDriverTests;
begin
  Result := 1;
  Suite := TLWPTFPCCompilerDriverTests.Create('isolated FPC compiler driver');
  try
    try
      if ACase = IsolatedDefaultTargetCase then
        Suite.AssertDefaultBuildRequestUsesBareProbeTarget
      else if ACase = IsolatedExplicitProcessorCase then
        Suite.AssertExplicitProcessorOverrideStillDispatches
      else if ACase = IsolatedUnitPathsCase then
        Suite.AssertBuildArgumentsPreserveTestCompileFlagSet
      else if ACase = IsolatedProbeDeadlineDefaultCase then
        Suite.AssertProbeDeadlineIsTheCompileDeadline(
          DEFAULT_COMPILER_TIMEOUT_MILLISECONDS)
      else if ACase = IsolatedProbeDeadlineOverrideCase then
        Suite.AssertProbeDeadlineIsTheCompileDeadline(
          StrToQWord(IsolatedProbeDeadlineOverride))
      else
        raise Exception.Create('unknown isolated compiler-driver case "'
          + ACase + '"');
      Result := 0;
    except
      on E: Exception do
        WriteLn('isolated compiler-driver case "', ACase, '" failed: ',
          E.Message);
    end;
  finally
    Suite.Free;
  end;
end;

begin
  if (ParamCount >= 2)
     and (ParamStr(1) = IsolatedCompilerDriverOption) then
    Halt(RunIsolatedCompilerDriverCase(ParamStr(2)));
  if (ParamCount >= 2)
     and (ParamStr(1) = ProbeTimeoutGrandchildOption) then
    Halt(RunProbeTimeoutGrandchild);
  if (ParamCount >= 1) and (ParamStr(1) = ProbeNoisyStallProxyOption) then
    Halt(RunProbeNoisyStallProxy);
  if (ParamCount >= 1) and (ParamStr(1) = ProbeFloodProxyOption) then
    Halt(RunProbeFloodProxy);
  if (ParamCount >= 2) and (ParamStr(1) = ProbeTimeoutProxyOption) then
    Halt(RunProbeTimeoutProxy(ParamStr(2)));
  TestRunnerProgram.AddSuite(TLWPTFPCCompilerDriverTests.Create(
    'FPC compiler driver'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

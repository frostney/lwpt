program CompilerProfiles.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  cthreads,
  {$ENDIF}
  Classes,
  Process,
  SysUtils,

  LWPT.BuildRequest,
  LWPT.CompilerDriver,
  LWPT.CompilerOptions,
  LWPT.Core,
  LWPT.ProcessRunner,
  LWPT.WorkerBudget,
  Platform,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.Scratch;

const
  DRIVER_ID = 'integration-driver';
  LAKON_DRIVER_ID = 'lakon';
  LAKON_MODE = 'lakon-cfg';
  LEASE_OBSERVER_ENV = PROJECT_NAME + '_LEASE_OBSERVER';
  PROBE_COUNT_PATH = '.driver-state/probe-count';

type
  TCompilerProfiles = class(TTestSuite)
  private
    FScratch: string;
    procedure SetMode(const AMode: string);
    procedure WriteLakonManifest;
    procedure WriteManifest(const AEntryCompiler: string = 'external';
      const AObservePostBuildLeases: Boolean = False);
    procedure WriteBlaiseManifest;
  protected
    procedure BeforeAll; override;
  public
    procedure SetupTests; override;
    procedure TestExternalBuildAndTestSucceed;
    procedure TestEntryProfileOverridesProjectDefault;
    procedure TestIdentityMismatchNeverFallsBack;
    procedure TestVersionMismatchFails;
    procedure TestLiveCapabilityMutationFailsBeforeCompile;
    procedure TestLakonBuildConsumesCfgUnitPaths;
    procedure TestTargetMismatchFails;
    procedure TestMalformedStdoutRetainsStderr;
    procedure TestFinalDrain;
    procedure TestMalformedTestResultDoesNotAbortSibling;
    procedure TestCompileTimeoutCleansUp;
    procedure TestExtraArtifactIsRejected;
    procedure TestReorderedArtifactsPublishTheRequestedPrimary;
    procedure TestPublicationTargetMutationBlocksPublication;
    procedure TestPublicationRevalidationRetainsWorkerCapacity;
    procedure TestBuiltInBlaiseProfileDispatchesWithoutFallback;
    procedure TestExplicitTargetRoundTripsWithoutFallback;
    procedure TestDriverWithoutLinkMapRejectsLinkFiles;
    procedure TestGenericTestsRejectNonHostTarget;
    procedure TestWindowsX86TargetRunsOnX64Host;
  end;

function ReadInput: string;
var
  Line: string;
begin
  Result := '';
  while not EOF(Input) do
  begin
    ReadLn(Line);
    Result := Result + Line + #10;
  end;
end;

procedure RunLakonDriver;
var
  ArgumentIndex: Integer;
  HasCfgUnitPath: Boolean;
  OutputPath: string;
begin
  if (ParamCount = 1) and (ParamStr(1) = '--version') then
  begin
    WriteLn(LAKON_DRIVER_ID, ' 0.1.0');
    Halt(0);
  end;
  if (ParamCount = 1) and (ParamStr(1) = '--help') then
  begin
    WriteLn('usage: ', LAKON_DRIVER_ID, ' <command>');
    WriteLn(LAKON_DRIVER_ID, ' compile <file> - Compile Pascal to WebAssembly');
    WriteLn('-o <file>');
    WriteLn('-Fu <dir>');
    WriteLn('-d <sym>');
    WriteLn('--no-cache');
    WriteLn('--verbose-units');
    WriteLn('--no-inline');
    WriteLn('--inline-stats');
    Halt(0);
  end;
  if (ParamCount < 2) or (ParamStr(1) <> 'compile') then Halt(2);
  HasCfgUnitPath := False;
  OutputPath := '';
  ArgumentIndex := 3;
  while ArgumentIndex <= ParamCount do
  begin
    if (ParamStr(ArgumentIndex) = '-Fu')
       and (ArgumentIndex < ParamCount) then
    begin
      Inc(ArgumentIndex);
      if ExpandFileName(ParamStr(ArgumentIndex)) =
         ExpandFileName('cfg-only-units') then HasCfgUnitPath := True;
    end
    else if (ParamStr(ArgumentIndex) = '-o')
      and (ArgumentIndex < ParamCount) then
    begin
      Inc(ArgumentIndex);
      OutputPath := ParamStr(ArgumentIndex);
    end;
    Inc(ArgumentIndex);
  end;
  if not HasCfgUnitPath then Halt(3);
  if OutputPath = '' then Halt(4);
  WriteTextFile(OutputPath, 'cfg-only unit path reached Lakon');
  Halt(0);
end;

function ReadMode: string;
var
  Lines: TStringList;
begin
  Result := '';
  if not FileExists('.driver-mode') then Exit;
  Lines := TStringList.Create;
  try
    Lines.LoadFromFile('.driver-mode');
    Result := Trim(Lines.Text);
  finally
    Lines.Free;
  end;
end;

{ The driver counts its probes in a subdirectory, not in a project-root file:
  root files are compiler inputs, and lwpt test voids a run whose inputs
  change after it starts. }
function IncrementProbeCount: Integer;
var
  Lines: TStringList;
begin
  Result := 0;
  Lines := TStringList.Create;
  try
    if FileExists(PROBE_COUNT_PATH) then
    begin
      Lines.LoadFromFile(PROBE_COUNT_PATH);
      Result := StrToIntDef(Trim(Lines.Text), 0);
    end;
    Inc(Result);
    Lines.Text := IntToStr(Result);
    ForceDirectories(ExtractFileDir(ExpandFileName(PROBE_COUNT_PATH)));
    Lines.SaveToFile(PROBE_COUNT_PATH);
  finally
    Lines.Free;
  end;
end;

procedure ObservePublicationLease;
var
  Options: TLWPTProcessRunOptions;
  P: TProcess;
  Runner: TLWPTDuplexProcessRunner;
  StandardError, StandardOutput: string;
  TimedOut: Boolean;
  Values: TStringList;
begin
  if SysUtils.GetEnvironmentVariable(LEASE_OBSERVER_ENV) <> '' then Exit;
  WriteTextFile(ExpandFileName('.driver-mode'), 'success');
  P := TProcess.Create(nil);
  Runner := nil;
  try
    Values := TStringList.Create;
    try
      Values.LoadFromFile('.lwpt-binary');
      P.Executable := Trim(Values.Text);
    finally
      Values.Free;
    end;
    P.CurrentDirectory := GetCurrentDir;
    P.Parameters.Add('build');
    P.Parameters.Add('--jobs');
    P.Parameters.Add('1');
    ConfigureProcessEnvironment(P, [WORKER_LEASE_TOKEN_ENV + '=',
      LEASE_OBSERVER_ENV + '=1']);
    Runner := TLWPTDuplexProcessRunner.Create(P);
    Options := DefaultProcessRunOptions('publication lease contender');
    Options.SeparateStandardError := True;
    Options.TimeoutMilliseconds := 300;
    TimedOut := False;
    try
      Runner.Run('', Options, StandardOutput, StandardError);
    except
      on ELWPTProcessRunnerTimeout do TimedOut := True;
    end;
    if TimedOut then
      WriteTextFile(ExpandFileName('.lease-observed'), 'blocked');
  finally
    Runner.Free;
    P.Free;
  end;
end;

function CompileWithFPC(const ARequest: TLWPTBuildRequest;
  out ADiagnostic: string): Integer;
var
  Arguments: TStringArray;
  Options: TLWPTProcessRunOptions;
  P: TProcess;
  Runner: TLWPTDuplexProcessRunner;
  StandardOutput: string;
  i, Count: Integer;

  procedure AddArgument(const AValue: string);
  begin
    Count := Length(Arguments);
    SetLength(Arguments, Count + 1);
    Arguments[Count] := AValue;
  end;

begin
  SetLength(Arguments, 0);
  AddArgument('-Sh');
  AddArgument('-FE' + ARequest.Outputs.ExecutableDirectory);
  AddArgument('-FU' + ARequest.Outputs.UnitDirectory);
  AddArgument('-o' + ARequest.Outputs.Artifact);
  for i := 0 to High(ARequest.Inputs.UnitPaths) do
    AddArgument('-Fu' + ARequest.Inputs.UnitPaths[i]);
  for i := 0 to High(ARequest.Inputs.IncludePaths) do
    AddArgument('-Fi' + ARequest.Inputs.IncludePaths[i]);
  AddArgument(ARequest.Inputs.EntryPoint);
  P := TProcess.Create(nil);
  Runner := nil;
  try
    P.Executable := TestCompilerExecutable;
    for i := 0 to High(Arguments) do P.Parameters.Add(Arguments[i]);
    Runner := TLWPTDuplexProcessRunner.Create(P);
    Options := DefaultProcessRunOptions('integration proxy FPC compile');
    Options.TimeoutMilliseconds := 60000;
    Result := Runner.Run('', Options, StandardOutput, ADiagnostic);
    ADiagnostic := StandardOutput + ADiagnostic;
  finally
    Runner.Free;
    P.Free;
  end;
end;

procedure RunBlaiseProxy;
var
  Diagnostic, Value: string;
  Request: TLWPTBuildRequest;
  ArgumentIndex, Count, ExitCode, FirstAdapterArgument: Integer;
begin
  if ParamStr(1) <> 'prefix-marker' then Halt(11);
  FirstAdapterArgument := 2;
  if ParamStr(FirstAdapterArgument) = '--help' then
  begin
    WriteTextFile(ExpandFileName('.blaise-help'), 'probed');
    WriteLn('Blaise Compiler v0.13.0');
    WriteLn('Usage:');
    WriteLn('  blaise --source <file.pas> --output <binary>');
    WriteLn('Flags:');
    WriteLn('  --target <os>-<cpu>  Cross-compile target (default: '
      + 'linux-x86_64, the host).');
    WriteLn('                         linux-x86_64, freebsd-x86_64');
    Halt(0);
  end;

  Request := DefaultBuildRequest;
  Request.Compiler.ID := 'blaise';
  Request.Compiler.VersionConstraint := '>=0.13.0';
  Request.Target.OS := 'linux';
  Request.Target.Architecture := 'x86_64';
  Request.OutputKind := BUILD_OUTPUT_EXECUTABLE;
  Request.Mode := BUILD_MODE_DEV;
  ArgumentIndex := FirstAdapterArgument;
  while ArgumentIndex <= ParamCount do
  begin
    Value := ParamStr(ArgumentIndex);
    if (Value = '--source') and (ArgumentIndex < ParamCount) then
    begin
      Inc(ArgumentIndex);
      Request.Inputs.EntryPoint := ParamStr(ArgumentIndex);
      SetLength(Request.Inputs.Sources, 1);
      Request.Inputs.Sources[0] := Request.Inputs.EntryPoint;
    end
    else if (Value = '--output') and (ArgumentIndex < ParamCount) then
    begin
      Inc(ArgumentIndex);
      Request.Outputs.Artifact := ParamStr(ArgumentIndex);
      Request.Outputs.ExecutableDirectory := ExtractFileDir(
        Request.Outputs.Artifact);
    end
    else if (Value = '--unit-path') and (ArgumentIndex < ParamCount) then
    begin
      Inc(ArgumentIndex);
      Count := Length(Request.Inputs.UnitPaths);
      SetLength(Request.Inputs.UnitPaths, Count + 1);
      Request.Inputs.UnitPaths[Count] := ParamStr(ArgumentIndex);
    end
    else if (Value = '--unit-cache') and (ArgumentIndex < ParamCount) then
    begin
      Inc(ArgumentIndex);
      Request.Outputs.UnitDirectory := ParamStr(ArgumentIndex);
      Request.Outputs.ObjectDirectory := Request.Outputs.UnitDirectory;
    end
    else if ((Value = '--target') or (Value = '--backend')
      or (Value = '--define')) and (ArgumentIndex < ParamCount) then
      Inc(ArgumentIndex);
    Inc(ArgumentIndex);
  end;
  if Request.Outputs.UnitDirectory = '' then
  begin
    Request.Outputs.UnitDirectory := Request.Outputs.ExecutableDirectory;
    Request.Outputs.ObjectDirectory := Request.Outputs.UnitDirectory;
  end;
  WriteTextFile(ExpandFileName('.blaise-compile'), 'compiled');
  ExitCode := CompileWithFPC(Request, Diagnostic);
  if Diagnostic <> '' then Write(ErrOutput, Diagnostic);
  Halt(ExitCode);
end;

procedure RunDriver(const AOperation: string);
var
  BuildResult: TLWPTBuildResult;
  Capabilities: TLWPTCompilerCapabilities;
  Diagnostic, Mode: string;
  ProbeRequest: TLWPTCompilerProbeRequest;
  Request: TLWPTBuildRequest;
  ExitCode, ProbeCount: Integer;
begin
  Mode := ReadMode;
  if AOperation = 'probe' then
  begin
    ProbeRequest := ParseCompilerProbeRequest(ReadInput);
    if SysUtils.GetEnvironmentVariable(LEASE_OBSERVER_ENV) <> '' then
      ProbeCount := 0
    else
      ProbeCount := IncrementProbeCount;
    if (Mode = 'publication-lease') and (ProbeCount >= 3) then
      ObservePublicationLease;
    Capabilities := DefaultCompilerCapabilities;
    if Mode = 'identity-mismatch' then Capabilities.CompilerID := 'wrong'
    else Capabilities.CompilerID := DRIVER_ID;
    if (Mode = 'version-mismatch')
       or ((Mode = 'capability-mutation') and (ProbeCount >= 2)) then
      Capabilities.VersionIdentity := '2.0.0'
    else
      Capabilities.VersionIdentity := '1.0.0';
    SetLength(Capabilities.Targets, 1);
    if Mode = 'explicit-target' then
    begin
      if ProbeRequest.Target.OS = '' then Halt(8);
      Capabilities.Targets[0].OS := 'linux';
      Capabilities.Targets[0].Architecture := 'aarch64';
      Capabilities.Targets[0].ABI := 'gnu';
      Capabilities.Targets[0].Environment := 'container';
      if ProbeRequest.Target.OS <> '' then
      begin
        if (ProbeRequest.Target.OS <> Capabilities.Targets[0].OS)
           or (ProbeRequest.Target.Architecture <>
             Capabilities.Targets[0].Architecture)
           or (ProbeRequest.Target.ABI <> Capabilities.Targets[0].ABI)
           or (ProbeRequest.Target.Environment <>
             Capabilities.Targets[0].Environment) then Halt(9);
        WriteTextFile(ExpandFileName('.target-probe'), 'unchanged');
      end;
    end
    else if Mode = 'nonhost-target' then
    begin
      Capabilities.Targets[0].OS := 'nonhost';
      Capabilities.Targets[0].Architecture := 'nonhost';
    end
    else if ((Mode = 'target-mismatch') and (ProbeCount >= 2))
       or ((Mode = 'publication-target-mutation')
         and (ProbeCount >= 3)) then
    begin
      Capabilities.Targets[0].OS := 'unsupported-os';
      Capabilities.Targets[0].Architecture := 'unsupported-arch';
    end
    else
    begin
      Capabilities.Targets[0].OS := Platform.GetBuildOS;
      Capabilities.Targets[0].Architecture := Platform.GetBuildArch;
    end;
    SetLength(Capabilities.OutputKinds, 1);
    Capabilities.OutputKinds[0] := BUILD_OUTPUT_EXECUTABLE;
    SetLength(Capabilities.Modes, 2);
    Capabilities.Modes[0] := BUILD_MODE_DEV;
    Capabilities.Modes[1] := BUILD_MODE_RELEASE;
    WriteLn(ErrOutput, 'integration proxy raw diagnostic');
    Write(SerializeCompilerCapabilities(Capabilities));
    Halt(0);
  end;
  if AOperation <> 'compile' then Halt(2);
  if Mode = 'timeout' then
  begin
    Sleep(30000);
    Halt(0);
  end;
  Request := ParseBuildRequest(ReadInput);
  if Mode = 'explicit-target' then
  begin
    if (Request.Target.OS <> 'linux')
       or (Request.Target.Architecture <> 'aarch64')
       or (Request.Target.ABI <> 'gnu')
       or (Request.Target.Environment <> 'container') then Halt(10);
    WriteTextFile(ExpandFileName('.target-compile'), 'unchanged');
  end;
  if Mode = 'malformed' then
  begin
    WriteLn(ErrOutput, 'malformed compile raw diagnostic');
    Write('not = [valid');
    Halt(0);
  end;
  ExitCode := CompileWithFPC(Request, Diagnostic);
  if Diagnostic <> '' then Write(ErrOutput, Diagnostic);
  if (Mode = 'malformed-test-result')
     and (Pos('Broken.Test.pas', Request.Inputs.EntryPoint) > 0) then
  begin
    WriteLn(ErrOutput, 'malformed sibling raw diagnostic');
    Write('not = [valid');
    Halt(0);
  end;
  BuildResult := DefaultBuildResult;
  BuildResult.Success := ExitCode = 0;
  if BuildResult.Success then
  begin
    if Mode = 'reordered-artifacts' then
    begin
      SetLength(BuildResult.Artifacts, 2);
      BuildResult.Artifacts[0].Kind := 'debug';
      BuildResult.Artifacts[0].Path :=
        Request.Outputs.UnitDirectory + '/first.map';
      WriteTextFile(BuildResult.Artifacts[0].Path,
        'auxiliary artifact must not be published');
      BuildResult.Artifacts[1].Kind := Request.OutputKind;
      BuildResult.Artifacts[1].Path := Request.Outputs.Artifact;
    end
    else
    begin
      SetLength(BuildResult.Artifacts, 1 + Ord(Mode = 'extra-artifact'));
      BuildResult.Artifacts[0].Kind := Request.OutputKind;
      BuildResult.Artifacts[0].Path := Request.Outputs.Artifact;
      if Mode = 'extra-artifact' then
      begin
        BuildResult.Artifacts[1].Kind := 'debug';
        BuildResult.Artifacts[1].Path := ExpandFileName('outside.map');
      end;
    end;
  end
  else
  begin
    SetLength(BuildResult.Diagnostics, 1);
    BuildResult.Diagnostics[0].Severity := DIAGNOSTIC_ERROR;
    BuildResult.Diagnostics[0].MessageText := 'proxy FPC compile failed';
  end;
  Write(SerializeBuildResult(BuildResult));
  Halt(ExitCode);
end;

function TomlString(const AValue: string): string;
begin
  Result := StringReplace(AValue, '\', '\\', [rfReplaceAll]);
  Result := StringReplace(Result, '"', '\"', [rfReplaceAll]);
end;

procedure TCompilerProfiles.SetMode(const AMode: string);
begin
  WriteTextFile(FScratch + '/.driver-mode', AMode);
  WriteTextFile(FScratch + '/' + PROBE_COUNT_PATH, '0');
  if FileExists(FScratch + '/.lease-observed') then
    DeleteFile(FScratch + '/.lease-observed');
  if FileExists(FScratch + '/.entry-lease-observed') then
    DeleteFile(FScratch + '/.entry-lease-observed');
  if FileExists(FScratch + '/.whole-lease-observed') then
    DeleteFile(FScratch + '/.whole-lease-observed');
  if FileExists(FScratch + '/.blaise-help') then
    DeleteFile(FScratch + '/.blaise-help');
  if FileExists(FScratch + '/.blaise-compile') then
    DeleteFile(FScratch + '/.blaise-compile');
  if FileExists(FScratch + '/.target-probe') then
    DeleteFile(FScratch + '/.target-probe');
  if FileExists(FScratch + '/.target-compile') then
    DeleteFile(FScratch + '/.target-compile');
  RecursiveDelete(FScratch + '/build');
end;

procedure TCompilerProfiles.WriteManifest(const AEntryCompiler: string;
  const AObservePostBuildLeases: Boolean);
var
  CompilerField, EntryPostBuild, WholePostBuild: string;
begin
  if AEntryCompiler = '' then CompilerField := ''
  else CompilerField := ', compiler = "' + AEntryCompiler + '"';
  EntryPostBuild := '';
  WholePostBuild := '';
  if AObservePostBuildLeases then
  begin
    EntryPostBuild := ', postbuild = { lease = { command = "instantfpc", '
      + 'args = ["scripts/observe-lease.pas", '
      + '".entry-lease-observed"] } }';
    WholePostBuild := #10
      + '[postbuild]'#10
      + 'lease = { command = "instantfpc", args = '
      + '["scripts/observe-lease.pas", ".whole-lease-observed"] }'#10;
  end;
  WriteTextFile(FScratch + '/lwpt.toml',
      '[package]'#10
    + 'name = "compiler-profile-project"'#10
    + 'version = "0.0.0"'#10
    + 'units = ["source"]'#10
    + #10
    + '[compiler]'#10
    + 'default = "external"'#10
    + #10
    + '[compiler.profiles.external]'#10
    + 'driver = "' + DRIVER_ID + '"'#10
    + 'command = "' + TomlString(ExpandFileName(ParamStr(0))) + '"'#10
    + 'version = "^1.0.0"'#10
    + #10
    + '[compiler.profiles.native]'#10
    + 'driver = "fpc"'#10
    + #10
    + '[build]'#10
    + 'app = { source = "source/app.pas", output = "build/app"'
    + CompilerField + EntryPostBuild + ' }'#10
    + WholePostBuild);
end;

procedure TCompilerProfiles.WriteLakonManifest;
begin
  WriteTextFile(FScratch + '/lwpt.toml',
      '[package]'#10
    + 'name = "lakon-cfg-project"'#10
    + 'version = "0.0.0"'#10
    + 'units = ["source"]'#10
    + #10
    + '[compiler]'#10
    + 'default = "' + LAKON_DRIVER_ID + '"'#10
    + #10
    + '[compiler.profiles.' + LAKON_DRIVER_ID + ']'#10
    + 'driver = "' + LAKON_DRIVER_ID + '"'#10
    + 'command = "' + TomlString(ExpandFileName(ParamStr(0))) + '"'#10
    + 'version = "^0.1.0"'#10
    + #10
    + '[build]'#10
    + 'app = { source = "source/app.pas", output = "build/app.wasm" }'#10);
end;

procedure TCompilerProfiles.WriteBlaiseManifest;
begin
  WriteTextFile(FScratch + '/lwpt.toml',
      '[package]'#10
    + 'name = "compiler-profile-project"'#10
    + 'version = "0.0.0"'#10
    + 'units = ["source"]'#10
    + #10
    + '[compiler]'#10
    + 'default = "modern"'#10
    + #10
    + '[compiler.profiles.modern]'#10
    + 'driver = "blaise"'#10
    + 'command = "' + TomlString(ExpandFileName(ParamStr(0))) + '"'#10
    + 'args = ["prefix-marker"]'#10
    + 'version = ">=0.13.0"'#10
    + #10
    + '[build]'#10
    + 'app = { source = "source/app.pas", output = "build/app" }'#10);
end;

procedure TCompilerProfiles.BeforeAll;
var
  EnvironmentUnitPath, TestingUnitPath: string;
begin
  FScratch := CreateScratchRoot('compiler-profiles');
  RecursiveDelete(FScratch);
  EnvironmentUnitPath := FScratch + '/environment-units';
  TestingUnitPath := ExpandFileName('.lwpt/modules/testing/source');
  WriteTextFile(FScratch + '/.lwpt-binary', LwptBinaryPath);
  WriteTextFile(FScratch + '/lwpt.cfg', '-Fu' + TestingUnitPath + #10);
  WriteTextFile(FScratch + '/source/app.pas',
    'program app;'#10'begin'#10'end.'#10);
  WriteTextFile(FScratch + '/source/Example.Test.pas',
      'program Example.Test;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses EnvironmentOnlyUnit, TestingPascalLibrary;'#10
    + 'begin'#10
    + '  if ENVIRONMENT_ONLY_MARKER <> 1 then Halt(2);'#10
    + '  TestRunnerProgram.Run;'#10
    + '  ExitCode := TestResultToExitCode;'#10
    + 'end.'#10);
  WriteTextFile(FScratch + '/source/Broken.Test.pas',
      'program Broken.Test;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses TestingPascalLibrary;'#10
    + 'begin'#10
    + '  TestRunnerProgram.Run;'#10
    + '  ExitCode := TestResultToExitCode;'#10
    + 'end.'#10);
  WriteTextFile(EnvironmentUnitPath + '/EnvironmentOnlyUnit.pas',
      'unit EnvironmentOnlyUnit;'#10
    + '{$mode delphi}{$H+}'#10
    + 'interface'#10
    + 'const ENVIRONMENT_ONLY_MARKER = 1;'#10
    + 'implementation'#10
    + 'end.'#10);
  WriteTextFile(FScratch + '/scripts/observe-lease.pas',
      'program ObserveLease;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses Classes, SysUtils;'#10
    + 'var Found: Boolean; Lines: TStringList; Root: string; '
    + 'Search: TSearchRec;'#10
    + 'begin'#10
    + '  Found := False;'#10
    + '  Root := GetEnvironmentVariable(''' + WORKER_STATE_DIR_ENV + ''');'#10
    + '  if FindFirst(IncludeTrailingPathDelimiter(Root) + ''*.request'', '
    + 'faAnyFile, Search) = 0 then'#10
    + '  try'#10
    + '    repeat'#10
    + '      Lines := TStringList.Create;'#10
    + '      try'#10
    + '        Lines.LoadFromFile(IncludeTrailingPathDelimiter(Root) '
    + '+ Search.Name);'#10
    + '        if Trim(Lines.Values[''lease-tokens'']) <> '''' then '
    + 'Found := True;'#10
    + '      finally Lines.Free; end;'#10
    + '    until Found or (FindNext(Search) <> 0);'#10
    + '  finally FindClose(Search); end;'#10
    + '  if not Found then Halt(2);'#10
    + '  Lines := TStringList.Create;'#10
    + '  try Lines.Text := ''held''; Lines.SaveToFile(ParamStr(1));'#10
    + '  finally Lines.Free; end;'#10
    + 'end.'#10);
end;

procedure TCompilerProfiles.TestExternalBuildAndTestSucceed;
var
  EnvironmentUnitPaths, Original, TestingPath: string;
  Response: TStringList;
  R: TLwptResult;
begin
  SetMode('success');
  WriteManifest('external');
  { External drivers receive only the serialized request. Exercise a
    manifest-only root for a build and a response-only root for a test. }
  WriteTextFile(FScratch + '/lwpt.toml',
    StringReplace(ReadBinaryFile(FScratch + '/lwpt.toml'),
      'source/app.pas', 'programs/project.pas', []));
  WriteTextFile(FScratch + '/programs/project.pas',
    'program project; uses ProjectUnit; begin end.'#10);
  WriteTextFile(FScratch + '/source/ProjectUnit.pas',
    'unit ProjectUnit; interface implementation end.'#10);
  Original := ReadBinaryFile(FScratch + '/lwpt.cfg');
  TestingPath := ExpandFileName('.lwpt/modules/testing/source');
  Response := TStringList.Create;
  try
    Response.Add(GeneratedResponseHeader(True));
    Response.Add('-Fusource');
    Response.Add('-Fisource');
    Response.Add('-Fu' + TestingPath);
    Response.Add('-Fi' + TestingPath);
    WriteSearchOrder(Response);
    WriteTextFile(FScratch + '/lwpt.cfg', Response.Text);
    R := RunLwpt(['build', '--no-cache', '--jobs', '1'], FScratch);
    DumpRunFailure('external build', R, 0);
    Expect<Integer>(R.ExitCode).ToBe(0);
    Expect<Boolean>(FileExists(ExpectedExe(FScratch + '/build/app'))).ToBe(True);
    EnvironmentUnitPaths := GetEnvironmentVariable(
      PROJECT_NAME + '_FPC_UNIT_PATHS');
    if EnvironmentUnitPaths <> '' then
      EnvironmentUnitPaths := EnvironmentUnitPaths + PathSeparator;
    EnvironmentUnitPaths := EnvironmentUnitPaths
      + FScratch + '/environment-units';
    R := RunLwpt(['test', '--jobs', '1'], FScratch,
      [PROJECT_NAME + '_FPC_UNIT_PATHS=' + EnvironmentUnitPaths]);
    DumpRunFailure('external test', R, 0);
    Expect<Integer>(R.ExitCode).ToBe(0);
  finally
    Response.Free;
    WriteTextFile(FScratch + '/lwpt.cfg', Original);
  end;
end;

procedure TCompilerProfiles.TestLakonBuildConsumesCfgUnitPaths;
var
  OriginalCfg, UpdatedCfg: TStringList;
  R: TLwptResult;
begin
  SetMode(LAKON_MODE);
  WriteLakonManifest;
  WriteTextFile(FScratch + '/source/app.pas',
    'program app;'#10'uses CfgOnlyUnit;'#10'begin'#10'end.'#10);
  WriteTextFile(FScratch + '/cfg-only-units/CfgOnlyUnit.pas',
      'unit CfgOnlyUnit;'#10
    + 'interface'#10
    + 'implementation'#10
    + 'end.'#10);
  OriginalCfg := TStringList.Create;
  UpdatedCfg := TStringList.Create;
  try
    OriginalCfg.LoadFromFile(FScratch + '/lwpt.cfg');
    UpdatedCfg.Assign(OriginalCfg);
    UpdatedCfg.Add('-Fucfg-only-units');
    AtomicWriteText(FScratch + '/lwpt.cfg', FScratch + '/.lwpt/tmp',
      UpdatedCfg);
    R := RunLwpt(['build', '--no-cache', '--jobs', '1'], FScratch);
    DumpRunFailure('Lakon cfg-only unit path', R, 0);
    Expect<Integer>(R.ExitCode).ToBe(0);
    Expect<Boolean>(FileExists(FScratch + '/build/app.wasm')).ToBe(True);

    WriteTextFile(FScratch + '/source/app.pas', 'library app; begin end.'#10);
    WriteTextFile(FScratch + '/' + MANIFEST_FILE, StringReplace(
      ReadBinaryFile(FScratch + '/' + MANIFEST_FILE),
      'output = "build/app.wasm"',
      'output = "build/app.wasm", kind = "library"', []));
    R := RunLwpt(['build', '--no-cache', '--jobs', '1'], FScratch);
    Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
    if (Pos('compiler "' + LAKON_DRIVER_ID + '" does not satisfy',
          R.Stderr) = 0)
       or (Pos('output kind is not supported', R.Stderr) = 0) then
      Fail(R.Stdout + R.Stderr);
  finally
    AtomicWriteText(FScratch + '/lwpt.cfg', FScratch + '/.lwpt/tmp',
      OriginalCfg);
    UpdatedCfg.Free;
    OriginalCfg.Free;
    WriteTextFile(FScratch + '/source/app.pas',
      'program app;'#10'begin'#10'end.'#10);
  end;
end;

procedure TCompilerProfiles.TestEntryProfileOverridesProjectDefault;
var
  R: TLwptResult;
begin
  SetMode('identity-mismatch');
  WriteManifest('native');
  R := RunLwpt(['build', '--no-cache', '--jobs', '1'], FScratch);
  DumpRunFailure('entry precedence', R, 0);
  Expect<Integer>(R.ExitCode).ToBe(0);
end;

procedure TCompilerProfiles.TestIdentityMismatchNeverFallsBack;
var
  R: TLwptResult;
begin
  SetMode('identity-mismatch');
  WriteManifest('external');
  R := RunLwpt(['build', '--no-cache', '--jobs', '1'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('returned compiler identity "wrong"',
    R.Stdout + R.Stderr) > 0).ToBe(True);
  Expect<Boolean>(FileExists(ExpectedExe(FScratch + '/build/app'))).ToBe(False);
end;

procedure TCompilerProfiles.TestVersionMismatchFails;
var
  R: TLwptResult;
begin
  SetMode('version-mismatch');
  WriteManifest('external');
  R := RunLwpt(['build', '--no-cache', '--jobs', '1'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('does not satisfy', R.Stdout + R.Stderr) > 0).ToBe(True);
end;

procedure TCompilerProfiles.TestTargetMismatchFails;
var
  R: TLwptResult;
begin
  SetMode('target-mismatch');
  WriteManifest('external');
  R := RunLwpt(['build', '--no-cache', '--jobs', '1'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('target tuple', R.Stdout + R.Stderr) > 0).ToBe(True);
end;

procedure TCompilerProfiles.TestLiveCapabilityMutationFailsBeforeCompile;
var
  R: TLwptResult;
begin
  SetMode('capability-mutation');
  WriteManifest('external');
  R := RunLwpt(['build', '--no-cache', '--jobs', '1'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('does not satisfy', R.Stdout + R.Stderr) > 0).ToBe(True);
  Expect<Boolean>(FileExists(ExpectedExe(FScratch + '/build/app'))).ToBe(False);
end;

procedure TCompilerProfiles.TestMalformedStdoutRetainsStderr;
var
  R: TLwptResult;
begin
  SetMode('malformed');
  WriteManifest('external');
  R := RunLwpt(['build', '--no-cache', '--jobs', '1'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('malformed compile raw diagnostic',
    R.Stdout + R.Stderr) > 0).ToBe(True);
end;

procedure TCompilerProfiles.TestMalformedTestResultDoesNotAbortSibling;
var
  EnvironmentUnitPaths: string;
  R: TLwptResult;
begin
  SetMode('malformed-test-result');
  WriteManifest('external');
  EnvironmentUnitPaths := GetEnvironmentVariable(
    PROJECT_NAME + '_FPC_UNIT_PATHS');
  if EnvironmentUnitPaths <> '' then
    EnvironmentUnitPaths := EnvironmentUnitPaths + PathSeparator;
  EnvironmentUnitPaths := EnvironmentUnitPaths
    + FScratch + '/environment-units';
  R := RunLwpt(['test', '--jobs', '1', '--bail', '0'], FScratch,
    [PROJECT_NAME + '_FPC_UNIT_PATHS=' + EnvironmentUnitPaths]);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('Broken.Test.pas', R.Stdout + R.Stderr) > 0).ToBe(True);
  Expect<Boolean>(Pos('Example.Test.pas', R.Stdout + R.Stderr) > 0).ToBe(True);
  Expect<Boolean>(Pos('summary: 1 passed, 0 failed, 1 did not compile',
    R.Stdout + R.Stderr) > 0).ToBe(True);
  Expect<Boolean>(Pos('scheduler error', R.Stdout + R.Stderr) = 0).ToBe(True);
end;

{ Probes share the compile deadline, so the setting must leave a loaded
  runner room to start the proxy for its probe; the proxy's compile then
  sleeps 30 seconds, well past it. The diagnostic must name the compile, so
  a probe that ran out of time cannot pass for compile cancellation. }
procedure TCompilerProfiles.TestCompileTimeoutCleansUp;
var
  R: TLwptResult;
begin
  SetMode('timeout');
  WriteManifest('external');
  R := RunLwpt(['build', '--no-cache', '--jobs', '1'], FScratch,
    [COMPILER_TIMEOUT_ENVIRONMENT + '=10000']);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('" compile timed out after 10000 ms',
    R.Stdout + R.Stderr) > 0).ToBe(True);
  Expect<Boolean>(FileExists(ExpectedExe(FScratch + '/build/app'))).ToBe(False);
end;

procedure TCompilerProfiles.TestExtraArtifactIsRejected;
var
  R: TLwptResult;
begin
  SetMode('extra-artifact');
  WriteManifest('external');
  R := RunLwpt(['build', '--no-cache', '--jobs', '1'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('outside the declared private output roots',
    R.Stdout + R.Stderr) > 0).ToBe(True);
  Expect<Boolean>(FileExists(ExpectedExe(FScratch + '/build/app'))).ToBe(False);
end;

procedure TCompilerProfiles.TestReorderedArtifactsPublishTheRequestedPrimary;
var
  Options: TLWPTProcessRunOptions;
  P: TProcess;
  R: TLwptResult;
  Runner: TLWPTDuplexProcessRunner;
  StandardError, StandardOutput: string;
begin
  SetMode('reordered-artifacts');
  WriteManifest('external');
  R := RunLwpt(['build', '--no-cache', '--jobs', '1'], FScratch);
  DumpRunFailure('reordered artifacts', R, 0);
  Expect<Integer>(R.ExitCode).ToBe(0);

  P := TProcess.Create(nil);
  Runner := nil;
  try
    P.Executable := ExpectedExe(FScratch + '/build/app');
    Runner := TLWPTDuplexProcessRunner.Create(P);
    Options := DefaultProcessRunOptions('published primary artifact');
    Options.SeparateStandardError := True;
    Options.TimeoutMilliseconds := 5000;
    Expect<Integer>(Runner.Run('', Options, StandardOutput, StandardError))
      .ToBe(0);
  finally
    Runner.Free;
    P.Free;
  end;
end;

procedure TCompilerProfiles.TestPublicationTargetMutationBlocksPublication;
var
  R: TLwptResult;
begin
  SetMode('publication-target-mutation');
  WriteManifest('external');
  R := RunLwpt(['build', '--no-cache', '--jobs', '1'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('target tuple is not supported',
    R.Stdout + R.Stderr) > 0).ToBe(True);
  Expect<Boolean>(FileExists(ExpectedExe(FScratch + '/build/app'))).ToBe(False);
end;

procedure TCompilerProfiles.TestPublicationRevalidationRetainsWorkerCapacity;
var
  R: TLwptResult;
begin
  SetMode('publication-lease');
  WriteManifest('external', True);
  R := RunLwpt(['build', '--no-cache', '--jobs', '1'], FScratch,
    [WORKER_STATE_DIR_ENV + '=' + FScratch + '/worker-state',
     WORKER_BUDGET_ENV + '=1']);
  DumpRunFailure('publication lease', R, 0);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(FileExists(FScratch + '/.entry-lease-observed')).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/.whole-lease-observed')).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/.lease-observed')).ToBe(True);
end;

procedure TCompilerProfiles.TestBuiltInBlaiseProfileDispatchesWithoutFallback;
var
  R: TLwptResult;
begin
  SetMode('success');
  WriteBlaiseManifest;
  R := RunLwpt(['build', '--no-cache', '--jobs', '1'], FScratch);
  DumpRunFailure('built-in Blaise build', R, 0);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(FileExists(FScratch + '/.blaise-help')).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/.blaise-compile')).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/build/app')).ToBe(True);

  { Blaise builds programs only, and says so before compiling. }
  WriteBlaiseManifest;
  WriteTextFile(FScratch + '/source/probe.pas',
    'library probe; begin end.'#10);
  WriteTextFile(FScratch + '/' + MANIFEST_FILE, StringReplace(
    ReadBinaryFile(FScratch + '/' + MANIFEST_FILE),
    'source = "source/app.pas", output = "build/app"',
    'source = "source/probe.pas", output = "build/probe", kind = "library"',
    []));
  R := RunLwpt(['build', '--no-cache', '--jobs', '1'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  if (Pos('compiler "blaise" does not satisfy', R.Stderr) = 0)
     or (Pos('output kind is not supported', R.Stderr) = 0) then
    Fail(R.Stdout + R.Stderr);
end;

procedure TCompilerProfiles.TestExplicitTargetRoundTripsWithoutFallback;
var
  R: TLwptResult;
begin
  SetMode('explicit-target');
  WriteTextFile(FScratch + '/lwpt.toml',
      '[package]'#10 + 'name = "target-project"'#10
    + 'version = "0.0.0"'#10 + 'units = ["source"]'#10 + #10
    + '[compiler]'#10 + 'default = "external"'#10 + #10
    + '[compiler.profiles.external]'#10 + 'driver = "' + DRIVER_ID + '"'#10
    + 'command = "' + TomlString(ExpandFileName(ParamStr(0))) + '"'#10
    + 'version = "^1.0.0"'#10 + #10
    + '[build.app]'#10 + 'source = "source/app.pas"'#10
    + 'output = "build/app"'#10
    + 'target = { os = "linux", architecture = "aarch64", '
    + 'abi = "gnu", environment = "container" }'#10);
  R := RunLwpt(['build', '--no-cache', '--jobs', '1'], FScratch);
  DumpRunFailure('explicit target round trip', R, 0);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(FileExists(FScratch + '/.target-probe')).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/.target-compile')).ToBe(True);
end;

procedure TCompilerProfiles.TestDriverWithoutLinkMapRejectsLinkFiles;
var
  Manifest: string;
  R: TLwptResult;
begin
  SetMode('success');
  WriteManifest('external');
  Manifest := ReadBinaryFile(FScratch + '/lwpt.toml');
  WriteTextFile(FScratch + '/lwpt.toml', StringReplace(Manifest,
    'compiler = "external"', 'compiler = "external", postbuild = { step = '
    + '{ command = "instantfpc", link-files = true } }', []));
  R := RunLwpt(['build', '--jobs', '1'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('compiler driver "' + DRIVER_ID
    + '" cannot keep link files', R.Stdout + R.Stderr) > 0).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/build/app')).ToBe(False);
end;

procedure TCompilerProfiles.TestGenericTestsRejectNonHostTarget;
var
  R: TLwptResult;
begin
  SetMode('nonhost-target');
  WriteManifest('external');
  R := RunLwpt(['test', '--jobs', '1'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('generic test runner requires a host artifact',
    R.Stdout + R.Stderr) > 0)
    .ToBe(True);
end;

procedure TCompilerProfiles.TestWindowsX86TargetRunsOnX64Host;
var
  Target: TLWPTTarget;
begin
  Target.OS := 'win32';
  Target.Architecture := 'i386';
  Expect<Boolean>(TargetRunsOnHost(Target, 'windows', 'x86_64'))
    .ToBe(True);
  Expect<Boolean>(TargetRunsOnHost(Target, 'linux', 'x86_64'))
    .ToBe(False);
  Target.Architecture := 'x86_64';
  Expect<Boolean>(TargetRunsOnHost(Target, 'windows', 'x86'))
    .ToBe(False);
end;

procedure TCompilerProfiles.TestFinalDrain;
var
  Child: TProcess;
  Runner: TLWPTDuplexProcessRunner;
  Options: TLWPTProcessRunOptions;
  Output, Diagnostic: string;
  Rejected: Boolean;
begin
  Child := TProcess.Create(nil);
  Runner := nil;
  try
    Child.Executable := LwptBinaryPath;
    Child.CurrentDirectory := FScratch;
    Child.Parameters.Add('--version');
    Options := DefaultProcessRunOptions('short query');
    Options.MaximumStandardOutputBytes := 1;
    Options.TimeoutMilliseconds := 10000;
    Runner := TLWPTDuplexProcessRunner.Create(Child);
    Runner.Start(Options);
    { Leave the short response in the pipe until the only read will
      be Communicate's final drain. }
    if not Child.WaitOnExit(10000) then
    begin
      Runner.CancelAndReap;
      Fail('short query did not finish');
    end;
    Rejected := False;
    try
      Runner.Communicate('', Options, Output, Diagnostic);
    except
      on E: ELWPTProcessRunnerError do
        Rejected := Pos('standard output exceeded', E.Message) > 0;
    end;
    Expect<Boolean>(Rejected).ToBe(True);
  finally
    Runner.Free;
    Child.Free;
  end;
end;

procedure TCompilerProfiles.SetupTests;
begin
  Test('a bounded query refuses excess output after exit', TestFinalDrain);
  Test('root external profile drives real build and test',
    TestExternalBuildAndTestSucceed);
  Test('Lakon build consumes cfg-only dependency unit paths',
    TestLakonBuildConsumesCfgUnitPaths);
  Test('entry profile overrides project default',
    TestEntryProfileOverridesProjectDefault);
  Test('a driver without a linker map rejects link files',
    TestDriverWithoutLinkMapRejectsLinkFiles);
  Test('identity mismatch never falls back',
    TestIdentityMismatchNeverFallsBack);
  Test('version mismatch fails explicitly', TestVersionMismatchFails);
  Test('live capability mutation fails before compile',
    TestLiveCapabilityMutationFailsBeforeCompile);
  Test('target mismatch fails explicitly', TestTargetMismatchFails);
  Test('malformed stdout retains stderr in the job log',
    TestMalformedStdoutRetainsStderr);
  Test('malformed test results fail one test without aborting its sibling',
    TestMalformedTestResultDoesNotAbortSibling);
  Test('compile timeout terminates and leaves no public artifact',
    TestCompileTimeoutCleansUp);
  Test('extra artifact outside private roots is rejected',
    TestExtraArtifactIsRejected);
  Test('artifact order does not change the requested primary publication',
    TestReorderedArtifactsPublishTheRequestedPrimary);
  Test('third-probe target mutation blocks publication',
    TestPublicationTargetMutationBlocksPublication);
  Test('postbuild and publication revalidation retain worker capacity',
    TestPublicationRevalidationRetainsWorkerCapacity);
  Test('built-in Blaise profile dispatches without FPC fallback',
    TestBuiltInBlaiseProfileDispatchesWithoutFallback);
  Test('explicit target tuple reaches probe and compile unchanged',
    TestExplicitTargetRoundTripsWithoutFallback);
  Test('generic tests reject a non-host compiler target',
    TestGenericTestsRejectNonHostTarget);
  Test('Windows x86 test artifacts run on an x86_64 host through WOW64',
    TestWindowsX86TargetRunsOnX64Host);
end;

begin
  if ReadMode = LAKON_MODE then RunLakonDriver;
  if (ParamCount > 0)
     and (ParamStr(1) = 'prefix-marker') then
    RunBlaiseProxy;
  if (ParamCount = 1)
     and ((ParamStr(1) = 'probe') or (ParamStr(1) = 'compile')) then
    RunDriver(ParamStr(1));
  TestRunnerProgram.AddSuite(TCompilerProfiles.Create('compiler profiles'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

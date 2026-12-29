{ LWPT.CompilerDriver.FPC — FreePascal compiler-driver implementation. }
unit LWPT.CompilerDriver.FPC;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,

  LWPT.BuildRequest,
  LWPT.CompilerDriver,
  LWPT.Core;

const
  FPC_COMPILER_ID = 'fpc';

type
  TLWPTFPCCompilerDriver = class(TLWPTCompilerDriver)
  private
    FExecutableName: string;
    FConfiguredExecutable: Boolean;
    FVersionConstraint: string;
    FDefaultTarget: TLWPTTarget;
    FDefaultTargetError: string;
    FDefaultTargetProbed: Boolean;
    FDefaultVersion: string;
    FDefaultBuildIdentity: string;
    FProbeCache: TList;
    FProbeCriticalSection: TRTLCriticalSection;
    function FindProbe(const ATarget: TLWPTTarget): Integer;
    function ProbeArguments(const ATarget: TLWPTTarget;
      const ADispatch: Boolean):
      LWPT.Core.TStringArray;
    function TargetRequiresDispatch(const ATarget: TLWPTTarget): Boolean;
  protected
    function ExecuteProbe(const AArguments: LWPT.Core.TStringArray;
      out AOutput: string): Integer; virtual;
    { The fpc launcher reads every argument before the compiler and keeps
      -Xp<directory> for itself; a ppc* compiler started directly does not.
      A wrapper LWPT cannot read counts as starting the launcher. }
    function StartsLauncher: Boolean; virtual;
  public
    function CanChangeOptions: Boolean; override;
    constructor Create(const AExecutableName: string = '';
      const AVersionConstraint: string = '*');
    destructor Destroy; override;
    function SearchesProjectRoot: Boolean; override;
    function LinkMapArguments: LWPT.Core.TStringArray; override;
    function ConfiguredTarget: TLWPTTarget; override;
    function DefaultArtifactOS(const ADefault: TLWPTTarget): string; override;
    function CompilerID: string; override;
    function VersionConstraint: string; override;
    function CreateBuildRequest(const ASource, AArtifact: string):
      TLWPTBuildRequest; override;
    function DefaultTarget: TLWPTTarget; override;
    function ProbeCapabilities(const ATarget: TLWPTTarget;
      const ARefresh: Boolean = False): TLWPTCompilerCapabilities; override;
    { Use the same option translation for inspection without asking
      an executable whether this target needs dispatch flags. }
    function InputArguments(const ARequest: TLWPTBuildRequest;
      const AOptions: TLWPTCompilerInvocationOptions): LWPT.Core.TStringArray;
    function BuildArguments(const ARequest: TLWPTBuildRequest;
      const AOptions: TLWPTCompilerInvocationOptions):
      LWPT.Core.TStringArray; override;
    function ExecutableName: string; override;
    function ClassifyFailure(const AExitCode: Integer;
      const ARawOutput: string): TLWPTCompilerFailure; override;
    function NormalizeResult(const ARequest: TLWPTBuildRequest;
      const AExitCode: Integer; const ARawOutput: string):
      TLWPTBuildResult; override;
  end;

function IsFPCDiagnostic(const ALine: string): Boolean;
{ A -vt line that reports an include read, and the file it names.
  FPC 3.2 writes "includefile" and FPC 3.3.1 "include file". }
function IsFPCIncludeRead(const ALine: string; out APath: string): Boolean;
{ A -vt line that reports the return from an include file. }
function IsFPCIncludeReturn(const ALine: string): Boolean;
function MatchesFPCTarget(const ARequested: TLWPTTarget;
  const AActualOS, AActualProcessor: string): Boolean;
function FPCOperatingSystemName(const ATarget: TLWPTTarget): string;
function CreateFPCBuildRequest(const ASource, AArtifact: string;
  const ADriver: TLWPTCompilerDriver): TLWPTBuildRequest;

implementation

uses
  DateUtils,
  Process,
  StrUtils,
  SysUtils,

  LWPT.CompilerExecutable,
  LWPT.ProcessRunner,
  LWPT.ProcessTree,
  LWPT.Timing,
  LWPT.ToolProcess;

const
  FPC_PROCESSOR_X86 = 'x86';
  FPC_PROCESSOR_I386 = 'i386';
  FPC_PROCESSOR_X86_64 = 'x86_64';
  FPC_PROCESSOR_AARCH64 = 'aarch64';
  FPC_OS_WINDOWS = 'windows';
  FPC_OS_WIN32 = 'win32';
  FPC_OS_WIN64 = 'win64';
  FPC_OS_EMBEDDED = 'embedded';
  FPC_PROCESSOR_FLAG = '-P';
  FPC_OPERATING_SYSTEM_FLAG = '-T';
  FPC_PROBE_VERSION_FLAG = '-iV';
  FPC_PROBE_OS_FLAG = '-iTO';
  FPC_PROBE_PROCESSOR_FLAG = '-iTP';
  { -iV gives only the release (3.2.4), which every build of it shares;
    -iW adds the build suffix (3.2.4-rc2+3) and -iD the date the compiler
    was built, so the build identity tells those builds apart. }
  FPC_PROBE_FULL_VERSION_FLAG = '-iW';
  FPC_PROBE_BUILD_DATE_FLAG = '-iD';
  FPC_SHARED_STRING_FLAG = '-Sh';
  FPC_RELEASE_OPTIMIZATION_FLAG = '-O4';
  FPC_RELEASE_STRIP_FLAG = '-Xs';
  FPC_LINK_MAP_FLAG = '-Xm';
  FPC_RELEASE_SMART_LINK_FLAG = '-CX';
  FPC_RELEASE_SMART_LINK_UNITS_FLAG = '-XX';
  FPC_DEV_OPTIMIZATION_FLAG = '-O-';
  FPC_DEV_DEBUG_INFO_FLAG = '-gw';
  FPC_DEV_DWARF_SETS_FLAG = '-godwarfsets';
  FPC_DEV_LINE_INFO_FLAG = '-gl';
  FPC_DEV_STACK_CHECK_FLAG = '-Ct';
  FPC_DEV_RANGE_CHECK_FLAG = '-Cr';
  FPC_DEV_ASSERTIONS_FLAG = '-Sa';
  FPC_FORCE_REBUILD_FLAG = '-B';
  FPC_OUTPUT_FLAG = '-o';
  { FPC builds '-soname <name>' in a string[80]. }
  FPC_SONAME_LIMIT = 72;
  FPC_STALE_COMPILATION_SIGNATURE = 'compilation raised exception internally';
  FPC_STALE_RESOURCE_SIGNATURE = 'error while compiling resources';
  FPC_RESOURCE_LIST_EXTENSION = '.reslst';
  FPC_CANNOT_OPEN_SIGNATURE = 'cannot open';
  FPC_NOT_FOUND_SIGNATURE = 'not found';
  FPC_NO_SUCH_FILE_SIGNATURE = 'no such file';
  FPC_PROBE_POLL_MILLISECONDS = 10;
  FPC_PROBE_TIMEOUT_EXIT_CODE = 124;

type
  TLWPTFPCProbeCacheEntry = class
  private
    FTarget: TLWPTTarget;
    FCapabilities: TLWPTCompilerCapabilities;
    FDispatchRequired: Boolean;
    FErrorMessage: string;
  public
    constructor Create(const ATarget: TLWPTTarget);
    function CopyCapabilities: TLWPTCompilerCapabilities;
    procedure StoreCapabilities(const ACapabilities: TLWPTCompilerCapabilities);
    property DispatchRequired: Boolean read FDispatchRequired
      write FDispatchRequired;
    property ErrorMessage: string read FErrorMessage write FErrorMessage;
    property Target: TLWPTTarget read FTarget;
  end;

  { Termination must run beside the probe's output/reap loop. On Unix,
    TLWPTProcessTree waits for the process group to become empty, while the
    owning thread must keep draining output and reap the direct child. }
  TLWPTFPCProbeTerminationThread = class(TThread)
  private
    FProcessTree: TLWPTProcessTree;
  protected
    procedure Execute; override;
  public
    ErrorMessage: string;
    constructor Create(const AProcessTree: TLWPTProcessTree);
  end;

constructor TLWPTFPCProbeTerminationThread.Create(
  const AProcessTree: TLWPTProcessTree);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FProcessTree := AProcessTree;
end;

procedure TLWPTFPCProbeTerminationThread.Execute;
begin
  try
    FProcessTree.Terminate;
  except
    on E: Exception do ErrorMessage := E.Message;
  end;
end;

function CopyCapabilities(const ACapabilities: TLWPTCompilerCapabilities):
  TLWPTCompilerCapabilities;
begin
  Result := ACapabilities;
  Result.Targets := Copy(ACapabilities.Targets, 0,
    Length(ACapabilities.Targets));
  Result.OutputKinds := Copy(ACapabilities.OutputKinds, 0,
    Length(ACapabilities.OutputKinds));
  Result.Modes := Copy(ACapabilities.Modes, 0, Length(ACapabilities.Modes));
end;

constructor TLWPTFPCProbeCacheEntry.Create(const ATarget: TLWPTTarget);
begin
  inherited Create;
  FTarget := ATarget;
  FCapabilities := DefaultCompilerCapabilities;
end;

function TLWPTFPCProbeCacheEntry.CopyCapabilities:
  TLWPTCompilerCapabilities;
begin
  Result := LWPT.CompilerDriver.FPC.CopyCapabilities(FCapabilities);
end;

procedure TLWPTFPCProbeCacheEntry.StoreCapabilities(
  const ACapabilities: TLWPTCompilerCapabilities);
begin
  FCapabilities := LWPT.CompilerDriver.FPC.CopyCapabilities(ACapabilities);
end;

function TargetsEqual(const ALeft, ARight: TLWPTTarget): Boolean;
begin
  Result := (ALeft.OS = ARight.OS)
    and (ALeft.Architecture = ARight.Architecture)
    and (ALeft.ABI = ARight.ABI)
    and (ALeft.Environment = ARight.Environment);
end;

function EquivalentProcessor(const ARequested, AActual: string): Boolean;
begin
  Result := (ARequested = AActual)
    or (((ARequested = FPC_PROCESSOR_X86)
      or (ARequested = FPC_PROCESSOR_I386))
      and ((AActual = FPC_PROCESSOR_X86)
        or (AActual = FPC_PROCESSOR_I386)));
end;

{ The neutral "windows" OS accepts only the concrete OS its architecture
  maps to (win32 for x86/i386, win64 for x86_64/aarch64) -- a win32 probe
  answer must not satisfy a windows/x86_64 request. }
function EquivalentOperatingSystem(const ATarget: TLWPTTarget;
  const AActual: string): Boolean;
begin
  Result := ATarget.OS = AActual;
  if Result or (ATarget.OS <> FPC_OS_WINDOWS) then Exit;
  if (ATarget.Architecture = FPC_PROCESSOR_X86)
     or (ATarget.Architecture = FPC_PROCESSOR_I386) then
    Result := AActual = FPC_OS_WIN32
  else if (ATarget.Architecture = FPC_PROCESSOR_X86_64)
     or (ATarget.Architecture = FPC_PROCESSOR_AARCH64) then
    Result := AActual = FPC_OS_WIN64;
end;

function MatchesFPCTarget(const ARequested: TLWPTTarget;
  const AActualOS, AActualProcessor: string): Boolean;
begin
  Result := EquivalentOperatingSystem(ARequested, AActualOS)
    and EquivalentProcessor(ARequested.Architecture, AActualProcessor);
end;

function FPCOperatingSystemName(const ATarget: TLWPTTarget): string;
begin
  if ATarget.OS <> FPC_OS_WINDOWS then Exit(ATarget.OS);
  if (ATarget.Architecture = FPC_PROCESSOR_X86)
     or (ATarget.Architecture = FPC_PROCESSOR_I386) then
    Exit(FPC_OS_WIN32);
  if (ATarget.Architecture = FPC_PROCESSOR_X86_64)
     or (ATarget.Architecture = FPC_PROCESSOR_AARCH64) then
    Exit(FPC_OS_WIN64);
  raise ELWPTCompilerDriverError.CreateFmt(
    'compiler "%s" does not support neutral Windows target architecture "%s"',
    [FPC_COMPILER_ID, ATarget.Architecture]);
end;

procedure AddDispatchArguments(const ATarget: TLWPTTarget;
  const AArguments: TStrings);
begin
  if ATarget.Architecture = FPC_PROCESSOR_X86 then
    AArguments.Add(FPC_PROCESSOR_FLAG + FPC_PROCESSOR_I386)
  else
    AArguments.Add(FPC_PROCESSOR_FLAG + ATarget.Architecture);
  AArguments.Add(FPC_OPERATING_SYSTEM_FLAG
    + FPCOperatingSystemName(ATarget));
end;

function CreateFPCBuildRequest(const ASource, AArtifact: string;
  const ADriver: TLWPTCompilerDriver): TLWPTBuildRequest;
begin
  if not Assigned(ADriver) then
    raise ELWPTCompilerDriverError.Create(
      'cannot create an FPC build request without a compiler driver');
  Result := ADriver.CreateBuildRequest(ASource, AArtifact);
end;

function TLWPTFPCCompilerDriver.ConfiguredTarget: TLWPTTarget;
begin
  Result := Default(TLWPTTarget);
  Result.OS := SysUtils.GetEnvironmentVariable('FPC_TARGET_OS');
  Result.Architecture := SysUtils.GetEnvironmentVariable('FPC_TARGET_CPU');
end;

function TLWPTFPCCompilerDriver.DefaultArtifactOS(
  const ADefault: TLWPTTarget): string;
begin
  Result := ConfiguredTarget.OS;
  if Result = '' then Result := ADefault.OS;
end;

function TLWPTFPCCompilerDriver.CreateBuildRequest(const ASource,
  AArtifact: string): TLWPTBuildRequest;
var
  CompilerDefaultTarget: TLWPTTarget;
begin
  Result := DefaultBuildRequest;
  Result.Compiler.ID := FPC_COMPILER_ID;
  Result.Compiler.VersionConstraint := FVersionConstraint;
  Result.Target := ConfiguredTarget;
  if (Result.Target.OS = '') or (Result.Target.Architecture = '') then
  begin
    CompilerDefaultTarget := Self.DefaultTarget;
    if Result.Target.OS = '' then
      Result.Target.OS := CompilerDefaultTarget.OS;
    if Result.Target.Architecture = '' then
      Result.Target.Architecture := CompilerDefaultTarget.Architecture;
  end;
  Result.OutputKind := BUILD_OUTPUT_EXECUTABLE;
  Result.Mode := BUILD_MODE_DEV;
  Result.Inputs.EntryPoint := ASource;
  SetLength(Result.Inputs.Sources, 1);
  Result.Inputs.Sources[0] := ASource;
  Result.Outputs.Artifact := TargetArtifactPath(AArtifact, Result.Target.OS);
end;

function FirstOutputLine(const AOutput: string): string;
var
  LineEnd: Integer;
begin
  Result := Trim(AOutput);
  LineEnd := Pos(#10, Result);
  if LineEnd > 0 then Result := Trim(Copy(Result, 1, LineEnd - 1));
end;

{ The probe prints its answers in argument order: version, OS, processor,
  then the full version and build date that make up the build identity.
  Those last two are optional, so a wrapper that answers only the first
  three still probes; its build identity is then empty. A fourth field
  counts only when it starts with the version, as FPC's full version does,
  so a notice such a wrapper prints after its answers never becomes one. }
function ParseProbeOutput(const AOutput: string; out AVersion,
  AOperatingSystem, AProcessor, ABuildIdentity: string): Boolean;
const
  VERSION_FIELD = 0;
  OPERATING_SYSTEM_FIELD = 1;
  PROCESSOR_FIELD = 2;
  FULL_VERSION_FIELD = 3;
  BUILD_DATE_FIELD = 4;
var
  Fields: TStringList;
  Normalized: string;
  FieldIndex: Integer;
begin
  AVersion := '';
  AOperatingSystem := '';
  AProcessor := '';
  ABuildIdentity := '';
  Normalized := StringReplace(Trim(AOutput), #13, ' ', [rfReplaceAll]);
  Normalized := StringReplace(Normalized, #10, ' ', [rfReplaceAll]);
  Fields := TStringList.Create;
  try
    Fields.Delimiter := ' ';
    Fields.StrictDelimiter := True;
    Fields.DelimitedText := Normalized;
    for FieldIndex := Fields.Count - 1 downto 0 do
      if Fields[FieldIndex] = '' then Fields.Delete(FieldIndex);
    if Fields.Count > PROCESSOR_FIELD then
    begin
      AVersion := Fields[VERSION_FIELD];
      AOperatingSystem := Fields[OPERATING_SYSTEM_FIELD];
      AProcessor := Fields[PROCESSOR_FIELD];
    end;
    if (Fields.Count > FULL_VERSION_FIELD) and (AVersion <> '')
      and (Copy(Fields[FULL_VERSION_FIELD], 1, Length(AVersion)) = AVersion)
    then
    begin
      ABuildIdentity := Fields[FULL_VERSION_FIELD];
      if Fields.Count > BUILD_DATE_FIELD then
        ABuildIdentity := ABuildIdentity + ' ' + Fields[BUILD_DATE_FIELD];
    end;
  finally
    Fields.Free;
  end;
  Result := (AVersion <> '') and (AOperatingSystem <> '')
    and (AProcessor <> '');
end;

procedure AddBuildModeArguments(const ARequest: TLWPTBuildRequest;
  const AArguments: TStrings);
var
  DefineIndex: Integer;
begin
  AArguments.Add(FPC_SHARED_STRING_FLAG);
  if ARequest.Mode = BUILD_MODE_RELEASE then
  begin
    AArguments.Add(FPC_RELEASE_OPTIMIZATION_FLAG);
  end
  else
    AArguments.Add(FPC_DEV_OPTIMIZATION_FLAG);
  for DefineIndex := 0 to High(ARequest.Inputs.Defines) do
    if ARequest.Inputs.Defines[DefineIndex] <> '' then
      AArguments.Add('-d' + ARequest.Inputs.Defines[DefineIndex]);
  if ARequest.Mode = BUILD_MODE_RELEASE then
  begin
    AArguments.Add(FPC_RELEASE_STRIP_FLAG);
    AArguments.Add(FPC_RELEASE_SMART_LINK_FLAG);
    AArguments.Add(FPC_RELEASE_SMART_LINK_UNITS_FLAG);
  end
  else
  begin
    AArguments.Add(FPC_DEV_DEBUG_INFO_FLAG);
    AArguments.Add(FPC_DEV_DWARF_SETS_FLAG);
    AArguments.Add(FPC_DEV_LINE_INFO_FLAG);
    AArguments.Add(FPC_DEV_STACK_CHECK_FLAG);
    AArguments.Add(FPC_DEV_RANGE_CHECK_FLAG);
    AArguments.Add(FPC_DEV_ASSERTIONS_FLAG);
  end;
end;

function IsLWPTManagedFPCArgument(const AArgument: string): Boolean;
begin
  Result := StartsStr(FPC_PROCESSOR_FLAG, AArgument)
    or StartsStr(FPC_OPERATING_SYSTEM_FLAG, AArgument)
    or StartsStr('-Ca', AArgument)
    or StartsStr('-FC', AArgument)
    or StartsStr('-FD', AArgument)
    or StartsStr('-FL', AArgument)
    or StartsStr('-FR', AArgument)
    or StartsStr('-XP', AArgument)
    or StartsStr('-V', AArgument)
    or StartsStr('-FE', AArgument)
    or StartsStr('-FU', AArgument)
    or StartsStr(FPC_OUTPUT_FLAG, AArgument)
    or StartsStr('-e', AArgument)
    or StartsStr('-Fe', AArgument)
    or StartsStr('-FW', AArgument);
end;

type
  TLWPTFPCStripChange = (fscNone, fscStrip, fscKeep, fscReset);

{ FPC reads the letters after -X one by one and goes on after each. "s"
  strips and "s-" keeps the symbol table. A "-" after -X itself, or after a
  letter that takes no "+" or "-" of its own, is the option -X-: it turns
  stripping, the link map and -Xt off and restores the default link type, so
  -XX- is -XX followed by -X-. A letter that takes a value ends the option.
  The fpc launcher takes -Xp<directory> for itself, and the compiler skips
  a "p". "u" takes a sign only on FPC's UF2 targets. }
function LastStripChange(const AArgument: string;
  const AUF2Target, ALauncher: Boolean): TLWPTFPCStripChange;
var
  Index: Integer;
  Signed: Boolean;
begin
  Result := fscNone;
  if not StartsStr('-X', AArgument)
     or (ALauncher and StartsStr('-Xp', AArgument)) then Exit;
  Index := 3;
  while Index <= Length(AArgument) do
  begin
    Signed := (Index < Length(AArgument))
      and (AArgument[Index + 1] in ['+', '-']);
    case AArgument[Index] of
      '-':
        Result := fscReset;
      's':
        if Signed and (AArgument[Index + 1] = '-') then
          Result := fscKeep
        else
          Result := fscStrip;
      'l', 'L', 'M', 'P', 'r', 'R':
        Exit;
    end;
    if Signed and ((AArgument[Index] in
       ['9', 'a', 'e', 'g', 'i', 'm', 'n', 's', 'v', 'V'])
       or (AUF2Target and (AArgument[Index] = 'u'))) then
      Inc(Index);
    Inc(Index);
  end;
end;

{ FPC's systems_support_uf2. }
function IsFPCUF2Target(const ATarget: TLWPTTarget): Boolean;
begin
  Result := (ATarget.OS = FPC_OS_EMBEDDED)
    and AnsiMatchStr(ATarget.Architecture, ['arm', 'avr', 'mipsel', 'xtensa']);
end;

procedure AddExtraArguments(const ARequest: TLWPTBuildRequest;
  const AArguments: TStrings; const ALauncher: Boolean);
var
  ArgumentIndex: Integer;
  Change, LastChange: TLWPTFPCStripChange;
  LastStripArgument: string;
  UF2Target: Boolean;
begin
  UF2Target := IsFPCUF2Target(ARequest.Target);
  LastChange := fscNone;
  LastStripArgument := '';
  for ArgumentIndex := 0 to High(ARequest.Inputs.ExtraArguments) do
  begin
    if ARequest.Inputs.ExtraArguments[ArgumentIndex][1] <> '-' then
      raise ELWPTCompilerDriverError.CreateFmt(
        'compiler "%s" extra argument %d must be an option beginning '
        + 'with "-"; positional and response-file arguments are not allowed',
        [FPC_COMPILER_ID, ArgumentIndex]);
    if IsLWPTManagedFPCArgument(
      ARequest.Inputs.ExtraArguments[ArgumentIndex]) then
      raise ELWPTCompilerDriverError.CreateFmt(
        'compiler "%s" extra argument "%s" is managed by %s and cannot '
        + 'override the selected compiler, requested target, or private '
        + 'compiler outputs',
        [FPC_COMPILER_ID, ARequest.Inputs.ExtraArguments[ArgumentIndex],
         PROJECT_NAME]);
    Change := LastStripChange(ARequest.Inputs.ExtraArguments[ArgumentIndex],
      UF2Target, ALauncher);
    if Change <> fscNone then
    begin
      LastChange := Change;
      LastStripArgument := ARequest.Inputs.ExtraArguments[ArgumentIndex];
    end;
    AArguments.Add(ARequest.Inputs.ExtraArguments[ArgumentIndex]);
  end;
  { A release build strips, and only -Xs- may keep the symbol table. }
  if (ARequest.Mode = BUILD_MODE_RELEASE) and (LastChange = fscReset) then
    raise ELWPTCompilerDriverError.CreateFmt(
      'compiler "%s" extra argument "%s" turns off the -Xs of a release '
      + 'build, because FPC reads its "-" as the option -X-, which clears '
      + 'stripping and restores the default link type; write -XS to link '
      + 'without smart linking, or -Xs- to keep the symbol table',
      [FPC_COMPILER_ID, LastStripArgument]);
end;

{ FPC gives the Darwin linker no install name, which then becomes the private
  path it links to. On ELF systems FPC passes the soname itself, after every
  -k option, taken from the name of the -o file; it cuts a long one short. }
procedure AddLinkedNameArguments(const ARequest: TLWPTBuildRequest;
  const AArguments: TStrings);
begin
  if ARequest.Outputs.LinkedName = '' then Exit;
  if IsDarwinOperatingSystem(ARequest.Target.OS) then
  begin
    AArguments.Add('-k-install_name');
    AArguments.Add('-k' + ARequest.Outputs.LinkedName);
  end
  else if Length(ARequest.Outputs.LinkedName) > FPC_SONAME_LIMIT then
    raise ELWPTCompilerDriverError.CreateFmt(
      'compiler "%s" records at most %d characters of a soname, and "%s" '
      + 'has %d', [FPC_COMPILER_ID, FPC_SONAME_LIMIT,
       ARequest.Outputs.LinkedName, Length(ARequest.Outputs.LinkedName)]);
end;

function FindLastCharacter(const AValue: string; const ACharacter: Char):
  Integer;
begin
  for Result := Length(AValue) downto 1 do
    if AValue[Result] = ACharacter then Exit;
  Result := 0;
end;

function ParseDiagnosticOrigin(const APrefix: string; out APath: string;
  out ALine, AColumn: Integer): Boolean;
var
  ClosingParenthesis, Comma, OpeningParenthesis: Integer;
  Coordinates: string;
begin
  Result := False;
  APath := '';
  ALine := 0;
  AColumn := 0;
  ClosingParenthesis := Length(APrefix);
  if (ClosingParenthesis = 0)
     or (APrefix[ClosingParenthesis] <> ')') then Exit;
  OpeningParenthesis := FindLastCharacter(APrefix, '(');
  if OpeningParenthesis <= 1 then Exit;
  Coordinates := Copy(APrefix, OpeningParenthesis + 1,
    ClosingParenthesis - OpeningParenthesis - 1);
  Comma := Pos(',', Coordinates);
  if Comma > 0 then
  begin
    if not TryStrToInt(Trim(Copy(Coordinates, 1, Comma - 1)), ALine)
       or not TryStrToInt(Trim(Copy(Coordinates, Comma + 1,
         MaxInt)), AColumn) then Exit;
  end
  else if not TryStrToInt(Trim(Coordinates), ALine) then Exit;
  APath := Trim(Copy(APrefix, 1, OpeningParenthesis - 1));
  Result := APath <> '';
end;

function DiagnosticSeverity(const ALine: string; out AMarker: string;
  out AMarkerAt: Integer): string;
const
  MarkerCount = 5;
  Markers: array[0..MarkerCount - 1] of string = (
    'Fatal:', 'Error:', 'Warning:', 'Note:', 'Hint:');
var
  CandidateAt, MarkerIndex, Position: Integer;
  CandidatePrefix, ParsedPath: string;
  CandidateLine, CandidateColumn: Integer;
begin
  Result := '';
  AMarker := '';
  AMarkerAt := 0;
  CandidateAt := MaxInt;
  for MarkerIndex := 0 to MarkerCount - 1 do
  begin
    Position := Pos(Markers[MarkerIndex], ALine);
    while Position > 0 do
    begin
      CandidatePrefix := Trim(Copy(ALine, 1, Position - 1));
      if (Position = 1) or ParseDiagnosticOrigin(CandidatePrefix,
        ParsedPath, CandidateLine, CandidateColumn) then
      begin
        if Position < CandidateAt then
        begin
          CandidateAt := Position;
          AMarker := Markers[MarkerIndex];
          AMarkerAt := Position;
          if MarkerIndex <= 1 then Result := DIAGNOSTIC_ERROR
          else if MarkerIndex = 2 then Result := DIAGNOSTIC_WARNING
          else Result := DIAGNOSTIC_INFO;
        end;
        Break;
      end;
      Position := PosEx(Markers[MarkerIndex], ALine, Position + 1);
    end;
  end;
end;

function IsFPCDiagnostic(const ALine: string): Boolean;
var
  Marker: string;
  Offset: Integer;
begin
  Result := DiagnosticSeverity(ALine, Marker, Offset) <> '';
end;

{ The text after AMarker, when a source position is all that precedes it.
  FPC 3.2 separates the two by two spaces and FPC 3.3.1 by one. }
function TraceMessage(const ALine, AMarker: string; out AText: string):
  Boolean;
var
  Column, Line, Position: Integer;
  Path: string;
begin
  AText := '';
  Position := Pos(AMarker, ALine);
  Result := (Position > 0) and ParseDiagnosticOrigin(
    Trim(Copy(ALine, 1, Position - 1)), Path, Line, Column);
  if Result then AText := Copy(ALine, Position + Length(AMarker), MaxInt);
end;

function IsFPCIncludeRead(const ALine: string; out APath: string): Boolean;
begin
  Result := TraceMessage(ALine, ' Start reading includefile ', APath)
    or TraceMessage(ALine, ' Start reading include file ', APath);
end;

function IsFPCIncludeReturn(const ALine: string): Boolean;
var
  Path: string;
begin
  Result := TraceMessage(ALine, ' Back in ', Path);
end;

function IsFPCProgress(const ALine: string): Boolean;
const
  { -vq writes a message's number first, as in '(9015) Linking works'. }
  NUMBER_END = ') ';
  PREFIXES: array[0..9] of string = ('Compiling ', 'Assembling ', 'Linking ',
    'Closing script ', 'Target OS: ', 'Searching file ', 'Using ',
    'Executing ', 'Free Pascal Compiler version ', 'Copyright (c) ');
var
  Number, NumberEnd: Integer;
  Prefix, Text: string;
begin
  Result := False;
  Text := ALine;
  NumberEnd := Pos(NUMBER_END, ALine);
  if StartsStr('(', ALine)
    and TryStrToInt(Copy(ALine, 2, NumberEnd - 2), Number) then
    Text := Copy(ALine, NumberEnd + Length(NUMBER_END), MaxInt);
  for Prefix in PREFIXES do
    if StartsStr(Prefix, Text) then Exit(True);
end;

{ What the linker wrote, a line break before each line, when the error at
  AErrorAt only says that linking failed: the lines between the compiler's own
  last line and that error. Of a long output both ends stay, as warnings can
  come before the reason. }
function LinkerOutput(const ALines: TStrings; const AErrorAt: Integer): string;
const
  LINK_FAILURE = 'Error while linking';
  LINES_AT_EACH_END = 10;
var
  First, LineIndex, Omitted: Integer;
begin
  Result := '';
  if Pos(LINK_FAILURE, ALines[AErrorAt]) = 0 then Exit;
  First := AErrorAt;
  while (First > 0) and not IsFPCProgress(ALines[First - 1])
    and not IsFPCDiagnostic(ALines[First - 1]) do Dec(First);
  Omitted := AErrorAt - First - 2 * LINES_AT_EACH_END;
  for LineIndex := First to AErrorAt - 1 do
    if (Omitted <= 0) or (LineIndex < First + LINES_AT_EACH_END)
      or (LineIndex >= AErrorAt - LINES_AT_EACH_END) then
      Result := Result + LineEnding + ALines[LineIndex]
    else if LineIndex = First + LINES_AT_EACH_END then
      Result := Result + LineEnding + Format('(%d more lines in the log)',
        [Omitted]);
end;

function OutputHasErrorDiagnostic(
  const ADiagnostics: TLWPTDiagnosticArray): Boolean;
var
  DiagnosticIndex: Integer;
begin
  for DiagnosticIndex := 0 to High(ADiagnostics) do
    if ADiagnostics[DiagnosticIndex].Severity = DIAGNOSTIC_ERROR then
      Exit(True);
  Result := False;
end;

function OutputHasStaleArtefactSignature(const AOutput: string): Boolean;
var
  LowercaseOutput: string;
begin
  LowercaseOutput := LowerCase(AOutput);
  Result :=
    (Pos(FPC_STALE_COMPILATION_SIGNATURE, LowercaseOutput) > 0) or
    (Pos(FPC_STALE_RESOURCE_SIGNATURE, LowercaseOutput) > 0) or
    ((Pos(FPC_RESOURCE_LIST_EXTENSION, LowercaseOutput) > 0) and
     ((Pos(FPC_CANNOT_OPEN_SIGNATURE, LowercaseOutput) > 0) or
      (Pos(FPC_NOT_FOUND_SIGNATURE, LowercaseOutput) > 0) or
      (Pos(FPC_NO_SUCH_FILE_SIGNATURE, LowercaseOutput) > 0)));
end;

constructor TLWPTFPCCompilerDriver.Create(const AExecutableName: string;
  const AVersionConstraint: string);
begin
  inherited Create;
  FConfiguredExecutable := AExecutableName <> '';
  if FConfiguredExecutable then
    FExecutableName := AExecutableName
  else
    FExecutableName := FPCExecutable;
  FVersionConstraint := AVersionConstraint;
  FProbeCache := TList.Create;
  InitCriticalSection(FProbeCriticalSection);
end;

function TLWPTFPCCompilerDriver.LinkMapArguments: LWPT.Core.TStringArray;
begin
  Result := nil;
  AppendStrings(Result, [FPC_LINK_MAP_FLAG]);
end;

function TLWPTFPCCompilerDriver.SearchesProjectRoot: Boolean;
begin
  Result := True;
end;

function TLWPTFPCCompilerDriver.CanChangeOptions: Boolean;
begin
  Result := FConfiguredExecutable and (CompilerExecutableKind(FExecutableName) = cxOther);
end;

function TLWPTFPCCompilerDriver.CompilerID: string;
begin
  Result := FPC_COMPILER_ID;
end;

function TLWPTFPCCompilerDriver.VersionConstraint: string;
begin
  Result := FVersionConstraint;
end;

destructor TLWPTFPCCompilerDriver.Destroy;
var
  CacheIndex: Integer;
begin
  for CacheIndex := 0 to FProbeCache.Count - 1 do
    TLWPTFPCProbeCacheEntry(FProbeCache[CacheIndex]).Free;
  FProbeCache.Free;
  DoneCriticalSection(FProbeCriticalSection);
  inherited Destroy;
end;

function TLWPTFPCCompilerDriver.FindProbe(const ATarget: TLWPTTarget):
  Integer;
begin
  for Result := 0 to FProbeCache.Count - 1 do
    if TargetsEqual(TLWPTFPCProbeCacheEntry(FProbeCache[Result]).Target,
      ATarget) then Exit;
  Result := -1;
end;

function TLWPTFPCCompilerDriver.ProbeArguments(const ATarget: TLWPTTarget;
  const ADispatch: Boolean): LWPT.Core.TStringArray;
var
  Arguments: TStringList;
  ArgumentIndex: Integer;
begin
  Result := nil;
  Arguments := TStringList.Create;
  try
    if ADispatch then AddDispatchArguments(ATarget, Arguments);
    Arguments.Add(FPC_PROBE_VERSION_FLAG);
    Arguments.Add(FPC_PROBE_OS_FLAG);
    Arguments.Add(FPC_PROBE_PROCESSOR_FLAG);
    Arguments.Add(FPC_PROBE_FULL_VERSION_FLAG);
    Arguments.Add(FPC_PROBE_BUILD_DATE_FLAG);
    SetLength(Result, Arguments.Count);
    for ArgumentIndex := 0 to Arguments.Count - 1 do
      Result[ArgumentIndex] := Arguments[ArgumentIndex];
  finally
    Arguments.Free;
  end;
end;

function TLWPTFPCCompilerDriver.TargetRequiresDispatch(
  const ATarget: TLWPTTarget): Boolean;
var
  CacheIndex: Integer;
begin
  ProbeCapabilities(ATarget);
  EnterCriticalSection(FProbeCriticalSection);
  try
    { Read dispatch and error state from one locked snapshot: a
      concurrent failed refresh between the probe above and this read
      can rewrite the entry, and a silently-cleared DispatchRequired
      would drop the -P/-T flags from the build invocation. }
    CacheIndex := FindProbe(ATarget);
    if TLWPTFPCProbeCacheEntry(
      FProbeCache[CacheIndex]).ErrorMessage <> '' then
      raise ELWPTCompilerDriverError.Create(TLWPTFPCProbeCacheEntry(
        FProbeCache[CacheIndex]).ErrorMessage);
    Result := TLWPTFPCProbeCacheEntry(
      FProbeCache[CacheIndex]).DispatchRequired;
  finally
    LeaveCriticalSection(FProbeCriticalSection);
  end;
end;

function ProbeTimeField(const ATime: QWord): string;
begin
  if ATime = 0 then Result := '-'
  else Result := IntToStr(ATime);
end;

function TLWPTFPCCompilerDriver.ExecuteProbe(
  const AArguments: LWPT.Core.TStringArray; out AOutput: string): Integer;
var
  ArgumentIndex, BytesRead: Integer;
  Buffer: array[0..PROCESS_OUTPUT_BUFFER_SIZE - 1] of Byte;
  CompilerProcess: TLWPTToolProcess;
  ProcessTree: TLWPTProcessTree;
  StartedAt, TimeoutMilliseconds: QWord;
  TerminationThread: TLWPTFPCProbeTerminationThread;
  OutputOverflowed, TimedOut: Boolean;
  LogTiming: Boolean;
  ProbePID: Integer;
  SpawnStarted, SpawnReturned, FirstOutput, ExitObserved, DeadlineReached:
    QWord;
  SpawnStartedUTC: TDateTime;
  ProbeStatus, ProbeExitCode: string;

  { Probe output is a single short line. Retain at most the shared capture
    budget and keep draining past it, so a stalled wrapper that floods the
    pipe for the whole deadline cannot exhaust memory. }
  procedure RetainOutput(const ACount: Integer);
  var
    Room: Int64;
  begin
    if LogTiming and (FirstOutput = 0) then
      FirstOutput := TimingMilliseconds;
    Room := Int64(PROCESS_RUNNER_DEFAULT_CAPTURE_BYTES) - Length(AOutput);
    if ACount > Room then OutputOverflowed := True;
    if Room <= 0 then Exit;
    if ACount < Room then Room := ACount;
    AppendRawBytes(AOutput, Buffer[0], Integer(Room));
  end;
begin
  AOutput := '';
  OutputOverflowed := False;
  CompilerProcess := TLWPTToolProcess.Create(nil);
  CompilerProcess.SessionRoot := SessionRoot;
  ProcessTree := nil;
  TerminationThread := nil;
  LogTiming := Assigned(ProbeLogger);
  ProbePID := 0;
  SpawnStarted := 0;
  SpawnReturned := 0;
  FirstOutput := 0;
  ExitObserved := 0;
  DeadlineReached := 0;
  ProbeStatus := 'error';
  ProbeExitCode := '-';
  try
    CompilerProcess.Executable := ConfiguredCommand(FExecutableName);
    if WorkingDirectory <> '' then
      CompilerProcess.CurrentDirectory := WorkingDirectory;
    AppendCommandArguments(CompilerProcess.Parameters);
    for ArgumentIndex := 0 to High(AArguments) do
      CompilerProcess.Parameters.Add(AArguments[ArgumentIndex]);
    CompilerProcess.Options := [poUsePipes, poStderrToOutPut];
    TimeoutMilliseconds := ProbeTimeoutMilliseconds;
    ProcessTree := TLWPTProcessTree.Create(CompilerProcess);
    if LogTiming then
    begin
      SpawnStartedUTC := LocalTimeToUniversal(Now);
      SpawnStarted := TimingMilliseconds;
    end;
    ProcessTree.Execute;
    StartedAt := GetTickCount64;
    if LogTiming then
    begin
      SpawnReturned := TimingMilliseconds;
      ProbePID := CompilerProcess.ProcessID;
    end;
    TimedOut := False;
    repeat
      BytesRead := 0;
      if CompilerProcess.Output.NumBytesAvailable > 0 then
      begin
        BytesRead := CompilerProcess.Output.Read(Buffer[0], SizeOf(Buffer));
        if BytesRead > 0 then
          RetainOutput(BytesRead);
      end;
      if not CompilerProcess.Running then Break;
      if GetTickCount64 - StartedAt >= TimeoutMilliseconds then
      begin
        if LogTiming then DeadlineReached := TimingMilliseconds;
        TimedOut := True;
        Break;
      end;
      if BytesRead = 0 then Sleep(FPC_PROBE_POLL_MILLISECONDS);
    until False;
    if LogTiming and not TimedOut then
      ExitObserved := TimingMilliseconds;
    if TimedOut then
    begin
      TerminationThread := TLWPTFPCProbeTerminationThread.Create(ProcessTree);
      TerminationThread.Start;
      try
        while CompilerProcess.Running do
        begin
          BytesRead := 0;
          if CompilerProcess.Output.NumBytesAvailable > 0 then
          begin
            BytesRead := CompilerProcess.Output.Read(Buffer[0],
              SizeOf(Buffer));
            if BytesRead > 0 then
              RetainOutput(BytesRead);
          end;
          if BytesRead = 0 then Sleep(FPC_PROBE_POLL_MILLISECONDS);
        end;
        CompilerProcess.WaitOnExit;
        if LogTiming then ExitObserved := TimingMilliseconds;
      finally
        TerminationThread.WaitFor;
      end;
      if TerminationThread.ErrorMessage <> '' then
        raise ELWPTCompilerDriverError.Create(
          'could not terminate timed-out probe: '
          + TerminationThread.ErrorMessage);
    end;
    while CompilerProcess.Output.NumBytesAvailable > 0 do
    begin
      BytesRead := CompilerProcess.Output.Read(Buffer[0], SizeOf(Buffer));
      if BytesRead <= 0 then Break;
      RetainOutput(BytesRead);
    end;
    if not TimedOut then CompilerProcess.WaitOnExit;
    if TimedOut then
    begin
      { Failure messages report the first output line, so the reason leads
        whatever the probe printed before it stalled. }
      AOutput := 'probe timed out after ' + IntToStr(TimeoutMilliseconds)
        + ' ms' + LineEnding + AOutput;
      Result := FPC_PROBE_TIMEOUT_EXIT_CODE;
      ProbeStatus := 'timeout';
    end
    else
    begin
      Result := CompilerProcess.ExitCode;
      if (Result = 0) and (CompilerProcess.ExitStatus <> 0) then
        Result := CompilerProcess.ExitStatus;
      if OutputOverflowed then
      begin
        { The failure message names the first output line; lead with the
          reason so it is the line reported. }
        AOutput := 'probe output exceeded '
          + IntToStr(PROCESS_RUNNER_DEFAULT_CAPTURE_BYTES) + ' bytes'
          + LineEnding + AOutput;
        if Result = 0 then Result := 1;
      end;
      ProbeStatus := 'exit';
    end;
    if LogTiming then ProbeExitCode := IntToStr(Result);
  finally
    TerminationThread.Free;
    ProcessTree.Free;
    CompilerProcess.Free;
    if LogTiming and (SpawnStarted <> 0) then
      ProbeLogger('compiler=' + CompilerID + LineEnding
        + 'pid=' + IntToStr(ProbePID) + LineEnding
        + 'clock=' + TimingClockName + LineEnding
        + 'spawn_started_utc=' + DateToISO8601(SpawnStartedUTC) + LineEnding
        + 'spawn_started_ms=' + ProbeTimeField(SpawnStarted) + LineEnding
        + 'spawn_returned_ms=' + ProbeTimeField(SpawnReturned) + LineEnding
        + 'first_output_ms=' + ProbeTimeField(FirstOutput) + LineEnding
        + 'exit_observed_ms=' + ProbeTimeField(ExitObserved) + LineEnding
        + 'timeout_ms=' + IntToStr(TimeoutMilliseconds) + LineEnding
        + 'deadline_reached_ms=' + ProbeTimeField(DeadlineReached) + LineEnding
        + 'status=' + ProbeStatus + LineEnding
        + 'exit_code=' + ProbeExitCode + LineEnding);
  end;
end;

function TLWPTFPCCompilerDriver.DefaultTarget: TLWPTTarget;
var
  Arguments: LWPT.Core.TStringArray;
  CacheIndex, ExitCode: Integer;
  Capabilities: TLWPTCompilerCapabilities;
  Output: string;
begin
  EnterCriticalSection(FProbeCriticalSection);
  try
    if not FDefaultTargetProbed then
    begin
      FDefaultTargetProbed := True;
      Arguments := ProbeArguments(Default(TLWPTTarget), False);
      try
        ExitCode := ExecuteProbe(Arguments, Output);
        if ExitCode <> 0 then
          FDefaultTargetError := 'probe via "' + FExecutableName
            + '" failed (exit ' + IntToStr(ExitCode) + '): '
            + FirstOutputLine(Output)
        else if not ParseProbeOutput(Output, FDefaultVersion,
          FDefaultTarget.OS, FDefaultTarget.Architecture,
          FDefaultBuildIdentity) then
          FDefaultTargetError := 'probe via "' + FExecutableName
            + '" returned incomplete capability output: '
            + FirstOutputLine(Output);
      except
        on E: Exception do
          FDefaultTargetError := 'could not execute "' + FExecutableName
            + '": ' + E.Message;
      end;
      if FDefaultTargetError = '' then
      begin
        Capabilities := DefaultCompilerCapabilities;
        Capabilities.CompilerID := FPC_COMPILER_ID;
        Capabilities.VersionIdentity := FDefaultVersion;
        Capabilities.BuildIdentity := FDefaultBuildIdentity;
        SetLength(Capabilities.Targets, 1);
        Capabilities.Targets[0] := FDefaultTarget;
        SetLength(Capabilities.OutputKinds, 2);
        Capabilities.OutputKinds[0] := BUILD_OUTPUT_EXECUTABLE;
        Capabilities.OutputKinds[1] := BUILD_OUTPUT_LIBRARY;
        SetLength(Capabilities.Modes, 2);
        Capabilities.Modes[0] := BUILD_MODE_DEV;
        Capabilities.Modes[1] := BUILD_MODE_RELEASE;
        ValidateCompilerCapabilities(Capabilities);
        CacheIndex := FindProbe(FDefaultTarget);
        if CacheIndex < 0 then
        begin
          CacheIndex := FProbeCache.Count;
          FProbeCache.Add(TLWPTFPCProbeCacheEntry.Create(FDefaultTarget));
        end;
        TLWPTFPCProbeCacheEntry(FProbeCache[CacheIndex]).StoreCapabilities(
          Capabilities);
        TLWPTFPCProbeCacheEntry(FProbeCache[CacheIndex]).DispatchRequired :=
          False;
        TLWPTFPCProbeCacheEntry(FProbeCache[CacheIndex]).ErrorMessage := '';
      end;
    end;
    Result := FDefaultTarget;
  finally
    LeaveCriticalSection(FProbeCriticalSection);
  end;
  if FDefaultTargetError <> '' then
    raise ELWPTCompilerDriverError.CreateFmt(
      'compiler "%s" cannot determine its default target: %s',
      [FPC_COMPILER_ID, FDefaultTargetError]);
end;

function TLWPTFPCCompilerDriver.ProbeCapabilities(
  const ATarget: TLWPTTarget; const ARefresh: Boolean):
  TLWPTCompilerCapabilities;
var
  ActualOperatingSystem, ActualProcessor, BuildIdentity, ErrorMessage,
    Output, Version: string;
  CacheIndex, ExitCode: Integer;
  Arguments: LWPT.Core.TStringArray;
  DefaultTargetAvailable, DispatchRequired, TargetSatisfied: Boolean;
begin
  ErrorMessage := '';
  EnterCriticalSection(FProbeCriticalSection);
  try
    CacheIndex := FindProbe(ATarget);
    if (CacheIndex >= 0) and (not ARefresh) then
    begin
      Result := TLWPTFPCProbeCacheEntry(
        FProbeCache[CacheIndex]).CopyCapabilities;
      ErrorMessage := TLWPTFPCProbeCacheEntry(
        FProbeCache[CacheIndex]).ErrorMessage;
    end
    else
    begin
      if CacheIndex < 0 then
      begin
        CacheIndex := FProbeCache.Count;
        FProbeCache.Add(TLWPTFPCProbeCacheEntry.Create(ATarget));
      end;
      TLWPTFPCProbeCacheEntry(FProbeCache[CacheIndex]).StoreCapabilities(
        DefaultCompilerCapabilities);
      TLWPTFPCProbeCacheEntry(FProbeCache[CacheIndex]).DispatchRequired :=
        False;
      TLWPTFPCProbeCacheEntry(FProbeCache[CacheIndex]).ErrorMessage := '';
      TargetSatisfied := False;
      DefaultTargetAvailable := FDefaultTargetProbed
        and (FDefaultTargetError = '');
      if (not ARefresh) and DefaultTargetAvailable then
      begin
        Version := FDefaultVersion;
        BuildIdentity := FDefaultBuildIdentity;
        ActualOperatingSystem := FDefaultTarget.OS;
        ActualProcessor := FDefaultTarget.Architecture;
        TargetSatisfied := MatchesFPCTarget(ATarget, ActualOperatingSystem,
          ActualProcessor);
      end
      else
      begin
        Arguments := ProbeArguments(ATarget, False);
        try
          ExitCode := ExecuteProbe(Arguments, Output);
          TargetSatisfied := (ExitCode = 0)
            and ParseProbeOutput(Output, Version, ActualOperatingSystem,
              ActualProcessor, BuildIdentity)
            and MatchesFPCTarget(ATarget, ActualOperatingSystem, ActualProcessor);
        except
          on E: Exception do TargetSatisfied := False;
        end;
      end;
      DispatchRequired := not TargetSatisfied;
      if DispatchRequired then
      try
        Arguments := ProbeArguments(ATarget, True);
        ExitCode := ExecuteProbe(Arguments, Output);
        if ExitCode <> 0 then
          ErrorMessage := 'probe via "' + FExecutableName
            + '" failed (exit ' + IntToStr(ExitCode) + '): '
            + FirstOutputLine(Output)
        else if not ParseProbeOutput(Output, Version,
          ActualOperatingSystem, ActualProcessor, BuildIdentity) then
          ErrorMessage := 'probe via "' + FExecutableName
            + '" returned incomplete capability output: '
            + FirstOutputLine(Output)
        else if not MatchesFPCTarget(ATarget, ActualOperatingSystem,
          ActualProcessor) then
          ErrorMessage := 'probe via "' + FExecutableName + '" returned target "'
            + ActualOperatingSystem + '/' + ActualProcessor + '"';
      except
        on E: Exception do
          ErrorMessage := 'could not execute "' + FExecutableName
            + '": ' + E.Message;
      end;
      if ErrorMessage = '' then
      begin
        Result := DefaultCompilerCapabilities;
        Result.CompilerID := FPC_COMPILER_ID;
        Result.VersionIdentity := Version;
        Result.BuildIdentity := BuildIdentity;
        SetLength(Result.Targets, 1);
        Result.Targets[0].OS := ATarget.OS;
        Result.Targets[0].Architecture := ATarget.Architecture;
        SetLength(Result.OutputKinds, 2);
        Result.OutputKinds[0] := BUILD_OUTPUT_EXECUTABLE;
        Result.OutputKinds[1] := BUILD_OUTPUT_LIBRARY;
        SetLength(Result.Modes, 2);
        Result.Modes[0] := BUILD_MODE_DEV;
        Result.Modes[1] := BUILD_MODE_RELEASE;
        ValidateCompilerCapabilities(Result);
        TLWPTFPCProbeCacheEntry(FProbeCache[CacheIndex]).StoreCapabilities(
          Result);
        TLWPTFPCProbeCacheEntry(FProbeCache[CacheIndex]).DispatchRequired :=
          DispatchRequired;
      end;
      TLWPTFPCProbeCacheEntry(FProbeCache[CacheIndex]).ErrorMessage :=
        ErrorMessage;
      Result := TLWPTFPCProbeCacheEntry(
        FProbeCache[CacheIndex]).CopyCapabilities;
    end;
  finally
    LeaveCriticalSection(FProbeCriticalSection);
  end;
  if ErrorMessage <> '' then
    raise ELWPTCompilerDriverError.CreateFmt(
      'compiler "%s" cannot satisfy required target "%s/%s": %s',
      [FPC_COMPILER_ID, ATarget.OS, ATarget.Architecture, ErrorMessage]);
end;

function TranslateArguments(const ARequest: TLWPTBuildRequest;
  const AOptions: TLWPTCompilerInvocationOptions;
  const ADispatch, ALauncher: Boolean): LWPT.Core.TStringArray;
var
  Arguments: TStringList;
  ArgumentIndex, PathIndex: Integer;
begin
  Result := nil;
  Arguments := TStringList.Create;
  try
    if ADispatch then
      AddDispatchArguments(ARequest.Target, Arguments);
    if ARequest.Outputs.ExecutableDirectory <> '' then
      Arguments.Add('-FE' + ARequest.Outputs.ExecutableDirectory);
    if ARequest.Outputs.UnitDirectory <> '' then
      Arguments.Add('-FU' + ARequest.Outputs.UnitDirectory);
    { The live selection must precede explicit paths. }
    if AOptions.UnitViewDirectory <> '' then
      Arguments.Add('-Fu' + AOptions.UnitViewDirectory);
    { FPC prepends paths in response files but appends command-line
      paths. Expanding the file here would change which unit wins. }
    if (AOptions.ConfigurationFile <> '') and FileExists(AOptions.ConfigurationFile) then
      Arguments.Add('@' + AOptions.ConfigurationFile);
    if AOptions.ArgumentProfile = capPascalSource then
      AddEnvUnitPathParameters(Arguments);
    for PathIndex := 0 to High(ARequest.Inputs.UnitPaths) do
      if (ARequest.Inputs.UnitPaths[PathIndex] <> '')
         and (ARequest.Inputs.UnitPaths[PathIndex] <> AOptions.UnitViewDirectory) then
        Arguments.Add('-Fu' + ARequest.Inputs.UnitPaths[PathIndex]);
    for PathIndex := 0 to High(ARequest.Inputs.IncludePaths) do
      if ARequest.Inputs.IncludePaths[PathIndex] <> '' then
        Arguments.Add('-Fi' + ARequest.Inputs.IncludePaths[PathIndex]);
    AddBuildModeArguments(ARequest, Arguments);
    { A release build compiles every unit itself. Test programs share theirs,
      which a forced rebuild would discard. }
    if (AOptions.RebuildPolicy = crpForce) or ((AOptions.ArgumentProfile = capBuild)
       and (ARequest.Mode = BUILD_MODE_RELEASE)) then
      Arguments.Add(FPC_FORCE_REBUILD_FLAG);
    { Before the entry's flags, whose own -k-install_name then wins. }
    AddLinkedNameArguments(ARequest, Arguments);
    AddExtraArguments(ARequest, Arguments, ALauncher);
    Arguments.Add(FPC_OUTPUT_FLAG + ARequest.Outputs.Artifact);
    Arguments.Add(ARequest.Inputs.EntryPoint);
    SetLength(Result, Arguments.Count);
    for ArgumentIndex := 0 to Arguments.Count - 1 do
      Result[ArgumentIndex] := Arguments[ArgumentIndex];
  finally
    Arguments.Free;
  end;
end;

function TLWPTFPCCompilerDriver.InputArguments(
  const ARequest: TLWPTBuildRequest;
  const AOptions: TLWPTCompilerInvocationOptions):
  LWPT.Core.TStringArray;
begin
  ValidateBuildRequest(ARequest);
  Result := TranslateArguments(ARequest, AOptions, False, StartsLauncher);
end;

function TLWPTFPCCompilerDriver.BuildArguments(
  const ARequest: TLWPTBuildRequest;
  const AOptions: TLWPTCompilerInvocationOptions):
  LWPT.Core.TStringArray;
begin
  ValidateBuildRequest(ARequest);
  Result := TranslateArguments(ARequest, AOptions,
    TargetRequiresDispatch(ARequest.Target), StartsLauncher);
end;

function TLWPTFPCCompilerDriver.StartsLauncher: Boolean;
begin
  Result := CompilerExecutableKind(FExecutableName) <> cxFPCCompiler;
end;

function TLWPTFPCCompilerDriver.ExecutableName: string;
begin
  Result := ConfiguredCommand(FExecutableName);
end;

function TLWPTFPCCompilerDriver.ClassifyFailure(const AExitCode: Integer;
  const ARawOutput: string): TLWPTCompilerFailure;
begin
  Result := Default(TLWPTCompilerFailure);
  if AExitCode = 0 then Exit;
  Result.Kind := cfkCompilation;
  Result.Summary := 'FAILED (' + FPC_COMPILER_ID + ' exit '
    + IntToStr(AExitCode) + ')';
  if OutputHasStaleArtefactSignature(ARawOutput) then
  begin
    Result.Kind := cfkStaleArtefact;
    Result.Recovery := 'hint: stale FPC build artefacts can cause this error.';
  end;
end;

function TLWPTFPCCompilerDriver.NormalizeResult(
  const ARequest: TLWPTBuildRequest; const AExitCode: Integer;
  const ARawOutput: string): TLWPTBuildResult;
var
  Diagnostic: TLWPTDiagnostic;
  DiagnosticCount, LineIndex, MarkerAt: Integer;
  Failure: TLWPTCompilerFailure;
  Lines: TStringList;
  Marker, Prefix, Severity: string;
begin
  Result := DefaultBuildResult;
  Lines := TStringList.Create;
  try
    Lines.Text := ARawOutput;
    for LineIndex := 0 to Lines.Count - 1 do
    begin
      Severity := DiagnosticSeverity(Lines[LineIndex], Marker, MarkerAt);
      if Severity = '' then Continue;
      Diagnostic := Default(TLWPTDiagnostic);
      Diagnostic.Severity := Severity;
      Diagnostic.MessageText := Trim(Copy(Lines[LineIndex],
        MarkerAt + Length(Marker), MaxInt));
      if Diagnostic.MessageText = '' then
        Diagnostic.MessageText := Trim(Lines[LineIndex]);
      if Severity = DIAGNOSTIC_ERROR then
        Diagnostic.MessageText := Diagnostic.MessageText +
          LinkerOutput(Lines, LineIndex);
      Prefix := Trim(Copy(Lines[LineIndex], 1, MarkerAt - 1));
      ParseDiagnosticOrigin(Prefix, Diagnostic.Path,
        Diagnostic.Line, Diagnostic.Column);
      DiagnosticCount := Length(Result.Diagnostics);
      SetLength(Result.Diagnostics, DiagnosticCount + 1);
      Result.Diagnostics[DiagnosticCount] := Diagnostic;
    end;
  finally
    Lines.Free;
  end;
  Result.Success := (AExitCode = 0)
    and (not OutputHasErrorDiagnostic(Result.Diagnostics));
  if (not Result.Success)
     and (not OutputHasErrorDiagnostic(Result.Diagnostics)) then
  begin
    Failure := ClassifyFailure(AExitCode, ARawOutput);
    SetLength(Result.Diagnostics, Length(Result.Diagnostics) + 1);
    Result.Diagnostics[High(Result.Diagnostics)].Severity := DIAGNOSTIC_ERROR;
    Result.Diagnostics[High(Result.Diagnostics)].MessageText := Failure.Summary;
  end;
  if Result.Success then
  begin
    SetLength(Result.Artifacts, 1);
    Result.Artifacts[0].Kind := ARequest.OutputKind;
    Result.Artifacts[0].Path := ARequest.Outputs.Artifact;
    if ARequest.OutputKind = BUILD_OUTPUT_EXECUTABLE then
      Result.Artifacts[0].Path := TargetArtifactPath(ARequest.Outputs.Artifact,
        ARequest.Target.OS);
  end;
  ValidateBuildResult(Result);
end;

end.

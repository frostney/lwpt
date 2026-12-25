{ Exercise private FPC units through the real compiler and generated
  programs. A wrapper controls compiler metadata and selected failures. }
program UnitCache.E2E.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  Classes,
  StrUtils,
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch;

const
  Manifest = '[package]'#10'name = "units"'#10'version = "1.0.0"'#10
    + 'units = ["src"]'#10'[build]'#10
    + 'demo = { source = "src/main.pas", output = "build/demo" }'#10;
  ProgramBody = ' uses Bridge, Side; begin WriteLn(''total='', Mirror + Echo); end.'#10;

type
  TLWPTPrivateUnits = class(TTestSuite)
  private
    FRoot, FTool, FCache: string;
    procedure Provider(const AValue: Integer; const AType: string = 'Integer');
    function Invoke(const AArgs: array of string; const AFault: string = ''): string;
    procedure Compilations(const AText, AFile: string; const ACount: Integer);
    procedure CheckCold(const AText: string);
  public
    procedure BeforeEach; override;
    procedure AfterEach; override;
    procedure SetupTests; override;
    procedure TestEdits;
    procedure TestInvalidation;
    procedure TestRetry;
    procedure TestShared;
    procedure TestIndependentConsumers;
    procedure TestPrivateAddition;
    procedure TestRefusedPublication;
    procedure TestAdjacentUnits;
    procedure TestSourceUnitPath;
    procedure TestSourceIncludePath;
    procedure TestDifferentConsumers;
    procedure TestSearchInputs;
    procedure TestResponseFile;
    procedure TestDeclaredInputs;
    procedure TestTraceLimit;
    procedure TestRetryIdentity;
    procedure TestRetryArtifact;
    procedure TestExternalInclude;
    procedure TestNamespace;
    procedure TestRunConfiguration;
    procedure TestConditionalOptions;
    procedure TestOperandWrapper;
    procedure TestTraceDiagnostics;
    procedure TestPrerequisiteOutputs;
    procedure TestWrapperPrerequisite;
    procedure UseWrapper;
  end;

procedure TLWPTPrivateUnits.Provider(const AValue: Integer; const AType: string);
var
  Path: string;
begin
  Path := FRoot + '/src/Provider.pas';
  WriteTextFile(Path, 'unit Provider; {$mode delphi} interface function Get: ' + AType
    + '; implementation function Get: ' + AType + '; begin Result := ' + IntToStr(AValue)
    + ' end; end.'#10);
  { All edits have the same old timestamp, including the first version. }
  SetFileModificationTime(Path, 1650000000, 0);
end;

function TLWPTPrivateUnits.Invoke(const AArgs: array of string; const AFault: string): string;
var
  Run: TLwptResult;
  Env: TStringArray;
begin
  Env := TStringArray.Create(UpperCase(FTool) + '_CACHE_DIR=' + FCache,
    UpperCase(FTool) + '_TEST_UNIT_INTERNAL_ERROR=' + AFault);
  if AFault = '' then Run := RunLwpt(AArgs, FRoot, Env)
  else Run := RunLwptTesting(AArgs, FRoot, Env);
  Result := Run.Stdout + Run.Stderr;
  if (Run.ExitCode <> 0) <> (AFault = 'always') then Fail(Result);
end;

procedure TLWPTPrivateUnits.BeforeEach;
begin
  FTool := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  FRoot := CreateScratchRoot('unit-cache') + '/project with spaces';
  FCache := ExtractFileDir(FRoot) + '/objects';
  WriteTextFile(FRoot + '/' + FTool + '.toml', Manifest);
  Provider(42);
  WriteTextFile(FRoot + '/src/Bridge.pas', 'unit Bridge; {$mode delphi} interface '
    + 'function Mirror: Integer; implementation uses Provider; '
    + 'function Mirror: Integer; begin Result := Get end; end.'#10);
  WriteTextFile(FRoot + '/src/Side.pas', 'unit Side; {$mode delphi} interface '
    + 'function Echo: Integer; implementation function Echo: Integer; '
    + 'begin Result := {$i Value.inc} end; end.'#10);
  WriteTextFile(FRoot + '/src/Value.inc', '10'#10);
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo;' + ProgramBody);
  Invoke(['install']);
end;

procedure TLWPTPrivateUnits.AfterEach;
begin
  RecursiveDelete(ExtractFileDir(FRoot));
end;

procedure TLWPTPrivateUnits.Compilations(const AText, AFile: string; const ACount: Integer);
var
  Lines: TStringList;
  Line: string;
  Count: Integer;
begin
  Count := 0;
  Lines := TStringList.Create;
  try
    Lines.Text := AText;
    for Line in Lines do
      if StartsText('Compiling ', Line) and EndsText(AFile, Line) then Inc(Count);
    if Count <> ACount then Fail(Format('expected %d compiles of %s, got %d'#10'%s',
      [ACount, AFile, Count, AText]));
  finally
    Lines.Free;
  end;
end;

procedure TLWPTPrivateUnits.CheckCold(const AText: string);
begin
  Expect<Integer>(Pos('unit cache: restored', AText)).ToBe(0);
  Compilations(AText, 'Provider.pas', 1);
  Compilations(AText, 'Bridge.pas', 1);
  Compilations(AText, 'Side.pas', 1);
end;

procedure TLWPTPrivateUnits.TestEdits;
var
  Log: string;
begin
  Log := Invoke(['build', '--run', '--verbose']);
  CheckCold(Log);
  { The include trace is input for the cache, not output for the reader. }
  Expect<Integer>(Pos('Value.inc', Log)).ToBe(0);
  Expect<Boolean>(Pos('total=52', Log) > 0).ToBe(True);
  Log := Invoke(['build', '--run', '--verbose']);
  Expect<Boolean>(Pos('cache hit:', Log) > 0).ToBe(True);
  Compilations(Log, 'Provider.pas', 0);
  Provider(43);
  Log := Invoke(['build', '--run', '--verbose']);
  Expect<Boolean>(Pos('total=53', Log) > 0).ToBe(True);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Bridge.pas', 0);
  Compilations(Log, 'Side.pas', 0);
  Provider(44, 'Int64');
  Log := Invoke(['build', '--run', '--verbose']);
  Expect<Boolean>(Pos('total=54', Log) > 0).ToBe(True);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Bridge.pas', 1);
  Compilations(Log, 'Side.pas', 0);
end;

procedure TLWPTPrivateUnits.TestInvalidation;
var
  Log: string;
  Child: TLwptResult;
begin
  Invoke(['build']);
  WriteTextFile(FRoot + '/src/Value.inc', '11'#10);
  Log := Invoke(['build', '--run', '--verbose']);
  CheckCold(Log);
  Expect<Boolean>(Pos('total=53', Log) > 0).ToBe(True);
  WriteTextFile(FRoot + '/' + FTool + '.toml',
    StringReplace(Manifest, ' }', ', flags = ["-dOTHER_PROFILE"] }', []));
  CheckCold(Invoke(['build', '--verbose']));
  CheckCold(Invoke(['build', '--verbose', '--no-cache']));
  CheckCold(Invoke(['build', '--verbose', '--clean']));
  Provider(77);
  Child := RunLwpt(['build', '--run', '--verbose'], FRoot,
    [UpperCase(FTool) + '_CACHE_DIR=' + FCache + '-empty',
     UpperCase(FTool) + '_CACHE_MAX_BYTES=0',
     UpperCase(FTool) + '_TEST_UNIT_INTERNAL_ERROR=always']);
  if Child.ExitCode <> 0 then Fail(Child.Stdout + Child.Stderr);
  CheckCold(Child.Stdout);
  Expect<Boolean>(Pos('total=88', Child.Stdout) > 0).ToBe(True);
end;

procedure TLWPTPrivateUnits.TestRetry;
var
  Log: string;
begin
  Invoke(['build']);
  Provider(43);
  Log := Invoke(['build', '--run', '--verbose'], 'warm');
  Expect<Boolean>(Pos('retrying from empty units', Log) > 0).ToBe(True);
  Compilations(Log, 'Side.pas', 1);
  Expect<Boolean>(Pos('total=53', Log) > 0).ToBe(True);
  Provider(44);
  Log := Invoke(['build', '--verbose'], 'always');
  Expect<Boolean>(Pos('retrying from empty units', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('Internal error 200611031', Log) > 0).ToBe(True);
  Log := Invoke(['build', '--run', '--verbose']);
  Compilations(Log, 'Provider.pas', 1);
  Expect<Boolean>(Pos('total=54', Log) > 0).ToBe(True);
end;

procedure TLWPTPrivateUnits.TestAdjacentUnits;
var
  Name, Log: string;
begin
  for Name in TStringArray.Create('First', 'Second') do
  begin
    WriteTextFile(FRoot + '/src/' + Name + '/Choice.pas',
      'unit Choice; interface const Value = ''' + Name + '''; implementation end.'#10);
    WriteTextFile(FRoot + '/src/' + Name + '/' + Name + '.Test.pas',
      'program Example; uses Choice; begin WriteLn(''' + Name + '='', Value) end.'#10);
  end;
  Log := Invoke(['test', '--jobs=1', '--verbose']);
  Expect<Boolean>(Pos('First=First', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('Second=Second', Log) > 0).ToBe(True);
  Compilations(Log, 'Choice.pas', 2);
end;

procedure TLWPTPrivateUnits.TestSourceUnitPath;
var
  Log: string;

  procedure CheckChoices;
  begin
    Expect<Boolean>(Pos('ordinary=42', Log) > 0).ToBe(True);
    Expect<Boolean>(Pos('selected=777', Log) > 0).ToBe(True);
    Expect<Boolean>(Pos('source changes the compiler search path', Log) > 0).ToBe(True);
  end;

begin
  { The programs share their directory and flags. The second one adds
    a different Provider before the ordinary search can reach src. }
  WriteTextFile(FRoot + '/tests/extra/Provider.pas',
    'unit Provider; interface const Get = 777; implementation end.'#10);
  WriteTextFile(FRoot + '/tests/A.Test.pas',
    'program Ordinary; uses Provider; begin WriteLn(''ordinary='', Get) end.'#10);
  WriteTextFile(FRoot + '/tests/B.Test.pas',
    'program Selected; {$UNITPATH extra} uses Provider; begin WriteLn(''selected='', Get) end.'#10);
  Log := Invoke(['test', '--jobs=1', '--verbose', 'tests/A.Test.pas', 'tests/B.Test.pas']);
  CheckChoices;
  Compilations(Log, 'Provider.pas', 2);
  Log := Invoke(['test', '--jobs=2', '--verbose', 'tests/A.Test.pas', 'tests/B.Test.pas']);
  CheckChoices;
  Expect<Boolean>(Pos('cache hit:', Log) > 0).ToBe(True);
  Compilations(Log, 'Provider.pas', 1);
end;

procedure TLWPTPrivateUnits.TestSourceIncludePath;
var
  Log: string;
begin
  { The new include directory is outside the manifest's search roots.
    A nested directive changes the meaning of an otherwise ordinary include. }
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo; {$I paths.inc} {$I selected.inc}'
    + ' begin WriteLn(''chosen='', Choice) end.'#10);
  WriteTextFile(FRoot + '/src/paths.inc', '{$INCLUDEPATH extra}'#10);
  WriteTextFile(FRoot + '/extra/selected.inc', 'const Choice = 11;'#10);
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('chosen=11', Log) > 0).ToBe(True);
  WriteTextFile(FRoot + '/extra/selected.inc', 'const Choice = 33;'#10);
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('chosen=33', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('cache miss: unbounded-inputs', Log) > 0).ToBe(True);
end;

procedure TLWPTPrivateUnits.TestShared;
var
  I: Integer;
  Log, Name: string;
begin
  for I := 1 to 4 do
  begin
    Name := 'Consumer' + IntToStr(I);
    WriteTextFile(FRoot + '/src/' + Name + '.Test.pas', 'program ' + Name + ';' + ProgramBody);
  end;
  Log := Invoke(['test', '--jobs=4', '--verbose']);
  Compilations(Log, 'Provider.pas', 1);
  Provider(43);
  Log := Invoke(['test', '--jobs=4', '--verbose']);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Bridge.pas', 0);
  Compilations(Log, 'Side.pas', 0);
  Expect<Integer>(Length(Log) - Length(StringReplace(Log, 'total=53', '', [rfReplaceAll])))
    .ToBe(4 * Length('total=53'));
  Expect<Integer>(Pos('total=52', Log)).ToBe(0);
  Log := Invoke(['test', '--jobs=4', '--verbose', '--no-cache']);
  Compilations(Log, 'Provider.pas', 4);
  Provider(44);
  Log := Invoke(['test', '--jobs=1', '--verbose'], 'warm');
  Expect<Boolean>(Pos('retrying from empty units', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('total=54', Log) > 0).ToBe(True);
  Expect<Integer>(Pos('total=53', Log)).ToBe(0);
end;

procedure TLWPTPrivateUnits.TestIndependentConsumers;
var
  Name, Log: string;
  I: Integer;
begin
  for I := 1 to 4 do
  begin
    Name := 'Side' + IntToStr(I);
    WriteTextFile(FRoot + '/src/' + Name + '.pas', 'unit ' + Name + '; interface '
      + 'const Extra = ' + IntToStr(I) + '; implementation end.'#10);
    WriteTextFile(FRoot + '/src/' + Name + '.Test.pas',
      'program Consumer; uses Provider, ' + Name + '; begin WriteLn('''
      + Name + '='', Get + Extra) end.'#10);
  end;
  Log := Invoke(['test', '--jobs=4', '--verbose']);
  Compilations(Log, 'Provider.pas', 1);
  for I := 1 to 4 do
  begin
    Compilations(Log, 'Side' + IntToStr(I) + '.pas', 1);
    Expect<Boolean>(Pos('Side' + IntToStr(I) + '=' + IntToStr(42 + I), Log) > 0).ToBe(True);
  end;
  Provider(50);
  Log := Invoke(['test', '--jobs=4', '--verbose']);
  Compilations(Log, 'Provider.pas', 1);
  for I := 1 to 4 do
    Expect<Boolean>(Pos('Side' + IntToStr(I) + '=' + IntToStr(50 + I), Log) > 0).ToBe(True);
end;

procedure TLWPTPrivateUnits.TestPrivateAddition;
var
  Log: string;
begin
  { Run in order. Only FPC expands the macro. The second compiler can
    use Provider but must keep its unexpected addition to itself.
    The third compiler therefore still needs to compile Side. }
  WriteTextFile(FRoot + '/src/A.Test.pas',
    'program First; uses Provider; begin WriteLn(Get) end.'#10);
  WriteTextFile(FRoot + '/src/B.Test.pas',
    'program Hidden; {$macro on}{$define INDIRECT:=Side} uses Provider, INDIRECT;'
    + ' begin WriteLn(''private='', Get + Echo) end.'#10);
  WriteTextFile(FRoot + '/src/C.Test.pas',
    'program Later; uses Provider, Side; begin WriteLn(''later='', Get + Echo) end.'#10);
  Log := Invoke(['test', '--jobs=1', '--verbose']);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Side.pas', 2);
  Expect<Boolean>(Pos('private=52', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('later=52', Log) > 0).ToBe(True);
end;

procedure TLWPTPrivateUnits.TestRefusedPublication;
const
  Refused = 'unit cache: store skipped';
var
  Name: string;
  Child: TLwptResult;
begin
  for Name in TStringArray.Create('A', 'B', 'C') do
    WriteTextFile(FRoot + '/src/' + Name + '.Test.pas', 'program Consumer;' + ProgramBody);
  Child := RunLwpt(['test', '--jobs=3', '--verbose'], FRoot,
    [UpperCase(FTool) + '_CACHE_DIR=' + FCache, UpperCase(FTool) + '_CACHE_MAX_BYTES=0']);
  if Child.ExitCode <> 0 then Fail(Child.Stdout + Child.Stderr);
  { Only the first producer tries to publish. Every worker must still
    compile the missing unit and run its program. }
  Compilations(Child.Stdout, 'Provider.pas', 3);
  Expect<Integer>(Length(Child.Stdout)
    - Length(StringReplace(Child.Stdout, Refused, '', [rfReplaceAll]))).ToBe(Length(Refused));
  Expect<Integer>(Length(Child.Stdout)
    - Length(StringReplace(Child.Stdout, 'total=52', '', [rfReplaceAll]))).ToBe(3 * Length('total=52'));
end;

procedure TLWPTPrivateUnits.TestDifferentConsumers;
var
  Name, Log: string;
begin
  WriteTextFile(FRoot + '/' + FTool + '.toml', Manifest
    + '[test]'#10'flags = ["-Fiincs"]'#10);
  WriteTextFile(FRoot + '/incs/more.inc', 'Bridge, Side'#10);
  WriteTextFile(FRoot + '/src/A.Test.pas',
    'program Early; uses Provider; begin WriteLn(''direct='', Get) end.'#10);
  for Name in TStringArray.Create('B', 'C') do
    WriteTextFile(FRoot + '/src/' + Name + '.Test.pas',
      'program Later; uses Provider, {$i more.inc}; begin WriteLn(''later='', Mirror + Echo) end.'#10);
  Invoke(['test', '--jobs=1']);
  Provider(43, 'Int64');
  Log := Invoke(['test', '--jobs=1', '--verbose']);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Bridge.pas', 1);
  Expect<Boolean>(Pos('later=53', Log) > 0).ToBe(True);
  WriteTextFile(FRoot + '/src/NewShared.pas', 'unit NewShared; interface '
    + 'const Suffix = ''!''; implementation end.'#10);
  WriteTextFile(FRoot + '/incs/more.inc', 'Bridge, Side, NewShared'#10);
  Log := Invoke(['test', '--jobs=3', '--verbose']);
  Compilations(Log, 'NewShared.pas', 1);
end;

procedure TLWPTPrivateUnits.TestSearchInputs;
const
  Flags = 'flags = ["-Fosrc/10", "-Fosrc/11", "-Fi$CHOICE$"]';
var
  Name: string;
  Child: TLwptResult;
begin
  WriteTextFile(FRoot + '/' + FTool + '.toml',
    StringReplace(Manifest, ' }', ', ' + Flags + ' }', []) + '[test]'#10 + Flags + #10);
  WriteTextFile(FRoot + '/src/One.Test.pas', 'program One;' + ProgramBody);
  Expect<Boolean>(DeleteFile(FRoot + '/src/Value.inc')).ToBe(True);
  WriteTextFile(FRoot + '/src/10/Value.inc', '10'#10);
  WriteTextFile(FRoot + '/src/11/Value.inc', '11'#10);
  for Name in TStringArray.Create('10', '11') do
  begin
    Child := RunLwpt(['build', '--verbose', '--run'], FRoot,
      [UpperCase(FTool) + '_CACHE_DIR=' + FCache, 'CHOICE=src/' + Name]);
    if Child.ExitCode <> 0 then Fail(Child.Stdout + Child.Stderr);
    CheckCold(Child.Stdout);
    Expect<Boolean>(Pos('total=' + IntToStr(42 + StrToInt(Name)), Child.Stdout) > 0).ToBe(True);
    Child := RunLwpt(['test', '--verbose'], FRoot,
      [UpperCase(FTool) + '_CACHE_DIR=' + FCache, 'CHOICE=src/' + Name]);
    if Child.ExitCode <> 0 then Fail(Child.Stdout + Child.Stderr);
    CheckCold(Child.Stdout);
    Expect<Boolean>(Pos('total=' + IntToStr(42 + StrToInt(Name)), Child.Stdout) > 0).ToBe(True);
  end;
end;

procedure TLWPTPrivateUnits.TestResponseFile;
var
  Log: string;
begin
  WriteTextFile(FRoot + '/' + FTool + '.toml', Manifest
    + '[compiler]'#10'default = "custom"'#10'[compiler.profiles.custom]'#10
    + 'driver = "fpc"'#10'args = ["@flags.cfg"]'#10);
  WriteTextFile(FRoot + '/flags.cfg', '# a comment about -B'#10
    + '#IFNDEF FPC'#10'-B'#10'#ENDIF'#10'-Fusrc-v2'#10);
  ForceDirectories(FRoot + '/src-v2');
  Invoke(['build']);
  Provider(47);
  Log := Invoke(['build', '--verbose', '--run']);
  Compilations(Log, 'Side.pas', 0);
  Expect<Boolean>(Pos('total=57', Log) > 0).ToBe(True);
  for Log in TStringArray.Create('-B', '-B+', '-Ur') do
  begin
    WriteTextFile(FRoot + '/flags.cfg', Log + #10);
    Provider(47);
    CheckCold(Invoke(['build', '--verbose']));
    Provider(48);
    CheckCold(Invoke(['build', '--verbose']));
  end;
end;

{ A compiler command under the FPC name. Answer capability probes with
  independently changeable metadata and forward real compilation. }
procedure RunCompiler;
var
  I: Integer;
  Args: TStringArray;
  Exe, Mode, Build, Chunk, Captured: string;
  Code: Integer;
  Trace: Boolean;
begin
  Mode := Trim(ReadBinaryFile('../mode'));
  Build := Trim(ReadBinaryFile('../identity'));
  Trace := False;
  for I := 1 to ParamCount do
  begin
    if ParamStr(I) = '-iV' then
    begin
      WriteLn({$I %FPCVERSION%}, ' ', LowerCase({$I %FPCTARGETOS%}), ' ',
        LowerCase({$I %FPCTARGETCPU%}), ' ', {$I %FPCVERSION%}, '-', Build, ' 2026/01/01');
      Halt(0);
    end;
    if ParamStr(I) = '-vt' then Trace := True;
  end;
  if (Mode = 'large') and Trace then
  begin
    Chunk := StringOfChar('x', 65536);
    for I := 1 to 257 do Write(Chunk);
    Halt(1);
  end;
  if Mode = 'internal' then
  begin
    WriteTextFile('../mode', 'normal');
    WriteLn('Using Demo.pas(3,1) Fatal: Internal error 200611031');
    Halt(1);
  end;
  if Mode = 'change' then
  begin
    WriteTextFile('../identity', 'next');
    WriteLn('Fatal: Internal error 200611031');
    Halt(1);
  end;
  SetLength(Args, ParamCount + 1);
  Args[0] := '-d' + Trim(ReadBinaryFile('tools/feature.pas'));
  if (Mode = 'operand') and SameText(ExtractFileName(ParamStr(ParamCount)), 'A.Test.pas') then
    Args[0] := '-dSWITCHED';
  for I := 1 to ParamCount do Args[I] := ParamStr(I);
  Exe := TestCompilerExecutable;
  if ExtractFileDir(Exe) = '' then Exe := ExeSearch(Exe, GetEnvironmentVariable('PATH'));
  if Mode = 'omit' then Halt(0);
  Code := RunChildCommand('', Exe, Args, Captured);
  Write(Captured);
  if (Code = 0) and (Mode = 'zero') then
    WriteLn('Using Demo.pas(3,1) Error: rejected after linking');
  if (Code = 0) and (Mode = 'discard') then
  begin
    WriteTextFile('../mode', 'omit');
    WriteLn('Fatal: Internal error 200611031');
    Halt(1);
  end;
  Halt(Code);
end;

procedure TLWPTPrivateUnits.UseWrapper;
var
  Exe: string;
  Source, Target: TFileStream;
begin
  WriteTextFile(FRoot + '/../mode', 'normal');
  WriteTextFile(FRoot + '/../identity', 'current');
  WriteTextFile(FRoot + '/tools/feature.pas', 'PLAIN');
  { The session and project can be on different volumes. }
  Exe := ExpectedExe(FRoot + '/tools/fpc');
  Source := TFileStream.Create(ParamStr(0), fmOpenRead or fmShareDenyNone);
  try
    Target := TFileStream.Create(Exe, fmCreate);
    try
      Target.CopyFrom(Source, 0);
    finally
      Target.Free;
    end;
  finally
    Source.Free;
  end;
  {$IFDEF UNIX}
  if FpChmod(Exe, &755) <> 0 then RaiseLastOSError;
  {$ENDIF}
  WriteTextFile(FRoot + '/' + FTool + '.toml', Manifest
    + '[compiler]'#10'default = "fixture"'#10'[compiler.profiles.fixture]'#10
    + 'driver = "fpc"'#10'command = "' + ExpectedExe('tools/fpc') + '"'#10
    + 'inputs = ["tools/feature.pas"]'#10);
end;

procedure TLWPTPrivateUnits.TestDeclaredInputs;
var
  Log: string;
begin
  UseWrapper;
  WriteTextFile(FRoot + '/src/Value.inc', '{$IFDEF SWITCHED}17{$ELSE}10{$ENDIF}'#10);
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('total=52', Log) > 0).ToBe(True);
  Provider(43);
  Log := Invoke(['build', '--verbose', '--run']);
  Compilations(Log, 'Side.pas', 0);
  WriteTextFile(FRoot + '/tools/feature.pas', 'SWITCHED');
  Log := Invoke(['build', '--verbose', '--run']);
  CheckCold(Log);
  Expect<Boolean>(Pos('total=60', Log) > 0).ToBe(True);
end;

procedure TLWPTPrivateUnits.TestTraceLimit;
var
  Log: string;
begin
  UseWrapper;
  WriteTextFile(FRoot + '/src/One.Test.pas', 'program One;' + ProgramBody);
  WriteTextFile(FRoot + '/../mode', 'large');
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('retrying without tracing', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('total=52', Log) > 0).ToBe(True);
  Log := Invoke(['test', '--verbose']);
  Expect<Boolean>(Pos('retrying without tracing', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('total=52', Log) > 0).ToBe(True);
end;

procedure TLWPTPrivateUnits.TestRetryIdentity;
var
  Child: TLwptResult;
  Log: string;
begin
  UseWrapper;
  WriteTextFile(FRoot + '/src/One.Test.pas', 'program One;' + ProgramBody);
  Invoke(['test']);
  Provider(43);
  WriteTextFile(FRoot + '/../mode', 'change');
  Child := RunLwpt(['test', '--verbose'], FRoot, [UpperCase(FTool) + '_CACHE_DIR=' + FCache]);
  if (Child.ExitCode = 0) or (Pos('changed while it compiled', Child.Stdout + Child.Stderr) = 0) then
    Fail(Child.Stdout + Child.Stderr);
  WriteTextFile(FRoot + '/../mode', 'normal');
  WriteTextFile(FRoot + '/../identity', 'current');
  Log := Invoke(['test', '--verbose']);
  Expect<Integer>(Pos('cache hit:', Log)).ToBe(0);
  Expect<Boolean>(Pos('total=53', Log) > 0).ToBe(True);
end;

procedure TLWPTPrivateUnits.TestRetryArtifact;
var
  Child: TLwptResult;
  Log: string;
begin
  UseWrapper;
  WriteTextFile(FRoot + '/src/One.Test.pas', 'program One;' + ProgramBody);
  Invoke(['build']);
  Invoke(['test']);
  Provider(43);
  WriteTextFile(FRoot + '/../mode', 'discard');
  Child := RunLwpt(['build', '--run', '--verbose'], FRoot, [UpperCase(FTool) + '_CACHE_DIR=' + FCache]);
  if (Child.ExitCode = 0) or (Trim(ReadBinaryFile(FRoot + '/../mode')) <> 'omit') then
    Fail(Child.Stdout + Child.Stderr);
  Expect<Integer>(Pos('total=53', Child.Stdout)).ToBe(0);
  WriteTextFile(FRoot + '/../mode', 'discard');
  Child := RunLwpt(['test', '--verbose'], FRoot, [UpperCase(FTool) + '_CACHE_DIR=' + FCache]);
  if (Child.ExitCode = 0) or (Trim(ReadBinaryFile(FRoot + '/../mode')) <> 'omit') then
    Fail(Child.Stdout + Child.Stderr);
  Expect<Integer>(Pos('total=53', Child.Stdout)).ToBe(0);
  WriteTextFile(FRoot + '/../mode', 'normal');
  Log := Invoke(['test', '--verbose']);
  Expect<Boolean>(Pos('total=53', Log) > 0).ToBe(True);
  Compilations(Log, 'Provider.pas', 1);
end;

procedure TLWPTPrivateUnits.TestExternalInclude;
var
  Log: string;
begin
  WriteTextFile(FRoot + '/src/Side.pas',
    StringReplace(ReadBinaryFile(FRoot + '/src/Side.pas'), 'Value.inc', '../../outside.inc', []));
  WriteTextFile(FRoot + '/src/One.Test.pas', 'program One;' + ProgramBody);
  WriteTextFile(FRoot + '/../outside.inc', '12'#10);
  Log := Invoke(['build', '--run', '--verbose']);
  Expect<Boolean>(Pos('explicit unit or include path', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('total=54', Log) > 0).ToBe(True);
  Log := Invoke(['test', '--verbose']);
  Expect<Boolean>(Pos('total=54', Log) > 0).ToBe(True);
  WriteTextFile(FRoot + '/../outside.inc', '13'#10);
  Log := Invoke(['build', '--run', '--verbose']);
  CheckCold(Log);
  Expect<Boolean>(Pos('total=55', Log) > 0).ToBe(True);
  Log := Invoke(['test', '--verbose']);
  CheckCold(Log);
  Expect<Boolean>(Pos('total=55', Log) > 0).ToBe(True);
end;

procedure TLWPTPrivateUnits.TestNamespace;
var
  Name, Log: string;
begin
  WriteTextFile(FRoot + '/' + FTool + '.toml', Manifest
    + '[test]'#10'flags = ["-FNExample"]'#10);
  WriteTextFile(FRoot + '/src/Example.Extra.pas',
    'unit Example.Extra; interface const Suffix = ''fresh''; implementation end.'#10);
  WriteTextFile(FRoot + '/src/A.Test.pas',
    'program Early; uses Provider; begin WriteLn(Get) end.'#10);
  for Name in TStringArray.Create('B', 'C') do
    WriteTextFile(FRoot + '/src/' + Name + '.Test.pas',
      'program Later; uses Provider, Extra; begin WriteLn(Get, Suffix) end.'#10);
  Log := Invoke(['test', '--jobs=1', '--verbose']);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Example.Extra.pas', 1);
  Expect<Boolean>(Pos('42fresh', Log) > 0).ToBe(True);
end;

procedure TLWPTPrivateUnits.TestRunConfiguration;
var
  Log: string;
begin
  WriteTextFile(FRoot + '/src/One.Test.pas', 'program One;' + ProgramBody);
  WriteTextFile(FRoot + '/' + FTool + '.cfg', '#IFDEF FPC'#10'-Fusrc'#10'#ENDIF'#10);
  Invoke(['test']);
  Provider(43);
  Log := Invoke(['test', '--verbose']);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Side.pas', 0);
  Expect<Boolean>(Pos('total=53', Log) > 0).ToBe(True);
end;

procedure TLWPTPrivateUnits.TestConditionalOptions;
var
  Name, FileName: string;
  Child: TLwptResult;
  Env: TStringArray;
begin
  UseWrapper;
  FileName := FRoot + '/' + FTool + '.toml';
  WriteTextFile(FileName, ReadBinaryFile(FileName) + 'args = ["@selector.cfg"]'#10);
  WriteTextFile(FRoot + '/selector.cfg', '-Fosrc/10'#10'-Fosrc/11'#10
    + '#IFDEF PLAIN'#10'-Fi$CHOICE$'#10'#ENDIF'#10);
  WriteTextFile(FRoot + '/src/One.Test.pas', 'program One;' + ProgramBody);
  Expect<Boolean>(DeleteFile(FRoot + '/src/Value.inc')).ToBe(True);
  for Name in TStringArray.Create('10', '11') do
    WriteTextFile(FRoot + '/src/' + Name + '/Value.inc', Name + #10);
  for Name in TStringArray.Create('10', '11') do
  begin
    Env := TStringArray.Create(UpperCase(FTool) + '_CACHE_DIR=' + FCache, 'CHOICE=src/' + Name);
    Child := RunLwpt(['build', '--verbose', '--run'], FRoot, Env);
    if Child.ExitCode <> 0 then Fail(Child.Stdout + Child.Stderr);
    CheckCold(Child.Stdout);
    Expect<Boolean>(Pos('total=' + IntToStr(42 + StrToInt(Name)), Child.Stdout) > 0).ToBe(True);
    Child := RunLwpt(['test', '--verbose'], FRoot, Env);
    if Child.ExitCode <> 0 then Fail(Child.Stdout + Child.Stderr);
    CheckCold(Child.Stdout);
    Expect<Boolean>(Pos('total=' + IntToStr(42 + StrToInt(Name)), Child.Stdout) > 0).ToBe(True);
  end;
  WriteTextFile(FRoot + '/src/Value.inc', '10'#10);
  WriteTextFile(FRoot + '/selector.cfg', '#IFDEF PLAIN'#10'-B'#10'#ENDIF'#10);
  Invoke(['build']);
  Provider(43);
  CheckCold(Invoke(['build', '--verbose']));
end;

procedure TLWPTPrivateUnits.TestOperandWrapper;
var
  Name, Log: string;
begin
  UseWrapper;
  WriteTextFile(FRoot + '/../mode', 'operand');
  WriteTextFile(FRoot + '/src/Value.inc', '{$IFDEF SWITCHED}17{$ELSE}10{$ENDIF}'#10);
  for Name in TStringArray.Create('A', 'B') do
    WriteTextFile(FRoot + '/src/' + Name + '.Test.pas', 'program Example;'
      + StringReplace(ProgramBody, 'total=', Name + '=', []));
  Log := Invoke(['test', '--verbose', '--jobs=1']);
  Expect<Boolean>(Pos('A=59', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('B=52', Log) > 0).ToBe(True);
  Log := Invoke(['test', '--verbose', '--jobs=1', '--no-cache']);
  Expect<Boolean>(Pos('A=59', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('B=52', Log) > 0).ToBe(True);
end;

procedure TLWPTPrivateUnits.TestTraceDiagnostics;
var
  Child: TLwptResult;
  Log: string;
begin
  UseWrapper;
  Invoke(['build']);
  Provider(43);
  WriteTextFile(FRoot + '/../mode', 'internal');
  Log := Invoke(['build', '--run', '--verbose']);
  Expect<Boolean>(Pos('retrying from empty units', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('total=53', Log) > 0).ToBe(True);
  Provider(44);
  WriteTextFile(FRoot + '/../mode', 'zero');
  Child := RunLwpt(['build', '--verbose', '--run'], FRoot,
    [UpperCase(FTool) + '_CACHE_DIR=' + FCache]);
  if (Child.ExitCode = 0) or (Pos('rejected after linking', Child.Stdout + Child.Stderr) = 0) then
    Fail(Child.Stdout + Child.Stderr);
  Expect<Integer>(Pos('total=54', Child.Stdout)).ToBe(0);
end;

{ The first stage always has new bytes after an edit. Only the files it
  writes for the second compile decide which units that compile reuses. }
procedure TLWPTPrivateUnits.TestPrerequisiteOutputs;
const
  { An empty record and one RCDATA entry with a four-byte payload. }
  ResourceBytes = '#0#0#0#0#32#0#0#0#255#255#0#0#255#255#0#0, StringOfChar(#0, 16), '
    + '#4#0#0#0#32#0#0#0#255#255#10#0#255#255#1#0, StringOfChar(#0, 16)';
var
  Log, Hooks: string;

  procedure Generator(const AInclude, AResource, ARevision: string);
  begin
    WriteTextFile(FRoot + '/src/stage1.pas', 'program Stage1; {$mode delphi}{$H+}'#10
      + 'procedure Put(const AName, AText: AnsiString); var F: file; Old: AnsiString; begin'#10
      + '  Assign(F, ''build/gen/'' + AName); {$I-} Reset(F, 1); {$I+}'#10
      + '  if IOResult = 0 then begin SetLength(Old, FileSize(F));'#10
      + '    BlockRead(F, Old[1], Length(Old)); Close(F); if Old = AText then Exit end;'#10
      + '  Rewrite(F, 1); BlockWrite(F, AText[1], Length(AText)); Close(F) end;'#10
      + 'begin WriteLn(''revision ' + ARevision + ''');'#10
      + '  Put(''Value.inc'', ''' + AInclude + ''');'#10
      + '  Put(''page.res'', Concat(' + ResourceBytes + ', ''' + AResource + ''')) end.'#10);
  end;

  procedure Native(const AValue: string);
  begin
    WriteTextFile(FRoot + '/native/Native.pas', 'unit Native; interface implementation '
      + 'function ReadValue: LongInt; public name ''native_value''; '
      + 'begin ReadValue := ' + AValue + ' end; end.'#10);
  end;

  function Stage: string;
  begin
    Result := Invoke(['build', 'demo', '--run', '--verbose']);
  end;

  procedure ExpectOutput(const AText: string);
  begin
    if Pos(AText, Log) = 0 then Fail('expected ' + AText + #10 + Log);
  end;

begin
  Hooks := 'stage = { command = "' + ExpectedExe('build/stage1') + '" }, '
    + 'native = { command = "' + StringReplace(TestCompilerExecutable, '\', '/', [rfReplaceAll])
    + '", args = ["-FUbuild/gen", "native/Native.pas"], inputs = ["native/Native.pas"], '
    + 'output = "build/gen/Native.o" }';
  WriteTextFile(FRoot + '/' + FTool + '.toml', StringReplace(Manifest, 'output = "build/demo" }',
    'output = "build/demo", flags = ["-Fibuild/gen"], depends = ["stage1"], prebuild = { '
    + Hooks + ' }, postbuild = { again = { command = "' + ExpectedExe('build/stage1')
    + '", inputs = ["' + ExpectedExe('build/stage1') + '"], output = "build/gen/Value.inc" } } }'#10
    + 'stage1 = { source = "src/stage1.pas", output = "build/stage1" }', []));
  Expect<Boolean>(DeleteFile(FRoot + '/src/Value.inc')).ToBe(True);
  ForceDirectories(FRoot + '/build/gen');
  Native('100');
  Generator('10', 'AAAA', 'one');
  Log := Stage;
  CheckCold(Log);
  ExpectOutput('total=52');
  { New generator bytes and an edited unit, but the same include. }
  Generator('10', 'AAAA', 'two');
  Provider(43);
  Log := Stage;
  ExpectOutput('total=53');
  Compilations(Log, 'stage1.pas', 1);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Bridge.pas', 0);
  Compilations(Log, 'Side.pas', 0);
  { FPC compares the time of an include, even if its bytes are the same. }
  SetFileModificationTime(FRoot + '/build/gen/Value.inc', 1650000000, 0);
  Provider(44);
  Log := Stage;
  ExpectOutput('total=54');
  Compilations(Log, 'Bridge.pas', 0);
  Compilations(Log, 'Side.pas', 1);
  { A changed include starts from empty units. }
  Provider(43);
  Generator('11', 'AAAA', 'two');
  Log := Stage;
  ExpectOutput('total=54');
  CheckCold(Log);
  { The program also embeds a generated resource and links an object.
    Such a program starts from empty units, so check what it contains. }
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo; {$mode delphi}{$H+}'#10
    + '{$R ../build/gen/page.res}{$L ../build/gen/Native.o}'#10
    + 'uses Classes, Bridge, Side;'#10
    + 'function ReadValue: LongInt; external name ''native_value'';'#10
    + 'var Page: TResourceStream; Text: AnsiString;'#10
    + 'begin Page := TResourceStream.CreateFromID(HInstance, 1, PChar(10));'#10
    + '  SetLength(Text, 4); Page.ReadBuffer(Text[1], 4); Page.Free;'#10
    + '  WriteLn(''page='', Text, '' total='', Mirror + Echo + ReadValue) end.'#10);
  Log := Stage;
  ExpectOutput('page=AAAA total=154');
  Generator('11', 'BBBB', 'two');
  Log := Stage;
  ExpectOutput('page=BBBB total=154');
  Native('200');
  Log := Stage;
  ExpectOutput('page=BBBB total=254');
  Log := Stage;
  ExpectOutput('page=BBBB total=254');
  Expect<Integer>(Pos('cache miss:', Log)).ToBe(0);
end;

{ A command can take its flags from any prerequisite, and FPC's trace does
  not show what the command itself read. }
procedure TLWPTPrivateUnits.TestWrapperPrerequisite;
var
  Path, Log: string;
begin
  UseWrapper;
  Path := FRoot + '/' + FTool + '.toml';
  WriteTextFile(Path, StringReplace(ReadBinaryFile(Path), 'output = "build/demo" }',
    'output = "build/demo", depends = ["stage1"] }'#10
    + 'stage1 = { source = "src/stage1.pas", output = "build/stage1" }', []));
  WriteTextFile(FRoot + '/src/stage1.pas', 'program Stage1; begin WriteLn(1) end.'#10);
  Invoke(['build', 'demo']);
  Provider(43);
  Log := Invoke(['build', 'demo', '--verbose']);
  { The edit also links stage1 again. On macOS the debug information in a dev build names
    the session's object files, so there the output really changed and nothing is reused. }
  {$ifndef DARWIN}
  Compilations(Log, 'Side.pas', 0);
  {$endif}
  WriteTextFile(FRoot + '/src/stage1.pas', 'program Stage1; begin WriteLn(2) end.'#10);
  CheckCold(Invoke(['build', 'demo', '--verbose']));
end;

procedure TLWPTPrivateUnits.SetupTests;
begin
  Test('same-time implementation edits and interface edits recompile different units', TestEdits);
  Test('includes, profiles, clean builds and cache bypasses start from empty units', TestInvalidation);
  Test('a warm internal error retries once and a failed attempt cannot publish units', TestRetry);
  Test('each consumer sees a shared edit and its own private units', TestIndependentConsumers);
  Test('a hidden unit stays private until a producer compiles it', TestPrivateAddition);
  Test('a refused unit set releases the remaining workers to compile privately', TestRefusedPublication);
  Test('different programs refresh a changed interface and a shared include once', TestDifferentConsumers);
  Test('expanded search order is part of unit identity', TestSearchInputs);
  Test('only active or uncertain response options force a rebuild', TestResponseFile);
  Test('wrapper-defined conditions preserve all possible search options', TestConditionalOptions);
  Test('a configured wrapper can vary compilation by program name', TestOperandWrapper);
  Test('trace prefixes cannot hide diagnostics or suppress a retry', TestTraceDiagnostics);
  Test('Pascal compiler-command inputs keep their content identity', TestDeclaredInputs);
  Test('trace overflow falls back to normal compiler capture limits', TestTraceLimit);
  Test('a test retry cannot publish under a changed compiler identity', TestRetryIdentity);
  Test('a retry cannot reuse a previously linked executable', TestRetryArtifact);
  Test('explicit external includes cannot seed unit reuse', TestExternalInclude);
  Test('a namespace search extends the unit set once', TestNamespace);
  Test('a session configuration retains its logical identity', TestRunConfiguration);
  Test('a prerequisite discards units only when the compile reads its output', TestPrerequisiteOutputs);
  Test('a compiler command can depend on any prerequisite', TestWrapperPrerequisite);
  Test('the implicit search directory distinguishes adjacent units', TestAdjacentUnits);
  Test('a source unit path cannot import a sibling program''s units', TestSourceUnitPath);
  Test('an include can change the compiler search path', TestSourceIncludePath);
  Test('parallel programs compile the shared edit once and run every program', TestShared);
end;

begin
  if SameText(ExtractFileName(ParamStr(0)), ExpectedExe('fpc')) then RunCompiler;
  TestRunnerProgram.AddSuite(TLWPTPrivateUnits.Create('private FPC units'));
  TestRunnerProgram.Run;
end.

{ Exercise private FPC units through the real compiler and generated
  programs. A wrapper controls compiler metadata and selected failures. }
program UnitCache.E2E.Test;

{$mode delphi}{$H+}

uses
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch,
  Tests.UnitCache;

type
  TLWPTPrivateUnits = class(TLWPTUnitCacheFixture)
  public
    procedure SetupTests; override;
    procedure TestEdits;
    procedure TestInvalidation;
    procedure TestRetry;
    procedure TestShared;
    procedure TestIndependentConsumers;
    procedure TestPrivateAddition;
    procedure TestRefusedPublication;
    procedure TestDifferentConsumers;
    procedure TestSearchInputs;
    procedure TestResponseFile;
    procedure TestDeclaredInputs;
    procedure TestTraceLimit;
    procedure TestRetryIdentity;
    procedure TestRetryArtifact;
    procedure TestRunConfiguration;
    procedure TestConditionalOptions;
    procedure TestOperandWrapper;
    procedure TestPinnedCompiler;
    procedure TestIndependentWrapper;
    procedure TestTraceDiagnostics;
    procedure TestWrapperPrerequisite;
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
  Child: TLwptResult;
begin
  Invoke(['build']);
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
  Expect<Boolean>(Pos('total=87', Child.Stdout) > 0).ToBe(True);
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
  { Release programs share units as well, but none with the other mode. }
  Log := Invoke(['test', '--jobs=4', '--verbose', '--mode', 'release']);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Bridge.pas', 1);
  Compilations(Log, 'Side.pas', 1);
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
  { Run in order. The scheduler cannot assume the macro selects Side.
    The second compiler can use Provider but must keep Side private.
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
  { A wrapper can read any file in its working directory. }
  WriteTextFile(FRoot + '/README.md', 'first');
  Log := Invoke(['build', '--verbose']);
  Expect<Integer>(Pos('cache hit:', Log)).ToBe(0);
  Log := Invoke(['build', '--verbose']);
  Expect<Boolean>(Pos('cache hit:', Log) > 0).ToBe(True);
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

{ The command names the compiler itself, so no wrapper can come between. }
procedure TLWPTPrivateUnits.TestPinnedCompiler;
var
  Command, Log: string;
begin
  { The compiler itself does not know -PB. }
  if RunChildCommand('', TestCompilerExecutable, ['-PB'], Command) <> 0 then
    Command := TestCompilerExecutable;
  Command := StringReplace(Trim(Command), '\', '/', [rfReplaceAll]);
  WriteTextFile(FRoot + '/' + FTool + '.toml', Manifest
    + '[compiler]'#10'default = "pinned"'#10'[compiler.profiles.pinned]'#10
    + 'driver = "fpc"'#10'command = "' + Command + '"'#10);
  WriteTextFile(FRoot + '/src/A.Test.pas', 'program A;' + ProgramBody);
  WriteTextFile(FRoot + '/src/B.Test.pas', 'program B;' + ProgramBody);
  Log := Invoke(['test', '--verbose', '--jobs=2']);
  Compilations(Log, 'Provider.pas', 1);
  Provider(43);
  Log := Invoke(['test', '--verbose', '--jobs=2']);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Side.pas', 0);
  Expect<Boolean>(Pos('total=53', Log) > 0).ToBe(True);
  Expect<Integer>(Pos('total=52', Log)).ToBe(0);
end;

{ Two programs share units only when the profile says that they may. The
  statement also admits a command of any name. }
procedure TLWPTPrivateUnits.TestIndependentWrapper;
var
  Log, Named, ToolManifest: string;
begin
  UseWrapper;
  WriteTextFile(FRoot + '/src/A.Test.pas', 'program A;' + ProgramBody);
  WriteTextFile(FRoot + '/src/B.Test.pas', 'program B;' + ProgramBody);
  Log := Invoke(['test', '--verbose', '--jobs=1']);
  Compilations(Log, 'Provider.pas', 2);
  Named := ExpectedExe('tools/pinned');
  if not RenameFile(FRoot + '/' + ExpectedExe('tools/fpc'), FRoot + '/' + Named) then
    Fail('cannot rename the wrapper');
  ToolManifest := Manifest + '[compiler]'#10'default = "fixture"'#10
    + '[compiler.profiles.fixture]'#10'driver = "fpc"'#10'command = "' + Named + '"'#10;
  WriteTextFile(FRoot + '/' + FTool + '.toml', ToolManifest);
  Log := Invoke(['test', '--verbose', '--jobs=1']);
  Compilations(Log, 'Provider.pas', 2);
  Expect<Boolean>(Pos('is not an FPC executable', Log) > 0).ToBe(True);
  WriteTextFile(FRoot + '/' + FTool + '.toml', ToolManifest + 'program-independent = true'#10);
  Log := Invoke(['test', '--verbose', '--jobs=1']);
  Compilations(Log, 'Provider.pas', 1);
  Provider(43);
  Log := Invoke(['test', '--verbose', '--jobs=1']);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Side.pas', 0);
  Expect<Boolean>(Pos('total=53', Log) > 0).ToBe(True);
  Expect<Integer>(Pos('total=52', Log)).ToBe(0);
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
  Test('profiles, clean builds and cache bypasses start from empty units', TestInvalidation);
  Test('a warm internal error retries once and a failed attempt cannot publish units', TestRetry);
  Test('each consumer sees a shared edit and its own private units', TestIndependentConsumers);
  Test('a hidden unit stays private until a producer compiles it', TestPrivateAddition);
  Test('a refused unit set releases the remaining workers to compile privately', TestRefusedPublication);
  Test('different programs refresh a changed interface and a shared include once', TestDifferentConsumers);
  Test('expanded search order is part of unit identity', TestSearchInputs);
  Test('only active or uncertain response options force a rebuild', TestResponseFile);
  Test('wrapper-defined conditions preserve all possible search options', TestConditionalOptions);
  Test('a configured wrapper can vary compilation by program name', TestOperandWrapper);
  Test('the compiler itself as the command shares units like the default', TestPinnedCompiler);
  Test('a wrapper that ignores the program shares units', TestIndependentWrapper);
  Test('trace prefixes cannot hide diagnostics or suppress a retry', TestTraceDiagnostics);
  Test('Pascal compiler-command inputs keep their content identity', TestDeclaredInputs);
  Test('trace overflow falls back to normal compiler capture limits', TestTraceLimit);
  Test('a test retry cannot publish under a changed compiler identity', TestRetryIdentity);
  Test('a retry cannot reuse a previously linked executable', TestRetryArtifact);
  Test('a session configuration retains its logical identity', TestRunConfiguration);
  Test('a compiler command can depend on any prerequisite', TestWrapperPrerequisite);
  Test('parallel programs compile the shared edit once and run every program', TestShared);
end;

begin
  RunCompilerCopy;
  TestRunnerProgram.AddSuite(TLWPTPrivateUnits.Create('private FPC units'));
  TestRunnerProgram.Run;
end.

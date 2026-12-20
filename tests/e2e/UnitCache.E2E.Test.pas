{ Exercise private FPC units through the real compiler and generated
  programs. The only simulated result is a diagnostic from a warm FPC. }
program UnitCache.E2E.Test;

{$mode delphi}{$H+}

uses
  Classes,
  StrUtils,
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.Scratch;

const
  Manifest = '[package]'#10'name = "units"'#10'version = "1.0.0"'#10
    + 'units = ["src"]'#10'[build]'#10
    + 'demo = { source = "src/main.pas", output = "build/demo" }'#10;
  ProgramBody = ' uses Bridge, Side; begin WriteLn(''total='', Mirror + Echo); end.'#10;

type
  TPrivateUnits = class(TTestSuite)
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
    procedure TestAdjacentUnits;
  end;

procedure TPrivateUnits.Provider(const AValue: Integer; const AType: string);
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

function TPrivateUnits.Invoke(const AArgs: array of string; const AFault: string): string;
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

procedure TPrivateUnits.BeforeEach;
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

procedure TPrivateUnits.AfterEach;
begin
  RecursiveDelete(ExtractFileDir(FRoot));
end;

procedure TPrivateUnits.Compilations(const AText, AFile: string; const ACount: Integer);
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

procedure TPrivateUnits.CheckCold(const AText: string);
begin
  Expect<Integer>(Pos('unit cache: restored', AText)).ToBe(0);
  Compilations(AText, 'Provider.pas', 1);
  Compilations(AText, 'Bridge.pas', 1);
  Compilations(AText, 'Side.pas', 1);
end;

procedure TPrivateUnits.TestEdits;
var
  Log: string;
begin
  Log := Invoke(['build', '--run', '--verbose']);
  CheckCold(Log);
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

procedure TPrivateUnits.TestInvalidation;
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

procedure TPrivateUnits.TestRetry;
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

procedure TPrivateUnits.TestAdjacentUnits;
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

procedure TPrivateUnits.TestShared;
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
end;

procedure TPrivateUnits.SetupTests;
begin
  Test('same-time implementation edits and interface edits recompile different units', TestEdits);
  Test('includes, profiles, clean builds and cache bypasses start from empty units', TestInvalidation);
  Test('a warm internal error retries once and a failed attempt cannot publish units', TestRetry);
  Test('the implicit search directory distinguishes adjacent units', TestAdjacentUnits);
  Test('parallel programs compile the shared edit once and run every program', TestShared);
end;

begin
  TestRunnerProgram.AddSuite(TPrivateUnits.Create('private FPC units'));
  TestRunnerProgram.Run;
end.

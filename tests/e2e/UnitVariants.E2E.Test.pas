{ Exercise selection through a shipped CLI and a compiler-only checkout. }
program UnitVariants.E2E.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  Classes,
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch;

const
  {$IFDEF MSWINDOWS}
  Qualifier = 'Windows';
  {$ELSE}
  {$IFDEF DARWIN}
  Qualifier = 'Darwin';
  {$ELSE}
  Qualifier = 'Unix';
  {$ENDIF}
  {$ENDIF}

  PackageHeader = '[package]'#10'name = "demo"'#10'version = "1.0.0"'#10;
  Main = 'program app; uses Greeting; begin WriteLn(Value); end.'#10;

type
  TVariants = class(TTestSuite)
  private
    FScratch, FRoot, FName, FCache: string;
    procedure Put(const APath, AText: string);
    procedure Package(const APath, AName: string);
    procedure UnitSource(const ABase, AUnit, ASuffix, AValue: string);
    procedure Succeed(const AArgs: array of string);
    procedure RunApp(const APath, AExpected: string);
    procedure Build(const AExpected: string);
  protected
    procedure BeforeEach; override;
    procedure AfterEach; override;
  public
    procedure SetupTests; override;
    procedure TestAdjacent;
    procedure TestRoot;
    procedure TestDependencies;
    procedure TestDeepInstall;
    procedure TestFrozenPaths;
    procedure TestSearchOrder;
    procedure TestWorkspaceOrder;
    procedure TestExplicitPaths;
    procedure TestWildcardOrder;
    procedure TestSearchOptions;
    procedure TestProbeAndSpecialFile;
    procedure TestConditional;
    procedure TestDynamicPaths;
  end;

procedure TVariants.BeforeEach;
begin
  FName := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  FScratch := CreateScratchRoot('unit-view');
  FRoot := FScratch + '/project';
  FCache := UpperCase(FName) + '_CACHE_DIR=' + ExtractFileDir(FRoot) + '/cache';
end;

procedure TVariants.AfterEach;
begin
  RecursiveDelete(FScratch);
end;

procedure TVariants.Put(const APath, AText: string);
begin
  WriteTextFile(FRoot + '/' + APath, AText);
end;

procedure TVariants.UnitSource(const ABase, AUnit, ASuffix, AValue: string);
begin
  Put(ABase + AUnit + ASuffix + '.pas', 'unit ' + AUnit +
    '; interface const Value = ' + AValue + '; implementation end.'#10);
end;

procedure TVariants.Package(const APath, AName: string);
begin
  Put(APath + '/' + FName + '.toml', '[package]'#10'name = "' + AName +
    '"'#10'version = "1.0.0"'#10'units = ["units"]'#10);
  UnitSource(APath + '/units/', AName, '', '0');
  UnitSource(APath + '/units/', AName, '.' + Qualifier, '{$I value.inc}');
  Put(APath + '/units/value.inc', '7'#10);
end;

procedure TVariants.Succeed(const AArgs: array of string);
var
  Run: TLwptResult;
begin
  Run := RunLwpt(AArgs, FRoot, [FCache]);
  if Run.ExitCode <> 0 then WriteLn(Run.Stdout, Run.Stderr);
  Expect<Integer>(Run.ExitCode).ToBe(0);
end;

procedure TVariants.RunApp(const APath, AExpected: string);
var
  Output: string;
begin
  Expect<Integer>(RunChildCommand(FRoot, ExpectedExe(FRoot + '/' + APath),
    [], Output)).ToBe(0);
  Expect<string>(Trim(Output)).ToBe(AExpected);
end;

procedure TVariants.Build(const AExpected: string);
begin
  Succeed(['build']);
  RunApp('build/app', AExpected);
end;

procedure TVariants.TestAdjacent;
var
  Path, Original: string;
  Run: TLwptResult;

  procedure Cached(const ACommand: string; const AHit: Boolean);
  begin
    Run := RunLwpt([ACommand, '--verbose'], FRoot, [FCache]);
    if Run.ExitCode <> 0 then Fail(Run.Stdout + Run.Stderr);
    if (Pos('cache hit:', Run.Stdout) > 0) <> AHit then Fail(Run.Stdout);
  end;

begin
  Put(FName + '.toml', PackageHeader + 'units = ["src"]'#10'[build]'#10
    + 'app = { source = "src/main.pas", output = "build/app" }'#10);
  Put('src/main.pas', Main);
  Put('src/Value.Test.pas', 'program Verify; uses Greeting; begin '
    + 'if Value <> 7 then Halt(1); end.'#10);
  UnitSource('src/', 'Greeting', '', '0');
  UnitSource('src/', 'Greeting', '.' + Qualifier, '{$I value.inc}');
  Put('src/value.inc', '7'#10);
  Path := FRoot + '/src/Greeting.' + Qualifier + '.pas';
  Original := ReadBinaryFile(FRoot + '/src/main.pas');
  Succeed(['install']);
  Cached('build', False);
  Cached('build', True);
  RunApp('build/app', '7');
  Cached('test', False);
  Cached('test', True);
  Put('src/value.inc', '4'#10);
  Cached('build', False);
  RunApp('build/app', '4');
  Run := RunLwpt(['test', '--verbose', 'src/Value.Test.pas'], FRoot, [FCache]);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Integer>(Pos('cache hit:', Run.Stdout)).ToBe(0);
  if Pos('1 failed, 0 did not compile', Run.Stdout + Run.Stderr) = 0 then
    Fail(Run.Stdout + Run.Stderr);
  Expect<Boolean>(DeleteFile(Path)).ToBe(True);
  Build('0');
  Run := RunLwpt(['install', '--frozen'], FRoot, [FCache]);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  UnitSource('src/', 'Greeting', '.' + Qualifier, '3');
  Build('3');
  WriteTextFile(Path, 'unit Wrong; interface implementation end.'#10);
  Run := RunLwpt(['build'], FRoot, [FCache]);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('unit Greeting;', Run.Stderr + Run.Stdout) > 0).ToBe(True);
  RunApp('build/app', '3');
  Expect<string>(ReadBinaryFile(FRoot + '/src/main.pas')).ToBe(Original);
end;

procedure TVariants.TestRoot;
begin
  Put(FName + '.toml', PackageHeader + 'units = ["."]'#10'[build]'#10
    + 'app = { source = "app.pas", output = "build/app" }'#10);
  Put('app.pas', Main);
  UnitSource('', 'Greeting', '', '0');
  UnitSource('', 'Greeting', '.' + Qualifier, '8');
  Build('8');
  Put(FName + '.toml', PackageHeader + '[build]'#10
    + 'app = { source = "src/main.pas", output = "build/app" }'#10);
  Put('src/main.pas', 'program app; uses Greeting, Plain; '
    + 'begin WriteLn(Greeting.Value, Plain.Value); end.'#10);
  UnitSource('', 'Plain', '', '1');
  UnitSource('src/', 'Plain', '', '2');
  Build('81');
  UnitSource('src/', 'Adjacent', '', '3');
  UnitSource('src/', 'Adjacent', '.' + Qualifier, '4');
  Build('81');
end;

procedure TVariants.TestFrozenPaths;
const
  BuildEntry = '[build]'#10'app = { source = "main.pas", output = "build/app" }'#10;
var
  Config, Lock, Old, Fresh, Output: string;
  Code: Integer;

  procedure Save(const AText: string);
  var
    Stream: TFileStream;
  begin
    Stream := TFileStream.Create(Config, fmCreate);
    try
      Stream.WriteBuffer(AText[1], Length(AText));
    finally
      Stream.Free;
    end;
  end;

  procedure VerifyUnchanged(const AText: string);
  begin
    Save(AText);
    Succeed(['install', '--frozen']);
    Expect<string>(ReadBinaryFile(Config)).ToBe(AText);
    Expect<string>(ReadBinaryFile(FRoot + '/' + FName + '.lock')).ToBe(Lock);
  end;

  procedure Stale(const AExpected: string);
  var
    Run: TLwptResult;
  begin
    Run := RunLwpt(['install', '--frozen'], FRoot, [FCache]);
    Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
    if Pos('install --offline', Run.Stdout + Run.Stderr) = 0 then
      Fail(Run.Stdout + Run.Stderr);
    if AExpected = '' then Expect<Boolean>(FileExists(Config)).ToBe(False)
    else Expect<string>(ReadBinaryFile(Config)).ToBe(AExpected);
    Expect<string>(ReadBinaryFile(FRoot + '/' + FName + '.lock')).ToBe(Lock);
  end;

begin
  Config := FRoot + '/' + FName + '.cfg';
  Put(FName + '.toml', PackageHeader + 'units = ["src"]'#10 + BuildEntry);
  Put('main.pas', Main);
  UnitSource('src/', 'Greeting', '', '{$I answer.inc}');
  Put('src/answer.inc', '42'#10);
  Succeed(['install']);
  Old := ReadBinaryFile(Config);
  Lock := ReadBinaryFile(FRoot + '/' + FName + '.lock');
  VerifyUnchanged(StringReplace(Old, LineEnding, #13#10, [rfReplaceAll]));
  VerifyUnchanged(StringReplace(Old, LineEnding, #10, [rfReplaceAll]));
  Save(Old + #0 + '-Fustale'#10);
  Stale(Old + #0 + '-Fustale'#10);
  Save(Old);

  Expect<Boolean>(RenameFile(FRoot + '/src', FRoot + '/lib')).ToBe(True);
  Put(FName + '.toml', PackageHeader + 'units = ["src", "lib"]'#10 + BuildEntry);
  { FPC searches the last -Fu first. The old path alone still compiles. }
  UnitSource('src/', 'Greeting', '', '9');
  Stale(Old);
  Succeed(['install', '--offline']);
  Fresh := ReadBinaryFile(Config);
  Succeed(['install', '--frozen']);
  Put(FName + '.toml', PackageHeader + 'units = ["lib", "src"]'#10 + BuildEntry);
  Stale(Fresh);
  Put(FName + '.toml', PackageHeader + 'units = ["src", "lib"]'#10 + BuildEntry);
  Save(StringReplace(Fresh, '-Filib', '-Fistale', []));
  Stale(ReadBinaryFile(Config));
  Expect<Boolean>(DeleteFile(Config)).ToBe(True);
  Stale('');
  Succeed(['install', '--offline']);
  Expect<string>(ReadBinaryFile(Config)).ToBe(Fresh);
  { Exercise the single-provider case after the directory move. }
  Expect<Boolean>(DeleteFile(FRoot + '/src/Greeting.pas')).ToBe(True);
  Succeed(['install', '--frozen']);
  Build('42');
  Code := RunChildCommand(FRoot, TestCompilerExecutable,
    ['@' + FName + '.cfg', 'main.pas'], Output);
  if Code <> 0 then WriteLn(Output);
  Expect<Integer>(Code).ToBe(0);
  RunApp('main', '42');

  Put(FName + '.toml', PackageHeader + 'units = ["lib"]'#10
    + '[' + FName + ']'#10'cfg-file = "custom.cfg"'#10);
  Config := FRoot + '/custom.cfg';
  Stale('');
  Succeed(['install', '--offline']);
  Succeed(['install', '--frozen']);
  Expect<Integer>(Pos('@' + FName + '.cfg', ReadBinaryFile(Config))).ToBe(0);
  Expect<Boolean>(DeleteFile(FRoot + '/' + FName + '.cfg')).ToBe(True);
  UnitSource('lib/', 'Greeting', '', '77');
  Code := RunChildCommand(FRoot, TestCompilerExecutable,
    ['@custom.cfg', '-B', 'main.pas'], Output);
  if Code <> 0 then WriteLn(Output);
  Expect<Integer>(Code).ToBe(0);
  RunApp('main', '77');
  Save(Fresh);
  Stale(Fresh);
end;

procedure TVariants.TestSearchOrder;
  procedure Check(const AFirst, ASecond, AValue: string;
    const AWithView: Boolean = False);
  var
    Code: Integer;
    Output: string;
    Run: TLwptResult;
  begin
    Put(FName + '.toml', PackageHeader + 'units = ["' + AFirst + '", "' + ASecond + '"]'#10
      + '[build]'#10'app = { source = "src/main.pas", output = "build/app" }'#10);
    Put('tests/Order.Test.pas', 'program Verify; uses Greeting; {$I choice.inc} '
      + 'begin if (Value <> ' + AValue + ') or (Choice <> ' + AValue + ') then Halt(1) end.');
    if AWithView then
    begin
      { The final forwarding directory is empty. It cannot change which
        ordinary directory the compiler searches first. }
      ForceDirectories(FRoot + '/.' + FName + '/variants/current');
      Put(FName + '.cfg', '-Fu' + ASecond + #10'-Fi' + ASecond + #10
        + '-Fu' + AFirst + #10'-Fi' + AFirst + #10
        + '-Fu.' + FName + '/variants/current'#10);
    end
    else
    begin
      if FileExists(FRoot + '/' + FName + '.lock') then Succeed(['install', '--offline'])
      else Succeed(['install']);
      Succeed(['install', '--frozen']);
    end;
    Code := RunChildCommand(FRoot, TestCompilerExecutable, ['@' + FName + '.cfg',
      '-B', '-FEobj', '-FUobj', 'src/main.pas'], Output);
    if Code <> 0 then Fail(Output);
    RunApp('obj/main', AValue + AValue);
    Build(AValue + AValue);
    Succeed(['test', 'tests/Order.Test.pas']);
    Run := RunLwpt(['deps', 'app', '--json'], FRoot, [FCache]);
    if Run.ExitCode <> 0 then Fail(Run.Stderr);
    if (Pos('"' + AFirst + '/Greeting.pas"', Run.Stdout) = 0)
      or (Pos('"' + AFirst + '/choice.inc"', Run.Stdout) = 0) then Fail(Run.Stdout);
  end;

begin
  UnitSource('one/', 'Greeting', '', '1');
  UnitSource('two/', 'Greeting', '', '2');
  Put('one/choice.inc', 'const Choice = 1;');
  Put('two/choice.inc', 'const Choice = 2;');
  Put('src/main.pas', 'program Demo; uses Greeting; {$I choice.inc} '
    + 'begin WriteLn(Value, Choice) end.');
  ForceDirectories(FRoot + '/obj');
  Check('one', 'two', '1');
  Check('two', 'one', '2');
  UnitSource('one/', 'Greeting', '.' + Qualifier, '3');
  Check('two', 'one', '2', True);
end;

procedure TVariants.TestExplicitPaths;
const
  Flags = 'flags = ["-Fuoverride", "-Fioverride"]';
var
  Env, Output: string;

  procedure Check(const AArgs: array of string; const AInspect: Boolean = False);
  var
    Run: TLwptResult;
  begin
    Run := RunLwpt(AArgs, FRoot, [FCache, Env]);
    if Run.ExitCode <> 0 then Fail(Run.Stderr + Run.Stdout);
    if AInspect and ((Pos('"override/Provider.pas"', Run.Stdout) = 0)
      or (Pos('"override/choice.inc"', Run.Stdout) = 0)) then Fail(Run.Stdout);
  end;

  procedure Exercise;
  var
    I: Integer;
  begin
    for I := 1 to 2 do
    begin
      Check(['build']);
      RunApp('build/app', '56');
      Check(['test', 'tests/Explicit.Test.pas']);
    end;
    Check(['deps', 'app', '--json'], True);
    Check(['deps', 'tests/Explicit.Test.pas', '--json'], True);
  end;

begin
  Put(FName + '.toml', PackageHeader + 'units = ["one", "two"]'#10
    + '[build]'#10'app = { source = "src/main.pas", output = "build/app" }'#10);
  UnitSource('one/', 'Provider', '', '1');
  UnitSource('two/', 'Provider', '', '2');
  UnitSource('override/', 'Provider', '', '5');
  Put('one/choice.inc', 'const Choice = 3;');
  Put('two/choice.inc', 'const Choice = 4;');
  Put('override/choice.inc', 'const Choice = 6;');
  Put('src/main.pas', 'program Demo; uses Provider; {$I choice.inc} '
    + 'begin WriteLn(Value, Choice) end.');
  Put('tests/Explicit.Test.pas', 'program Verify; uses Provider; {$I choice.inc} '
    + 'begin if (Value <> 5) or (Choice <> 6) then Halt(1) end.');
  Succeed(['install']);
  ForceDirectories(FRoot + '/obj');
  if RunChildCommand(FRoot, TestCompilerExecutable, ['@' + FName + '.cfg',
    '-Fuoverride', '-Fioverride', '-B', '-FEobj', '-FUobj', 'src/main.pas'], Output) <> 0 then
    Fail(Output);
  RunApp('obj/main', '56');
  Build('13');
  Env := UpperCase(FName) + '_FPC_UNIT_PATHS=override';
  Exercise;
  Build('13');
  Put('provider.cfg', ReadBinaryFile(FRoot + '/' + FName + '.cfg'));
  Put(FName + '.cfg', '-Fione'#10'#IFDEF SKIP_PROVIDER'#10'#INCLUDE provider.cfg'#10'#ENDIF'#10);
  { Only the include path is active. Keep the manifest's unit roots. }
  Build('13');
  Put(FName + '.cfg', ReadBinaryFile(FRoot + '/provider.cfg'));
  Env := UpperCase(FName) + '_FPC_UNIT_PATHS=';
  Put(FName + '.toml', PackageHeader + 'units = ["one", "two"]'#10
    + '[build]'#10'app = { source = "src/main.pas", output = "build/app", '
    + Flags + ' }'#10'[test]'#10 + Flags + #10);
  Exercise;
  Put(FName + '.cfg', '#INCLUDE provider.cfg'#10);
  Exercise;
  { Release mode supplies a define through the driver, outside flags. }
  Put(FName + '.cfg', '#IFDEF PRODUCTION'#10'#INCLUDE provider.cfg'#10'#ENDIF'#10);
  Succeed(['build', '--mode', 'release']);
  RunApp('build/app', '56');
  Put(FName + '.toml', PackageHeader + 'units = ["one", "two"]'#10
    + '[build]'#10'app = { source = "src/main.pas", output = "build/app" }'#10);
  Put(FName + '.cfg', '-Fione'#10'#IFNDEF PRODUCTION'#10'#INCLUDE provider.cfg'#10'#ENDIF'#10);
  Succeed(['build', '--mode', 'release']);
  RunApp('build/app', '13');
end;

procedure TVariants.TestWildcardOrder;
const
  Targets: array[0..1] of string = ('app', 'tests/Wildcard.Test.pas');
var
  Output, Winner, Selected, Target: string;
  Run: TLwptResult;
begin
  Put(FName + '.toml', PackageHeader + 'units = ["providers/*/units"]'#10
    + '[build]'#10'app = { source = "src/main.pas", output = "build/app" }'#10);
  UnitSource('providers/one/units/', 'Provider', '', '1');
  UnitSource('providers/two/units/', 'Provider', '', '2');
  Put('providers/one/units/choice.inc', 'const Choice = 1;');
  Put('providers/two/units/choice.inc', 'const Choice = 2;');
  Put('src/main.pas', 'program Demo; uses Provider; {$I choice.inc} '
    + 'begin WriteLn(Value, Choice) end.');
  Succeed(['install']);
  Succeed(['install', '--frozen']);
  ForceDirectories(FRoot + '/obj');
  if RunChildCommand(FRoot, TestCompilerExecutable, ['@' + FName + '.cfg',
    '-B', '-FEobj', '-FUobj', 'src/main.pas'], Output) <> 0 then Fail(Output);
  if RunChildCommand(FRoot, ExpectedExe(FRoot + '/obj/main'), [], Output) <> 0 then Fail(Output);
  Winner := Trim(Output);
  if Winner = '11' then Selected := 'providers/one/units/'
  else if Winner = '22' then Selected := 'providers/two/units/'
  else Fail(Output);
  Put('tests/Wildcard.Test.pas', 'program Verify; uses Provider; {$I choice.inc} '
    + 'begin if (Value <> ' + Winner[1] + ') or (Choice <> ' + Winner[2] + ') then Halt(1) end.');
  Build(Winner);
  Succeed(['test', 'tests/Wildcard.Test.pas']);
  for Target in Targets do
  begin
    Run := RunLwpt(['deps', Target, '--json'], FRoot, [FCache]);
    if Run.ExitCode <> 0 then Fail(Run.Stderr);
    if (Pos('"' + Selected + 'Provider.pas"', Run.Stdout) = 0)
      or (Pos('"' + Selected + 'choice.inc"', Run.Stdout) = 0) then Fail(Run.Stdout);
  end;
  { An installed forwarding family must reflect the very same expansion. }
  UnitSource('providers/one/units/', 'Provider', '.' + Qualifier, '3');
  UnitSource('providers/two/units/', 'Provider', '.' + Qualifier, '4');
  Succeed(['install', '--offline']);
  Succeed(['install', '--frozen']);
  if Winner = '11' then Winner := '31' else Winner := '42';
  if RunChildCommand(FRoot, TestCompilerExecutable, ['@' + FName + '.cfg',
    '-B', '-FEobj', '-FUobj', 'src/main.pas'], Output) <> 0 then Fail(Output);
  RunApp('obj/main', Winner);
  Build(Winner);

  { FPC has already read the explicit root when it reaches the star.
    It skips that directory, so the other provider now wins. }
  Put(FName + '.toml', PackageHeader + 'units = ["providers/*/units", "'
    + ExcludeTrailingPathDelimiter(Selected) + '"]'#10
    + '[build]'#10'app = { source = "src/main.pas", output = "build/app" }'#10);
  if Winner = '31' then
  begin
    Winner := '42';
    Selected := 'providers/two/units/';
  end
  else
  begin
    Winner := '31';
    Selected := 'providers/one/units/';
  end;
  Succeed(['install', '--offline']);
  Succeed(['install', '--frozen']);
  if RunChildCommand(FRoot, TestCompilerExecutable, ['@' + FName + '.cfg',
    '-B', '-FEobj', '-FUobj', 'src/main.pas'], Output) <> 0 then Fail(Output);
  RunApp('obj/main', Winner);
  Build(Winner);
  Put('tests/Wildcard.Test.pas', 'program Verify; uses Provider; {$I choice.inc} '
    + 'begin if (Value <> ' + Winner[1] + ') or (Choice <> ' + Winner[2] + ') then Halt(1) end.');
  Succeed(['test', 'tests/Wildcard.Test.pas']);
  for Target in Targets do
  begin
    Run := RunLwpt(['deps', Target, '--json'], FRoot, [FCache]);
    if Run.ExitCode <> 0 then Fail(Run.Stderr);
    if (Pos('"' + Selected + 'Provider.' + Qualifier + '.pas"', Run.Stdout) = 0)
      or (Pos('"' + Selected + 'choice.inc"', Run.Stdout) = 0) then Fail(Run.Stdout);
  end;
end;

procedure TVariants.TestWorkspaceOrder;
var
  Config, Text, Output: string;
  First, Second, Third: Integer;
  Run: TLwptResult;

  procedure Member(const APath, AName: string);
  begin
    Put('packages/' + APath + '/' + FName + '.toml', '[package]'#10'name = "'
      + AName + '"'#10'version = "1.0.0"'#10'units = ["units"]'#10);
    UnitSource('packages/' + APath + '/units/', AName, '', '1');
  end;

begin
  Put(FName + '.toml', PackageHeader + 'units = ["src"]'#10
    + '[workspaces]'#10'include = ["packages/appa", "packages/*", "packages/app/*"]'#10
    + '[build]'#10'app = { source = "src/main.pas", output = "build/app" }'#10);
  UnitSource('src/', 'RootUnit', '', '1');
  Member('appa', 'alpha');
  Member('app0', 'middle');
  Member('app/child', 'nested');
  Member('app-z', 'zed');
  { Both providers exist only under installed workspace paths. No
    explicit project -Fu option can mask an incorrect response order. }
  UnitSource('packages/app-z/units/', 'Provider', '', '7');
  UnitSource('packages/appa/units/', 'Provider', '', '9');
  Put('packages/app-z/units/common.inc', 'const Choice = 8;');
  Put('packages/appa/units/common.inc', 'const Choice = 0;');
  Put('src/main.pas', 'program App; uses Provider; {$I common.inc} begin WriteLn(Value, Choice) end.');
  Put('Workspace.Test.pas', 'program Verify; uses Provider; {$I common.inc} '
    + 'begin if (Value <> 7) or (Choice <> 8) then Halt(1) end.');
  Succeed(['install']);
  Config := FRoot + '/' + FName + '.cfg';
  Text := ReadBinaryFile(Config);
  First := Pos('/zed/units', Text);
  Second := Pos('/nested/units', Text);
  Third := Pos('/middle/units', Text);
  { Last -Fu in an FPC response file has highest priority. }
  if (Pos('/alpha/units', Text) = 0) or (First <= Second) or (Second <= Third)
    or (Third <= Pos('/alpha/units', Text)) then Fail(Text);
  Succeed(['install', '--frozen']);
  Expect<string>(ReadBinaryFile(Config)).ToBe(Text);
  Succeed(['install', '--offline']);
  Expect<string>(ReadBinaryFile(Config)).ToBe(Text);
  ForceDirectories(FRoot + '/obj');
  if RunChildCommand(FRoot, TestCompilerExecutable, ['@' + FName + '.cfg',
    '-B', '-FEobj', '-FUobj', 'src/main.pas'], Output) <> 0 then Fail(Output);
  RunApp('obj/main', '78');
  Build('78');
  Succeed(['test', 'Workspace.Test.pas']);
  Run := RunLwpt(['deps', 'app', '--json'], FRoot, [FCache]);
  if Run.ExitCode <> 0 then Fail(Run.Stderr);
  if (Pos('/zed/units/Provider.pas"', Run.Stdout) = 0)
    or (Pos('/zed/units/common.inc"', Run.Stdout) = 0) then Fail(Run.Stdout);
end;

procedure TVariants.TestDeepInstall;
begin
  { An ordinary checkout whose installed forwarding path exceeds 260.
    Keep each component and each source fixture shorter than that. }
  while Length(FRoot) < 216 do FRoot := FRoot + '/nested';
  Put(FName + '.toml', PackageHeader + 'units = ["u"]'#10);
  UnitSource('u/', 'Greeting', '', '0');
  UnitSource('u/', 'Greeting', '.' + Qualifier, '8');
  Succeed(['install']);
  Succeed(['install', '--frozen']);
end;

procedure TVariants.TestDependencies;
var
  Output, Cfg, Target, Generation, Source: string;
  Code, LineStart: Integer;
  Run: TLwptResult;
begin
  Put(FName + '.toml', PackageHeader + 'units = ["src", "later"]'#10
    + '[workspaces]'#10'include = ["packages/*"]'#10
    + '[dependencies]'#10'externalpkg = "./vendor/externalpkg"'#10
    + 'secondpkg = "./vendor/secondpkg"'#10
    + '[build]'#10'app = { source = "main.pas", output = "build/app" }'#10);
  Put('main.pas', 'program app; uses Greeting, localpkg, externalpkg, Priority, SharedValue; '
    + 'begin WriteLn(Greeting.Value, localpkg.Value, externalpkg.Value, Priority.Value, '
    + 'SharedValue.Value); end.'#10);
  UnitSource('src/', 'Priority', '', '1');
  UnitSource('later/', 'Priority', '', '2');
  UnitSource('later/', 'Priority', '.' + Qualifier, '3');
  UnitSource('src/', 'Greeting', '', '0');
  UnitSource('src/', 'Greeting', '.' + Qualifier, '8');
  Package('packages/localpkg', 'localpkg');
  Package('vendor/externalpkg', 'externalpkg');
  Package('vendor/secondpkg', 'secondpkg');
  UnitSource('vendor/externalpkg/units/', 'SharedValue', '', '4');
  UnitSource('vendor/secondpkg/units/', 'SharedValue', '', '5');
  UnitSource('vendor/secondpkg/units/', 'SharedValue', '.' + Qualifier, '6');
  Put('Shared.Test.pas', 'program Verify; uses SharedValue; begin '
    + 'if Value <> 4 then Halt(1); end.'#10);
  Succeed(['install']);
  Succeed(['install', '--frozen']);
  Build('87714');
  Succeed(['test', 'Shared.Test.pas']);
  { Including the generated file must preserve the ordinary provider
    ahead of the second dependency's target-qualified implementation. }
  Cfg := ReadBinaryFile(FRoot + '/' + FName + '.cfg');
  Put('nested.cfg', Cfg);
  Put(FName + '.cfg', '#INCLUDE nested.cfg'#10);
  Build('87714');
  Succeed(['test', 'Shared.Test.pas']);
  Put(FName + '.cfg', Cfg);
  Target := FRoot + '-moved';
  Expect<Boolean>(RenameFile(FRoot, Target)).ToBe(True);
  FRoot := Target;
  Cfg := Trim(ReadBinaryFile(FRoot + '/' + FName + '.cfg'));
  Expect<Integer>(Pos(ExtractFileDir(FRoot), Cfg)).ToBe(0);
  LineStart := Pos('-Fu.' + FName + '/variants/', Cfg);
  Expect<Boolean>(LineStart > 0).ToBe(True);
  Generation := FRoot + '/' + Copy(Cfg, LineStart + 3, MaxInt);
  ForceDirectories(FRoot + '/obj');
  Code := RunChildCommand(FRoot, TestCompilerExecutable, ['@' + FName + '.cfg',
    '-FEobj', '-FUobj', 'main.pas'], Output);
  if Code <> 0 then WriteLn(Output);
  Expect<Integer>(Code).ToBe(0);
  RunApp('obj/main', '87714');
  Succeed(['install', '--frozen']);
  Source := Generation + '/greeting.pas';
  Expect<Integer>(Pos(ExtractFileDir(FRoot), ReadBinaryFile(Source))).ToBe(0);
  WriteTextFile(Source, 'unit Greeting; interface implementation end.'#10);
  Run := RunLwpt(['install', '--frozen'], FRoot, [FCache]);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('changed generated unit', Run.Stderr + Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(DeleteFile(Source)).ToBe(True);
  Run := RunLwpt(['install', '--offline'], FRoot, [FCache]);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('Restore it from version control', Run.Stderr + Run.Stdout) > 0).ToBe(True);
  {$IFDEF UNIX}
  Expect<Integer>(FpMkfifo(Source, &600)).ToBe(0);
  Run := RunLwpt(['install', '--frozen'], FRoot, [FCache], 30000);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('not a regular file', Run.Stderr + Run.Stdout) > 0).ToBe(True);
  {$ENDIF}
  RecursiveDelete(Generation);
  Run := RunLwpt(['install', '--frozen'], FRoot, [FCache]);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('missing generated unit directory', Run.Stderr + Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('install --offline', Run.Stderr + Run.Stdout) > 0).ToBe(True);
  Succeed(['install', '--offline']);
  Succeed(['install', '--frozen']);
  Build('87714');
end;

procedure TVariants.TestSearchOptions;
var
  Run: TLwptResult;
begin
  Put(FName + '.toml', PackageHeader + '[build]'#10
    + 'app = { source = "main.pas", output = "build/app", '
    + 'flags = ["-Imore", "-Fumissing;extra"] }'#10);
  Put('main.pas', 'program app; uses Greeting, Also; '
    + 'begin WriteLn(Greeting.Value, Also.Value, {$I extra.inc}); end.'#10);
  UnitSource('', 'Greeting', '', '0');
  UnitSource('', 'Greeting', '.' + Qualifier, '3');
  UnitSource('extra/', 'Also', '', '0');
  UnitSource('extra/', 'Also', '.' + Qualifier, '6');
  Put('more/extra.inc', '5'#10);
  Build('365');
  { Remove the direct option. This family now exists only on a
    search path from a nested compiler response file. }
  Put(FName + '.toml', PackageHeader + '[build]'#10
    + 'app = { source = "main.pas", output = "build/app" }'#10);
  Put(FName + '.cfg', '#INCLUDE paths.cfg'#10);
  { The build fingerprints all candidate library trees. Exercise the
    leading '=' against a small fixture, independent of the host /lib. }
  Put('local-lib/marker', 'fixture');
  Put('paths.cfg', '-Fuextra'#10'-Imore'#10'-Fl=local-lib'#10);
  Build('365');
  Put('Greeting.Test.pas', 'program Check; uses Greeting; begin '
    + 'if Value <> 3 then Halt(1); end.'#10);
  Succeed(['test']);
  Put('paths.cfg', '-Fuextra'#10'-Imore'#10'-Fl=/lib'#10);
  Run := RunLwpt(['affected', '--changed', 'lib/object.o', '--json'], FRoot, [FCache]);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('dynamic link search path', Run.Stdout) > 0).ToBe(True);
end;

procedure TVariants.TestConditional;
var
  Run: TLwptResult;
begin
  Put(FName + '.toml', PackageHeader + '[build]'#10
    + 'app = { source = "main.pas", output = "build/app" }'#10);
  Put('main.pas', 'program app; uses Greeting, Also; '
    + 'begin WriteLn(Greeting.Value, Also.Value, {$I extra.inc}); end.'#10);
  Put('Value.Test.pas', 'program Check; uses Also; begin if Value <> 6 then Halt(1); end.'#10);
  UnitSource('', 'Greeting', '', '0');
  UnitSource('', 'Greeting', '.' + Qualifier, '3');
  UnitSource('valid/', 'Also', '', '0');
  UnitSource('valid/', 'Also', '.' + Qualifier, '6');
  UnitSource('shadow/', 'Also', '', '1');
  UnitSource('shadow/', 'Also', '.' + Qualifier, '2');
  Put('more/extra.inc', '5'#10);
  Put(FName + '.cfg', '#CFGDIR cfgs'#10'#INCLUDE dirs.cfg'#10
    {$IFDEF MSWINDOWS}
    + '#IFDEF UNIX'#10
    {$ELSE}
    + '#IFDEF WINDOWS'#10
    {$ENDIF}
    + '-Fushadow'#10'#ENDIF'#10);
  Put('dirs.cfg', '-Fushadow'#10);
  Put('cfgs/dirs.cfg', '-Fu=valid'#10'-Fi=more'#10);
  Build('365');
  Succeed(['test', 'Value.Test.pas']);
  Run := RunLwpt(['test', '--verbose', 'Value.Test.pas'], FRoot, [FCache]);
  if (Run.ExitCode <> 0) or (Pos('cache hit:', Run.Stdout) = 0) then
    Fail(Run.Stdout + Run.Stderr);
  Put('cfgs/dirs.cfg', '-Fushadow'#10'-Imore'#10);
  Run := RunLwpt(['test', '--verbose', 'Value.Test.pas'], FRoot, [FCache]);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('cache hit:', Run.Stdout) > 0).ToBe(False);
end;

procedure TVariants.TestDynamicPaths;
var
  Run: TLwptResult;
begin
  Put(FName + '.toml', PackageHeader + '[build]'#10
    + 'app = { source = "main.pas", output = "build/app", '
    + 'flags = ["-Fuextra/*/units", "-Fi$FIXTURE_INCLUDES$"] }'#10);
  Put('main.pas', 'program app; uses Greeting, Also; '
    + 'begin WriteLn(Greeting.Value, Also.Value, {$I extra.inc}); end.'#10);
  UnitSource('', 'Greeting', '', '0');
  UnitSource('', 'Greeting', '.' + Qualifier, '3');
  UnitSource('extra/fixture/units/', 'Also', '', '0');
  UnitSource('extra/fixture/units/', 'Also', '.' + Qualifier, '6');
  Put('more/extra.inc', '5'#10);
  Run := RunLwpt(['build'], FRoot, [FCache, 'FIXTURE_INCLUDES=more']);
  if Run.ExitCode <> 0 then Fail(Run.Stdout + Run.Stderr);
  RunApp('build/app', '365');
end;

procedure TVariants.TestProbeAndSpecialFile;
{$IFDEF UNIX}
var
  Run: TLwptResult;
begin
  Put(FName + '.toml', PackageHeader + '[compiler]'#10'default = "wrapped"'#10
    + '[compiler.profiles.wrapped]'#10'driver = "fpc"'#10'command = "sh"'#10
    + 'args = ["compiler.sh", "release"]'#10
    + '[build]'#10'app = { source = "main.pas", output = "build/app" }'#10);
  Put('main.pas', Main);
  UnitSource('', 'Greeting', '', '0');
  UnitSource('', 'Greeting', '.Unix', '1');
  Put('release/marker', 'unrelated');
  Put('compiler.sh', 'set -e'#10
    + 'test "$1" = release || exit 17'#10'shift'#10
    + 'case " $* " in *"-iV"*)'#10
    + '  if [ ! -f seen ]; then touch seen; elif [ -f next ]; then '
    + 'mv next Greeting.' + Qualifier + '.pas; fi;; esac'#10
    + 'exec "$FIXTURE_COMPILER" "$@"'#10);
  Put('next', 'unit Greeting; interface const Value = 7; implementation end.'#10);
  Run := RunLwpt(['build', '--verbose'], FRoot, [FCache, 'FIXTURE_COMPILER=' + TestCompilerExecutable]);
  if Run.ExitCode <> 0 then Fail(Run.Stdout + Run.Stderr);
  Expect<Boolean>(FileExists(FRoot + '/next')).ToBe(False);
  RunApp('build/app', '7');
  Expect<Integer>(FpMkfifo(FRoot + '/Greeting.Windows.pas', &600)).ToBe(0);
  Run := RunLwpt(['build'], FRoot, [FCache, 'FIXTURE_COMPILER=' + TestCompilerExecutable], 30000);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  if Pos('not a regular file', Run.Stdout + Run.Stderr) = 0 then
    Fail(Run.Stdout + Run.Stderr);
  RunApp('build/app', '7');
end;
{$ELSE}
begin
  { Windows has no Unix FIFOs. Exercise the same explicit program rule. }
  Put(FName + '.toml', PackageHeader + '[build]'#10
    + 'app = { source = "Greeting.Windows.pas", output = "build/app" }'#10);
  Put('Greeting.Windows.pas', Main);
  UnitSource('', 'Greeting', '', '5');
  Build('5');
end;
{$ENDIF}

procedure TVariants.SetupTests;
begin
  Test('build and test honor adjacent units and live edits', TestAdjacent);
  Test('project root does not shadow a selected unit', TestRoot);
  Test('frozen checks ordinary paths and offline install restores FPC paths', TestFrozenPaths);
  Test('FPC, build, test and deps agree on duplicate units and includes', TestSearchOrder);
  Test('workspace paths use ordinal order across platforms', TestWorkspaceOrder);
  Test('explicit paths override generated unit and include directories', TestExplicitPaths);
  Test('wildcard providers follow the native response order', TestWildcardOrder);
  Test('a deep install verifies its generated forwarding path', TestDeepInstall);
  Test('a moved checkout works with FPC alone and verifies its view', TestDependencies);
  Test('flags and nested response files resolve variants', TestSearchOptions);
  Test('active conditions and nested configuration paths', TestConditional);
  Test('wildcard unit paths and environment-expanded includes', TestDynamicPaths);
  Test('compiler probes and exact program inputs', TestProbeAndSpecialFile);
end;

begin
  TestRunnerProgram.AddSuite(TVariants.Create('target-qualified units'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

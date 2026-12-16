{ Exercise selection through a shipped CLI and a compiler-only checkout. }
program UnitVariants.E2E.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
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
    FRoot, FName, FCache: string;
    procedure Put(const APath, AText: string);
    procedure Package(const APath, AName: string);
    procedure UnitSource(const ABase, AUnit, ASuffix, AValue: string);
    procedure Succeed(const AArgs: array of string);
    procedure RunApp(const APath, AExpected: string);
    procedure Build(const AExpected: string);
  protected
    procedure BeforeEach; override;
  public
    procedure SetupTests; override;
    procedure TestAdjacent;
    procedure TestRoot;
    procedure TestDependencies;
    procedure TestSearchOptions;
    procedure TestProbeAndSpecialFile;
  end;

procedure TVariants.BeforeEach;
begin
  FName := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  FRoot := CreateScratchRoot('unit-view') + '/project';
  FCache := UpperCase(FName) + '_CACHE_DIR=' + ExtractFileDir(FRoot) + '/cache';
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
    + '[build]'#10'app = { source = "main.pas", output = "build/app" }'#10);
  Put('main.pas', 'program app; uses Greeting, localpkg, externalpkg, Priority; '
    + 'begin WriteLn(Greeting.Value, localpkg.Value, externalpkg.Value, Priority.Value); end.'#10);
  UnitSource('src/', 'Priority', '', '1');
  UnitSource('later/', 'Priority', '', '2');
  UnitSource('later/', 'Priority', '.' + Qualifier, '3');
  UnitSource('src/', 'Greeting', '', '0');
  UnitSource('src/', 'Greeting', '.' + Qualifier, '8');
  Package('packages/localpkg', 'localpkg');
  Package('vendor/externalpkg', 'externalpkg');
  Succeed(['install']);
  Succeed(['install', '--frozen']);
  Build('8771');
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
    '-FEobj', '-FUobj', '-onative', 'main.pas'], Output);
  if Code <> 0 then WriteLn(Output);
  Expect<Integer>(Code).ToBe(0);
  RunApp('obj/native', '8771');
  Succeed(['install', '--frozen']);
  Source := Generation + '/greeting.pas';
  Expect<Integer>(Pos(ExtractFileDir(FRoot), ReadBinaryFile(Source))).ToBe(0);
  WriteTextFile(Source, 'unit Greeting; interface implementation end.'#10);
  Run := RunLwpt(['install', '--frozen'], FRoot, [FCache]);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('changed generated unit', Run.Stderr + Run.Stdout) > 0).ToBe(True);
  RecursiveDelete(Generation);
  Succeed(['install', '--offline']);
  Succeed(['install', '--frozen']);
  Build('8771');
end;

procedure TVariants.TestSearchOptions;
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
  Put('paths.cfg', '-Fuextra'#10'-Imore'#10);
  Build('365');
end;

procedure TVariants.TestProbeAndSpecialFile;
{$IFDEF UNIX}
var
  Run: TLwptResult;
begin
  Put(FName + '.toml', PackageHeader + '[compiler]'#10'default = "wrapped"'#10
    + '[compiler.profiles.wrapped]'#10'driver = "fpc"'#10'command = "sh"'#10
    + 'args = ["scripts/compiler.sh"]'#10
    + '[build]'#10'app = { source = "main.pas", output = "build/app" }'#10);
  Put('main.pas', Main);
  UnitSource('', 'Greeting', '', '0');
  UnitSource('', 'Greeting', '.Unix', '1');
  Put('scripts/compiler.sh', 'set -e'#10
    + 'case " $* " in *"-iV"*)'#10
    + '  if [ ! -f seen ]; then touch seen; elif [ -f next ]; then '
    + 'mv next Greeting.' + Qualifier + '.pas; fi;; esac'#10
    + 'exec "${LWPT_FPC:-${FPC:-fpc}}" "$@"'#10);
  Put('next', 'unit Greeting; interface const Value = 7; implementation end.'#10);
  Run := RunLwpt(['build', '--verbose'], FRoot, [FCache]);
  if Run.ExitCode <> 0 then Fail(Run.Stdout + Run.Stderr);
  Expect<Boolean>(FileExists(FRoot + '/next')).ToBe(False);
  RunApp('build/app', '7');
  Expect<Integer>(FpMkfifo(FRoot + '/Greeting.Windows.pas', &600)).ToBe(0);
  Run := RunLwpt(['build'], FRoot, [FCache], 30000);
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
  Test('a moved checkout works with FPC alone and verifies its view', TestDependencies);
  Test('flags and nested response files resolve variants', TestSearchOptions);
  Test('compiler probes and exact program inputs', TestProbeAndSpecialFile);
end;

begin
  TestRunnerProgram.AddSuite(TVariants.Create('target-qualified units'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

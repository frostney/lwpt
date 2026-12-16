{ Exercise selection through a shipped CLI and a compiler-only checkout. }
program UnitVariants.E2E.Test;

{$mode delphi}{$H+}

uses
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
  Path: string;
  Run: TLwptResult;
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
  Succeed(['install']);
  Build('7');
  Build('7');
  Succeed(['test', 'src/Value.Test.pas']);
  Put('src/value.inc', '4'#10);
  Build('4');
  Run := RunLwpt(['test', 'src/Value.Test.pas'], FRoot, [FCache]);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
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
  Expect<string>(ReadBinaryFile(FRoot + '/src/main.pas')).ToBe(Main);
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
  Put(FName + '.toml', PackageHeader + 'units = ["src"]'#10
    + '[workspaces]'#10'include = ["packages/*"]'#10
    + '[dependencies]'#10'externalpkg = "./vendor/externalpkg"'#10
    + '[build]'#10'app = { source = "main.pas", output = "build/app" }'#10);
  Put('main.pas', 'program app; uses Greeting, localpkg, externalpkg; '
    + 'begin WriteLn(Greeting.Value, localpkg.Value, externalpkg.Value); end.'#10);
  UnitSource('src/', 'Greeting', '', '0');
  UnitSource('src/', 'Greeting', '.' + Qualifier, '8');
  Package('packages/localpkg', 'localpkg');
  Package('vendor/externalpkg', 'externalpkg');
  Succeed(['install']);
  Succeed(['install', '--frozen']);
  Build('877');
  Target := FRoot + '-moved';
  Expect<Boolean>(RenameFile(FRoot, Target)).ToBe(True);
  FRoot := Target;
  Cfg := Trim(ReadBinaryFile(FRoot + '/' + FName + '.cfg'));
  Expect<Integer>(Pos(ExtractFileDir(FRoot), Cfg)).ToBe(0);
  LineStart := Pos('-Fu.' + FName + '/variants/', Cfg);
  Expect<Boolean>(LineStart > 0).ToBe(True);
  Generation := FRoot + '/' + Copy(Cfg, LineStart + 3, MaxInt);
  ForceDirectories(FRoot + '/obj');
  Code := RunChildCommand(FRoot, 'fpc', ['@' + FName + '.cfg',
    '-FEobj', '-FUobj', '-onative', 'main.pas'], Output);
  if Code <> 0 then WriteLn(Output);
  Expect<Integer>(Code).ToBe(0);
  RunApp('obj/native', '877');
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
  Build('877');
end;

procedure TVariants.SetupTests;
begin
  Test('build and test honor adjacent units and live edits', TestAdjacent);
  Test('project root does not shadow a selected unit', TestRoot);
  Test('a moved checkout works with FPC alone and verifies its view', TestDependencies);
end;

begin
  TestRunnerProgram.AddSuite(TVariants.Create('target-qualified units'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

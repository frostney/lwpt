{ Install the same library as a workspace member and as a dependency.
  Compile both programs using only the generated response file. }
program Development.E2E.Test;

{$mode delphi}{$H+}

uses
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch;

type
  TLWPTDevelopment = class(TTestSuite)
  private
    FRoot, FTool: string;
    procedure MakePackage(const APath, AName, ADeps: string);
    procedure BuildAndRun(const ADirectory, AUnits: string);
    procedure CheckRestore(const ADirectory, ARemove: string);
    procedure Install(const ADirectory: string);
  public
    procedure SetupTests; override;
    procedure TestAuthorAndConsumer;
  end;

procedure TLWPTDevelopment.MakePackage(const APath, AName, ADeps: string);
begin
  WriteTextFile(FRoot + '/' + APath + '/source/' + AName + '.pas',
    'unit ' + AName + '; interface implementation end.'#10);
  WriteTextFile(FRoot + '/' + APath + '/' + FTool + '.toml',
    '[package]'#10'name = "' + AName + '"'#10'version = "1.0.0"'#10
    + 'units = ["source"]'#10 + ADeps);
end;

procedure TLWPTDevelopment.BuildAndRun(const ADirectory, AUnits: string);
var
  Output: string;
begin
  WriteTextFile(ADirectory + '/main.pas', 'program demo; uses ' + AUnits
    + '; begin WriteLn(''works''); end.'#10);
  ForceDirectories(ADirectory + '/bin');
  Expect<Integer>(RunChildCommand(ADirectory, TestCompilerExecutable,
    ['@' + FTool + '.cfg', '-B', '-FUbin', '-FEbin', 'main.pas'], Output)).ToBe(0);
  Expect<Integer>(RunChildCommand(ADirectory,
    ExpectedExe(ADirectory + '/bin/main'), [], Output)).ToBe(0);
  Expect<string>(Trim(Output)).ToBe('works');
end;

procedure TLWPTDevelopment.Install(const ADirectory: string);
var
  Run: TLwptResult;
begin
  Run := RunLwpt(['install'], ADirectory);
  if Run.ExitCode <> 0 then WriteLn(Run.Stdout, Run.Stderr);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Run := RunLwpt(['install', '--frozen'], ADirectory);
  if Run.ExitCode <> 0 then WriteLn(Run.Stdout, Run.Stderr);
  Expect<Integer>(Run.ExitCode).ToBe(0);
end;

procedure TLWPTDevelopment.CheckRestore(const ADirectory, ARemove: string);
var
  Run: TLwptResult;
  Base, Lock, Config, Module: string;
begin
  Base := ADirectory + '/' + FTool;
  Lock := ReadBinaryFile(Base + '.lock');
  Config := ReadBinaryFile(Base + '.cfg');
  Module := ADirectory + '/.' + FTool + '/modules/' + ARemove;
  Expect<Boolean>(DirectoryExists(Module)).ToBe(True);
  RecursiveDelete(Module);
  Run := RunLwpt(['install', '--frozen'], ADirectory);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(DirectoryExists(Module)).ToBe(False);
  Run := RunLwpt(['install', '--offline'], ADirectory);
  if Run.ExitCode <> 0 then WriteLn(Run.Stdout, Run.Stderr);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Run := RunLwpt(['install', '--frozen'], ADirectory);
  if Run.ExitCode <> 0 then WriteLn(Run.Stdout, Run.Stderr);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Expect<string>(ReadBinaryFile(Base + '.lock')).ToBe(Lock);
  Expect<string>(ReadBinaryFile(Base + '.cfg')).ToBe(Config);
  Expect<Boolean>(DirectoryExists(Module)).ToBe(True);
end;

procedure TLWPTDevelopment.TestAuthorAndConsumer;
var
  Author, Consumer, Modules: string;
begin
  FRoot := CreateScratchRoot('devdeps');
  FTool := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  MakePackage('author', 'author', '[dev-dependencies]'#10
    + 'checktool = "../pool/checktool"'#10
    + '[workspaces]'#10'include = ["packages/*"]'#10);
  MakePackage('pool/checktool', 'checktool', '');
  MakePackage('pool/helper', 'helper', '');
  MakePackage('pool/runtime', 'runtime', '');
  MakePackage('pool/membertool', 'membertool',
    '[dependencies]'#10'helper = "../pool/helper"'#10
    + '[dev-dependencies]'#10'mustskip = "../absent"'#10);
  MakePackage('author/packages/kit', 'kit',
    '[dependencies]'#10'runtime = "../pool/runtime"'#10
    + '[dev-dependencies]'#10'membertool = "../pool/membertool"'#10);
  Author := FRoot + '/author';
  Install(Author);
  BuildAndRun(Author, 'kit, runtime, membertool, helper, checktool');
  CheckRestore(Author, 'membertool');
  BuildAndRun(Author, 'kit, runtime, membertool, helper, checktool');

  { The workspace may install just source files. Discovery still owns
    its graph and the unit roots used by the generated configuration. }
  MakePackage('author', 'author', '[dependencies]'#10
    + 'kit = { source = "./packages/kit", include = ["source/**"] }'#10
    + '[workspaces]'#10'include = ["packages/*"]'#10);
  Install(Author);
  Expect<Boolean>(FileExists(Author + '/.' + FTool + '/modules/kit/'
    + FTool + '.toml')).ToBe(False);
  CheckRestore(Author, 'membertool');
  BuildAndRun(Author, 'kit, runtime, membertool, helper');

  MakePackage('consumer', 'consumer', '[dependencies]'#10
    + 'kit = "../author/packages/kit"'#10);
  Consumer := FRoot + '/consumer';
  Install(Consumer);
  BuildAndRun(Consumer, 'kit, runtime');
  CheckRestore(Consumer, 'runtime');
  Modules := Consumer + '/.' + FTool + '/modules/';
  Expect<Boolean>(DirectoryExists(Modules + 'membertool')).ToBe(False);
  Expect<Boolean>(DirectoryExists(Modules + 'helper')).ToBe(False);
  Expect<Boolean>(DirectoryExists(Modules + 'checktool')).ToBe(False);
  BuildAndRun(Consumer, 'kit, runtime');
end;

procedure TLWPTDevelopment.SetupTests;
begin
  Test('only the author installs the library development tools', TestAuthorAndConsumer);
end;

begin
  TestRunnerProgram.AddSuite(TLWPTDevelopment.Create('development dependencies'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

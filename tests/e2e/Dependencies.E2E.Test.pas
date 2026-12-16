{ Ask the shipped CLI for the readers of a project, without a compiler. }
program Dependencies.E2E.Test;

{$mode delphi}{$H+}

uses
  SysUtils,

  fpjson,
  jsonparser,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.Scratch;

type
  TDependencies = class(TTestSuite)
  private
    FRoot, FTool: string;
    procedure Put(const APath, AText: string);
    function Invoke(const AArgs: array of string): TLwptResult;
    function Query(const AArgs: array of string): string;
    procedure Reject(const AArgs: array of string);
  protected
    procedure BeforeEach; override;
  public
    procedure SetupTests; override;
    procedure TestClosure;
    procedure TestLookup;
    procedure TestGuards;
    procedure TestSelection;
    procedure TestRefusals;
    procedure TestStandalone;
    procedure TestPartial;
  end;

const
  PackageHeader = '[package]'#10'name = "demo"'#10'version = "1.0.0"'#10
    + 'units = ["src"]'#10;
  BuildHeader = '[build]'#10'app = "main.pas"'#10;

procedure TDependencies.Put(const APath, AText: string);
begin
  WriteTextFile(FRoot + '/' + APath, AText);
end;

procedure TDependencies.BeforeEach;
begin
  FTool := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  FRoot := CreateScratchRoot('dependencies') + '/project';
  Put(FTool + '.toml', PackageHeader + BuildHeader);
  ForceDirectories(FRoot + '/src');
end;

function TDependencies.Invoke(const AArgs: array of string): TLwptResult;
begin
  Result := RunLwpt(AArgs, FRoot, [UpperCase(FTool) + '_FPC=absent-compiler',
    UpperCase(FTool) + '_CACHE_DIR=' + FRoot + '/cache']);
  Expect<Boolean>(DirectoryExists(FRoot + '/build')).ToBe(False);
  Expect<Boolean>(DirectoryExists(FRoot + '/.' + FTool)).ToBe(False);
  Expect<Boolean>(DirectoryExists(FRoot + '/cache')).ToBe(False);
end;

function TDependencies.Query(const AArgs: array of string): string;
var
  Run: TLwptResult;
begin
  Run := Invoke(AArgs);
  if Run.ExitCode <> 0 then Fail(Run.Stderr);
  Result := Trim(Run.Stdout);
end;

procedure TDependencies.Reject(const AArgs: array of string);
var
  Run: TLwptResult;
begin
  Run := Invoke(AArgs);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<string>(Run.Stdout).ToBe('');
  Expect<Boolean>(Trim(Run.Stderr) <> '').ToBe(True);
end;

procedure TDependencies.TestClosure;
var
  Text: string;
  Doc: TJSONData;
begin
  Put('main.pas', 'program Demo; uses App.One, HelperOne in ''vendor/HelperOne.pas'', SysUtils;'
    + ' begin end.');
  Put('src/App.One.pas', 'unit App.One; interface uses Second; '#10
    + 'implementation {$I nested/A.inc} end.');
  Put('src/Second.pp', 'unit Second; interface implementation uses App.One; end.');
  Put('src/nested/A.inc', '(*$include B*)');
  Put('src/nested/B.inc', '{$include A.inc}');
  Put('vendor/HelperOne.pas', 'unit HelperOne; interface implementation end.');
  Put('src/HelperOne.pas', 'unit HelperOne; interface implementation end.');
  Text := Query(['deps', '--json', 'APP']);
  Expect<string>(Query(['deps', 'app', '--json'])).ToBe(Text);
  Doc := GetJSON(Text);
  try
    Expect<string>(Doc.GetPath('schema').AsString).ToBe(FTool + '.deps');
    Expect<Integer>(Doc.GetPath('version').AsInteger).ToBe(1);
    Expect<Integer>(Doc.GetPath('targets[0].files').Count).ToBe(6);
    Expect<string>(Doc.GetPath('targets[0].references[0].path').AsString)
      .ToBe('src/App.One.pas');
    Expect<string>(Doc.GetPath('targets[0].references[1].path').AsString)
      .ToBe('vendor/HelperOne.pas');
    Expect<Boolean>(Doc.GetPath('targets[0].references[2].path').IsNull).ToBe(True);
    Expect<string>(Doc.GetPath('targets[0].references[2].name').AsString)
      .ToBe('SysUtils');
    Expect<Integer>(Doc.GetPath('targets[0].references[4].line').AsInteger).ToBe(2);
  finally
    Doc.Free;
  end;
  Expect<Boolean>(Pos('src/nested/B.inc', Text) > 0).ToBe(True);
  Expect<Integer>(Pos('src/HelperOne.pas', Text)).ToBe(0);
end;

procedure TDependencies.TestLookup;
var
  Text: string;
begin
  Put(FTool + '.toml', PackageHeader + '[build]'#10
    + 'app = { source = "main.pas", flags = ["-Fuearly", "-Fifirst"], '
    + 'target = { os = "darwin", architecture = "aarch64" } }');
  Put('main.pas', 'program Demo; uses Pick, Target; {$I value.inc} begin end.');
  Put(FTool + '.cfg', '#INCLUDE vendor.cfg');
  Put('vendor.cfg', '-Fu../vendor'#10'-Fi../vendor');
  Put('../vendor/Pick.pp', 'unit Pick; interface implementation end.');
  Put('../vendor/value.inc', 'const N=6;');
  Put('src/Target.pas', 'unit Target; interface implementation end.');
  Put('src/Target.Unix.pas', 'unit Target; interface implementation end.');
  Put('src/Target.Darwin.pas', 'unit Target; interface implementation end.');
  Put('first/value.inc', 'const N=7;');
  Text := Query(['deps', 'app', '--json']);
  Expect<Boolean>(Pos('"vendor.cfg"', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('"../vendor/Pick.pp"', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('"early"', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('"first/value.inc"', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('"src/Target.Darwin.pas"', Text) > 0).ToBe(True);
  Expect<Integer>(Pos('Target.Unix.pas', Text)).ToBe(0);
  Put('early/Pick.pas', 'unit Pick; interface implementation end.');
  Text := Query(['deps', 'app']);
  Expect<Boolean>(Pos('early/Pick.pas', Text) > 0).ToBe(True);
  Expect<Integer>(Pos('../vendor/Pick.pp', Text)).ToBe(0);
end;

procedure TDependencies.TestGuards;
var
  Text: string;
begin
  Put('main.pas', 'program Demo; uses {$ifdef Extra}One{$else}Two{$endif};'
    + ' {$I missed.inc} begin end.');
  Put('src/One.pas', 'unit One; interface implementation end.');
  Put('src/Two.pas', 'unit Two; interface implementation end.');
  Text := Query(['deps', 'app', '--json']);
  Expect<Boolean>(Pos('One.pas', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('Two.pas', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('unresolved include', Text) > 0).ToBe(True);
  Text := Query(['deps', '--define', 'EXTRA', 'app', '--define', 'Another']);
  Expect<Boolean>(Pos('One.pas', Text) > 0).ToBe(True);
  Expect<Integer>(Pos('Two.pas', Text)).ToBe(0);
end;

procedure TDependencies.TestSelection;
var
  Doc: TJSONData;
begin
  Put(FTool + '.toml', PackageHeader + '[build]'#10
    + 'tool = "gen.pas"'#10'app = { source = "main.pas", depends = ["tool"] }'#10
    + '[prebuild]'#10'write = "no-such-tool"'#10'[pretest]'#10'run = "no-such-tool"');
  Put('gen.pas', 'program Gen; begin end.');
  Put('main.pas', 'program Demo; begin end.');
  Put('src/Example.Test.pas', 'program Check; uses Support; begin end.');
  Put('tests/support/Support.pas', 'unit Support; interface implementation end.');
  Put('side.dpr', 'program Side; begin end.');
  Doc := GetJSON(Query(['deps', 'app', 'src/*.Test.pas', 'src/Example.Test.pas',
    'side.dpr', '--json']));
  try
    Expect<Integer>(Doc.GetPath('targets').Count).ToBe(4);
    Expect<string>(Doc.GetPath('targets[0].name').AsString).ToBe('tool');
    Expect<string>(Doc.GetPath('targets[1].depends[0]').AsString).ToBe('tool');
    Expect<string>(Doc.GetPath('targets[2].kind').AsString).ToBe('test');
    Expect<string>(Doc.GetPath('targets[2].references[0].path').AsString)
      .ToBe('tests/support/Support.pas');
    Expect<string>(Doc.GetPath('targets[3].kind').AsString).ToBe('file');
  finally
    Doc.Free;
  end;
end;

procedure TDependencies.TestRefusals;
begin
  Put('main.pas', 'program Demo; begin end.');
  Reject(['deps', '--json']);
  Reject(['deps', 'app', 'absent.pas', '--json']);
  Reject(['deps', 'app', 'missing', '--json']);
  Reject(['deps', 'app', '--define', 'bogus-name']);
  Expect<Integer>(Invoke(['deps', 'app', '--silent']).ExitCode).ToBe(0);
  Reject(['deps', 'app', '--json', '--jobs', '2']);
end;

procedure TDependencies.TestStandalone;
var
  Text: string;
begin
  Expect<Boolean>(DeleteFile(FRoot + '/' + FTool + '.toml')).ToBe(True);
  Put('local.lpr', 'program Demo; uses LocalUnit; begin end.');
  Put('LocalUnit.pas', 'unit LocalUnit; interface implementation end.');
  Text := Query(['deps', 'local.lpr', '--json']);
  Expect<Boolean>(Pos('LocalUnit.pas', Text) > 0).ToBe(True);
end;

procedure TDependencies.TestPartial;
var
  Text: string;
begin
  Put('main.pas', 'program Demo; uses Example; begin end.');
  Put('src/Example.pas', 'unit Example; interface implementation end.');
  Put('src/Example.ppu', 'placeholder');
  Text := Query(['deps', 'app', '--json']);
  Expect<Boolean>(Pos('precompiled unit', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('src/Example.ppu', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('src/Example.pas', Text) > 0).ToBe(True);
  Put(FTool + '.toml', PackageHeader + '[compiler]'#10'default = "tool"'#10
    + '[compiler.profiles.tool]'#10'driver = "custom"'#10
    + 'command = "missing-compiler"'#10 + BuildHeader);
  Text := Query(['deps', 'app', '--json']);
  Expect<Boolean>(Pos('search order is not described', Text) > 0).ToBe(True);
end;

procedure TDependencies.SetupTests;
begin
  Test('trace both clauses, explicit files, nested includes and cycles', TestClosure);
  Test('explain configured directories, shadowing and target selection', TestLookup);
  Test('union alternatives and preserve unresolved names', TestGuards);
  Test('inspect prerequisites, overlapping tests and files without hooks', TestSelection);
  Test('refuse invalid requests before emitting any JSON', TestRefusals);
  Test('allow a local entry without a manifest', TestStandalone);
  Test('report precompiled units and opaque drivers as uncertain', TestPartial);
end;

begin
  TestRunnerProgram.AddSuite(TDependencies.Create('dependency queries'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

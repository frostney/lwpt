{ Ask the shipped CLI for the readers of a project, without a compiler. }
program Dependencies.E2E.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF MSWINDOWS}
  Windows,
  {$ELSE}
  BaseUnix,
  {$ENDIF}
  SysUtils,

  fpjson,
  jsonparser,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch;

type
  TLWPTDependencyTests = class(TTestSuite)
  private
    FRoot, FTool: string;
    procedure Put(const APath, AText: string);
    function Invoke(const AArgs: array of string): TLwptResult;
    function Query(const AArgs: array of string): string;
    procedure Reject(const AArgs: array of string);
    procedure CheckExecutable(const AExpected: string);
  protected
    procedure BeforeEach; override;
  public
    procedure SetupTests; override;
    procedure TestClosure;
    procedure TestRepeatedImports;
    procedure TestLookup;
    procedure TestGuards;
    procedure TestSelection;
    procedure TestRefusals;
    procedure TestStandalone;
    procedure TestPartial;
    procedure TestCompiler;
    procedure TestStagedIncludes;
    procedure TestForwardingOrder;
    procedure TestCompilerSeparators;
    procedure TestOpenClause;
    procedure TestPaths;
    procedure TestConfiguration;
  end;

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
  PackageHeader = '[package]'#10'name = "demo"'#10'version = "1.0.0"'#10
    + 'units = ["src"]'#10;
  BuildHeader = '[build]'#10'app = "main.pas"'#10;

procedure TLWPTDependencyTests.Put(const APath, AText: string);
begin
  WriteTextFile(FRoot + '/' + APath, AText);
end;

procedure TLWPTDependencyTests.BeforeEach;
begin
  FTool := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  FRoot := CreateScratchRoot('dependencies') + '/project';
  Put(FTool + '.toml', PackageHeader + BuildHeader);
  ForceDirectories(FRoot + '/src');
end;

function TLWPTDependencyTests.Invoke(const AArgs: array of string): TLwptResult;
begin
  Result := RunLwpt(AArgs, FRoot, [UpperCase(FTool) + '_FPC=absent-compiler',
    'FPC_TARGET_OS=', 'FPC_TARGET_CPU=',
    UpperCase(FTool) + '_CACHE_DIR=' + FRoot + '/cache']);
  Expect<Boolean>(DirectoryExists(FRoot + '/build')).ToBe(False);
  Expect<Boolean>(DirectoryExists(FRoot + '/.' + FTool)).ToBe(False);
  Expect<Boolean>(DirectoryExists(FRoot + '/cache')).ToBe(False);
end;

function TLWPTDependencyTests.Query(const AArgs: array of string): string;
var
  Run: TLwptResult;
begin
  Run := Invoke(AArgs);
  if Run.ExitCode <> 0 then Fail(Run.Stderr);
  Result := Trim(Run.Stdout);
end;

procedure TLWPTDependencyTests.Reject(const AArgs: array of string);
var
  Run: TLwptResult;
begin
  Run := Invoke(AArgs);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<string>(Run.Stdout).ToBe('');
  Expect<Boolean>(Trim(Run.Stderr) <> '').ToBe(True);
end;

procedure TLWPTDependencyTests.TestRepeatedImports;
var
  Doc: TJSONData;
  Text: string;
begin
  Put('main.pas', 'program Demo; uses First, Second, Third; begin end.');
  Put('src/First.pas', 'unit First; interface uses Helper; implementation {$I Value.inc} end.');
  Put('src/Second.pas', 'unit Second; interface uses Helper in ''vendor/Helper.pas''; implementation end.');
  Put('src/Third.pas', 'unit Third; interface'#10'uses Helper; implementation end.');
  Put('src/Helper.pas', 'unit Helper; interface implementation end.');
  Put('vendor/Helper.pas', 'unit Helper; interface implementation end.');
  Put('src/Value.inc', '');
  Doc := GetJSON(Query(['deps', '--json', 'app']));
  try
    Expect<string>(Doc.GetPath('targets[0].references[3].path').AsString).ToBe('src/Helper.pas');
    Expect<string>(Doc.GetPath('targets[0].references[4].path').AsString).ToBe('src/Value.inc');
    Expect<string>(Doc.GetPath('targets[0].references[5].path').AsString).ToBe('vendor/Helper.pas');
    Expect<string>(Doc.GetPath('targets[0].references[6].from').AsString).ToBe('src/Third.pas');
    Expect<Integer>(Doc.GetPath('targets[0].references[6].line').AsInteger).ToBe(2);
    Expect<string>(Doc.GetPath('targets[0].references[6].path').AsString).ToBe('src/Helper.pas');
  finally
    Doc.Free;
  end;
  Put('src/First.pas', 'unit First; interface uses Legacy; implementation end.');
  Put('src/Third.pas', 'unit Third; interface uses Legacy; implementation end.');
  Put('src/Legacy.p', 'unit Legacy; interface implementation end.');
  Text := Query(['deps', '--json', 'app']);
  Expect<Boolean>(Pos('src/First.pas: mode-specific .p unit', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('src/Third.pas: mode-specific .p unit', Text) > 0).ToBe(True);
  Put('src/Legacy.' + Qualifier + '.p', 'unit Legacy; interface implementation end.');
  Text := Query(['deps', '--json', 'app']);
  Expect<Boolean>(Pos('src/Legacy.' + Qualifier + '.p', Text) > 0).ToBe(True);
  Expect<Integer>(Pos('mode-specific .p unit', Text)).ToBe(0);
end;

procedure TLWPTDependencyTests.TestClosure;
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

  Put('src/App.One.pas', 'unit App.One; interface implementation {$I NESTED/VALUE.INC extra} end.');
  Put('src/nested/value.inc', '');
  Text := Query(['deps', '--json', 'app']);
  Expect<Boolean>(Pos('src/nested/value.inc', LowerCase(Text)) > 0).ToBe(True);
  Expect<Integer>(Pos('unresolved include', Text)).ToBe(0);
end;

procedure TLWPTDependencyTests.TestLookup;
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
  Expect<Integer>(Pos('assumed host target', Text)).ToBe(0);
  Expect<Boolean>(Pos('early/Pick.pas', Text) > 0).ToBe(True);
  Expect<Integer>(Pos('../vendor/Pick.pp', Text)).ToBe(0);
end;

procedure TLWPTDependencyTests.TestGuards;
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

procedure TLWPTDependencyTests.TestSelection;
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

procedure TLWPTDependencyTests.TestRefusals;
begin
  Put('main.pas', 'program Demo; begin end.');
  Reject(['deps', '--json']);
  Reject(['deps', 'app', 'absent.pas', '--json']);
  Reject(['deps', 'app', 'missing', '--json']);
  Reject(['deps', 'app', '--define', 'bogus-name']);
  Expect<Integer>(Invoke(['deps', 'app', '--silent']).ExitCode).ToBe(0);
  Reject(['deps', 'app', '--json', '--jobs', '2']);
end;

procedure TLWPTDependencyTests.TestStandalone;
var
  Text: string;
begin
  Expect<Boolean>(SysUtils.DeleteFile(FRoot + '/' + FTool + '.toml')).ToBe(True);
  Put('local.lpr', 'program Demo; uses LocalUnit; begin end.');
  Put('LocalUnit.pas', 'unit LocalUnit; interface implementation end.');
  Text := Query(['deps', 'local.lpr']);
  Expect<Boolean>(Pos('assumed host target', Text) > 0).ToBe(True);
  Text := Query(['deps', 'local.lpr', '--json']);
  Expect<Boolean>(Pos('LocalUnit.pas', Text) > 0).ToBe(True);
end;

procedure TLWPTDependencyTests.TestPartial;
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

procedure TLWPTDependencyTests.TestCompiler;
var
  Doc, Searched: TJSONData;
  Text: string;
begin
  Put(FTool + '.toml', PackageHeader + '[build]'#10
    + 'app = { source = "main.pas", output = "build/app", '
    + 'flags = ["-Mdelphi", "-dALT", "-Fuearly", "-Fipreferred"] }'#10);
  Put(FTool + '.cfg', '#INCLUDE nested.cfg'#10);
  Put('nested.cfg', '-Fuvendor'#10'-Fivendor'#10);
  Put('main.pas', 'program Demo; uses A {$ifdef ALT}in ''alt/A.pas''{$endif}, B, '
    + 'Greeting; {$I value.inc} begin writeln(VA, VB, VG, VI) end.');
  Put('alt/A.pas', 'unit A; interface const VA = ''1''; implementation end.');
  Put('src/A.pas', 'unit A; interface const VA = ''0''; implementation end.');
  Put('early/B.pas', 'unit B; interface const VB = ''2''; implementation end.');
  Put('vendor/B.pas', 'unit B; interface const VB = ''0''; implementation end.');
  Put('src/Greeting.pas', 'unit Greeting; interface const VG = ''0''; implementation end.');
  Put('src/Greeting.' + Qualifier + '.pas',
    'unit Greeting; interface const VG = ''3''; implementation end.');
  Put('preferred/value.inc', 'const VI = ''4'';');
  Put('vendor/value.inc', 'const VI = ''0'';');
  Text := Query(['deps', 'app', '--json']);
  Expect<Boolean>(Pos('"src/A.pas"', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('"alt/A.pas"', Text) > 0).ToBe(True);
  Doc := GetJSON(Query(['deps', 'app', '--define', 'ALT', '--json']));
  try
    Expect<string>(Doc.GetPath('targets[0].references[0].path').AsString).ToBe('alt/A.pas');
    Expect<string>(Doc.GetPath('targets[0].references[1].path').AsString).ToBe('early/B.pas');
    Expect<string>(Doc.GetPath('targets[0].references[1].searched[0]').AsString).ToBe('.');
    Expect<string>(Doc.GetPath('targets[0].references[1].searched[1]').AsString).ToBe('src');
    Searched := Doc.GetPath('targets[0].references[1].searched');
    Expect<Boolean>(Searched.Count >= 3).ToBe(True);
    Expect<string>(Searched.Items[Searched.Count - 1].AsString).ToBe('early');
    Expect<string>(Doc.GetPath('targets[0].references[2].path').AsString)
      .ToBe('src/Greeting.' + Qualifier + '.pas');
    Expect<string>(Doc.GetPath('targets[0].references[3].path').AsString)
      .ToBe('preferred/value.inc');
    Expect<Integer>(Doc.GetPath('targets[0].files').Count).ToBe(5);
  finally
    Doc.Free;
  end;
  CheckExecutable('1234');
end;

procedure TLWPTDependencyTests.CheckExecutable(const AExpected: string);
var
  Run: TLwptResult;
  Text: string;
begin
  { Each winner contributes a distinct digit. A competing file contributes zero. }
  Run := RunLwpt(['build', 'app', '--no-cache'], FRoot,
    [UpperCase(FTool) + '_CACHE_DIR=' + FRoot + '/cache']);
  if Run.ExitCode <> 0 then Fail(Run.Stdout + Run.Stderr);
  Expect<Integer>(RunChildCommand(FRoot, ExpectedExe(FRoot + '/build/app'), [], Text)).ToBe(0);
  Expect<string>(Trim(Text)).ToBe(AExpected);
end;

procedure TLWPTDependencyTests.TestStagedIncludes;
var
  Text: string;
begin
  Put(FTool + '.toml', '[package]'#10'name = "demo"'#10'version = "1.0.0"'#10
    + 'units = ["lib"]'#10'[build]'#10
    + 'app = { source = "src/main.pas", output = "build/app", flags = ["-Filate"] }'#10);
  Put('src/main.pas', 'program Demo; uses Greeting, Other; begin writeln(VG, VI) end.');
  Put('src/Greeting.pas', 'unit Greeting; interface const VG = 0; implementation end.');
  Put('src/Greeting.' + Qualifier + '.pas',
    'unit Greeting; interface const VG = 1; implementation end.');
  Put('lib/Other.pas', 'unit Other; interface {$I value.inc} implementation end.');
  Put('src/value.inc', 'const VI = 2;');
  Put('late/value.inc', 'const VI = 0;');
  Text := Query(['deps', 'app', '--json']);
  Expect<Boolean>(Pos('"src/value.inc"', Text) > 0).ToBe(True);
  Expect<Integer>(Pos('"late/value.inc"', Text)).ToBe(0);
  CheckExecutable('12');
end;

procedure TLWPTDependencyTests.TestForwardingOrder;
var
  Run: TLwptResult;
begin
  Put(FTool + '.toml', PackageHeader + '[build]'#10
    + 'app = { source = "main.pas", output = "build/app" }'#10);
  Put('main.pas', 'program Demo; uses Greeting, Clock; {$I value.inc} '
    + 'begin writeln(VG, VC, VI) end.');
  Put(FTool + '.cfg', '-Fufirst'#10'-Fifirst'#10'-Fusecond'#10'-Fisecond'#10
    + '-Fu.' + FTool + '/variants/installed'#10);
  ForceDirectories(FRoot + '/.' + FTool + '/variants/installed');
  Put('first/Greeting.pas', 'unit Greeting; interface const VG = 0; implementation end.');
  Put('second/Greeting.pas', 'unit Greeting; interface const VG = 0; implementation end.');
  Put('second/Greeting.' + Qualifier + '.pas',
    'unit Greeting; interface const VG = 4; implementation end.');
  Put('first/Clock.pas', 'unit Clock; interface const VC = 0; implementation end.');
  Put('second/Clock.pas', 'unit Clock; interface const VC = 5; implementation end.');
  Put('first/value.inc', 'const VI = 0;');
  Put('second/value.inc', 'const VI = 6;');
  Run := RunLwpt(['deps', 'app', '--json'], FRoot);
  if Run.ExitCode <> 0 then Fail(Run.Stderr);
  Expect<Boolean>(Pos('"second/Greeting.' + Qualifier + '.pas"', Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('"second/Clock.pas"', Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('"second/value.inc"', Run.Stdout) > 0).ToBe(True);
  CheckExecutable('456');
end;

procedure TLWPTDependencyTests.TestCompilerSeparators;
var
  Text: string;
begin
  Put('main.pas', 'program P; uses Winner; {$I value.inc} begin end.');
  { FPC searches response-file options last to first. }
  Put(FTool + '.cfg', '-Fulate'#10'-Filate'#10'-Fusrc\early'#10'-Fisrc\early');
  Put('src/early/Winner.pas', 'unit Winner; interface implementation end.');
  Put('src/early/value.inc', 'const Digit = 9;');
  Put('late/Winner.pas', 'unit Winner; interface implementation end.');
  Put('late/value.inc', 'const Digit = 0;');
  Text := Query(['deps', 'app', '--json']);
  Expect<Boolean>(Pos('"src/early/Winner.pas"', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('"src/early/value.inc"', Text) > 0).ToBe(True);
  {$IFDEF UNIX}
  Put(FTool + '.toml', '[package]'#10'name = "demo"'#10'version = "1.0.0"'#10
    + 'units = [''src\early'']'#10 + BuildHeader);
  Put(FTool + '.cfg', '');
  Put('main.pas', 'program P; uses Clock; begin end.');
  Expect<Integer>(FpMkDir(PChar(FRoot + '/src\early'), &700)).ToBe(0);
  try
    Put('src\early/Clock.pas', 'unit Clock; interface implementation end.');
    Text := Query(['deps', 'app', '--json']);
    Expect<Boolean>(Pos('"name":"Clock","path":null', Text) > 0).ToBe(True);
    Expect<Integer>(Pos('src\\early', Text)).ToBe(0);
  finally
    FpUnlink(PChar(FRoot + '/src\early/Clock.pas'));
    FpRmDir(PChar(FRoot + '/src\early'));
  end;
  {$ENDIF}
end;

procedure TLWPTDependencyTests.TestOpenClause;
var
  Text: string;
  {$IFDEF UNIX}
  Doc: TJSONData;
  {$ENDIF}
begin
  Put('main.pas', 'program P; {$I start.inc} Clock; begin end.');
  Put('start.inc', 'uses ');
  Text := Query(['deps', 'app', '--json']);
  Expect<Boolean>(Pos('uses clause crosses a file boundary', Text) > 0).ToBe(True);
  {$IFDEF UNIX}
  Put('start.inc', '{$I alias/start.inc}');
  Expect<Integer>(FpSymlink('.', PChar(FRoot + '/alias'))).ToBe(0);
  try
    Text := Query(['deps', 'app', '--json']);
    Expect<Boolean>(Pos('filesystem alias cycle', Text) > 0).ToBe(True);
    Doc := GetJSON(Text);
    try
      Expect<Integer>(Doc.GetPath('targets[0].references').Count).ToBe(2);
    finally
      Doc.Free;
    end;
  finally
    FpUnlink(PChar(FRoot + '/alias'));
  end;
  {$ENDIF}
end;

procedure TLWPTDependencyTests.TestPaths;
var
  Text: string;
  {$IFDEF MSWINDOWS}
  WideName: UnicodeString;
  Handle: THandle;
  {$ENDIF}
begin
  {$IFDEF MSWINDOWS}
  WideName := UnicodeString(FRoot) + '\src\caf' + WideChar($00E9)
    + WideChar($732B) + '.Test.pas';
  Handle := CreateFileW(PWideChar(WideName), GENERIC_WRITE, 0, nil,
    CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, 0);
  if Handle = INVALID_HANDLE_VALUE then Fail('cannot create Unicode filename');
  CloseHandle(Handle);
  try
    Text := Query(['deps', 'src', '--json']);
    Expect<Boolean>(Pos('src/caf'#$C3#$A9#$E7#$8C#$AB'.Test.pas', Text) > 0).ToBe(True);
  finally
    DeleteFileW(PWideChar(WideName));
  end;
  {$ELSE}
  Put('main.pas', 'program Local; begin end.');
  if not DirectoryExists(FRoot + '/../Project') then
  begin
    Put('../Project/main.pas', 'program External; {$I external.inc} begin end.');
    Put('../Project/external.inc', '');
    Text := Query(['deps', '../Project/main.pas', '--json']);
    Expect<Boolean>(Pos('../Project/external.inc', Text) > 0).ToBe(True);
  end;
  Put('src/one/two.Test.pas', 'program Other; begin end.');
  Put('src/one\two.Test.pas', 'program Literal; {$I literal.inc} begin end.');
  try
    Put('src/literal.inc', '');
    Text := Query(['deps', 'src/one\two.Test.pas', '--json']);
    Expect<Boolean>(Pos('src/literal.inc', Text) > 0).ToBe(True);
    Expect<Integer>(Pos('src/one/two.Test.pas', Text)).ToBe(0);
  finally
    FpUnlink(PChar(FRoot + '/src/one\two.Test.pas'));
  end;
  {$ENDIF}
end;

procedure TLWPTDependencyTests.TestConfiguration;
{$IFDEF UNIX}
  procedure RejectInvalidTarget(const AVariable: string);
  var
    Run: TLwptResult;
  begin
    Run := RunLwpt(['deps', 'main.pas', '--json'], FRoot, [AVariable + '=bad'#$FF]);
    Expect<Integer>(Run.ExitCode).ToBe(1);
    Expect<string>(Run.Stdout).ToBe('');
    Expect<Boolean>(Pos('compiler target is not valid UTF-8', Run.Stderr) > 0).ToBe(True);
  end;
{$ENDIF}
var
  Text, Other: string;
begin
  Put('main.pas', 'program Main; begin end.');
  Put(FTool + '.cfg', '#INCLUDE nested.cfg'#10);
  Put('nested.cfg', '#IFDEF NEVER_DEFINED'#10'-FNUnknown'#10'#ENDIF'#10);
  Text := Query(['deps', 'app', '--json']);
  Expect<Integer>(Pos('namespace or alias', Text)).ToBe(0);
  Put('nested.cfg', '-FNUnits'#10);
  Text := Query(['deps', 'app', '--json']);
  Expect<Boolean>(Pos('namespace or alias', Text) > 0).ToBe(True);
  Other := UpperCase(FTool) + '.cfg';
  if not FileExists(FRoot + '/' + Other) then
  begin
    Put(FTool + '.cfg', '#INCLUDE ' + Other + #10);
    Put(Other, '-Fusrc'#10);
    Text := Query(['deps', 'app', '--json']);
    Expect<Boolean>(Pos('"' + Other + '"', Text) > 0).ToBe(True);
  end;
  {$IFDEF UNIX}
  RejectInvalidTarget('FPC_TARGET_OS');
  RejectInvalidTarget('FPC_TARGET_CPU');
  Put(FTool + '.cfg', '#IFDEF ' + #$FF + #10'#ENDIF'#10);
  Text := Query(['deps', 'app', '--json']);
  Expect<Integer>(Pos(#$FF, Text)).ToBe(0);
  Expect<Boolean>(Pos('conditional symbol', Text) > 0).ToBe(True);
  Expect<Integer>(FpMkFifo(PChar(FRoot + '/pipe.cfg'), &600)).ToBe(0);
  Put(FTool + '.cfg', '#IFDEF NEVER_DEFINED'#10'#INCLUDE pipe.cfg'#10'#ENDIF'#10);
  Text := Query(['deps', 'app', '--json']);
  Expect<Boolean>(Pos('"files"', Text) > 0).ToBe(True);
  Put(FTool + '.cfg', '#INCLUDE pipe.cfg'#10);
  Reject(['deps', 'app', '--json']);
  {$ENDIF}
end;

procedure TLWPTDependencyTests.SetupTests;
begin
  Test('restore the entry directory when staging transitive includes', TestStagedIncludes);
  Test('apply response order to installed families and ordinary paths', TestForwardingOrder);
  Test('read compiler path separators on every platform', TestCompilerSeparators);
  Test('flag open clauses and bound alias traversal', TestOpenClause);
  Test('compare the selected files and search order with a real FPC build', TestCompiler);
  Test('preserve native path identity and emit UTF-8', TestPaths);
  Test('check active configuration reads and resolution limits', TestConfiguration);
  Test('preserve every importer and distinguish explicit paths', TestRepeatedImports);
  Test('trace both clauses, explicit files, nested includes and cycles', TestClosure);
  Test('explain configured directories, shadowing and target selection', TestLookup);
  Test('union alternatives and preserve unresolved names', TestGuards);
  Test('inspect prerequisites, overlapping tests and files without hooks', TestSelection);
  Test('refuse invalid requests before emitting any JSON', TestRefusals);
  Test('allow a local entry without a manifest', TestStandalone);
  Test('report precompiled units and opaque drivers as uncertain', TestPartial);
end;

begin
  TestRunnerProgram.AddSuite(TLWPTDependencyTests.Create('dependency queries'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

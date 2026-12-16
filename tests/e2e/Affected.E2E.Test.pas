{ Explain impact without running the build or any tests in the project. }
program Affected.E2E.Test;

{$mode delphi}{$H+}

uses
  Process,
  SysUtils,

  fpjson,
  jsonparser,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch;

type
  TLWPTAffectedTests = class(TTestSuite)
  private
    FRoot, FTool: string;
    procedure RunGit(const AArguments: array of string);
    procedure Put(const APath, AText: string);
    function Invoke(const AArgs: array of string): TLwptResult;
    function Query(const AArgs: array of string): string;
    procedure Reject(const AArgs: array of string);
  protected
    procedure BeforeEach; override;
  public
    procedure SetupTests; override;
    procedure Closure;
    procedure Shadowing;
    procedure Inputs;
    procedure Missing;
    procedure Runtime;
    procedure Revisions;
    procedure NestedProject;
    procedure Errors;
    procedure Unbounded;
  end;

const
  PackageHeader = '[package]'#10'name = "demo"'#10'version = "1.0.0"'#10
    + 'units = ["src"]'#10;
  BuildHeader = '[build]'#10'app = { source = "main.pas", depends = ["tool"] }'#10
    + 'other = "other.pas"'#10'tool = "gen.pas"'#10;

procedure TLWPTAffectedTests.Put(const APath, AText: string);
begin
  WriteTextFile(FRoot + '/' + APath, AText);
end;

procedure TLWPTAffectedTests.BeforeEach;
begin
  FTool := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  FRoot := CreateScratchRoot('affected') + '/project';
  Put(FTool + '.toml', PackageHeader + BuildHeader);
  Put('main.pas', 'program Main; uses First, SysUtils; begin end.');
  Put('other.pas', 'program Other; begin end.');
  Put('gen.pas', 'program Tool; uses Second; begin end.');
  Put('src/First.pas', 'unit First; interface uses Third; implementation end.');
  Put('src/Third.pas', 'unit Third; interface implementation {$I sentinel} end.');
  Put('src/sentinel.inc', '');
  Put('src/Second.pas', 'unit Second; interface implementation end.');
end;

function TLWPTAffectedTests.Invoke(const AArgs: array of string): TLwptResult;
begin
  Result := RunLwpt(AArgs, FRoot, [UpperCase(FTool) + '_FPC=absent-compiler',
    UpperCase(FTool) + '_FPC_UNIT_PATHS=',
    UpperCase(FTool) + '_CACHE_DIR=' + FRoot + '/cache']);
  Expect<Boolean>(DirectoryExists(FRoot + '/build')).ToBe(False);
  Expect<Boolean>(DirectoryExists(FRoot + '/.' + FTool)).ToBe(False);
  Expect<Boolean>(DirectoryExists(FRoot + '/cache')).ToBe(False);
end;

function TLWPTAffectedTests.Query(const AArgs: array of string): string;
var
  Run: TLwptResult;
begin
  Run := Invoke(AArgs);
  if Run.ExitCode <> 0 then Fail(Run.Stderr);
  Result := Trim(Run.Stdout);
end;

procedure TLWPTAffectedTests.Reject(const AArgs: array of string);
var
  Run: TLwptResult;
begin
  Run := Invoke(AArgs);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<string>(Run.Stdout).ToBe('');
  Expect<Boolean>(Trim(Run.Stderr) <> '').ToBe(True);
end;

procedure TLWPTAffectedTests.RunGit(const AArguments: array of string);
var
  ArgumentIndex, GitExitCode: Integer;
  ProcessInstance: TProcess;
begin
  ProcessInstance := TProcess.Create(nil);
  try
    ProcessInstance.Executable := 'git';
    ProcessInstance.Parameters.Add('-C');
    ProcessInstance.Parameters.Add(FRoot);
    for ArgumentIndex := Low(AArguments) to High(AArguments) do
      ProcessInstance.Parameters.Add(AArguments[ArgumentIndex]);
    ProcessInstance.Execute;
    GitExitCode := FinishChild(ProcessInstance,
      CHILD_COMPLETION_TIMEOUT_MILLISECONDS, 'git');
    if GitExitCode <> 0 then
      raise Exception.CreateFmt('git command failed with exit %d',
        [GitExitCode]);
  finally
    ProcessInstance.Free;
  end;
end;

procedure TLWPTAffectedTests.Closure;
var
  Doc: TJSONData;
  Text: string;
begin
  Text := Query(['affected', '--changed', 'src/sentinel.inc', '--json']);
  Expect<string>(Query(['affected', '--changed', 'src/sentinel.inc', '--json'])).ToBe(Text);
  Doc := GetJSON(Text);
  try
    Expect<string>(Doc.GetPath('schema').AsString).ToBe(FTool + '.affected');
    Expect<Integer>(Doc.GetPath('version').AsInteger).ToBe(1);
    Expect<Boolean>(Doc.GetPath('advisory').AsBoolean).ToBe(True);
    Expect<Boolean>(Doc.GetPath('fallback').IsNull).ToBe(True);
    Expect<Integer>(Doc.GetPath('targets').Count).ToBe(1);
    Expect<string>(Doc.GetPath('targets[0].name').AsString).ToBe('app');
    Expect<string>(Doc.GetPath('targets[0].via[2]').AsString).ToBe('src/Third.pas');
    Expect<string>(Doc.GetPath('readers[0].via[3]').AsString).ToBe('src/sentinel.inc');
  finally
    Doc.Free;
  end;
  Doc := GetJSON(Query(['affected', 'app', '--changed', 'src/Second.pas', '--json']));
  try
    Expect<Integer>(Doc.GetPath('targets').Count).ToBe(2);
    Expect<Integer>(Doc.GetPath('readers').Count).ToBe(1);
    Expect<string>(Doc.GetPath('readers[0].name').AsString).ToBe('tool');
    Expect<Boolean>(Pos('prerequisite tool', Doc.AsJSON) > 0).ToBe(True);
  finally
    Doc.Free;
  end;
  Text := Query(['affected', 'other.pas', '--changed', 'main.pas', '--json']);
  Expect<Boolean>(Pos('"targets":[]', Text) > 0).ToBe(True);
end;

procedure TLWPTAffectedTests.Shadowing;
var
  Text: string;
begin
  Text := Query(['affected', '--added', 'SysUtils.pas', '--json']);
  Expect<Boolean>(Pos('possible change in search order', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('"name":"other"', Text) > 0).ToBe(True);
  Text := Query(['affected', '--deleted', 'First.pp', '--json']);
  Expect<Boolean>(Pos('possible change in search order', Text) > 0).ToBe(True);
  Text := Query(['affected', '--renamed', 'src/sentinel=elsewhere', '--json']);
  Expect<Boolean>(Pos('"previous":"src/sentinel"', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('possible change in search order', Text) > 0).ToBe(True);
  Text := Query(['affected', '--added', 'src/First.Windows.pas', '--json']);
  Expect<Boolean>(Pos('possible change in search order', Text) > 0).ToBe(True);
  Text := Query(['affected', '--added', 'unused/First.pp', '--json']);
  Expect<Boolean>(Pos('"targets":[]', Text) > 0).ToBe(True);
end;

procedure TLWPTAffectedTests.Inputs;
var
  Text, Name: string;
begin
  for Name in [FTool + '.lock', FTool + '.toml', FTool + '.cfg'] do
  begin
    Text := Query(['affected', '--changed', Name, '--json']);
    Expect<Boolean>(Pos('project configuration', Text) > 0).ToBe(True);
  end;
  Put(FTool + '.cfg', '#INCLUDE nested.cfg'#10);
  Put('nested.cfg', '-Fusrc'#10);
  Text := Query(['affected', '--changed', 'nested.cfg', '--json']);
  Expect<Boolean>(Pos('compiler configuration', Text) > 0).ToBe(True);
  Text := Query(['affected', '--changed', 'docs/guide.md', '--extra-inputs',
    'docs/**', '--json']);
  Expect<Boolean>(Pos('extra input', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('"name":"other"', Text) > 0).ToBe(True);
end;

procedure TLWPTAffectedTests.Missing;
var
  Doc: TJSONData;
begin
  Expect<Boolean>(DeleteFile(FRoot + '/gen.pas')).ToBe(True);
  Doc := GetJSON(Query(['affected', '--deleted', 'gen.pas', '--json']));
  try
    Expect<Boolean>(Doc.GetPath('fallback').IsNull).ToBe(False);
    Expect<Integer>(Doc.GetPath('targets').Count).ToBe(3);
  finally
    Doc.Free;
  end;
end;

procedure TLWPTAffectedTests.Runtime;
var
  Doc: TJSONData;
  Text: string;
begin
  Put('Own.Test.pas', 'program Own; begin end.');
  Put('ReadsOwn.Test.pas', 'program Check; begin end.');
  Doc := GetJSON(Query(['affected', '--changed', 'Own.Test.pas', '--json']));
  try
    Expect<Integer>(Doc.GetPath('targets').Count).ToBe(2);
    Expect<Integer>(Doc.GetPath('readers').Count).ToBe(1);
    Expect<string>(Doc.GetPath('readers[0].name').AsString).ToBe('Own.Test.pas');
    Expect<string>(Doc.GetPath('targets[1].reason').AsString)
      .ToBe('runtime coverage unknown');
  finally
    Doc.Free;
  end;
  Text := Query(['affected', 'ReadsOwn.Test.pas', '--changed', 'docs/page.md']);
  Expect<Boolean>(Pos('ReadsOwn.Test.pas', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('build other', Text) > 0).ToBe(False);
end;


procedure TLWPTAffectedTests.Revisions;
var
  Text: string;
begin
  RunGit(['init', '-q']);
  RunGit(['config', 'user.name', 'LWPT Test']);
  RunGit(['config', 'user.email', 'lwpt-test@example.invalid']);
  RunGit(['config', 'commit.gpgSign', 'false']);
  RunGit(['add', '.']);
  RunGit(['commit', '-qm', 'initial']);
  Text := Query(['affected', '--base', 'HEAD', '--head', 'HEAD', '--json']);
  Expect<Boolean>(Pos('"targets":[]', Text) > 0).ToBe(True);
  Text := Query(['affected', '--base', 'no-such-ref', '--json']);
  Expect<Boolean>(Pos('base revision is unavailable', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('"name":"other"', Text) > 0).ToBe(True);
  RunGit(['mv', 'src/sentinel.inc', 'src/another file.inc']);
  Put('src/new file.pas', 'unit NewFile; interface implementation end.');
  Put('src/First.pas', 'unit First; interface implementation end.');
  Text := Query(['affected', '--base', 'HEAD', '--json']);
  Expect<Boolean>(Pos('"kind":"renamed"', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('"previous":"src/sentinel.inc"', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('"kind":"modified","path":"src/First.pas"', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('"kind":"added","path":"src/new file.pas"', Text) > 0).ToBe(True);
  Text := Query(['affected', '--base', 'HEAD', '--head', 'HEAD', '--json']);
  Expect<Boolean>(Pos('head must match a clean checkout', Text) > 0).ToBe(True);
  RunGit(['add', '.']);
  RunGit(['commit', '-qm', 'rename and edit']);
  Text := Query(['affected', '--base', 'HEAD~1', '--head', 'HEAD', '--json']);
  Expect<Boolean>(Pos('"kind":"renamed"', Text) > 0).ToBe(True);
  Text := Query(['affected', '--base', 'HEAD', '--head', 'HEAD~1', '--json']);
  Expect<Boolean>(Pos('head must match a clean checkout', Text) > 0).ToBe(True);
end;

procedure TLWPTAffectedTests.NestedProject;
var
  Text, Root: string;
begin
  Root := FRoot;
  FRoot := ExtractFileDir(Root);
  try
    RunGit(['init', '-q']);
    RunGit(['config', 'user.name', 'LWPT Test']);
    RunGit(['config', 'user.email', 'lwpt-test@example.invalid']);
    RunGit(['config', 'commit.gpgSign', 'false']);
    RunGit(['add', 'project']);
    RunGit(['commit', '-qm', 'nested project']);
    Put('notes.md', 'changed outside the project');
  finally
    FRoot := Root;
  end;
  Text := Query(['affected', '--base', 'HEAD', '--json']);
  Expect<Boolean>(Pos('"targets":[]', Text) > 0).ToBe(True);
  Text := Query(['affected', '--base', 'HEAD', '--extra-inputs', '../notes.md', '--json']);
  Expect<Boolean>(Pos('extra input outside the Git diff', Text) > 0).ToBe(True);
  Put('src/sentinel.inc', 'changed');
  Text := Query(['affected', '--base', 'HEAD', '--json']);
  Expect<Boolean>(Pos('"path":"src/sentinel.inc"', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('"name":"app"', Text) > 0).ToBe(True);
  Expect<Integer>(Pos('notes.md', Text)).ToBe(0);
  Put('src/new name.pas', 'unit Added; interface implementation end.');
  Text := Query(['affected', '--base', 'HEAD', '--json']);
  Expect<Boolean>(Pos('"path":"src/new name.pas"', Text) > 0).ToBe(True);
end;

procedure TLWPTAffectedTests.Errors;
begin
  Reject(['affected', '--json']);
  Reject(['affected', '--renamed', 'bad', '--json']);
  Reject(['affected', '--changed', 'a', '--base', 'HEAD']);
  Reject(['affected', '--stdin', '--base', 'HEAD']);
  Reject(['affected', '--head', 'HEAD', '--changed', 'a']);
  Reject(['affected', '--changed', 'x', 'missing.pas']);
end;

procedure TLWPTAffectedTests.Unbounded;
var
  Text: string;
begin
  Put('main.pas', 'program Main; {$I missing.inc} begin end.');
  Text := Query(['affected', '--changed', 'docs/a.md', '--json']);
  Expect<Boolean>(Pos('unresolved include', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('"name":"other"', Text) > 0).ToBe(True);
  Put(FTool + '.toml', PackageHeader + BuildHeader + '[prebuild]'#10
    + 'cannotrun = { command = "absent-command" }'#10);
  Text := Query(['affected', '--changed', 'notes.txt', '--json']);
  Expect<Boolean>(Pos('hook inputs are unbounded', Text) > 0).ToBe(True);
end;

procedure TLWPTAffectedTests.SetupTests;
begin
  Test('preserve project-relative paths under a nested Git checkout', NestedProject);
  Test('explain transitive readers and carry prerequisite changes forward', Closure);
  Test('widen on shadowing including RTL, qualified units and old names', Shadowing);
  Test('honor configuration, response files and additional paths', Inputs);
  Test('keep all target names if a declared input disappears', Missing);
  Test('retain runtime tests separately from compiler readers', Runtime);
  Test('compare only local revisions with the actual checkout', Revisions);
  Test('reject ambiguous changes and missing entry files', Errors);
  Test('widen on missing include files and unbounded hooks', Unbounded);
end;

begin
  TestRunnerProgram.AddSuite(TLWPTAffectedTests.Create('affected targets'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.


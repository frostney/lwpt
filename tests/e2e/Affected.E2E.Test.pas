{ Explain impact without running the build or any tests in the project. }
program Affected.E2E.Test;

{$mode delphi}{$H+}

uses
  SysUtils,

  fpjson,
  jsonparser,
  TestingPascalLibrary,
  Tests.GitFixture,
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
    procedure AfterEach; override;
  public
    procedure SetupTests; override;
    procedure Closure;
    procedure DefaultEntries;
    procedure Shadowing;
    procedure Inputs;
    procedure Missing;
    procedure Runtime;
    procedure Revisions;
    procedure NestedProject;
    procedure Errors;
    procedure Unbounded;
    procedure SearchChanges;
    procedure ProjectInputs;
    procedure PathAliases;
    procedure FromPipe;
    procedure Forwarding;
    procedure Submodule;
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
  Result := GitFixtureQuery(AArgs, FRoot, [UpperCase(FTool) + '_FPC=absent-compiler',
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

procedure TLWPTAffectedTests.AfterEach;
begin
  if FRoot = '' then Exit;
  CleanGitFixture(FRoot + '/nested');
  CleanGitFixture(FRoot);
  CleanGitFixture(ExtractFileDir(FRoot));
  RecursiveDelete(ExtractFileDir(FRoot));
end;

procedure TLWPTAffectedTests.RunGit(const AArguments: array of string);
begin
  GitFixtureCommand(FRoot, AArguments);
end;

procedure TLWPTAffectedTests.DefaultEntries;

  procedure ExpectTargets(const AText, AFirst: string; const ACount: Integer);
  var
    Doc: TJSONData;
  begin
    Doc := GetJSON(AText);
    try
      Expect<Integer>(Doc.GetPath('targets').Count).ToBe(ACount);
      if ACount > 0 then
        Expect<string>(Doc.GetPath('targets[0].name').AsString).ToBe(AFirst);
    finally
      Doc.Free;
    end;
  end;

begin
  Put(FTool + '.toml', PackageHeader + '[build]'#10
    + 'app = { source = "main.pas", depends = ["tool"] }'#10
    + 'other = { source = "other.pas", default = false }'#10
    + 'tool = { source = "gen.pas", default = false }'#10);
  ExpectTargets(Query(['affected', '--changed', 'other.pas', '--json']), '', 0);
  ExpectTargets(Query(['affected', 'other', '--changed', 'other.pas', '--json']), 'other', 1);
  ExpectTargets(Query(['affected', '--changed', 'gen.pas', '--json']), 'app', 2);
  Put(FTool + '.toml', PackageHeader + '[build]'#10
    + 'other = { source = "other.pas", default = false }'#10);
  ExpectTargets(Query(['affected', '--changed', 'other.pas', '--json']), '', 0);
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
  InitGitFixture(FRoot);
  Put(FTool + '.toml', PackageHeader + '[build]'#10
    + 'app = { source = "main.pas", flags = ["-Fu../libs/*/units"] }'#10);
  RunGit(['add', '.']);
  RunGit(['commit', '-qm', 'external paths']);
  Text := Query(['affected', '--base', 'HEAD', '--json']);
  Expect<Boolean>(Pos('search outside the Git diff', Text) > 0).ToBe(True);
  Put(FTool + '.toml', PackageHeader + BuildHeader + '[prebuild]'#10
    + 'pack = { command = "../pack", inputs = ["api.txt"], output = "bundle" }'#10);
  RunGit(['commit', '-qam', 'external command']);
  Text := Query(['affected', '--base', 'HEAD', '--json']);
  Expect<Boolean>(Pos('hook outside the Git diff', Text) > 0).ToBe(True);
  Put(FTool + '.toml', PackageHeader + BuildHeader);
  Put('other.pas', 'program Other; {unterminated');
  RunGit(['commit', '-qam', 'broken source']);
  Text := Query(['affected', '--base', 'HEAD', '--json']);
  Expect<Boolean>(Pos('unable to bound compiler inputs', Text) > 0).ToBe(True);
  Put('other.pas', 'program Other; {$I missing.inc} begin end.');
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
    InitGitFixture(FRoot);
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
  Put(FTool + '.toml', PackageHeader + '[build]'#10'app = "../gone.pas"'#10);
  GitFixtureCommand(ExtractFileDir(FRoot), ['add', 'project']);
  GitFixtureCommand(ExtractFileDir(FRoot), ['commit', '-qm', 'external source']);
  Text := Query(['affected', '--base', 'HEAD', '--json']);
  Expect<Boolean>(Pos('"name":"app"', Text) > 0).ToBe(True);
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
  Put('src/Unit.Test.pas', 'program UnitTest; begin end.');
  Put(FTool + '.toml', PackageHeader + BuildHeader + '[test.postbuild]'#10
    + 'step = { command = "absent-command" }'#10);
  Text := Query(['affected', '--changed', 'notes.txt', '--json']);
  Expect<Boolean>(Pos('hook inputs are unbounded', Text) > 0).ToBe(True);
end;

procedure TLWPTAffectedTests.SearchChanges;
var
  Text: string;
begin
  Put('src/Third.pas', 'unit Third; interface implementation {$I *.inc} end.');
  Put('Third.inc', '');
  Text := Query(['affected', '--deleted', 'src/Third.inc', '--json']);
  Expect<Boolean>(Pos('possible change in search order', Text) > 0).ToBe(True);
  Put(FTool + '.toml', PackageHeader + '[build]'#10
    + 'app = { source = "main.pas", flags = ["-Fuextra/*/units"] }'#10);
  Put('main.pas', 'program Main; uses Lost; begin end.');
  Text := Query(['affected', '--deleted', 'extra/gone/units/Lost.pas', '--json']);
  Expect<Boolean>(Pos('possible change in search order', Text) > 0).ToBe(True);
  Put(FTool + '.toml', PackageHeader + '[build]'#10
    + 'app = { source = "main.pas", flags = ["-Fo*/../objs"] }'#10);
  Text := Query(['affected', '--changed', 'objs/start.o', '--json']);
  Expect<Boolean>(Pos('dynamic link search path', Text) > 0).ToBe(True);
  Text := Query(['deps', 'app', '--json']);
  Expect<Boolean>(Pos('unbounded compiler input', Text) > 0).ToBe(True);
  Put(FTool + '.toml', PackageHeader + '[build]'#10
    + 'app = { source = "main.pas", flags = ["-Foobjs"] }'#10);
  Text := Query(['affected', '--changed', 'objs/start.o', '--json']);
  Expect<Boolean>(Pos('compiler profile input', Text) > 0).ToBe(True);
end;

procedure TLWPTAffectedTests.ProjectInputs;
var
  Text: string;
begin
  Put(FTool + '.toml', PackageHeader + BuildHeader + '[' + FTool + ']'#10
    + 'modules-dir = "vendor"'#10'cfg-file = "my.cfg"'#10
    + '[workspaces]'#10'include = ["members/*"]'#10);
  Put('members/kit/' + FTool + '.toml', '[package]'#10'name = "kit"'#10
    + 'version = "1.0.0"'#10'[dev-dependencies]'#10'helper = "./pool/helper"'#10);
  Text := Query(['affected', '--changed', 'vendor/kit/data.txt', '--json']);
  Expect<Boolean>(Pos('installed dependency', Text) > 0).ToBe(True);
  Text := Query(['affected', '--changed', 'my.cfg', '--json']);
  Expect<Boolean>(Pos('project configuration', Text) > 0).ToBe(True);
  Text := Query(['affected', '--changed', 'pool/helper/data.txt', '--json']);
  Expect<Boolean>(Pos('workspace dependency', Text) > 0).ToBe(True);
  Put(FTool + '.toml', PackageHeader + BuildHeader + '[postbuild]'#10
    + 'pack = { command = "tools/pack", inputs = ["schemas/../api.txt"], '
    + 'output = "bundle" }'#10);
  Text := Query(['affected', '--changed', 'api.txt', '--json']);
  Expect<Boolean>(Pos('hook input', Text) > 0).ToBe(True);
  Text := Query(['affected', '--changed', 'tools/pack', '--json']);
  Expect<Boolean>(Pos('hook command', Text) > 0).ToBe(True);
  {$IFDEF UNIX}
  { The query requests native path separators. A backslash in a literal
    profile input belongs to the name even if globs treat it as a slash. }
  Put(FTool + '.toml', PackageHeader + '[compiler]'#10'default = "tool"'#10
    + '[compiler.profiles.tool]'#10'driver = "custom"'#10
    + 'command = "missing-compiler"'#10'inputs = [''tools/a\b.txt'']'#10 + BuildHeader);
  Text := Query(['affected', '--changed', 'tools/a\b.txt', '--json']);
  Expect<Boolean>(Pos('compiler profile input', Text) > 0).ToBe(True);
  {$ENDIF}
end;

procedure TLWPTAffectedTests.PathAliases;
var
  Doc: TJSONData;
begin
  MakeHardLink(FRoot + '/src/sentinel.inc', FRoot + '/backup.inc');
  Doc := GetJSON(Query(['affected', '--changed', 'backup.inc', '--json']));
  try
    Expect<Integer>(Doc.GetPath('readers').Count).ToBe(1);
    Expect<Integer>(Doc.GetPath('targets').Count).ToBe(3);
  finally
    Doc.Free;
  end;
  Expect<Boolean>(DeleteFile(FRoot + '/backup.inc')).ToBe(True);
  Put('real/sub/value.inc', '');
  CreateDirectoryAlias(FRoot + '/real', FRoot + '/alias');
  Put(FTool + '.toml', PackageHeader + BuildHeader + '[prebuild]'#10
    + 'pack = { command = "tools/pack", inputs = ["alias/sub/*.inc"], '
    + 'output = "bundle" }'#10);
  Expect<Boolean>(Pos('filesystem alias in hook', Query(['affected', '--changed',
    'real/sub/value.inc', '--json'])) > 0).ToBe(True);
  Put(FTool + '.toml', PackageHeader + BuildHeader);
  Put('main.pas', 'program Main; {$I alias/sub/value.inc} begin end.');
  Doc := GetJSON(Query(['affected', '--changed', 'real/sub/value.inc', '--json']));
  try
    Expect<Boolean>(Pos('filesystem alias', Doc.AsJSON) > 0).ToBe(True);
    Expect<Integer>(Doc.GetPath('targets').Count).ToBe(3);
  finally
    Doc.Free;
  end;
  Put('main.pas', 'program Main; {$I real/sub/value.inc} begin end.');
  Doc := GetJSON(Query(['affected', '--changed', 'alias/sub/value.inc', '--json']));
  try
    Expect<Integer>(Doc.GetPath('readers').Count).ToBe(1);
    Expect<Integer>(Doc.GetPath('targets').Count).ToBe(3);
  finally
    Doc.Free;
  end;
  Put('main.pas', 'program Main; uses Lost; begin end.');
  Put(FTool + '.cfg', '-Fualias/sub'#10);
  Expect<Boolean>(Pos('filesystem alias', Query(['affected', '--deleted',
    'real/sub/Lost.pas', '--json'])) > 0).ToBe(True);
  Put('real/options.cfg', '-Fusrc'#10);
  Put(FTool + '.cfg', '#INCLUDE alias/options.cfg'#10);
  Expect<Boolean>(Pos('filesystem alias', Query(['affected', '--changed',
    'real/options.cfg', '--json'])) > 0).ToBe(True);
  Expect<Boolean>(DeleteFile(FRoot + '/' + FTool + '.cfg')).ToBe(True);
  Put('main.pas', 'program Main; {$I A.inc} begin end.');
  Put('other.pas', 'program Other; {$I a.inc} begin end.');
  Put('A.inc', '{first}');
  Put('a.inc', '{second}');
  Doc := GetJSON(Query(['affected', '--changed', 'A.inc', '--json']));
  try
    if Pos('{second}', ReadBinaryFile(FRoot + '/A.inc')) > 0 then
      Expect<Integer>(Doc.GetPath('readers').Count).ToBe(2)
    else
    begin
      Expect<Integer>(Doc.GetPath('readers').Count).ToBe(1);
      Expect<string>(Doc.GetPath('readers[0].via[1]').AsString).ToBe('A.inc');
    end;
  finally
    Doc.Free;
  end;
end;

procedure TLWPTAffectedTests.FromPipe;
var
  Run: TLwptResult;
  Doc: TJSONData;
begin
  Run := GitFixtureQuery(['affected', '--stdin', '--json'], FRoot, [],
    'M'#9'src/sentinel.inc'#13#10'R'#9'old name'#9'new name'#10);
  if Run.ExitCode <> 0 then Fail(Run.Stderr);
  Doc := GetJSON(Run.Stdout);
  try
    Expect<Integer>(Doc.GetPath('changes').Count).ToBe(2);
    Expect<string>(Doc.GetPath('changes[1].previous').AsString).ToBe('old name');
    Expect<string>(Doc.GetPath('readers[0].name').AsString).ToBe('app');
  finally
    Doc.Free;
  end;
end;

procedure TLWPTAffectedTests.Forwarding;
var
  Text: string;
begin
  Put('main.pas', 'program Main; uses Greeting; begin end.');
  Put('first/Greeting.pas', 'unit Greeting; interface implementation end.');
  Put('second/Greeting.pas', 'unit Greeting; interface implementation end.');
  Put('second/Greeting.Unix.pas', 'unit Greeting; interface implementation end.');
  Put(FTool + '.cfg', '-Fufirst'#10'-Fusecond'#10
    + '-Fu.' + FTool + '/variants/installed'#10);
  Text := Query(['affected', '--added', 'second/Greeting.Unix.pas', '--json']);
  Expect<Boolean>(Pos('possible change in search order', Text) > 0).ToBe(True);
  Expect<Boolean>(DeleteFile(FRoot + '/second/Greeting.Unix.pas')).ToBe(True);
  Text := Query(['affected', '--deleted', 'second/Greeting.Unix.pas', '--json']);
  Expect<Boolean>(Pos('possible change in search order', Text) > 0).ToBe(True);
  Put('first/Greeting.Unix.pas', 'unit Greeting; interface implementation end.');
  Text := Query(['affected', '--added', 'first/Greeting.pas', '--json']);
  Expect<Boolean>(Pos('possible change in search order', Text) > 0).ToBe(True);
  Expect<Boolean>(DeleteFile(FRoot + '/first/Greeting.pas')).ToBe(True);
  Text := Query(['affected', '--deleted', 'first/Greeting.pas', '--json']);
  Expect<Boolean>(Pos('possible change in search order', Text) > 0).ToBe(True);
end;

procedure TLWPTAffectedTests.Submodule;
var
  Folder, Text: string;
begin
  Folder := FRoot + '/nested';
  Put('nested/value.inc', '');
  Put('main.pas', 'program Main; {$I nested/value.inc} begin end.');
  InitGitFixture(Folder);
  GitFixtureCommand(Folder, ['add', '.']);
  GitFixtureCommand(Folder, ['commit', '-qm', 'nested']);
  InitGitFixture(FRoot);
  RunGit(['add', '.']);
  RunGit(['commit', '-qm', 'outer']);
  RunGit(['config', 'diff.ignoreSubmodules', 'all']);
  Put('nested/value.inc', '{new}');
  Text := Query(['affected', '--base', 'HEAD', '--json']);
  Expect<Boolean>(Pos('submodule contents outside the Git diff', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('"name":"other"', Text) > 0).ToBe(True);
end;

procedure TLWPTAffectedTests.SetupTests;
begin
  Test('read tab-delimited changes from a pipe', FromPipe);
  Test('retain edits beyond the forwarding lookup winner', Forwarding);
  Test('widen when a parent diff only names a nested repository', Submodule);
  Test('retain wildcard, object and dynamic search changes', SearchChanges);
  Test('use configured state and declared workspace and hook inputs', ProjectInputs);
  Test('distinguish aliases from case-distinct readers', PathAliases);
  Test('preserve project-relative paths under a nested Git checkout', NestedProject);
  Test('leave out entries that a plain build leaves out', DefaultEntries);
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

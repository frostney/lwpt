{ Exercise project discovery through the installed CLI alone. }
program Selection.E2E.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF MSWINDOWS}
  Windows,
  {$ENDIF}
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.Scratch;

type
  TLWPTSelectionTests = class(TTestSuite)
  private
    FRoot, FName, FManifest, FCache: string;
    procedure WriteProject(const AContents: string);
    function Query(const AArgs: array of string): TLwptResult;
    function Invoke(const AArgs: array of string): string;
    procedure Refuse(const AArgs: array of string; const AReason: string);
    procedure CheckNoWrites;
  protected
    procedure BeforeEach; override;
  public
    procedure SetupTests; override;
    procedure TestBuild;
    procedure TestDefault;
    procedure TestDiscovery;
    procedure TestEmpty;
    procedure TestBadRequest;
    procedure TestTasks;
    procedure TestPaths;
    procedure TestPrivateArguments;
  end;

const
  Project = '[package]'#10'name = "demo"'#10'version = "1.0.0"'#10
    + 'units = ["src"]'#10;
  Graph = '[build]'#10
    + 'tools = { source = "src/tools.pas", output = "build/tools" }'#10
    + 'app = { source = "src/main.pas", output = "build/demo", depends = ["tools"] }'#10
    + 'extra = "src/extra.pas"'#10;
  Hooks = '[prebuild]'#10'prep = "missing-prebuild-command"'#10
    + '[postbuild]'#10'publish = "missing-postbuild-command"'#10
    + '[pretest]'#10'prepare = "missing-pretest-command"'#10
    + '[posttest]'#10'report = "missing-posttest-command"'#10;

procedure TLWPTSelectionTests.BeforeEach;
begin
  FName := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  FRoot := CreateScratchRoot('selection') + '/demo';
  FManifest := FRoot + '/' + FName + '.toml';
  FCache := ExtractFileDir(FRoot) + '/cache';
  ForceDirectories(FRoot + '/src');
  WriteProject(Graph + Hooks);
end;

procedure TLWPTSelectionTests.WriteProject(const AContents: string);
begin
  WriteTextFile(FManifest, Project + AContents);
end;

function TLWPTSelectionTests.Query(const AArgs: array of string): TLwptResult;
begin
  Result := RunLwpt(AArgs, FRoot, [UpperCase(FName) + '_FPC=absent-compiler',
    UpperCase(FName) + '_CACHE_DIR=' + FCache]);
  Expect<Integer>(Pos('private-argument', Result.Stderr)).ToBe(0);
  Expect<Integer>(Pos('private-argument', Result.Stdout)).ToBe(0);
end;

function TLWPTSelectionTests.Invoke(const AArgs: array of string): string;
var Run: TLwptResult;
begin
  Run := Query(AArgs);
  if Run.ExitCode <> 0 then WriteLn(StdErr, Run.Stderr);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Result := Trim(Run.Stdout);
end;

procedure TLWPTSelectionTests.Refuse(const AArgs: array of string;
  const AReason: string);
var Run: TLwptResult;
begin
  Run := Query(AArgs);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<string>(Run.Stdout).ToBe('');
  Expect<Boolean>(Pos(AReason, Run.Stderr) > 0).ToBe(True);
end;

procedure TLWPTSelectionTests.CheckNoWrites;
begin
  Expect<Boolean>(DirectoryExists(FRoot + '/build')).ToBe(False);
  Expect<Boolean>(DirectoryExists(FRoot + '/.' + FName)).ToBe(False);
  Expect<Boolean>(DirectoryExists(FCache)).ToBe(False);
  Expect<Boolean>(FileExists(FRoot + '/' + FName + '.lock')).ToBe(False);
end;

procedure TLWPTSelectionTests.TestDefault;
const
  Entries = '[build]'#10
    + 'tools = { source = "src/tools.pas", default = false }'#10
    + 'app = { source = "src/main.pas", depends = ["tools"] }'#10
    + 'extra = { source = "src/extra.pas", default = false }'#10;
var Text: string;
begin
  WriteProject(Entries);
  Text := Invoke(['build', '--list', '--json']);
  Expect<Boolean>(Pos('{"name":"tools","requested":false,', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('{"name":"app","requested":true,', Text) > 0).ToBe(True);
  Expect<Integer>(Pos('extra', Text)).ToBe(0);
  Expect<Boolean>(Pos('(prerequisite)', Invoke(['build', '--list'])) > 0).ToBe(True);
  Text := Invoke(['build', '--list', '--json', 'extra']);
  Expect<Boolean>(Pos('{"name":"extra","requested":true,', Text) > 0).ToBe(True);
  Expect<Integer>(Pos('"app"', Text)).ToBe(0);
  WriteProject('[build]'#10'extra = { source = "src/extra.pas", default = false }'#10);
  Refuse(['build', '--list'], 'has default = false; name the entries to build');
  CheckNoWrites;
end;

procedure TLWPTSelectionTests.TestBuild;
var Text: string;
begin
  Text := Invoke(['build', 'APP', '--list', '--json']);
  Expect<string>(Text).ToBe('{"schema":"' + FName + '.selection","version":1,'
    + '"kind":"build","prebuild":["prep"],"postbuild":["publish"],"entries":['
    + '{"name":"tools","requested":false,"source":"src/tools.pas",'
    + '"kind":"program","outputBase":"build/tools","compilerProfile":null,'
    + '"target":null,"prebuild":[],"postbuild":[],"depends":[]},'
    + '{"name":"app","requested":true,"source":"src/main.pas",'
    + '"kind":"program","outputBase":"build/demo","compilerProfile":null,'
    + '"target":null,"prebuild":[],"postbuild":[],"depends":["tools"]}]}');
  Expect<string>(Invoke(['run', 'build', '--list', '--json', 'app', 'app']))
    .ToBe(Text);
  Text := Invoke(['build', '--list', 'app']);
  Expect<Boolean>(Pos('prerequisite', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('needs tools', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('prep', Text) > 0).ToBe(True);
  Expect<Integer>(Pos('extra', Text)).ToBe(0);
  Expect<Integer>(Pos('(library)', Text)).ToBe(0);
  WriteProject(StringReplace(Graph, 'depends = ["tools"]',
    'kind = "library"', []));
  Text := Invoke(['build', '--list', '--json', 'app']);
  Expect<Boolean>(Pos('"kind":"library"', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('(library)', Invoke(['build', '--list', 'app'])) > 0)
    .ToBe(True);
  WriteProject(StringReplace(Graph, 'depends = ["tools"]',
    'target = { os = "linux", architecture = "x86_64", abi = "gnu", '
    + 'environment = "custom" }', []));
  Text := Invoke(['build', '--list', '--json', 'app']);
  Expect<Boolean>(Pos('"target":{"os":"linux","architecture":"x86_64",'
    + '"abi":"gnu","environment":"custom"}', Text) > 0).ToBe(True);
  Text := Invoke(['build', '--list', 'app']);
  Expect<Boolean>(Pos('linux/x86_64 abi=gnu environment=custom', Text) > 0)
    .ToBe(True);
  WriteProject('[compiler]'#10'default = "native"'#10
    + '[compiler.profiles.native]'#10'driver = "fpc"'#10
    + '[compiler.profiles.debug]'#10'driver = "fpc"'#10
    + '[build]'#10'extra = "src/extra.pas"'#10
    + 'app = { source = "src/app.pas", compiler = "debug", '
    + 'prebuild = { generate = { command = "tool", args = ["private-argument"] } }, '
    + 'postbuild = { strip = "tool" } }'#10);
  Text := Invoke(['build', '--list', '--json']);
  Expect<Boolean>(Pos('"outputBase":"src/extra","compilerProfile":"native"',
    Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('"compilerProfile":"debug","target":null,'
    + '"prebuild":["generate"],"postbuild":["strip"]', Text) > 0).ToBe(True);
  Text := Invoke(['build', '--list']);
  Expect<Boolean>(Pos('generate', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('strip', Text) > 0).ToBe(True);
  CheckNoWrites;
end;

procedure TLWPTSelectionTests.TestDiscovery;
var Text: string;
begin
  WriteTextFile(FRoot + '/src/b.Test.pas', 'deliberately invalid');
  WriteTextFile(FRoot + '/src/nested/a.Test.pas', 'deliberately invalid');
  WriteTextFile(FRoot + '/hidden/missed.Test.pas', 'ignored');
  WriteTextFile(FRoot + '/.gitignore', 'hidden/');
  ForceDirectories(FRoot + '/child/.git');
  WriteTextFile(FRoot + '/child/other.Test.pas', 'other project');
  Text := Invoke(['test', '--list', '--json']);
  Expect<string>(Text).ToBe('{"schema":"' + FName + '.selection","version":1,'
    + '"kind":"test","pretest":["prepare"],"postbuild":[],"posttest":["report"],'
    + '"discovered":2,"programs":["src/b.Test.pas","src/nested/a.Test.pas"]}');
  Expect<string>(Invoke(['test', 'src', 'src/b.Test.pas', '--list', '--json']))
    .ToBe(Text);
  Text := Invoke(['test', 'src/*.Test.pas', '--list']);
  Expect<Boolean>(Pos('1 of 2', Text) > 0).ToBe(True);
  Expect<Integer>(Pos('nested/a', Text)).ToBe(0);
  Refuse(['test', '--list', 'hidden/missed.Test.pas'], 'ignored');
  Refuse(['test', '--list', 'child/other.Test.pas'], 'nested');
  WriteTextFile(FRoot + '/src/new.Test.pas', 'new file');
  Expect<Boolean>(Pos('src/new.Test.pas', Invoke(['test', '--list'])) > 0).ToBe(True);
  CheckNoWrites;
end;

procedure TLWPTSelectionTests.TestEmpty;
begin
  Expect<string>(Invoke(['test', '--list', '--json'])).ToBe(
    '{"schema":"' + FName + '.selection","version":1,"kind":"test",'
    + '"pretest":["prepare"],"postbuild":[],"posttest":["report"],"discovered":0,"programs":[]}');
  Refuse(['test', '--list', '--json', 'src/*.Test.pas'], 'matched no');
  CheckNoWrites;
end;

procedure TLWPTSelectionTests.TestBadRequest;
begin
  Refuse(['build', '--list', '--json', 'tools', 'typo'], 'typo');
  Refuse(['build', '--json'], '--list');
  Refuse(['test', '--json'], '--list');
  Refuse(['test', '--list', '--silent'], '--silent');
  Refuse(['build', '--list', '--clean'], '--clean');
  Refuse(['test', '--list', '--inventory'], '--inventory');
  Refuse(['test', '--list', '--jobs', '1'], '--jobs');
  Refuse(['build', '--list', '--mode', 'dev'], '--mode');
  WriteProject(StringReplace(Graph, 'output = "build/tools"',
    'depends = ["app"]', []));
  Refuse(['build', '--list', '--json', 'extra'], 'cycle');
  CheckNoWrites;
end;

procedure TLWPTSelectionTests.TestTasks;
var Text: string;
begin
  WriteProject('[smoke]'#10'command = "instantfpc"'#10
    + 'args = ["scripts/smoke.pas", "private-argument"]'#10
    + '[check]'#10'command = "instantfpc"'#10
    + 'args = ["scripts/{package.name}.pas", "another-argument"]'#10);
  Text := Invoke(['run']);
  Expect<Boolean>(Pos('smoke.pas', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('demo.pas', Text) > 0).ToBe(True);
  Expect<Integer>(Pos('argument', Text)).ToBe(0);
  WriteProject(Graph + '[check]'#10'command = "instantfpc"'#10
    + 'args = ["check.pas private-argument.pas"]'#10
    {$IFDEF UNIX}
    + '[other]'#10'command = "instantfpc.exe"'#10
    + 'args = ["private-argument.pp"]'#10
    {$ENDIF}
    + '[prebuild]'#10'prep = { command = "instantfpc", '
    + 'args = ["check.pas private-argument.pas"] }'#10
    + '[pretest]'#10'lint = { command = "instantfpc", '
    + 'args = ["check.pas private-argument.pas"] }'#10);
  Invoke(['run']);
  Invoke(['build', '--list']);
  Invoke(['test', '--list']);
  CheckNoWrites;
end;

procedure TLWPTSelectionTests.TestPaths;
var
  Text: string;
  {$IFDEF MSWINDOWS}
  WideName: UnicodeString;
  Handle: THandle;
  {$ENDIF}
begin
  WriteTextFile(FRoot + '/build/generated/stale.Test.pas', 'skip');
  WriteTextFile(FRoot + '/src/A.Test.pas', 'a');
  WriteTextFile(FRoot + '/src/nested/other.Test.pas', 'other');
  WriteTextFile(FManifest, StringReplace(Project, '["src"]',
    '["src","src/nested","build/generated"]', []));
  Text := Invoke(['test', '--list', '--json']);
  Expect<Boolean>(Pos('"discovered":2', Text) > 0).ToBe(True);
  Expect<Integer>(Pos('stale', Text)).ToBe(0);
  WriteTextFile(FRoot + '/../shared/valid.Test.pas', 'ok');
  WriteTextFile(FRoot + '/../shared/build/tmp/missed.Test.pas', 'skip');
  WriteTextFile(FManifest, StringReplace(Project, '["src"]',
    '["../shared","../shared/build/tmp","build/generated"]', []));
  Text := Invoke(['test', '--list', '--json']);
  Expect<Boolean>(Pos('"discovered":3', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('../shared/valid.Test.pas', Text) > 0).ToBe(True);
  Expect<Integer>(Pos('missed', Text)).ToBe(0);
  ForceDirectories(FRoot + '/../shared/.git');
  ForceDirectories(FRoot + '/../.git');
  Text := Invoke(['test', '--list', '--json']);
  Expect<Integer>(Pos('valid.Test.pas', Text)).ToBe(0);
  ForceDirectories(FRoot + '/.git');
  Text := Invoke(['test', '--list', '--json']);
  Expect<Boolean>(Pos('../shared/valid.Test.pas', Text) > 0).ToBe(True);
  WriteTextFile(FManifest, Project);
  {$IFDEF MSWINDOWS}
  WideName := UnicodeString(FRoot) + '\src\caf' + WideChar($00E9)
    + WideChar($732B) + '.Test.pas';
  Handle := CreateFileW(PWideChar(WideName), GENERIC_WRITE, 0, nil,
    CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, 0);
  if Handle = INVALID_HANDLE_VALUE then
    raise Exception.Create('could not create the Unicode test fixture');
  CloseHandle(Handle);
  try
    Text := Invoke(['test', '--list', '--json']);
    Expect<Boolean>(Pos('src/caf'#$C3#$A9#$E7#$8C#$AB'.Test.pas', Text) > 0)
      .ToBe(True);
  finally
    DeleteFileW(PWideChar(WideName));
  end;
  {$ENDIF}
  {$IFDEF UNIX}
  if not FileExists(FRoot + '/src/a.Test.pas') then
  begin
    WriteTextFile(FRoot + '/src/a.Test.pas', 'different');
    Text := Invoke(['test', '--list', '--json', 'src', 'src/*.Test.pas']);
    Expect<Boolean>(Pos('"discovered":3', Text) > 0).ToBe(True);
    Expect<Boolean>(Pos('"src/A.Test.pas","src/a.Test.pas"', Text) > 0)
      .ToBe(True);
  end;
  WriteTextFile(FRoot + '/src/one\two.Test.pas', 'backslash');
  try
    WriteTextFile(FRoot + '/src/one/two.Test.pas', 'directory');
    WriteTextFile(FRoot + '/src/first'#10'second.Test.pas', 'line');
    Text := Invoke(['test', '--list', '--json']);
    Expect<Boolean>(Pos('src/one\\two.Test.pas', Text) > 0).ToBe(True);
    Expect<Boolean>(Pos('src/one/two.Test.pas', Text) > 0).ToBe(True);
    Expect<Boolean>(Pos('src/first\nsecond.Test.pas', Text) > 0).ToBe(True);
    Text := Invoke(['test', '--list']);
    Expect<Boolean>(Pos('src/first second.Test.pas', Text) > 0).ToBe(True);
    Text := Invoke(['test', '--list', '--json', 'src/one\two.Test.pas']);
    Expect<Boolean>(Pos('"programs":["src/one\\two.Test.pas"]', Text) > 0)
      .ToBe(True);
    Text := Invoke(['test', '--list', '--json', 'src/one/two.Test.pas']);
    Expect<Boolean>(Pos('"programs":["src/one/two.Test.pas"]', Text) > 0)
      .ToBe(True);
  finally
    { FPC 3.2.2 FindFirst loses the prefix during generic cleanup. }
    DeleteFile(FRoot + '/src/one\two.Test.pas');
  end;
  {$ENDIF}
  {$IFDEF LINUX}
  WriteTextFile(FRoot + '/src/bad' + AnsiChar($FF) + '.Test.pas', 'bytes');
  Refuse(['test', '--list', '--json'], 'UTF-8');
  {$ENDIF}
end;

procedure TLWPTSelectionTests.TestPrivateArguments;
begin
  WriteProject(Graph + '[late]'#10'command = "instantfpc"'#10
    + 'args = ["scripts/smoke.pas", "private-argument{"]'#10);
  Refuse(['run'], 'args[1]');
  Refuse(['test', '--list', '--json'], 'unterminated placeholder');
  Refuse(['build', '--list', '--json'], 'near position');
  WriteProject('[late]'#10'command = "instantfpc"'#10
    + 'args = ["scripts/smoke.pas", "{private-argument}"]'#10);
  Refuse(['run'], 'unknown placeholder');
  WriteProject('[late]'#10'command = "instantfpc"'#10
    + 'args = ["scripts/smoke.pas", private-argument]'#10);
  Refuse(['run'], 'invalid TOML');
  Refuse(['test', '--list', '--json'], 'invalid TOML');
  Refuse(['build', '--list', '--json'], 'invalid TOML');
  CheckNoWrites;
end;

procedure TLWPTSelectionTests.SetupTests;
begin
  Test('list declared outputs and distinguish prerequisites', TestBuild);
  Test('list only the entries of a plain build', TestDefault);
  Test('discovery honors scope, overlaps and new files', TestDiscovery);
  Test('no matching files is valid only without a selector', TestEmpty);
  Test('reject invalid selections without partial output', TestBadRequest);
  Test('unit roots preserve exclusions and distinct path bytes', TestPaths);
  Test('malformed argument diagnostics omit the value', TestPrivateArguments);
  Test('list script names without arbitrary arguments', TestTasks);
end;

begin
  TestRunnerProgram.AddSuite(TLWPTSelectionTests.Create('offline discovery'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

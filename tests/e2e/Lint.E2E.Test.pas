{ Exercise only the installed command surface and observable file effects. }
program Lint.E2E.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF MSWINDOWS}
  Process,
  Tests.ProcessSupport,
  {$ENDIF}
  Classes,
  SysUtils,

  fpjson,
  jsonparser,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.Scratch;

const
  TeamPolicy = '[lint]'#10'rulesets = ["team.rules"]'#10;
  Header = 'ruleset Team version 1 ast 1;'#10;
  Names = Header + 'rule Names warning;'#10
    + 'begin for f in files do report(f, f.name) end;'#10'end.'#10;

type
  TLWPTLintE2E = class(TTestSuite)
  private
    FRoot, FTool, FManifest, FRuleFile, FFile: string;
    procedure Configure(const APolicy: string);
    procedure Workspace(const AName, AConfig: string);
    function Query(const AArgs: array of string; const ACode: Integer = 0): string;
    procedure Failure(const AReason: string);
  protected
    procedure BeforeEach; override;
  public
    procedure SetupTests; override;
    procedure TestNoRules;
    procedure TestSelection;
    procedure TestWorkspaceInventory;
    procedure TestSelectorEncoding;
    procedure TestEscapedNames;
    procedure TestPolicy;
    procedure TestAST;
    procedure TestDirectives;
    procedure TestAggregate;
    procedure TestRecommended;
    procedure TestSyntax;
    procedure TestInvalidPolicy;
    procedure TestSandbox;
    procedure TestBudget;
    procedure TestFCLForms;
  end;

procedure TLWPTLintE2E.Configure(const APolicy: string);
begin
  WriteTextFile(FManifest, '[package]'#10'name = "root"'#10'version = "1.0.0"'#10
    + 'units = ["src"]'#10
    + '[workspaces]'#10'include = ["members/*"]'#10
    + '[compiler]'#10'default = "project"'#10'[compiler.profiles.project]'#10
    + 'driver = "fpc"'#10'command = "' + StringReplace(StringReplace(ExpandFileName(ParamStr(0)),
      '\', '\\', [rfReplaceAll]), '"', '\"', [rfReplaceAll]) + '"'#10
    + '[analysis]'#10'include = ["extra/**/*.pas"]'#10'exclude = ["src/Bad.pas"]'#10
    + APolicy);
end;

procedure TLWPTLintE2E.Workspace(const AName, AConfig: string);
var
  Dir: string;
begin
  Dir := FRoot + '/members/' + AName;
  WriteTextFile(Dir + '/' + ExtractFileName(FManifest),
    '[package]'#10'name = "' + AName + '"'#10'version = "1.0.0"'#10'units = ["src"]'#10 + AConfig);
  WriteTextFile(Dir + '/src/Child.pp', 'unit Child; interface implementation end.');
end;

procedure TLWPTLintE2E.BeforeEach;
begin
  FTool := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  FRoot := CreateScratchRoot('lint') + '/project';
  FManifest := FRoot + '/' + FTool + '.toml';
  FRuleFile := FRoot + '/team.rules';
  FFile := FRoot + '/src/Demo.pas';
  WriteTextFile(FFile, 'program Demo; begin end.');
  WriteTextFile(FRuleFile, Names);
  Configure(TeamPolicy);
end;

function TLWPTLintE2E.Query(const AArgs: array of string; const ACode: Integer): string;
var
  Run: TLwptResult;
begin
  Run := RunLwpt(AArgs, FRoot, ['LINT_COMPILER_MARKER=' + FRoot + '/called',
    UpperCase(FTool) + '_FPC=' + ExpandFileName(ParamStr(0))]);
  if Run.ExitCode <> ACode then Fail(Run.Stderr + Run.Stdout);
  Expect<Boolean>(FileExists(FRoot + '/called')).ToBe(False);
  Result := Run.Stdout;
end;

procedure TLWPTLintE2E.Failure(const AReason: string);
var
  Doc: TJSONData;
  MessageText: string;
begin
  Doc := GetJSON(Query(['lint', '--json'], 1));
  try
    Expect<Integer>(Doc.GetPath('payload.findings').Count).ToBe(0);
    MessageText := Doc.GetPath('diagnostics[0]').AsString;
    if Pos(AReason, MessageText) = 0 then Fail('Expected ' + AReason + ', got ' + MessageText);
  finally
    Doc.Free;
  end;
end;

procedure TLWPTLintE2E.TestNoRules;
var
  Doc: TJSONData;
begin
  Configure('');
  WriteTextFile(FFile, 'no analysis necessary');
  Expect<Boolean>(Pos('0 rules run', Query(['lint'])) > 0).ToBe(True);
  Doc := GetJSON(Query(['lint', '--json']));
  try
    Expect<string>(Doc.GetPath('schema').AsString).ToBe(FTool + '.analysis');
    Expect<Integer>(Doc.GetPath('schemaVersion').AsInteger).ToBe(1);
    Expect<string>(Doc.GetPath('command.name').AsString).ToBe('lint');
    Expect<Integer>(Doc.GetPath('command.schemaVersion').AsInteger).ToBe(1);
    Expect<Integer>(Doc.GetPath('payload.rulesRun').AsInteger).ToBe(0);
    Expect<Integer>(Doc.GetPath('payload.findings').Count).ToBe(0);
  finally
    Doc.Free;
  end;
  Query(['lint', 'missing'], 1);
end;

procedure TLWPTLintE2E.TestSelection;
var
  Doc: TJSONData;
  Text: string;
begin
  WriteTextFile(FRoot + '/src/Bad.pas', 'excluded');
  WriteTextFile(FRoot + '/extra/nested/More.pas', 'program More; begin end.');
  WriteTextFile(FRoot + '/.' + FTool + '/modules/pkg/Toolkit.pas', 'protected');
  WriteTextFile(FRoot + '/outside.pas', 'not in the manifest');
  Text := Query(['lint', 'extra/', 'src/D?mo.pas', 'src/Demo.pas', 'extra/**/*.pas', '--json']);
  Expect<string>(Query(['lint', '--json', 'src/*.pas', 'extra'])).ToBe(Text);
  Expect<string>(Query(['lint', '--json'])).ToBe(Text);
  Doc := GetJSON(Text);
  try
    Expect<Integer>(Doc.GetPath('files').Count).ToBe(2);
    Expect<Integer>(Doc.GetPath('payload.findings').Count).ToBe(2);
    Expect<string>(Doc.GetPath('files[0]').AsString).ToBe('extra/nested/More.pas');
    Expect<string>(Doc.GetPath('files[1]').AsString).ToBe('src/Demo.pas');
  finally
    Doc.Free;
  end;
  Query(['lint', 'src', 'missing'], 1);
  Query(['lint', 'src/Bad.pas'], 1);
  Query(['lint', '../outside.pas'], 1);
  Query(['lint', 'outside.pas'], 1);
  Query(['lint', ExpandFileName(FFile)], 1);
  Query(['lint', '.' + FTool + '/modules/pkg/Toolkit.pas'], 1);
end;

procedure TLWPTLintE2E.TestWorkspaceInventory;
var
  Text: string;
begin
  Workspace('first', '');
  WriteTextFile(FRoot + '/members/first/src/vendor/Owned.pas', 'generated state');
  Configure(TeamPolicy + '[' + FTool + ']'#10'modules-dir = "members/first/src/vendor"'#10);
  Text := Query(['lint']);
  Expect<Boolean>(Pos('2 files, 2 findings', Text) > 0).ToBe(True);
  Query(['lint', 'members/first/src/vendor/Owned.pas'], 1);
  if not DirectoryExists(FRoot + '/members/FIRST') then
  begin
    Workspace('FIRST', '');
    WriteTextFile(FRoot + '/members/FIRST/' + ExtractFileName(FManifest),
      '[package]'#10'name = "upper"'#10'version = "1.0.0"'#10'units = ["src"]'#10);
    Text := Query(['lint']);
    Expect<Boolean>(Pos('members/first/src/Child.pp', Text) > 0).ToBe(True);
    Expect<Boolean>(Pos('members/FIRST/src/Child.pp', Text) > 0).ToBe(True);
  end;
end;

procedure TLWPTLintE2E.TestSelectorEncoding;
var
  Text: string;
  {$IFDEF MSWINDOWS}
  Child: TProcess;
  Bytes: RawByteString;
  Stdout, Stderr: string;
  {$ELSE}
  Doc: TJSONData;
  {$ENDIF}
begin
  WriteTextFile(FRoot + '/src/a.pas', 'unit A; interface implementation end.');
  Text := Query(['lint', 'src/?.pas']);
  Expect<Boolean>(Pos('src/a.pas', Text) > 0).ToBe(True);
  {$IFDEF MSWINDOWS}
  { A replacement question mark must never select the existing a.pas. }
  Child := TProcess.Create(nil);
  try
    Child.CurrentDirectory := FRoot;
    Child.Options := [poUsePipes];
    Bytes := UTF8Encode('"' + UnicodeString(LwptBinaryPath)
      + '" lint "src/' + WideChar($4F60) + '.pas"');
    {$PUSH}
    {$WARN SYMBOL_DEPRECATED OFF}
    Child.CommandLine := Bytes;
    {$POP}
    ConfigureLwptChildEnvironment(Child, []);
    ExecuteOwnedChild(Child);
    Expect<Integer>(FinishChild(Child, Stdout, Stderr, 30000, 'wide selector')).ToBe(1);
    Expect<Integer>(Pos('src/a.pas', Stdout)).ToBe(0);
  finally
    Child.Free;
  end;
  {$ELSE}
  WriteTextFile(FRoot + '/src/a\b.pas', 'program Flat; begin end.');
  WriteTextFile(FRoot + '/src/a/b.pas', 'program Nested; begin end.');
  WriteTextFile(FRuleFile, Header + 'rule Paths info; begin for f in files do '
    + 'for n in f.nodes do if n.kind = ''program'' then report(n, n.name) end; end.');
  Text := Query(['lint']);
  Expect<Boolean>(Pos('src/a\b.pas:1:9: info [Team.Paths] Flat', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('src/a/b.pas:1:9: info [Team.Paths] Nested', Text) > 0).ToBe(True);
  Text := Query(['lint', 'src/a\b.pas']);
  Expect<Boolean>(Pos('Flat', Text) > 0).ToBe(True);
  Expect<Integer>(Pos('Nested', Text)).ToBe(0);
  Text := Query(['lint', '--json', 'src/'#$FF'.pas'], 1);
  Expect<Integer>(Pos(#$FF, Text)).ToBe(0);
  Doc := GetJSON(Text);
  try
    Expect<Boolean>(Pos('\xff', Doc.GetPath('diagnostics[0]').AsString) > 0).ToBe(True);
  finally
    Doc.Free;
  end;
  WriteTextFile(FRuleFile, Header + 'rule Bytes info; begin for f in files do '
    + 'report(f, ''bad'#$FF''') end; end.');
  Text := Query(['lint', '--json', 'src/Demo.pas']);
  Expect<Integer>(Pos(#$FF, Text)).ToBe(0);
  Doc := GetJSON(Text);
  try
    Expect<string>(Doc.GetPath('payload.findings[0].message').AsString).ToBe('bad\xff');
  finally
    Doc.Free;
  end;
  {$ENDIF}
end;

procedure TLWPTLintE2E.TestEscapedNames;
var
  I: Integer;
  Text: string;
begin
  Text := 'program Demo; {$mode delphi} var &Operator, &begin: Integer; begin '#10;
  for I := 1 to 220 do Text := Text + '&begin := 1;'#10;
  WriteTextFile(FFile, Text + '&Operator := &begin; end.');
  WriteTextFile(FRuleFile, Header + 'rule Names info; begin for f in files do '
    + 'for n in f.nodes do if n.kind = ''variable'' then report(n, n.name) end; end.');
  Text := Query(['lint']);
  Expect<Boolean>(Pos('[Team.Names] Operator', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('[Team.Names] begin', Text) > 0).ToBe(True);
end;

procedure TLWPTLintE2E.TestPolicy;
var
  Doc: TJSONData;
  Findings: TJSONData;
begin
  Workspace('added', '[lint]'#10'rulesets = ["local.rules"]'#10
    + '[lint.severity]'#10'"Team.Names" = "error"'#10);
  WriteTextFile(FRoot + '/members/added/local.rules',
    'ruleset Extra version 1 ast 1; rule Child info; begin for f in files do '
    + 'if f.workspace then report(f, f.localPath + '' of '' + intToStr(length(files))) end; end.');
  Workspace('inherited', '');
  Workspace('off', '[lint.severity]'#10'"Team.Names" = "off"'#10);
  Workspace('optout', '[lint]'#10'inherit = false'#10);
  Doc := GetJSON(Query(['lint', '--json'], 1));
  try
    Findings := Doc.GetPath('payload.findings');
    Expect<Integer>(Doc.GetPath('payload.rulesRun').AsInteger).ToBe(2);
    Expect<Integer>(Findings.Count).ToBe(4);
    Expect<string>(Findings.Items[0].GetPath('ruleset').AsString).ToBe('Extra');
    Expect<string>(Findings.Items[0].GetPath('severity').AsString).ToBe('info');
    Expect<string>(Findings.Items[0].GetPath('message').AsString).ToBe('src/Child.pp of 5');
    Expect<string>(Findings.Items[1].GetPath('severity').AsString).ToBe('error');
    Expect<string>(Findings.Items[1].GetPath('project').AsString).ToBe('added');
    Expect<string>(Findings.Items[2].GetPath('project').AsString).ToBe('inherited');
    Expect<string>(Findings.Items[3].GetPath('severity').AsString).ToBe('warning');
  finally
    Doc.Free;
  end;
  Expect<Boolean>(Pos('0 rules run', Query(['lint', 'members/off', 'members/optout'])) > 0).ToBe(True);
  Expect<Boolean>(Pos('Team.Names', Query(['lint', 'members/inherited'])) > 0).ToBe(True);
  Configure(TeamPolicy + '[lint.severity]'#10'"Team.Names" = "off"'#10);
  Expect<Boolean>(Pos('0 rules run', Query(['lint', 'src'])) > 0).ToBe(True);
  Expect<Boolean>(Pos('error [Team.Names]', Query(['lint', 'members/added'], 1)) > 0).ToBe(True);
end;

procedure TLWPTLintE2E.TestAST;
var
  Doc, Findings: TJSONData;
  Text: string;
begin
  WriteTextFile(FFile, 'program Demo;'#10
    + 'type TBox = class public Value: Integer; end;'#10
    + 'function Odd(A: Integer): Boolean;'#10
    + 'begin if A = 1 then Result := True else Result := False end;'#10
    + 'begin end.');
  WriteTextFile(FRuleFile, Header + 'rule Structure error;'#10
    + 'begin for f in files do for n in f.nodes do begin '
    + 'if (n.kind = ''variable'') and (n.parent.kind = ''class'') then '
    + 'report(n, n.parent.name + ''.'' + n.name + '': '' + n.typeName); '
    + 'if (n.kind = ''function'') and (n.typeName = ''Boolean'') then report(n, n.name); '
    + 'if n.kind = ''if'' then for c in n.children do '
    + 'if (c.category = ''expression'') and (c.kind = ''binary'') then '
    + 'report(c, c.parent.kind + '' '' + c.text) end end; end.');
  Text := Query(['lint', '--json'], 1);
  Expect<string>(Query(['lint', '--json'], 1)).ToBe(Text);
  Doc := GetJSON(Text);
  try
    Findings := Doc.GetPath('payload.findings');
    if Findings.Count <> 3 then Fail(Text);
    Expect<string>(Findings.Items[0].GetPath('message').AsString).ToBe('TBox.Value: Integer');
    Expect<string>(Findings.Items[1].GetPath('path').AsString).ToBe('src/Demo.pas');
    Expect<string>(Findings.Items[1].GetPath('message').AsString).ToBe('Odd');
    Expect<Integer>(Findings.Items[1].GetPath('line').AsInteger).ToBe(3);
    Expect<Integer>(Findings.Items[1].GetPath('column').AsInteger).ToBe(10);
    Expect<string>(Findings.Items[2].GetPath('message').AsString).ToBe('if =');
  finally
    Doc.Free;
  end;
  Expect<Boolean>(Pos('src/Demo.pas:3:10: error [Team.Structure] Odd (root)',
    Query(['lint'], 1)) > 0).ToBe(True);
end;

procedure TLWPTLintE2E.TestDirectives;
var
  Text: string;
begin
  WriteTextFile(FFile, 'program Demo;'#10'{$IFDEF NEVER}'#10'{$R assets.res}'#10'{$ENDIF}'#10
    + 'const'#10'{$I Values.inc}'#10'begin end.');
  WriteTextFile(FRoot + '/src/Values.inc', '  Answer = 42;');
  WriteTextFile(FRuleFile, Header + 'rule Sources info; begin for f in files do begin '
    + 'for d in f.directives do if (d.name = ''r'') and d.previous.exists then report(d, d.text); '
    + 'for t in f.tokens do if (t.text = ''Demo'') and (t.next.text = '';'') then report(t, t.kind); '
    + 'for n in f.nodes do if n.kind = ''constant'' then report(n, n.name) end end; end.');
  Text := Query(['lint']);
  Expect<Boolean>(Pos('src/Demo.pas:1:9: info [Team.Sources] identifier', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('src/Demo.pas:3:1: info [Team.Sources] {$R assets.res}', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('src/Values.inc:1:3: info [Team.Sources] Answer', Text) > 0).ToBe(True);
  Text := Query(['lint', 'src/Demo.pas']);
  Expect<Boolean>(Pos('src/Values.inc', Text) = 0).ToBe(True);
  Expect<Boolean>(Pos('1 rule run, 1 file, 2 findings', Text) > 0).ToBe(True);
  Query(['lint', 'src/Values.inc'], 1);
end;

procedure TLWPTLintE2E.TestAggregate;
var
  Text: string;
begin
  Workspace('member', '');
  WriteTextFile(FRuleFile, Header + 'rule Count info; var total: integer; begin '
    + 'for f in files do for n in f.nodes do if n.category = ''module'' then total := total + 1; '
    + 'for f in files do if not f.workspace then report(f, intToStr(total) + '' modules'') end; end.');
  Text := Query(['lint']);
  Expect<Boolean>(Pos('2 modules', Text) > 0).ToBe(True);
  Expect<string>(Query(['lint'])).ToBe(Text);
  Expect<Boolean>(Pos('1 modules', Query(['lint', 'src'])) > 0).ToBe(True);
  WriteTextFile(FRuleFile, Names);
  Expect<Boolean>(Pos('[Team.Names] Demo.pas', Query(['lint'])) > 0).ToBe(True);
end;

procedure TLWPTLintE2E.TestRecommended;
var
  Doc: TJSONData;
begin
  Configure('[lint]'#10'rulesets = ["builtin:recommended"]'#10);
  WriteTextFile(FFile, 'program Demo;'#10'uses SysUtils;'#10'begin'#10
    + '  DeleteFile(''one'');'#10'  SysUtils.DeleteFile(''two'');'#10
    + '  WriteLn(''DeleteFile'');'#10'end.');
  Doc := GetJSON(Query(['lint', '--json']));
  try
    Expect<Integer>(Doc.GetPath('payload.findings').Count).ToBe(1);
    Expect<string>(Doc.GetPath('payload.findings[0].ruleset').AsString).ToBe('Recommended');
    Expect<string>(Doc.GetPath('payload.findings[0].rule').AsString).ToBe('QualifyDeleteFile');
    Expect<Integer>(Doc.GetPath('payload.findings[0].line').AsInteger).ToBe(4);
    Expect<Integer>(Doc.GetPath('payload.findings[0].column').AsInteger).ToBe(3);
  finally
    Doc.Free;
  end;
end;

procedure TLWPTLintE2E.TestSyntax;
begin
  WriteTextFile(FFile, 'program Demo; begin if then end.');
  Failure('cannot construct Pascal AST');
  WriteTextFile(FFile, 'program Demo; begin end. garbage');
  Failure('unexpected input after module');
  WriteTextFile(FFile, 'program Demo; {$I Missing.inc} begin end.');
  Failure('in-scope .inc');
  WriteTextFile(FFile, 'program Demo; begin if ' + StringOfChar('(', 400) + 'then end.');
  Failure('syntax depth');
  WriteTextFile(FFile, 'program Demo; {$I Cycle.inc} begin end.');
  WriteTextFile(FRoot + '/src/Cycle.inc', '{$I Cycle.inc}');
  Query(['lint'], 1);
end;

procedure TLWPTLintE2E.TestInvalidPolicy;
begin
  Configure('[lint]'#10'rulesets = [false]'#10);
  Query(['lint'], 1);
  Configure('[lint]'#10'inherit = "false"'#10);
  Query(['lint'], 1);
  Configure(TeamPolicy + '[lint.severity]'#10'"Team.Names" = "fatal"'#10);
  Query(['lint'], 1);
  Configure(TeamPolicy + '[lint.severity]'#10'"Team.Missing" = "off"'#10);
  Failure('unknown rule');
  Configure('[lint]'#10'rulesets = ["team.rules", "team.rules"]'#10);
  Failure('duplicate ruleset');
  Configure(TeamPolicy);
  WriteTextFile(FRuleFile, 'ruleset Team version 2 ast 1; end.');
  Failure('language version');
  WriteTextFile(FRuleFile, 'ruleset Team version 1 ast 2; end.');
  Failure('AST version');
  WriteTextFile(FRuleFile, Header + 'rule Test warning; begin if true end; end.');
  Failure('expected "then"');
end;

procedure TLWPTLintE2E.TestSandbox;
var
  Original: string;
begin
  Original := ReadBinaryFile(FFile);
  WriteTextFile(FRuleFile, Header + 'rule Write error; begin '
    + 'WriteLn(''owned'') end; end.');
  Failure('unknown statement');
  WriteTextFile(FRuleFile, Header + 'rule Run error; begin if false then '
    + 'ShellExecute(''compiler'') end; end.');
  Failure('unknown statement');
  Configure('[lint]'#10'rulesets = ["https://example.invalid/rules"]'#10);
  Failure('local ruleset');
  WriteTextFile(FRoot + '/../outside.rules', Names);
  Configure('[lint]'#10'rulesets = ["../outside.rules"]'#10);
  Failure('local ruleset');
  MakeHardLink(FRoot + '/../outside.rules', FRoot + '/alias.rules');
  Configure('[lint]'#10'rulesets = ["alias.rules"]'#10);
  Failure('regular unlinked file');
  Configure(TeamPolicy);
  WriteTextFile(FRuleFile, Names);
  Query(['lint']);
  Expect<string>(ReadBinaryFile(FFile)).ToBe(Original);
  Expect<Boolean>(DirectoryExists(FRoot + '/.' + FTool)).ToBe(False);
end;

procedure TLWPTLintE2E.TestBudget;
var
  S: string;
  I: Integer;
begin
  S := 'program Demo; begin ';
  for I := 1 to 12 do S := S + 'WriteLn(1);';
  WriteTextFile(FFile, S + 'end.');
  WriteTextFile(FRuleFile, Header + 'rule Flood info; begin for f in files do '
    + 'for a in f.tokens do for b in f.tokens do report(a, b.text) end; end.');
  Failure('diagnostic count budget');
  WriteTextFile(FRuleFile, Header + 'rule Runtime info; begin for f in files do begin '
    + 'report(f, ''partial''); for t in f.tokens do if not t.previous.exists then '
    + 'report(t.previous, ''absent'') end end; end.');
  Failure('missing location');
  WriteTextFile(FRuleFile, Header + 'rule Memory info; var s: string; begin s := '''
    + StringOfChar('A', 32768) + '''; for f in files do for a in f.tokens do '
    + 'for b in f.tokens do s := lowercase(s) end; end.');
  Failure('allocation budget');
end;

procedure TLWPTLintE2E.TestFCLForms;
var
  Text: string;
begin
  WriteTextFile(FFile, 'program Demo;'#10'{$mode delphi}'#10
    + 'type TMap<K, V> = class public type TKey = K; end;'#10
    + '  IWorker = interface procedure Run; end; TNode = object x: Integer; end;'#10
    + 'var Item, Other: TMap<string, Integer>.TKey; Operator: string;'#10
    + 'function ReadValue: Integer; cdecl; external ''c'' name ''read_value'';'#10
    + 'procedure Empty; assembler; nostackframe; asm end;'#10
    + 'begin Operator := ''value''; WriteLn(Operator) end.');
  WriteTextFile(FRuleFile, Header + 'rule Source info; begin for f in files do begin '
    + 'for t in f.tokens do if (t.text = ''nostackframe'') or (t.text = ''Operator'') '
    + 'then report(t, t.text); for n in f.nodes do begin '
    + 'if n.kind = ''function'' then report(n, n.name); '
    + 'if (n.name = ''Item'') or (n.name = ''Other'') then report(n, n.name + n.typeName); '
    + 'if (n.name = ''IWorker'') or (n.name = ''TNode'') then report(n, n.kind); '
    + 'end end end; end.');
  Text := Query(['lint']);
  Expect<Boolean>(Pos('[Team.Source] ReadValue', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('[Team.Source] nostackframe', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('[Team.Source] ItemTMap<string, Integer>.TKey', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('[Team.Source] OtherTMap<string, Integer>.TKey', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('[Team.Source] object', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('[Team.Source] interface', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('9 findings', Text) > 0).ToBe(True);
end;

procedure TLWPTLintE2E.SetupTests;
begin
  Test('no implicit rules and versioned empty results', TestNoRules);
  Test('strict selectors narrow the effective analysis inventory', TestSelection);
  Test('protect redirected storage across distinct member roots', TestWorkspaceInventory);
  Test('selectors and findings retain native path identities and valid JSON', TestSelectorEncoding);
  Test('escaped identifiers keep their spelling and do not increase nesting', TestEscapedNames);
  Test('root policy, local additions, severity overrides and opt-out', TestPolicy);
  Test('typed syntax, child relationships, positions and deterministic output', TestAST);
  Test('directives, tokens and includes retain source locations', TestDirectives);
  Test('cross-file aggregation and ruleset reload', TestAggregate);
  Test('explicit recommended policy distinguishes qualified calls', TestRecommended);
  Test('analysis fails on bad syntax or unavailable include context', TestSyntax);
  Test('configuration, schema versions and grammar are checked', TestInvalidPolicy);
  Test('rules have no I/O, process or compiler capabilities', TestSandbox);
  Test('runtime failure discards partial output and bounds resources', TestBudget);
  Test('real FPC declaration forms keep original tokens', TestFCLForms);
end;

begin
  if GetEnvironmentVariable('LINT_COMPILER_MARKER') <> '' then
  begin
    WriteTextFile(GetEnvironmentVariable('LINT_COMPILER_MARKER'), 'unexpected invocation');
    Halt(2);
  end;
  TestRunnerProgram.AddSuite(TLWPTLintE2E.Create('lint'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

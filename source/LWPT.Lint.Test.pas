{ Rules are parsed once and evaluated against immutable inputs. }
program LWPT.Lint.Test;

{$I Shared.inc}

uses
  Classes,
  SysUtils,

  LWPT.Analysis.JSON,
  LWPT.Analysis.Scope,
  LWPT.Core,
  LWPT.Lint,
  LWPT.Lint.Language,
  LWPT.Lint.Model,
  LWPT.Lint.Runtime,
  TestingPascalLibrary,
  TestingPascalLibrary.FileSystem,
  Tests.Scratch;

type
  TLWPTLintTests = class(TTestSuite)
  private
    FRoot: string;
    function Evaluate(const ABody: string): TLWPTLintReport;
    procedure Reject(const ABody, AReason: string; const ANamesRule: Boolean = True);
    function LintTree(const ASelector: string; const AMaxItems: Integer): string;
    function SmallestLimit(const ASelector: string): Integer;
  protected
    procedure BeforeAll; override;
    procedure AfterAll; override;
  public
    procedure SetupTests; override;
    procedure TestSemantics;
    procedure TestTypeErrors;
    procedure TestNoCapabilities;
    procedure TestRunLimits;
    procedure TestRuleShares;
    procedure TestReleasedSyntax;
    procedure TestReleasedIncludes;
    procedure TestSyntaxLimits;
  end;

const
  ModuleCount = 8;

function TLWPTLintTests.Evaluate(const ABody: string): TLWPTLintReport;
var
  Files: TFPList;
  Source: TLWPTAnalysisFile;
  RuleSet: TLWPTLintRuleSet;
  Engine: TLWPTLintInterpreter;
  Rule: TLWPTLintRule;
  A, B: TLWPTLintFile;
begin
  RuleSet := ParseLintRules('ruleset Local version 1 ast 1;'#10
    + 'rule Check warning;'#10 + ABody + #10'end.', 'style.rules');
  try
    Source := Default(TLWPTAnalysisFile);
    Source.RootRelativePath := 'a.pas';
    A := TLWPTLintFile.Create(Source);
    Source.RootRelativePath := 'b.pas';
    Source.ProjectIndex := 1;
    B := TLWPTLintFile.Create(Source);
    Files := TFPList.Create;
    Engine := TLWPTLintInterpreter.Create(Files);
    try
      Files.Add(A);
      Files.Add(B);
      for Rule in RuleSet.Rules do
      begin
        SetLength(Rule.Severity, 2);
        Rule.Severity[0] := Rule.DefaultSeverity;
      end;
      Engine.Run(RuleSet.Rules);
      Result := Engine.Report;
    finally
      Engine.Free;
      Files.Free;
      B.Free;
      A.Free;
    end;
  finally
    RuleSet.Free;
  end;
end;

procedure TLWPTLintTests.Reject(const ABody, AReason: string; const ANamesRule: Boolean);
var
  MessageText: string;
begin
  MessageText := '';
  try
    Evaluate(ABody);
  except
    on E: ELWPTLintError do MessageText := E.Message;
  end;
  Expect<Boolean>(Pos('style.rules:', MessageText) > 0).ToBe(ANamesRule);
  Expect<Boolean>(Pos(AReason, MessageText) > 0).ToBe(True);
end;

procedure TLWPTLintTests.TestSemantics;
var
  R: TLWPTLintReport;
  I: Integer;
begin
  for I := 1 to 2 do
  begin
    R := Evaluate('var n: integer; ok: boolean; s: string; begin '
      + 'for f in files do begin n := n + 1; s := s + f.path end; '
      + 'ok := sameText(s, ''A.PASb.pas'') and startsWith(s, ''a'') and endsWith(s, ''.pas''); '
      + 'for f in files do if applies(f) and ok and n = length(files) then '
      + 'report(f, ''it''''s '' + intToStr(n)) else report(f, ''wrong''); end; '
      + 'rule Other info; var n: integer; begin for f in files do '
      + 'if false and (2147483647 + 1 = 0) then report(f, ''wrong'') '
      + 'else report(f, intToStr(n)); end;');
    Expect<Integer>(R.RulesRun).ToBe(2);
    Expect<Integer>(Length(R.Findings)).ToBe(2);
    { Both rules share the round over the files that Other reports in. }
    Expect<string>(R.Findings[0].Message).ToBe('0');
    Expect<string>(R.Findings[1].Message).ToBe('it''s 2');
    Expect<Boolean>(R.Failed).ToBe(False);
  end;
end;

procedure TLWPTLintTests.TestTypeErrors;
begin
  Reject('begin if false then for f in files do report(f, f.typo) end;', 'unknown file property');
  Reject('var n: integer; begin n := true end;', 'expected integer');
  Reject('begin for f in files do f := 3 end;', 'read-only');
  Reject('begin report(''path'', ''check'') end;', 'expects a file');
  Reject('begin for f in files do begin end; report(f, ''a'') end;', 'unknown variable');
  Reject('begin end; rule check error; begin end;', 'duplicate rule');
  Reject('begin end; end. more', 'unexpected text');
end;

procedure TLWPTLintTests.TestNoCapabilities;
begin
  Reject('begin WriteLn(''never'') end;', 'unknown statement');
  Reject('begin if false then execute(''never'') end;', 'unknown statement');
  Reject('var s: string; begin s := GetEnvironmentVariable(''HOME'') end;', 'unknown rule function');
  Reject('begin if download(''local'') then begin end end;', 'unknown rule function');
  Reject('begin {$I other.rules} end;', 'expected an identifier');
end;

procedure TLWPTLintTests.TestRunLimits;
var
  S: string;
  I: Integer;
begin
  Reject('var n: integer; begin n := 2147483647 + 1 end;', 'integer overflow');
  Reject('begin if ' + StringOfChar('(', LintMaxDepth + 1) + 'true then begin end end;',
    'nesting budget');
  S := 'var s: string; begin s := ''abc'';';
  for I := 1 to 16 do S := S + 's := s + s;';
  Reject(S + 'end;', 'string size budget');
  S := 'var s: string; begin s := ''a'';';
  for I := 1 to 15 do S := S + 's := s + s;';
  Reject(S + 'for a in files do for b in files do '
    + 'if contains(s + s, s) then begin end end;', 'instruction budget');
  S := 'begin ';
  for I := 1 to 12 do S := S + 'for item' + IntToStr(I) + ' in files do ';
  Reject(S + 'report(item1, ''flood'') end;', 'diagnostic count budget');
end;

{ Every module includes the same fragment of code, so the fragment's nodes
  are spread over all of the trees. }
procedure TLWPTLintTests.BeforeAll;
var
  I: Integer;
begin
  inherited BeforeAll;
  FRoot := CreateUniqueTempDir('lint-syntax');
  ForceDirectories(FRoot + '/src');
  ForceDirectories(FRoot + '/wide');
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, '[package]'#10'name = "root"'#10'version = "1.0.0"'#10
    + 'units = ["src", "wide"]'#10'[analysis]'#10'include = ["*/*.inc"]'#10
    + '[lint]'#10'rulesets = ["team.rules"]'#10);
  for I := 1 to ModuleCount do
    WriteTextFile(FRoot + Format('/src/M%d.pas', [I]), Format('unit M%d;'#10'interface'#10
      + 'const'#10'{$I Shared.inc}'#10'  Own%0:d = %0:d + 1;'#10
      + 'procedure P%0:d(A: Integer);'#10'implementation'#10
      + 'procedure P%0:d(A: Integer);'#10'begin'#10'  if A > Own%0:d then WriteLn(A);'#10
      + 'end;'#10'end.'#10, [I]));
  WriteTextFile(FRoot + '/src/Shared.inc', '  Common = 1 + 2;'#10'  {$IFDEF NEVER}{$ENDIF}'#10);
end;

procedure TLWPTLintTests.AfterAll;
begin
  Expect<Boolean>(RemoveTempTree(FRoot)).ToBe(True);
  inherited AfterAll;
end;

{ One line per finding, or the message of the failure. }
function TLWPTLintTests.LintTree(const ASelector: string; const AMaxItems: Integer): string;
var
  Selectors: TStringList;
  Metadata: TLWPTAnalysisMetadata;
  Finding: TLWPTLintFinding;
begin
  Result := '';
  Selectors := TStringList.Create;
  try
    Selectors.Add(ASelector);
    try
      for Finding in AnalyzeLint(ResolveAnalysisScope(FRoot + '/' + MANIFEST_FILE), Selectors,
        Metadata, AMaxItems).Findings do
        Result := Result + Format('%s:%d:%d %s %s'#10,
          [Finding.Path, Finding.Line, Finding.Column, Finding.Rule, Finding.Message]);
    except
      on E: ELWPTLintError do Result := E.Message;
    end;
  finally
    Selectors.Free;
  end;
end;

function TLWPTLintTests.SmallestLimit(const ASelector: string): Integer;
var
  TooSmall, Middle: Integer;
begin
  TooSmall := 0;
  Result := LintMaxItems;
  while Result - TooSmall > 1 do
  begin
    Middle := TooSmall + (Result - TooSmall) div 2;
    if Pos('item budget', LintTree(ASelector, Middle)) > 0 then TooSmall := Middle
    else Result := Middle;
  end;
end;

procedure TLWPTLintTests.TestReleasedSyntax;
var
  Everything, Text: string;
  Limit: Integer;
begin
  WriteTextFile(FRoot + '/team.rules', 'ruleset Team version 1 ast 1;'#10
    + 'rule Total info; var nodes: integer; tokens: integer; seen: integer; words: integer; begin '
    + 'for f in files do begin nodes := nodes + length(f.nodes); tokens := tokens + length(f.tokens) end; '
    + 'for f in files do begin for n in f.nodes do seen := seen + 1; '
    + 'for t in f.tokens do if t.next.exists then words := words + 1 end; '
    + 'for f in files do if f.name = ''M1.pas'' then begin if (nodes = seen) and (nodes > 0) '
    + 'and (tokens = words + length(files)) then report(f, ''the counts agree'') '
    + 'else report(f, ''the counts differ'') end end;'#10
    + 'rule Links info; begin for f in files do for n in f.nodes do begin '
    + 'if n.kind = ''constant'' then report(n, n.name + '' in '' + n.parent.file.name); '
    + 'if n.kind = ''if'' then for c in n.children do report(c, c.kind) end end;'#10
    + 'rule Pairs info; begin for a in files do for n in a.nodes do if n.name = ''M1'' then '
    + 'for b in files do for d in b.directives do report(n, n.name + '' '' + d.name) end;'#10
    + 'end.');
  Everything := LintTree('src', LintMaxItems);
  Expect<Boolean>(Pos('src/M1.pas:1:1 Total the counts agree', Everything) > 0).ToBe(True);
  Expect<Boolean>(Pos('src/Shared.inc:1:3 Links Common in M8.pas', Everything) > 0).ToBe(True);
  Expect<Boolean>(Pos('src/M8.pas:10:8 Links binary', Everything) > 0).ToBe(True);
  { All eight modules in half of the space: most have to be built again. }
  Limit := 4 * SmallestLimit('src/M1.pas');
  Expect<string>(LintTree('src', Limit)).ToBe(Everything);
  { The last file still counts when the first ones are gone. }
  WriteTextFile(FRoot + '/src/Z.pas', 'unit Z; interface implementation begin if end.');
  Text := LintTree('src', Limit);
  Expect<Boolean>(DeleteFile(FRoot + '/src/Z.pas')).ToBe(True);
  Expect<Boolean>(Pos('src/Z.pas:', Text) = 1).ToBe(True);
  Expect<Boolean>(Pos('cannot construct Pascal AST', Text) > 0).ToBe(True);
end;

{ Building a module again repeats its includes. They count once against the
  8,192 that a run can open. }
procedure TLWPTLintTests.TestReleasedIncludes;
const
  Opens = 5000;
var
  Text: string;
  I: Integer;
begin
  WriteTextFile(FRoot + '/team.rules', 'ruleset Team version 1 ast 1;'#10
    + 'rule Units info; begin for f in files do for n in f.nodes do '
    + 'if n.kind = ''unit'' then report(n, n.name) end; end.');
  WriteTextFile(FRoot + '/wide/Empty.inc', #10);
  Text := 'unit Big;'#10'interface'#10;
  for I := 1 to Opens do Text := Text + '{$I Empty.inc}'#10;
  WriteTextFile(FRoot + '/wide/Big.pas', Text + 'implementation'#10'end.'#10);
  { This one needs the whole limit, so the first module has to go. }
  Text := 'unit Full;'#10'interface'#10'const'#10;
  for I := 1 to Opens do Text := Text + Format('  C%d = 1;'#10, [I]);
  WriteTextFile(FRoot + '/wide/Full.pas', Text + 'implementation'#10'end.'#10);
  Expect<string>(LintTree('wide', SmallestLimit('wide/Full.pas')))
    .ToBe('wide/Big.pas:1:6 Units Big'#10'wide/Full.pas:1:6 Units Full'#10);
end;

procedure TLWPTLintTests.TestSyntaxLimits;
var
  Text: string;
  Limit: Integer;
begin
  Expect<Integer>(LintMaxItems).ToBe(3000000);
  Expect<Integer>(LintMaxRebuilds).ToBe(20);
  WriteTextFile(FRoot + '/team.rules', 'ruleset Team version 1 ast 1;'#10
    + 'rule Again info; begin for a in files do for n in a.nodes do for b in files do '
    + 'for m in b.nodes do if m.kind = ''none'' then report(m, ''none'') end; end.');
  Limit := SmallestLimit('src/M1.pas');
  Expect<string>(LintTree('src/M1.pas', Limit)).ToBe('');
  Text := LintTree('src/M1.pas', Limit - 1);
  Expect<Boolean>(Pos('src/M1.pas: lint syntax item budget exceeded', Text) = 1).ToBe(True);
  Expect<Boolean>(Pos(IntToStr(Limit - 1) + ' tokens and tree entries', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('exclude this module from [analysis]', Text) > 0).ToBe(True);
  Text := LintTree('src', 3 * Limit);
  Expect<Boolean>(Pos('lint syntax work budget exceeded', Text) = 1).ToBe(True);
  Expect<Boolean>(Pos('loop over files less often', Text) > 0).ToBe(True);
  Expect<string>(LintTree('src', LintMaxItems)).ToBe('');
  { A comment has no entries, but reading it again is work. That holds for an
    include that is only read to find out where comments end. }
  WriteTextFile(FRoot + '/wide/Comment.inc', '{' + StringOfChar('x', 1024 * 1024) + '}');
  for Text in TStringArray.Create('{$I Comment.inc}', '{$IFDEF NEVER}{$I Comment.inc}{$ENDIF}') do
  begin
    WriteTextFile(FRoot + '/wide/Z.pas', 'unit Z; ' + Text + ' interface implementation end.');
    Expect<Boolean>(Pos('lint syntax work budget exceeded', LintTree('wide/Z.pas', 500)) = 1)
      .ToBe(True);
  end;
  Expect<Boolean>(DeleteFile(FRoot + '/wide/Z.pas')).ToBe(True);
  Expect<Boolean>(DeleteFile(FRoot + '/wide/Comment.inc')).ToBe(True);
end;

{ Searching 64 KiB for a text of 32 KiB counts as 16.8 million work units, and
  is quick because the first byte never matches. }
procedure TLWPTLintTests.TestRuleShares;
const
  Search = 'if contains(s + s, t) then begin end; ';
  { Two searches in each rule. }
  FewRules = 3;
  ManyRules = 25;

  function Text(const AName: Char): string;
  var
    I: Integer;
  begin
    Result := AName + ' := ''' + AName + '''; ';
    for I := 1 to 15 do Result := Result + AName + ' := ' + AName + ' + ' + AName + '; ';
  end;

  function Rule(const AName, AWork: string): string;
  var
    Variables: string;
    I: Integer;
  begin
    Variables := '';
    for I := 1 to 24 do Variables := Variables + 'v' + IntToStr(I) + ': string; ';
    Result := ' rule ' + AName + ' info; var s: string; t: string; ' + Variables + 'begin '
      + Text('s') + Text('t') + AWork + 'end;';
  end;

  function Rules(const ACount: Integer; const AWork: string): string;
  var
    I: Integer;
  begin
    Result := 'begin end;';
    for I := 1 to ACount do Result := Result + Rule('R' + IntToStr(I), AWork);
  end;

var
  Loops: string;
  I: Integer;
begin
  Expect<Integer>(Evaluate(Rules(FewRules, Search + Search)).RulesRun).ToBe(FewRules + 1);
  Reject(Rules(FewRules, Search + Search) + Rule('Runaway', Search + Search + Search),
    'Local.Runaway: instruction budget exceeded');
  { The rule that crosses a limit of the run need not be an expensive one. }
  Reject(Rules(ManyRules, Search + Search), 'instruction budget of all rules exceeded', False);
  { 1,024 texts of 32 KiB in each rule. }
  Loops := '';
  for I := 1 to 10 do Loops := Loops + 'for f' + IntToStr(I) + ' in files do ';
  Expect<Integer>(Evaluate(Rules(FewRules, Loops + 't := lowercase(s); ')).RulesRun)
    .ToBe(FewRules + 1);
  { A budget lasts for the rule, not for the file: 32 MiB, and 32 more. }
  Reject(Rules(1, Loops + 'begin t := lowercase(s); t := lowercase(t) end; '),
    'Local.R1: allocation budget exceeded');
  Reject(Rules(ManyRules + ManyRules, Loops + 't := lowercase(s); '),
    'allocation budget of all rules exceeded', False);
  { 128 rules may not each fill their variables. }
  Loops := '';
  for I := 1 to 24 do Loops := Loops + 'v' + IntToStr(I) + ' := lowercase(s + s); ';
  Reject(Rules(ManyRules + ManyRules, Loops), 'variable budget of all rules exceeded');
end;

procedure TLWPTLintTests.SetupTests;
begin
  Test('aggregate the selection and isolate slots per rule and invocation', TestSemantics);
  Test('type-check unreachable code and lexical scope', TestTypeErrors);
  Test('no calls outside the expression vocabulary', TestNoCapabilities);
  Test('bound arithmetic, nesting, memory and diagnostic output', TestRunLimits);
  Test('budget each rule on its own, and all of them together', TestRuleShares);
  Test('released syntax is the same when a rule reads it again', TestReleasedSyntax);
  Test('includes of a released module count once', TestReleasedIncludes);
  Test('bound the syntax in memory and the syntax built again', TestSyntaxLimits);
end;

begin
  TestRunnerProgram.AddSuite(TLWPTLintTests.Create(PROJECT_NAME + '.Lint'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

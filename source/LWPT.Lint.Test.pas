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
    procedure Reject(const ABody, AReason: string);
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
    procedure TestReleasedSyntax;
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

procedure TLWPTLintTests.Reject(const ABody, AReason: string);
var
  MessageText: string;
begin
  MessageText := '';
  try
    Evaluate(ABody);
  except
    on E: ELWPTLintError do MessageText := E.Message;
  end;
  Expect<Boolean>(Pos('style.rules:', MessageText) > 0).ToBe(True);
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
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, '[package]'#10'name = "root"'#10'version = "1.0.0"'#10
    + 'units = ["src"]'#10'[analysis]'#10'include = ["src/*.inc"]'#10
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
  RemoveTempTree(FRoot);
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
begin
  Result := 1;
  while Pos('item budget', LintTree(ASelector, Result)) > 0 do Inc(Result);
end;

procedure TLWPTLintTests.TestReleasedSyntax;
var
  Everything: string;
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
    + 'rule Pairs info; begin for a in files do for n in a.nodes do if n.kind = ''unit'' then '
    + 'for b in files do for d in b.directives do report(n, n.name + '' '' + d.name) end;'#10
    + 'end.');
  Everything := LintTree('src', LintMaxItems);
  Expect<Boolean>(Pos('src/M1.pas:1:1 Total the counts agree', Everything) > 0).ToBe(True);
  Expect<Boolean>(Pos('src/Shared.inc:1:3 Links Common in M8.pas', Everything) > 0).ToBe(True);
  Expect<Boolean>(Pos('src/M8.pas:10:8 Links binary', Everything) > 0).ToBe(True);
  { All of the modules in twice the space of one: most have to be built again. }
  Limit := 2 * SmallestLimit('src/M1.pas');
  Expect<string>(LintTree('src', Limit)).ToBe(Everything);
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
  Expect<Boolean>(Pos('exclude this one from [analysis]', Text) > 0).ToBe(True);
  Expect<Boolean>(Pos('lint syntax work budget exceeded', LintTree('src', 3 * Limit)) = 1)
    .ToBe(True);
  Expect<string>(LintTree('src', LintMaxItems)).ToBe('');
end;

procedure TLWPTLintTests.SetupTests;
begin
  Test('aggregate the selection and isolate slots per rule and invocation', TestSemantics);
  Test('type-check unreachable code and lexical scope', TestTypeErrors);
  Test('no calls outside the expression vocabulary', TestNoCapabilities);
  Test('bound arithmetic, nesting, memory and diagnostic output', TestRunLimits);
  Test('released syntax is the same when a rule reads it again', TestReleasedSyntax);
  Test('bound the syntax in memory and the syntax built again', TestSyntaxLimits);
end;

begin
  TestRunnerProgram.AddSuite(TLWPTLintTests.Create(PROJECT_NAME + '.Lint'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

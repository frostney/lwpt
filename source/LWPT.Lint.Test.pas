{ Rules are parsed once and evaluated against immutable inputs. }
program LWPT.Lint.Test;

{$I Shared.inc}

uses
  Classes,
  SysUtils,

  LWPT.Analysis.Scope,
  LWPT.Core,
  LWPT.Lint.Language,
  LWPT.Lint.Model,
  LWPT.Lint.Runtime,
  TestingPascalLibrary;

type
  TLWPTLintTests = class(TTestSuite)
  private
    function Evaluate(const ABody: string): TLWPTLintReport;
    procedure Reject(const ABody, AReason: string);
  public
    procedure SetupTests; override;
    procedure TestSemantics;
    procedure TestTypeErrors;
    procedure TestNoCapabilities;
    procedure TestRunLimits;
  end;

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
        Engine.Run(Rule);
      end;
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
    Expect<string>(R.Findings[0].Message).ToBe('it''s 2');
    Expect<string>(R.Findings[1].Message).ToBe('0');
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

procedure TLWPTLintTests.SetupTests;
begin
  Test('aggregate the selection and isolate slots per rule and invocation', TestSemantics);
  Test('type-check unreachable code and lexical scope', TestTypeErrors);
  Test('no calls outside the expression vocabulary', TestNoCapabilities);
  Test('bound arithmetic, nesting, memory and diagnostic output', TestRunLimits);
end;

begin
  TestRunnerProgram.AddSuite(TLWPTLintTests.Create(PROJECT_NAME + '.Lint'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

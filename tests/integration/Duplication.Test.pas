{ Duplication.Test — binary-level output, scope, and exit-code contract. }
program Duplication.Test;

{$mode delphi}{$H+}

uses
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.Scratch;

type
  TDuplicationIntegration = class(TTestSuite)
  private
    FRoot: string;
    procedure CreateProject(const AName, AConfiguration: string;
      const AExcludedThird: Boolean = False);
    function ProjectPath(const AName: string): string;
  protected
    procedure BeforeAll; override;
  public
    procedure SetupTests; override;
    procedure TestHumanReportIsReportOnlyByDefault;
    procedure TestJSONEnvelopeIsByteStable;
    procedure TestThresholdFailureUsesNonzeroExit;
    procedure TestSilentThresholdFailureReplaysReport;
    procedure TestInvalidMinimumIsActionable;
    procedure TestAnalysisExclusionRemovesFileFromScope;
    procedure TestSameNamedRuleOwners;
  end;

const
  SOURCE_ONE =
    'program One;'#10'var A, B, C: Integer;'#10'begin'#10
    + '  A := 1; B := A + 2; C := B * 3;'#10
    + '  if C > A then B := C - A;'#10
    + '  WriteLn(B);'#10'end.'#10;
  SOURCE_TWO =
    'program Two;'#10'var Left, Right, Total: Integer;'#10'begin'#10
    + '  Left := 11; Right := Left + 12; Total := Right * 13;'#10
    + '  if Total > Left then Right := Total - Left;'#10
    + '  WriteLn(Right);'#10'end.'#10;

function TDuplicationIntegration.ProjectPath(const AName: string): string;
begin
  Result := FRoot + '/' + AName;
end;

procedure TDuplicationIntegration.CreateProject(const AName,
  AConfiguration: string; const AExcludedThird: Boolean);
begin
  ForceDirectories(ProjectPath(AName) + '/source');
  WriteTextFile(ProjectPath(AName) + '/' + ChangeFileExt(
    ExtractFileName(LwptBinaryPath), '.toml'),
    '[package]'#10'name = "' + AName + '"'#10'version = "1.0.0"'#10
    + 'units = ["source"]'#10 + AConfiguration);
  WriteTextFile(ProjectPath(AName) + '/source/one.lpr', SOURCE_ONE);
  WriteTextFile(ProjectPath(AName) + '/source/two.lpr', SOURCE_TWO);
  if AExcludedThird then
    WriteTextFile(ProjectPath(AName) + '/source/excluded.lpr', SOURCE_ONE);
end;

procedure TDuplicationIntegration.BeforeAll;
begin
  FRoot := CreateScratchRoot('duplication-integration');
  SetLwptBinaryPath(ExpandFileName('build/lwpt'));
  RecursiveDelete(FRoot);
  ForceDirectories(FRoot);
  CreateProject('human', '[duplication]'#10'minimum-tokens = 25'#10);
  CreateProject('json', '[duplication]'#10'minimum-tokens = 25'#10);
  CreateProject('threshold', '[duplication]'#10'minimum-tokens = 25'#10
    + 'maximum-percent = 0'#10'[unknown-section]'#10'enabled = true'#10);
  CreateProject('invalid', '[duplication]'#10'minimum-tokens = 24'#10);
  CreateProject('excluded', '[analysis]'#10
    + 'exclude = ["source/excluded.lpr"]'#10'[duplication]'#10
    + 'minimum-tokens = 25'#10, True);
  CreateProject('paths', '[duplication.paths."source"]'#10
    + 'minimum-tokens = 25'#10'[duplication.paths."source/excluded.lpr"]'#10
    + 'exclude = true'#10, True);
end;

procedure TDuplicationIntegration.TestHumanReportIsReportOnlyByDefault;
var
  Result: TLwptResult;
begin
  Result := RunLwpt(['duplication'], ProjectPath('human'));
  Expect<Integer>(Result.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('Duplication:', Result.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('Clone 1:', Result.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('lwpt duplication: completed in ', Result.Stdout) = 0)
    .ToBe(True);
  Expect<Boolean>(Pos('lwpt duplication: completed in ', Result.Stderr) > 0)
    .ToBe(True);
end;

procedure TDuplicationIntegration.TestJSONEnvelopeIsByteStable;
var
  First, Second: TLwptResult;
begin
  First := RunLwpt(['duplication', '--json'], ProjectPath('json'));
  Second := RunLwpt(['duplication', '--json'], ProjectPath('json'));
  Expect<Integer>(First.ExitCode).ToBe(0);
  Expect<Integer>(Second.ExitCode).ToBe(0);
  Expect<string>(First.Stdout).ToBe(Second.Stdout);
  Expect<Boolean>(Pos('lwpt duplication: completed in ', First.Stdout) = 0)
    .ToBe(True);
  Expect<Boolean>(Pos('lwpt duplication: completed in ', First.Stderr) > 0)
    .ToBe(True);
  Expect<Boolean>((Trim(First.Stdout) <> '')
    and (Trim(First.Stdout)[Length(Trim(First.Stdout))] = '}')).ToBe(True);
  Expect<Boolean>(Pos('"schema":"lwpt.analysis"', First.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('"command":{"name":"duplication",'
    + '"schemaVersion":1}', First.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('"threshold":{"outcome":"not-configured"}',
    First.Stdout) > 0).ToBe(True);
end;

procedure TDuplicationIntegration.TestThresholdFailureUsesNonzeroExit;
var
  Result: TLwptResult;
begin
  Result := RunLwpt(['duplication'], ProjectPath('threshold'));
  Expect<Integer>(Result.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('exceeds configured maximum 0%', Result.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('lwpt duplication: failed after ', Result.Stderr) > 0)
    .ToBe(True);
end;

procedure TDuplicationIntegration.TestSilentThresholdFailureReplaysReport;
var
  CompletionPosition, EvidencePosition, WarningPosition: SizeInt;
  Result: TLwptResult;
begin
  Result := RunLwpt(['duplication', '--silent'], ProjectPath('threshold'));
  Expect<Integer>(Result.ExitCode).ToBe(1);
  Expect<string>(Result.Stdout).ToBe('');
  EvidencePosition := Pos('exceeds configured maximum 0%', Result.Stderr);
  WarningPosition := Pos('warning: unrecognised section [unknown-section]',
    Result.Stderr);
  CompletionPosition := Pos('lwpt duplication: failed after ', Result.Stderr);
  Expect<Boolean>(EvidencePosition > 0).ToBe(True);
  Expect<Boolean>(WarningPosition > 0).ToBe(True);
  Expect<Boolean>(EvidencePosition > WarningPosition).ToBe(True);
  Expect<Boolean>(CompletionPosition > EvidencePosition).ToBe(True);
end;

procedure TDuplicationIntegration.TestInvalidMinimumIsActionable;
var
  Result: TLwptResult;
begin
  Result := RunLwpt(['duplication'], ProjectPath('invalid'));
  Expect<Integer>(Result.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('minimum-tokens must be an integer of at least 25',
    Result.Stderr) > 0).ToBe(True);
end;

procedure TDuplicationIntegration.
  TestAnalysisExclusionRemovesFileFromScope;
var
  Result: TLwptResult;
begin
  Result := RunLwpt(['duplication', '--json'], ProjectPath('excluded'));
  Expect<Integer>(Result.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('"files":["source/one.lpr","source/two.lpr"]',
    Result.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('"file":"source/excluded.lpr"', Result.Stdout) = 0)
    .ToBe(True);
  Expect<Boolean>(Pos('"occurrences":[{"file":"source/one.lpr"',
    Result.Stdout) > 0).ToBe(True);
  Result := RunLwpt(['duplication', '--json'], ProjectPath('paths'));
  Expect<Integer>(Result.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('"files":["source/one.lpr","source/two.lpr"]',
    Result.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('"file":"source/excluded.lpr"', Result.Stdout) = 0)
    .ToBe(True);
  Expect<Boolean>(Pos('"duplication.paths.base","value":"."',
    Result.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('"duplication.paths[0].pattern","value":"source"',
    Result.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('"duplication.paths[0].minimum-tokens","value":"25"',
    Result.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('"duplication.paths[1].exclude","value":"true"',
    Result.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('"minimumTokens":25,"rule":"source"',
    Result.Stdout) > 0).ToBe(True);
end;

procedure TDuplicationIntegration.TestSameNamedRuleOwners;
const
  Rules = '[package]'#10'name = "same"'#10'version = "1.0.0"'#10
    + 'units = ["source"]'#10
    + '[duplication.paths."source"]'#10'minimum-tokens = %d'#10
    + '[health.paths."source"]'#10'max-file-cyclomatic = %d'#10;
var
  Root, Member, Manifest: string;
  Run: TLwptResult;

  procedure CheckOwners(const ACommand, ASetting: string;
    const ARootLimit, AMemberLimit: Integer);
  var
    Run: TLwptResult;
    Prefix: string;
  begin
    Run := RunLwpt([ACommand, '--json'], Root);
    Expect<Integer>(Run.ExitCode).ToBe(0);
    Prefix := '"' + ACommand + '.paths[0].' + ASetting + '","value":"';
    Expect<Boolean>(Pos(Prefix + IntToStr(ARootLimit) + '","owner":"."',
      Run.Stdout) > 0).ToBe(True);
    Expect<Boolean>(Pos(Prefix + IntToStr(AMemberLimit)
      + '","owner":"packages/child"', Run.Stdout) > 0).ToBe(True);
  end;

  procedure CheckLimits(const ARootLimit, AMemberLimit: Integer);
  begin
    WriteTextFile(Root + Manifest, Format(Rules, [ARootLimit, ARootLimit])
      + '[workspaces]'#10'include = ["packages/*"]'#10);
    WriteTextFile(Member + Manifest, Format(Rules, [AMemberLimit, AMemberLimit]));
    CheckOwners('duplication', 'minimum-tokens', ARootLimit, AMemberLimit);
    CheckOwners('health', 'max-file-cyclomatic', ARootLimit, AMemberLimit);
  end;

begin
  Root := ProjectPath('names');
  Member := Root + '/packages/child';
  Manifest := '/' + ChangeFileExt(ExtractFileName(LwptBinaryPath), '.toml');
  ForceDirectories(Root + '/source');
  ForceDirectories(Member + '/source');
  WriteTextFile(Root + '/source/one.lpr', SOURCE_ONE);
  WriteTextFile(Member + '/source/two.lpr', SOURCE_TWO);
  CheckLimits(25, 26);
  CheckLimits(26, 25);

  { One member owns every file. The aggregate and workspace failures
    share the same package name, limit, percentage and token totals. }
  DeleteFile(Root + '/source/one.lpr');
  WriteTextFile(Member + '/source/one.lpr', SOURCE_ONE);
  WriteTextFile(Root + Manifest, Format(Rules, [25, 25])
    + '[workspaces]'#10'include = ["packages/*"]'#10
    + '[duplication]'#10'maximum-percent = 0'#10);
  WriteTextFile(Member + Manifest, Format(Rules, [25, 25])
    + '[duplication]'#10'maximum-percent = 0'#10);
  Run := RunLwpt(['duplication', '--json'], Root);
  Expect<Integer>(Run.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('"owner":".","gateScope":"aggregate"',
    Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('"owner":"packages/child","gateScope":"workspace"',
    Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('aggregate \"same\" (.) duplication', Run.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('workspace \"same\" (packages/child) duplication',
    Run.Stdout) > 0).ToBe(True);
  Run := RunLwpt(['duplication'], Root);
  Expect<Integer>(Run.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('Policy aggregate "same" (.)', Run.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('Threshold: workspace "same" (packages/child)',
    Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('Threshold: aggregate "same" (.)', Run.Stdout) > 0)
    .ToBe(True);
end;

procedure TDuplicationIntegration.SetupTests;
begin
  Test('human output is report-only by default',
    TestHumanReportIsReportOnlyByDefault);
  Test('JSON uses the shared deterministic envelope',
    TestJSONEnvelopeIsByteStable);
  Test('configured maximum breach exits nonzero',
    TestThresholdFailureUsesNonzeroExit);
  Test('silent maximum breach replays its stdout-only report before failure',
    TestSilentThresholdFailureReplaysReport);
  Test('invalid clone floor reports the supported minimum',
    TestInvalidMinimumIsActionable);
  Test('shared analysis exclusion removes files from duplication scope',
    TestAnalysisExclusionRemovesFileFromScope);
  Test('same-named projects retain distinct rule owners',
    TestSameNamedRuleOwners);
end;

begin
  TestRunnerProgram.AddSuite(TDuplicationIntegration.Create(
    'LWPT duplication CLI'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

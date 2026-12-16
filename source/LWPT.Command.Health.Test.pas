{ LWPT.Command.Health.Test — report, inheritance, and config contracts. }
program LWPT.Command.Health.Test;

{$I Shared.inc}

uses
  Classes,
  SysUtils,

  LWPT.Analysis.JSON,
  LWPT.Analysis.Scope,
  LWPT.Command.Health,
  LWPT.Core,
  LWPT.Health,
  LWPT.Manifest,
  TestingPascalLibrary,
  Tests.Scratch;

type
  THealthCommandTests = class(TTestSuite)
  private
    FRoot: string;
    procedure WriteText(const APath, AText: string);
  protected
    procedure BeforeAll; override;
    procedure AfterAll; override;
  public
    procedure SetupTests; override;
    procedure TestBuildsDeterministicSharedEnvelope;
    procedure TestWorkspaceInheritsAndCanReplaceLimits;
    procedure TestRejectsInvalidHealthLimits;
    procedure TestLimitsFollowDeclaringManifest;
    procedure TestCommandExclusions;
  end;

procedure THealthCommandTests.WriteText(const APath, AText: string);
var
  Stream: TFileStream;
begin
  ForceDirectories(ExtractFileDir(APath));
  Stream := TFileStream.Create(APath, fmCreate);
  try
    if AText <> '' then Stream.WriteBuffer(AText[1], Length(AText));
  finally
    Stream.Free;
  end;
end;

procedure THealthCommandTests.BeforeAll;
begin
  FRoot := CreateScratchRoot('health-command');
  WriteText(FRoot + '/lwpt.toml',
    '[package]'#10'name = "root"'#10'version = "1.0.0"'#10
    + 'units = ["source"]'#10
    + '[workspaces]'#10'include = ["packages/*"]'#10
    + '[health]'#10'max-routine-cyclomatic = 1'#10);
  WriteText(FRoot + '/source/root.pas',
    'unit RootUnit; interface implementation '#10
    + 'procedure Work; begin if A then B; end; end.');
  WriteText(FRoot + '/packages/child/lwpt.toml',
    '[package]'#10'name = "child"'#10'version = "1.0.0"'#10
    + 'units = ["source"]'#10);
  WriteText(FRoot + '/packages/child/source/child.pas',
    'unit ChildUnit; interface implementation '#10
    + 'procedure Work; begin A; end; end.');
end;

procedure THealthCommandTests.AfterAll;
begin
  RecursiveDelete(FRoot);
end;

procedure THealthCommandTests.TestBuildsDeterministicSharedEnvelope;
var
  Files: TLWPTHealthFileArray;
  FirstHuman, FirstJSON, SecondHuman, SecondJSON: string;
  Violations: TLWPTHealthViolationArray;
begin
  WriteText(FRoot + '/packages/child/lwpt.toml',
    '[package]'#10'name = "child"'#10'version = "1.0.0"'#10
    + 'units = ["source"]'#10);
  BuildHealthReport(FRoot + '/lwpt.toml', False, FirstHuman, FirstJSON,
    Files, Violations);
  BuildHealthReport(FRoot + '/lwpt.toml', False, SecondHuman, SecondJSON,
    Files, Violations);
  Expect<string>(FirstHuman).ToBe(SecondHuman);
  Expect<string>(FirstJSON).ToBe(SecondJSON);
  Expect<Boolean>(Pos('"schema":"' + ANALYSIS_ENVELOPE_SCHEMA + '"',
    FirstJSON) > 0).ToBe(True);
  Expect<Boolean>(Pos('"command":{"name":"health","schemaVersion":1}',
    FirstJSON) > 0).ToBe(True);
  Expect<Boolean>(Pos('"mode":"complexity-only"', FirstJSON) > 0)
    .ToBe(True);
end;

procedure THealthCommandTests.TestWorkspaceInheritsAndCanReplaceLimits;
var
  Files: TLWPTHealthFileArray;
  HumanReport, JSONReport: string;
  Violations: TLWPTHealthViolationArray;
begin
  WriteText(FRoot + '/packages/child/lwpt.toml',
    '[package]'#10'name = "child"'#10'version = "1.0.0"'#10
    + 'units = ["source"]'#10);
  Expect<Boolean>(BuildHealthReport(FRoot + '/lwpt.toml', False,
    HumanReport, JSONReport, Files, Violations)).ToBe(False);
  Expect<Integer>(Length(Violations)).ToBe(1);
  Expect<string>(Violations[0].ProjectName).ToBe('root');

  WriteText(FRoot + '/packages/child/lwpt.toml',
    '[package]'#10'name = "child"'#10'version = "1.0.0"'#10
    + 'units = ["source"]'#10
    + '[health]'#10'max-routine-cyclomatic = 0'#10);
  BuildHealthReport(FRoot + '/lwpt.toml', False, HumanReport, JSONReport,
    Files, Violations);
  Expect<Integer>(Length(Violations)).ToBe(2);
  Expect<string>(Violations[1].ProjectName).ToBe('root');
  Expect<string>(Violations[0].ProjectName).ToBe('child');
end;

function RejectsManifest(const APath, AHealth: string): Boolean;
var
  Manifest: TManifest;
  Stream: TFileStream;
  Text: string;
begin
  Text := '[package]'#10'name = "bad"'#10'version = "1.0.0"'#10
    + '[health]'#10 + AHealth + #10;
  Stream := TFileStream.Create(APath, fmCreate);
  try
    Stream.WriteBuffer(Text[1], Length(Text));
  finally
    Stream.Free;
  end;
  Result := False;
  try
    Manifest := LoadManifest(APath);
    if Manifest.Name = '' then Result := False;
  except
    on EManifestError do Result := True;
  end;
end;

procedure THealthCommandTests.TestLimitsFollowDeclaringManifest;
const
  Source = 'unit Example; interface implementation '
    + 'procedure Work; begin if A then B; end; end.';
  Child = '[package]'#10'name = "child"'#10'units = ["src"]'#10;
var
  Path, Root, Human, JSON: string;
  Files: TLWPTHealthFileArray;
  Violations: TLWPTHealthViolationArray;
begin
  Root := FRoot + '/limits/';
  Path := Root + MANIFEST_FILE;
  WriteText(Path, '[package]'#10'name = "owner"'#10
    + 'units = ["lib"]'#10'[workspaces]'#10'include = ["modules/*"]'#10
    + '[health]'#10'max-routine-cyclomatic = 1'#10
    + '[health.paths."modules/child/src/a.pas"]'#10
    + 'max-routine-cyclomatic = 2'#10
    + '[health.paths."modules/child/src"]'#10'max-routine-cyclomatic = 4'#10
    + '[health.paths."modules/*/src/*.pas"]'#10'max-routine-cyclomatic = 0'#10);
  WriteText(Root + 'lib/root.pas', Source);
  WriteText(Root + 'modules/child/' + MANIFEST_FILE, Child);
  WriteText(Root + 'modules/child/src/a.pas', Source);
  WriteText(Root + 'modules/child/src/b.pas', Source);
  Expect<Boolean>(BuildHealthReport(Path, False, Human, JSON, Files,
    Violations)).ToBe(False);
  Expect<Integer>(Length(Violations)).ToBe(2);
  Expect<string>(Violations[0].Path).ToBe('lib/root.pas');
  Expect<string>(Violations[0].Pattern).ToBe('');
  Expect<string>(Violations[1].Path).ToBe('modules/child/src/b.pas');
  Expect<string>(Violations[1].Pattern).ToBe('modules/*/src/*.pas');
  Expect<Boolean>(Pos('health.paths[2].pattern', JSON) > 0).ToBe(True);
  Expect<Boolean>(Pos('"project":"child","name":"health.paths.base","value":"."',
    JSON) > 0).ToBe(True);
  Expect<Boolean>(Pos('rule "modules/*/src/*.pas"', Human) > 0).ToBe(True);
  Expect<Boolean>(Pos('"rule":"modules/*/src/*.pas"', JSON) > 0).ToBe(True);

  WriteText(Root + 'modules/child/' + MANIFEST_FILE, Child
    + '[health.paths."src/a.pas"]'#10'max-file-cognitive = 0'#10);
  BuildHealthReport(Path, False, Human, JSON, Files, Violations);
  Expect<Integer>(Length(Violations)).ToBe(2);
  Expect<string>(Violations[1].Path).ToBe('modules/child/src/a.pas');
  Expect<string>(Violations[1].Pattern).ToBe('src/a.pas');
  Expect<string>(Violations[1].LimitName).ToBe('max-file-cognitive');
  Expect<Boolean>(Pos('"project":"child","name":"health.paths.base",'
    + '"value":"modules/child"', JSON) > 0).ToBe(True);

  { The spelling can be identical in both manifests. }
  WriteText(Path, '[package]'#10'name = "owner"'#10
    + 'units = ["lib"]'#10'[workspaces]'#10'include = ["modules/*"]'#10
    + '[health.paths."src/a.pas"]'#10'max-file-cognitive = 0'#10);
  WriteText(Root + 'modules/child/' + MANIFEST_FILE, Child);
  BuildHealthReport(Path, False, Human, JSON, Files, Violations);
  Expect<Integer>(Length(Violations)).ToBe(0);
  Expect<Boolean>(Pos('"project":"child","name":"health.paths.base","value":"."',
    JSON) > 0).ToBe(True);
end;

procedure THealthCommandTests.TestCommandExclusions;
var
  Root: string;
  Scope: TLWPTAnalysisScope;
  Files: TLWPTAnalysisFileArray;
begin
  Root := FRoot + '/exclusions/';
  WriteText(Root + MANIFEST_FILE, '[package]'#10'name = "owner"'#10
    + 'units = ["src"]'#10'[analysis]'#10'exclude = ["src/common.pas"]'#10
    + '[health.paths."src/a.pas/"]'#10'exclude = false'#10
    + '[health.paths."src"]'#10'exclude = true'#10'max-file-cognitive = 3'#10
    + '[health.paths."src/common.pas"]'#10'exclude = false'#10
    + '[duplication.paths."src/a.pas"]'#10'exclude = true'#10);
  WriteText(Root + 'src/a.pas', '');
  WriteText(Root + 'src/b.pas', '');
  WriteText(Root + 'src/common.pas', '');
  Scope := ResolveAnalysisScope(Root + MANIFEST_FILE);
  Files := CommandFiles(Scope, acHealth);
  Expect<Integer>(Length(Files)).ToBe(1);
  Expect<string>(Files[0].RootRelativePath).ToBe('src/a.pas');
  Expect<Integer>(Files[0].Values[alsFileCognitive]).ToBe(3);
  Files := CommandFiles(Scope, acDuplication);
  Expect<Integer>(Length(Files)).ToBe(1);
  Expect<string>(Files[0].RootRelativePath).ToBe('src/b.pas');
  Expect<Integer>(Length(Scope.Files)).ToBe(2);
end;

procedure THealthCommandTests.TestRejectsInvalidHealthLimits;
begin
  Expect<Boolean>(RejectsManifest(FRoot + '/negative.toml',
    'max-file-cognitive = -1')).ToBe(True);
  Expect<Boolean>(RejectsManifest(FRoot + '/string.toml',
    'max-routine-cyclomatic = "ten"')).ToBe(True);
  Expect<Boolean>(RejectsManifest(FRoot + '/hotspot.toml',
    'max-hotspot-score = 101')).ToBe(True);
  Expect<Boolean>(RejectsManifest(FRoot + '/unknown.toml',
    'max-file-complexity = 10')).ToBe(True);
end;

procedure THealthCommandTests.SetupTests;
begin
  Test('builds deterministic human and shared-envelope JSON reports',
    TestBuildsDeterministicSharedEnvelope);
  Test('inherits root limits and lets workspaces replace them',
    TestWorkspaceInheritsAndCanReplaceLimits);
  Test('rejects invalid health limits', TestRejectsInvalidHealthLimits);
  Test('resolves per-field health limits from the declaring manifest',
    TestLimitsFollowDeclaringManifest);
  Test('keeps analysis exclusions separate and preserves shared exclusions',
    TestCommandExclusions);
end;

begin
  TestRunnerProgram.AddSuite(THealthCommandTests.Create(
    PROJECT_NAME + '.Command.Health'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

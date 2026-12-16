{ HealthGit.E2E.Test — CLI, local Git history, and threshold contracts. }
program HealthGit.E2E.Test;

{$mode delphi}{$H+}

uses
  Classes,
  SysUtils,

  fpjson,
  jsonparser,
  TestingPascalLibrary,
  Tests.GitFixture,
  Tests.LwptSubprocess,
  Tests.Scratch;

type
  THealthGitE2E = class(TTestSuite)
  private
    FGitRoot, FNonGitRoot, FWorktreeRoot: string;
    procedure RunGit(const AArguments: array of string);
    procedure WriteManifest(const ARoot: string;
      const AMaxFileCyclomatic: Integer = -1;
      const AMaxHotspotScore: Integer = -1; const ARules: string = '');
  protected
    procedure BeforeAll; override;
    procedure AfterAll; override;
  public
    procedure SetupTests; override;
    procedure TestGitHistoryProducesStableEnrichedJSON;
    procedure TestBatchSelection;
    procedure TestFollowPathspecs;
    procedure TestNonGitProjectDegradesToComplexityOnly;
    procedure TestHotspotThresholdRequiresGitHistory;
    procedure TestMatchingHotspotRule;
    procedure TestThresholdEqualityPassesAndExcessFails;
  end;

procedure THealthGitE2E.RunGit(const AArguments: array of string);
begin
  GitFixtureCommand(FGitRoot, AArguments);
end;

procedure THealthGitE2E.WriteManifest(const ARoot: string;
  const AMaxFileCyclomatic, AMaxHotspotScore: Integer; const ARules: string);
var
  Text: string;
begin
  Text := '[package]'#10'name = "health-e2e"'#10
    + 'version = "1.0.0"'#10'units = ["source"]'#10;
  if (AMaxFileCyclomatic >= 0) or (AMaxHotspotScore >= 0) then
  begin
    Text := Text + '[health]'#10;
    if AMaxFileCyclomatic >= 0 then
      Text := Text + 'max-file-cyclomatic = '
        + IntToStr(AMaxFileCyclomatic) + #10;
    if AMaxHotspotScore >= 0 then
      Text := Text + 'max-hotspot-score = '
        + IntToStr(AMaxHotspotScore) + #10;
  end;
  WriteTextFile(ARoot + '/' + ChangeFileExt(ExtractFileName(LwptBinaryPath),
    '.toml'), Text + ARules);
end;

procedure THealthGitE2E.BeforeAll;
var
  Index: Integer;
  Original, Copied: string;
begin
  FWorktreeRoot := ExpandFileName('.');
  SetLwptBinaryPath(ExpandFileName('build/lwpt'));
  FGitRoot := CreateScratchRoot('health-git-e2e');
  FNonGitRoot := CreateScratchRoot('health-nongit-e2e');
  RecursiveDelete(FGitRoot);
  RecursiveDelete(FNonGitRoot);
  ForceDirectories(FGitRoot + '/source');
  ForceDirectories(FNonGitRoot + '/source');
  WriteManifest(FGitRoot);
  WriteManifest(FNonGitRoot);
  WriteTextFile(FGitRoot + '/source/changed.pas',
    'unit Changed; interface implementation '#10
    + 'procedure Work; begin if A then B; end; end.');
  WriteTextFile(FGitRoot + '/source/stable.pas',
    'unit Stable; interface implementation '#10
    + 'procedure Work; begin A; end; end.');
  WriteTextFile(FNonGitRoot + '/source/demo.pas',
    'unit Demo; interface implementation '#10
    + 'procedure Work; begin if A then B; end; end.');

  { Exceed the small-scope cutoff and leave plenty of ordinary files
    alongside the rename and an edited copy of an unchanged source. }
  Original := 'unit Outside;'#10'interface'#10'implementation'#10;
  for Index := 1 to 16 do
  begin
    Original := Original + '{line ' + IntToStr(Index) + '}'#10;
    WriteTextFile(FGitRoot + '/source/f' + IntToStr(Index) + '.pas',
      'unit F' + IntToStr(Index) + '; interface implementation end.'#10);
  end;
  Original := Original + 'end.'#10;
  WriteTextFile(FGitRoot + '/outside.pas', Original);
  ForceDirectories(FGitRoot + '/source/reused.pas');
  WriteTextFile(FGitRoot + '/source/reused.pas/child', 'first'#10'second'#10);
  InitGitFixture(FGitRoot);
  RunGit(['add', '.']);
  RunGit(['commit', '-m', 'initial']);
  WriteTextFile(FGitRoot + '/source/changed.pas',
    'unit Changed; interface implementation '#10
    + 'procedure Work; begin if A and B then C; end; end.');
  Copied := StringReplace(Original, 'Outside', 'Copied', []);
  WriteTextFile(FGitRoot + '/source/copied.pas', Copied);
  RunGit(['rm', '-r', 'source/reused.pas']);
  WriteTextFile(FGitRoot + '/source/reused.pas',
    'unit Reused; interface implementation end.'#10);
  RunGit(['add', 'source/changed.pas', 'source/copied.pas', 'source/reused.pas']);
  RunGit(['commit', '-m', 'change complexity']);
  RunGit(['mv', 'source/stable.pas', 'source/renamed.pas']);
  RunGit(['commit', '-m', 'rename stable source']);
end;

procedure THealthGitE2E.TestBatchSelection;
var
  Trace: TStringList;
  Run: TLwptResult;
  Path, Line: string;
  Batched, Copied, Renamed, Reused: Boolean;
begin
  { Observe the executable through the same isolated Git environment as
    the other checks. The trace stays inside the private Git directory. }
  Path := FGitRoot + '/.git/health-trace';
  Run := GitFixtureQuery(['health', '--hotspots', '--json'], FGitRoot,
    ['GIT_TRACE=' + Path]);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Trace := TStringList.Create;
  try
    Trace.LoadFromFile(Path);
    Batched := False;
    Copied := False;
    Renamed := False;
    Reused := False;
    for Line in Trace do
    begin
      if (Pos('--numstat', Line) > 0) and (Pos('source/f1.pas', Line) > 0)
        and (Pos('source/f16.pas', Line) > 0) then Batched := True;
      if Pos('--follow', Line) = 0 then Continue;
      Expect<Integer>(Pos('source/f', Line)).ToBe(0);
      if Pos('source/copied.pas', Line) > 0 then Copied := True;
      if Pos('source/renamed.pas', Line) > 0 then Renamed := True;
      if Pos('source/reused.pas', Line) > 0 then Reused := True;
    end;
    Expect<Boolean>(Batched).ToBe(True);
    Expect<Boolean>(Copied).ToBe(True);
    Expect<Boolean>(Renamed).ToBe(True);
    Expect<Boolean>(Reused).ToBe(True);
  finally
    Trace.Free;
  end;
end;

function ChangedLinesFor(const AText, APath: string): Integer;
var
  Document, Files: TJSONData;
  Index: Integer;
begin
  Document := GetJSON(AText);
  try
    Files := Document.GetPath('payload.files');
    for Index := 0 to Files.Count - 1 do
      if Files.Items[Index].GetPath('path').AsString = APath then
        Exit(Files.Items[Index].GetPath('changedLines').AsInteger);
    Result := -1;
  finally
    Document.Free;
  end;
end;

procedure THealthGitE2E.TestGitHistoryProducesStableEnrichedJSON;
var
  FirstRun, SecondRun: TLwptResult;
begin
  FirstRun := GitFixtureQuery(['health', '--hotspots', '--json'], FGitRoot);
  SecondRun := GitFixtureQuery(['health', '--hotspots', '--json'], FGitRoot);
  Expect<Integer>(FirstRun.ExitCode).ToBe(0);
  Expect<string>(FirstRun.Stdout).ToBe(SecondRun.Stdout);
  Expect<Boolean>(Pos('lwpt health: completed in ', FirstRun.Stdout) = 0)
    .ToBe(True);
  Expect<Boolean>(Pos('lwpt health: completed in ', FirstRun.Stderr) > 0)
    .ToBe(True);
  Expect<Boolean>((Trim(FirstRun.Stdout) <> '')
    and (Trim(FirstRun.Stdout)[Length(Trim(FirstRun.Stdout))] = '}'))
    .ToBe(True);
  Expect<Boolean>(Pos('"mode":"git-enriched"', FirstRun.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('"historyCommits":100', FirstRun.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('source/renamed.pas', FirstRun.Stdout) > 0).ToBe(True);
  { Twenty original lines plus one replacement (one added, one deleted). }
  Expect<Integer>(ChangedLinesFor(FirstRun.Stdout, 'source/copied.pas')).ToBe(22);
  { The original pathspec sees both lines of the old child twice. }
  Expect<Integer>(ChangedLinesFor(FirstRun.Stdout, 'source/reused.pas')).ToBe(5);
  Expect<Integer>(Pos('"changedLines":0', FirstRun.Stdout)).ToBe(0);
end;

procedure THealthGitE2E.TestFollowPathspecs;
var
  Root: string;
  Index: Integer;

  procedure Check(const ASetting: string);
  var
    Run: TLwptResult;
  begin
    WriteManifest(Root);
    Run := GitFixtureQuery(['health', '--hotspots', '--json'], Root, [ASetting]);
    Expect<Integer>(Run.ExitCode).ToBe(0);
    Expect<Boolean>(Pos('"mode":"complexity-only"', Run.Stdout) > 0).ToBe(True);
    Expect<Boolean>(Pos('Git history could not be read consistently', Run.Stdout) > 0)
      .ToBe(True);
    WriteManifest(Root, -1, 100);
    Run := GitFixtureQuery(['health', '--json'], Root, [ASetting]);
    Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
    Expect<Boolean>(Pos('Git enrichment is unavailable', Run.Stderr) > 0).ToBe(True);
  end;

begin
  { No path may need a separate follow query in the batch. A rename
    or copy would mask a difference in Git's pathspec handling. }
  Root := CreateScratchRoot('health-pathspecs');
  try
    ForceDirectories(Root + '/source');
    for Index := 1 to 12 do
      WriteTextFile(Root + '/source/f' + IntToStr(Index) + '.pas',
        'unit F' + IntToStr(Index) + '; interface implementation end.'#10);
    InitGitFixture(Root);
    GitFixtureCommand(Root, ['add', '.']);
    GitFixtureCommand(Root, ['commit', '-m', 'ordinary files']);
    Check('GIT_GLOB_PATHSPECS=1');
    Check('GIT_ICASE_PATHSPECS=1');
  finally
    CleanGitFixture(Root);
    RecursiveDelete(Root);
  end;
end;

procedure THealthGitE2E.TestNonGitProjectDegradesToComplexityOnly;
var
  Run: TLwptResult;
begin
  Run := GitFixtureQuery(['health', '--hotspots', '--json'], FNonGitRoot,
    ['GIT_CEILING_DIRECTORIES=' + FWorktreeRoot]);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('"mode":"complexity-only"', Run.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('Git history unavailable', Run.Stdout) > 0).ToBe(True);
end;

procedure THealthGitE2E.TestThresholdEqualityPassesAndExcessFails;
var
  Run: TLwptResult;
begin
  WriteManifest(FNonGitRoot, 2);
  Run := GitFixtureQuery(['health', '--json'], FNonGitRoot);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('"outcome":"passed"', Run.Stdout) > 0).ToBe(True);

  WriteManifest(FNonGitRoot, 1);
  Run := GitFixtureQuery(['health', '--json'], FNonGitRoot);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('"outcome":"failed"', Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('max-file-cyclomatic', Run.Stdout) > 0).ToBe(True);
end;

procedure THealthGitE2E.TestHotspotThresholdRequiresGitHistory;
var
  Run: TLwptResult;
begin
  WriteManifest(FNonGitRoot, -1, 10);
  Run := GitFixtureQuery(['health', '--json'], FNonGitRoot,
    ['GIT_CEILING_DIRECTORIES=' + FWorktreeRoot]);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('Git enrichment is unavailable', Run.Stderr) > 0)
    .ToBe(True);
end;

procedure THealthGitE2E.AfterAll;
begin
  CleanGitFixture(FGitRoot);
  RecursiveDelete(FGitRoot);
  RecursiveDelete(FNonGitRoot);
end;

procedure THealthGitE2E.TestMatchingHotspotRule;
const
  Limit = 'max-hotspot-score = 0'#10;
  Matching = '[health.paths."source/demo.pas"]'#10;
var
  Run: TLwptResult;

  function WithoutGit(const ARules: string): TLwptResult;
  begin
    WriteManifest(FNonGitRoot, -1, -1, ARules);
    Result := GitFixtureQuery(['health', '--json'], FNonGitRoot,
      ['GIT_CEILING_DIRECTORIES=' + FWorktreeRoot]);
  end;

begin
  try
    Run := WithoutGit('[health.paths."other"]'#10 + Limit);
    Expect<Integer>(Run.ExitCode).ToBe(0);
    Expect<Boolean>(Pos('"mode":"complexity-only"', Run.Stdout) > 0).ToBe(True);
    Run := WithoutGit(Matching + Limit + 'exclude = true'#10);
    Expect<Integer>(Run.ExitCode).ToBe(0);
    Expect<Boolean>(Pos('"mode":"complexity-only"', Run.Stdout) > 0).ToBe(True);
    Run := WithoutGit(Matching + Limit);
    Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
    Expect<Boolean>(Pos('Git enrichment is unavailable', Run.Stderr) > 0).ToBe(True);

    WriteManifest(FGitRoot, -1, -1,
      '[health.paths."source/changed.pas"]'#10 + Limit);
    Run := GitFixtureQuery(['health', '--json'], FGitRoot);
    Expect<Integer>(Run.ExitCode).ToBe(1);
    Expect<Boolean>(Pos('"mode":"git-enriched"', Run.Stdout) > 0).ToBe(True);
    Expect<Boolean>(Pos('"outcome":"failed"', Run.Stdout) > 0).ToBe(True);
    Expect<Boolean>(Pos('"rule":"source/changed.pas"', Run.Stdout) > 0).ToBe(True);
  finally
    WriteManifest(FGitRoot);
    WriteManifest(FNonGitRoot);
  end;
end;

procedure THealthGitE2E.SetupTests;
begin
  Test('reports deterministic JSON from rename-aware local Git history',
    TestGitHistoryProducesStableEnrichedJSON);
  Test('batches ordinary files and defers copies, renames and former directories',
    TestBatchSelection);
  Test('preserves follow failures under Git pathspec settings', TestFollowPathspecs);
  Test('degrades non-Git projects to complexity-only mode',
    TestNonGitProjectDegradesToComplexityOnly);
  Test('passes equality and fails only above configured thresholds',
    TestThresholdEqualityPassesAndExcessFails);
  Test('requires Git history for configured hotspot thresholds',
    TestHotspotThresholdRequiresGitHistory);
  Test('only included paths with a matching hotspot rule require history',
    TestMatchingHotspotRule);
end;

begin
  TestRunnerProgram.AddSuite(THealthGitE2E.Create('LWPT.Health Git E2E'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

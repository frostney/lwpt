{ HealthGit.E2E.Test — CLI, local Git history, and threshold contracts. }
program HealthGit.E2E.Test;

{$mode delphi}{$H+}

uses
  Process,
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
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
    procedure TestNonGitProjectDegradesToComplexityOnly;
    procedure TestHotspotThresholdRequiresGitHistory;
    procedure TestMatchingHotspotRule;
    procedure TestThresholdEqualityPassesAndExcessFails;
  end;

procedure THealthGitE2E.RunGit(const AArguments: array of string);
var
  ArgumentIndex, GitExitCode: Integer;
  ProcessInstance: TProcess;
begin
  ProcessInstance := TProcess.Create(nil);
  try
    ProcessInstance.Executable := 'git';
    ProcessInstance.Parameters.Add('-C');
    ProcessInstance.Parameters.Add(FGitRoot);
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

  RunGit(['init']);
  RunGit(['config', 'user.name', 'LWPT Test']);
  RunGit(['config', 'user.email', 'lwpt-test@example.invalid']);
  RunGit(['config', 'commit.gpgSign', 'false']);
  RunGit(['add', '.']);
  RunGit(['commit', '-m', 'initial']);
  WriteTextFile(FGitRoot + '/source/changed.pas',
    'unit Changed; interface implementation '#10
    + 'procedure Work; begin if A and B then C; end; end.');
  RunGit(['add', 'source/changed.pas']);
  RunGit(['commit', '-m', 'change complexity']);
  RunGit(['mv', 'source/stable.pas', 'source/renamed.pas']);
  RunGit(['commit', '-m', 'rename stable source']);
end;

procedure THealthGitE2E.TestGitHistoryProducesStableEnrichedJSON;
var
  FirstRun, SecondRun: TLwptResult;
begin
  FirstRun := RunLwpt(['health', '--hotspots', '--json'], FGitRoot);
  SecondRun := RunLwpt(['health', '--hotspots', '--json'], FGitRoot);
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
  Expect<Integer>(Pos('"changedLines":0', FirstRun.Stdout)).ToBe(0);
end;

procedure THealthGitE2E.TestNonGitProjectDegradesToComplexityOnly;
var
  Run: TLwptResult;
begin
  Run := RunLwpt(['health', '--hotspots', '--json'], FNonGitRoot,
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
  Run := RunLwpt(['health', '--json'], FNonGitRoot);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('"outcome":"passed"', Run.Stdout) > 0).ToBe(True);

  WriteManifest(FNonGitRoot, 1);
  Run := RunLwpt(['health', '--json'], FNonGitRoot);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('"outcome":"failed"', Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('max-file-cyclomatic', Run.Stdout) > 0).ToBe(True);
end;

procedure THealthGitE2E.TestHotspotThresholdRequiresGitHistory;
var
  Run: TLwptResult;
begin
  WriteManifest(FNonGitRoot, -1, 10);
  Run := RunLwpt(['health', '--json'], FNonGitRoot,
    ['GIT_CEILING_DIRECTORIES=' + FWorktreeRoot]);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('Git enrichment is unavailable', Run.Stderr) > 0)
    .ToBe(True);
end;

procedure THealthGitE2E.AfterAll;
{$IFDEF MSWINDOWS}
var
  Output: string;
{$ENDIF}
begin
  { Git for Windows marks loose objects read-only. Limit the attribute
    change to this suite's private repository before removing it. }
  {$IFDEF MSWINDOWS}
  if DirectoryExists(FGitRoot + '/.git/objects') then
    if RunChildCommand(FGitRoot, 'attrib.exe',
        ['-R', '.git\objects\*', '/S'], Output) <> 0 then
      raise Exception.Create('cannot clean fixture Git objects: ' + Output);
  {$ENDIF}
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
    Result := RunLwpt(['health', '--json'], FNonGitRoot,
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
    Run := RunLwpt(['health', '--json'], FGitRoot);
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

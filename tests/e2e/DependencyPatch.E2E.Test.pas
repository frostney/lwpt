{ Put a local fix through a real package install. Only network responses
  come from fixtures. Verify the committed bytes with the production CLI. }
program DependencyPatch.E2E.Test;

{$mode delphi}{$H+}

uses
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.Scratch,
  Tests.TarSynth;

type
  TArchivePatches = class(TTestSuite)
  private
    FProject, FFixtures, FTool, FRefs: string;
    procedure Advertise(const AVersion, ACommit, ABody: string);
    function Invoke(const AArgs: array of string; const AFail: Boolean = False): TLwptResult;
  public
    procedure SetupTests; override;
    procedure TestReplayAndUpgrade;
  end;

procedure TArchivePatches.Advertise(const AVersion, ACommit, ABody: string);
var
  Archive: string;
begin
  FRefs := FRefs + 'tag|v' + AVersion + '|' + ACommit + '|'#10;
  WriteTextFile(FFixtures + '/refs/leaf.refs', FRefs);
  Archive := FFixtures + '/archives/leaf/' + ACommit + '.tar.gz';
  ForceDirectories(ExtractFileDir(Archive));
  WriteBytesToFile(Archive, Gzip(BuildTar([
    MakeRegularFileEntry('leaf-' + AVersion + '/' + FTool + '.toml',
      BytesOf('[package]'#10'name = "leaf"'#10'version = "' + AVersion + '"'#10
        + 'units = ["src"]'#10)),
    MakeRegularFileEntry('leaf-' + AVersion + '/src/greeting.txt', BytesOf(ABody))])));
end;

function TArchivePatches.Invoke(const AArgs: array of string; const AFail: Boolean): TLwptResult;
begin
  Result := RunLwptTesting(AArgs, FProject, [
    UpperCase(FTool) + '_TEST_GIT_FIXTURE_DIR=' + FFixtures,
    UpperCase(FTool) + '_CACHE_DIR=' + FFixtures + '/cache']);
  if (Result.ExitCode <> 0) <> AFail then Fail(Result.Stdout + Result.Stderr);
end;

procedure TArchivePatches.TestReplayAndUpgrade;
var
  Root, State, FileName, Archive, Original, Published, Lock, Patch: string;
  Child: TLwptResult;
begin
  Root := CreateScratchRoot('patch-archive');
  FTool := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  FFixtures := Root + '/fixtures';
  FProject := Root + '/project';
  State := FProject + '/.' + FTool;
  FileName := State + '/modules/leaf/src/greeting.txt';
  Archive := State + '/archives/leaf-v1.0.0.tar.gz';
  WriteTextFile(FProject + '/' + FTool + '.toml', '[package]'#10
    + 'name = "app"'#10'version = "1.0.0"'#10'[dependencies]'#10
    + 'leaf = "fixture/leaf@^1.0.0"'#10);
  Advertise('1.0.0', StringOfChar('a', 40), 'hello'#10);
  Invoke(['install']);
  Original := ReadBinaryFile(Archive);
  Invoke(['patch', 'leaf']);
  WriteTextFile(State + '/edits/leaf/files/src/greeting.txt', 'bonjour'#10);
  Invoke(['patch', 'leaf', '--commit']);
  Expect<Boolean>(ReadBinaryFile(Archive) = Original).ToBe(True);
  Expect<string>(Trim(ReadBinaryFile(FileName))).ToBe('bonjour');
  RecursiveDelete(State + '/modules');
  Child := RunLwpt(['install', '--offline'], FProject);
  if Child.ExitCode <> 0 then Fail(Child.Stderr);
  Expect<string>(Trim(ReadBinaryFile(FileName))).ToBe('bonjour');
  Expect<Boolean>(ReadBinaryFile(Archive) = Original).ToBe(True);
  Child := RunLwpt(['install', '--frozen'], FProject);
  if Child.ExitCode <> 0 then Fail(Child.Stderr);

  Advertise('1.1.0', StringOfChar('b', 40), 'header'#10'hello'#10);
  Invoke(['update', 'leaf']);
  Published := ReadBinaryFile(FileName);
  Expect<string>(Trim(Published)).ToBe('header'#10'bonjour');
  Lock := ReadBinaryFile(FProject + '/' + FTool + '.lock');
  Patch := ReadBinaryFile(FProject + '/patches/leaf.patch');
  Archive := State + '/archives/leaf-v1.1.0.tar.gz';
  Original := ReadBinaryFile(Archive);
  Advertise('1.2.0', StringOfChar('c', 40), 'incompatible'#10);
  Child := Invoke(['update', 'leaf'], True);
  Expect<Boolean>(Pos('leaf', Child.Stderr) > 0).ToBe(True);
  Expect<Boolean>(Pos('hunk 1', Child.Stderr) > 0).ToBe(True);
  Expect<string>(ReadBinaryFile(FileName)).ToBe(Published);
  Expect<string>(ReadBinaryFile(FProject + '/' + FTool + '.lock')).ToBe(Lock);
  Expect<string>(ReadBinaryFile(FProject + '/patches/leaf.patch')).ToBe(Patch);
  Expect<Boolean>(ReadBinaryFile(Archive) = Original).ToBe(True);
  Child := RunLwpt(['install', '--frozen'], FProject);
  if Child.ExitCode <> 0 then Fail(Child.Stderr);
end;

procedure TArchivePatches.SetupTests;
begin
  Test('keeps the original archive, replays offline and rolls back a conflicting upgrade',
    TestReplayAndUpgrade);
end;

begin
  TestRunnerProgram.AddSuite(TArchivePatches.Create('archive patches'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

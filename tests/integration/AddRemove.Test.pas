{ AddRemove.Test — pins `lwpt add` / `lwpt remove` semantics (ADR-0019).

  Offline by design: the scratch project's dependency is a local path
  (vendor/leaf inside the project), so the install transaction never
  touches the network. Each test gets a FRESH scratch project
  (BeforeEach) and runs its own preconditions, so the cases are
  order-independent. The contract under test:

    add:
      1. Writes `name = "<spec>"` into [dependencies] (creating the
         section), preserves unrelated manifest lines, installs the
         dep, and records it in lwpt.lock.
      2. Re-adding the same name updates the entry in place.
      3. A failing install (nonexistent local path) leaves lwpt.toml
         byte-identical — install-before-write ordering.
      4. A URL source without --name is rejected before any work.
      5. A dep declared as a [dependencies.<name>] dotted table is a
         hard error ("edit manually"), never a duplicate insertion.
    remove:
      6. Deletes the entry, regenerates the lockfile without it, and
         prunes .lwpt/modules/<name>/ while the local SOURCE
         (vendor/leaf) survives untouched.
      7. An unknown name is a hard error. }

program AddRemove.Test;

{$mode delphi}{$H+}

uses
  Classes,
  SysUtils,

  LWPT.Core,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.Scratch;

const
  NestedBinary = PROJECT_NAME + '_NESTED_BINARY';
  NestedAdd = '--nested-add';
  TouchLock = '--touch-lock';
  EditMember = '--edit-member';
  StageSentinel = TMP_DIR + '/before-staging';

type
  TAddRemoveE2E = class(TTestSuite)
  private
    FScratch: string;
    function  ReadFileText(const APath: string): string;
    procedure SetupScratchProject;
  protected
    procedure BeforeAll; override;
    procedure BeforeEach; override;
  public
    procedure SetupTests; override;
    procedure TestManifestOwnership;
    procedure TestDevelopmentSpelling;
    procedure TestDevelopmentMoves;
    procedure TestDevelopmentRefusals;
    procedure TestAddWritesManifestLockAndModules;
    procedure TestAddSameNameUpdatesInPlace;
    procedure TestAddFailedInstallLeavesManifestUntouched;
    procedure TestAddUrlWithoutNameIsRejected;
    procedure TestAddDottedTableFormIsRejected;
    procedure TestRemovePrunesModulesButKeepsLocalSource;
    procedure TestRemoveFailureRollsBackManifestAndCommittedGraph;
    procedure TestRemoveUnknownNameFails;
    procedure TestConcurrentAddKeepsWinningEdit;
    procedure TestConcurrentInstallKeepsWinningEdit;
    procedure TestChangedMember;
    procedure TestCaseSensitiveDirectories;
    procedure TestRemoveRefusesChangedLock;
  end;

function TAddRemoveE2E.ReadFileText(const APath: string): string;
var SL: TStringList;
begin
  SL := TStringList.Create;
  try
    SL.LoadFromFile(APath);
    Result := SL.Text;
  finally
    SL.Free;
  end;
end;

procedure TAddRemoveE2E.SetupScratchProject;
begin
  WriteTextFile(FScratch + '/lwpt.toml',
    '# scratch manifest — this comment must survive every edit'#10 +
    '[package]'#10 +
    'name = "addremove-e2e"'#10 +
    'version = "0.0.0"'#10 +
    'units = ["source"]'#10);

  WriteTextFile(FScratch + '/source/Dummy.pas',
    'unit Dummy;'#10 +
    '{$mode delphi}{$H+}'#10 +
    'interface'#10 +
    'implementation'#10 +
    'end.'#10);

  { The local dep `lwpt add` will install as a validated snapshot. The
    source stays independent and must never be pruned with that snapshot. }
  WriteTextFile(FScratch + '/vendor/leaf/lwpt.toml',
    '[package]'#10 +
    'name = "leaf"'#10 +
    'version = "0.1.0"'#10 +
    'units = ["source"]'#10);

  WriteTextFile(FScratch + '/vendor/leaf/source/Leaf.pas',
    'unit Leaf;'#10 +
    '{$mode delphi}{$H+}'#10 +
    'interface'#10 +
    'implementation'#10 +
    'end.'#10);
end;

procedure TAddRemoveE2E.BeforeAll;
begin
  FScratch := CreateScratchRoot('addremove-e2e');
  SetLwptBinaryPath(ExpandFileName('build/lwpt'));
end;

procedure TAddRemoveE2E.BeforeEach;
begin
  { Fresh project per test — no case depends on another's mutations. }
  RecursiveDelete(FScratch);
  ForceDirectories(FScratch);
  SetupScratchProject;
  RunLwpt(['install'], FScratch);
end;

procedure TAddRemoveE2E.TestManifestOwnership;
var
  R: TLwptResult;
  Target, Original, Saved, OldLock: string;

  procedure Recover;
  begin
    R := RunLwpt(['repair'], FScratch);
    if R.ExitCode <> 0 then Fail(R.Stderr);
    Expect<string>(ReadBinaryFile(FScratch + '/' + LOCKFILE)).ToBe(OldLock);
    Expect<Boolean>(DirectoryExists(FScratch + '/' + MODULES_DIR + '/leaf')).ToBe(False);
  end;

begin
  Target := FScratch + '/' + MANIFEST_FILE;
  Original := ReadBinaryFile(Target);
  OldLock := ReadBinaryFile(FScratch + '/' + LOCKFILE);
  R := RunLwptTesting(['add', '--dev', './vendor/leaf'], FScratch,
    [PROJECT_NAME + '_TEST_SAVE_BEFORE_MANIFEST=1']);
  if Pos('changed while planning', R.Stderr) = 0 then Fail(R.Stderr);
  Expect<Boolean>(Pos('# editor save', ReadBinaryFile(Target)) > 0).ToBe(True);
  Expect<Integer>(Pos('dev-dependencies', ReadBinaryFile(Target))).ToBe(0);
  Recover;

  WriteTextFile(Target, Original);
  R := RunLwptTesting(['add', '--dev', './vendor/leaf'], FScratch,
    [PROJECT_NAME + '_TEST_FAIL_REPLACE_CLEANUP=1']);
  if Pos('injected failure cleaning up', R.Stderr) = 0 then Fail(R.Stderr);
  Expect<string>(ReadBinaryFile(Target)).ToBe(Original);
  Expect<string>(ReadBinaryFile(FScratch + '/' + LOCKFILE)).ToBe(OldLock);
  Expect<Integer>(RunLwpt(['install', '--frozen'], FScratch).ExitCode).ToBe(0);
  R := RunLwptTesting(['add', '--dev', './vendor/leaf'], FScratch,
    [PROJECT_NAME + '_TEST_FAIL_AFTER_MANIFEST=1']);
  if Pos('injected failure after manifest', R.Stderr) = 0 then Fail(R.Stderr);
  Expect<string>(ReadBinaryFile(Target)).ToBe(Original);
  R := RunLwptTesting(['add', '--dev', './vendor/leaf'], FScratch,
    [PROJECT_NAME + '_TEST_FAIL_AFTER_MANIFEST=1',
     PROJECT_NAME + '_TEST_SAVE_AFTER_MANIFEST=1']);
  if Pos('injected failure after manifest', R.Stderr) = 0 then Fail(R.Stderr);
  Expect<Boolean>(Pos('# editor save', ReadBinaryFile(Target)) > 0).ToBe(True);
  Expect<Boolean>(Pos('dev-dependencies', ReadBinaryFile(Target)) > 0).ToBe(True);
  Recover;

  WriteTextFile(Target, Original);
  R := RunLwptTesting(['add', '--dev', './vendor/leaf'], FScratch,
    [PROJECT_NAME + '_TEST_HALT_AFTER_MANIFEST=1']);
  Expect<Integer>(R.ExitCode).ToBe(90);
  Recover;
  Expect<string>(ReadBinaryFile(Target)).ToBe(Original);
  R := RunLwptTesting(['add', '--dev', './vendor/leaf'], FScratch,
    [PROJECT_NAME + '_TEST_HALT_AFTER_MANIFEST=1']);
  Expect<Integer>(R.ExitCode).ToBe(90);
  Saved := Original + '# saved during downtime'#10;
  WriteTextFile(Target, Saved);
  Saved := ReadBinaryFile(Target);
  Recover;
  Expect<string>(ReadBinaryFile(Target)).ToBe(Saved);
end;

procedure TAddRemoveE2E.TestDevelopmentSpelling;
var
  R: TLwptResult;
  Target, Original, Saved: string;
begin
  Target := FScratch + '/' + MANIFEST_FILE;
  Original := ReadBinaryFile(Target);
  Saved := Original + '[notes]'#10'description = """sample:'#10
    + '[dev-dependencies]'#10'leaf = "./example"'#10'"""'#10
    + '[dev-dependencies]'#10'leaf = "./vendor/leaf"'#10;
  WriteTextFile(Target, Saved);
  Saved := ReadBinaryFile(Target);
  R := RunLwpt(['add', '--dev', './vendor/leaf'], FScratch);
  if Pos('manually', R.Stderr) = 0 then Fail(R.Stderr);
  Expect<string>(ReadBinaryFile(Target)).ToBe(Saved);
  WriteTextFile(Target, Original);
  R := RunLwpt(['add', '--name', 'Leaf', './vendor/leaf'], FScratch);
  if R.ExitCode <> 0 then Fail(R.Stderr);
  R := RunLwpt(['add', '--dev', './vendor/leaf'], FScratch);
  if R.ExitCode <> 0 then Fail(R.Stderr);
  Expect<Boolean>(Pos('Leaf = "./vendor/leaf"', ReadBinaryFile(Target)) > 0).ToBe(True);
  R := RunLwpt(['remove', 'LEAF'], FScratch);
  if R.ExitCode <> 0 then Fail(R.Stderr);
  Expect<Boolean>(DirectoryExists(FScratch + '/' + MODULES_DIR + '/Leaf')).ToBe(False);
  Expect<Boolean>(DirectoryExists(FScratch + '/' + MODULES_DIR + '/leaf')).ToBe(False);
end;

procedure TAddRemoveE2E.TestDevelopmentMoves;
var
  R: TLwptResult;
  Manifest, Original, Lock, Cfg, Target: string;
begin
  Target := FScratch + '/' + MANIFEST_FILE;
  R := RunLwpt(['add', './vendor/leaf'], FScratch);
  if R.ExitCode <> 0 then Fail(R.Stderr);
  R := RunLwpt(['add', '--dev', './vendor/leaf'], FScratch);
  if R.ExitCode <> 0 then Fail(R.Stderr);
  Manifest := ReadBinaryFile(Target);
  Expect<Boolean>(Pos('[dev-dependencies]', Manifest) > 0).ToBe(True);
  Expect<Boolean>(Pos('leaf = "./vendor/leaf"', Manifest)
    > Pos('[dev-dependencies]', Manifest)).ToBe(True);
  Expect<Boolean>(Pos('this comment must survive', Manifest) > 0).ToBe(True);
  Lock := ReadBinaryFile(FScratch + '/' + LOCKFILE);
  Cfg := ReadBinaryFile(FScratch + '/' + CFG_FILE);
  Expect<Integer>(Pos('dev-dependencies', Lock)).ToBe(0);
  R := RunLwpt(['install', '--frozen'], FScratch);
  if R.ExitCode <> 0 then Fail(R.Stderr);

  R := RunLwpt(['add', '--name', 'leaf', './missing'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<string>(ReadBinaryFile(Target)).ToBe(Manifest);
  Expect<string>(ReadBinaryFile(FScratch + '/' + LOCKFILE)).ToBe(Lock);
  Expect<string>(ReadBinaryFile(FScratch + '/' + CFG_FILE)).ToBe(Cfg);
  Expect<Boolean>(FileExists(FScratch + '/' + MODULES_DIR + '/leaf/source/Leaf.pas'))
    .ToBe(True);

  Original := ReadBinaryFile(FScratch + '/vendor/leaf/' + MANIFEST_FILE);
  WriteTextFile(FScratch + '/vendor/other/' + MANIFEST_FILE, Original);
  WriteTextFile(FScratch + '/vendor/other/source/Leaf.pas',
    'unit Leaf; interface const Moved = True; implementation end.');
  R := RunLwpt(['add', '--name', 'leaf', './vendor/other'], FScratch);
  if R.ExitCode <> 0 then Fail(R.Stderr);
  Manifest := ReadBinaryFile(Target);
  Expect<Boolean>(Pos('leaf = "./vendor/other"', Manifest) > 0).ToBe(True);
  Expect<Boolean>(Pos('leaf = "./vendor/other"', Manifest)
    < Pos('[dev-dependencies]', Manifest)).ToBe(True);
  Expect<Integer>(Pos('vendor/leaf', Manifest)).ToBe(0);
  Expect<Boolean>(Pos('Moved', ReadBinaryFile(FScratch + '/' + MODULES_DIR
    + '/leaf/source/Leaf.pas')) > 0).ToBe(True);
  R := RunLwpt(['add', './vendor/leaf', '--dev'], FScratch);
  if R.ExitCode <> 0 then Fail(R.Stderr);
  R := RunLwpt(['remove', 'leaf'], FScratch);
  if R.ExitCode <> 0 then Fail(R.Stderr);
  Expect<Integer>(Pos('leaf =', ReadBinaryFile(Target))).ToBe(0);
  Expect<Boolean>(DirectoryExists(FScratch + '/' + MODULES_DIR + '/leaf')).ToBe(False);
  Expect<string>(ReadBinaryFile(FScratch + '/vendor/leaf/' + MANIFEST_FILE)).ToBe(Original);
end;

procedure TAddRemoveE2E.TestDevelopmentRefusals;
var
  Original, Target, Lock: string;

  procedure Refuse(const ABody, AReason: string);
  var
    Before: string;
    R: TLwptResult;
  begin
    WriteTextFile(Target, Original + ABody);
    Before := ReadBinaryFile(Target);
    R := RunLwpt(['add', './vendor/leaf'], FScratch);
    Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
    if Pos(AReason, LowerCase(R.Stderr)) = 0 then Fail(R.Stderr);
    Expect<string>(ReadBinaryFile(Target)).ToBe(Before);
    Expect<string>(ReadBinaryFile(FScratch + '/' + LOCKFILE)).ToBe(Lock);
    Expect<Boolean>(DirectoryExists(FScratch + '/' + MODULES_DIR + '/leaf')).ToBe(False);
  end;

begin
  Target := FScratch + '/' + MANIFEST_FILE;
  Original := ReadBinaryFile(Target);
  Lock := ReadBinaryFile(FScratch + '/' + LOCKFILE);
  Refuse('[dev-dependencies]'#10'leaf = "./vendor/leaf" # pinned'#10, 'manually');
  Refuse('[dev-dependencies]'#10'# pinned'#10'leaf = "./vendor/leaf"'#10, 'manually');
  Refuse('[dev-dependencies]'#10'leaf = { source = "./vendor/leaf", '
    + 'exclude = ["docs/**"] }'#10, 'manually');
  Refuse('[dev-dependencies.leaf]'#10'source = "./vendor/leaf"'#10, 'manually');
  Refuse('[dependencies]'#10'leaf = "./vendor/leaf"'#10
    + '[dev-dependencies]'#10'LEAF = "./vendor/leaf"'#10, 'duplicate');
  Refuse('[dev-dependencies]'#10'leaf = 42'#10, 'string or table');
  Refuse('[notes]'#10'description = """usage:'#10'[dependencies]'#10'"""'#10, 'manually');
end;

procedure TAddRemoveE2E.TestAddWritesManifestLockAndModules;
var
  R: TLwptResult;
  Manifest, Lock: string;
begin
  R := RunLwpt(['add', './vendor/leaf'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);

  Manifest := ReadFileText(FScratch + '/lwpt.toml');
  Expect<Boolean>(Pos('[dependencies]', Manifest) > 0).ToBe(True);
  Expect<Boolean>(Pos('leaf = "./vendor/leaf"', Manifest) > 0).ToBe(True);
  Expect<Boolean>(Pos('this comment must survive', Manifest) > 0).ToBe(True);

  Expect<Boolean>(DirectoryExists(FScratch + '/.lwpt/modules/leaf'))
    .ToBe(True);
  Lock := ReadFileText(FScratch + '/lwpt.lock');
  Expect<Boolean>(Pos('leaf', Lock) > 0).ToBe(True);
end;

procedure TAddRemoveE2E.TestAddSameNameUpdatesInPlace;
var
  R: TLwptResult;
  Manifest: string;
  First: Integer;
begin
  { precondition: leaf already added once }
  R := RunLwpt(['add', './vendor/leaf'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);

  R := RunLwpt(['add', './vendor/leaf'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('updated leaf', R.Stdout) > 0).ToBe(True);

  { exactly one leaf entry — the line was replaced, not duplicated }
  Manifest := ReadFileText(FScratch + '/lwpt.toml');
  First := Pos('leaf = "./vendor/leaf"', Manifest);
  Expect<Boolean>(First > 0).ToBe(True);
  Expect<Integer>(
    Pos('leaf = "./vendor/leaf"', Manifest, First + 1)).ToBe(0);
end;

procedure TAddRemoveE2E.TestAddFailedInstallLeavesManifestUntouched;
var
  Before, After: string;
  R: TLwptResult;
begin
  Before := ReadFileText(FScratch + '/lwpt.toml');
  R := RunLwpt(['add', './vendor/does-not-exist'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  After := ReadFileText(FScratch + '/lwpt.toml');
  Expect<Boolean>(Before = After).ToBe(True);
end;

procedure TAddRemoveE2E.TestAddUrlWithoutNameIsRejected;
var R: TLwptResult;
begin
  { rejected at name derivation — before any network/disk work }
  R := RunLwpt(['add', 'https://example.invalid/dist/x.tar.gz'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('--name', R.Stderr) > 0).ToBe(True);
end;

procedure TAddRemoveE2E.TestAddDottedTableFormIsRejected;
var
  Dir, Before, After: string;
  R: TLwptResult;
begin
  { A dep authored as a [dependencies.<name>] dotted table parses fine
    but is not textually editable. `lwpt add` of the same name must
    hard-error (duplicate-key corruption otherwise) and leave the
    manifest untouched. }
  Dir := FScratch + '/dotted';
  RecursiveDelete(Dir);
  WriteTextFile(Dir + '/lwpt.toml',
    '[package]'#10 +
    'name = "addremove-dotted"'#10 +
    'version = "0.0.0"'#10 +
    'units = ["source"]'#10 +
    #10 +
    '[dependencies.leaf]'#10 +
    'source = "./vendor/leaf"'#10);
  WriteTextFile(Dir + '/source/Dummy.pas',
    'unit Dummy;'#10 +
    '{$mode delphi}{$H+}'#10 +
    'interface'#10 +
    'implementation'#10 +
    'end.'#10);
  WriteTextFile(Dir + '/vendor/leaf/lwpt.toml',
    '[package]'#10 +
    'name = "leaf"'#10 +
    'version = "0.1.0"'#10 +
    'units = ["source"]'#10);
  WriteTextFile(Dir + '/vendor/leaf/source/Leaf.pas',
    'unit Leaf;'#10 +
    '{$mode delphi}{$H+}'#10 +
    'interface'#10 +
    'implementation'#10 +
    'end.'#10);

  Before := ReadFileText(Dir + '/lwpt.toml');
  R := RunLwpt(['add', './vendor/leaf'], Dir);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('manually', R.Stderr) > 0).ToBe(True);
  After := ReadFileText(Dir + '/lwpt.toml');
  Expect<Boolean>(Before = After).ToBe(True);
end;

procedure TAddRemoveE2E.TestRemovePrunesModulesButKeepsLocalSource;
var
  R: TLwptResult;
  Manifest, Lock: string;
begin
  { precondition: leaf installed via add }
  R := RunLwpt(['add', './vendor/leaf'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(DirectoryExists(FScratch + '/.lwpt/modules/leaf'))
    .ToBe(True);

  R := RunLwpt(['remove', 'leaf'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);

  Manifest := ReadFileText(FScratch + '/lwpt.toml');
  Expect<Integer>(Pos('leaf = ', Manifest)).ToBe(0);
  Expect<Boolean>(Pos('this comment must survive', Manifest) > 0).ToBe(True);

  Expect<Boolean>(DirectoryExists(FScratch + '/.lwpt/modules/leaf'))
    .ToBe(False);
  Lock := ReadFileText(FScratch + '/lwpt.lock');
  Expect<Integer>(Pos('leaf', Lock)).ToBe(0);

  { pruning removed the committed snapshot, never the local source tree }
  Expect<Boolean>(FileExists(FScratch + '/vendor/leaf/source/Leaf.pas'))
    .ToBe(True);
end;

procedure TAddRemoveE2E.TestRemoveFailureRollsBackManifestAndCommittedGraph;
var R: TLwptResult; ManifestBefore, LockBefore, CfgBefore: string;
begin
  R := RunLwpt(['add', './vendor/leaf'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  ManifestBefore := ReadFileText(FScratch + '/lwpt.toml');
  LockBefore := ReadFileText(FScratch + '/lwpt.lock');
  CfgBefore := ReadFileText(FScratch + '/lwpt.cfg');

  { The fault-injection seam exists only in the test-flavoured binary. }
  R := RunLwptTesting(['remove', 'leaf'], FScratch,
    [PROJECT_NAME + '_TEST_FAIL_AFTER_ORPHAN_RETAIN=1']);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<string>(ReadFileText(FScratch + '/lwpt.toml'))
    .ToBe(ManifestBefore);
  Expect<string>(ReadFileText(FScratch + '/lwpt.lock')).ToBe(LockBefore);
  Expect<string>(ReadFileText(FScratch + '/lwpt.cfg')).ToBe(CfgBefore);
  Expect<Boolean>(DirectoryExists(FScratch + '/.lwpt/modules/leaf'))
    .ToBe(True);
  Expect<Boolean>(FileExists(
    FScratch + '/.lwpt/modules/leaf/source/Leaf.pas')).ToBe(True);
  Expect<Boolean>(FileExists(
    FScratch + '/vendor/leaf/source/Leaf.pas')).ToBe(True);
end;

procedure TAddRemoveE2E.TestRemoveUnknownNameFails;
var R: TLwptResult;
begin
  R := RunLwpt(['remove', 'nope'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('no dependency named', R.Stderr) > 0).ToBe(True);
end;

procedure TAddRemoveE2E.TestChangedMember;
var
  Run: TLwptResult;
  OriginalLock, Member, Manifest: string;
begin
  Member := FScratch + '/packages/member/' + MANIFEST_FILE;
  Manifest := FScratch + '/' + MANIFEST_FILE;
  WriteTextFile(Member, '[package]'#10'name = "member"'#10'version = "1.0.0"'#10);
  WriteTextFile(FScratch + '/packages/member/source/test.txt', 'retained');
  WriteTextFile(Manifest, ReadFileText(Manifest)
    + '[workspaces]'#10'include = ["packages/*"]'#10
    + '[dependencies]'#10'member = { source = "./packages/member", '
    + 'exclude = ["' + MANIFEST_FILE + '"] }'#10);
  Run := RunLwpt(['install'], FScratch);
  if Run.ExitCode <> 0 then Fail(Run.Stderr);
  OriginalLock := ReadBinaryFile(FScratch + '/' + LOCKFILE);
  WriteTextFile(Manifest, ReadFileText(Manifest)
    + '[preinstall]'#10'edit = { command = "' + TomlEscape(ExpandFileName(ParamStr(0)))
    + '", args = ["' + EditMember + '"] }'#10);
  Run := RunLwpt(['install', '--frozen'], FScratch);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  if Pos('workspace manifest for "member" changed', Run.Stderr) = 0 then Fail(Run.Stderr);
  Expect<string>(ReadBinaryFile(FScratch + '/' + LOCKFILE)).ToBe(OriginalLock);
  WriteTextFile(Member, '[package]'#10'name = "member"'#10'version = "1.0.0"'#10);
  Run := RunLwpt(['install'], FScratch);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  if Pos('workspace manifest for "member" changed', Run.Stderr) = 0 then Fail(Run.Stderr);
  Expect<string>(ReadBinaryFile(FScratch + '/' + LOCKFILE)).ToBe(OriginalLock);
  Expect<Boolean>(DirectoryExists(FScratch + '/' + MODULES_DIR + '/member')).ToBe(True);
end;

procedure TAddRemoveE2E.TestCaseSensitiveDirectories;
var
  Root, Manifest, Locked: string;
  Run: TLwptResult;
begin
  Root := FScratch + '/packages/';
  WriteTextFile(Root + 'member/' + MANIFEST_FILE,
    '[package]'#10'name = "first"'#10'version = "1.0.0"'#10);
  if DirectoryExists(Root + 'Member') then
  begin
    Expect<Boolean>(PathsReferToSameObject(Root + 'Member',
      Root + 'member')).ToBe(True);
    WriteTextFile(Root + 'member/' + MANIFEST_FILE,
      ReadFileText(Root + 'member/' + MANIFEST_FILE)
      + '[dev-dependencies]'#10'leaf = "./vendor/leaf"'#10);
    WriteTextFile(Root + 'member/source/file.txt', 'keep');
    Manifest := FScratch + '/' + MANIFEST_FILE;
    WriteTextFile(Manifest, ReadFileText(Manifest)
      + '[workspaces]'#10'include = ["packages/*"]'#10
      + '[dependencies]'#10'first = { source = "./packages/Member", '
      + 'exclude = ["' + MANIFEST_FILE + '"] }'#10);
    Run := RunLwpt(['install'], FScratch);
    if Run.ExitCode <> 0 then Fail(Run.Stderr);
    Locked := ReadBinaryFile(FScratch + '/' + LOCKFILE);
    Expect<Boolean>(Pos('[package.leaf]', Locked) > 0).ToBe(True);
    Expect<Integer>(RunLwpt(['install', '--frozen'], FScratch).ExitCode).ToBe(0);
    Expect<Integer>(RunLwpt(['install', '--offline'], FScratch).ExitCode).ToBe(0);
    Exit;
  end;
  WriteTextFile(Root + 'Member/' + MANIFEST_FILE,
    '[package]'#10'name = "second"'#10'version = "1.0.0"'#10);
  Manifest := FScratch + '/' + MANIFEST_FILE;
  WriteTextFile(Manifest, ReadFileText(Manifest)
    + '[workspaces]'#10'include = ["packages/*"]'#10);
  Run := RunLwpt(['install'], FScratch);
  if Run.ExitCode <> 0 then Fail(Run.Stderr);
  Locked := ReadBinaryFile(FScratch + '/' + LOCKFILE);
  Expect<Boolean>(Pos('[package.first]', Locked) > 0).ToBe(True);
  Expect<Boolean>(Pos('[package.second]', Locked) > 0).ToBe(True);
  WriteTextFile(Root + 'Member/' + MANIFEST_FILE,
    '[package]'#10'name = "First"'#10'version = "1.0.0"'#10);
  Run := RunLwpt(['install'], FScratch);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<string>(ReadBinaryFile(FScratch + '/' + LOCKFILE)).ToBe(Locked);
end;

procedure TAddRemoveE2E.TestConcurrentInstallKeepsWinningEdit;
var
  R: TLwptResult;
  Manifest: string;
begin
  WriteTextFile(FScratch + '/vendor/second/' + MANIFEST_FILE,
    '[package]'#10'name = "second"'#10'version = "1.0.0"'#10);
  WriteTextFile(FScratch + '/' + MANIFEST_FILE,
    ReadFileText(FScratch + '/' + MANIFEST_FILE) + '[preinstall]'#10
    + 'edit = { command = "' + TomlEscape(ExpandFileName(ParamStr(0)))
    + '", args = ["' + NestedAdd + '"] }'#10);
  R := RunLwpt(['install'], FScratch, [NestedBinary + '=' + LwptBinaryPath]);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  if Pos('changed while planning', R.Stderr) = 0 then Fail(R.Stderr);
  Manifest := ReadFileText(FScratch + '/' + MANIFEST_FILE);
  Expect<Boolean>(Pos('[dev-dependencies]', Manifest) > 0).ToBe(True);
  Expect<Boolean>(Pos('[package.second]', ReadFileText(FScratch + '/' + LOCKFILE)) > 0).ToBe(True);
  Expect<string>(SHA256File(FScratch + '/' + CFG_FILE))
    .ToBe(Trim(ReadFileText(FScratch + '/winning-cfg')));
  Expect<Integer>(RunLwpt(['install', '--frozen'], FScratch).ExitCode).ToBe(0);
end;

procedure TAddRemoveE2E.TestConcurrentAddKeepsWinningEdit;
var
  R: TLwptResult;
  Manifest: string;
begin
  { The hook completes the second writer while the first has a plan but
    no lock. No sleeps, timing assumptions or network calls. }
  WriteTextFile(FScratch + '/vendor/second/' + MANIFEST_FILE,
    '[package]'#10'name = "second"'#10'version = "1.0.0"'#10);
  WriteTextFile(FScratch + '/' + MANIFEST_FILE,
    ReadFileText(FScratch + '/' + MANIFEST_FILE) + '[preinstall]'#10
    + 'edit = { command = "' + TomlEscape(ExpandFileName(ParamStr(0)))
    + '", args = ["' + NestedAdd + '"] }'#10);
  R := RunLwpt(['add', './vendor/leaf'], FScratch,
    [NestedBinary + '=' + LwptBinaryPath]);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('changed while planning', R.Stderr) > 0).ToBe(True);
  Expect<Boolean>(Pos('retry', R.Stderr) > 0).ToBe(True);
  Manifest := ReadFileText(FScratch + '/' + MANIFEST_FILE);
  Expect<Boolean>(Pos('second = "./vendor/second"', Manifest) > 0).ToBe(True);
  Expect<Integer>(Pos('leaf = ', Manifest)).ToBe(0);
  Expect<Boolean>(DirectoryExists(FScratch + '/' + MODULES_DIR + '/second')).ToBe(True);
  Expect<Boolean>(DirectoryExists(FScratch + '/' + MODULES_DIR + '/leaf')).ToBe(False);
  Expect<string>(SHA256File(FScratch + '/' + CFG_FILE))
    .ToBe(Trim(ReadFileText(FScratch + '/winning-cfg')));
  R := RunLwpt(['install', '--frozen'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  R := RunLwpt(['add', './vendor/leaf'], FScratch, [NestedBinary + '=' + LwptBinaryPath]);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Manifest := ReadFileText(FScratch + '/' + MANIFEST_FILE);
  Expect<Boolean>(Pos('second = "./vendor/second"', Manifest) > 0).ToBe(True);
  Expect<Boolean>(Pos('leaf = "./vendor/leaf"', Manifest) > 0).ToBe(True);
  R := RunLwpt(['install', '--frozen'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
end;

procedure TAddRemoveE2E.TestRemoveRefusesChangedLock;
var
  R: TLwptResult;
  Manifest, CfgHash: string;
begin
  R := RunLwpt(['add', './vendor/leaf'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Manifest := ReadFileText(FScratch + '/' + MANIFEST_FILE) + '[preinstall]'#10
    + 'edit = { command = "' + TomlEscape(ExpandFileName(ParamStr(0)))
    + '", args = ["' + TouchLock + '"] }'#10;
  WriteTextFile(FScratch + '/' + MANIFEST_FILE, Manifest);
  CfgHash := SHA256File(FScratch + '/' + CFG_FILE);
  R := RunLwpt(['remove', 'leaf'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos(LOCKFILE + ' changed while planning', R.Stderr) > 0).ToBe(True);
  Expect<string>(Trim(ReadBinaryFile(FScratch + '/' + StageSentinel)))
    .ToBe('untouched');
  Expect<Boolean>(Pos('# concurrent edit', ReadFileText(FScratch + '/' + LOCKFILE))
    > 0).ToBe(True);
  Expect<string>(SHA256File(FScratch + '/' + CFG_FILE)).ToBe(CfgHash);
  Expect<Boolean>(FileExists(FScratch + '/' + MODULES_DIR + '/leaf/source/Leaf.pas'))
    .ToBe(True);
  Expect<Boolean>(Pos('leaf = ', ReadFileText(FScratch + '/' + MANIFEST_FILE)) > 0)
    .ToBe(True);
end;

procedure TAddRemoveE2E.SetupTests;
begin
  Test('rollback and recovery preserve independent saves', TestManifestOwnership);
  Test('keep multiline examples and the original dependency spelling', TestDevelopmentSpelling);
  Test('development moves publish the source and role together', TestDevelopmentMoves);
  Test('lossy moves and duplicate declarations preserve committed state',
    TestDevelopmentRefusals);
  Test('add writes the manifest entry, lockfile, and modules tree',
    TestAddWritesManifestLockAndModules);
  Test('re-adding the same name updates the entry in place',
    TestAddSameNameUpdatesInPlace);
  Test('a failed install leaves lwpt.toml byte-identical',
    TestAddFailedInstallLeavesManifestUntouched);
  Test('a URL source without --name is rejected up front',
    TestAddUrlWithoutNameIsRejected);
  Test('a [dependencies.<name>] dotted-table dep is a hard error',
    TestAddDottedTableFormIsRejected);
  Test('remove prunes modules but never the local source',
    TestRemovePrunesModulesButKeepsLocalSource);
  Test('remove failure rolls back manifest lock cfg and pruned graph',
    TestRemoveFailureRollsBackManifestAndCommittedGraph);
  Test('removing an unknown name is a hard error',
    TestRemoveUnknownNameFails);
  Test('a winning add survives an overlapping writer and frozen verification',
    TestConcurrentAddKeepsWinningEdit);
  Test('plain install preserves an overlapping development edit',
    TestConcurrentInstallKeepsWinningEdit);
  Test('refuse preinstall changes to a filtered member manifest', TestChangedMember);
  Test('discover distinct member directories even when only case differs',
    TestCaseSensitiveDirectories);
  Test('a changed lock stops remove before pruning or publication',
    TestRemoveRefusesChangedLock);
end;

procedure RunOverlappingWriter;
var R: TLwptResult;
begin
  if FileExists('entered') then Exit;
  WriteTextFile(ExpandFileName('entered'), 'yes');
  SetLwptBinaryPath(GetEnvironmentVariable(NestedBinary));
  R := RunLwpt(['add', '--dev', './vendor/second'], GetCurrentDir);
  if R.ExitCode = 0 then
    WriteTextFile(ExpandFileName('winning-cfg'), SHA256File(CFG_FILE))
  else
    WriteLn(StdErr, R.Stdout, R.Stderr);
  ExitCode := R.ExitCode;
end;

begin
  if ParamStr(1) = EditMember then
  begin
    WriteTextFile(ExpandFileName('packages/member/' + MANIFEST_FILE),
      '[package]'#10'name = "member"'#10'version = "1.0.0"'#10
      + '[dev-dependencies]'#10'leaf = "workspace:*"'#10);
    Halt(0);
  end;
  if ParamStr(1) = TouchLock then
  begin
    WriteTextFile(ExpandFileName(StageSentinel), 'untouched');
    WriteTextFile(ExpandFileName(LOCKFILE),
      ReadBinaryFile(LOCKFILE) + '# concurrent edit'#10);
    Halt(0);
  end;
  if ParamStr(1) = NestedAdd then
  begin
    RunOverlappingWriter;
    Halt(ExitCode);
  end;
  TestRunnerProgram.AddSuite(
    TAddRemoveE2E.Create('lwpt add/remove: subprocess'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

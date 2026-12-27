{ InstallFrozenSources.Test - `lwpt install --frozen` and `--offline`
  against local and workspace sources that changed after install (#370).

  A local or workspace module is a snapshot of a live source. Its committed
  tree under .lwpt/modules/ and its lwpt.lock computedHash agree with each
  other even when both are stale, so the frozen gate re-derives the snapshot
  from the source under the dependency's include/exclude policy and compares
  it with computedHash. Each test builds its own scratch project, installs it
  through the spawned binary, edits a source, and checks the gate's result
  and that nothing committed changed. }

program InstallFrozenSources.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  Classes,
  SysUtils,

  fpjson,
  jsonparser,
  LWPT.Core,
  LWPT.PackageFiles,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.Scratch;

type
  TCommittedState = record
    LockfileBytes, ConfigurationBytes, ModulesTreeHash: string;
  end;

  TInstallFrozenSources = class(TTestSuite)
  private
    FOriginalDirectory, FScratch: string;
    FVisited: string;
    function ObserveFile(const AName: string): Boolean;
    procedure WritePackage(const ADirectory, AName, AManifestSuffix: string);
    function NewWorkspaceProject(const AName: string): string;
    function NewFilteredProject(const AName: string): string;
    function NewContainedProject(const AName: string): string;
    procedure ExpectReinstalls(const ARoot: string);
    procedure InstallOrFail(const ARoot, ALabel: string);
    function Snapshot(const ARoot: string): TCommittedState;
    procedure ExpectUnchanged(const ARoot: string;
      const ABefore: TCommittedState);
    procedure ExpectNoScratchLeft(const ARoot: string);
    function RunFrozen(const ARoot: string): TLwptResult;
  protected
    procedure BeforeAll; override;
    procedure AfterAll; override;
  public
    procedure SetupTests; override;
    procedure TestAuthorSelection;
    procedure TestCopyPolicy;
    procedure TestExactControlFile;
    procedure TestRegularOnly;
    {$IFDEF INSTALL_TESTING}
    procedure TestStagedSelectionChange;
    {$ENDIF}
    procedure TestPreviewMigration;
    procedure TestInvalidRules;
    procedure TestUnchangedWorkspacePasses;
    procedure TestEditedWorkspaceSourceFails;
    procedure TestAddedWorkspaceFileFails;
    procedure TestRemovedWorkspaceFileFails;
    procedure TestInstallRefreshesStaleWorkspace;
    procedure TestExcludedLocalEditPasses;
    procedure TestIncludedLocalEditFails;
    procedure TestMissingLocalSourceFails;
    procedure TestOfflineRefusesEditedWorkspace;
    procedure TestDependencyWorkspacesReinstall;
    procedure TestTemporaryIdentityIsReplaced;
    procedure TestPatchBesideDependencyWorkspaces;
    procedure TestRootWorkspaceIdentity;
    {$IFDEF UNIX}
    procedure TestBackslashNamesSurvive;
    {$ENDIF}
  end;

procedure TInstallFrozenSources.WritePackage(const ADirectory, AName,
  AManifestSuffix: string);
begin
  ForceDirectories(ADirectory + '/source');
  WriteTextFile(ADirectory + '/source/' + AName + '.pas',
    'unit ' + StringReplace(AName, '-', '_', [rfReplaceAll]) + ';'#10
    + 'interface'#10 + 'implementation'#10 + 'end.'#10);
  WriteTextFile(ADirectory + '/lwpt.toml',
    '[package]'#10 + 'name = "' + AName + '"'#10
    + 'version = "1.0.0"'#10 + 'units = ["source"]'#10 + AManifestSuffix);
end;

{ A root whose only dependency is the auto-discovered packages/shared. }
function TInstallFrozenSources.NewWorkspaceProject(
  const AName: string): string;
begin
  Result := FScratch + '/' + AName;
  WritePackage(Result, AName,
    '[workspaces]'#10 + 'include = ["packages/*"]'#10);
  WritePackage(Result + '/packages/shared', 'shared', '');
  InstallOrFail(Result, AName);
end;

{ A root with an explicit local dependency outside the project whose
  docs/ directory is excluded from the installed snapshot. Its name also
  matches a discovered member, but the override selects another path. }
function TInstallFrozenSources.NewFilteredProject(
  const AName: string): string;
begin
  Result := FScratch + '/' + AName + '/root';
  WritePackage(Result, AName,
    '[dependencies]'#10
    + 'filtered = { source = "../filtered", exclude = ["docs/**"] }'#10
    + '[workspaces]'#10 + 'include = ["packages/*"]'#10);
  WritePackage(Result + '/packages/filtered', 'filtered', '');
  WritePackage(FScratch + '/' + AName + '/filtered', 'filtered', '');
  WriteTextFile(FScratch + '/' + AName + '/filtered/docs/notes.txt',
    'first');
  InstallOrFail(Result, AName);
end;

{ A root whose dependency kit has [workspaces] of its own: packages/tools is
  installed as a package of its own too, from inside kit (#700). leaf is a
  second dependency, which nothing in kit uses. }
function TInstallFrozenSources.NewContainedProject(
  const AName: string): string;
var Kit: string;
begin
  Result := FScratch + '/' + AName;
  Kit := Result + '/vendor/kit';
  WritePackage(Result, 'contained-root',
    '[dependencies]'#10 + 'kit = "./vendor/kit"'#10
    + 'leaf = "./vendor/leaf"'#10);
  WritePackage(Result + '/vendor/leaf', 'leaf', '');
  WritePackage(Kit, 'kit',
    '[workspaces]'#10 + 'include = ["packages/*"]'#10);
  WritePackage(Kit + '/packages/tools', 'tools', '');
  InstallOrFail(Result, AName);
end;

{ Frozen and offline installs accept what the install before them wrote. }
procedure TInstallFrozenSources.ExpectReinstalls(const ARoot: string);
var Before: TCommittedState; Run: TLwptResult;
begin
  Before := Snapshot(ARoot);
  Run := RunFrozen(ARoot);
  DumpRunFailure('frozen', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  ExpectUnchanged(ARoot, Before);
  Run := RunLwpt(['install', '--offline'], ARoot);
  DumpRunFailure('offline', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  ExpectUnchanged(ARoot, Before);
end;

procedure TInstallFrozenSources.InstallOrFail(const ARoot, ALabel: string);
var Run: TLwptResult;
begin
  Run := RunLwpt(['install'], ARoot);
  DumpRunFailure(ALabel + ' install', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
end;

function TInstallFrozenSources.Snapshot(
  const ARoot: string): TCommittedState;
begin
  Result.LockfileBytes := ReadBinaryFile(ARoot + '/lwpt.lock');
  Result.ConfigurationBytes := ReadBinaryFile(ARoot + '/lwpt.cfg');
  Result.ModulesTreeHash := HashTree(ARoot + '/.lwpt/modules');
end;

procedure TInstallFrozenSources.ExpectUnchanged(const ARoot: string;
  const ABefore: TCommittedState);
begin
  Expect<string>(ReadBinaryFile(ARoot + '/lwpt.lock'))
    .ToBe(ABefore.LockfileBytes);
  Expect<string>(ReadBinaryFile(ARoot + '/lwpt.cfg'))
    .ToBe(ABefore.ConfigurationBytes);
  Expect<string>(HashTree(ARoot + '/.lwpt/modules'))
    .ToBe(ABefore.ModulesTreeHash);
end;

{ The re-derived snapshot lives in private scratch that every path removes. }
procedure TInstallFrozenSources.ExpectNoScratchLeft(const ARoot: string);
var SR: TSearchRec; Leftover: string;
begin
  Leftover := '';
  if FindFirst(ARoot + '/.lwpt/tmp/*', faAnyFile, SR) = 0 then
    try
      repeat
        if (SR.Name <> '.') and (SR.Name <> '..') then
          Leftover := Leftover + ' ' + SR.Name;
      until FindNext(SR) <> 0;
    finally
      FindClose(SR);
    end;
  Expect<string>(Leftover).ToBe('');
end;

{ Every frozen run, passing or refused, removes its re-derivation scratch. }
function TInstallFrozenSources.RunFrozen(const ARoot: string): TLwptResult;
begin
  Result := RunLwpt(['install', '--frozen'], ARoot);
  ExpectNoScratchLeft(ARoot);
end;

procedure TInstallFrozenSources.BeforeAll;
begin
  FOriginalDirectory := GetCurrentDir;
  SetLwptBinaryPath(ExpandFileName('build/lwpt'));
  FScratch := CreateScratchRoot('install-frozen-sources');
end;

procedure TInstallFrozenSources.AfterAll;
begin
  SetCurrentDir(FOriginalDirectory);
end;

procedure TInstallFrozenSources.TestUnchangedWorkspacePasses;
var Root: string; Before: TCommittedState; Run: TLwptResult;
begin
  Root := NewWorkspaceProject('ws-clean');
  Before := Snapshot(Root);
  Run := RunFrozen(Root);
  DumpRunFailure('clean frozen', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  ExpectUnchanged(Root, Before);
end;

procedure TInstallFrozenSources.TestEditedWorkspaceSourceFails;
var Root, Combined: string; Before: TCommittedState; Run: TLwptResult;
begin
  Root := NewWorkspaceProject('ws-edited');
  Before := Snapshot(Root);
  WriteTextFile(Root + '/packages/shared/source/shared.pas',
    'unit shared;'#10 + 'interface'#10 + 'implementation'#10
    + '{ edited without lwpt install }'#10 + 'end.'#10);
  Run := RunFrozen(Root);
  Combined := Run.Stdout + Run.Stderr;
  DumpRunFailure('expected refusal', Run, 1);
  Expect<Integer>(Run.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('workspace package "shared" at packages/shared '
    + 'changed after it was installed', Combined) > 0).ToBe(True);
  Expect<Boolean>(Pos('changed source/shared.pas', Combined) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('Run `lwpt install` and commit the updated '
    + 'lwpt.lock and .lwpt/modules/shared', Combined) > 0).ToBe(True);
  ExpectUnchanged(Root, Before);
end;

procedure TInstallFrozenSources.TestAddedWorkspaceFileFails;
var Root, Combined: string; Before: TCommittedState; Run: TLwptResult;
begin
  Root := NewWorkspaceProject('ws-added');
  Before := Snapshot(Root);
  WriteTextFile(Root + '/packages/shared/source/extra.pas',
    'unit extra;'#10 + 'interface'#10 + 'implementation'#10 + 'end.'#10);
  Run := RunFrozen(Root);
  Combined := Run.Stdout + Run.Stderr;
  DumpRunFailure('expected refusal', Run, 1);
  Expect<Integer>(Run.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('workspace package "shared"', Combined) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('added source/extra.pas', Combined) > 0).ToBe(True);
  ExpectUnchanged(Root, Before);
end;

procedure TInstallFrozenSources.TestRemovedWorkspaceFileFails;
var Root, Combined: string; Before: TCommittedState; Run: TLwptResult;
begin
  Root := NewWorkspaceProject('ws-removed');
  Before := Snapshot(Root);
  Expect<Boolean>(DeleteFile(Root + '/packages/shared/source/shared.pas'))
    .ToBe(True);
  Run := RunFrozen(Root);
  Combined := Run.Stdout + Run.Stderr;
  DumpRunFailure('expected refusal', Run, 1);
  Expect<Integer>(Run.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('workspace package "shared"', Combined) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('removed source/shared.pas', Combined) > 0)
    .ToBe(True);
  ExpectUnchanged(Root, Before);
end;

procedure TInstallFrozenSources.TestInstallRefreshesStaleWorkspace;
var Root: string; Run: TLwptResult;
begin
  { The remedy the diagnostic names restores a verifiable state. }
  Root := NewWorkspaceProject('ws-refresh');
  WriteTextFile(Root + '/packages/shared/source/extra.pas',
    'unit extra;'#10 + 'interface'#10 + 'implementation'#10 + 'end.'#10);
  Run := RunFrozen(Root);
  Expect<Integer>(Run.ExitCode).ToBe(1);
  InstallOrFail(Root, 'ws-refresh again');
  Expect<Boolean>(FileExists(
    Root + '/.lwpt/modules/shared/source/extra.pas')).ToBe(True);
  Run := RunFrozen(Root);
  DumpRunFailure('refreshed frozen', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
end;

procedure TInstallFrozenSources.TestExcludedLocalEditPasses;
var Root: string; Before: TCommittedState; Run: TLwptResult;
begin
  { The re-derived snapshot applies the same extraction policy as install:
    a change the policy excludes is not drift. }
  Root := NewFilteredProject('local-excluded');
  Expect<Boolean>(FileExists(Root + '/.lwpt/modules/filtered/docs/notes.txt'))
    .ToBe(False);
  Before := Snapshot(Root);
  WriteTextFile(FScratch + '/local-excluded/filtered/docs/notes.txt',
    'second');
  Run := RunFrozen(Root);
  DumpRunFailure('excluded edit frozen', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  ExpectUnchanged(Root, Before);
end;

procedure TInstallFrozenSources.TestIncludedLocalEditFails;
var Root, Combined: string; Before: TCommittedState; Run: TLwptResult;
begin
  Root := NewFilteredProject('local-included');
  Before := Snapshot(Root);
  WriteTextFile(FScratch + '/local-included/filtered/source/filtered.pas',
    'unit filtered;'#10 + 'interface'#10 + 'implementation'#10
    + '{ edited }'#10 + 'end.'#10);
  Run := RunFrozen(Root);
  Combined := Run.Stdout + Run.Stderr;
  DumpRunFailure('expected refusal', Run, 1);
  Expect<Integer>(Run.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('local dependency "filtered"', Combined) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('changed source/filtered.pas', Combined) > 0)
    .ToBe(True);
  ExpectUnchanged(Root, Before);
end;

procedure TInstallFrozenSources.TestMissingLocalSourceFails;
var Root, Combined: string; Before: TCommittedState; Run: TLwptResult;
begin
  { Without its source a snapshot cannot be proven current; the gate fails
    closed rather than trusting the committed copy. }
  Root := NewFilteredProject('local-missing');
  Before := Snapshot(Root);
  RecursiveDelete(FScratch + '/local-missing/filtered');
  Run := RunFrozen(Root);
  Combined := Run.Stdout + Run.Stderr;
  DumpRunFailure('expected refusal', Run, 1);
  Expect<Integer>(Run.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('source of local dependency "filtered" is missing',
    Combined) > 0).ToBe(True);
  ExpectUnchanged(Root, Before);
end;

procedure TInstallFrozenSources.TestOfflineRefusesEditedWorkspace;
var Root, Combined: string; Before: TCommittedState; Run: TLwptResult;
begin
  { --offline re-copies a local source, so it cannot restore the locked
    snapshot from an edited one; it fails and publishes nothing. }
  Root := NewWorkspaceProject('ws-offline');
  Before := Snapshot(Root);
  WriteTextFile(Root + '/packages/shared/source/extra.pas',
    'unit extra;'#10 + 'interface'#10 + 'implementation'#10 + 'end.'#10);
  Run := RunLwpt(['install', '--offline'], Root);
  Combined := Run.Stdout + Run.Stderr;
  DumpRunFailure('expected refusal', Run, 1);
  Expect<Integer>(Run.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('[offline] tree hash mismatch for "shared"',
    Combined) > 0).ToBe(True);
  Expect<Boolean>(Pos('source changed after it was installed', Combined) > 0)
    .ToBe(True);
  ExpectUnchanged(Root, Before);
end;

{$IFDEF INSTALL_TESTING}
var
  SawSkipped, SawKept: Boolean;

procedure ObserveLocalSnapshot(const ATarget: string);
begin
  SawSkipped := (ReadBinaryFile(ATarget + '/docs/guide') = '')
    and (ReadBinaryFile(ATarget + '/source/remove.pas') = '')
    and (ReadBinaryFile(ATarget + '/notes.txt') = '');
  SawKept := ReadBinaryFile(ATarget + '/source/value.pas') = 'kept' + LineEnding;
end;

procedure ChangeStagedRules(const ATarget: string);
begin
  WriteTextFile(ATarget + '/' + PackageIgnoreFile, '# changed'#10);
end;

procedure TInstallFrozenSources.TestStagedSelectionChange;
var
  Source, MessageText: string;
begin
  Source := FScratch + '/changed-input';
  WriteTextFile(Source + '/' + PackageIgnoreFile, 'docs/**'#10);
  WriteTextFile(Source + '/docs/guide', 'payload');
  MessageText := '';
  LocalSnapshotCopiedTestHook := ChangeStagedRules;
  try
    try
      CopyPackageTree(Source, FScratch + '/changed-output', nil, nil, nil, 'changed');
    except
      on E: EExtractError do MessageText := E.Message;
    end;
  finally
    LocalSnapshotCopiedTestHook := nil;
  end;
  Expect<Boolean>(Pos('selection changed', MessageText) > 0).ToBe(True);
  Expect<string>(ReadBinaryFile(Source + '/docs/guide')).ToBe('payload' + LineEnding);
end;
{$ENDIF}

procedure TInstallFrozenSources.TestDependencyWorkspacesReinstall;
var Root, Fresh, Copied, Lockfile: string;
begin
  Root := NewContainedProject('contained');
  Lockfile := ReadBinaryFile(Root + '/lwpt.lock');
  Expect<Boolean>(Pos('sourceIdentity = "dependency|kit|packages/tools"',
    Lockfile) > 0).ToBe(True);
  Expect<Boolean>(Pos('.lwpt/tmp', Lockfile) > 0).ToBe(False);
  ExpectReinstalls(Root);

  Copied := FScratch + '/contained-copy';
  CopyDirTree(Root, Copied);
  ExpectReinstalls(Copied);

  Fresh := NewContainedProject('contained-elsewhere');
  Expect<string>(ReadBinaryFile(Fresh + '/lwpt.lock')).ToBe(Lockfile);
end;

procedure TInstallFrozenSources.TestPatchBesideDependencyWorkspaces;
const LEAF_UNIT = 'source/leaf.pas';
var Root, Edited: string; Run: TLwptResult;
begin
  Root := NewContainedProject('contained-patch');
  Run := RunLwpt(['patch', 'leaf'], Root);
  DumpRunFailure('patch', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Edited := Root + '/.lwpt/edits/leaf/files/' + LEAF_UNIT;
  WriteTextFile(Edited, '{ patched }'#10 + ReadBinaryFile(Edited));
  Run := RunLwpt(['patch', 'leaf', '--commit'], Root);
  DumpRunFailure('patch --commit', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('{ patched }', ReadBinaryFile(
    Root + '/.lwpt/modules/leaf/' + LEAF_UNIT)) > 0).ToBe(True);
  ExpectReinstalls(Root);
end;

procedure TInstallFrozenSources.TestTemporaryIdentityIsReplaced;
const IDENTITY = 'dependency|kit|packages/tools';
var Root, Lockfile: string; Run: TLwptResult;
begin
  Root := NewContainedProject('contained-earlier');
  Lockfile := ReadBinaryFile(Root + '/lwpt.lock');
  { What an earlier LWPT wrote for the package. }
  WriteTextFile(Root + '/lwpt.lock', StringReplace(Lockfile, IDENTITY,
    'local|.lwpt/tmp/resolver-plan.1.2.3.tmp/modules/kit/packages/tools/', []));
  Run := RunFrozen(Root);
  Expect<Integer>(Run.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('source or extraction policy changed for "tools"',
    Run.Stdout + Run.Stderr) > 0).ToBe(True);
  InstallOrFail(Root, 'contained-earlier again');
  Expect<string>(ReadBinaryFile(Root + '/lwpt.lock')).ToBe(Lockfile);
  ExpectReinstalls(Root);
end;

procedure TInstallFrozenSources.TestRootWorkspaceIdentity;
var Root: string;
begin
  { Existing lockfiles name the project's own packages this way. }
  Root := NewWorkspaceProject('ws-identity');
  Expect<Boolean>(Pos('sourceIdentity = "local|packages/shared/"',
    ReadBinaryFile(Root + '/lwpt.lock')) > 0).ToBe(True);
end;

procedure TInstallFrozenSources.TestExactControlFile;
var
  Source, Target, OtherSpelling: string;
begin
  OtherSpelling := '/' + UpperCase(PackageIgnoreFile);
  Source := FScratch + '/case-input';
  Target := FScratch + '/case-output';
  ForceDirectories(Source + '/empty');
  WriteTextFile(Source + OtherSpelling, 'empty/**');
  CopyPackageTree(Source, Target, nil, nil, nil, 'sample');
  Expect<Boolean>(FileExists(Target + OtherSpelling)).ToBe(True);
  Expect<Boolean>(DirectoryExists(Target + '/empty')).ToBe(True);
end;

function TInstallFrozenSources.ObserveFile(const AName: string): Boolean;
begin
  FVisited := FVisited + AName;
  Result := False;
end;

procedure TInstallFrozenSources.TestRegularOnly;
var
  Source: string;
  {$IFDEF UNIX}
  Pipe: LongInt;
  Failure: string;
  {$ENDIF}
begin
  Source := FScratch + '/types-input';
  WriteTextFile(Source + '/regular', 'content');
  FVisited := '';
  CopyDirTree(Source, FScratch + '/types-output', ObserveFile);
  Expect<string>(FVisited).ToBe('regular');
  {$IFDEF UNIX}
  Source := FScratch + '/fifo-input';
  ForceDirectories(Source);
  Expect<Integer>(FpMkfifo(Source + '/pipe', &600)).ToBe(0);
  { Hold both ends open so the ordinary file open cannot block. }
  Failure := '';
  Pipe := FpOpen(Source + '/pipe', O_RDWR or O_NONBLOCK);
  Expect<Boolean>(Pipe >= 0).ToBe(True);
  try
    try
      CopyDirTree(Source, FScratch + '/fifo-output', ObserveFile);
    except
      { Seeking in a pipe can fail. It must never reach the filter. }
      on E: EExtractError do Failure := E.Message;
    end;
  finally
    FpClose(Pipe);
  end;
  Expect<Boolean>((Failure = '') or (Pos('pipe', Failure) > 0)).ToBe(True);
  Expect<string>(FVisited).ToBe('regular');
  {$ENDIF}
end;

procedure TInstallFrozenSources.TestCopyPolicy;
var
  Includes, Excludes: LWPT.Core.TStringArray;
  Source, Target, Legacy, Digest: string;
  Preview: TLWPTPackagePreview;
begin
  Source := FScratch + '/copy-input';
  Target := FScratch + '/copy-output';
  Legacy := FScratch + '/copy-reference';
  WritePackage(Source, 'sample', '');
  WriteTextFile(Source + '/' + PackageIgnoreFile, 'docs/**'#10);
  WriteTextFile(Source + '/docs/guide', 'ignored by author');
  WriteTextFile(Source + '/source/remove.pas', 'consumer exclusion');
  WriteTextFile(Source + '/notes.txt', 'outside include set');
  WriteTextFile(Source + '/source/value.pas', 'kept');
  Includes := LWPT.Core.TStringArray.Create('docs/**', 'source/**', MANIFEST_FILE);
  Excludes := LWPT.Core.TStringArray.Create('source/remove.pas');
  CopyDirTree(Source, Legacy);
  ApplyIncludeExclude(Legacy, Includes, Excludes);
  Digest := HashTree(Legacy);
  Preview := Default(TLWPTPackagePreview);
  {$IFDEF INSTALL_TESTING}
  SawSkipped := False;
  SawKept := False;
  LocalSnapshotCopiedTestHook := ObserveLocalSnapshot;
  try
  {$ENDIF}
    CopyPackageTree(Source, Target, Includes, Excludes, @Preview, 'sample');
  {$IFDEF INSTALL_TESTING}
  finally
    LocalSnapshotCopiedTestHook := nil;
  end;
  Expect<Boolean>(SawSkipped and SawKept).ToBe(True);
  {$ENDIF}
  Expect<Integer>(Length(Preview.Files)).ToBe(7);
  Expect<string>(HashTree(Target)).ToBe(Digest);
  Expect<Boolean>(DirectoryExists(Target + '/docs')).ToBe(False);
  WriteTextFile(Source + '/source/value.pas', 'edited');
  WipeDir(Target);
  CopyPackageTree(Source, Target, Includes, Excludes, nil, 'sample');
  Expect<Boolean>(HashTree(Target) <> Digest).ToBe(True);
  Expect<string>(ReadBinaryFile(Target + '/source/value.pas')).ToBe('edited' + LineEnding);
end;

procedure TInstallFrozenSources.TestAuthorSelection;
var
  Root, Source, Installed, Name: string;
  Run: TLwptResult;
  Before: TCommittedState;
  Document: TJSONData;
  Workspace: Boolean;
begin
  for Workspace := False to True do
  begin
    if Workspace then Name := 'member' else Name := 'local';
    Root := FScratch + '/author-' + Name;
    if Workspace then
    begin
      WritePackage(Root, 'demo', '[workspaces]'#10'include = ["packages/*"]'#10);
      Source := Root + '/packages/' + Name;
    end
    else
    begin
      WritePackage(Root, 'demo', '[dependencies]'#10'local = "./local"'#10);
      Source := Root + '/' + Name;
    end;
    WritePackage(Source, Name, '');
    WriteTextFile(Source + '/docs/notes.txt', 'omitted');
    WriteTextFile(Source + '/source/foo.Test.pas', 'test');
    WriteTextFile(Source + '/' + PackageIgnoreFile, #$EF#$BB#$BF'  # examples'#10#10
      + '  docs/**  '#10'**/*.Test.pas'#10 + MANIFEST_FILE + #10 + PackageIgnoreFile + #10);
    Run := RunLwpt(['install', '--preview', Name, '--json'], Root);
    DumpRunFailure(Name + ' preview', Run, 0);
    Expect<Integer>(Run.ExitCode).ToBe(0);
    Expect<Boolean>(DirectoryExists(Root + '/' + LWPT_DIR)).ToBe(False);
    Expect<Boolean>(FileExists(Root + '/' + LOCKFILE)).ToBe(False);
    Document := GetJSON(Run.Stdout);
    try
      Expect<string>(Document.GetPath('schema').AsString).ToBe(PROGRAM_NAME + '.package-files');
      Expect<Boolean>(Document.GetPath('hasAuthorRules').AsBoolean).ToBe(True);
      Expect<Integer>(Document.GetPath('files').Count).ToBe(5);
      Expect<string>(Document.GetPath('files[0].path').AsString).ToBe(PackageIgnoreFile);
      Expect<string>(Document.GetPath('files[1].reason').AsString).ToBe('author-ignore');
      Expect<string>(Document.GetPath('files[1].pattern').AsString).ToBe('docs/**');
      InstallOrFail(Root, Name);
      Installed := Root + '/' + MODULES_DIR + '/' + Name;
      Expect<Boolean>(FileExists(Installed + '/' + PackageIgnoreFile)).ToBe(True);
      Expect<Boolean>(FileExists(Installed + '/' + MANIFEST_FILE)).ToBe(True);
      Expect<Boolean>(FileExists(Installed + '/source/' + Name + '.pas')).ToBe(True);
      Expect<Boolean>(FileExists(Installed + '/source/foo.Test.pas')).ToBe(False);
      Expect<Boolean>(DirectoryExists(Installed + '/docs')).ToBe(False);
      Expect<string>(Document.GetPath('computedHash').AsString).ToBe(HashTree(Installed));
      Before := Snapshot(Root);
      WriteTextFile(Source + '/docs/notes.txt', 'still omitted');
      InstallOrFail(Root, Name);
      ExpectUnchanged(Root, Before);
      RecursiveDelete(Installed);
      Run := RunLwpt(['install', '--offline'], Root);
      DumpRunFailure(Name + ' restore', Run, 0);
      Expect<Integer>(Run.ExitCode).ToBe(0);
      ExpectUnchanged(Root, Before);
      Expect<Integer>(RunFrozen(Root).ExitCode).ToBe(0);
      WriteTextFile(Source + '/' + PackageIgnoreFile, 'docs/**'#10);
      Expect<Boolean>(RunFrozen(Root).ExitCode <> 0).ToBe(True);
      ExpectUnchanged(Root, Before);
    finally
      Document.Free;
    end;
  end;
end;

procedure TInstallFrozenSources.TestPreviewMigration;
const
  Legacy = '[dependencies]'#10
    + 'kit = { source = "./kit", exclude = ["' + MANIFEST_FILE + '"] }'#10;
var
  Root, Source, Installed: string;
  Run: TLwptResult;
  Before: TCommittedState;
begin
  Root := FScratch + '/migration';
  Source := Root + '/kit';
  Installed := Root + '/' + MODULES_DIR + '/kit';
  WritePackage(Root, 'demo', Legacy);
  WritePackage(Source, 'kit', '');
  WriteTextFile(Source + '/docs/readme', 'read this');
  WriteTextFile(Source + '/source/example.pas', 'an example');
  InstallOrFail(Root, 'legacy');
  Expect<Boolean>(FileExists(Installed + '/' + MANIFEST_FILE)).ToBe(False);
  Before := Snapshot(Root);
  WriteTextFile(Source + '/' + PackageIgnoreFile, 'docs/**'#10);
  WritePackage(Root, 'demo', Legacy + '[preinstall]'#10'stop = "missing-install-hook"'#10);
  Run := RunLwpt(['install', '--preview', 'KIT', '--json'], Root);
  DumpRunFailure('preview with hook', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('"requiresMigration":true', Run.Stdout) > 0).ToBe(True);
  ExpectUnchanged(Root, Before);
  WritePackage(Root, 'demo', Legacy);
  Run := RunLwpt(['install'], Root);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('protects ' + MANIFEST_FILE, Run.Stderr) > 0).ToBe(True);
  ExpectUnchanged(Root, Before);
  WritePackage(Root, 'demo', '[dependencies]'#10
    + 'kit = { source = "./kit", include = ["docs/**", "source/**", "' + MANIFEST_FILE + '"], '
    + 'exclude = ["source/example.pas"] }'#10);
  Run := RunLwpt(['install', '--preview', 'kit'], Root);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('omit docs/readme (author-ignore docs/**)', Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('omit source/example.pas (consumer-exclude', Run.Stdout) > 0).ToBe(True);
  ExpectUnchanged(Root, Before);
  InstallOrFail(Root, 'migrated');
  Expect<Boolean>(FileExists(Installed + '/' + MANIFEST_FILE)).ToBe(True);
  Expect<Boolean>(FileExists(Installed + '/docs/readme')).ToBe(False);
  Expect<Boolean>(FileExists(Installed + '/source/example.pas')).ToBe(False);
  Expect<Integer>(RunFrozen(Root).ExitCode).ToBe(0);
end;

procedure TInstallFrozenSources.TestInvalidRules;
var Root: string; Run: TLwptResult;
begin
  Root := FScratch + '/invalid';
  WritePackage(Root, 'demo', '[dependencies]'#10'kit = "./kit"'#10);
  WritePackage(Root + '/kit', 'kit', '');
  WriteTextFile(Root + '/kit/' + PackageIgnoreFile, '# header'#10'!negation'#10);
  Run := RunLwpt(['install', '--preview', 'kit', '--json'], Root);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos(PackageIgnoreFile + ' line 2', Run.Stderr) > 0).ToBe(True);
  Expect<Boolean>(Pos('dependency "kit"', Run.Stderr) > 0).ToBe(True);
  Expect<Boolean>(RunLwpt(['install'], Root).ExitCode <> 0).ToBe(True);
  WriteTextFile(Root + '/kit/' + PackageIgnoreFile, 'docs/**');
  Run := RunLwpt(['install', '--preview', 'absent'], Root);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('no direct dependency or workspace named "absent"', Run.Stderr) > 0).ToBe(True);
  Run := RunLwpt(['install', '--preview', 'kit', '--offline'], Root);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('accepts only --json', Run.Stderr) > 0).ToBe(True);
  Run := RunLwpt(['install', '--json'], Root);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('--json requires --preview', Run.Stderr) > 0).ToBe(True);
  Expect<Boolean>(FileExists(Root + '/' + LOCKFILE)).ToBe(False);
  Expect<Boolean>(FileExists(Root + '/' + MODULES_DIR + '/kit/' + MANIFEST_FILE)).ToBe(False);
  WriteTextFile(Root + '/kit/' + PackageIgnoreFile, 'docs/'#0'**');
  Run := RunLwpt(['install', '--preview', 'kit', '--json'], Root);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('UTF-8', Run.Stderr) > 0).ToBe(True);
end;

{$IFDEF UNIX}
{ A backslash is an ordinary character in a Unix name (#574). Install,
  frozen verification, repair, a patch of another file and removal keep
  it. }
procedure TInstallFrozenSources.TestBackslashNamesSurvive;
var
  Edits, Installed, Root, Source: string;
  Run: TLwptResult;
begin
  Root := FScratch + '/backslash/root';
  Source := FScratch + '/backslash/odd';
  WritePackage(Root, 'backslash', '[dependencies]'#10'odd = "local:../odd"'#10);
  WritePackage(Source, 'odd', '');
  PlantBackslashNames(Source + '/source');
  InstallOrFail(Root, 'backslash');
  Installed := Root + '/.lwpt/modules/odd';
  Expect<string>(HashTree(Installed)).ToBe(HashTree(Source));
  Expect<string>(ReadBinaryFile(Installed + '/source/a\/\/deep\.txt'))
    .ToBe('a\/\/deep\.txt');
  Expect<string>(ReadBinaryFile(Installed + '/source/b\f.txt'))
    .ToBe('b\f.txt');
  Run := RunFrozen(Root);
  DumpRunFailure('backslash frozen', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);

  Expect<Integer>(FpMkdir(Root + '/.lwpt/tmp/left', &700)).ToBe(0);
  PlantBackslashNames(Root + '/.lwpt/tmp/left');
  Run := RunLwpt(['repair'], Root);
  DumpRunFailure('backslash repair', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  ExpectNoScratchLeft(Root);

  Run := RunLwpt(['patch', 'odd'], Root);
  DumpRunFailure('backslash patch', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Edits := Root + '/.lwpt/edits/odd/files';
  Expect<Boolean>(DirectoryExists(Edits + '/source/a\')).ToBe(True);
  WriteTextFile(Edits + '/source/plain.txt', 'edited');
  Run := RunLwpt(['patch', 'odd', '--commit'], Root);
  DumpRunFailure('backslash patch commit', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Expect<Boolean>(FileExists(Installed + '/source/plain.txt')).ToBe(True);
  Expect<string>(ReadBinaryFile(Installed + '/source/a\/y.txt'))
    .ToBe('a\/y.txt');

  Run := RunLwpt(['remove', 'odd'], Root);
  DumpRunFailure('backslash remove', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Expect<Boolean>(DirectoryExists(Installed)).ToBe(False);
end;
{$ENDIF}

procedure TInstallFrozenSources.SetupTests;
begin
  Test('require the exact rules filename to prune empty directories', TestExactControlFile);
  Test('offer only regular files to the content filter', TestRegularOnly);
  Test('skip only excluded payloads and match copy-then-prune hashes', TestCopyPolicy);
  {$IFDEF INSTALL_TESTING}
  Test('never keep empty files when the staged selection changes', TestStagedSelectionChange);
  {$ENDIF}
  Test('preview, restore and verify local and workspace author rules', TestAuthorSelection);
  Test('apply consumer narrowing after author exclusions and require migration',
    TestPreviewMigration);
  Test('stop invalid rules and preview requests before publication', TestInvalidRules);
  Test('frozen accepts an unchanged workspace package',
    TestUnchangedWorkspacePasses);
  Test('frozen names a workspace package whose source file was edited',
    TestEditedWorkspaceSourceFails);
  Test('frozen names a file added to a workspace source',
    TestAddedWorkspaceFileFails);
  Test('frozen names a file removed from a workspace source',
    TestRemovedWorkspaceFileFails);
  Test('a plain install refreshes a stale workspace snapshot',
    TestInstallRefreshesStaleWorkspace);
  Test('frozen ignores edits the local extraction policy excludes',
    TestExcludedLocalEditPasses);
  Test('frozen names a local dependency whose included source changed',
    TestIncludedLocalEditFails);
  Test('frozen fails closed when a local source is missing',
    TestMissingLocalSourceFails);
  Test('offline refuses to restore from an edited workspace source',
    TestOfflineRefusesEditedWorkspace);
  Test('frozen and offline accept the workspace packages of a dependency',
    TestDependencyWorkspacesReinstall);
  Test('a plain install replaces a temporary path an earlier version locked',
    TestTemporaryIdentityIsReplaced);
  Test('a dependency can be patched beside one with workspace packages',
    TestPatchBesideDependencyWorkspaces);
  Test('the lockfile identity of the project''s own workspaces is unchanged',
    TestRootWorkspaceIdentity);
  {$IFDEF UNIX}
  Test('install, frozen, repair, patch and remove keep names holding a backslash',
    TestBackslashNamesSurvive);
  {$ENDIF}
end;

begin
  TestRunnerProgram.AddSuite(TInstallFrozenSources.Create(
    'install --frozen: local and workspace source drift'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

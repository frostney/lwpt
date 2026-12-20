{ Check the current schema across git-host, URL, local and workspace
  packages. The fixture request log also records unexpected fetches.
  Registry packages have their own checks in InstallRegistryLocked.Test. }
program LockSchema.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  cthreads,
  BaseUnix,
  {$ENDIF}
  Classes,
  SysUtils,

  LWPT.Core,
  TestingPascalLibrary,
  Tests.HTTPMockServer,
  Tests.LockSchema,
  Tests.LwptSubprocess,
  Tests.Scratch,
  Tests.TarSynth;

const
  SHARED_COMMIT = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  OTHER_COMMIT = 'cccccccccccccccccccccccccccccccccccccccc';
  RECORD_HOOK = '--record-hook';
  HOOK_MARKER = 'preinstall.ran';
  ARCHIVE_ORIGIN_ENV = PROJECT_NAME + '_TEST_ARCHIVE_ORIGIN';
  ARCHIVE_TIMEOUT_ENV = PROJECT_NAME + '_TEST_ARCHIVE_TIMEOUT_MS';
  { A refused or failed command may not touch these; repair's own recovery
    steps own .lwpt/tmp and build sessions. }
  REPAIR_OWNED: array[0..1] of string = ('.lwpt/tmp', '.lwpt/sessions');

type
  TLockSchema = class(TTestSuite)
  private
    FScratch, FFixtureRoot, FCacheRoot: string;
    FCount: Integer;
    function NewRoot(const AName: string): string;
    procedure WriteRefs(const ARepository, AContent: string);
    procedure WriteArchive(const AName, ACommit, AVersion: string;
      const ABuild: string = '');
    procedure WriteLocalPackage(const ADirectory, AName: string);
    { git-host `shared`, local `local-dep`, and workspace `workspace-dep`,
      installed online; returns the v4 lock text. }
    function Seed(const AName: string; out ARoot: string;
      const ASharedBuild: string = ''): string;
    function Run(const ARoot: string;
      const AArguments: array of string): TLwptResult;
    function Requests: string;
    procedure ClearRequests;
    procedure ExpectFailureWith(const ALabel: string; const ARun: TLwptResult;
      const AText: string);
    procedure ExpectSuccess(const ALabel: string; const ARun: TLwptResult);
  protected
    procedure BeforeAll; override;
    procedure AfterAll; override;
  public
    procedure SetupTests; override;
    procedure TestInstallWritesSchemaV4;
    procedure TestEveryReaderRefusesV3AndChangesNothing;
    procedure TestRepairLeavesUnsupportedLockAlone;
    procedure TestRepairLeavesV4Alone;
    procedure TestRepairRecoversInterruptedInstall;
    procedure TestInterruptedFirstInstall;
    procedure TestDamagedRecoverySet;
    procedure TestUnrelatedRecoveryPath;
    procedure TestUnsupportedRetainedLock;
    procedure TestForeignTransaction;
    procedure TestOfflineRecoversInterruptedInstall;
    procedure TestSubstitutionFailsFrozenForLockedKinds;
    procedure TestSubstitutionFailsFrozenForURL;
    procedure TestFrozenRefusesLinksInModules;
  end;

function LockText(const ARoot: string): string;
begin
  Result := ReadBinaryFile(ARoot + '/lwpt.lock');
end;

procedure TLockSchema.BeforeAll;
begin
  SetLwptBinaryPath(ExpandFileName('build/lwpt'));
  FScratch := CreateScratchRoot('lock-v4');
  FFixtureRoot := FScratch + '/fx';
  ForceDirectories(FFixtureRoot);
  FCount := 0;
end;

procedure TLockSchema.AfterAll;
begin
  RecursiveDelete(FScratch);
end;

function TLockSchema.NewRoot(const AName: string): string;
begin
  Inc(FCount);
  { Short case directories keep rollback paths inside legacy MAX_PATH. }
  Result := FScratch + '/c' + IntToStr(FCount);
  FCacheRoot := Result + '-cache';
  ForceDirectories(Result + '/source');
  WriteExactFile(Result + '-case', AName + #10);
end;

procedure TLockSchema.WriteRefs(const ARepository, AContent: string);
begin
  WriteExactFile(FFixtureRoot + '/refs/' + ARepository + '.refs', AContent);
end;

procedure TLockSchema.WriteArchive(const AName, ACommit,
  AVersion: string; const ABuild: string);
var Entries: TByteArrays;
begin
  SetLength(Entries, 2);
  Entries[0] := MakeRegularFileEntry(AName + '-fixture/lwpt.toml',
    BytesOf('[package]'#10 + 'name = "' + AName + '"'#10 + 'version = "'
      + AVersion + '"'#10 + 'units = ["source"]'#10 + ABuild));
  Entries[1] := MakeRegularFileEntry(AName + '-fixture/source/' + AName
    + '.pas', BytesOf('unit ' + AName + ';'#10 + 'interface'#10
      + 'implementation'#10 + 'end.'#10));
  WriteBytesToFile(FFixtureRoot + '/archives/' + AName + '/' + ACommit
    + '.tar.gz', Gzip(BuildTar(Entries)));
end;

procedure TLockSchema.WriteLocalPackage(const ADirectory,
  AName: string);
var UnitName: string;
begin
  UnitName := StringReplace(AName, '-', '_', [rfReplaceAll]);
  WriteExactFile(ADirectory + '/lwpt.toml', '[package]'#10 + 'name = "'
    + AName + '"'#10 + 'version = "1.0.0"'#10 + 'units = ["source"]'#10);
  WriteExactFile(ADirectory + '/source/' + UnitName + '.pas', 'unit '
    + UnitName + ';'#10 + 'interface'#10 + 'implementation'#10 + 'end.'#10);
end;

function TLockSchema.Seed(const AName: string;
  out ARoot: string; const ASharedBuild: string): string;
begin
  ARoot := NewRoot(AName);
  WriteRefs('shared', 'tag|v1.0.0|' + SHARED_COMMIT + '|'#10);
  WriteArchive('shared', SHARED_COMMIT, '1.0.0', ASharedBuild);
  WriteLocalPackage(ARoot + '/local-dep', 'local-dep');
  WriteLocalPackage(ARoot + '/packages/workspace-dep', 'workspace-dep');
  WriteExactFile(ARoot + '/source/main.pas',
    'program main;'#10 + '{$mode delphi}{$H+}'#10 + 'begin end.'#10);
  WriteExactFile(ARoot + '/lwpt.toml', '[package]'#10 + 'name = "'
    + AName + '"'#10 + 'version = "1.0.0"'#10 + 'units = ["source"]'#10
    + '[dependencies]'#10 + 'shared = "fixture/shared@^1.0.0"'#10
    + 'local-dep = "./local-dep"'#10
    + 'workspace-dep = "workspace:^1.0.0"'#10
    + '[workspaces]'#10 + 'include = ["packages/*"]'#10);
  ExpectSuccess('seed ' + AName, Run(ARoot, ['install']));
  Result := LockText(ARoot);
end;

function TLockSchema.Run(const ARoot: string;
  const AArguments: array of string): TLwptResult;
begin
  Result := RunLwptTesting(AArguments, ARoot,
    [PROJECT_NAME + '_TEST_GIT_FIXTURE_DIR=' + FFixtureRoot,
     PROJECT_NAME + '_CACHE_DIR=' + FCacheRoot]);
end;

function TLockSchema.Requests: string;
begin
  if FileExists(FFixtureRoot + '/requests.log') then
    Result := ReadBinaryFile(FFixtureRoot + '/requests.log')
  else
    Result := '';
end;

procedure TLockSchema.ClearRequests;
begin
  WriteExactFile(FFixtureRoot + '/requests.log', '');
end;

procedure TLockSchema.ExpectSuccess(const ALabel: string;
  const ARun: TLwptResult);
begin
  DumpRunFailure(ALabel, ARun, 0);
  Expect<Integer>(ARun.ExitCode).ToBe(0);
end;

procedure TLockSchema.ExpectFailureWith(const ALabel: string;
  const ARun: TLwptResult; const AText: string);
var Output: string;
begin
  Output := ARun.Stdout + ARun.Stderr;
  if (ARun.ExitCode = 0) or (Pos(AText, Output) = 0) then
    WriteLn('--- ', ALabel, ': expected failure containing "', AText,
      '" ---'#10, Output, '---');
  Expect<Boolean>(ARun.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos(AText, Output) > 0).ToBe(True);
end;

procedure TLockSchema.TestInstallWritesSchemaV4;
var Root, Lock: string;
begin
  Lock := Seed('writes-v4', Root);
  Expect<Boolean>(Pos('version = 4', Lock) > 0).ToBe(True);
  Expect<Boolean>(Pos('computedHash = "sha256:', Lock) = 0).ToBe(True);
  Expect<string>(LockEntryField(Lock, 'shared', 'computedHash'))
    .ToBe(HashTree(Root + '/.lwpt/modules/shared'));
  Expect<Boolean>(IsTreeDigest(LockEntryField(Lock, 'local-dep',
    'computedHash'))).ToBe(True);
  Expect<Boolean>(IsTreeDigest(LockEntryField(Lock, 'workspace-dep',
    'computedHash'))).ToBe(True);
  ExpectSuccess('frozen v4', Run(Root, ['install', '--frozen']));
end;

procedure TLockSchema.TestEveryReaderRefusesV3AndChangesNothing;
var Root, Before: string; Index: Integer;
const
  COMMANDS: array[0..6] of string = ('install', 'install --frozen',
    'install --offline', 'add fixture/other@^1.0.0', 'remove shared',
    'update', 'outdated');

  function Arguments(const ACommand: string): TStringArray;
  var Parts: TStringList; k: Integer;
  begin
    Parts := TStringList.Create;
    try
      Parts.Delimiter := ' ';
      Parts.StrictDelimiter := True;
      Parts.DelimitedText := ACommand;
      SetLength(Result, Parts.Count);
      for k := 0 to Parts.Count - 1 do Result[k] := Parts[k];
    finally
      Parts.Free;
    end;
  end;

begin
  Seed('refuse-v3', Root);
  WriteExactFile(Root + '/' + MANIFEST_FILE, ReadBinaryFile(Root + '/' + MANIFEST_FILE)
    + '[preinstall]'#10'probe = { command = "' + TomlEscape(ExpandFileName(ParamStr(0)))
    + '", args = ["' + RECORD_HOOK + '"] }'#10);
  ExpectSuccess('hook control', Run(Root, ['install', '--frozen']));
  Expect<Boolean>(DeleteFile(Root + '/' + HOOK_MARKER)).ToBe(True);
  WriteRefs('other', 'tag|v1.0.0|' + OTHER_COMMIT + '|'#10);
  WriteArchive('other', OTHER_COMMIT, '1.0.0');
  SetUnsupportedSchema(Root);
  { An interrupted transaction's rollback files must survive too: install
    refuses before any recovery. }
  PlantModuleRollback(Root, 'shared');
  Before := ProjectSnapshot(Root, []);
  ClearRequests;
  for Index := 0 to High(COMMANDS) do
  begin
    ExpectFailureWith(COMMANDS[Index],
      Run(Root, Arguments(COMMANDS[Index])), 'requires v4');
    Expect<Boolean>(FileExists(Root + '/' + HOOK_MARKER)).ToBe(False);
    Expect<string>(ProjectSnapshot(Root, [])).ToBe(Before);
  end;
  Expect<string>(Requests).ToBe('');
end;

procedure TLockSchema.TestRepairLeavesUnsupportedLockAlone;
var
  Root, Before: string;
  Outcome: TLwptResult;
begin
  Seed('unsupported', Root);
  SetUnsupportedSchema(Root);
  Before := ProjectSnapshot(Root, REPAIR_OWNED);
  ClearRequests;
  Outcome := Run(Root, ['repair']);
  ExpectSuccess('repair without conversion', Outcome);
  Expect<Integer>(Pos('upgrade', Outcome.Stdout + Outcome.Stderr)).ToBe(0);
  Expect<string>(ProjectSnapshot(Root, REPAIR_OWNED)).ToBe(Before);
  Expect<string>(Requests).ToBe('');
end;

procedure TLockSchema.TestRepairLeavesV4Alone;
var Root, V4, Before: string; Outcome: TLwptResult;
begin
  V4 := Seed('repair-v4', Root);
  Before := ProjectSnapshot(Root, REPAIR_OWNED);
  Outcome := Run(Root, ['repair']);
  ExpectSuccess('repair v4', Outcome);
  Expect<string>(LockText(Root)).ToBe(V4);
  Expect<string>(ProjectSnapshot(Root, REPAIR_OWNED)).ToBe(Before);
end;

procedure TLockSchema.TestRepairRecoversInterruptedInstall;
var Root, V4, UnitPath: string;
begin
  V4 := Seed('repair-rollback', Root);
  PlantModuleRollback(Root, 'shared');
  UnitPath := Root + '/.lwpt/modules/shared/source/shared.pas';
  Expect<Boolean>(DeleteFile(UnitPath)).ToBe(True);
  ExpectSuccess('repair rollback', Run(Root, ['repair']));
  Expect<Boolean>(FileExists(UnitPath)).ToBe(True);
  Expect<Boolean>(HasPendingRollback(Root + '/.lwpt/tmp')).ToBe(False);
  Expect<string>(LockText(Root)).ToBe(V4);
end;

procedure TLockSchema.TestInterruptedFirstInstall;
var
  Root, Tmp, Journal: string;
  Interrupted: TLwptResult;
  Entries: TLWPTDirectoryEntries;

  procedure CheckMissingRecord(const APath, AMessage: string);
  var Original, Before: string;
  begin
    Original := ReadBinaryFile(APath);
    Expect<Boolean>(DeleteFile(APath)).ToBe(True);
    Before := ProjectSnapshot(Root, [INSTALL_LOCK]);
    ExpectFailureWith('incomplete journal', Run(Root, ['repair']), AMessage);
    Expect<string>(ProjectSnapshot(Root, [INSTALL_LOCK])).ToBe(Before);
    ExpectFailureWith('install with incomplete journal', Run(Root, ['install']), AMessage);
    Expect<string>(ProjectSnapshot(Root, [INSTALL_LOCK])).ToBe(Before);
    WriteExactFile(APath, Original);
  end;

begin
  Root := NewRoot('first');
  WriteLocalPackage(Root + '/local', 'local');
  WriteExactFile(Root + '/' + MANIFEST_FILE, '[package]'#10'name = "first"'#10
    + '[dependencies]'#10'local = "./local"'#10);
  Interrupted := RunLwptTesting(['install'], Root,
    [PROJECT_NAME + '_CACHE_DIR=' + FCacheRoot,
     PROJECT_NAME + '_TEST_HALT_AFTER_ORPHAN_PRUNE=1']);
  Expect<Integer>(Interrupted.ExitCode).ToBe(90);
  Expect<Boolean>(HasPendingRollback(Root + '/.lwpt/tmp')).ToBe(True);
  { All three outputs were published by the interrupted process. }
  Expect<Boolean>(FileExists(Root + '/' + LOCKFILE)).ToBe(True);
  Expect<Boolean>(FileExists(Root + '/' + CFG_FILE)).ToBe(True);
  Expect<Boolean>(DirectoryExists(Root + '/.lwpt/modules/local')).ToBe(True);
  Tmp := Root + '/.lwpt/tmp/';
  Entries := ListDirectoryEntries(Tmp, 'install-transaction.*', faDirectory);
  Expect<Integer>(Length(Entries)).ToBe(1);
  Journal := Tmp + Entries[0].Name + '/';
  Entries := ListDirectoryEntries(Journal, 'rollback-lockfile.*' + RollbackMarkerSuffix, faAnyFile);
  Expect<Integer>(Length(Entries)).ToBe(1);
  CheckMissingRecord(Journal + Entries[0].Name, 'missing lockfile rollback record');
  Entries := ListDirectoryEntries(Journal, 'rollback-cfg.*' + RollbackMarkerSuffix, faAnyFile);
  Expect<Integer>(Length(Entries)).ToBe(1);
  CheckMissingRecord(Journal + Entries[0].Name, 'missing cfg rollback record');
  CheckMissingRecord(Journal + 'transaction.state', 'missing transaction state');
  ExpectSuccess('repair first install', Run(Root, ['repair']));
  Expect<Boolean>(FileExists(Root + '/' + LOCKFILE)).ToBe(False);
  Expect<Boolean>(FileExists(Root + '/' + CFG_FILE)).ToBe(False);
  Expect<Boolean>(DirectoryExists(Root + '/.lwpt/modules/local')).ToBe(False);
  Expect<Boolean>(HasPendingRollback(Root + '/.lwpt/tmp')).ToBe(False);
  ExpectSuccess('retry first install', Run(Root, ['install']));
end;

procedure TLockSchema.TestDamagedRecoverySet;
var Root, Transaction, Cfg, ModuleDir, Backup, Before: string;
begin
  Seed('damaged', Root);
  Transaction := Root + '/.lwpt/tmp/install-transaction.test';
  WriteExactFile(Transaction + '/transaction.state', 'pending'#10);
  Expect<Boolean>(AtomicRetainPath(ExpandFileName(Root + '/' + LOCKFILE),
    Transaction, 'lockfile', Backup)).ToBe(True);
  Cfg := ExpandFileName(Root + '/' + CFG_FILE);
  Expect<Boolean>(AtomicRetainPath(Cfg, Transaction, 'cfg', Backup)).ToBe(True);
  WriteExactFile(Cfg, '# published'#10);
  ModuleDir := ExpandFileName(Root + '/.lwpt/modules/shared');
  Expect<Boolean>(AtomicRetainPath(ModuleDir, Transaction, 'module-shared', Backup)).ToBe(True);
  WriteExactFile(Backup + '/incomplete', 'changed'#10);
  Before := ProjectSnapshot(Root, []);
  ExpectFailureWith('damaged module', Run(Root, ['repair']), 'retained copy');
  Expect<string>(ProjectSnapshot(Root, [])).ToBe(Before);
  Expect<Boolean>(DeleteFile(Backup + '/incomplete')).ToBe(True);
  ExpectSuccess('retry complete set', Run(Root, ['repair']));
  Expect<Boolean>(ReadBinaryFile(Cfg) <> '# published'#10).ToBe(True);
end;

procedure TLockSchema.TestUnrelatedRecoveryPath;
var Root, Transaction, Notes, Backup, Before: string;
begin
  Seed('unrelated', Root);
  Transaction := Root + '/.lwpt/tmp/install-transaction.test';
  WriteExactFile(Transaction + '/transaction.state', 'pending'#10);
  Notes := ExpandFileName(Root + '/notes.txt');
  Expect<Boolean>(AtomicRetainPath(Notes, Transaction, 'cfg', Backup)).ToBe(True);
  WriteExactFile(Notes, 'keep'#10);
  Before := ProjectSnapshot(Root, []);
  ExpectFailureWith('unrelated destination', Run(Root, ['repair']), 'rollback destination');
  Expect<string>(ProjectSnapshot(Root, [])).ToBe(Before);
  AtomicDiscardRetainedPath(Backup);

  { The writer always records an absolute destination in normal form. }
  Notes := ExpandFileName(Root + '/.lwpt/modules') + PathDelim + '.' + PathDelim + 'shared';
  Expect<Boolean>(AtomicRetainPath(Notes, Transaction, 'module-shared', Backup)).ToBe(True);
  Before := ProjectSnapshot(Root, []);
  ExpectFailureWith('noncanonical destination', Run(Root, ['repair']),
    'invalid rollback destination: ' + Notes);
  Expect<string>(ProjectSnapshot(Root, [])).ToBe(Before);
end;

procedure TLockSchema.TestUnsupportedRetainedLock;
var Root, Current, Transaction, UnitPath: string;

  procedure Check(const AInvalid, AReason: string);
  var Backup, Before: string;
  begin
    Expect<Boolean>(AInvalid <> Current).ToBe(True);
    WriteExactFile(Root + '/' + LOCKFILE, AInvalid);
    Expect<Boolean>(AtomicRetainPath(ExpandFileName(Root + '/' + LOCKFILE),
      Transaction, 'lockfile', Backup)).ToBe(True);
    WriteExactFile(Root + '/' + LOCKFILE, Current);
    Before := ProjectSnapshot(Root, []);
    ExpectFailureWith('repair', Run(Root, ['repair']), AReason);
    Expect<string>(ProjectSnapshot(Root, [])).ToBe(Before);
    ExpectFailureWith('offline', Run(Root, ['install', '--offline']), AReason);
    Expect<string>(ProjectSnapshot(Root, [])).ToBe(Before);
    AtomicDiscardRetainedPath(Backup);
  end;

begin
  Current := Seed('saved-lock', Root);
  Transaction := Root + '/.lwpt/tmp/install-transaction.test';
  PlantModuleRollback(Root, 'shared');
  UnitPath := Root + '/.lwpt/modules/shared/source/shared.pas';
  Expect<Boolean>(DeleteFile(UnitPath)).ToBe(True);
  ClearRequests;
  Check(UnsupportedLock(Current), 'requires v4');
  Check(StringReplace(Current, 'sourceIdentity = ', 'unknown = ', []), 'sourceIdentity');
  Check(StringReplace(Current, 'sha256-tree2:', 'sha256:', []), 'computedHash');
  Expect<string>(Requests).ToBe('');
  ExpectSuccess('recover after restoring evidence', Run(Root, ['repair']));
  Expect<Boolean>(FileExists(UnitPath)).ToBe(True);
  Expect<string>(LockText(Root)).ToBe(Current);
end;

procedure TLockSchema.TestForeignTransaction;
var Root, Other, Original, Copied, Before, OtherBefore: string;
begin
  Seed('original', Root);
  Seed('copy', Other);
  PlantModuleRollback(Root, 'shared');
  Original := Root + '/.lwpt/tmp/install-transaction.test';
  Copied := Other + '/.lwpt/tmp/install-transaction.test';
  ForceDirectories(Copied);
  CopyDirTree(Original, Copied);
  Expect<Boolean>(DeleteFile(Root + '/.lwpt/modules/shared/source/shared.pas')).ToBe(True);
  Before := ProjectSnapshot(Root, []);
  OtherBefore := ProjectSnapshot(Other, []);
  ExpectFailureWith('copied recovery', Run(Other, ['repair']), 'outside this project');
  Expect<string>(ProjectSnapshot(Root, [])).ToBe(Before);
  Expect<string>(ProjectSnapshot(Other, [])).ToBe(OtherBefore);
  ExpectSuccess('original recovery', Run(Root, ['repair']));
  Expect<Boolean>(FileExists(Root + '/.lwpt/modules/shared/source/shared.pas')).ToBe(True);
end;

procedure TLockSchema.TestOfflineRecoversInterruptedInstall;
var Root, V4, UnitPath: string; Outcome: TLwptResult;
begin
  V4 := Seed('offline-rollback', Root);
  PlantModuleRollback(Root, 'shared');
  UnitPath := Root + '/.lwpt/modules/shared/source/shared.pas';
  Expect<Boolean>(DeleteFile(UnitPath)).ToBe(True);
  Outcome := Run(Root, ['install', '--offline']);
  ExpectSuccess('install rollback', Outcome);
  Expect<Boolean>(FileExists(UnitPath)).ToBe(True);
  Expect<Boolean>(HasPendingRollback(Root + '/.lwpt/tmp')).ToBe(False);
  Expect<string>(LockText(Root)).ToBe(V4);
end;

{ ---------------------------------------------------------------------------
  --frozen under v4 (section 4)
  --------------------------------------------------------------------------- }

procedure TLockSchema.TestSubstitutionFailsFrozenForLockedKinds;
var Root, V4, Before, Module, Saved: string; Index: Integer;
const
  NAMES: array[0..2] of string = ('shared', 'local-dep', 'workspace-dep');
  UNITS: array[0..2] of string = ('source/shared.pas',
    'source/local_dep.pas', 'source/workspace_dep.pas');
begin
  V4 := Seed('frozen-layout', Root);
  for Index := 0 to High(NAMES) do
  begin
    Module := Root + '/.lwpt/modules/' + NAMES[Index];
    Saved := Root + '/saved-' + IntToStr(Index);
    RecursiveDelete(Saved);
    CopyDirTree(Module, Saved);
    Before := HashTree(Module);
    SubstituteModuleLayout(Module, UNITS[Index]);
    Expect<Boolean>(HashTree(Module) <> Before).ToBe(True);
    ExpectFailureWith('frozen layout ' + NAMES[Index],
      Run(Root, ['install', '--frozen']),
      'tree hash mismatch for "' + NAMES[Index] + '"');
    Expect<string>(LockText(Root)).ToBe(V4);
    RecursiveDelete(Module);
    CopyDirTree(Saved, Module);
    RecursiveDelete(Saved);
  end;
  ExpectSuccess('frozen restored', Run(Root, ['install', '--frozen']));
end;

procedure TLockSchema.TestSubstitutionFailsFrozenForURL;
var
  Root, Lock, Module, Archives: string;
  Entries: TByteArrays;
  Mock: TMockHTTPServer;
  Outcome: TLwptResult;
begin
  Root := NewRoot('frozen-url');
  WriteExactFile(Root + '/source/main.pas',
    'program main;'#10 + '{$mode delphi}{$H+}'#10 + 'begin end.'#10);
  WriteExactFile(Root + '/lwpt.toml', '[package]'#10 + 'name = "url"'#10
    + 'version = "1.0.0"'#10 + 'units = ["source"]'#10 + '[dependencies]'#10
    + 'direct = "https://example.invalid/direct.tar.gz"'#10);
  SetLength(Entries, 2);
  Entries[0] := MakeRegularFileEntry('direct-fixture/lwpt.toml',
    BytesOf('[package]'#10 + 'name = "direct"'#10 + 'version = "1.0.0"'#10
      + 'units = ["source"]'#10));
  Entries[1] := MakeRegularFileEntry('direct-fixture/source/direct.pas',
    BytesOf('unit direct;'#10 + 'interface'#10 + 'implementation'#10
      + 'end.'#10));
  Mock := TMockHTTPServer.Create(BuildSimpleResponse(Gzip(BuildTar(Entries))));
  try
    Mock.Start;
    Outcome := RunLwptTesting(['install'], Root,
      [PROJECT_NAME + '_CACHE_DIR=' + FCacheRoot,
       ARCHIVE_ORIGIN_ENV + '=http://127.0.0.1:' + IntToStr(Mock.Port),
       ARCHIVE_TIMEOUT_ENV + '=5000']);
    Expect<Boolean>(Mock.WaitDone(5000)).ToBe(True);
  finally
    Mock.Free;
  end;
  ExpectSuccess('url install', Outcome);
  Lock := LockText(Root);
  Expect<Boolean>(IsTreeDigest(LockEntryField(Lock, 'direct', 'computedHash')))
    .ToBe(True);
  Archives := ProjectSnapshot(Root + '/.lwpt/archives', []);
  Module := Root + '/.lwpt/modules/direct';
  SubstituteModuleLayout(Module, 'source/direct.pas');
  ExpectFailureWith('url frozen layout', RunLwpt(['install', '--frozen'], Root),
    'tree hash mismatch for "direct"');
  Expect<string>(LockText(Root)).ToBe(Lock);
  Expect<string>(ProjectSnapshot(Root + '/.lwpt/archives', [])).ToBe(Archives);
end;

{$IFDEF UNIX}
procedure TLockSchema.TestFrozenRefusesLinksInModules;
var Root, Module: string;
begin
  Seed('frozen-links', Root);
  Module := Root + '/.lwpt/modules/shared';
  { A file link that reads the same bytes still fails: LWPT never installs
    links. }
  Expect<Integer>(FpSymlink('shared.pas', PAnsiChar(Module
    + '/source/copy.pas'))).ToBe(0);
  ExpectFailureWith('frozen file link', Run(Root, ['install', '--frozen']),
    '.lwpt/modules/shared/source/copy.pas. ' + PROGRAM_NAME
    + ' never installs links');
  DeleteFile(Module + '/source/copy.pas');
  { A directory link is invisible to the digest, but FPC would read it. }
  Expect<Integer>(FpSymlink(PAnsiChar(Root + '/local-dep/source'),
    PAnsiChar(Module + '/extra'))).ToBe(0);
  ExpectFailureWith('frozen directory link',
    Run(Root, ['install', '--frozen']),
    '.lwpt/modules/shared/extra. ' + PROGRAM_NAME + ' never installs links');
  DeleteFile(Module + '/extra');
  Expect<Integer>(FpSymlink('missing.pas', PAnsiChar(Module
    + '/source/gone.pas'))).ToBe(0);
  ExpectFailureWith('frozen dangling link',
    Run(Root, ['install', '--frozen']),
    '.lwpt/modules/shared/source/gone.pas. ' + PROGRAM_NAME
    + ' never installs links');
  DeleteFile(Module + '/source/gone.pas');
  ExpectSuccess('frozen without links', Run(Root, ['install', '--frozen']));
end;
{$ELSE}
procedure TLockSchema.TestFrozenRefusesLinksInModules;
begin
end;
{$ENDIF}

procedure TLockSchema.SetupTests;
begin
  Test('install writes schema v4 with sha256-tree2 digests',
    TestInstallWritesSchemaV4);
  Test('every lock reader refuses a v3 lock and changes nothing',
    TestEveryReaderRefusesV3AndChangesNothing);
  Test('repair leaves an unsupported lock and installed contents alone',
    TestRepairLeavesUnsupportedLockAlone);
  Test('repair leaves a v4 lock alone', TestRepairLeavesV4Alone);
  Test('repair restores a pending transaction', TestRepairRecoversInterruptedInstall);
  Test('repair restores absence after an interrupted first install', TestInterruptedFirstInstall);
  Test('a damaged module copy prevents partial recovery', TestDamagedRecoverySet);
  Test('only transaction outputs can be restored', TestUnrelatedRecoveryPath);
  Test('an unsupported saved lock leaves the entire transaction intact',
    TestUnsupportedRetainedLock);
  Test('a copied journal cannot restore another checkout', TestForeignTransaction);
  Test('offline install restores a pending transaction', TestOfflineRecoversInterruptedInstall);
  Test('#352: --frozen fails a git-host, local, or workspace layout '
    + 'substitution', TestSubstitutionFailsFrozenForLockedKinds);
  Test('#352: --frozen fails a URL layout substitution',
    TestSubstitutionFailsFrozenForURL);
  {$IFDEF UNIX}
  Test('--frozen refuses file, directory, and dangling links in a module',
    TestFrozenRefusesLinksInModules);
  {$ELSE}
  Skip('--frozen refuses file, directory, and dangling links in a module',
    TestFrozenRefusesLinksInModules, 'link fixtures need FpSymlink');
  {$ENDIF}
end;

begin
  if ParamStr(1) = RECORD_HOOK then
  begin
    WriteExactFile(ExpandFileName(HOOK_MARKER), 'ran'#10);
    Halt(0);
  end;
  TestRunnerProgram.AddSuite(TLockSchema.Create(
    'lockfile schema v4'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

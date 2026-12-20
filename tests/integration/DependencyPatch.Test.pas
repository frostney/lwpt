{ Real CLI, local sources and a second checkout containing only the
  files a consumer commits. The compile uses the generated response file. }
program DependencyPatch.Test;

{$mode delphi}{$H+}

uses
  Classes,
  SysUtils,

  LWPT.Core,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch;

const
  UnitPath = 'src/MessageUnit.pas';
  Module = MODULES_DIR + '/leaf/';
  EditRoot = PATCH_EDITS_DIR + '/leaf';
  EditFiles = EditRoot + '/files/';
  Patch = 'patches/leaf.patch';
  MainManifest = '[package]'#10'name = "consumer"'#10'version = "1.0.0"'#10
    + 'units = ["src"]'#10;
  Direct = '[dependencies]'#10'leaf = "./vendor/leaf" # keep'#10;
  Source = 'unit MessageUnit;'#10'interface'#10'const MessageText = ''before'';'#10
    + 'implementation'#10'end.'#10;

type
  TDependencyPatches = class(TTestSuite)
  private
    FRoot: string;
    function Run(const AArgs: array of string): string;
    procedure Refuse(const AArgs: array of string; const AReason: string);
    procedure Edit;
    procedure Commit;
    function Read(const APath: string): string;
  protected
    procedure BeforeEach; override;
  public
    procedure SetupTests; override;
    procedure TestFreshCheckout;
    procedure TestChangesAndConflict;
    procedure TestRollback;
    procedure TestContinuedEdit;
    procedure TestPolicyAndRemoval;
    procedure TestIntegrity;
    procedure TestInvalidEdit;
    procedure TestCrashRecovery;
    procedure TestPathSafety;
  end;

function TDependencyPatches.Run(const AArgs: array of string): string;
var
  Child: TLwptResult;
begin
  Child := RunLwpt(AArgs, FRoot);
  if Child.ExitCode <> 0 then Fail(Child.Stdout + Child.Stderr);
  Result := Child.Stdout;
end;

procedure TDependencyPatches.Refuse(const AArgs: array of string; const AReason: string);
var
  Child: TLwptResult;
begin
  Child := RunLwpt(AArgs, FRoot);
  if (Child.ExitCode = 0) or (Pos(AReason, Child.Stderr) = 0) then
    Fail('expected rejection containing "' + AReason + '", got ' + Child.Stdout + Child.Stderr);
end;

function TDependencyPatches.Read(const APath: string): string;
begin
  Result := ReadBinaryFile(FRoot + '/' + APath);
end;

procedure TDependencyPatches.BeforeEach;
begin
  FRoot := CreateScratchRoot('dependency-patch') + '/project';
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, MainManifest + Direct);
  WriteTextFile(FRoot + '/src/demo.pas', 'program demo;'#10'uses MessageUnit;'#10
    + 'begin WriteLn(MessageText); end.'#10);
  WriteTextFile(FRoot + '/vendor/leaf/' + MANIFEST_FILE,
    '[package]'#10'name = "leaf"'#10'version = "1.0.0"'#10'units = ["src"]'#10);
  WriteTextFile(FRoot + '/vendor/leaf/' + UnitPath, Source);
  WriteTextFile(FRoot + '/vendor/leaf/old.txt', 'previous'#10);
  Run(['install']);
end;

procedure TDependencyPatches.Edit;
begin
  Run(['patch', 'leaf']);
  WriteTextFile(FRoot + '/' + EditFiles + UnitPath,
    StringReplace(Source, 'before', 'after', []));
  WriteTextFile(FRoot + '/' + EditFiles + 'new file.txt', 'also added'#10);
  Expect<Boolean>(DeleteFile(FRoot + '/' + EditFiles + 'old.txt')).ToBe(True);
  Expect<Boolean>(Pos('before', Read(Module + UnitPath)) > 0).ToBe(True);
end;

procedure TDependencyPatches.Commit;
begin
  Edit;
  Run(['patch', 'leaf', '--commit']);
  Expect<Boolean>(Pos('after', Read(Module + UnitPath)) > 0).ToBe(True);
  Expect<Boolean>(Pos('before', Read('vendor/leaf/' + UnitPath)) > 0).ToBe(True);
  Expect<Boolean>(Pos('patchHash = "sha256:', Read(LOCKFILE)) > 0).ToBe(True);
  Expect<Boolean>(Pos('patch = "' + Patch + '"', Read(MANIFEST_FILE)) > 0).ToBe(True);
  Expect<Boolean>(Pos('# keep', Read(MANIFEST_FILE)) > 0).ToBe(True);
  Expect<Boolean>(not FileExists(FRoot + '/' + Module + 'old.txt')).ToBe(True);
  Expect<Boolean>(Pos('also added', Read(Module + 'new file.txt')) > 0).ToBe(True);
end;

procedure TDependencyPatches.TestFreshCheckout;
var
  Fresh, Output, SavedLock: string;
  Child: TLwptResult;
begin
  Commit;
  SavedLock := Read(LOCKFILE);
  Fresh := ExtractFileDir(FRoot) + '/clean';
  ForceDirectories(Fresh);
  CopyDirTree(FRoot + '/src', Fresh + '/src');
  CopyDirTree(FRoot + '/vendor', Fresh + '/vendor');
  CopyDirTree(FRoot + '/patches', Fresh + '/patches');
  CopyDirTree(FRoot + '/' + MODULES_DIR, Fresh + '/' + MODULES_DIR);
  Expect<Boolean>(CopyFileContent(FRoot + '/' + CFG_FILE, Fresh + '/' + CFG_FILE)).ToBe(True);
  Expect<Boolean>(CopyFileContent(FRoot + '/' + MANIFEST_FILE, Fresh + '/' + MANIFEST_FILE)).ToBe(True);
  Expect<Boolean>(CopyFileContent(FRoot + '/' + LOCKFILE, Fresh + '/' + LOCKFILE)).ToBe(True);
  ForceDirectories(Fresh + '/build');
  if RunChildCommand(Fresh, TestCompilerExecutable,
    ['-Mdelphi', '@' + CFG_FILE, '-FUbuild', '-FEbuild', 'src/demo.pas'], Output) <> 0 then
    Fail(Output);
  Expect<Integer>(RunChildCommand(Fresh, ExpectedExe(Fresh + '/build/demo'), [], Output)).ToBe(0);
  Expect<string>(Trim(Output)).ToBe('after');
  Child := RunLwpt(['install', '--frozen'], Fresh);
  if Child.ExitCode <> 0 then Fail(Child.Stdout + Child.Stderr);
  RecursiveDelete(Fresh + '/' + MODULES_DIR);
  Child := RunLwpt(['install', '--offline'], Fresh);
  if Child.ExitCode <> 0 then Fail(Child.Stdout + Child.Stderr);
  Expect<string>(ReadBinaryFile(Fresh + '/' + LOCKFILE)).ToBe(SavedLock);
  Expect<string>(ReadBinaryFile(Fresh + '/' + Module + UnitPath)).ToBe(Read(Module + UnitPath));
  Expect<Boolean>(Pos('"reason":"patch"', Run(['install', '--preview', 'leaf', '--json'])) > 0)
    .ToBe(True);
end;

procedure TDependencyPatches.TestChangesAndConflict;
var
  SavedLock, SavedUnit, SavedPatch, Updated: string;
begin
  Commit;
  WriteTextFile(FRoot + '/vendor/leaf/' + MANIFEST_FILE,
    '[package]'#10'name = "leaf"'#10'version = "1.1.0"'#10'units = ["src"]'#10);
  Updated := '{ new upstream header }'#10 + Source;
  WriteTextFile(FRoot + '/vendor/leaf/' + UnitPath, Updated);
  Run(['install']);
  Run(['install', '--frozen']);
  SavedUnit := Read(Module + UnitPath);
  Expect<Boolean>(Pos('new upstream header', SavedUnit) > 0).ToBe(True);
  Expect<Boolean>(Pos('after', SavedUnit) > 0).ToBe(True);
  SavedLock := Read(LOCKFILE);
  SavedPatch := Read(Patch);
  WriteTextFile(FRoot + '/vendor/leaf/' + UnitPath, StringReplace(Updated, 'before', 'conflict', []));
  Refuse(['install'], 'hunk 1');
  Refuse(['install'], 'dependency "leaf"');
  Expect<string>(Read(LOCKFILE)).ToBe(SavedLock);
  Expect<string>(Read(Module + UnitPath)).ToBe(SavedUnit);
  Expect<string>(Read(Patch)).ToBe(SavedPatch);
  Expect<Boolean>(FileExists(FRoot + '/' + Module + 'new file.txt')).ToBe(True);
end;

procedure TDependencyPatches.TestRollback;
var
  Child: TLwptResult;
  Manifest, Lock, Installed: string;
begin
  Edit;
  Manifest := Read(MANIFEST_FILE);
  Lock := Read(LOCKFILE);
  Installed := Read(Module + UnitPath);
  Child := RunLwptTesting(['patch', 'leaf', '--commit'], FRoot,
    [PROJECT_NAME + '_TEST_FAIL_AFTER_MANIFEST=1']);
  if Pos('injected failure after manifest', Child.Stderr) = 0 then Fail(Child.Stderr);
  Expect<string>(Read(MANIFEST_FILE)).ToBe(Manifest);
  Expect<string>(Read(LOCKFILE)).ToBe(Lock);
  Expect<string>(Read(Module + UnitPath)).ToBe(Installed);
  Expect<Boolean>(FileExists(FRoot + '/' + Patch)).ToBe(False);
  Expect<Boolean>(Pos('after', Read(EditFiles + UnitPath)) > 0).ToBe(True);
  Run(['install', '--frozen']);
  Run(['patch', 'leaf', '--commit']);
  Run(['install', '--frozen']);
end;

procedure TDependencyPatches.TestContinuedEdit;
var
  First, Current: string;
  Child: TLwptResult;
begin
  Commit;
  First := Read(Patch);
  Refuse(['patch', 'leaf', '--commit'], 'no changes');
  WriteTextFile(FRoot + '/' + EditFiles + UnitPath,
    StringReplace(Source, 'before', 'second', []));
  Child := RunLwptTesting(['patch', 'leaf', '--commit'], FRoot,
    [PROJECT_NAME + '_TEST_FAIL_AFTER_LOCK_WRITE=1']);
  if Pos('injected failure after lockfile', Child.Stderr) = 0 then Fail(Child.Stderr);
  Expect<string>(Read(Patch)).ToBe(First);
  Expect<Boolean>(Pos('after', Read(Module + UnitPath)) > 0).ToBe(True);
  Run(['install', '--frozen']);
  Run(['patch', 'leaf', '--commit']);
  Current := Read(Patch);
  Expect<Boolean>(Pos('second', Current) > 0).ToBe(True);
  Expect<Boolean>(Pos('before', Current) > 0).ToBe(True);
  Expect<Boolean>(Pos('after', Current) = 0).ToBe(True);
  Expect<Boolean>(Pos('second', Read(Module + UnitPath)) > 0).ToBe(True);
  Run(['install', '--frozen']);
  Run(['install', '--offline']);
end;

procedure TDependencyPatches.TestPolicyAndRemoval;
var
  SavedPatch: string;
begin
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, MainManifest
    + '[dev-dependencies]'#10'leaf = { source = "./vendor/leaf", exclude = ["*.tmp"] } # keep'#10);
  WriteTextFile(FRoot + '/vendor/leaf/ignored.tmp', 'ignored');
  Run(['install']);
  Commit;
  Expect<Boolean>(Pos('exclude = ["*.tmp"]', Read(MANIFEST_FILE)) > 0).ToBe(True);
  Expect<Boolean>(Pos('[dev-dependencies]', Read(MANIFEST_FILE)) > 0).ToBe(True);
  Expect<Boolean>(FileExists(FRoot + '/' + Module + 'ignored.tmp')).ToBe(False);
  SavedPatch := Read(Patch);
  Refuse(['add', './vendor/leaf', '--name', 'leaf'], 'has a patch');
  Run(['install', '--frozen']);
  Run(['remove', 'leaf']);
  Expect<Boolean>(DirectoryExists(FRoot + '/' + Module)).ToBe(False);
  Expect<Boolean>(Pos('patch = ', Read(MANIFEST_FILE)) = 0).ToBe(True);
  Expect<string>(Read(Patch)).ToBe(SavedPatch);
  Expect<Boolean>(FileExists(FRoot + '/' + EditFiles + UnitPath)).ToBe(True);
end;

procedure TDependencyPatches.TestInvalidEdit;
var
  Original, Target, Installed: string;
begin
  Edit;
  Original := Read(MANIFEST_FILE);
  Installed := Read(Module + UnitPath);
  Target := FRoot + '/' + EditFiles + MANIFEST_FILE;
  WriteTextFile(Target, '[package]'#10'name = "changed"'#10);
  Refuse(['patch', 'leaf', '--commit'], 'package metadata');
  Expect<string>(Read(MANIFEST_FILE)).ToBe(Original);
  Expect<Boolean>(FileExists(FRoot + '/' + Patch)).ToBe(False);
  WriteTextFile(Target, Read(Module + MANIFEST_FILE));
  WriteTextFile(FRoot + '/' + Patch, 'independent notes'#10);
  Refuse(['patch', 'leaf', '--commit'], 'unrelated file');
  Expect<Boolean>(Pos('independent notes', Read(Patch)) > 0).ToBe(True);
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, Original + '# unrelated edit'#10);
  Refuse(['patch', 'leaf', '--commit'], 'changed since the edit');
  Expect<string>(Read(Module + UnitPath)).ToBe(Installed);
end;

procedure TDependencyPatches.TestCrashRecovery;
var
  Child: TLwptResult;
  PreviousManifest, PreviousLock: string;
begin
  Edit;
  PreviousManifest := Read(MANIFEST_FILE);
  PreviousLock := Read(LOCKFILE);
  Child := RunLwptTesting(['patch', 'leaf', '--commit'], FRoot,
    [PROJECT_NAME + '_TEST_HALT_AFTER_MANIFEST=1']);
  if Child.ExitCode <> 90 then Fail(Child.Stderr);
  Expect<Boolean>(FileExists(FRoot + '/' + Patch)).ToBe(True);
  Run(['repair']);
  Expect<string>(Read(MANIFEST_FILE)).ToBe(PreviousManifest);
  Expect<string>(Read(LOCKFILE)).ToBe(PreviousLock);
  Expect<Boolean>(FileExists(FRoot + '/' + Patch)).ToBe(False);
  Expect<Boolean>(Pos('after', Read(EditFiles + UnitPath)) > 0).ToBe(True);
  Run(['install', '--frozen']);
  Run(['patch', 'leaf', '--commit']);
  Run(['install', '--frozen']);
end;

procedure TDependencyPatches.TestIntegrity;
var
  Content: string;
begin
  Commit;
  Content := Read(Patch);
  WriteTextFile(FRoot + '/' + Patch, StringReplace(Content, 'after', 'altered', []));
  Refuse(['install', '--frozen'], 'patch changed');
  Refuse(['install', '--offline'], 'patch changed');
  WriteTextFile(FRoot + '/' + Patch, Content);
  Run(['install', '--frozen']);
  WriteTextFile(FRoot + '/' + Module + UnitPath, Source);
  Refuse(['install', '--frozen'], 'tree hash');
  Run(['install']);
  Run(['install', '--frozen']);
  Expect<Boolean>(Pos('after', Read(Module + UnitPath)) > 0).ToBe(True);
end;

procedure TDependencyPatches.TestPathSafety;
var
  Saved, Config: string;
begin
  Refuse(['patch', 'unknown'], 'direct dependency');
  Refuse(['patch', 'leaf', '--commit'], 'start an edit');
  Run(['patch', 'leaf']);
  Refuse(['patch', 'leaf'], 'already exists');
  Refuse(['patch', 'leaf', '--commit'], 'no changes');
  Saved := Read(Module + UnitPath);
  Config := MainManifest + '[dependencies]'#10'leaf = { source = "./vendor/leaf", patch = "';
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, Config + '../outside.patch" }'#10);
  Refuse(['install'], 'invalid patch path');
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, Config + Patch + '" }'#10);
  WriteTextFile(FRoot + '/' + Patch, '--- /dev/null'#10'+++ b/../outside.pas'#10
    + '@@ -0,0 +1,1 @@'#10'+outside'#10);
  Refuse(['install'], 'invalid patch path');
  Expect<Boolean>(FileExists(FRoot + '/' + MODULES_DIR + '/outside.pas')).ToBe(False);
  Expect<string>(Read(Module + UnitPath)).ToBe(Saved);
end;

procedure TDependencyPatches.SetupTests;
begin
  Test('fresh checkout builds without installation, then verifies and restores', TestFreshCheckout);
  Test('unrelated edits reapply and conflicts preserve committed state', TestChangesAndConflict);
  Test('a failed transaction restores the patch and leaves edits recoverable', TestRollback);
  Test('a further edit replaces the whole delta and can roll back', TestContinuedEdit);
  Test('dev dependency filters survive capture and remove retains authored patches', TestPolicyAndRemoval);
  Test('stale, conflicting and metadata edits preserve authored files', TestInvalidEdit);
  Test('repair recovers an interrupted patch commit and retains the edit', TestCrashRecovery);
  Test('frozen and offline verification bind both patch and installed tree', TestIntegrity);
  Test('invalid names, repeated starts and unsafe paths fail before publication', TestPathSafety);
end;

begin
  TestRunnerProgram.AddSuite(TDependencyPatches.Create('dependency patches'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

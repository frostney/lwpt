{ Real CLI, local sources and a second checkout containing only the
  files a consumer commits. The compile uses the generated response file. }
program DependencyPatch.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  Classes,
  SysUtils,

  LWPT.Core,
  {$IFDEF MSWINDOWS}
  LWPT.DependencyPatch,
  LWPT.Manifest,
  {$ENDIF}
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
    procedure TestRelocatedRecapture;
    procedure TestChangingUpstream;
    procedure TestRedirectedStorage;
    procedure TestReservedStorage;
    procedure TestHomeTemporaryPath;
    {$IFDEF UNIX}
    procedure TestAliasedRemoval;
    procedure TestLinkedLocalSnapshot;
    {$ENDIF}
    procedure TestWorkspaceSources;
    procedure TestHandoff;
    procedure TestReplacement;
    procedure TestFailedRollback;
    procedure TestLocalPatchLocation;
    procedure TestEmptyModule;
    procedure TestIncompatibleTarget;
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
  First, Current, SavedLock, SavedManifest: string;
  Child: TLwptResult;
begin
  Commit;
  First := Read(Patch);
  SavedLock := Read(LOCKFILE);
  SavedManifest := Read(MANIFEST_FILE);
  Refuse(['patch', 'leaf', '--commit'], 'no changes');
  WriteTextFile(FRoot + '/' + EditFiles + UnitPath,
    StringReplace(Source, 'before', 'second', []));
  Child := RunLwptTesting(['patch', 'leaf', '--commit'], FRoot,
    [PROJECT_NAME + '_TEST_SAVE_BEFORE_MANIFEST=1']);
  if Pos('changed while planning', Child.Stderr) = 0 then Fail(Child.Stderr);
  Expect<string>(Read(Patch)).ToBe(First);
  Expect<string>(Read(LOCKFILE)).ToBe(SavedLock);
  Expect<Boolean>(Pos('editor save', Read(MANIFEST_FILE)) > 0).ToBe(True);
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, SavedManifest);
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
    + '[dev-dependencies]'#10'leaf = { source = "./vendor/leaf", exclude = ["*.tmp"], } # keep'#10);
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

  { The original manifest can still be present when the patch has
    already landed. Its default location belongs to this dependency. }
  Child := RunLwptTesting(['patch', 'leaf', '--commit'], FRoot,
    [PROJECT_NAME + '_TEST_HALT_AFTER_MANIFEST=1']);
  if Child.ExitCode <> 90 then Fail(Child.Stderr);
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, PreviousManifest);
  {$IF DEFINED(BSD) AND NOT DEFINED(DARWIN)}
  { There a stopped move can leave the patch a second, temporary name. }
  MakeHardLink(FRoot + '/' + Patch, FRoot + '/' + Patch + '.copy.1.a.1.tmp');
  {$ENDIF}
  Run(['repair']);
  Expect<Boolean>(FileExists(FRoot + '/' + Patch + '.copy.1.a.1.tmp')).ToBe(False);
  Expect<Boolean>(FileExists(FRoot + '/' + Patch)).ToBe(False);
  Expect<string>(Read(LOCKFILE)).ToBe(PreviousLock);
  Expect<string>(Read(MANIFEST_FILE)).ToBe(PreviousManifest);
  Run(['patch', 'leaf', '--commit']);
  Run(['install', '--frozen']);
  {$IF DEFINED(BSD) AND NOT DEFINED(DARWIN)}
  MakeHardLink(FRoot + '/' + Patch, FRoot + '/' + Patch + '.incoming.1.a.1.tmp');
  Run(['install', '--frozen']);
  { A name that is not a temporary one stays and is still refused. }
  MakeHardLink(FRoot + '/' + Patch, FRoot + '/' + Patch + '.copy');
  Refuse(['install', '--frozen'], 'unlinked file');
  Expect<Boolean>(DeleteFile(FRoot + '/' + Patch + '.copy')).ToBe(True);
  { A stopped start leaves an empty edit directory. }
  WipeDir(FRoot + '/' + EditRoot);
  Expect<Boolean>(CreateDir(FRoot + '/' + EditRoot)).ToBe(True);
  Run(['patch', 'leaf']);
  {$ENDIF}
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
  {$IFDEF MSWINDOWS}
  OriginalPage: TSystemCodePage;
  Native: RawByteString;
  Dep: TDependency;
  Original, Edited: string;
  {$ENDIF}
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
  {$IFDEF MSWINDOWS}
  OriginalPage := DefaultSystemCodePage;
  try
    SetMultiByteConversionCodePage(1252);
    Native := 'x.pas';
    Native[1] := #$E9;
    SetCodePage(Native, 1252, False);
    Original := FRoot + '/unpatched';
    Edited := FRoot + '/edited';
    WriteTextFile(Original + '/' + Native, 'first'#10);
    WriteTextFile(Edited + '/' + Native, 'second'#10);
    Dep := Default(TDependency);
    Dep.Name := 'leaf';
    Dep.PatchFile := Patch;
    Dep.PatchText := CapturePatch(Original, Edited);
    Expect<Boolean>(Pos('a/'#$C3#$A9'.pas', Dep.PatchText) > 0).ToBe(True);
    ApplyDependencyPatch(Original, FRoot, Dep);
    Expect<string>(HashTree(Original)).ToBe(HashTree(Edited));
  finally
    SetMultiByteConversionCodePage(OriginalPage);
  end;
  {$ENDIF}
end;

procedure TDependencyPatches.TestRelocatedRecapture;
begin
  Run(['patch', 'leaf']);
  WriteTextFile(FRoot + '/' + EditFiles + 'old.txt', 'patched'#10);
  Run(['patch', 'leaf', '--commit']);
  Expect<Boolean>(RenameFile(FRoot + '/' + EditRoot, FRoot + '/saved-edit')).ToBe(True);
  WriteTextFile(FRoot + '/vendor/leaf/old.txt', 'patched'#10'previous'#10);
  Run(['install']);
  Run(['patch', 'leaf']);
  Expect<string>(Read(EditFiles + 'old.txt')).ToBe('patched'#10'patched'#10);
  WriteTextFile(FRoot + '/' + EditFiles + 'old.txt', 'first'#10'patched'#10);
  Run(['patch', 'leaf', '--commit']);
  Expect<string>(Read(Module + 'old.txt')).ToBe('first'#10'patched'#10);
  Run(['install', '--frozen']);
end;

procedure TDependencyPatches.TestChangingUpstream;
var
  Saved, Original: string;
begin
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, MainManifest + Direct
    + '[preinstall]'#10'add = { command = "' + TomlEscape(ExpandFileName(ParamStr(0)))
    + '", args = ["--add-upstream"] }'#10);
  Run(['patch', 'leaf']);
  WriteTextFile(FRoot + '/' + EditFiles + 'old.txt', 'first'#10);
  Run(['patch', 'leaf', '--commit']);
  Saved := Read(Patch);
  Original := Read(LOCKFILE);
  WriteTextFile(FRoot + '/' + EditFiles + 'old.txt', 'second'#10);
  WriteTextFile(FRoot + '/enable-hook', 'yes');
  Refuse(['patch', 'leaf', '--commit'], 'upstream changed');
  Expect<string>(Read(LOCKFILE)).ToBe(Original);
  Expect<string>(Read(Patch)).ToBe(Saved);
  Expect<string>(Read(EditFiles + 'old.txt')).ToBe('second' + LineEnding);
  Expect<string>(Read('vendor/leaf/added.txt')).ToBe('upstream' + LineEnding);
  Run(['install']);
  Expect<string>(Read(Module + 'added.txt')).ToBe('upstream' + LineEnding);
  Refuse(['patch', 'leaf', '--commit'], 'changed since the edit');
end;

procedure TDependencyPatches.TestRedirectedStorage;
var
  Saved, Original: string;

  procedure Overlap(const ADir: string);
  begin
    WriteTextFile(FRoot + '/' + MANIFEST_FILE, Original + 'tmp-dir = "' + ADir + '"'#10);
    Refuse(['install'], 'toolkit state');
    Refuse(['repair'], 'toolkit state');
    Expect<string>(Read(Patch)).ToBe(Saved);
    Expect<string>(Read(EditFiles + 'unfinished')).ToBe('keep' + LineEnding);
  end;

begin
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, MainManifest + Direct
    + '[' + PROGRAM_NAME + ']'#10'sessions-dir = "."'#10);
  Commit;
  Original := Read(MANIFEST_FILE);
  Saved := Read(Patch);
  WriteTextFile(FRoot + '/' + EditFiles + 'unfinished', 'keep');
  Overlap('patches');
  Overlap(PATCH_EDITS_DIR);
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, Original);
  Run(['install', '--frozen']);
  ForceDirectories(FRoot + '/fixes');
  Expect<Boolean>(RenameFile(FRoot + '/' + Patch, FRoot + '/fixes/my.patch')).ToBe(True);
  WriteTextFile(FRoot + '/' + MANIFEST_FILE,
    StringReplace(Original, Patch, 'fixes/my.patch', []) + 'tmp-dir = "fixes"'#10);
  Refuse(['remove', 'leaf'], 'toolkit state');
  Expect<string>(Read('fixes/my.patch')).ToBe(Saved);
end;

procedure TDependencyPatches.TestReservedStorage;
const
  Settings = MainManifest + Direct + '[' + PROGRAM_NAME + ']'#10;
begin
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, Settings + 'sessions-dir = "' + PATCH_EDITS_DIR + '"');
  Refuse(['patch', 'leaf'], 'overlap toolkit state');
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, Settings + 'modules-dir = "' + PATCH_EDITS_DIR + '/vendor"');
  Refuse(['install'], 'overlap toolkit state');
  Expect<Boolean>(DirectoryExists(FRoot + '/' + PATCH_EDITS_DIR)).ToBe(False);
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, Settings + 'sessions-dir = "."');
  Commit;
  Run(['install', '--frozen']);
  Run(['repair']);
  Run(['install', '--frozen']);
end;

procedure TDependencyPatches.TestHomeTemporaryPath;
var
  Base, Saved, Home, Path: string;
  Child: TLwptResult;
begin
  Commit;
  Base := Read(MANIFEST_FILE) + '[' + PROGRAM_NAME + ']'#10;
  Saved := Read(Patch);
  Home := ExtractFileDir(FRoot) + '/sandbox/home';
  ForceDirectories(Home);
  for Path in LWPT.Core.TStringArray.Create('patches', PATCH_EDITS_DIR) do
  begin
    WriteTextFile(FRoot + '/' + MANIFEST_FILE, Base + 'tmp-dir = "~/../' + Path + '"'#10);
    WriteTextFile(Home + '/../' + Path + '/old', 'residue');
    Child := RunLwpt(['repair'], FRoot, ['HOME=' + Home]);
    if Child.ExitCode <> 0 then Fail(Child.Stdout + Child.Stderr);
    Expect<Boolean>(FileExists(Home + '/../' + Path + '/old')).ToBe(False);
    Expect<string>(Read(Patch)).ToBe(Saved);
    Expect<Boolean>(Pos('after', Read(EditFiles + UnitPath)) > 0).ToBe(True);
  end;
end;

{$IFDEF UNIX}
procedure TDependencyPatches.TestAliasedRemoval;
var
  Saved, ManifestText: string;
begin
  Commit;
  Saved := Read(Patch);
  Expect<Integer>(FpSymlink(PChar('patches'), PChar(FRoot + '/generated'))).ToBe(0);
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, Read(MANIFEST_FILE)
    + '[' + PROGRAM_NAME + ']'#10'cfg-file = "generated/leaf.patch"'#10);
  ManifestText := Read(MANIFEST_FILE);
  Refuse(['remove', 'leaf'], 'outside toolkit state');
  Expect<string>(Read(Patch)).ToBe(Saved);
  Expect<string>(Read(MANIFEST_FILE)).ToBe(ManifestText);
end;

procedure TDependencyPatches.TestLinkedLocalSnapshot;
var
  PreviousLock, Saved, Link: string;
begin
  Link := FRoot + '/vendor/other/copy.txt';
  WriteTextFile(FRoot + '/vendor/other/present.txt', 'another file');
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, MainManifest + Direct + 'other = "./vendor/other"'#10);
  Expect<Integer>(FpSymlink(PChar('../../' + Patch), PChar(Link))).ToBe(0);
  Run(['install']);
  PreviousLock := Read(LOCKFILE);
  Edit;
  Refuse(['patch', 'leaf', '--commit'], 'changed during resolution');
  Expect<Boolean>(FileExists(FRoot + '/' + Patch)).ToBe(False);
  Expect<string>(Read(LOCKFILE)).ToBe(PreviousLock);
  Run(['install', '--frozen']);

  Expect<Boolean>(DeleteFile(Link)).ToBe(True);
  Run(['patch', 'leaf', '--commit']);
  Saved := Read(Patch);
  Expect<Integer>(FpSymlink(PChar('../../' + Patch), PChar(Link))).ToBe(0);
  Run(['install']);
  PreviousLock := Read(LOCKFILE);
  RecursiveDelete(FRoot + '/' + EditRoot);
  Run(['patch', 'leaf']);
  WriteTextFile(FRoot + '/' + EditFiles + UnitPath, StringReplace(Source, 'before', 'later', []));
  Refuse(['patch', 'leaf', '--commit'], 'changed during resolution');
  Expect<string>(Read(Patch)).ToBe(Saved);
  Expect<string>(Read(LOCKFILE)).ToBe(PreviousLock);
  Expect<Boolean>(Pos('later', Read(EditFiles + UnitPath)) > 0).ToBe(True);
  Run(['install', '--frozen']);
end;
{$ENDIF}

procedure TDependencyPatches.TestWorkspaceSources;
const
  Member = '[workspaces]'#10'include = ["packages/*"]'#10;
  Patched = 'Leaf = { source = "./vendor/leaf", patch = "patches/leaf.patch" }'#10;
  Plain = 'leaf = "./vendor/leaf"'#10;

  procedure CheckMember(const AName, ASource: string);
  begin
    WriteTextFile(FRoot + '/' + MANIFEST_FILE, MainManifest + Member
      + '[dependencies]'#10 + AName + ' = { source = "' + ASource + '", patch = "' + Patch + '" }'#10);
    Refuse(['patch', AName], 'workspace member');
    Refuse(['install'], 'workspace member');
    Refuse(['install', '--preview', AName], 'workspace member');
  end;

begin
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, MainManifest + '[dependencies]'#10 + Plain + Patched);
  Refuse(['install'], 'ambiguous direct dependency');
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, MainManifest + '[dependencies]'#10 + Patched + Plain);
  Refuse(['install', '--frozen'], 'ambiguous direct dependency');
  WriteTextFile(FRoot + '/packages/leaf/' + MANIFEST_FILE, Read('vendor/leaf/' + MANIFEST_FILE));
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, MainManifest + Member + Direct);
  Run(['install']);
  Commit;
  Run(['install', '--preview', 'leaf']);
  CheckMember('leaf', 'workspace:*');
  CheckMember('leaf', './packages/leaf');
  CheckMember('alt', './packages/leaf');
end;

procedure TDependencyPatches.TestHandoff;
var
  Child: TLwptResult;
  OriginalManifest, OriginalUnit: string;
begin
  OriginalManifest := Read(MANIFEST_FILE);
  OriginalUnit := Read(Module + UnitPath);
  Child := RunLwptTesting(['patch', 'leaf'], FRoot,
    [PROJECT_NAME + '_TEST_SAVE_BEFORE_EDIT_CREATE=1']);
  Expect<Boolean>(Child.ExitCode <> 0).ToBe(True);
  Expect<string>(Read(EditRoot + '/saved')).ToBe('C');
  Expect<Boolean>(RenameFile(FRoot + '/' + EditRoot, FRoot + '/backup')).ToBe(True);
  Edit;
  Child := RunLwptTesting(['patch', 'leaf', '--commit'], FRoot,
    [PROJECT_NAME + '_TEST_SAVE_BEFORE_PATCH_CREATE=1']);
  Expect<Boolean>(Child.ExitCode <> 0).ToBe(True);
  Expect<string>(Read(Patch)).ToBe('A');
  Expect<Boolean>(DeleteFile(FRoot + '/' + Patch)).ToBe(True);
  Child := RunLwptTesting(['patch', 'leaf', '--commit'], FRoot,
    [PROJECT_NAME + '_TEST_FAIL_AFTER_MANIFEST=1',
     PROJECT_NAME + '_TEST_SAVE_BEFORE_PATCH_ROLLBACK=1']);
  Expect<Boolean>(Child.ExitCode <> 0).ToBe(True);
  Expect<string>(Read(Patch)).ToBe('B');
  Expect<string>(Read(Module + UnitPath)).ToBe(OriginalUnit);
  Expect<string>(Read(MANIFEST_FILE)).ToBe(OriginalManifest);
  Run(['install', '--frozen']);
end;

procedure TDependencyPatches.TestReplacement;
var
  Child: TLwptResult;
  Saved, Original, Config: string;
begin
  Commit;
  Saved := Read(Patch);
  Original := Read(LOCKFILE);
  Config := Read(MANIFEST_FILE);
  WriteTextFile(FRoot + '/' + EditFiles + UnitPath, 'revised');
  Child := RunLwptTesting(['patch', 'leaf', '--commit'], FRoot,
    [PROJECT_NAME + '_TEST_SAVE_DURING_PATCH=replace']);
  if Pos('concurrent edits', Child.Stderr) = 0 then Fail(Child.Stderr);
  Expect<string>(Read(Patch)).ToBe('D');
  Expect<string>(Read(LOCKFILE)).ToBe(Original);
  AtomicWriteBytes(FRoot + '/' + Patch, FRoot, BytesOf(Saved));
  Child := RunLwptTesting(['patch', 'leaf', '--commit'], FRoot,
    [PROJECT_NAME + '_TEST_SAVE_BEFORE_MANIFEST=1', PROJECT_NAME + '_TEST_SAVE_DURING_PATCH=rollback']);
  Expect<Boolean>(Child.ExitCode <> 0).ToBe(True);
  Expect<string>(Read(Patch)).ToBe('D');
  Expect<string>(Read(LOCKFILE)).ToBe(Original);
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, Config);
  AtomicWriteBytes(FRoot + '/' + Patch, FRoot, BytesOf(Saved));
  Run(['install', '--frozen']);
end;

procedure TDependencyPatches.TestFailedRollback;
var
  Child: TLwptResult;
begin
  Edit;
  Child := RunLwptTesting(['patch', 'leaf', '--commit'], FRoot,
    [PROJECT_NAME + '_TEST_FAIL_AFTER_MANIFEST=1',
     PROJECT_NAME + '_TEST_FAIL_PATCH_ROLLBACK_DELETE=1']);
  Expect<Boolean>(Child.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(FileExists(FRoot + '/' + Patch)).ToBe(True);
  Run(['repair']);
  Expect<Boolean>(FileExists(FRoot + '/' + Patch)).ToBe(False);
  Run(['install', '--frozen']);
end;

procedure TDependencyPatches.TestLocalPatchLocation;
const
  Config = MainManifest + '[dependencies]'#10'leaf = { source = "./patches"';
var
  Original: string;
begin
  Expect<Boolean>(RenameFile(FRoot + '/vendor/leaf', FRoot + '/patches')).ToBe(True);
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, Config + ' }'#10);
  Run(['install']);
  Original := Read(LOCKFILE);
  Edit;
  Refuse(['patch', 'leaf', '--commit'], 'would become an input');
  Expect<Boolean>(FileExists(FRoot + '/' + Patch)).ToBe(False);
  Expect<string>(Read(LOCKFILE)).ToBe(Original);
  Run(['install', '--frozen']);
  Expect<Boolean>(RenameFile(FRoot + '/' + EditRoot, FRoot + '/saved')).ToBe(True);
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, Config + ', exclude = ["*.patch"] }'#10);
  WriteTextFile(FRoot + '/patches/.git/HEAD', 'metadata');
  Run(['install']);
  Edit;
  Run(['patch', 'leaf', '--commit']);
  Expect<Boolean>(Pos('.git', Read(Patch)) = 0).ToBe(True);
  Run(['install', '--frozen']);
end;

procedure TDependencyPatches.TestEmptyModule;
begin
  WriteTextFile(FRoot + '/' + MANIFEST_FILE, MainManifest + '[dependencies]'#10
    + 'leaf = { source = "./vendor/leaf", include = ["old.txt"] }'#10);
  Run(['install']);
  Run(['patch', 'leaf']);
  Expect<Boolean>(DeleteFile(FRoot + '/' + EditFiles + 'old.txt')).ToBe(True);
  Refuse(['patch', 'leaf', '--commit'], 'empty module');
  Expect<Boolean>(FileExists(FRoot + '/' + Module + 'old.txt')).ToBe(True);
  Run(['install', '--frozen']);
end;

procedure TDependencyPatches.TestIncompatibleTarget;
var
  Target, Original, Installed: string;
begin
  Commit;
  Original := Read(LOCKFILE);
  Target := FRoot + '/vendor/leaf/' + UnitPath;
  Installed := Read(Module + UnitPath);
  AtomicWriteBytes(Target, FRoot, BytesOf('incompatible'#13'line'));
  Refuse(['install'], UnitPath + '" hunk 1');
  AtomicWriteBytes(Target, FRoot, BytesOf(StringOfChar(#10, 250001)));
  Refuse(['install'], UnitPath + '" hunk 1');
  AtomicWriteBytes(Target, FRoot, TBytes.Create(1, 0, 2));
  Refuse(['install'], 'hunk 1');
  Expect<string>(Read(LOCKFILE)).ToBe(Original);
  Expect<string>(Read(Module + UnitPath)).ToBe(Installed);
  Expect<Boolean>(DeleteFile(Target)).ToBe(True);
  WriteTextFile(Target + '/inside', 'folder');
  Refuse(['install'], 'hunk 1');
  Expect<string>(Read(LOCKFILE)).ToBe(Original);
  Expect<string>(Read(Module + UnitPath)).ToBe(Installed);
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
  Test('recapture uses upstream when relocation creates identical blocks', TestRelocatedRecapture);
  Test('a hook cannot silently roll back upstream during continued editing', TestChangingUpstream);
  Test('protects authored patches and unfinished edits before temp cleanup', TestRedirectedStorage);
  Test('reserve edit storage consistently before creating it', TestReservedStorage);
  Test('repair cleans the same home-relative storage that install validates', TestHomeTemporaryPath);
  {$IFDEF UNIX}
  Test('a linked configuration parent cannot overwrite a removed patch', TestAliasedRemoval);
  Test('rollback when local file links observe a patch publication', TestLinkedLocalSnapshot);
  {$ENDIF}
  Test('ambiguous declarations fail and workspace eligibility follows the source', TestWorkspaceSources);
  Test('a concurrent save survives edit creation, publication and rollback', TestHandoff);
  Test('replacement and recovery keep the file actually displaced', TestReplacement);
  Test('repair retries removal of the newly published patch', TestFailedRollback);
  Test('avoids local source changes and skips unchanged repository metadata', TestLocalPatchLocation);
  Test('a patched module retains a file that a checkout can reproduce', TestEmptyModule);
  Test('binary and directory conflicts identify their hunk before publication', TestIncompatibleTarget);
end;

begin
  if ParamStr(1) = '--add-upstream' then
  begin
    if FileExists('enable-hook') then WriteTextFile('vendor/leaf/added.txt', 'upstream');
    Halt(0);
  end;
  TestRunnerProgram.AddSuite(TDependencyPatches.Create('dependency patches'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

{ PackageBoundaries.Test: what a dependency's own manifest and archive can
  reach. Names become directories in .lwpt, local sources become copies in
  the project and unit directories become compiler options, so each is
  checked before install writes anything. Every case runs the real CLI.
  Downloaded packages come from the private Git fixture. }
program PackageBoundaries.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  cthreads,
  {$ENDIF}
  Classes,
  SysUtils,

  LWPT.Core,
  LWPT.Install,
  TestingPascalLibrary,
  Tests.HTTPMockServer,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch,
  Tests.TarSynth;

type
  TPackageBoundaries = class(TTestSuite)
  private
    FScratch, FCase, FRoot, FFixture, FModules: string;
    procedure StartCase(const AName: string);
    procedure WriteRoot(const ATail: string);
    procedure WritePackage(const ADirectory, AName, ATail: string;
      const AUnits: string = '["source"]');
    { Serves the files "<path>=<content>" as release 1.0.0 of fixture/kit. }
    procedure ServeKit(const AFiles: array of string); overload;
    procedure ServeKit(const AFiles: array of string;
      const AExtra: TBytes); overload;
    procedure ServeContainedKit;
    procedure ExpectStableLock;
    procedure PatchFile(const APackage, APath: string);
    function KitManifest(const ATail: string;
      const AUnits: string = '["source"]'): string;
    function KitArchive(const AFiles: array of string;
      const AExtra: TBytes = nil): TBytes;
    function Run(const AArguments: array of string): TLwptResult;
    procedure ExpectRefusal(const AArguments, AMessages: array of string);
    procedure ExpectInstall(const AArguments: array of string);
    procedure ExpectNothingInstalled;
    procedure ExpectNeighbour;
    function Module(const APath: string): string;
  protected
    procedure BeforeAll; override;
  public
    procedure SetupTests; override;
    procedure TestRootNames;
    procedure TestDependencyNames;
    procedure TestNamesOutsideInstall;
    procedure TestLockNames;
    procedure TestDownloadedLocalSources;
    procedure TestDownloadedURLLocalSource;
    procedure TestContainedLocalSources;
    procedure TestPatchedContainer;
    procedure TestArchiveLinks;
    procedure TestLinkedModule;
    procedure TestModulesDirectory;
    procedure TestContainedNames;
    procedure TestContainedSpelling;
    procedure TestContainedPackageCannotLeave;
    procedure TestLocalPackageKeepsItsSources;
    procedure TestUnitDirectories;
    procedure TestSiblingUnitDirectories;
    procedure TestManifestDirectoryName;
    procedure TestLocalUnitDirectories;
    procedure TestStoreGuard;
  end;

const
  KitCommit = '1111111111111111111111111111111111111111';
  Escape = '../../../neighbour';
  KitDependency = '[dependencies]'#10'kit = "fixture/kit@1.0.0"'#10;
  UnitText = 'interface'#10'implementation'#10'end.'#10;
  Allowed = 'letters, digits';

procedure TPackageBoundaries.BeforeAll;
begin
  FScratch := CreateScratchRoot('package-boundaries');
end;

procedure TPackageBoundaries.StartCase(const AName: string);
begin
  FCase := FScratch + '/' + AName;
  RecursiveDelete(FCase);
  { TOML strings take the path on Windows only with "/". }
  {$IFDEF MSWINDOWS}
  FCase := StringReplace(FCase, '\', '/', [rfReplaceAll]);
  {$ENDIF}
  { "../../../neighbour" from .lwpt/modules is this directory. }
  WriteTextFile(FCase + '/neighbour/lwpt.toml',
    '[package]'#10'name = "neighbour"'#10'version = "1.0.0"'#10);
  { Compared byte for byte, and WriteTextFile writes the platform's line
    ending. }
  WriteBytesToFile(FCase + '/neighbour/private.txt', BytesOf('kept'#10));
  FRoot := FCase + '/project';
  FModules := MODULES_DIR;
  FFixture := FCase + '/fixture';
  WriteTextFile(FRoot + '/source/main.pas', 'program main;'#10'begin end.'#10);
end;

procedure TPackageBoundaries.WriteRoot(const ATail: string);
begin
  WritePackage(FRoot, 'consumer', ATail);
end;

procedure TPackageBoundaries.WritePackage(const ADirectory, AName,
  ATail, AUnits: string);
begin
  WriteTextFile(ADirectory + '/lwpt.toml', '[package]'#10'name = "' + AName
    + '"'#10'version = "1.0.0"'#10'units = ' + AUnits + #10 + ATail);
end;

function TPackageBoundaries.KitManifest(const ATail, AUnits: string): string;
begin
  Result := 'lwpt.toml=[package]'#10'name = "kit"'#10'version = "1.0.0"'#10
    + 'units = ' + AUnits + #10 + ATail;
end;

function TPackageBoundaries.KitArchive(const AFiles: array of string;
  const AExtra: TBytes): TBytes;
var
  Entries: TByteArrays;
  I, Split: Integer;
begin
  Entries := nil;
  SetLength(Entries, Length(AFiles) + 1);
  for I := 0 to High(AFiles) do
  begin
    Split := Pos('=', AFiles[I]);
    Entries[I] := MakeRegularFileEntry('kit-1/' + Copy(AFiles[I], 1, Split - 1),
      BytesOf(Copy(AFiles[I], Split + 1, MaxInt)));
  end;
  Entries[High(Entries)] := MakeRegularFileEntry('kit-1/source/KitUnit.pas',
    BytesOf('unit KitUnit;'#10 + UnitText));
  if AExtra <> nil then
  begin
    SetLength(Entries, Length(Entries) + 1);
    Entries[High(Entries)] := AExtra;
  end;
  Result := Gzip(BuildTar(Entries));
end;

procedure TPackageBoundaries.ServeKit(const AFiles: array of string);
begin
  ServeKit(AFiles, nil);
end;

procedure TPackageBoundaries.ServeKit(const AFiles: array of string;
  const AExtra: TBytes);
begin
  WriteTextFile(FFixture + '/refs/kit.refs', 'tag|v1.0.0|' + KitCommit + '|'#10);
  ForceDirectories(FFixture + '/archives/kit');
  WriteBytesToFile(FFixture + '/archives/kit/' + KitCommit + '.tar.gz',
    KitArchive(AFiles, AExtra));
end;

function TPackageBoundaries.Run(const AArguments: array of string): TLwptResult;
begin
  Result := RunLwptTesting(AArguments, FRoot,
    [PROJECT_NAME + '_TEST_GIT_FIXTURE_DIR=' + FFixture,
     PROJECT_NAME + '_CACHE_DIR=' + FCase + '/cache']);
end;

procedure TPackageBoundaries.ExpectRefusal(const AArguments,
  AMessages: array of string);
var
  Outcome: TLwptResult;
  Message, Output: string;
begin
  Outcome := Run(AArguments);
  if Outcome.ExitCode = 0 then
    Fail('expected a refusal, but the command passed: ' + Outcome.Stdout);
  { Messages name files the way the platform writes them. }
  Output := StringReplace(Outcome.Stdout + Outcome.Stderr, '\', '/',
    [rfReplaceAll]);
  for Message in AMessages do
    if Pos(Message, Output) = 0 then
      Fail('expected "' + Message + '" in: ' + Output);
  ExpectNeighbour;
end;

procedure TPackageBoundaries.ExpectInstall(const AArguments: array of string);
var
  Outcome: TLwptResult;
begin
  Outcome := Run(AArguments);
  if Outcome.ExitCode <> 0 then Fail(Outcome.Stdout + Outcome.Stderr);
  ExpectNeighbour;
end;

procedure TPackageBoundaries.ExpectNothingInstalled;
begin
  Expect<Boolean>(FileExists(FRoot + '/' + LOCKFILE)).ToBe(False);
  Expect<Boolean>(FileExists(FRoot + '/lwpt.cfg')).ToBe(False);
  Expect<Boolean>(DirectoryExists(FRoot + '/' + FModules)).ToBe(False);
  Expect<Boolean>(DirectoryExists(FRoot + '/' + ARCHIVES_DIR)).ToBe(False);
end;

procedure TPackageBoundaries.ExpectNeighbour;
begin
  Expect<string>(ReadBinaryFile(FCase + '/neighbour/private.txt')).ToBe('kept'#10);
  Expect<Boolean>(DirectoryExists(FCase + '/neighbour/source')).ToBe(False);
end;

function TPackageBoundaries.Module(const APath: string): string;
begin
  Result := FRoot + '/' + FModules + '/' + APath;
end;

procedure TPackageBoundaries.TestRootNames;
const
  Names: array[0..4] of string = (Escape, '/tmp/neighbour', '..', 'my.lib', '');
var
  Name, Section: string;
begin
  StartCase('root-names');
  WritePackage(FCase + '/library', 'library', '');
  for Name in Names do
  begin
    for Section in TStringArray.Create('dependencies', 'dev-dependencies') do
    begin
      WriteRoot('[' + Section + ']'#10'"' + Name + '" = "../library"'#10);
      ExpectRefusal(['install'], ['"' + Name + '" is not allowed',
        '[' + Section + ']', MANIFEST_FILE, Allowed]);
      ExpectNothingInstalled;
    end;
    if Name = '' then Continue;
    WriteRoot('[workspaces]'#10'include = ["packages/*"]'#10);
    WritePackage(FRoot + '/packages/member', Name, '');
    ExpectRefusal(['install'], ['"' + Name + '" is not allowed',
      'packages/member/' + MANIFEST_FILE, Allowed]);
    ExpectNothingInstalled;
    RecursiveDelete(FRoot + '/packages');
  end;
  { The project's own name is no directory there. }
  WritePackage(FRoot, 'My.Program', '[dependencies]'#10'library = "../library"'#10);
  ExpectInstall(['install']);
end;

procedure TPackageBoundaries.TestDependencyNames;
var
  Section: string;
begin
  StartCase('dependency-names');
  WriteRoot(KitDependency);
  for Section in TStringArray.Create('dependencies', 'dev-dependencies') do
  begin
    ServeKit([KitManifest('[' + Section + ']'#10'"' + Escape
      + '" = "./inner"'#10), 'inner/lwpt.toml=[package]'#10'name = "inner"'#10]);
    ExpectRefusal(['install'], ['dependency "kit"', '"' + Escape + '"',
      '[' + Section + ']', MANIFEST_FILE, Allowed]);
    ExpectNothingInstalled;
  end;
  ServeKit([KitManifest('[workspaces]'#10'include = ["packages/*"]'#10),
    'packages/inner/lwpt.toml=[package]'#10'name = "' + Escape + '"'#10]);
  ExpectRefusal(['install'], ['dependency "kit"', '"' + Escape + '"',
    'packages/inner/' + MANIFEST_FILE, Allowed]);
  ExpectNothingInstalled;

  { The same rule holds for a package that is local to the project. }
  WriteRoot('[dependencies]'#10'library = "../library"'#10);
  WritePackage(FCase + '/library', 'library',
    '[dependencies]'#10'"' + Escape + '" = "../library"'#10);
  ExpectRefusal(['install'], ['dependency "library"', '"' + Escape + '"', Allowed]);
  ExpectNothingInstalled;
end;

procedure TPackageBoundaries.TestNamesOutsideInstall;
begin
  StartCase('other-commands');
  WriteRoot('[dependencies]'#10'"' + Escape + '" = "../library"'#10);
  WritePackage(FCase + '/library', 'library', '');
  ExpectRefusal(['install', '--frozen'], [Escape, Allowed]);
  ExpectRefusal(['install', '--offline'], [Escape, Allowed]);
  ExpectRefusal(['add', '../library'], [Escape, Allowed]);
  ExpectRefusal(['remove', Escape], [Escape, Allowed]);
  ExpectRefusal(['update'], [Escape, Allowed]);
  ExpectRefusal(['outdated'], [Escape, Allowed]);
  ExpectRefusal(['repair'], [Escape, Allowed]);
  ExpectNothingInstalled;
end;

procedure TPackageBoundaries.TestLockNames;
var
  Locked, Crafted: string;
  Start: Integer;
begin
  StartCase('lock-names');
  WriteRoot(KitDependency);
  ServeKit([KitManifest('')]);
  ExpectInstall(['install']);
  Locked := ReadBinaryFile(FRoot + '/' + LOCKFILE);
  Start := Pos('[package.kit]', Locked);
  Crafted := Locked + #10'[package."' + Escape + '"]'
    + Copy(Locked, Start + Length('[package.kit]'), MaxInt);
  WriteTextFile(FRoot + '/' + LOCKFILE, Crafted);
  Crafted := ReadBinaryFile(FRoot + '/' + LOCKFILE);
  ExpectRefusal(['install'], [LOCKFILE, Escape, Allowed]);
  ExpectRefusal(['install', '--frozen'], [LOCKFILE, Escape, Allowed]);
  ExpectRefusal(['install', '--offline'], [LOCKFILE, Escape, Allowed]);
  ExpectRefusal(['install', '--preview', 'kit'], [LOCKFILE, Escape, Allowed]);
  ExpectRefusal(['outdated'], [LOCKFILE, Escape, Allowed]);
  ExpectRefusal(['update'], [LOCKFILE, Escape, Allowed]);
  ExpectRefusal(['remove', 'kit'], [LOCKFILE, Escape, Allowed]);
  Expect<string>(ReadBinaryFile(FRoot + '/' + LOCKFILE)).ToBe(Crafted);
  Expect<Boolean>(FileExists(Module('kit/source/KitUnit.pas'))).ToBe(True);
end;

procedure TPackageBoundaries.TestDownloadedLocalSources;
var
  Source: string;
begin
  StartCase('downloaded-sources');
  WriteRoot(KitDependency);
  { The project has a directory at the relative path. It is not the kit's. }
  WritePackage(FRoot + '/inner', 'inner', '');
  for Source in TStringArray.Create(FCase + '/neighbour',
    'local:' + FCase + '/neighbour', '~/lwpt-test-missing', '../neighbour',
    './source/../../neighbour', '../../../../../../neighbour', './inner',
    './lwpt.toml', 'local:') do
  begin
    ServeKit([KitManifest('[dependencies]'#10'inner = "' + Source + '"'#10)]);
    ExpectRefusal(['install'], ['dependency "kit" declares "inner"', Source,
      'local source that it contains']);
    ExpectNothingInstalled;
  end;
end;

procedure TPackageBoundaries.TestDownloadedURLLocalSource;
var
  Mock: TMockHTTPServer;
  Outcome: TLwptResult;
begin
  StartCase('url-source');
  WriteRoot('[dependencies]'#10'kit = "https://example.invalid/kit.tar.gz"'#10);
  Mock := TMockHTTPServer.Create(BuildSimpleResponse(KitArchive([
    KitManifest('[dependencies]'#10'inner = "' + FCase + '/neighbour"'#10)])));
  try
    Mock.Start;
    Outcome := RunLwptTesting(['install'], FRoot,
      [PROJECT_NAME + '_CACHE_DIR=' + FCase + '/cache',
       PROJECT_NAME + '_TEST_ARCHIVE_ORIGIN=http://127.0.0.1:' + IntToStr(Mock.Port),
       PROJECT_NAME + '_TEST_ARCHIVE_TIMEOUT_MS=5000']);
    Expect<Boolean>(Mock.WaitDone(5000)).ToBe(True);
  finally
    Mock.Free;
  end;
  Expect<Boolean>(Outcome.ExitCode <> 0).ToBe(True);
  if Pos('which is an absolute path', Outcome.Stderr) = 0 then
    Fail(Outcome.Stdout + Outcome.Stderr);
  ExpectNeighbour;
  ExpectNothingInstalled;
end;

{ A downloaded package can carry others. Their relative paths start at the
  manifest that declares them, also for a package inside a package. The kit
  names packages/member both through [workspaces] and by its path. }
procedure TPackageBoundaries.ServeContainedKit;
begin
  ServeKit([
    KitManifest('[dependencies]'#10'inner = "./parts/inner"'#10
      + 'member = "./packages/member"'#10'self = "./"'#10
      + '[workspaces]'#10'include = ["packages/*"]'#10),
    'parts/inner/lwpt.toml=[package]'#10'name = "inner"'#10
      + 'units = ["source"]'#10'[dependencies]'#10'other = "../other"'#10,
    'parts/inner/source/InnerUnit.pas=unit InnerUnit;'#10 + UnitText,
    'parts/other/lwpt.toml=[package]'#10'name = "other"'#10,
    'parts/other/OtherUnit.pas=unit OtherUnit;'#10 + UnitText,
    'packages/member/lwpt.toml=[package]'#10'name = "member"'#10
      + '[dependencies]'#10'sibling = "../../plain"'#10,
    'packages/member/MemberUnit.pas=unit MemberUnit;'#10 + UnitText,
    'plain/PlainUnit.pas=unit PlainUnit;'#10 + UnitText]);
end;

{ Every form of install accepts the lockfile and leaves its bytes. }
procedure TPackageBoundaries.ExpectStableLock;
var
  LockText: string;
begin
  LockText := ReadBinaryFile(FRoot + '/' + LOCKFILE);
  ExpectInstall(['install', '--frozen']);
  ExpectInstall(['install']);
  RecursiveDelete(FRoot + '/' + FModules);
  RecursiveDelete(FCase + '/cache');
  ExpectInstall(['install', '--offline']);
  ExpectInstall(['install', '--frozen']);
  Expect<string>(ReadBinaryFile(FRoot + '/' + LOCKFILE)).ToBe(LockText);
end;

procedure TPackageBoundaries.TestContainedLocalSources;
var
  Path, LockText, Copied: string;
begin
  StartCase('contained-sources');
  WriteRoot(KitDependency);
  WritePackage(FRoot + '/parts/inner', 'wrong', '');
  ServeContainedKit;
  ExpectInstall(['install']);
  Expect<Boolean>(FileExists(Module('inner/source/InnerUnit.pas'))).ToBe(True);
  Expect<Boolean>(FileExists(Module('other/OtherUnit.pas'))).ToBe(True);
  Expect<Boolean>(FileExists(Module('member/MemberUnit.pas'))).ToBe(True);
  Expect<Boolean>(FileExists(Module('sibling/PlainUnit.pas'))).ToBe(True);

  { A package is named by the kit and its path there, not by this machine. }
  LockText := ReadBinaryFile(FRoot + '/' + LOCKFILE);
  for Path in TStringArray.Create('parts/inner', 'parts/other',
    'packages/member', 'plain', '') do
    if Pos('sourceIdentity = "dependency|kit|' + Path + '"', LockText) = 0 then
      Fail('no identity for ' + Path + ' in: ' + LockText);
  Expect<Boolean>(Pos('.lwpt/tmp', LockText) > 0).ToBe(False);
  Expect<Boolean>(Pos(FCase, LockText) > 0).ToBe(False);
  ExpectStableLock;

  Copied := FCase + '/elsewhere/copy';
  CopyDirTree(FRoot, Copied);
  FRoot := Copied;
  ExpectStableLock;
  Expect<string>(ReadBinaryFile(FRoot + '/' + LOCKFILE)).ToBe(LockText);
end;

procedure TPackageBoundaries.PatchFile(const APackage, APath: string);
var
  Edited: string;
begin
  ExpectInstall(['patch', APackage]);
  Edited := FRoot + '/.lwpt/edits/' + APackage + '/files/' + APath;
  WriteTextFile(Edited, '{ patched }'#10 + ReadBinaryFile(Edited));
  ExpectInstall(['patch', APackage, '--commit']);
  Expect<Boolean>(Pos('{ patched }', ReadBinaryFile(
    Module(APackage + '/' + APath))) > 0).ToBe(True);
end;

procedure TPackageBoundaries.TestPatchedContainer;
var
  Path: string;
begin
  StartCase('patched-container');
  WriteRoot(KitDependency + 'leaf = "./leaf"'#10);
  WritePackage(FRoot + '/leaf', 'leaf', '');
  WriteTextFile(FRoot + '/leaf/source/LeafUnit.pas',
    'unit LeafUnit;'#10 + UnitText);
  ServeContainedKit;
  ExpectInstall(['install']);
  { A dependency beside the kit. }
  PatchFile('leaf', 'source/LeafUnit.pas');
  ExpectStableLock;
  { The kit's patch also reaches the package installed from those files. }
  PatchFile('kit', 'packages/member/MemberUnit.pas');
  for Path in TStringArray.Create('member', 'self/packages/member') do
    Expect<Boolean>(Pos('{ patched }', ReadBinaryFile(
      Module(Path + '/MemberUnit.pas'))) > 0).ToBe(True);
  ExpectStableLock;
end;

{ The archive's own links. Installing copies what they name. }
procedure TPackageBoundaries.TestArchiveLinks;
var
  Target: string;
begin
  StartCase('archive-sources');
  WriteRoot(KitDependency);
  for Target in TStringArray.Create('../../../../../neighbour',
    '/neighbour') do
  begin
    ServeKit([KitManifest('[dependencies]'#10'inner = "./parts/alias"'#10)],
      MakeSymlinkEntry('kit-1/parts/alias', Target));
    ExpectRefusal(['install'], ['link target escapes', Target]);
    ExpectNothingInstalled;
  end;
  ServeKit([KitManifest('[dependencies]'#10'inner = "./parts/alias"'#10),
    'parts/inner/InnerUnit.pas=unit InnerUnit;'#10 + UnitText],
    MakeSymlinkEntry('kit-1/parts/alias', 'inner'));
  ExpectInstall(['install']);
  Expect<Boolean>(FileExists(Module('inner/InnerUnit.pas'))).ToBe(True);
  ExpectStableLock;
end;

{ A link put in place of a directory of the installed package. }
procedure TPackageBoundaries.TestLinkedModule;
begin
  StartCase('replaced-source');
  WriteRoot(KitDependency);
  ServeContainedKit;
  ExpectInstall(['install']);
  RecursiveDelete(Module('kit/parts/inner'));
  Expect<Boolean>(TryCreateDirectoryLink(Module('kit/parts/inner'),
    FCase + '/neighbour')).ToBe(True);
  ExpectRefusal(['install', '--frozen'],
    ['module tree of "kit" contains a link at', 'kit/parts/inner']);
  ExpectInstall(['install']);
  Expect<Boolean>(FileExists(Module('kit/parts/inner/source/InnerUnit.pas')))
    .ToBe(True);
  Expect<Boolean>(FileExists(Module('inner/private.txt'))).ToBe(False);
  ExpectInstall(['install', '--frozen']);
end;

{ The project chooses where its modules are. The same package is accepted or
  refused for the same reason there, and no path can name that directory. }
procedure TPackageBoundaries.TestModulesDirectory;
var
  Directory, Settings, Value: string;
begin
  for Directory in TStringArray.Create('vendor', '../vendor', 'modules') do
  begin
    StartCase('modules-directory');
    FModules := Directory;
    Settings := '[lwpt]'#10'modules-dir = "' + Directory + '"'#10;
    WriteRoot(Settings + KitDependency);
    for Value in TStringArray.Create('../../modules/app', '../../vendor/kit',
      '../../modules/kit/source') do
    begin
      ServeKit([KitManifest('', '["' + Value + '"]')]);
      ExpectRefusal(['install'], ['dependency "kit"', Value,
        'outside the project''s installed packages']);
      ServeKit([KitManifest('[dependencies]'#10'inner = "' + Value + '"'#10)]);
      ExpectRefusal(['install'], ['dependency "kit" declares "inner"', Value,
        'which is outside its files']);
      ExpectNothingInstalled;
    end;
    ServeContainedKit;
    ExpectInstall(['install']);
    Expect<Boolean>(Pos('sourceIdentity = "dependency|kit|parts/inner"',
      ReadBinaryFile(FRoot + '/' + LOCKFILE)) > 0).ToBe(True);
    ExpectStableLock;
  end;
end;

{ The path is part of a lockfile value whose parts "|" separates. Windows
  has no such file names. }
procedure TPackageBoundaries.TestContainedNames;
var
  Name: string;
begin
  StartCase('contained-names');
  WriteRoot(KitDependency);
  for Name in TStringArray.Create('a|b', 'a'#10'b') do
  begin
    ServeKit([KitManifest('[workspaces]'#10'include = ["packages/*"]'#10),
      'packages/' + Name + '/lwpt.toml=[package]'#10'name = "inner"'#10]);
    ExpectRefusal(['install'], ['dependency "kit" declares "inner"',
      'cannot contain "|" or a control character']);
    ExpectNothingInstalled;
  end;
end;

{ macOS and Windows open a directory under another spelling too. It is
  refused everywhere, as the lockfile has to name one directory once. }
procedure TPackageBoundaries.TestContainedSpelling;
begin
  StartCase('contained-spelling');
  WriteRoot(KitDependency);
  ServeKit([KitManifest('[dependencies]'#10'inner = "./Parts/inner"'#10),
    'parts/inner/InnerUnit.pas=unit InnerUnit;'#10 + UnitText]);
  ExpectRefusal(['install'], ['dependency "kit" declares "inner"',
    './Parts/inner', 'local source that it contains']);
  ExpectNothingInstalled;
end;

procedure TPackageBoundaries.TestContainedPackageCannotLeave;
var
  Source: string;
begin
  StartCase('contained-escape');
  WriteRoot(KitDependency);
  for Source in TStringArray.Create('../../neighbour',
    '../../../../../../neighbour', FCase + '/neighbour') do
  begin
    ServeKit([KitManifest('[dependencies]'#10'inner = "./parts/inner"'#10),
      'parts/inner/lwpt.toml=[package]'#10'name = "inner"'#10
        + '[dependencies]'#10'out = "' + Source + '"'#10]);
    ExpectRefusal(['install'], ['dependency "inner" declares "out"', Source]);
    ExpectNothingInstalled;
    ServeKit([KitManifest('[workspaces]'#10'include = ["parts/*"]'#10),
      'parts/inner/lwpt.toml=[package]'#10'name = "inner"'#10
        + '[dependencies]'#10'out = "' + Source + '"'#10]);
    ExpectRefusal(['install'], ['dependency "inner" declares "out"', Source]);
    ExpectNothingInstalled;
  end;
end;

procedure TPackageBoundaries.TestLocalPackageKeepsItsSources;
begin
  StartCase('local-sources');
  WriteRoot('[dependencies]'#10'library = "../library"'#10
    + '[workspaces]'#10'include = ["packages/*"]'#10);
  WritePackage(FCase + '/library', 'library', '[dependencies]'#10
    + 'relative = "../relative"'#10'absolute = "' + FCase + '/neighbour"'#10);
  WritePackage(FCase + '/relative', 'relative', '');
  WritePackage(FRoot + '/packages/member', 'member',
    '[dependencies]'#10'outside = "../outside"'#10);
  WritePackage(FCase + '/outside', 'outside', '');
  ExpectInstall(['install']);
  ExpectInstall(['install', '--frozen']);
  ExpectInstall(['install', '--offline']);
  Expect<Boolean>(FileExists(Module('relative/lwpt.toml'))).ToBe(True);
  Expect<string>(ReadBinaryFile(Module('absolute/private.txt'))).ToBe('kept'#10);
  Expect<Boolean>(FileExists(Module('outside/lwpt.toml'))).ToBe(True);
end;

{ FPC reads "$NAME$" as an environment variable, which can also be empty, and
  drops spaces and commas around a path. }
procedure TPackageBoundaries.TestUnitDirectories;
const
  Unsafe: array[0..20] of string = ('source\n-FEout', 'source\r-FEout',
    'source;source', 'source:source', 'sou\"rce', 'source\u0000', 'a\tb',
    '$PATH$', '$PATH$/source', '$EMPTY$..', '$EMPTY$../$EMPTY$../out', '$',
    '$fpctarget$', '$$fpccpu', '.. ', '..,', ' ../../out', '../../out ,',
    'a/ b', 'a\\.. \\b', 'source,');
  Outside: array[0..9] of string = ('../../modules/kit/source',
    'a/../../../modules/kit', '..', '../../../source', '../../out',
    '../kit/../../out', 'a\\..\\..\\..\\out', '$fpcsubarch../../../out',
    '$fpcsubarch../$fpcabi../out', '../*/../../out');
var
  Value: string;
begin
  StartCase('unit-directories');
  WriteRoot(KitDependency);
  for Value in Unsafe do
  begin
    ServeKit([KitManifest('', '["' + Value + '"]')]);
    ExpectRefusal(['install'], ['dependency "kit"', '[package].units, but']);
    ExpectNothingInstalled;
  end;
  for Value in Outside do
  begin
    ServeKit([KitManifest('', '["' + Value + '"]')]);
    ExpectRefusal(['install'], ['dependency "kit"',
      'outside the project''s installed packages']);
    ExpectNothingInstalled;
  end;
  ServeKit([KitManifest('', '["source", "a/../source", "more/*", '
    + '"$fpctarget", "lib/$FPCCPU-$fpcos", "two words"]')]);
  ExpectInstall(['install']);
  ExpectInstall(['install', '--frozen']);
end;

{ Packages of one download can name each other's directories, as they are
  installed side by side. }
procedure TPackageBoundaries.TestSiblingUnitDirectories;
begin
  StartCase('sibling-units');
  WriteRoot(KitDependency);
  ServeKit([KitManifest('[workspaces]'#10'include = ["packages/*"]'#10),
    'packages/one/lwpt.toml=[package]'#10'name = "one"'#10
      + 'units = ["source", "../two/extra"]'#10,
    'packages/one/source/OneUnit.pas=unit OneUnit;'#10 + UnitText,
    'packages/two/lwpt.toml=[package]'#10'name = "two"'#10
      + 'units = ["source"]'#10,
    'packages/two/source/TwoUnit.pas=unit TwoUnit;'#10 + UnitText,
    'packages/two/extra/ExtraUnit.pas=unit ExtraUnit;'#10 + UnitText]);
  ExpectInstall(['install']);
  Expect<Boolean>(Pos('-Fu' + MODULES_DIR + '/two/extra',
    ReadBinaryFile(FRoot + '/lwpt.cfg')) > 0).ToBe(True);
  ExpectStableLock;
end;

{ An include filter can leave the manifest in a directory, whose name comes
  from the archive and is part of every unit directory. }
procedure TPackageBoundaries.TestManifestDirectoryName;
var
  Entries: TByteArrays;
begin
  StartCase('manifest-directory');
  WriteRoot(KitDependency);
  ServeKit([]);
  SetLength(Entries, 1);
  Entries[0] := MakeRegularFileEntry('kit-1/a'#10'-FEout/lwpt.toml',
    BytesOf('[package]'#10'name = "kit"'#10'units = ["source"]'#10));
  WriteBytesToFile(FFixture + '/archives/kit/' + KitCommit + '.tar.gz',
    Gzip(BuildTar(Entries)));
  ExpectRefusal(['install'], ['dependency "kit"', '[package].units']);
  ExpectNothingInstalled;
end;

procedure TPackageBoundaries.TestLocalUnitDirectories;
var
  Value: string;
begin
  StartCase('local-units');
  { Members of one project can still name each other's directories. }
  WriteRoot('[workspaces]'#10'include = ["packages/*"]'#10);
  WritePackage(FRoot + '/packages/one', 'one', '', '["source", "../two/extra"]');
  WritePackage(FRoot + '/packages/two', 'two', '');
  ExpectInstall(['install']);
  Expect<Boolean>(Pos('-Fu' + MODULES_DIR + '/two/extra',
    ReadBinaryFile(FRoot + '/lwpt.cfg')) > 0).ToBe(True);
  { What the compiler would read is checked for them too. }
  for Value in TStringArray.Create('source\n-FEout', '$HOME$', 'source ') do
  begin
    WritePackage(FRoot + '/packages/one', 'one', '', '["' + Value + '"]');
    ExpectRefusal(['install'], ['dependency "one"', '[package].units, but']);
  end;
end;

procedure TPackageBoundaries.TestStoreGuard;
var
  Name: string;
  Refused: Boolean;
begin
  StartCase('store-guard');
  Expect<string>(StringReplace(PathBelowStore(FRoot, 'kit'), '\', '/',
    [rfReplaceAll])).ToBe(FRoot + '/kit');
  for Name in TStringArray.Create('', '.', '..', '../kit', 'a/b', 'a/../../b') do
  begin
    Refused := False;
    try
      PathBelowStore(FRoot, Name);
    except
      on EExtractError do Refused := True;
    end;
    if not Refused then Fail('accepted "' + Name + '"');
  end;
end;

procedure TPackageBoundaries.SetupTests;
var
  Reason: string;
begin
  Test('a name that is not a plain directory name is refused in the root '
    + 'manifest and its workspaces', TestRootNames);
  Test('a name in a dependency''s manifest is refused before anything is '
    + 'written', TestDependencyNames);
  Test('every command that reads the manifest refuses such a name',
    TestNamesOutsideInstall);
  Test('every reader refuses a lock entry with such a name', TestLockNames);
  Test('a downloaded package cannot use a local source outside its files',
    TestDownloadedLocalSources);
  Test('the same holds for a package from a URL', TestDownloadedURLLocalSource);
  Test('a downloaded package can use the packages it contains',
    TestContainedLocalSources);
  Test('a patch of a downloaded package reaches the packages it contains',
    TestPatchedContainer);
  Test('a link in an archive cannot leave the package', TestArchiveLinks);
  Reason := DirectoryLinkSkipReason('package-boundaries-link-probe');
  if Reason = '' then
    Test('a link in an installed package is not followed', TestLinkedModule)
  else
    Skip('a link in an installed package is not followed', TestLinkedModule,
      Reason);
  Test('the rules do not depend on where the project keeps its modules',
    TestModulesDirectory);
  {$IFDEF UNIX}
  Test('a contained source cannot put a separator in the lockfile',
    TestContainedNames);
  {$ELSE}
  Skip('a contained source cannot put a separator in the lockfile',
    TestContainedNames, 'Windows has no file names with these characters');
  {$ENDIF}
  Test('a contained source is named as its directory is',
    TestContainedSpelling);
  Test('a package inside a downloaded package cannot leave it',
    TestContainedPackageCannotLeave);
  Test('a local package outside the project keeps its own local sources',
    TestLocalPackageKeepsItsSources);
  Test('a dependency''s unit directories cannot add an option or leave the '
    + 'installed packages', TestUnitDirectories);
  Test('packages of one download can name each other''s unit directories',
    TestSiblingUnitDirectories);
  {$IFDEF UNIX}
  Test('a manifest''s directory name cannot add an option',
    TestManifestDirectoryName);
  {$ELSE}
  Skip('a manifest''s directory name cannot add an option',
    TestManifestDirectoryName, 'Windows has no file names with a line break');
  {$ENDIF}
  Test('packages local to the project keep their unit directories',
    TestLocalUnitDirectories);
  Test('a store path is directly below its store', TestStoreGuard);
end;

begin
  TestRunnerProgram.AddSuite(TPackageBoundaries.Create('Package boundaries'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

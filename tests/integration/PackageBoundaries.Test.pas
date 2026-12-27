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
  Tests.Scratch,
  Tests.TarSynth;

type
  TPackageBoundaries = class(TTestSuite)
  private
    FScratch, FCase, FRoot, FFixture: string;
    procedure StartCase(const AName: string);
    procedure WriteRoot(const ATail: string);
    procedure WritePackage(const ADirectory, AName, ATail: string;
      const AUnits: string = '["source"]');
    { Serves the files "<path>=<content>" as release 1.0.0 of fixture/kit. }
    procedure ServeKit(const AFiles: array of string);
    function KitManifest(const ATail: string;
      const AUnits: string = '["source"]'): string;
    function KitArchive(const AFiles: array of string): TBytes;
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
    procedure TestContainedPackageCannotLeave;
    procedure TestLocalPackageKeepsItsSources;
    procedure TestUnitDirectories;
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
  FRoot := FCase + '/project';
  FFixture := FCase + '/fixture';
  { "../../../neighbour" from .lwpt/modules is this directory. }
  WriteTextFile(FCase + '/neighbour/lwpt.toml',
    '[package]'#10'name = "neighbour"'#10'version = "1.0.0"'#10);
  WriteTextFile(FCase + '/neighbour/private.txt', 'kept'#10);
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

function TPackageBoundaries.KitArchive(const AFiles: array of string): TBytes;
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
  Result := Gzip(BuildTar(Entries));
end;

procedure TPackageBoundaries.ServeKit(const AFiles: array of string);
begin
  WriteTextFile(FFixture + '/refs/kit.refs', 'tag|v1.0.0|' + KitCommit + '|'#10);
  ForceDirectories(FFixture + '/archives/kit');
  WriteBytesToFile(FFixture + '/archives/kit/' + KitCommit + '.tar.gz',
    KitArchive(AFiles));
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
  Message: string;
begin
  Outcome := Run(AArguments);
  if Outcome.ExitCode = 0 then
    Fail('expected a refusal, but the command passed: ' + Outcome.Stdout);
  for Message in AMessages do
    if Pos(Message, Outcome.Stdout + Outcome.Stderr) = 0 then
      Fail('expected "' + Message + '" in: ' + Outcome.Stdout + Outcome.Stderr);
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
  Expect<Boolean>(DirectoryExists(FRoot + '/' + MODULES_DIR)).ToBe(False);
  Expect<Boolean>(DirectoryExists(FRoot + '/' + ARCHIVES_DIR)).ToBe(False);
end;

procedure TPackageBoundaries.ExpectNeighbour;
begin
  Expect<string>(ReadBinaryFile(FCase + '/neighbour/private.txt')).ToBe('kept'#10);
  Expect<Boolean>(DirectoryExists(FCase + '/neighbour/source')).ToBe(False);
end;

function TPackageBoundaries.Module(const APath: string): string;
begin
  Result := FRoot + '/' + MODULES_DIR + '/' + APath;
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
    'local:' + FCase + '/neighbour', '~/', '../neighbour',
    './source/../../neighbour', '../../../../../../neighbour', './inner',
    './lwpt.toml') do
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
  ExpectNothingInstalled;
end;

{ A downloaded package can carry others. Their relative paths start at the
  manifest that declares them, also for a package inside a package. }
procedure TPackageBoundaries.TestContainedLocalSources;
begin
  StartCase('contained-sources');
  WriteRoot(KitDependency);
  WritePackage(FRoot + '/parts/inner', 'wrong', '');
  ServeKit([
    KitManifest('[dependencies]'#10'inner = "./parts/inner"'#10
      + '[workspaces]'#10'include = ["packages/*"]'#10),
    'parts/inner/lwpt.toml=[package]'#10'name = "inner"'#10
      + 'units = ["source"]'#10'[dependencies]'#10'other = "../other"'#10,
    'parts/inner/source/InnerUnit.pas=unit InnerUnit;'#10 + UnitText,
    'parts/other/lwpt.toml=[package]'#10'name = "other"'#10,
    'parts/other/OtherUnit.pas=unit OtherUnit;'#10 + UnitText,
    'packages/member/lwpt.toml=[package]'#10'name = "member"'#10
      + '[dependencies]'#10'sibling = "../plain"'#10,
    'packages/member/MemberUnit.pas=unit MemberUnit;'#10 + UnitText,
    'packages/plain/PlainUnit.pas=unit PlainUnit;'#10 + UnitText]);
  ExpectInstall(['install']);
  Expect<Boolean>(FileExists(Module('inner/source/InnerUnit.pas'))).ToBe(True);
  Expect<Boolean>(FileExists(Module('other/OtherUnit.pas'))).ToBe(True);
  Expect<Boolean>(FileExists(Module('member/MemberUnit.pas'))).ToBe(True);
  Expect<Boolean>(FileExists(Module('sibling/PlainUnit.pas'))).ToBe(True);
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

procedure TPackageBoundaries.TestUnitDirectories;
const
  Unsafe: array[0..6] of string = ('source\n-FEout', 'source\r-FEout',
    'source;source', 'source:source', 'sou\"rce', 'source\u0000', 'a\tb');
  Outside: array[0..2] of string = ('..', '../../../source', 'a/../../b');
var
  Value: string;
begin
  StartCase('unit-directories');
  WriteRoot(KitDependency);
  for Value in Unsafe do
  begin
    ServeKit([KitManifest('', '["' + Value + '"]')]);
    ExpectRefusal(['install'], ['dependency "kit"', '[package].units']);
    ExpectNothingInstalled;
  end;
  for Value in Outside do
  begin
    ServeKit([KitManifest('', '["' + Value + '"]')]);
    ExpectRefusal(['install'], ['dependency "kit"', 'outside its files']);
    ExpectNothingInstalled;
  end;
  ServeKit([KitManifest('', '["source", "a/../source", "more/*", "$fpctarget"]')]);
  ExpectInstall(['install']);
  ExpectInstall(['install', '--frozen']);
end;

{ An include filter can leave the manifest in a directory, whose name comes
  from the archive and is part of every unit directory. }
procedure TPackageBoundaries.TestManifestDirectoryName;
var
  Entries: TByteArrays;
begin
  {$IFDEF UNIX}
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
  {$ENDIF}
end;

procedure TPackageBoundaries.TestLocalUnitDirectories;
begin
  StartCase('local-units');
  { Members of one project can still name each other's directories. }
  WriteRoot('[workspaces]'#10'include = ["packages/*"]'#10);
  WritePackage(FRoot + '/packages/one', 'one', '', '["source", "../two/source"]');
  WritePackage(FRoot + '/packages/two', 'two', '');
  ExpectInstall(['install']);
  Expect<Boolean>(Pos('-Fu' + MODULES_DIR + '/two/source',
    ReadBinaryFile(FRoot + '/lwpt.cfg')) > 0).ToBe(True);
  WritePackage(FRoot + '/packages/one', 'one', '', '["source\n-FEout"]');
  ExpectRefusal(['install'], ['dependency "one"', '[package].units']);
end;

procedure TPackageBoundaries.TestStoreGuard;
var
  Name: string;
  Refused: Boolean;
begin
  StartCase('store-guard');
  Expect<string>(PathBelowStore(FRoot, 'kit')).ToBe(FRoot + PathDelim + 'kit');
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
  Test('a package inside a downloaded package cannot leave it',
    TestContainedPackageCannotLeave);
  Test('a local package outside the project keeps its own local sources',
    TestLocalPackageKeepsItsSources);
  Test('a dependency''s unit directories cannot add an option or leave its '
    + 'files', TestUnitDirectories);
  Test('a manifest''s directory name cannot add an option',
    TestManifestDirectoryName);
  Test('packages local to the project keep their unit directories',
    TestLocalUnitDirectories);
  Test('a store path is directly below its store', TestStoreGuard);
end;

begin
  TestRunnerProgram.AddSuite(TPackageBoundaries.Create('Package boundaries'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

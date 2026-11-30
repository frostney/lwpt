{ CacheTrust.Test — commands refuse a shared cache root other users can
  change, and run uncached instead.

  Contract under test (ADR-0036, as amended 2026-11-30):

    build    with a root other users can write warns with the root and the
             reason, compiles, and never publishes a result planted there
    test     with such a root warns and still runs its programs
    install  with such a root warns and still installs
    repair   with such a root warns and leaves the root unchanged
    a root LWPT creates is owner-only and caches normally

  Every run gets a private LWPT_CACHE_DIR below the test's scratch root. }

program CacheTrust.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  Classes,
  SysUtils,

  LWPT.Core,
  LWPT.ObjectStore,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch;

type
  TCacheTrust = class(TTestSuite)
  private
    FScratch: string;
    function CacheEnvironment(const ACacheRoot: string): TStringArray;
    procedure RequireSuccess(const ALabel: string; const ARun: TLwptResult);
    procedure WriteProject(const AProjectRoot, AMessage: string);
  protected
    procedure BeforeAll; override;
    procedure AfterAll; override;
  public
    procedure SetupTests; override;
    procedure TestCreatedRootIsPrivateAndCaches;
    {$IFDEF UNIX}
    procedure TestPlantedResultInOpenRootIsNotPublished;
    procedure TestTestAndInstallRunUncachedInOpenRoot;
    procedure TestRepairLeavesOpenRootUnchanged;
    procedure TestRepairUpgradeLeavesOpenRootUnchanged;
    procedure TestEnterableRootIsClosedAndCaches;
    procedure TestOpenNestedShardIsRefused;
    {$ENDIF}
  end;

procedure TCacheTrust.BeforeAll;
begin
  FScratch := CreateScratchRoot('cache-trust');
end;

procedure TCacheTrust.AfterAll;
begin
  RecursiveDelete(FScratch);
end;

function TCacheTrust.CacheEnvironment(
  const ACacheRoot: string): TStringArray;
begin
  SetLength(Result, 1);
  Result[0] := CACHE_DIR_ENV + '=' + ACacheRoot;
end;

procedure TCacheTrust.RequireSuccess(const ALabel: string;
  const ARun: TLwptResult);
var
  Diagnostics: TStringList;
begin
  if ARun.ExitCode = 0 then Exit;
  Diagnostics := TStringList.Create;
  try
    DumpRunFailure(ALabel, ARun, 0, Diagnostics);
    Fail(Diagnostics.Text);
  finally
    Diagnostics.Free;
  end;
end;

procedure TCacheTrust.WriteProject(const AProjectRoot, AMessage: string);
begin
  WriteTextFile(AProjectRoot + '/lwpt.toml',
      '[package]'#10
    + 'name = "cachetrust"'#10
    + 'version = "0.0.0"'#10
    + 'units = ["src"]'#10
    + #10
    + '[build]'#10
    + 'hello = { source = "src/hello.pas", output = "build/hello" }'#10);
  WriteTextFile(AProjectRoot + '/src/hello.pas',
    'program hello;'#10'begin'#10'  WriteLn(''' + AMessage + ''');'#10
    + 'end.'#10);
end;

procedure TCacheTrust.TestCreatedRootIsPrivateAndCaches;
var
  CacheRoot, ProjectRoot: string;
  First, Second: TLwptResult;
  {$IFDEF UNIX}
  Info: BaseUnix.Stat;
  PreviousMask: TMode;
  {$ENDIF}
begin
  ProjectRoot := FScratch + '/created-project';
  CacheRoot := FScratch + '/created-cache/lwpt';
  WriteProject(ProjectRoot, 'created');
  {$IFDEF UNIX}
  { Under umask 000 only LWPT's requested modes decide: the root must still
    be 0700, and the world-writable entries LWPT then makes inside it must
    not get the cache refused on the next run. }
  PreviousMask := FpUmask(0);
  try
  {$ENDIF}
    First := RunLwpt(['build', '--verbose'], ProjectRoot,
      CacheEnvironment(CacheRoot));
    Second := RunLwpt(['build', '--verbose'], ProjectRoot,
      CacheEnvironment(CacheRoot));
  {$IFDEF UNIX}
  finally
    FpUmask(PreviousMask);
  end;
  {$ENDIF}
  RequireSuccess('first build', First);
  Expect<Boolean>(Pos('cache stored:', First.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('not trusted', First.Stderr) = 0).ToBe(True);
  RequireSuccess('second build', Second);
  Expect<Boolean>(Pos('cache hit:', Second.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('not trusted', Second.Stderr) = 0).ToBe(True);
  {$IFDEF UNIX}
  if FpLStat(CacheRoot, Info) <> 0 then
    Fail('the cache root was not created');
  Expect<Cardinal>(Cardinal(Info.st_mode) and &7777).ToBe(&700);
  {$ENDIF}
end;

{$IFDEF UNIX}
function ReadText(const APath: string): string;
begin
  Result := ReadBinaryFile(APath);
end;

procedure WriteBytes(const APath: string; const AText: RawByteString);
var
  Stream: TFileStream;
begin
  ForceDirectories(ExtractFileDir(APath));
  Stream := TFileStream.Create(APath, fmCreate);
  try
    if AText <> '' then Stream.WriteBuffer(AText[1], Length(AText));
  finally
    Stream.Free;
  end;
end;

function ShardPath(const ARoot, AHex: string): string;
begin
  Result := ARoot + '/' + Copy(AHex, 1, 2) + '/' + Copy(AHex, 3, MaxInt);
end;

function FindOnlyFile(const ADirectory: string): string;
var
  Search: TSearchRec;
begin
  Result := '';
  if FindFirst(ADirectory + '/*', faAnyFile, Search) <> 0 then Exit;
  try
    repeat
      if (Search.Name = '.') or (Search.Name = '..') then Continue;
      if (Search.Attr and faDirectory) <> 0 then
        Result := FindOnlyFile(ADirectory + '/' + Search.Name)
      else
        Result := ADirectory + '/' + Search.Name;
      if Result <> '' then Exit;
    until FindNext(Search) <> 0;
  finally
    FindClose(Search);
  end;
end;

function HasAnyEntry(const ADirectory: string): Boolean;
var
  Search: TSearchRec;
begin
  Result := False;
  if FindFirst(ADirectory + '/*', faAnyFile, Search) <> 0 then Exit;
  try
    repeat
      if (Search.Name <> '.') and (Search.Name <> '..') then Exit(True);
    until FindNext(Search) <> 0;
  finally
    FindClose(Search);
  end;
end;

{ Builds a complete replacement build-result tree whose reference, result
  manifest and artifact agree with one another, and swaps it in with two
  renames in the cache root: all it takes is write access to the root. }
procedure PlantBuildResult(const ACacheRoot, AWorkRoot: string);
const
  PLANTED = '#!/bin/sh'#10'echo PLANTED'#10;
var
  ArtifactHex, Manifest, ManifestHex, ManifestText, Reference,
    ReferenceRelative, Replacement: string;
  Lines: TStringList;
  Index: Integer;
begin
  Reference := FindOnlyFile(ACacheRoot + '/build-results/refs');
  if Reference = '' then
    raise Exception.Create('fixture: no build reference to replace');
  ReferenceRelative := Copy(Reference,
    Length(ACacheRoot + '/build-results/') + 1, MaxInt);
  ManifestHex := Copy(Trim(ReadText(Reference)), Length('sha256:') + 1,
    MaxInt);
  ManifestText := ReadText(ShardPath(ACacheRoot
    + '/build-results/objects/sha256', ManifestHex));
  ArtifactHex := SHA256Hex(BytesOf(PLANTED));
  Lines := TStringList.Create;
  try
    Lines.LineBreak := #10;
    Lines.Text := ManifestText;
    for Index := 0 to Lines.Count - 1 do
      if Pos('artifact_digest = ', Lines[Index]) = 1 then
        Lines[Index] := 'artifact_digest = "sha256:' + ArtifactHex + '"';
    Manifest := Lines.Text;
  finally
    Lines.Free;
  end;
  ManifestHex := SHA256Hex(BytesOf(Manifest));
  Replacement := AWorkRoot + '/planted-build-results';
  WriteBytes(ShardPath(Replacement + '/objects/sha256', ArtifactHex),
    PLANTED);
  WriteBytes(ShardPath(Replacement + '/objects/sha256', ManifestHex),
    Manifest);
  WriteBytes(Replacement + '/' + ReferenceRelative,
    'sha256:' + ManifestHex + #10);
  if not RenameFile(ACacheRoot + '/build-results',
       AWorkRoot + '/replaced-build-results')
     or not RenameFile(Replacement, ACacheRoot + '/build-results') then
    raise Exception.Create('fixture: cannot swap the build-result tree');
end;

function RunOutput(const AExecutable: string): string;
begin
  if RunChildCommand('', AExecutable, [], Result) <> 0 then
    raise Exception.CreateFmt('fixture: %s failed: %s',
      [AExecutable, Result]);
end;

procedure TCacheTrust.TestPlantedResultInOpenRootIsNotPublished;
var
  CacheRoot, Executable, ProjectRoot: string;
  Control, Populate, Planted: TLwptResult;
begin
  ProjectRoot := FScratch + '/planted-project';
  CacheRoot := FScratch + '/planted-cache';
  WriteProject(ProjectRoot, 'genuine');
  Populate := RunLwpt(['build'], ProjectRoot, CacheEnvironment(CacheRoot));
  RequireSuccess('populating build', Populate);
  PlantBuildResult(CacheRoot, FScratch);
  Executable := ExpectedExe(ProjectRoot + '/build/hello');
  { Control: in the user's own private root the planted result is a
    consistent hit, so only the root's trust can keep it out below. }
  SysUtils.DeleteFile(Executable);
  Control := RunLwpt(['build', '--verbose'], ProjectRoot,
    CacheEnvironment(CacheRoot));
  RequireSuccess('build with the planted result in a private root',
    Control);
  Expect<Boolean>(Pos('cache hit:', Control.Stdout) > 0).ToBe(True);
  Expect<string>(Trim(RunOutput(Executable))).ToBe('PLANTED');
  { The same root, opened to other users. }
  if FpChmod(CacheRoot, &777) <> 0 then
    raise Exception.Create('fixture: cannot open the cache root');
  try
    SysUtils.DeleteFile(Executable);
    Planted := RunLwpt(['build', '--verbose'], ProjectRoot,
      CacheEnvironment(CacheRoot));
  finally
    FpChmod(CacheRoot, &700);
  end;
  RequireSuccess('build with an open cache root', Planted);
  Expect<string>(Trim(RunOutput(Executable))).ToBe('genuine');
  Expect<Boolean>(Pos('cache hit:', Planted.Stdout) = 0).ToBe(True);
  Expect<Boolean>(Pos('warning: shared build cache is unavailable: '
    + 'shared cache root ' + CacheRoot + ' is not trusted: it is writable '
    + 'by other users (mode 0777); building without it', Planted.Stderr) > 0)
    .ToBe(True);
end;

procedure TCacheTrust.TestTestAndInstallRunUncachedInOpenRoot;
var
  CacheRoot, ProjectRoot: string;
  Installed, Tested: TLwptResult;
begin
  ProjectRoot := FScratch + '/open-project';
  CacheRoot := FScratch + '/open-cache';
  WriteProject(ProjectRoot, 'open');
  { Its own worktree, so the enclosing checkout's ignore rules, which
    hide build/, never apply to its test discovery. }
  ForceDirectories(ProjectRoot + '/.git');
  WriteTextFile(ProjectRoot + '/tests/Plain.Test.pas',
    'program Plain;'#10'begin'#10'  WriteLn(''plain ran'');'#10'end.'#10);
  ForceDirectories(CacheRoot);
  if FpChmod(CacheRoot, &777) <> 0 then
    raise Exception.Create('fixture: cannot open the cache root');
  try
    Tested := RunLwpt(['test', '--verbose'], ProjectRoot,
      CacheEnvironment(CacheRoot));
    Installed := RunLwpt(['install'], ProjectRoot,
      CacheEnvironment(CacheRoot));
  finally
    FpChmod(CacheRoot, &700);
  end;
  RequireSuccess('test with an open cache root', Tested);
  Expect<Boolean>(Pos('warning: shared build cache is unavailable: '
    + 'shared cache root ' + CacheRoot + ' is not trusted: it is writable '
    + 'by other users (mode 0777); compiling tests without it',
    Tested.Stderr) > 0).ToBe(True);
  Expect<Boolean>(Pos('plain ran', Tested.Stdout) > 0).ToBe(True);
  RequireSuccess('install with an open cache root', Installed);
  Expect<Boolean>(Pos('warning: per-user dependency archive cache is '
    + 'unavailable: shared cache root ' + CacheRoot + ' is not trusted: it is '
    + 'writable by other users (mode 0777); continuing with project-owned '
    + 'archives', Installed.Stderr) > 0).ToBe(True);
  Expect<Boolean>(FileExists(ProjectRoot + '/lwpt.lock')).ToBe(True);
  { Nothing was created in the root, not even a directory. }
  Expect<Boolean>(HasAnyEntry(CacheRoot)).ToBe(False);
end;

procedure TCacheTrust.TestRepairLeavesOpenRootUnchanged;
var
  CacheRoot, ProjectRoot, Residue: string;
  Repaired: TLwptResult;
begin
  ProjectRoot := FScratch + '/repair-project';
  CacheRoot := FScratch + '/repair-cache';
  WriteProject(ProjectRoot, 'repair');
  { Repair removes incomplete staging from a trusted root. }
  Residue := CacheRoot + '/dependency-archives/tmp/residue';
  WriteTextFile(Residue, 'left by someone else');
  if FpChmod(CacheRoot, &777) <> 0 then
    raise Exception.Create('fixture: cannot open the cache root');
  try
    Repaired := RunLwpt(['repair'], ProjectRoot,
      CacheEnvironment(CacheRoot));
  finally
    FpChmod(CacheRoot, &700);
  end;
  RequireSuccess('repair with an open cache root', Repaired);
  Expect<Boolean>(Pos('warning: shared cache root ' + CacheRoot
    + ' is not trusted: it is writable by other users (mode 0777); '
    + 'skipping shared-cache recovery and leaving it unchanged',
    Repaired.Stderr) > 0).ToBe(True);
  Expect<Boolean>(Pos('per-user shared-cache recovery skipped for an '
    + 'untrusted root', Repaired.Stdout) > 0).ToBe(True);
  Expect<Boolean>(FileExists(Residue)).ToBe(True);
  Expect<Boolean>(DirectoryExists(CacheRoot + '/lifecycle')).ToBe(False);
end;

procedure TCacheTrust.TestRepairUpgradeLeavesOpenRootUnchanged;
var
  CacheRoot, ProjectRoot, Residue: string;
  Repaired: TLwptResult;
begin
  { The schema-v3 upgrade cleans the archive store before it reads it;
    with an open root it must leave the root alone and still upgrade. }
  ProjectRoot := FScratch + '/upgrade-project';
  CacheRoot := FScratch + '/upgrade-cache';
  WriteProject(ProjectRoot, 'upgrade');
  WriteTextFile(ProjectRoot + '/lwpt.lock', 'version = 3');
  Residue := CacheRoot + '/dependency-archives/tmp/residue';
  WriteTextFile(Residue, 'left by someone else');
  if FpChmod(CacheRoot, &777) <> 0 then
    raise Exception.Create('fixture: cannot open the cache root');
  try
    Repaired := RunLwpt(['repair'], ProjectRoot,
      CacheEnvironment(CacheRoot));
  finally
    FpChmod(CacheRoot, &700);
  end;
  RequireSuccess('upgrading repair with an open cache root', Repaired);
  Expect<Boolean>(Pos('warning: shared cache root ' + CacheRoot
    + ' is not trusted: it is writable by other users (mode 0777); leaving '
    + 'it unchanged', Repaired.Stderr) > 0).ToBe(True);
  Expect<Boolean>(Pos('version = 4', ReadText(ProjectRoot + '/lwpt.lock'))
    = 1).ToBe(True);
  Expect<Boolean>(FileExists(Residue)).ToBe(True);
  Expect<Boolean>(DirectoryExists(CacheRoot + '/lifecycle')).ToBe(False);
end;

function ModeOf(const APath: string): Cardinal;
var
  Info: BaseUnix.Stat;
begin
  if FpLStat(APath, Info) <> 0 then
    raise Exception.CreateFmt('fixture: cannot stat %s', [APath]);
  Result := Cardinal(Info.st_mode) and &7777;
end;

procedure TCacheTrust.TestEnterableRootIsClosedAndCaches;
var
  CacheRoot, ProjectRoot: string;
  First, Second: TLwptResult;
  PreviousMask: TMode;
begin
  { A 0755 root, as an older LWPT made it under umask 022. Under umask 000
    the directories LWPT makes inside are open to everyone, so the root
    must be closed before they are made, and the cache still hits. }
  ProjectRoot := FScratch + '/enterable-project';
  CacheRoot := FScratch + '/enterable-cache';
  WriteProject(ProjectRoot, 'enterable');
  ForceDirectories(CacheRoot);
  if FpChmod(CacheRoot, &755) <> 0 then
    raise Exception.Create('fixture: cannot set the cache root mode');
  PreviousMask := FpUmask(0);
  try
    First := RunLwpt(['build', '--verbose'], ProjectRoot,
      CacheEnvironment(CacheRoot));
    Second := RunLwpt(['build', '--verbose'], ProjectRoot,
      CacheEnvironment(CacheRoot));
  finally
    FpUmask(PreviousMask);
  end;
  RequireSuccess('first build in a 0755 root', First);
  RequireSuccess('second build in a 0755 root', Second);
  Expect<Cardinal>(ModeOf(CacheRoot)).ToBe(&700);
  Expect<Boolean>(Pos('not trusted', First.Stderr + Second.Stderr) = 0)
    .ToBe(True);
  Expect<Boolean>(Pos('cache hit:', Second.Stdout) > 0).ToBe(True);
end;

procedure TCacheTrust.TestOpenNestedShardIsRefused;
var
  CacheRoot, Executable, ProjectRoot, Shard: string;
  Built: TLwptResult;
begin
  { What an older LWPT left under umask 000 in a 0755 root: a shard others
    can write, deep below entries that are not open themselves. }
  ProjectRoot := FScratch + '/shard-project';
  CacheRoot := FScratch + '/shard-cache';
  WriteProject(ProjectRoot, 'shard');
  Shard := CacheRoot + '/build-results/refs/sha256/ab';
  ForceDirectories(Shard);
  if (FpChmod(CacheRoot, &755) <> 0) or (FpChmod(Shard, &777) <> 0) then
    raise Exception.Create('fixture: cannot set the cache modes');
  try
    Built := RunLwpt(['build'], ProjectRoot, CacheEnvironment(CacheRoot));
  finally
    FpChmod(Shard, &755);
  end;
  RequireSuccess('build with an open shard', Built);
  Expect<Boolean>(Pos('shared cache root ' + CacheRoot + ' is not trusted: '
    + 'its entry ' + Shard + ' is writable by other users (mode 0777); '
    + 'building without it', Built.Stderr) > 0).ToBe(True);
  Executable := ExpectedExe(ProjectRoot + '/build/hello');
  Expect<string>(Trim(RunOutput(Executable))).ToBe('shard');
  Expect<Cardinal>(ModeOf(CacheRoot)).ToBe(&755);
end;
{$ENDIF}

procedure TCacheTrust.SetupTests;
begin
  Test('a cache root LWPT creates is private and caches',
    TestCreatedRootIsPrivateAndCaches);
  {$IFDEF UNIX}
  Test('build never publishes a result planted in an open cache root',
    TestPlantedResultInOpenRootIsNotPublished);
  Test('test and install run uncached with an open cache root',
    TestTestAndInstallRunUncachedInOpenRoot);
  Test('repair leaves an open cache root unchanged',
    TestRepairLeavesOpenRootUnchanged);
  Test('repair''s schema upgrade leaves an open cache root unchanged',
    TestRepairUpgradeLeavesOpenRootUnchanged);
  Test('a root others can enter is closed and still caches under umask 000',
    TestEnterableRootIsClosedAndCaches);
  Test('an open shard below a root others can enter is refused',
    TestOpenNestedShardIsRefused);
  {$ENDIF}
end;

begin
  TestRunnerProgram.AddSuite(TCacheTrust.Create('shared cache root trust'));
  TestRunnerProgram.Run;
end.

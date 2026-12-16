{ Exercise package selection through the shipped CLI and committed bytes. }
program PackageFiles.E2E.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF LINUX}
  BaseUnix,
  {$ENDIF}
  SysUtils,

  fpjson,
  jsonparser,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch;

type
  TPackageFiles = class(TTestSuite)
  private
    FTool, FRoot, FProject, FSource, FModule, FIgnore: string;
  protected
    procedure BeforeEach; override;
    procedure AfterEach; override;
  public
    procedure SetupTests; override;
    procedure TestPreview;
    procedure TestTemporaryDirectory;
    procedure TestLegacy;
    procedure TestManifestCase;
    procedure TestAmbiguous;
    procedure TestEmptyLock;
  end;

procedure TPackageFiles.BeforeEach;
begin
  FRoot := CreateScratchRoot('files');
  FTool := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  FProject := FRoot + '/consumer';
  FSource := FProject + '/kit';
  FModule := FProject + '/.' + FTool + '/modules/kit';
  FIgnore := '/.' + FTool + 'ignore';
  WriteTextFile(FProject + '/' + FTool + '.toml',
    '[package]'#10'name = "consumer"'#10'version = "1.0.0"'#10
    + '[dependencies]'#10'kit = "./kit"'#10);
  WriteTextFile(FSource + '/' + FTool + '.toml',
    '[package]'#10'name = "kit"'#10'version = "1.0.0"'#10);
  WriteTextFile(FSource + '/src/Kit.pas', 'unit Kit; interface implementation end.');
  WriteTextFile(FSource + '/src/Kit.Test.pas', 'program Check; begin end.');
  WriteTextFile(FSource + FIgnore, '**/*.Test.pas'#10);
end;

procedure TPackageFiles.AfterEach;
begin
  RecursiveDelete(FRoot);
end;

procedure TPackageFiles.TestPreview;
var
  Run: TLwptResult;
  LockPath, Locked, Hash: string;
  Doc, Item: TJSONData;
  I, Omitted: Integer;
begin
  LockPath := FProject + '/' + FTool + '.lock';
  Run := RunLwpt(['install', '--preview', 'kit', '--json'], FProject);
  if Run.ExitCode <> 0 then Fail(Run.Stderr);
  Doc := GetJSON(Run.Stdout);
  try
    Expect<string>(Doc.GetPath('schema').AsString).ToBe(FTool + '.package-files');
    Expect<Integer>(Doc.GetPath('version').AsInteger).ToBe(1);
    Expect<Boolean>(Doc.GetPath('requiresMigration').AsBoolean).ToBe(False);
    Hash := Doc.GetPath('computedHash').AsString;
    Expect<Integer>(Doc.GetPath('files').Count).ToBe(4);
    Omitted := 0;
    for I := 0 to Doc.GetPath('files').Count - 1 do
    begin
      Item := Doc.GetPath('files').Items[I];
      if Item.GetPath('included').AsBoolean then Continue;
      Inc(Omitted);
      Expect<string>(Item.GetPath('path').AsString).ToBe('src/Kit.Test.pas');
      Expect<string>(Item.GetPath('reason').AsString).ToBe('author-ignore');
    end;
    Expect<Integer>(Omitted).ToBe(1);
  finally
    Doc.Free;
  end;
  Expect<Boolean>(DirectoryExists(FProject + '/.' + FTool)).ToBe(False);
  Expect<Boolean>(FileExists(LockPath)).ToBe(False);
  Expect<Boolean>(FileExists(FProject + '/' + FTool + '.cfg')).ToBe(False);
  Run := RunLwpt(['install'], FProject);
  if Run.ExitCode <> 0 then Fail(Run.Stderr);
  Locked := ReadBinaryFile(LockPath);
  Expect<Boolean>(Pos('computedHash = "' + Hash + '"', Locked) > 0).ToBe(True);
  Expect<Boolean>(FileExists(FModule + FIgnore)).ToBe(True);
  Expect<Boolean>(FileExists(FModule + '/src/Kit.pas')).ToBe(True);
  Expect<Boolean>(FileExists(FModule + '/src/Kit.Test.pas')).ToBe(False);
  RecursiveDelete(FModule);
  Expect<Integer>(RunLwpt(['install', '--offline'], FProject).ExitCode).ToBe(0);
  Expect<Boolean>(FileExists(FModule + '/src/Kit.Test.pas')).ToBe(False);
  Expect<Boolean>(FileExists(FModule + '/src/Kit.pas')).ToBe(True);
  Expect<Integer>(RunLwpt(['install', '--frozen'], FProject).ExitCode).ToBe(0);
  Expect<string>(ReadBinaryFile(LockPath)).ToBe(Locked);
end;

procedure TPackageFiles.TestTemporaryDirectory;
var
  Alias, Target: string;
  Run: TLwptResult;
begin
  Target := FProject + '/tmp';
  ForceDirectories(Target);
  Alias := FRoot + '/alias';
  CreateDirectoryAlias(Target, Alias);
  Run := RunLwpt(['install', '--preview', 'kit', '--json'], FProject,
    ['TMPDIR=' + Alias, 'TEMP=' + Alias, 'TMP=' + Alias]);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  if Pos('temporary directory outside the project', Run.Stderr) = 0 then Fail(Run.Stderr);
  Target := FRoot + '/vendor/another/tmp';
  ForceDirectories(Target);
  Alias := FRoot + '/redirect';
  CreateDirectoryAlias(Target, Alias);
  WriteTextFile(FProject + '/' + FTool + '.toml',
    '[package]'#10'name = "consumer"'#10'version = "1.0.0"'#10
    + '[dependencies]'#10'kit = "./kit"'#10
    + '[' + FTool + ']'#10'modules-dir = "../vendor"'#10);
  Run := RunLwpt(['install', '--preview', 'kit', '--json'], FProject,
    ['TMPDIR=' + Alias, 'TEMP=' + Alias, 'TMP=' + Alias]);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  if Pos('temporary directory outside the project', Run.Stderr) = 0 then Fail(Run.Stderr);
  Run := RunLwpt(['install', '--silent', '--preview', 'kit', '--json'],
    FProject, ['TMPDIR=' + Alias, 'TEMP=' + Alias, 'TMP=' + Alias]);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('--silent cannot be combined with --preview', Run.Stderr) > 0).ToBe(True);
  Expect<Boolean>(DirectoryExists(FProject + '/.' + FTool)).ToBe(False);
  Expect<Boolean>(FileExists(FProject + '/' + FTool + '.lock')).ToBe(False);
end;

procedure TPackageFiles.TestManifestCase;
var
  Original, Upper: string;
  Run: TLwptResult;
begin
  Original := FSource + '/' + FTool + '.toml';
  Upper := UpperCase(FTool) + '.toml';
  Expect<Boolean>(RenameFile(Original, Original + '.tmp')).ToBe(True);
  Expect<Boolean>(RenameFile(Original + '.tmp', FSource + '/' + Upper)).ToBe(True);
  WriteTextFile(FSource + FIgnore, '*.toml'#10);
  Run := RunLwpt(['install'], FProject);
  if Run.ExitCode <> 0 then Fail(Run.Stderr);
  Expect<Boolean>(FileExists(FModule + '/' + Upper)).ToBe(FileExists(Original));
end;

procedure TPackageFiles.TestEmptyLock;
var
  Run: TLwptResult;
begin
  WriteTextFile(FProject + '/' + FTool + '.toml',
    '[package]'#10'name = "empty"'#10'version = "1.0.0"'#10);
  Run := RunLwpt(['install', '--frozen'], FProject);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('lockfile not found', Run.Stderr) > 0).ToBe(True);
  Expect<Boolean>(FileExists(FProject + '/' + FTool + '.lock')).ToBe(False);
  Expect<Integer>(RunLwpt(['install'], FProject).ExitCode).ToBe(0);
  Expect<Integer>(RunLwpt(['install', '--frozen'], FProject).ExitCode).ToBe(0);
end;

procedure TPackageFiles.TestAmbiguous;
const
  Lower = 'kit = "./kit"'#10;
  Upper = 'Kit = "./second"'#10;
var
  Run: TLwptResult;

  procedure Reject(const ADeclarations: string);
  begin
    WriteTextFile(FProject + '/' + FTool + '.toml',
      '[package]'#10'name = "consumer"'#10'version = "1.0.0"'#10
      + '[dependencies]'#10 + ADeclarations);
    Run := RunLwpt(['install', '--preview', 'kit', '--json'], FProject);
    Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
    if Pos('ambiguous direct dependency', Run.Stderr) = 0 then Fail(Run.Stderr);
    Expect<string>(Run.Stdout).ToBe('');
  end;

begin
  WriteTextFile(FProject + '/second/file.txt', 'other bytes');
  Reject(Lower + Upper);
  Reject(Upper + Lower);
  Expect<Boolean>(DirectoryExists(FProject + '/.' + FTool)).ToBe(False);
end;

procedure TPackageFiles.TestLegacy;
var
  Name: string;
  {$IFDEF LINUX}
  Invalid: TLwptResult;
  {$ENDIF}

  procedure CheckOmission(const AProtected: Boolean);
  var
    Hash: string;
    Doc: TJSONData;
    Run: TLwptResult;
  begin
    Run := RunLwpt(['install', '--preview', 'kit', '--json'], FProject);
    if Run.ExitCode <> 0 then Fail(Run.Stderr);
    Doc := GetJSON(Run.Stdout);
    try
      Hash := Doc.GetPath('computedHash').AsString;
      {$IFDEF LINUX}
      Expect<Boolean>(Pos('"pathEncoding":"escaped-bytes"', Run.Stdout) > 0).ToBe(True);
      Expect<Boolean>(Pos('legacy-\\xff.txt', Run.Stdout) > 0).ToBe(True);
      {$ENDIF}
    finally
      Doc.Free;
    end;
    Run := RunLwpt(['install'], FProject);
    if Run.ExitCode <> 0 then Fail(Run.Stderr);
    Expect<Integer>(RunLwpt(['install', '--frozen'], FProject).ExitCode).ToBe(0);
    Expect<Boolean>(FileExists(FModule + '/src/Kit.pas')).ToBe(True);
    Expect<Boolean>(Pos('computedHash = "' + Hash + '"',
      ReadBinaryFile(FProject + '/' + FTool + '.lock')) > 0).ToBe(True);
    Expect<Boolean>(FileExists(FModule + '/' + FTool + '.toml')).ToBe(AProtected);
  end;

begin
  Expect<Boolean>(DeleteFile(FSource + FIgnore)).ToBe(True);
  WriteTextFile(FProject + '/' + FTool + '.toml',
    '[package]'#10'name = "consumer"'#10'version = "1.0.0"'#10
    + '[dependencies]'#10'kit = { source = "./kit", include = ["src/**"] }'#10);
  {$IFDEF LINUX}
  Name := FSource + '/legacy-' + AnsiChar($FF) + '.txt';
  {$ELSE}
  Name := FSource + '/legacy.txt';
  {$ENDIF}
  WriteTextFile(Name, 'omitted before hashing');
  try
    CheckOmission(False);
    WriteTextFile(FSource + FIgnore, '');
    WriteTextFile(FProject + '/' + FTool + '.toml',
      '[package]'#10'name = "consumer"'#10'version = "1.0.0"'#10
      + '[dependencies]'#10'kit = { source = "./kit", include = ["src/**", "'
      + FTool + '.toml"] }'#10);
    CheckOmission(True);
    {$IFDEF LINUX}
    WriteTextFile(FProject + '/' + FTool + '.toml',
      '[package]'#10'name = "consumer"'#10'version = "1.0.0"'#10
      + '[dependencies]'#10'kit = "./kit"'#10);
    Invalid := RunLwpt(['install', '--preview', 'kit'], FProject);
    Expect<Boolean>(Invalid.ExitCode <> 0).ToBe(True);
    Expect<Boolean>(Pos('invalid UTF-8 package path', Invalid.Stderr) > 0).ToBe(True);
    Expect<Boolean>(RunLwpt(['install'], FProject).ExitCode <> 0).ToBe(True);
    {$ENDIF}
  finally
    {$IFDEF LINUX}
    FpUnlink(PChar(Name));
    {$ENDIF}
  end;
end;

procedure TPackageFiles.SetupTests;
begin
  Test('preview and restore match the selected files and lock', TestPreview);
  Test('refuse project-local temporary storage and silent preview', TestTemporaryDirectory);
  Test('omit legacy filenames with or without author rules', TestLegacy);
  Test('preview rejects case-ambiguous direct declarations', TestAmbiguous);
  Test('an empty graph still requires its generated lockfile', TestEmptyLock);
  Test('protect the manifest the resolver opens', TestManifestCase);
end;

begin
  TestRunnerProgram.AddSuite(TPackageFiles.Create('package files'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

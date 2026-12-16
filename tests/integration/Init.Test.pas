{ Init.Test — integration test for `lwpt init` (ADR-0010).

  Spawns the binary in a per-test scratch directory and asserts on
  fresh scaffolding plus non-destructive adoption around an existing
  manifest.

  Adoption preserves lwpt.toml byte-for-byte, creates missing local
  [package].units directories, appends only missing .gitignore entries,
  and rejects conflicts before changing the scaffold. }

program Init.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  Classes,
  {$IFDEF MSWINDOWS}
  Process,
  {$ENDIF}
  StrUtils,
  SysUtils,
  {$IFDEF MSWINDOWS}
  Windows,
  {$ENDIF}

  {$IF defined(INSTALL_TESTING) and defined(UNIX)}
  LWPT.Command.Init,
  {$ENDIF}
  LWPT.Core,
  LWPT.GitIgnore,
  LWPT.Scaffold,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  {$IFDEF MSWINDOWS}
  Tests.ProcessSupport,
  {$ENDIF}
  Tests.Scratch;

type
  TInitCommand = class(TTestSuite)
  private
    FOrigDir, FScratch: string;
  protected
    procedure BeforeAll; override;
    procedure AfterAll;  override;
  public
    procedure SetupTests; override;
    procedure TestInitYesCreatesManifestEntryAndGitignore;
    procedure TestInitYesDoesNotCreateLockfile;
    procedure TestInitYesScaffoldedManifestParses;
    procedure TestInitYesScaffoldedEntryIsValidPascal;
    procedure TestInitYesLeadingDigitEntryIsValidPascal;
    procedure TestInitYesGitignoreHasLwptAndBuildEntries;
    procedure TestInitYesPackageNameIsScratchBasename;
    procedure TestInitYesEntryRunsAfterInstallAndBuild;
    procedure TestSecondInitWithoutForceRejects;
    procedure TestSecondInitWithForceOverwrites;
    procedure TestExistingProgram;
    procedure TestFromRejectsUnsafeSources;
    procedure TestFromPreservesState;
    procedure TestScaffoldConflicts;
    procedure TestLinkedScaffold;
    procedure TestHardLinkRollback;
    procedure TestReplacementDuringRollback;
    procedure TestContentRollback;
    procedure TestInterveningEdit;
    procedure TestProtectedUnitDirectories;
    procedure TestReadOnlyIgnore;
    procedure TestIgnoreLineBoundaries;
    procedure TestExistingGitignoreIsNotDuplicated;
    procedure TestAdoptPreservesManifestAndAddsMissingScaffold;
    procedure TestAdoptUsesDeclaredBuildOutputDirectories;
    procedure TestAdoptIsIdempotentAndReportsFoundScaffold;
    procedure TestAdoptRejectsForceWithoutWriting;
    procedure TestAdoptRequiresExistingManifest;
    procedure TestAdoptRejectsInvalidManifestWithoutWriting;
    procedure TestAdoptRejectsUnitFileConflictWithoutWriting;
    procedure TestAdoptRejectsMissingExternalUnitDirectory;
    procedure TestAdoptRejectsSymlinkedUnitParent;
    procedure TestAdoptRejectsSymlinkedGitignore;
  end;

function ReadFileText(const APath: string): string;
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

function ReadRawFileText(const APath: string): string;
var Stream: TFileStream;
begin
  Stream := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    SetLength(Result, Stream.Size);
    if Stream.Size > 0 then Stream.ReadBuffer(Result[1], Stream.Size);
  finally
    Stream.Free;
  end;
end;

procedure WriteRawFileText(const APath, AContent: string);
var Stream: TFileStream;
begin
  Stream := TFileStream.Create(APath, fmCreate);
  try
    if AContent <> '' then
      Stream.WriteBuffer(AContent[1], Length(AContent));
  finally
    Stream.Free;
  end;
end;

procedure WriteText(const APath, AContent: string);
var SL: TStringList;
begin
  SL := TStringList.Create;
  try
    SL.Text := AContent;
    SL.SaveToFile(APath);
  finally
    SL.Free;
  end;
end;

procedure TInitCommand.BeforeAll;
begin
  FOrigDir := GetCurrentDir;
  SetLwptBinaryPath(ExpandFileName('build/lwpt'));
  FScratch := CreateScratchRoot('init-test') + '/my-project';
  ForceDirectories(FScratch);
end;

procedure TInitCommand.AfterAll;
begin
  SetCurrentDir(FOrigDir);
end;

procedure TInitCommand.TestInitYesCreatesManifestEntryAndGitignore;
var R: TLwptResult;
begin
  RecursiveDelete(FScratch);
  ForceDirectories(FScratch);
  R := RunLwpt(['init', '--yes'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  { Three artefacts: the manifest, the hello-world entry .pas, and
    the .gitignore. The scratch dir basename is "my-project" → the
    entry file is source/my-project.pas. }
  Expect<Boolean>(FileExists(FScratch + '/lwpt.toml')).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/source/my-project.pas')).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/.gitignore')).ToBe(True);
end;

procedure TInitCommand.TestInitYesDoesNotCreateLockfile;
begin
  { lwpt.lock is created by `lwpt install`, not by `lwpt init`. The
    --yes flag explicitly skips the post-init install/build chain,
    so right after `init --yes` there should be no lockfile. }
  Expect<Boolean>(FileExists(FScratch + '/lwpt.lock')).ToBe(False);
end;

procedure TInitCommand.TestInitYesScaffoldedManifestParses;
var R: TLwptResult;
begin
  { Round-trip: `lwpt install` immediately after `lwpt init --yes`
    must parse the scaffolded manifest cleanly + emit a v3 lockfile. }
  R := RunLwpt(['install'], FScratch);
  if R.ExitCode <> 0 then
    WriteLn('--- install stderr after init ---'#10, R.Stderr, #10'---');
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(FileExists(FScratch + '/lwpt.lock')).ToBe(True);
end;

procedure TInitCommand.TestInitYesScaffoldedEntryIsValidPascal;
var Entry: string;
begin
  Entry := ReadFileText(FScratch + '/source/my-project.pas');
  { The program declaration sanitises hyphens (Pascal identifier
    rules); the WriteLn greeting keeps the original spelling. }
  Expect<Boolean>(Pos('program my_project;', Entry) > 0).ToBe(True);
  Expect<Boolean>(Pos('hello from my-project', Entry) > 0).ToBe(True);
  Expect<Boolean>(Pos('{$mode delphi}',       Entry) > 0).ToBe(True);
end;

procedure TInitCommand.TestInitYesGitignoreHasLwptAndBuildEntries;
var GI: string;
begin
  GI := ReadFileText(FScratch + '/.gitignore');
  Expect<Boolean>(Pos('.lwpt/tmp/',         GI) > 0).ToBe(True);
  Expect<Boolean>(Pos('.lwpt/install.lock', GI) > 0).ToBe(True);
  Expect<Boolean>(Pos('.lwpt/sessions/',    GI) > 0).ToBe(True);
  Expect<Boolean>(Pos('.lwpt/session-roots', GI) > 0).ToBe(True);
  Expect<Boolean>(Pos('.lwpt/workers/',     GI) > 0).ToBe(True);
  Expect<Boolean>(Pos('build/',             GI) > 0).ToBe(True);
end;

procedure TInitCommand.TestInitYesPackageNameIsScratchBasename;
var Man: string;
begin
  Man := ReadFileText(FScratch + '/lwpt.toml');
  { The scratch dir's basename is "my-project". Manifest also has
    a [build] entry pointing at the scaffolded .pas. }
  Expect<Boolean>(Pos('name = "my-project"', Man) > 0).ToBe(True);
  Expect<Boolean>(Pos('version = "0.1.0"',   Man) > 0).ToBe(True);
  Expect<Boolean>(Pos('units = ["source"]',  Man) > 0).ToBe(True);
  Expect<Boolean>(Pos('[build]',           Man) > 0).ToBe(True);
  Expect<Boolean>(Pos('# [dev-dependencies]', Man) > 0).ToBe(True);
  Expect<Boolean>(Pos('# checks = "../checks"', Man) > 0).ToBe(True);
  Expect<Boolean>(Pos('my-project = { source = "source/my-project.pas", output = "build/my-project" }',
    Man) > 0).ToBe(True);
end;

procedure TInitCommand.TestInitYesEntryRunsAfterInstallAndBuild;
var R: TLwptResult; Exe: string;
begin
  { The end-to-end story: `lwpt init --yes && lwpt build` produces
    a runnable binary at <BuildDir>/<EntryName>. We don't actually
    spawn it (the test process is restricted enough) — we just
    assert the file exists + is non-zero in size. }
  R := RunLwpt(['build'], FScratch);
  if R.ExitCode <> 0 then
    WriteLn('--- build stderr ---'#10, R.Stderr, #10'---');
  Expect<Integer>(R.ExitCode).ToBe(0);
  Exe := FScratch + '/build/my-project';
  Expect<Boolean>(FileExists(ExpectedExe(Exe))).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/source/my-project.o')).ToBe(False);
  Expect<Boolean>(FileExists(FScratch + '/source/my-project.ppu')).ToBe(False);
end;

procedure TInitCommand.TestInitYesLeadingDigitEntryIsValidPascal;
var
  DigitScratch, Entry: string;
  R: TLwptResult;
begin
  DigitScratch := ExtractFileDir(FScratch) + '/123-app';
  RecursiveDelete(DigitScratch);
  ForceDirectories(DigitScratch);

  R := RunLwpt(['init', '--yes'], DigitScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);

  Entry := ReadFileText(DigitScratch + '/source/123-app.pas');
  Expect<Boolean>(Pos('program _123_app;', Entry) > 0).ToBe(True);
  Expect<Boolean>(Pos('hello from 123-app', Entry) > 0).ToBe(True);
end;

procedure TInitCommand.TestSecondInitWithoutForceRejects;
var R: TLwptResult;
begin
  { lwpt.toml already exists from the first init; running again
    without --force must fail and name the file in the error. }
  R := RunLwpt(['init', '--yes'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('lwpt.toml', R.Stdout + R.Stderr) > 0).ToBe(True);
end;

procedure TInitCommand.TestSecondInitWithForceOverwrites;
var R: TLwptResult; Before, After: string;
begin
  { With --force, the existing manifest is overwritten. We assert
    that the new file is at least different from a tampered version
    we plant beforehand. }
  WriteText(FScratch + '/lwpt.toml',
    '# tampered'#10 +
    '[package]'#10 +
    'name = "tampered"'#10 +
    'version = "0.0.0"'#10);
  Before := ReadFileText(FScratch + '/lwpt.toml');

  R := RunLwpt(['init', '--yes', '--force'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);

  After := ReadFileText(FScratch + '/lwpt.toml');
  Expect<Boolean>(After <> Before).ToBe(True);
  Expect<Boolean>(Pos('tampered', After) = 0).ToBe(True);
end;

procedure TInitCommand.TestExistingProgram;
const
  OriginalProgram = 'program custom; begin end.'#13#10
    + '{ An intentionally long original program, with a trailer that must be '
    + 'absent after replacement. }'#13#10;
  IgnoreBytes = '# keep these exact bytes';
var
  Root, Entry: string;
  R: TLwptResult;
begin
  Root := ExtractFileDir(FScratch) + '/custom';
  ForceDirectories(Root + '/source');
  Entry := Root + '/source/custom.pas';
  WriteRawFileText(Entry, OriginalProgram);
  WriteRawFileText(Root + '/.gitignore', IgnoreBytes);

  R := RunLwpt(['init', '--yes'], Root);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('custom.pas', R.Stdout + R.Stderr) > 0).ToBe(True);
  Expect<string>(ReadRawFileText(Entry)).ToBe(OriginalProgram);
  Expect<string>(ReadRawFileText(Root + '/.gitignore')).ToBe(IgnoreBytes);
  Expect<Boolean>(FileExists(Root + '/' + MANIFEST_FILE)).ToBe(False);

  R := RunLwpt(['init', '--yes', '--force'], Root);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<string>(ReadRawFileText(Entry)).ToBe(
    'program custom;' + LineEnding + LineEnding + '{$mode delphi}{$H+}'
    + LineEnding + LineEnding + 'begin' + LineEnding
    + '  WriteLn(''hello from custom'');' + LineEnding + 'end.' + LineEnding);
  Expect<Boolean>(Pos(IgnoreBytes, ReadFileText(Root + '/.gitignore')) = 1).ToBe(True);
end;

procedure TInitCommand.TestScaffoldConflicts;
var
  Root: string;
  R: TLwptResult;
begin
  Root := ExtractFileDir(FScratch) + '/blocked';
  ForceDirectories(Root + '/.gitignore');
  R := RunLwpt(['init', '--yes'], Root);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(DirectoryExists(Root + '/source')).ToBe(False);
  Expect<Boolean>(FileExists(Root + '/' + MANIFEST_FILE)).ToBe(False);
  Expect<Boolean>(RemoveDir(Root + '/.gitignore')).ToBe(True);

  WriteRawFileText(Root + '/source', 'keep');
  R := RunLwpt(['init', '--yes'], Root);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<string>(ReadRawFileText(Root + '/source')).ToBe('keep');
  Expect<Boolean>(FileExists(Root + '/' + MANIFEST_FILE)).ToBe(False);
  Expect<Boolean>(SysUtils.DeleteFile(Root + '/source')).ToBe(True);

  ForceDirectories(Root + '/source/blocked.pas');
  WriteRawFileText(Root + '/' + MANIFEST_FILE, '# keep');
  R := RunLwpt(['init', '--yes', '--force'], Root);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<string>(ReadRawFileText(Root + '/' + MANIFEST_FILE)).ToBe('# keep');
  Expect<Boolean>(FileExists(Root + '/.gitignore')).ToBe(False);
end;

procedure TInitCommand.TestLinkedScaffold;
{$IFDEF UNIX}
var
  Root, Outside: string;
  R: TLwptResult;
begin
  Root := ExtractFileDir(FScratch) + '/linked';
  Outside := ExtractFileDir(FScratch) + '/other';
  ForceDirectories(Root);
  ForceDirectories(Outside);
  WriteRawFileText(Outside + '/linked.pas', 'keep');
  Expect<Integer>(FpSymlink(PChar(Outside), PChar(Root + '/source'))).ToBe(0);
  R := RunLwpt(['init', '--yes', '--force'], Root);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<string>(ReadRawFileText(Outside + '/linked.pas')).ToBe('keep');
  Expect<Boolean>(FileExists(Root + '/' + MANIFEST_FILE)).ToBe(False);
  Expect<Boolean>(SysUtils.DeleteFile(Root + '/source')).ToBe(True);
  Expect<Integer>(FpSymlink(PChar(Outside + '/absent'), PChar(Root + '/.gitignore'))).ToBe(0);
  R := RunLwpt(['init', '--yes'], Root);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(FileExists(Outside + '/absent')).ToBe(False);
  Expect<Boolean>(DirectoryExists(Root + '/source')).ToBe(False);
  Expect<Boolean>(FileExists(Root + '/' + MANIFEST_FILE)).ToBe(False);
end;
{$ELSE}
var
  Root, Outside, Command: string;
  Proc: TProcess;
  R: TLwptResult;
begin
  Root := ExtractFileDir(FScratch) + '/linked';
  Outside := ExtractFileDir(FScratch) + '/other';
  ForceDirectories(Root);
  ForceDirectories(Outside);
  WriteRawFileText(Outside + '/linked.pas', 'keep');
  Command := SysUtils.GetEnvironmentVariable('COMSPEC');
  if Command = '' then Command := 'cmd.exe';
  Proc := TProcess.Create(nil);
  try
    Proc.Executable := Command;
    Proc.Parameters.Add('/C');
    Proc.Parameters.Add('mklink /J "' + NativePath(Root + '/source')
      + '" "' + NativePath(Outside) + '"');
    Proc.Execute;
    Expect<Integer>(FinishChild(Proc, CHILD_COMPLETION_TIMEOUT_MILLISECONDS,
      'mklink')).ToBe(0);
  finally
    Proc.Free;
  end;
  R := RunLwpt(['init', '--yes', '--force'], Root);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<string>(ReadRawFileText(Outside + '/linked.pas')).ToBe('keep');
  Expect<Boolean>(FileExists(Root + '/' + MANIFEST_FILE)).ToBe(False);
end;
{$ENDIF}

{$IFDEF MSWINDOWS}
function LinkFixture(ANew, AExisting: PWideChar; AReserved: Pointer): BOOL;
  stdcall; external 'kernel32' name 'CreateHardLinkW';
{$ENDIF}

procedure MakeHardLink(const AExisting, ANew: string);
begin
  {$IFDEF UNIX}
  if FpLink(PChar(AExisting), PChar(ANew)) <> 0 then
  {$ELSE}
  if not LinkFixture(PWideChar(WindowsExtendedPath(ANew)),
    PWideChar(WindowsExtendedPath(AExisting)), nil) then
  {$ENDIF}
    raise Exception.Create('could not create hard link fixture');
end;

procedure TInitCommand.TestIgnoreLineBoundaries;
var
  Root, Prior, After: string;
  Ignore: TLWPTGitIgnore;
  Run: TLwptResult;
begin
  Root := ExtractFileDir(FScratch) + '/ignore-boundaries';
  ForceDirectories(Root);
  Prior := ' build/'#10'notes/'#13;
  WriteRawFileText(Root + '/.gitignore', Prior);
  Run := RunLwpt(['init', '--yes'], Root);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  After := ReadRawFileText(Root + '/.gitignore');
  Expect<Integer>(Pos(Prior + #10 + GITIGNORE_LINE, After)).ToBe(1);
  Ignore := TLWPTGitIgnore.Create(Root);
  try
    Expect<Boolean>(Ignore.IsIgnored(Root + '/notes', True)).ToBe(True);
    Expect<Boolean>(Ignore.IsIgnored(Root + '/build', True)).ToBe(True);
    Expect<Boolean>(Ignore.IsIgnored(Root + '/ build', True)).ToBe(True);
    Expect<Boolean>(Ignore.IsIgnored(Root + '/' + TMP_DIR, True)).ToBe(True);
  finally
    Ignore.Free;
  end;
end;

procedure TInitCommand.TestHardLinkRollback;
var
  Root, Other, ManifestPath, IgnorePath: string;
  R: TLwptResult;
  {$IFDEF UNIX}
  Files: TLWPTScaffoldFiles;
  LongEntry: string;
  Refused: Boolean;
  {$ENDIF}
begin
  Root := ExtractFileDir(FScratch) + '/alias';
  ForceDirectories(Root);
  Other := Root + '/unrelated.txt';
  ManifestPath := Root + '/' + MANIFEST_FILE;
  IgnorePath := Root + '/.gitignore';
  WriteRawFileText(Other, '# keep');
  MakeHardLink(Other, IgnorePath);
  { The last reservation fails after creating the manifest and program. }
  R := RunLwpt(['init', '--yes'], Root);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<string>(ReadRawFileText(Other)).ToBe('# keep');
  Expect<Boolean>(FileExists(ManifestPath)).ToBe(False);
  Expect<Boolean>(DirectoryExists(Root + '/source')).ToBe(False);

  {$IFDEF UNIX}
  LongEntry := Root + '/source/' + StringOfChar('a', 250) + '.pas';
  Files := TLWPTScaffoldFiles.Create(Root);
  try
    Files.Reserve(LongEntry, False);
    Refused := False;
    try
      Files.Reserve(IgnorePath, True, True);
    except
      on EManifestError do Refused := True;
    end;
    Expect<Boolean>(Refused).ToBe(True);
  finally
    Files.Free;
  end;
  Expect<Boolean>(DirectoryExists(Root + '/source')).ToBe(False);
  Files := TLWPTScaffoldFiles.Create(Root);
  try
    Files.Reserve(LongEntry, False);
  finally
    Files.Free;
  end;
  Expect<Boolean>(DirectoryExists(Root + '/source')).ToBe(False);
  {$ENDIF}
  ForceDirectories(Root + '/source');
  WriteRawFileText(ManifestPath, '[package]'#10'name = "alias"'#10
    + 'version = "1.0.0"'#10'units = ["src"]'#10);
  WriteRawFileText(Root + '/source/alias.pas', 'original');
  R := RunLwpt(['init', '--yes', '--force'], Root);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<string>(ReadRawFileText(Root + '/source/alias.pas')).ToBe('original');
  Expect<Boolean>(SysUtils.DeleteFile(IgnorePath)).ToBe(True);
  MakeHardLink(ManifestPath, IgnorePath);
  R := RunLwpt(['init', '--adopt'], Root);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(DirectoryExists(Root + '/src')).ToBe(False);
  Expect<string>(ReadRawFileText(ManifestPath)).ToBe(
    '[package]'#10'name = "alias"'#10'version = "1.0.0"'#10'units = ["src"]'#10);
end;

procedure TInitCommand.TestReplacementDuringRollback;
var
  Root, Target, Parent: string;
  Files: TLWPTScaffoldFiles;
begin
  { Keep the deliberate cleanup diagnostics separate from the test
    runner's buffered inventory record when stdout and stderr share a pipe. }
  Flush(Output);
  Root := ExtractFileDir(FScratch) + '/substitution';
  ForceDirectories(Root);
  Parent := Root + '/nested';
  Target := Parent + '/original.pas';
  Files := TLWPTScaffoldFiles.Create(Root);
  try
    Files.Reserve(Target, False);
    {$IFDEF UNIX}
    Expect<Boolean>(RenameFile(Parent, Parent + '-moved')).ToBe(True);
    ForceDirectories(Parent);
    Expect<Boolean>(RenameFile(Parent + '-moved/original.pas', Target)).ToBe(True);
    WriteRawFileText(Parent + '-moved/original.pas', 'replacement');
    {$ELSE}
    { Windows denies replacement while the handle is open. }
    Expect<Boolean>(RenameFile(Target, Target + '.moved')).ToBe(False);
    {$ENDIF}
  finally
    Files.Free;
  end;
  {$IFDEF UNIX}
  Expect<string>(ReadRawFileText(Parent + '-moved/original.pas')).ToBe('replacement');
  Expect<Boolean>(FileExists(Target)).ToBe(True);
  {$ELSE}
  Expect<Boolean>(DirectoryExists(Parent)).ToBe(False);
  {$ENDIF}
end;

procedure TInitCommand.TestContentRollback;
var
  Root, SourcePath, IgnorePath: string;
  Files: TLWPTScaffoldFiles;
  SourceStream, IgnoreStream: TStream;
begin
  Root := ExtractFileDir(FScratch) + '/rollback';
  ForceDirectories(Root);
  SourcePath := Root + '/original.pas';
  IgnorePath := Root + '/.gitignore';
  WriteRawFileText(SourcePath, 'prior'#13#10'program');
  WriteRawFileText(IgnorePath, 'prior rules');
  Files := TLWPTScaffoldFiles.Create(Root);
  try
    SourceStream := Files.Reserve(SourcePath, True);
    IgnoreStream := Files.Reserve(IgnorePath, True, True);
    Files.Replace(SourceStream, 'new');
    Files.Append(IgnoreStream, #10'added'#10);
    { Simulate failure after both writes, before Commit. }
  finally
    Files.Free;
  end;
  Expect<string>(ReadRawFileText(SourcePath)).ToBe('prior'#13#10'program');
  Expect<string>(ReadRawFileText(IgnorePath)).ToBe('prior rules');
end;

{$IF defined(INSTALL_TESTING) and defined(UNIX)}
var
  InterruptedPath: string;

procedure SaveDuringCheck(const APath: string; const AStage: TLWPTScaffoldStage);
var
  Handle: cint;
const
  Saved = 'editor saved';
begin
  if (AStage <> ssChecked) or (ExtractFileName(APath) <> '.gitignore') then Exit;
  Handle := FpOpen(PChar(InterruptedPath), O_WRONLY or O_TRUNC);
  if Handle < 0 then RaiseLastOSError;
  try
    if FpWrite(Handle, Saved[1], Length(Saved)) <> Length(Saved) then
      RaiseLastOSError;
  finally
    FpClose(Handle);
  end;
end;

procedure SubstituteDirectory(const APath: string; const AStage: TLWPTScaffoldStage);
begin
  if AStage <> ssDirectoryCreated then Exit;
  if not RenameFile(APath, APath + '-moved') or not CreateDir(APath) then
    raise Exception.Create('directory substitution failed');
end;

procedure RemoveFoundUnit(const APath: string; const AStage: TLWPTScaffoldStage);
begin
  if (AStage = ssReserved) and (ExtractFileName(APath) = '.gitignore')
     and not RemoveDir(InterruptedPath) then
    raise Exception.Create('cannot remove adoption fixture');
end;
{$ENDIF}

procedure TInitCommand.TestInterveningEdit;
var
  Root, SourcePath, NewPath, IgnorePath: string;
  Files: TLWPTScaffoldFiles;
  SourceStream, NewStream, IgnoreStream: TStream;
  {$IFDEF UNIX}
  Refused: Boolean;

  { Simulate an ordinary editor that does not take FPC's advisory lock. }
  procedure SaveInPlace(const APath, AText: string);
  var Handle: cint;
  begin
    Handle := FpOpen(PChar(APath), O_WRONLY or O_TRUNC);
    if Handle < 0 then RaiseLastOSError;
    try
      Expect<Int64>(FpWrite(Handle, AText[1], Length(AText))).ToBe(Length(AText));
    finally
      FpClose(Handle);
    end;
  end;
  {$ENDIF}
begin
  Flush(Output);
  Root := ExtractFileDir(FScratch) + '/edited';
  ForceDirectories(Root);
  SourcePath := Root + '/original.pas';
  NewPath := Root + '/new.pas';
  IgnorePath := Root + '/.gitignore';
  WriteRawFileText(SourcePath, 'prior');
  WriteRawFileText(IgnorePath, '# rules');
  Files := TLWPTScaffoldFiles.Create(Root);
  try
    SourceStream := Files.Reserve(SourcePath, True);
    IgnoreStream := Files.Reserve(IgnorePath, True, True);
    NewStream := Files.Reserve(NewPath, False);
    Files.Replace(SourceStream, 'scaffold');
    Files.Append(IgnoreStream, #10'added'#10);
    {$IFDEF UNIX}
    SaveInPlace(SourcePath, 'new edit');
    SaveInPlace(NewPath, 'another editor');
    SaveInPlace(IgnorePath, '# user rules');
    Refused := False;
    try
      Files.Replace(NewStream, 'scaffold');
    except
      on EManifestError do Refused := True;
    end;
    Expect<Boolean>(Refused).ToBe(True);
    {$ELSE}
    Expect<Boolean>(FileOpen(NewPath, fmOpenWrite or fmShareDenyNone) =
      THandle(-1)).ToBe(True);
    Files.Replace(NewStream, 'scaffold');
    {$ENDIF}
  finally
    Files.Free;
  end;
  {$IFDEF UNIX}
  Expect<string>(ReadRawFileText(SourcePath)).ToBe('new edit');
  Expect<string>(ReadRawFileText(NewPath)).ToBe('another editor');
  Expect<string>(ReadRawFileText(IgnorePath)).ToBe('# user rules');
  {$ELSE}
  Expect<string>(ReadRawFileText(SourcePath)).ToBe('prior');
  Expect<Boolean>(FileExists(NewPath)).ToBe(False);
  {$ENDIF}
  {$IF defined(INSTALL_TESTING) and defined(UNIX)}
  InterruptedPath := Root + '/during.pas';
  Files := TLWPTScaffoldFiles.Create(Root);
  try
    NewStream := Files.Reserve(InterruptedPath, False);
    Files.Reserve(IgnorePath, True, True);
    Refused := False;
    ScaffoldTestHook := SaveDuringCheck;
    try
      Files.Replace(NewStream, 'new program');
    except
      on EManifestError do Refused := True;
    end;
    Expect<Boolean>(Refused).ToBe(True);
  finally
    ScaffoldTestHook := nil;
    Files.Free;
  end;
  Expect<string>(ReadRawFileText(InterruptedPath)).ToBe('editor saved');

  Files := TLWPTScaffoldFiles.Create(Root);
  try
    Refused := False;
    ScaffoldTestHook := SubstituteDirectory;
    try
      Files.EnsureDirectory(Root + '/substitute');
    except
      on EManifestError do Refused := True;
    end;
    Expect<Boolean>(Refused).ToBe(True);
  finally
    ScaffoldTestHook := nil;
    Files.Free;
  end;
  Expect<Boolean>(DirectoryExists(Root + '/substitute')).ToBe(True);
  Expect<Boolean>(DirectoryExists(Root + '/substitute-moved')).ToBe(True);
  {$ENDIF}
end;

procedure TInitCommand.TestProtectedUnitDirectories;
var
  Root: string;
  R: TLwptResult;
  {$IF defined(INSTALL_TESTING) and defined(UNIX)}
  Prior: string;
  Refused: Boolean;
  {$ENDIF}

  procedure Refuse(const ADir, ASettings: string);
  begin
    WriteRawFileText(Root + '/' + MANIFEST_FILE,
      '[package]'#10'name = "protected"'#10'version = "1.0.0"'#10
      + 'units = ["' + ADir + '/new"]'#10 + ASettings);
    R := RunLwpt(['init', '--adopt'], Root);
    Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
    Expect<Boolean>(Pos('installed dependencies', R.Stderr) > 0).ToBe(True);
    Expect<Boolean>(DirectoryExists(Root + '/' + ADir)).ToBe(False);
    Expect<Boolean>(FileExists(Root + '/.gitignore')).ToBe(False);
  end;

begin
  Root := ExtractFileDir(FScratch) + '/protected';
  ForceDirectories(Root);
  Refuse(MODULES_DIR, '');
  Refuse(ARCHIVES_DIR, '');
  Refuse('vendor', '[' + PROGRAM_NAME + ']'#10'modules-dir = "vendor"'#10);
  Refuse('packed', '[' + PROGRAM_NAME + ']'#10'archives-dir = "packed"'#10);
  ForceDirectories(Root + '/source');
  WriteRawFileText(Root + '/source/protected.pas', 'installed');
  WriteRawFileText(Root + '/' + MANIFEST_FILE,
    '[package]'#10'name = "protected"'#10'version = "1.0.0"'#10
    + '[' + PROGRAM_NAME + ']'#10'modules-dir = "source"'#10);
  R := RunLwpt(['init', '--force', '--yes'], Root);
  Expect<Boolean>(Pos('installed dependencies', R.Stderr) > 0).ToBe(True);
  Expect<string>(ReadRawFileText(Root + '/source/protected.pas')).ToBe('installed');
  ForceDirectories(Root + '/' + MODULES_DIR);
  if DirectoryExists(Root + '/' + UpperCase(MODULES_DIR)) then
  begin
    WriteRawFileText(Root + '/' + MANIFEST_FILE,
      '[package]'#10'name = "protected"'#10'version = "1.0.0"'#10
      + 'units = ["' + UpperCase(MODULES_DIR) + '/child"]'#10);
    R := RunLwpt(['init', '--adopt'], Root);
    Expect<Boolean>(Pos('installed dependencies', R.Stderr) > 0).ToBe(True);
    Expect<Boolean>(DirectoryExists(Root + '/' + MODULES_DIR + '/child')).ToBe(False);
  end;
  {$IF defined(INSTALL_TESTING) and defined(UNIX)}
  InterruptedPath := Root + '/present';
  ForceDirectories(InterruptedPath);
  WriteRawFileText(Root + '/' + MANIFEST_FILE,
    '[package]'#10'name = "protected"'#10'version = "1.0.0"'#10
    + 'units = ["present"]'#10);
  Prior := GetCurrentDir;
  Refused := False;
  try
    SetCurrentDir(Root);
    ScaffoldTestHook := RemoveFoundUnit;
    try
      CmdInit(False, False, True);
    except
      on E: EManifestError do Refused := Pos('disappeared', E.Message) > 0;
    end;
  finally
    ScaffoldTestHook := nil;
    SetCurrentDir(Prior);
  end;
  Expect<Boolean>(Refused).ToBe(True);
  Expect<Boolean>(DirectoryExists(InterruptedPath)).ToBe(False);
  Expect<Boolean>(FileExists(Root + '/.gitignore')).ToBe(False);
  {$ENDIF}
end;

procedure TInitCommand.TestReadOnlyIgnore;
var
  Root, Path, Before: string;
  R: TLwptResult;
begin
  Root := ExtractFileDir(FScratch) + '/unchanged';
  ForceDirectories(Root);
  R := RunLwpt(['init', '--yes'], Root);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Path := Root + '/.gitignore';
  Before := ReadRawFileText(Path);
  {$IFDEF UNIX}
  Expect<Integer>(FpChmod(Path, &444)).ToBe(0);
  {$ELSE}
  Expect<Integer>(FileSetAttr(Path, faReadOnly)).ToBe(0);
  {$ENDIF}
  try
    R := RunLwpt(['init', '--adopt'], Root);
    Expect<Integer>(R.ExitCode).ToBe(0);
    Expect<string>(ReadRawFileText(Path)).ToBe(Before);
  finally
    {$IFDEF UNIX}
    FpChmod(Path, &644);
    {$ELSE}
    FileSetAttr(Path, 0);
    {$ENDIF}
  end;
end;

procedure TInitCommand.TestExistingGitignoreIsNotDuplicated;
var R: TLwptResult; GI: string; Count: Integer;
begin
  { Pre-populate .gitignore with our entries, then re-init; the
    entries must not be duplicated. (Run --force so the second
    init succeeds.) }
  WriteText(FScratch + '/.gitignore',
    '# existing'#10 +
    '.lwpt/tmp/'#10 +
    '.lwpt/install.lock'#10 +
    '.lwpt/sessions/'#10 +
    '.lwpt/session-roots'#10 +
    '.lwpt/workers/'#10);
  R := RunLwpt(['init', '--yes', '--force'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);

  GI := ReadFileText(FScratch + '/.gitignore');
  Count := 0;
  while PosEx('.lwpt/tmp/', GI, Count + 1) > 0 do
    Count := PosEx('.lwpt/tmp/', GI, Count + 1);
  { Count tracking via position isn't a count of occurrences; do a
    proper count. }
  Count := 0;
  while Pos('.lwpt/tmp/', GI) > 0 do
  begin
    Inc(Count);
    GI := StringReplace(GI, '.lwpt/tmp/', '###', []);
  end;
  Expect<Integer>(Count).ToBe(1);
  Count := 0;
  while Pos('.lwpt/workers/', GI) > 0 do
  begin
    Inc(Count);
    GI := StringReplace(GI, '.lwpt/workers/', '###', []);
  end;
  Expect<Integer>(Count).ToBe(1);
end;

procedure TInitCommand.TestFromRejectsUnsafeSources;
const
  Original = 'program userapp; begin end.';
var
  Root, Entry: string;

  procedure Refuse(const AArgs: array of string);
  var R: TLwptResult;
  begin
    R := RunLwpt(AArgs, Root, [], 5000);
    Expect<Boolean>(R.TimedOut).ToBe(False);
    Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
    Expect<Boolean>(FileExists(Root + '/' + MANIFEST_FILE)).ToBe(False);
    Expect<string>(ReadRawFileText(Root + '/.gitignore')).ToBe('keep');
    Expect<string>(ReadRawFileText(Entry)).ToBe(Original);
  end;

  procedure RefuseSearchDirectory(const AName: string);
  var
    Path: string;
  begin
    Path := AName + '/main.pas';
    ForceDirectories(Root + '/' + AName);
    WriteRawFileText(Root + '/' + Path, Original);
    Refuse(['init', '--from', Path]);
    Expect<string>(ReadRawFileText(Root + '/' + Path)).ToBe(Original);
  end;

begin
  Root := ExtractFileDir(FScratch) + '/from-conflict';
  Entry := Root + '/src/main.pas';
  ForceDirectories(Root + '/src');
  WriteRawFileText(Entry, Original);
  WriteRawFileText(Root + '/.gitignore', 'keep');
  WriteRawFileText(Root + '/src/part.pas',
    'unit part; interface implementation end.');
  WriteRawFileText(Root + '/src/name.txt', Original);
  WriteRawFileText(Root + '/' + LWPT_DIR, 'existing file');
  Refuse(['init', '--from', 'src/main.pas']);
  Expect<string>(ReadRawFileText(Root + '/' + LWPT_DIR)).ToBe('existing file');
  Expect<Boolean>(SysUtils.DeleteFile(Root + '/' + LWPT_DIR)).ToBe(True);
  {$IFDEF UNIX}
  Expect<Integer>(FpSymlink(PChar(Root + '/src'), PChar(Root + '/' + LWPT_DIR))).ToBe(0);
  Refuse(['init', '--from', 'src/main.pas']);
  Expect<Integer>(FpUnlink(PChar(Root + '/' + LWPT_DIR))).ToBe(0);
  RefuseSearchDirectory('src*wildcard');
  {$ENDIF}
  RefuseSearchDirectory('src;extras');
  RefuseSearchDirectory('=sources');
  RefuseSearchDirectory('src$FPCTARGET');
  WriteRawFileText(Root + '/build', 'unrelated file');
  Refuse(['init', '--from', 'src/main.pas']);
  Expect<string>(ReadRawFileText(Root + '/build')).ToBe('unrelated file');
  Expect<Boolean>(SysUtils.DeleteFile(Root + '/build')).ToBe(True);
  ForceDirectories(Root + '/build');
  WriteRawFileText(Root + '/build/main.pas', Original);
  Refuse(['init', '--from', 'src/main.pas', '--adopt']);
  Refuse(['init', '--force', '--from', 'src/main.pas']);
  Refuse(['init', '--from', 'src/missing.pas']);
  Refuse(['init', '--from', 'src/name.txt']);
  Refuse(['init', '--from', 'src/part.pas']);
  WriteRawFileText(Root + '/src/part.pas', 'program');
  Refuse(['init', '--from', 'src/part.pas']);
  WriteRawFileText(Root + '/src/part.pas', 'program ;');
  Refuse(['init', '--from', 'src/part.pas']);
  WriteRawFileText(Root + '/src/part.pas', '&program Example;');
  Refuse(['init', '--from', 'src/part.pas']);
  WriteRawFileText(Root + '/src/part.pas', 'program Example(input, );');
  Refuse(['init', '--from', 'src/part.pas']);
  WriteRawFileText(Root + '/src/part.pas', 'program bitpacked;');
  Refuse(['init', '--from', 'src/part.pas']);
  WriteRawFileText(Root + '/src/part.pas', 'program Example.otherwise;');
  Refuse(['init', '--from', 'src/part.pas']);
  ForceDirectories(Root + '/' + CFG_FILE);
  WriteRawFileText(Root + '/' + CFG_FILE + '/main.pas', Original);
  Refuse(['init', '--from', CFG_FILE + '/main.pas']);
  Expect<string>(ReadRawFileText(Root + '/' + CFG_FILE + '/main.pas')).ToBe(Original);
  RecursiveDelete(Root + '/' + CFG_FILE);
  ForceDirectories(Root + '/' + LOCKFILE);
  WriteRawFileText(Root + '/' + LOCKFILE + '/main.pas', Original);
  Refuse(['init', '--from', LOCKFILE + '/main.pas']);
  Expect<string>(ReadRawFileText(Root + '/' + LOCKFILE + '/main.pas')).ToBe(Original);
  RecursiveDelete(Root + '/' + LOCKFILE);
  ForceDirectories(ExpectedExe(Root + '/build/main'));
  Refuse(['init', '--from', 'src/main.pas']);
  Expect<Boolean>(DirectoryExists(ExpectedExe(Root + '/build/main'))).ToBe(True);
  RecursiveDelete(ExpectedExe(Root + '/build/main'));
  Refuse(['init', '--from', 'src/../src/main.pas']);
  Refuse(['init', '--from', Entry]);
  Refuse(['init', '--from', 'build/main.pas']);
  Refuse(['init', '--from', '']);
  {$IFDEF UNIX}
  Expect<Integer>(FpSymlink(PChar(Entry), PChar(Root + '/link.pas'))).ToBe(0);
  Refuse(['init', '--from', 'link.pas']);
  Expect<Boolean>(SysUtils.DeleteFile(Root + '/link.pas')).ToBe(True);
  {$ENDIF}
  MakeHardLink(Entry, Root + '/alias.pas');
  Refuse(['init', '--from', 'alias.pas']);
end;

{$IF defined(INSTALL_TESTING) and defined(UNIX)}
procedure SaveDuringStaging(const APath: string; const AStage: TLWPTScaffoldStage);
begin
  if (AStage <> ssReserved) or (Pos('.init', ExtractFileName(APath)) <> 1) then Exit;
  if Pos('build/', ReadBinaryFile('.gitignore')) = 0 then
    raise Exception.Create('editor raced before the ignore update');
  SaveDuringCheck('.gitignore', ssChecked);
end;

procedure CompeteForManifest(const APath: string; const AStage: TLWPTScaffoldStage);
begin
  if (AStage <> ssReserved) or (Pos('.init', ExtractFileName(APath)) <> 1) then Exit;
  if FileExists(MANIFEST_FILE) then
    raise Exception.Create('a reader saw a partial manifest');
  WriteRawFileText(MANIFEST_FILE, 'other writer');
end;
{$ENDIF}

procedure TInitCommand.TestFromPreservesState;
const
  Original = #$EF#$BB#$BF'(* header *)'#13#10'{$mode objfpc}'#13#10
    + 'program original; begin end.';
var
  Root, Entry, Manifest, Ignore: string;
  R: TLwptResult;
  {$IF defined(INSTALL_TESTING) and defined(UNIX)}
  Prior: string;
  Refused: Boolean;
  {$ENDIF}
begin
  Root := ExtractFileDir(FScratch) + '/from-preserve';
  Entry := Root + '/my sources/cli.pas';
  ForceDirectories(ExtractFileDir(Entry));
  WriteRawFileText(Entry, Original);
  WriteRawFileText(Root + '/.gitignore', 'keep');
  R := RunLwpt(['init', '--silent', '--from', './my sources/cli.pas'],
    Root, [PROJECT_NAME + '_FPC=no-compiler-here']);
  if R.ExitCode <> 0 then Fail(R.Stderr);
  Expect<Integer>(Pos(PROGRAM_NAME + ' init: completed in ', R.Stdout)).ToBe(1);
  Expect<Integer>(Pos('preserved', R.Stdout)).ToBe(0);
  Expect<string>(ReadRawFileText(Entry)).ToBe(Original);
  Manifest := ReadRawFileText(Root + '/' + MANIFEST_FILE);
  Expect<Boolean>(Pos('units = ["my sources"]', Manifest) > 0).ToBe(True);
  Expect<Boolean>(Pos('cli = { source = "my sources/cli.pas"', Manifest) > 0)
    .ToBe(True);
  Ignore := ReadRawFileText(Root + '/.gitignore');
  Expect<Boolean>(Pos('keep', Ignore) = 1).ToBe(True);
  Expect<Boolean>(Pos('build/', Ignore) > 0).ToBe(True);
  Expect<Boolean>(FileExists(Root + '/' + LOCKFILE)).ToBe(False);
  Expect<Boolean>(DirectoryExists(Root + '/build')).ToBe(False);
  R := RunLwpt(['init', '--from', 'my sources/cli.pas'], Root);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('--adopt', R.Stderr) > 0).ToBe(True);
  R := RunLwpt(['init', '--adopt'], Root);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<string>(ReadRawFileText(Entry)).ToBe(Original);
  Expect<string>(ReadRawFileText(Root + '/' + MANIFEST_FILE)).ToBe(Manifest);
  Expect<string>(ReadRawFileText(Root + '/.gitignore')).ToBe(Ignore);

  { The compiler, not init, diagnoses the rest of the source. }
  Root := ExtractFileDir(FScratch) + '/from-header';
  Entry := Root + '/cli.pas';
  ForceDirectories(Root);
  WriteRawFileText(Entry, 'PROGRAM Example(input, output); begin {');
  R := RunLwpt(['init', '--from', 'cli.pas'], Root);
  if R.ExitCode <> 0 then Fail(R.Stderr);

  Root := ExtractFileDir(FScratch) + '/from-contextual';
  ForceDirectories(Root);
  WriteRawFileText(Root + '/cli.pas',
    'program Pascal.External.&program(Name, Message); begin end.');
  R := RunLwpt(['init', '--from', 'cli.pas'], Root);
  if R.ExitCode <> 0 then Fail(R.Stderr);

  {$IF defined(INSTALL_TESTING) and defined(UNIX)}
  Root := ExtractFileDir(FScratch) + '/from-editor';
  ForceDirectories(Root);
  InterruptedPath := Root + '/cli.pas';
  WriteRawFileText(InterruptedPath, Original);
  WriteRawFileText(Root + '/.gitignore', 'keep');
  Prior := GetCurrentDir;
  try
    SetCurrentDir(Root);
    Refused := False;
    ScaffoldTestHook := SaveDuringStaging;
    try
      CmdInitFrom('cli.pas');
    except
      on E: EManifestError do Refused := Pos('changed', E.Message) > 0;
    end;
    Expect<Boolean>(Refused).ToBe(True);
    Expect<string>(ReadRawFileText(InterruptedPath)).ToBe('editor saved');
    Expect<string>(ReadRawFileText('.gitignore')).ToBe('keep');
    Expect<Boolean>(FileExists(MANIFEST_FILE)).ToBe(False);
    Refused := False;
    ScaffoldTestHook := CompeteForManifest;
    WriteRawFileText(InterruptedPath, Original);
    try
      CmdInitFrom('cli.pas');
    except
      on E: EManifestError do Refused := Pos('cannot create', E.Message) > 0;
    end;
    Expect<Boolean>(Refused).ToBe(True);
    Expect<string>(ReadRawFileText(MANIFEST_FILE)).ToBe('other writer');
    Expect<string>(ReadRawFileText('.gitignore')).ToBe('keep');
    Expect<string>(ReadRawFileText(InterruptedPath)).ToBe(Original);
  finally
    ScaffoldTestHook := nil;
    SetCurrentDir(Prior);
  end;
  {$ENDIF}
end;

procedure TInitCommand.TestAdoptPreservesManifestAndAddsMissingScaffold;
var
  AdoptScratch, ManifestBefore, ManifestAfter: string;
  GitignoreBefore, GitignoreAfter, Output: string;
  R: TLwptResult;
begin
  AdoptScratch := ExtractFileDir(FScratch) + '/adopt-project';
  RecursiveDelete(AdoptScratch);
  ForceDirectories(AdoptScratch);
  WriteRawFileText(AdoptScratch + '/lwpt.toml',
    '[package]'#10 +
    'name = "adopt-project"'#10 +
    'version = "1.2.3"'#10 +
    'units = ["source", "generated"]'#10);
  GitignoreBefore := '# user content without a trailing newline';
  WriteRawFileText(AdoptScratch + '/.gitignore', GitignoreBefore);
  ManifestBefore := ReadRawFileText(AdoptScratch + '/lwpt.toml');

  R := RunLwpt(['init', '--adopt'], AdoptScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);

  ManifestAfter := ReadRawFileText(AdoptScratch + '/lwpt.toml');
  GitignoreAfter := ReadRawFileText(AdoptScratch + '/.gitignore');
  Output := R.Stdout + R.Stderr;
  Expect<string>(ManifestAfter).ToBe(ManifestBefore);
  Expect<Boolean>(Copy(GitignoreAfter, 1, Length(GitignoreBefore))
    = GitignoreBefore).ToBe(True);
  Expect<Boolean>(DirectoryExists(AdoptScratch + '/source')).ToBe(True);
  Expect<Boolean>(DirectoryExists(AdoptScratch + '/generated')).ToBe(True);
  Expect<Boolean>(Pos('.lwpt/tmp/', GitignoreAfter) > 0).ToBe(True);
  Expect<Boolean>(Pos('.lwpt/install.lock', GitignoreAfter) > 0).ToBe(True);
  Expect<Boolean>(Pos('.lwpt/sessions/', GitignoreAfter) > 0).ToBe(True);
  Expect<Boolean>(Pos('.lwpt/session-roots', GitignoreAfter) > 0).ToBe(True);
  Expect<Boolean>(Pos('.lwpt/workers/', GitignoreAfter) > 0).ToBe(True);
  Expect<Boolean>(Pos('build/', GitignoreAfter) > 0).ToBe(True);
  Expect<Boolean>(Pos('preserved lwpt.toml', Output) > 0).ToBe(True);
  Expect<Boolean>(Pos('created unit directory source', Output) > 0).ToBe(True);
  Expect<Boolean>(Pos('added .gitignore entry build/', Output) > 0).ToBe(True);
end;

procedure TInitCommand.TestAdoptUsesDeclaredBuildOutputDirectories;
var
  AdoptScratch, Gitignore, Output: string;
  R: TLwptResult;
begin
  AdoptScratch := ExtractFileDir(FScratch) + '/adopt-build-outputs';
  RecursiveDelete(AdoptScratch);
  ForceDirectories(AdoptScratch);
  WriteRawFileText(AdoptScratch + '/lwpt.toml',
    '[package]'#10 +
    'name = "adopt-build-outputs"'#10 +
    'units = []'#10 +
    '[build]'#10 +
    'cli = { source = "source/cli.pas", output = "bin/cli" }'#10 +
    'helper = { source = "source/helper.pas", '
      + 'output = "dist/tools/helper" }'#10 +
    'duplicate = { source = "source/duplicate.pas", '
      + 'output = "bin/duplicate" }'#10 +
    'external = { source = "source/external.pas", '
      + 'output = "../outside/external" }'#10);

  R := RunLwpt(['init', '--adopt'], AdoptScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);

  Gitignore := ReadRawFileText(AdoptScratch + '/.gitignore');
  Output := R.Stdout + R.Stderr;
  Expect<Boolean>(Pos('bin/', Gitignore) > 0).ToBe(True);
  Expect<Boolean>(PosEx('bin/', Gitignore,
    Pos('bin/', Gitignore) + 1) = 0).ToBe(True);
  Expect<Boolean>(Pos('dist/tools/', Gitignore) > 0).ToBe(True);
  Expect<Boolean>(Pos('build/', Gitignore) = 0).ToBe(True);
  Expect<Boolean>(Pos('../outside/', Gitignore) = 0).ToBe(True);
  Expect<Boolean>(Pos('added .gitignore entry bin/', Output) > 0).ToBe(True);
  Expect<Boolean>(Pos('added .gitignore entry dist/tools/',
    Output) > 0).ToBe(True);
end;

procedure TInitCommand.TestAdoptIsIdempotentAndReportsFoundScaffold;
var
  AdoptScratch, ManifestBefore, GitignoreBefore, Output: string;
  R: TLwptResult;
begin
  AdoptScratch := ExtractFileDir(FScratch) + '/adopt-idempotent';
  RecursiveDelete(AdoptScratch);
  ForceDirectories(AdoptScratch);
  WriteRawFileText(AdoptScratch + '/lwpt.toml',
    '[package]'#10 +
    'name = "adopt-idempotent"'#10 +
    'version = "0.4.0"'#10 +
    'units = ["src"]'#10);

  R := RunLwpt(['init', '--adopt'], AdoptScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  ManifestBefore := ReadRawFileText(AdoptScratch + '/lwpt.toml');
  GitignoreBefore := ReadRawFileText(AdoptScratch + '/.gitignore');

  R := RunLwpt(['init', '--adopt'], AdoptScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Output := R.Stdout + R.Stderr;
  Expect<string>(ReadRawFileText(AdoptScratch + '/lwpt.toml'))
    .ToBe(ManifestBefore);
  Expect<string>(ReadRawFileText(AdoptScratch + '/.gitignore'))
    .ToBe(GitignoreBefore);
  Expect<Boolean>(Pos('found unit directory src', Output) > 0).ToBe(True);
  Expect<Boolean>(Pos('found .gitignore entry build/', Output) > 0).ToBe(True);
  Expect<Boolean>(Pos('added .gitignore entry', Output) = 0).ToBe(True);
end;

procedure TInitCommand.TestAdoptRejectsForceWithoutWriting;
var
  AdoptScratch, ManifestBefore, Output: string;
  R: TLwptResult;
begin
  AdoptScratch := ExtractFileDir(FScratch) + '/adopt-force-conflict';
  RecursiveDelete(AdoptScratch);
  ForceDirectories(AdoptScratch);
  WriteRawFileText(AdoptScratch + '/lwpt.toml',
    '[package]'#10 +
    'name = "adopt-force-conflict"'#10 +
    'units = ["source"]'#10);
  ManifestBefore := ReadRawFileText(AdoptScratch + '/lwpt.toml');

  R := RunLwpt(['init', '--adopt', '--force'], AdoptScratch);
  Output := R.Stdout + R.Stderr;
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('--adopt and --force', Output) > 0).ToBe(True);
  Expect<string>(ReadRawFileText(AdoptScratch + '/lwpt.toml'))
    .ToBe(ManifestBefore);
  Expect<Boolean>(DirectoryExists(AdoptScratch + '/source')).ToBe(False);
  Expect<Boolean>(FileExists(AdoptScratch + '/.gitignore')).ToBe(False);
end;

procedure TInitCommand.TestAdoptRequiresExistingManifest;
var
  AdoptScratch, Output: string;
  R: TLwptResult;
begin
  AdoptScratch := ExtractFileDir(FScratch) + '/adopt-no-manifest';
  RecursiveDelete(AdoptScratch);
  ForceDirectories(AdoptScratch);

  R := RunLwpt(['init', '--adopt'], AdoptScratch);
  Output := R.Stdout + R.Stderr;
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('cannot adopt without an existing lwpt.toml',
    Output) > 0).ToBe(True);
  Expect<Boolean>(FileExists(AdoptScratch + '/.gitignore')).ToBe(False);
end;

procedure TInitCommand.TestAdoptRejectsInvalidManifestWithoutWriting;
var
  AdoptScratch, ManifestBefore, GitignoreBefore: string;
  R: TLwptResult;
begin
  AdoptScratch := ExtractFileDir(FScratch) + '/adopt-invalid-manifest';
  RecursiveDelete(AdoptScratch);
  ForceDirectories(AdoptScratch);
  WriteRawFileText(AdoptScratch + '/lwpt.toml',
    '[package'#10 +
    'name = "broken"'#10);
  WriteRawFileText(AdoptScratch + '/.gitignore', '# unchanged');
  ManifestBefore := ReadRawFileText(AdoptScratch + '/lwpt.toml');
  GitignoreBefore := ReadRawFileText(AdoptScratch + '/.gitignore');

  R := RunLwpt(['init', '--adopt'], AdoptScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<string>(ReadRawFileText(AdoptScratch + '/lwpt.toml'))
    .ToBe(ManifestBefore);
  Expect<string>(ReadRawFileText(AdoptScratch + '/.gitignore'))
    .ToBe(GitignoreBefore);
  Expect<Boolean>(DirectoryExists(AdoptScratch + '/source')).ToBe(False);
end;

procedure TInitCommand.TestAdoptRejectsUnitFileConflictWithoutWriting;
var
  AdoptScratch, ManifestBefore, GitignoreBefore, Output: string;
  R: TLwptResult;
begin
  AdoptScratch := ExtractFileDir(FScratch) + '/adopt-unit-file';
  RecursiveDelete(AdoptScratch);
  ForceDirectories(AdoptScratch);
  WriteRawFileText(AdoptScratch + '/lwpt.toml',
    '[package]'#10 +
    'name = "adopt-unit-file"'#10 +
    'units = ["source"]'#10);
  WriteRawFileText(AdoptScratch + '/source', 'not a directory');
  WriteRawFileText(AdoptScratch + '/.gitignore', '# unchanged');
  ManifestBefore := ReadRawFileText(AdoptScratch + '/lwpt.toml');
  GitignoreBefore := ReadRawFileText(AdoptScratch + '/.gitignore');

  R := RunLwpt(['init', '--adopt'], AdoptScratch);
  Output := R.Stdout + R.Stderr;
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('is a file, not a directory', Output) > 0).ToBe(True);
  Expect<string>(ReadRawFileText(AdoptScratch + '/lwpt.toml'))
    .ToBe(ManifestBefore);
  Expect<string>(ReadRawFileText(AdoptScratch + '/.gitignore'))
    .ToBe(GitignoreBefore);
end;

procedure TInitCommand.TestAdoptRejectsMissingExternalUnitDirectory;
var
  AdoptScratch, ExternalDir, Output: string;
  R: TLwptResult;
begin
  AdoptScratch := ExtractFileDir(FScratch) + '/adopt-external-unit';
  ExternalDir := ExtractFileDir(AdoptScratch) + '/outside-source';
  RecursiveDelete(AdoptScratch);
  RecursiveDelete(ExternalDir);
  ForceDirectories(AdoptScratch);
  WriteRawFileText(AdoptScratch + '/lwpt.toml',
    '[package]'#10 +
    'name = "adopt-external-unit"'#10 +
    'units = ["../outside-source"]'#10);

  R := RunLwpt(['init', '--adopt'], AdoptScratch);
  Output := R.Stdout + R.Stderr;
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('refusing to create [package].units path',
    Output) > 0).ToBe(True);
  Expect<Boolean>(DirectoryExists(ExternalDir)).ToBe(False);
  Expect<Boolean>(FileExists(AdoptScratch + '/.gitignore')).ToBe(False);
end;

procedure TInitCommand.TestAdoptRejectsSymlinkedUnitParent;
{$IFDEF UNIX}
var
  AdoptScratch, ExternalDir, Output: string;
  R: TLwptResult;
begin
  AdoptScratch := ExtractFileDir(FScratch) + '/adopt-linked-unit';
  ExternalDir := ExtractFileDir(AdoptScratch) + '/linked-unit-target';
  RecursiveDelete(AdoptScratch);
  RecursiveDelete(ExternalDir);
  ForceDirectories(AdoptScratch);
  ForceDirectories(ExternalDir);
  WriteRawFileText(AdoptScratch + '/lwpt.toml',
    '[package]'#10 +
    'name = "adopt-linked-unit"'#10 +
    'units = ["linked-parent/new-dir"]'#10);
  if FpSymlink(PAnsiChar('../linked-unit-target'),
    PAnsiChar(AdoptScratch + '/linked-parent')) <> 0 then
    raise Exception.Create('fixture: FpSymlink failed for unit parent');

  R := RunLwpt(['init', '--adopt'], AdoptScratch);
  Output := R.Stdout + R.Stderr;
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('through symlink or junction', Output) > 0).ToBe(True);
  Expect<Boolean>(DirectoryExists(ExternalDir + '/new-dir')).ToBe(False);
  Expect<Boolean>(FileExists(AdoptScratch + '/.gitignore')).ToBe(False);
end;
{$ELSE}
begin
end;
{$ENDIF}

procedure TInitCommand.TestAdoptRejectsSymlinkedGitignore;
{$IFDEF UNIX}
var
  AdoptScratch, ExternalFile, ExternalBefore, Output: string;
  R: TLwptResult;
begin
  AdoptScratch := ExtractFileDir(FScratch) + '/adopt-linked-gitignore';
  ExternalFile := ExtractFileDir(AdoptScratch) + '/outside.gitignore';
  RecursiveDelete(AdoptScratch);
  ForceDirectories(AdoptScratch);
  WriteRawFileText(AdoptScratch + '/lwpt.toml',
    '[package]'#10 +
    'name = "adopt-linked-gitignore"'#10 +
    'units = []'#10);
  ExternalBefore := '# external content';
  WriteRawFileText(ExternalFile, ExternalBefore);
  if FpSymlink(PAnsiChar('../outside.gitignore'),
    PAnsiChar(AdoptScratch + '/.gitignore')) <> 0 then
    raise Exception.Create('fixture: FpSymlink failed for .gitignore');

  R := RunLwpt(['init', '--adopt'], AdoptScratch);
  Output := R.Stdout + R.Stderr;
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('through symlink or junction', Output) > 0).ToBe(True);
  Expect<string>(ReadRawFileText(ExternalFile)).ToBe(ExternalBefore);
end;
{$ELSE}
begin
end;
{$ENDIF}

procedure TInitCommand.SetupTests;
begin
  Test('lwpt init --yes creates lwpt.toml + entry .pas + .gitignore',
    TestInitYesCreatesManifestEntryAndGitignore);
  Test('lwpt init --yes does NOT create lwpt.lock (install does)',
    TestInitYesDoesNotCreateLockfile);
  Test('scaffolded manifest round-trips through `lwpt install`',
    TestInitYesScaffoldedManifestParses);
  Test('scaffolded entry .pas is valid Pascal (program + WriteLn + delphi mode)',
    TestInitYesScaffoldedEntryIsValidPascal);
  Test('leading-digit entry name is sanitised into a valid Pascal program id',
    TestInitYesLeadingDigitEntryIsValidPascal);
  Test('.gitignore contains the LWPT-internal paths + the build dir',
    TestInitYesGitignoreHasLwptAndBuildEntries);
  Test('manifest reflects scratch basename + [build] for the entry',
    TestInitYesPackageNameIsScratchBasename);
  Test('`lwpt build` after init produces an executable at <BuildDir>/<EntryName>',
    TestInitYesEntryRunsAfterInstallAndBuild);
  Test('re-running init without --force is rejected with a clear error',
    TestSecondInitWithoutForceRejects);
  Test('re-running with --force overwrites the existing manifest',
    TestSecondInitWithForceOverwrites);
  Test('init protects an existing program and ignore rules unless forced',
    TestExistingProgram);
  Test('init --from rejects conflicting options and unsafe sources before writing',
    TestFromRejectsUnsafeSources);
  Test('init --from preserves source bytes and works with offline adoption',
    TestFromPreservesState);
  Test('init preflights the source directory, program and ignore file',
    TestScaffoldConflicts);
  Test('existing .gitignore entries are not duplicated on re-init',
    TestExistingGitignoreIsNotDuplicated);
  Test('init --adopt preserves the manifest and adds missing scaffold',
    TestAdoptPreservesManifestAndAddsMissingScaffold);
  Test('init --adopt uses declared project-local build output directories',
    TestAdoptUsesDeclaredBuildOutputDirectories);
  Test('init --adopt is idempotent and reports found scaffold',
    TestAdoptIsIdempotentAndReportsFoundScaffold);
  Test('init --adopt rejects --force before writing',
    TestAdoptRejectsForceWithoutWriting);
  Test('init --adopt requires an existing manifest',
    TestAdoptRequiresExistingManifest);
  Test('init --adopt rejects an invalid manifest without writing',
    TestAdoptRejectsInvalidManifestWithoutWriting);
  Test('init --adopt rejects a unit-file conflict without writing',
    TestAdoptRejectsUnitFileConflictWithoutWriting);
  Test('init --adopt refuses to create a missing external unit directory',
    TestAdoptRejectsMissingExternalUnitDirectory);
  Test('init refuses to follow links even with --force',
    TestLinkedScaffold);
  Test('hard links block writes and roll back new scaffold files',
    TestHardLinkRollback);
  Test('rollback preserves a replacement at the reserved path',
    TestReplacementDuringRollback);
  Test('a late failure restores overwritten contents and appended rules',
    TestContentRollback);
  Test('in-place edits survive conflicting writes and rollback', TestInterveningEdit);
  Test('adoption cannot create installed module or archive paths',
    TestProtectedUnitDirectories);
  Test('ignore appends keep leading spaces and complete a final CR',
    TestIgnoreLineBoundaries);
  Test('a complete ignore file can remain read-only', TestReadOnlyIgnore);
  {$IFDEF UNIX}
  Test('init --adopt refuses a symlinked units-directory parent',
    TestAdoptRejectsSymlinkedUnitParent);
  Test('init --adopt refuses a symlinked .gitignore',
    TestAdoptRejectsSymlinkedGitignore);
  {$ELSE}
  Skip('init --adopt refuses a symlinked units-directory parent',
    TestAdoptRejectsSymlinkedUnitParent,
    'symlink fixture requires a Unix host');
  Skip('init --adopt refuses a symlinked .gitignore',
    TestAdoptRejectsSymlinkedGitignore,
    'symlink fixture requires a Unix host');
  {$ENDIF}
end;

begin
  TestRunnerProgram.AddSuite(TInitCommand.Create(
    'lwpt init (ADR-0010)'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

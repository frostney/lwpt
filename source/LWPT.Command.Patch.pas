{ Capture consumer edits from a private copy. The public modules tree is
  read-only here. The install transaction publishes the complete change. }
unit LWPT.Command.Patch;

{$I Shared.inc}
{$J-}
{$modeswitch nestedcomments+}

interface

procedure CmdPatch(const AManifestPath, AName: string; const ACommit: Boolean);

implementation

uses
  Classes,
  SysUtils,

  LWPT.BuildSession,
  LWPT.Command.Common,
  LWPT.Core,
  LWPT.DependencyPatch,
  LWPT.Install,
  LWPT.InstallLock,
  LWPT.Manifest,
  LWPT.ManifestEdit;

function Installed(const AResult: TInstallTransactionResult;
  const AName: string): TResolved;
var
  I: Integer;
begin
  for I := 0 to High(AResult.Resolved) do
    if AResult.Resolved[I].Name = AName then Exit(AResult.Resolved[I]);
  raise EManifestError.Create('dependency is not installed: ' + AName);
end;

procedure StartEdit(const AModule: TResolved; const ADir, ATmp, ABase: string);
var
  Scratch, Files: string;
begin
  if LongPathDirectoryExists(ADir) or LongPathFileExists(ADir) then
    raise EManifestError.CreateFmt('edit already exists at "%s". Commit it with `%s patch %s --commit` '
      + 'or move it aside first', [ADir, PROGRAM_NAME, AModule.Name]);
  Scratch := MakeSiblingTmpPath(ADir, 'patch-start');
  try
    Files := Scratch + '/files';
    if not LongPathForceDirectories(Files) then
      raise EManifestError.Create('cannot create patch scratch directory');
    CopyDirTree(AModule.UnitDir, Files);
    if HashTree(Files) <> AModule.Hash then
      raise EVerifyError.Create('installed files changed while starting the patch');
    AtomicWriteBytes(Scratch + '/base', ATmp, PatchBytes(ABase));
    {$IFDEF INSTALL_TESTING}
    if TestSeamValue('SAVE_BEFORE_EDIT_CREATE') = '1' then
    begin
      LongPathForceDirectories(ADir);
      AtomicWriteBytes(ADir + '/saved', ATmp, TBytes.Create(67));
    end;
    {$ENDIF}
    if not AtomicCreatePath(Scratch, ADir) then
      raise EManifestError.Create('cannot publish patch edit directory');
  finally
    if LongPathDirectoryExists(Scratch) then WipeDir(Scratch);
  end;
  WriteLn('Edit ', ADir, '/files');
  WriteLn('Then run `', PROGRAM_NAME, ' patch ', AModule.Name, ' --commit`.');
end;

procedure PlanEdit(const AModule: TResolved; const ADir, ATmp, ABase: string;
  const AContext: TManifestContext; const AIndex: Integer;
  var AMutation: TLWPTManifestMutation);
var
  Scratch, Files, Path, Original, Previous: string;
  Dep: TDependency;
  I: Integer;
begin
  Files := ADir + '/files';
  if not LongPathDirectoryExists(Files) or IsDirSymlinkOrJunction(Files)
     or not LongPathFileExists(ADir + '/base') then
    raise EManifestError.CreateFmt('start an edit with `%s patch %s` first',
      [PROGRAM_NAME, AModule.Name]);
  if SHA256File(ADir + '/base') <> SHA256Hex(PatchBytes(ABase)) then
    raise EManifestError.Create('dependency or manifest changed since the edit. '
      + 'Move the edit aside and start again from the installed files.');
  Dep := AContext.Manifest.Deps[AIndex];
  AMutation.PatchFile := Dep.PatchFile;
  if AMutation.PatchFile = '' then
    AMutation.PatchFile := 'patches/' + Dep.Name + '.patch';
  Path := PatchFilePath(AContext.ProjectRoot, AMutation.PatchFile);
  RequirePatchStorage(AContext.ProjectRoot, AContext.Manifest, Path);
  for I := 0 to High(AContext.Manifest.Deps) do
    if (I <> AIndex) and SameText(AContext.Manifest.Deps[I].PatchFile, AMutation.PatchFile) then
      raise EManifestError.Create('another dependency already uses ' + AMutation.PatchFile);
  if LongPathFileExists(Path) then
  begin
    if Dep.PatchFile <> AMutation.PatchFile then
      raise EManifestError.Create('refusing to replace an unrelated file: ' + AMutation.PatchFile);
    AMutation.PriorPatchHash := SHA256File(Path);
  end;
  PreparePatch(AContext.ProjectRoot, AContext.Manifest, Dep);
  if Dep.PatchHash <> AModule.PatchHash then
    raise EConcurrencyError.Create('patch changed during capture');
  Scratch := MakeTmpPath(ATmp, 'patch-capture');
  Original := Scratch + '/t';
  try
    { A relocated hunk need not be uniquely reversible. Start with the
      verified filtered archive or local source, just as install does. }
    StageUnpatchedDependency(AContext, Dep, Scratch);
    Previous := Original;
    if Dep.PatchFile <> '' then
    begin
      Previous := Scratch + '/previous';
      CopyDirTree(Original, Previous);
      ApplyDependencyPatch(Previous, Scratch, Dep);
    end;
    if HashTree(Previous) <> AModule.Hash then
      raise EConcurrencyError.Create('source files changed during capture');
    AMutation.PatchText := CapturePatch(Original, Files);
    if AMutation.PatchText = '' then
      raise EManifestError.Create('no changes from upstream. To drop an existing patch, '
        + 'remove its patch field and run `' + PROGRAM_NAME + ' install`.');
    if Dep.PatchText = AMutation.PatchText then
      raise EManifestError.Create('no changes to the existing patch');
    Dep.PatchFile := AMutation.PatchFile;
    Dep.PatchText := AMutation.PatchText;
    ApplyDependencyPatch(Original, Scratch, Dep);
    AMutation.EditedTreeHash := HashTree(Files);
    if HashTree(Original) <> AMutation.EditedTreeHash then
      raise EVerifyError.Create('captured diff did not reproduce the editable files. Retry the edit.');
  finally
    if LongPathDirectoryExists(Scratch) then WipeDir(Scratch);
  end;
end;

{ A new commit can reuse the same private copy. A stale or moved copy
  cannot invalidate the already committed install. }
procedure RefreshEdit(const ARoot, AMarker, ATmp, ABase, ANewBase: string);
var
  Path, Staged: string;
  Changed: Boolean;
begin
  try
    Path := PatchFilePath(ARoot, AMarker);
    Staged := MakeTmpPath(ATmp, 'patch-base');
    try
      AtomicWriteBytes(Staged, ATmp, PatchBytes(ANewBase));
      if not AtomicMoveFileIfUnchanged(Staged, Path, SHA256Hex(PatchBytes(ABase)), Changed) then
        raise EConcurrencyError.Create('the edit marker changed');
    finally
      if LongPathFileExists(Staged) then LongPathDeleteFile(Staged);
    end;
  except
    on E: Exception do
      WriteLn(StdErr, 'warning: could not refresh the edit. Move it aside before starting again. ',
        E.Message);
  end;
end;

procedure CmdPatch(const AManifestPath, AName: string; const ACommit: Boolean);
var
  Ctx: TManifestContext;
  Mutation: TLWPTManifestMutation;
  Lines: TStringList;
  I: Integer;
  Base, Dir, Tmp, Marker: string;
  Lock: TLWPTInstallLock;
  Item: TResolved;
  After: TInstallTransactionResult;

  procedure DisallowOverlap(const AStorage: string);
  var
    Path: string;
  begin
    if AStorage = '' then Exit;
    Path := ResolveStoragePath(Ctx.ProjectRoot, AStorage);
    if PathContains(Path, Dir) or PathContains(Dir, Path) then
      raise EManifestError.Create('patch edits cannot overlap toolkit storage: ' + Path);
  end;

begin
  Ctx := LoadMutationContext(AManifestPath, Mutation);
  I := DirectDependencyIndex(Ctx.Manifest, AName);
  if I < 0 then
  begin
    RequireNotWorkspacePackage(Ctx.Manifest, AName);
    raise EManifestError.CreateFmt('expected a direct dependency, got "%s"', [AName]);
  end;
  RequirePatchableSource(Ctx, Ctx.Manifest.Deps[I]);
  Marker := PATCH_EDITS_DIR + '/' + Ctx.Manifest.Deps[I].Name + '/base';
  Dir := ExtractFileDir(PatchFilePath(Ctx.ProjectRoot, Marker));
  Tmp := ResolveStoragePath(Ctx.ProjectRoot, ResolveTmpDir(Ctx.Manifest));
  DisallowOverlap(Tmp);
  DisallowOverlap(ResolveModulesDir(Ctx.Manifest));
  DisallowOverlap(ResolveArchivesDir(Ctx.Manifest));
  DisallowOverlap(BuildSessionsProjectRoot(Ctx.ProjectRoot,
    ResolveBuildSessionsRoot(Ctx.ProjectRoot, ResolveSessionsDir(Ctx.Manifest), Ctx.ProjectRoot)));
  DisallowOverlap(ResolveCfgFile(Ctx.Manifest));
  Item := Installed(RunInstallTransaction(Ctx, itmFrozenVerify), Ctx.Manifest.Deps[I].Name);
  Base := Mutation.ManifestHash + #10 + Mutation.LockHash + #10 + Item.Hash + #10;
  Lock := TLWPTInstallLock.Create(ResolveStoragePath(Ctx.ProjectRoot, INSTALL_LOCK),
    INSTALL_LOCK_HOLDER_INSTALL);
  try
    if not ACommit then
    begin
      StartEdit(Item, Dir, Tmp, Base);
      Exit;
    end;
    PlanEdit(Item, Dir, Tmp, Base, Ctx, I, Mutation);
  finally
    Lock.Free;
  end;
  Lines := TStringList.Create;
  try
    SetManifestLines(Mutation.Content, Lines);
    if not SetDependencyPatch(Lines, Ctx.Manifest.Deps[I], Mutation.PatchFile) then
      raise EManifestError.Create('patch requires an editable dependency line in ' + MANIFEST_FILE);
    Ctx.Manifest.Deps[I].PatchFile := Mutation.PatchFile;
    CheckManifestEdit(Ctx, Lines);
    RunHooks('preinstall', Ctx.Manifest.PreInstall, Ctx.ProjectRoot, ResolveTmpDir(Ctx.Manifest));
    After := RunManifestMutationTransaction(Ctx, Mutation, Lines);
    Item := Installed(After, Item.Name);
    if Item.PatchHash = '' then
      raise EVerifyError.Create('installed dependency is missing its patch identity');
    RefreshEdit(Ctx.ProjectRoot, Marker, Tmp, Base, After.PatchEditBase + Item.Hash + #10);
    RunHooks('postinstall', Ctx.Manifest.PostInstall, Ctx.ProjectRoot, ResolveTmpDir(Ctx.Manifest));
    WriteLn('Applied ', Mutation.PatchFile, ' to ', Item.Name, '.');
    { Never remove the user's edits. An editor can save again during
      install and untracked files may not belong to the captured tree. }
    WriteLn('Commit the patch, ', MANIFEST_FILE, ', changed modules and archives. Also ',
      UpgradeCommitAdvice(ResolveCfgFile(Ctx.Manifest)), '.');
    WriteLn('Editable copy retained at ', Dir, '. You can edit and commit it again.');
  finally
    Lines.Free;
  end;
end;

end.

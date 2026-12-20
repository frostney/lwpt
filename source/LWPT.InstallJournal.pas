{ LWPT.InstallJournal — crash recovery for one install transaction at a
  time. The caller owns the project lock and supplies the lockfile reader. }
unit LWPT.InstallJournal;

{$I Shared.inc}
{$J-}

interface

uses
  LWPT.Manifest;

type
  TCheckSavedLock = procedure(const APath: string);

procedure AppendRollbackFailure(var AFailures: string;
  const AMessage: string);
function TryRollbackRestore(const ABackupPath, ADestination,
  AFailureMessage: string; var AFailures: string): Boolean;
procedure WriteTransactionState(const ARollbackRoot, AState: string);
procedure MarkTransactionCommitted(const ARollbackRoot: string);
function RollbackRootHasMarkers(const ARollbackRoot: string): Boolean;
procedure RecoverInstallJournal(const AContext: TManifestContext;
  const ACheckLock: TCheckSavedLock);

implementation

uses
  Classes,
  SysUtils,

  LWPT.Core,
  LWPT.DependencyPatch,
  LWPT.Registry.Consumer;

procedure AppendRollbackFailure(var AFailures: string;
  const AMessage: string);
begin
  if AMessage = '' then Exit;
  if AFailures <> '' then AFailures := AFailures + LineEnding;
  AFailures := AFailures + AMessage;
end;

function TryRollbackRestore(const ABackupPath, ADestination,
  AFailureMessage: string; var AFailures: string): Boolean;
begin
  Result := False;
  try
    Result := AtomicRestorePath(ABackupPath, ADestination);
    if not Result then AppendRollbackFailure(AFailures, AFailureMessage);
  except
    on E: Exception do
      AppendRollbackFailure(AFailures,
        AFailureMessage + ': ' + E.Message);
  end;
end;

procedure WriteTransactionState(const ARollbackRoot, AState: string);
var Lines: TStringList;
begin
  LongPathForceDirectories(ARollbackRoot);
  Lines := TStringList.Create;
  try
    Lines.Add(AState);
    AtomicWriteText(ARollbackRoot + '/transaction.state',
      ARollbackRoot, Lines);
  finally
    Lines.Free;
  end;
end;

procedure MarkTransactionCommitted(const ARollbackRoot: string);
var Lines: TStringList;
begin
  Lines := TStringList.Create;
  try
    Lines.Add('committed');
    AtomicWriteText(ARollbackRoot + '/transaction.committed',
      ARollbackRoot, Lines);
  finally
    Lines.Free;
  end;
end;

function RollbackRootHasMarkers(const ARollbackRoot: string): Boolean;
begin
  Result := Length(ListDirectoryEntries(ARollbackRoot, '*' + RollbackMarkerSuffix,
    faAnyFile)) > 0;
end;

{ Patches can be published before the manifest that declares them. Use
  the same default for a first patch as the command does. }
function IsRecoveryPatch(const AContext: TManifestContext;
  const ADestination: string): Boolean;
var i: Integer; Patch: string;
begin
  for i := 0 to High(AContext.Manifest.Deps) do
  begin
    Patch := ProjectPatchFile(AContext.Manifest.Deps[i]);
    if not SameFileName(ResolveStoragePath(AContext.ProjectRoot, Patch),
      ADestination) then Continue;
    if not SameFileName(PatchFilePath(AContext.ProjectRoot, Patch), ADestination) then Exit(False);
    RequirePatchStorage(AContext.ProjectRoot, AContext.Manifest, ADestination);
    Exit(True);
  end;
  Result := False;
end;

{ Inspect the whole set before changing anything. Valid bytes alone do
  not establish that a saved lock is supported, or that the destination
  belongs to this checkout. }
function CheckRecoveryEntry(const AContext: TManifestContext;
  const ABackupPath: string; const ACheckLock: TCheckSavedLock): string;
var Destination, Root, Parent, Name: string; Authored: Boolean;
begin
  Result := AtomicRetainedDestination(ABackupPath, Authored);
  if Result = '' then
    raise EExtractError.Create('invalid rollback metadata or retained copy');
  { Restore uses the recorded name. It must be exactly the absolute
    path we validate, with no relative components left to interpret. }
  Destination := ExpandFileName(Result);
  if Destination <> Result then
    raise EExtractError.Create('invalid rollback destination: ' + Result);
  Root := AContext.ProjectRoot;
  if SameFileName(Destination, ExcludeTrailingPathDelimiter(Root)) then
    raise EExtractError.Create('rollback destination is the project root');
  if Authored then
  begin
    if SameFileName(Destination, ExpandFileName(AContext.Path))
      or IsRecoveryPatch(AContext, Destination) then Exit;
  end
  else if SameFileName(Destination, ResolveStoragePath(Root, LWPT.Core.LOCKFILE)) then
  begin
    { The first install retains absence instead of a file. }
    if IsDirSymlinkOrJunction(ABackupPath) or LongPathDirectoryExists(ABackupPath) then
      raise ELockfileError.Create('expected a regular saved lockfile');
    if LongPathFileExists(ABackupPath) then ACheckLock(ABackupPath);
    Exit;
  end
  else
  begin
    if SameFileName(Destination, ResolveStoragePath(Root, ResolveCfgFile(AContext.Manifest))) then Exit;
    { All module, archive, orphan and registry-proof publications are
      direct children of the configured stores, including external ones. }
    Parent := ExtractFileDir(Destination);
    Name := ExtractFileName(Destination);
    if (Name <> '') and SameFileName(Parent, ExcludeTrailingPathDelimiter(
      ResolveStoragePath(Root, ResolveModulesDir(AContext.Manifest)))) then Exit;
    if SameFileName(Parent, ExcludeTrailingPathDelimiter(
      ResolveStoragePath(Root, ResolveArchivesDir(AContext.Manifest))))
      and ((Name = REGISTRY_PROOFS_DIR) or Name.EndsWith(DEPENDENCY_ARCHIVE_SUFFIX)) then Exit;
  end;
  raise EExtractError.Create('rollback destination is outside this project''s install outputs: ' + Result);
end;

function RecoverRollbackRoot(const AContext: TManifestContext;
  const ARollbackRoot: string; const ACheckLock: TCheckSavedLock): string;
var
  Entries: TLWPTDirectoryEntries;
  Destinations: LWPT.Core.TStringArray;
  EntryIndex, MarkerIndex: Integer;
  Markers: TStringList;
begin
  Result := '';
  if LongPathFileExists(ARollbackRoot + '/transaction.committed') then
  begin
    WipeDir(ARollbackRoot);
    Exit;
  end;
  Markers := TStringList.Create;
  try
    Markers.Sorted := True;
    Entries := ListDirectoryEntries(ARollbackRoot, '*' + RollbackMarkerSuffix, faAnyFile);
    for EntryIndex := 0 to High(Entries) do
      Markers.Add(ARollbackRoot + '/' + Copy(Entries[EntryIndex].Name, 1,
        Length(Entries[EntryIndex].Name) - Length(RollbackMarkerSuffix)));
    SetLength(Destinations, Markers.Count);
    for MarkerIndex := 0 to Markers.Count - 1 do
      try
        Destinations[MarkerIndex] := CheckRecoveryEntry(AContext,
          Markers[MarkerIndex], ACheckLock);
      except
        on E: Exception do
          AppendRollbackFailure(Result,
            'failed to inspect rollback entry "' + Markers[MarkerIndex]
            + '": ' + E.Message);
      end;
    if Result <> '' then Exit;
    for MarkerIndex := 0 to Markers.Count - 1 do
      TryRollbackRestore(Markers[MarkerIndex], Destinations[MarkerIndex],
        'failed to recover "' + Destinations[MarkerIndex] + '" from '
        + Markers[MarkerIndex], Result);
  finally
    Markers.Free;
  end;
  if Result = '' then WipeDir(ARollbackRoot);
end;

procedure RecoverInstallJournal(const AContext: TManifestContext;
  const ACheckLock: TCheckSavedLock);
var
  Entries: TLWPTDirectoryEntries;
  i: Integer;
  TmpRoot, Candidate, Failures, Problems: string;
begin
  TmpRoot := ResolveStoragePath(AContext.ProjectRoot, ResolveTmpDir(AContext.Manifest));
  if not LongPathDirectoryExists(TmpRoot) then Exit;
  Problems := '';
  Entries := ListDirectoryEntries(TmpRoot, '*', faAnyFile);
  for i := 0 to High(Entries) do
  begin
    if (Entries[i].Attr and faDirectory) = 0 then Continue;
    Candidate := IncludeTrailingPathDelimiter(TmpRoot) + Entries[i].Name;
    if not LongPathFileExists(Candidate + '/transaction.state') then Continue;
    Failures := RecoverRollbackRoot(AContext, Candidate, ACheckLock);
    if Failures <> '' then
      AppendRollbackFailure(Problems, Failures);
  end;
  if Problems <> '' then
    raise EExtractError.Create('could not recover interrupted install:'
      + LineEnding + Problems + LineEnding
      + 'Preserve the checkout and transaction files. Restore a complete '
      + 'checkout separately and verify it with "' + PROGRAM_NAME + ' install --frozen".');
end;

end.

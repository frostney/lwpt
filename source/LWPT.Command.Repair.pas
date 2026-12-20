{ LWPT.Command.Repair — repair subcommand entrypoint. }
unit LWPT.Command.Repair;

{$I Shared.inc}
{$J-}
{$modeswitch nestedcomments+}

interface

procedure CmdRepair(const AManifestPath: string);

implementation

uses
  Classes,
  SysUtils,

  LWPT.BuildSession,
  LWPT.CacheLifecycle,
  LWPT.CacheTrust,
  LWPT.Core,
  LWPT.DependencyPatch,
  LWPT.Install,
  LWPT.InstallLock,
  LWPT.Manifest,
  LWPT.ObjectStore,
  LWPT.Registry.Consumer,
  LWPT.Registry.ConsumerStore,
  LWPT.WorkerBudget;

function LooksLikeAbsolutePath(const APath: string): Boolean;
begin
  Result := (APath <> '') and ((APath[1] = '/') or (APath[1] = '\'));
  if Result then Exit;
  Result := (Length(APath) >= 2)
        and (APath[1] in ['a'..'z', 'A'..'Z'])
        and (APath[2] = ':');
end;

function ResolveRepairPath(const AProjectRoot, APath: string): string;
begin
  if APath = '' then Exit('');
  if LooksLikeAbsolutePath(APath) then
    Exit(ExpandFileName(APath));
  Result := ExpandFileName(IncludeTrailingPathDelimiter(AProjectRoot) + APath);
end;

{ AtomicReplaceExecutable retires an old executable image it cannot delete
  because a process still runs it (Windows self-hosted rebuilds). Sweep each
  declared build output directory once; images still in use stay. A
  directory outside the project or reached through a link is reported and
  never swept. }
procedure RemoveRetiredBuildOutputs(const ACtx: TManifestContext;
  out ARemoved, ARetained: Integer);
var
  Directories: TStringList;
  OutputPath: string;
  Retained, i: Integer;
begin
  ARemoved := 0;
  ARetained := 0;
  Directories := TStringList.Create;
  try
    Directories.Sorted := True;
    Directories.Duplicates := dupIgnore;
    for i := 0 to High(ACtx.Manifest.BuildEntries) do
    begin
      OutputPath := DeclaredOutputBase(ACtx.Manifest.BuildEntries[i]);
      if OutputPath = '' then Continue;
      Directories.Add(ExtractFileDir(
        ResolveRepairPath(ACtx.ProjectRoot, OutputPath)));
    end;
    for i := 0 to Directories.Count - 1 do
    begin
      if not LongPathDirectoryExists(Directories[i]) then Continue;
      if not RetiredExecutableSweepAllowed(ACtx.ProjectRoot,
        Directories[i]) then
      begin
        WriteLn('repair: skipped retired-image sweep of ', Directories[i],
          ' (outside the project or reached through a link)');
        Continue;
      end;
      Inc(ARemoved, RemoveRetiredExecutables(ACtx.ProjectRoot,
        Directories[i], Retained));
      Inc(ARetained, Retained);
    end;
  finally
    Directories.Free;
  end;
end;

{ The only reader that accepts a schema-v3 lock (ADR-0052): after the
  project's other recovery steps, it upgrades the lock to v4 without network access and
  without moving versions, re-deriving each module from its archive, proof,
  or source through the install transaction. A v4 lock, or none, is left
  alone. Returns True when it upgraded. }
function UpgradeLegacyLockfile(const ACtx: TManifestContext): Boolean;
var LockfilePath: string; SchemaVersion, Removed, LeasesReclaimed: Integer;

  function Plural(ACount: Integer): string;
  begin
    if ACount = 1 then Result := 'y' else Result := 'ies';
  end;

begin
  Result := False;
  LockfilePath := ResolveRepairPath(ACtx.ProjectRoot, LOCKFILE);
  SchemaVersion := ReadLockfileSchemaVersion(LockfilePath);
  if SchemaVersion = 0 then
    WriteLn('repair: no ', LOCKFILE, ' to upgrade')
  else if SchemaVersion = LOCKFILE_SCHEMA_VERSION then
    WriteLn('repair: ', LOCKFILE, ' is schema v', LOCKFILE_SCHEMA_VERSION,
      '; no upgrade needed')
  else if SchemaVersion = LOCKFILE_SCHEMA_V3 then
  begin
    WriteLn('repair: upgrading ', LOCKFILE, ' from schema v',
      LOCKFILE_SCHEMA_V3, ' to v', LOCKFILE_SCHEMA_VERSION,
      ' without network access or version changes');
    { The upgrade reads the per-user archive store before the shared-cache
      step below: give it the same link safety that step gives. }
    try
      Removed := RemoveDependencyArchiveLinks(ResolveCacheRoot,
        LeasesReclaimed);
      if (Removed > 0) or (LeasesReclaimed > 0) then
        WriteLn('repair: reclaimed ', LeasesReclaimed, ' abandoned ',
          'producer lease(s) and removed ', Removed, ' linked or malformed ',
          'per-user archive-store entr', Plural(Removed),
          ' before the upgrade');
    except
      { The upgrade's install then finds the archive store unavailable
        too, and re-derives every module from the project's own state. }
      on E: ELWPTCacheTrustError do
        WriteLn(ErrOutput, 'warning: ', E.Message,
          '; leaving it unchanged');
    end;
    RunInstallTransaction(ACtx, itmSchemaUpgrade);
    Result := True;
  end
  else
    WriteLn('repair: ', LOCKFILE, ' is not a schema-v', LOCKFILE_SCHEMA_V3,
      ' lockfile; left unchanged');
end;

{ Reports the per-user registry document store (ADR-0051). Repair removes
  nothing there: installs enforce the budget, and no command removes state
  files. }
procedure ReportRegistryDocumentStore;
var Root: string; Report: TLWPTRegistryStoreReport;
begin
  Root := RegistryStateRoot;
  if not DirectoryExists(RegistryStateDocumentsDirectory(Root)) then
  begin
    WriteLn('repair: no per-user registry document store at ', Root);
    Exit;
  end;
  Report := InspectRegistryStateStoreAt(Root);
  WriteLn('repair: per-user registry document store ', Root, ' holds ',
    Report.Documents, ' document(s), ', Report.DocumentBytes, ' byte(s), for ',
    Report.StateFiles, ' origin state file(s)');
  if Report.Analyzed then
    WriteLn('repair: ', Report.LiveDocuments, ' live document(s) (',
      Report.LiveBytes, ' byte(s)) in accepted histories; ',
      Report.EvictableDocuments, ' evictable (', Report.EvictableBytes,
      ' byte(s)) under a budget of ', Report.BudgetBytes, ' byte(s) (',
      REGISTRY_STATE_MAX_BYTES_ENV, ')')
  else
    WriteLn('repair: nothing in the registry document store is evictable: ',
      Report.Incomplete);
  { Documents an install could not remove, for example while another
    process held them open, show up here as bytes over the budget. }
  if Report.Analyzed and (Report.EvictableBytes > Report.BudgetBytes) then
    WriteLn('repair: ', Report.EvictableBytes - Report.BudgetBytes,
      ' evictable byte(s) exceed the budget; the next online install evicts ',
      'them unless another process holds them open');
  if Report.IgnoredEntries > 0 then
    WriteLn('repair: ignored ', Report.IgnoredEntries, ' foreign entry(ies) in ',
      'the registry document store');
  WriteLn('repair: removed nothing from per-user registry state; installs ',
    'evict least-recently-used documents beyond the budget and never remove ',
    'state files');
end;

procedure CmdRepair(const AManifestPath: string);
var
  Ctx : TManifestContext;
  TmpRoot, LockPath : string;
  InstallLock: TLWPTInstallLock;
  Upgraded: Boolean;
  SessionsRemoved, SessionsRetained: Integer;
  TmpRootCleaned: Boolean;
  WorkerLines : TStringList;
  WorkerSnapshot : TLWPTWorkerBudgetSnapshot;
  CacheReport: TLWPTCacheRepairReport;
  CacheRepaired: Boolean;
  CacheSummary: string;
  Reclaimed, i : Integer;
  RetiredRemoved, RetiredInUse : Integer;
begin
  Ctx := LoadManifestContext(AManifestPath);
  RequirePatchLayout(Ctx.ProjectRoot, Ctx.Manifest);
  TmpRoot := ResolveStoragePath(Ctx.ProjectRoot, ResolveTmpDir(Ctx.Manifest));
  LockPath := ResolveRepairPath(Ctx.ProjectRoot, INSTALL_LOCK);

  { Install recovery and the tmp sweep write install-owned state, so they
    run under the install lock. A lock whose owner is not provably dead
    fails here, before anything changes; a dead owner's lock is taken
    over. }
  InstallLock := TLWPTInstallLock.CreateReclaiming(LockPath,
    INSTALL_LOCK_HOLDER_REPAIR);
  try
    if InstallLock.Reclaimed then
      WriteLn('repair: reclaimed ', LockPath, '; its owner (PID ',
        InstallLock.ReclaimedPID, ') has exited')
    else
      WriteLn('repair: no install lock to reclaim');

    { A crashed writer may have a validated pre-transaction snapshot below
      tmp. Restore it before the ordinary residue sweep can delete it. }
    RecoverInterruptedInstall(Ctx);
    RepairBuildSessions(Ctx.ProjectRoot, TmpRoot, SessionsRemoved,
      SessionsRetained, TmpRootCleaned);
  finally
    { Released before the schema upgrade below, whose install transaction
      takes the lock itself. }
    InstallLock.Free;
  end;
  if TmpRootCleaned then
  begin
    WriteLn('repair: recovered interrupted publication and cleaned ',
      TmpRoot, '/');
  end
  else
    WriteLn('repair: no ', TmpRoot, '/ to clean');

  WriteLn('repair: removed ', SessionsRemoved, ' abandoned build session(s), ',
    SessionsRetained, ' live session(s) retained');

  RemoveRetiredBuildOutputs(Ctx, RetiredRemoved, RetiredInUse);
  WriteLn('repair: removed ', RetiredRemoved, ' retired executable image(s), ',
    RetiredInUse, ' still in use');

  { The project's own recovery ends with the lock upgrade, before the
    per-user steps below: re-verifying a large shared cache can take
    minutes, and a manifest or archive the upgrade needs restored must be
    reported without that wait. The upgrade's install transaction needs no
    per-user recovery first, as no install does: a cache read verifies the
    object it returns, and its guard is a kernel lock, which a dead owner
    no longer holds. }
  Upgraded := UpgradeLegacyLockfile(Ctx);

  Reclaimed := RepairWorkerBudget;
  WorkerSnapshot := GetWorkerBudgetSnapshot;
  WorkerLines := TStringList.Create;
  try
    AppendWorkerBudgetDiagnostics(WorkerLines, WorkerSnapshot);
    WriteLn('repair: reclaimed ', Reclaimed,
      ' abandoned worker invocation(s)');
    for i := 0 to WorkerLines.Count - 1 do
      WriteLn(WorkerLines[i]);
  finally
    WorkerLines.Free;
  end;

  { An untrusted root is left exactly as it is: repairing it would delete
    or rewrite state another user controls (ADR-0036). }
  CacheRepaired := False;
  try
    CacheReport := RepairSharedCache(ResolveCacheRoot);
    CacheRepaired := True;
  except
    on E: ELWPTCacheTrustError do
      WriteLn(ErrOutput, 'warning: ', E.Message,
        '; skipping shared-cache recovery and leaving it unchanged');
  end;
  if CacheRepaired then
  begin
    WriteLn('repair: shared cache ', CacheReport.BytesAfter,
      ' byte(s) after repair; budget ', CacheReport.BudgetBytes,
      ' byte(s), reclaimed ', CacheReport.BytesReclaimed, ' byte(s)');
    WriteLn('repair: removed ', CacheReport.CorruptObjectsRemoved,
      ' corrupt shared-cache object(s), ',
      CacheReport.IncompleteEntriesRemoved, ' incomplete area(s), and ',
      CacheReport.AbandonedLeasesReclaimed,
      ' abandoned producer lease(s)');
    WriteLn('repair: preserved ', CacheReport.LiveObjectsPreserved,
      ' live shared-cache object(s) and ', CacheReport.LiveLeasesPreserved,
      ' live producer lease(s)');
    if CacheReport.IndexRebuilt then
      WriteLn('repair: rebuilt the shared-cache LRU index from verified ',
        'object manifests')
    else
      WriteLn('repair: verified the shared-cache LRU index');
  end;

  ReportRegistryDocumentStore;

  if CacheRepaired then
    CacheSummary := 'per-user shared-cache recovery'
  else
    CacheSummary := 'per-user shared-cache recovery skipped for an '
      + 'untrusted root';
  if Upgraded then
    WriteLn('repair complete. Project install recovery, ', CacheSummary,
      ', and the ', LOCKFILE, ' schema upgrade completed. Please ',
      UpgradeCommitAdvice('`' + ResolveCfgFile(Ctx.Manifest) + '`'), '.')
  else if CacheRepaired then
    WriteLn('repair complete. Project install recovery and per-user '
      + 'shared-cache recovery completed; committed project state changed '
      + 'only if an interrupted install was rolled back.')
  else
    WriteLn('repair complete. Project install recovery completed, ',
      CacheSummary, '; committed project state changed only if an ',
      'interrupted install was rolled back.');
end;

end.

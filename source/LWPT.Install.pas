{ LWPT.Install — install transaction, resolver, lockfile/cfg, fetch, and extraction. }
unit LWPT.Install;

{$I Shared.inc}
{$J-}
{$modeswitch nestedcomments+}

interface

uses
  Classes,
  SysUtils,

  LWPT.Core,
  LWPT.Manifest,
  LWPT.PackageFiles;

type
  TResolved = record
    Name         : string;
    Version      : string;       { concrete tag / SHA / branch; '' for local + url }
    CommitSHA    : string;       { authoritative fetched commit identity }
    RefKind      : string;       { RefKindTag / RefKindBranch for a named
                                   ref; '' for SHA pins and non-Git sources }
    ReachableFrom: string;       { ref that proved a commit-SHA pin
                                   reachable (ADR-0047); '' otherwise }
    SourceIdentity: string;      { canonical source + extraction policy identity }
    PatchHash: string;           { optional LF-normalized root diff, after filtering }
    ConstraintFingerprint: string; { complete graph requirements for frozen }
    SrcOriginal  : string;       { the manifest's source string, verbatim }
    SrcKind      : TSourceKind;
    SrcHost      : THostKind;    { skGitHost only }
    SrcHostName  : string;       { hkCustom only — the [sources.<name>] key }
    SrcLocator   : string;       { owner/repo, URL, or path (post-prefix-strip) }
    ResolvedURL  : string;       { the actual archive URL; '' for skLocal }
    Hash         : string;       { sha256 of extracted tree (computedHash) }
    ArchiveHash  : string;       { sha256 of the .tar.gz; '' for skLocal }
    UnitDir      : string;       { the dep's modules root }
    UnitSubdirs  : array of string;  { from dep's lwpt.toml `units = [...]`;
                                       relative paths under UnitDir where its
                                       .pas files live. Drives -Fu / -Fi
                                       emission so consumers find the units. }
    Archive      : string;       { path to the committed .tar.gz; '' for skLocal }
    IncludeDir   : string;       { -Fi (explicit, separate from units) }
    RequiredBy   : string;       { first requirer, for conflict messages }
    { skRegistry only (ADR-0051): the origin identity and the sha256 of the
      selected signed record. }
    RegistryOrigin : string;
    RegistryRecord : string;
  end;
  TResolvedArray = array of TResolved;

  { A dependency edit plans outside the install lock. The manifest bytes
    feed both the parser and the text editor. An absent lock hashes to the
    empty string, which differs from the digest of an empty file. }
  TLWPTManifestMutation = record
    Planned: Boolean;
    Content, ManifestHash, LockHash: string;
    { Optional consumer patch captured by the patch command. }
    PatchFile, PatchText, PriorPatchHash, EditedTreeHash: string;
    Lock: TResolvedArray;
    UpdateNames: TStringArray;  { only populated by a named update }
  end;

  TInstallTransactionMode = (
    itmMaterialize,
    itmFrozenVerify,
    itmOfflineMaterialize,
    { `lwpt repair` only (ADR-0052): read a schema-v3 lock, re-derive every
      module without network from its archive, proof, or source anchor, and
      write the v4 lock. }
    itmSchemaUpgrade
  );

  TInstallTransactionResult = record
    PackageCount : Integer;
    LockfilePath : string;
    CfgPath      : string;
    Resolved     : TResolvedArray;  { the materialized/verified graph }
    PatchEditBase: string;          { authored snapshot for continued editing }
  end;

  { A single package node in the resolver's constraint graph. Exposed —
    with ConstraintFingerprintForNode below — so the fingerprint regression
    test can pin the node-level fold (line shapes, source-line position, and
    the ordinal sort) directly, on every platform including the Windows
    `lwpt test` leg. Only the fingerprint-relevant fields are populated by
    that test; the resolver fills the rest during a real install. }
  TResolveNode = record
    Name        : string;
    Specs       : array of string;   { every VersionSpec seen for this name }
    Kinds       : array of TVersionKind;
    Requirers   : array of string;   { parallel to Specs }
    SourceIdentities: array of string; { canonical source for each requirement }
    Dep         : TDependency;       { the first source spec seen }
    CustomSources: TCustomSourceArray;
    Version     : string;            { concrete (resolved ref or SHA) }
    CommitSHA   : string;            { authoritative advertised identity }
    RefKind     : string;            { RefKindTag / RefKindBranch or '' }
    ReachableFrom: string;           { proving ref of a SHA pin or '' }
    SourceIdentity: string;
    ConstraintFingerprint: string;
    ResolvedURL : string;            { actual archive URL fetched }
    UnitDir     : string;            { the dep's modules root (.lwpt/modules/<name>) }
    UnitSubdirs : array of string;   { from ChildMan.Units — relative paths
                                       under UnitDir where the dep's .pas
                                       files actually live (typically
                                       ["source"]). Drives -Fu emission. }
    Hash        : string;            { tree hash of UnitDir contents }
    ArchiveHash : string;            { sha256 of the .tar.gz; '' for skLocal }
    Archive     : string;            { path to the committed archive; '' for skLocal }
    PublishedUnit, PublishedArchive: string;
    UnitBackup, ArchiveBackup: string;
    RegistryOrigin : string;         { skRegistry: origin identity }
    RegistryRecord : string;         { skRegistry: selected record hash }
  end;

{$IFDEF INSTALL_TESTING}
const
  { Test-only archive-fetch redirection. ARCHIVE_FETCH_ORIGIN_ENV is read
    at the archive-fetch boundary AFTER canonical URL construction, so the
    manifest, the host templates in FetchURL, and the resolved path are all
    exercised exactly as in production; only the origin is swapped. Absent
    or empty, the canonical URL is used byte for byte.

    The accepted value is a bare `http://<numeric IPv4 loopback>:<port>`
    origin. On Windows only, the non-routable limited-broadcast address is
    also accepted as a preflighted immediate-failure fallback. Everything
    else is refused: a remote host, a name that would need DNS (including
    `localhost`), a missing port, a path, user information, and any non-http
    scheme. That keeps the seam unable to express an arbitrary insecure
    download even in a test build. Per ADR-0044 the seam exists only in
    test builds (INSTALL_TESTING); a release binary compiles none of it and
    ignores the variable.

    ARCHIVE_FETCH_TIMEOUT_ENV bounds the loopback archive request and is honoured
    only while the origin override is active, so it cannot become a
    production knob by itself. }
  ARCHIVE_FETCH_ORIGIN_ENV  = PROJECT_NAME + '_TEST_ARCHIVE_ORIGIN';
  ARCHIVE_FETCH_TIMEOUT_ENV = PROJECT_NAME + '_TEST_ARCHIVE_TIMEOUT_MS';
  DEFAULT_ARCHIVE_FETCH_TIMEOUT = 5000;
  MAXIMUM_ARCHIVE_FETCH_TIMEOUT = 600000;
{$ENDIF}

const
  { Kind of the named ref a Git-host dependency was selected from, recorded
    as `resolvedRefKind` in lwpt.lock (ADR-0048). }
  RefKindTag    = 'tag';
  RefKindBranch = 'branch';

  { The terminator written after every constraint line before hashing —
    including the last, reproducing TStrings.Text's trailing line break.
    Named and pinned because the fingerprint is compared across machines:
    see ConstraintFingerprintForLines. It is a per-line terminator, not a
    between-lines join; dropping the final one changes every existing
    fingerprint and invalidates every committed lockfile. }
  CONSTRAINT_FINGERPRINT_SEPARATOR = #10;

{ AAcceptSchemaV3 is for the v3-to-v4 upgrade only; it skips the v4
  computedHash format check, since v3 values are never trusted. }
function  LoadLockfile(const APath: string; const AAcceptSchemaV3: Boolean = False): TResolvedArray;
function  ConstraintFingerprintForLines(const ALines: TStrings): string;
function  ConstraintFingerprintForNode(const ANode: TResolveNode; const AProjectRoot: string): string;
{$IFDEF INSTALL_TESTING}
function  ApplyArchiveFetchOrigin(const ACanonicalURL, AOverride: string): string;
function  ResolveArchiveFetchTimeout(const ARawMilliseconds: string): Integer;
{$ENDIF}
function  ExtractArchive(const AArchivePath, ADest: string; const ASubDir: string = ''): Integer;
procedure VerifyAgainstLockfile(const AResolved: array of TResolved; const ALockEntries: array of TResolved);
function  PruneOrphanedPackages(const AOldLock, ANewLock: array of TResolved; const AModulesRoot, AArchivesRoot: string): Integer;
function  RunInstallTransaction(const AContext: TManifestContext; const AMode: TInstallTransactionMode; const AAcceptMovedTags: Boolean = False): TInstallTransactionResult;
{ Direct schema preflight for commands without a planned mutation.
  Mutation snapshots use ParseLockfile, which runs the same
  CheckLockfileSchema gate before hooks (ADR-0052). }
procedure RequireProjectLockfileSchema(const AContext: TManifestContext);
procedure RequirePatchableSource(const AContext: TManifestContext; const ADep: TDependency);
procedure StageUnpatchedDependency(const AContext: TManifestContext;
  const ADep: TDependency; const AScratch: string; const APreview: PLWPTPackagePreview = nil);
function PreviewPackageFiles(const AContext: TManifestContext;
  const AName: string): TLWPTPackagePreview;
function  LoadMutationContext(const APath: string;
  out AMutation: TLWPTManifestMutation): TManifestContext;
{ Always prune by lockfile diff. Nil lines leave the manifest untouched. }
function  RunManifestMutationTransaction(const AContext: TManifestContext;
  const AMutation: TLWPTManifestMutation;
  const AManifestLines: TStringList): TInstallTransactionResult;
procedure RecoverInterruptedInstall(const AContext: TManifestContext);

implementation

uses
  {$IFDEF UNIX} BaseUnix, {$ENDIF}
  {$IFDEF MSWINDOWS} Windows, {$ENDIF}
  HTTPClient,
  LWPT.Archive,
  LWPT.BuildSession,
  LWPT.CompilerOptions,
  LWPT.DependencyPatch,
  LWPT.FetchPolicy,
  LWPT.GitPack,
  LWPT.GitProtocol,
  LWPT.Gzip,
  LWPT.InstallLock,
  LWPT.ObjectStore,
  LWPT.ProducerLease,
  LWPT.Registry.Consumer,
  LWPT.Registry.Store,
  LWPT.Registry.Verification,
  LWPT.Resolver,
  LWPT.UnitDispatch,
  Semver,
  TOML;

const
  MAX_ARCHIVE_RESPONSE_BYTES = Int64(256) * 1024 * 1024;
  ARCHIVE_REQUEST_TIMEOUT_MILLISECONDS = 5 * 60 * 1000;

{$IFDEF INSTALL_TESTING}
{ Test-only crash injection. A real crash runs no unit finalization, and
  Halt does: finalizing the RTL while a producer-lease heartbeat thread is
  still writing state crashed the child with an access violation instead
  of the expected exit code. End the process at once, as a crash would. }
procedure TerminateAbruptlyForTesting(const AExitCode: Integer);
begin
  {$IFDEF MSWINDOWS}
  Windows.TerminateProcess(Windows.GetCurrentProcess, UINT(AExitCode));
  {$ENDIF}
  {$IFDEF UNIX}
  FpExit(AExitCode);
  {$ENDIF}
end;
{$ENDIF}

{ Semver is provided by the vendored Semver unit — a full
  node-semver port (ParseRange, Satisfies, MaxSatisfying, RangeIntersects).
  gpm uses DefaultSemverOptions for all calls. }

{ ===========================================================================
  Source fetchers — HTTPS GET via the HTTPClient package (raw sockets +
  per-platform TLS backend per ADR-0016). Each source kind has its own
  URL template in FetchURL below; the actual GET goes through HTTPGet.
  =========================================================================== }
{ Like IncludeTrailingPathDelimiter but for URLs (always '/'). }
function IncludeHTTPPathDelimiter(const S: string): string;
begin
  if (S <> '') and (S[Length(S)] <> '/') then Result := S + '/'
  else Result := S;
end;

{ Repo basename from an owner/repo slug — needed for GitLab's archive URL,
  which embeds the repo name in the filename. }
function RepoBasename(const ASlug: string): string;
var P: Integer;
begin
  Result := ASlug;
  P := Length(Result);
  while (P > 0) and (Result[P] <> '/') do Dec(P);
  if P > 0 then Result := Copy(Result, P + 1, MaxInt);
end;

{ Split a slug like "owner/repo" into its two halves. Used by the
  custom-host renderer to fill the {user} + {repository}
  placeholders. Returns False if the slug doesn't have exactly one
  forward slash. }
function SplitOwnerRepo(const ASlug: string;
  out AUser, ARepo: string): Boolean;
var Slash: Integer;
begin
  Slash := Pos('/', ASlug);
  Result := (Slash > 1) and (Slash < Length(ASlug));
  if not Result then Exit;
  AUser := Copy(ASlug, 1, Slash - 1);
  ARepo := Copy(ASlug, Slash + 1, MaxInt);
end;

{ Substitute the {user} / {repository} / {ref} placeholders. Used
  for hkCustom URL assembly. The actual placeholder strings live in
  the PLACEHOLDER_* constants in the interface — if the syntax ever
  changes (escape rules, brace style, etc.) it changes in one spot. }
function RenderURLTemplate(const ATemplate, AUser, ARepo,
  AResolvedRef: string): string;
begin
  Result := StringReplace(ATemplate, PLACEHOLDER_USER,       AUser,        [rfReplaceAll]);
  Result := StringReplace(Result,    PLACEHOLDER_REPOSITORY, ARepo,        [rfReplaceAll]);
  Result := StringReplace(Result,    PLACEHOLDER_REF,        AResolvedRef, [rfReplaceAll]);
end;

{ Custom-source lookup that errors if the dep references an undeclared
  prefix. Should not happen for manifest-derived deps (LoadManifest
  validates the prefix), but the resolver also touches deps from
  child manifests so the validation is a belt-and-braces check. }
function ResolveCustomSourceOrDie(const ADep: TDependency;
  const ACustomSources: TCustomSourceArray;
  out AOut: TCustomSource): Boolean;
begin
  Result := FindCustomSource(ACustomSources, ADep.SrcHostName, AOut);
  if not Result then
    raise EManifestError.CreateFmt(
      'dependency "%s" uses custom prefix "%s:" but no [sources.%s] '
      + 'table is declared in lwpt.toml', [ADep.Name, ADep.SrcHostName,
      ADep.SrcHostName]);
end;

{ Build the archive URL for a network-sourced dep at a resolved ref.
  Called from the resolver AFTER tag resolution — AResolvedRef is the
  concrete tag name (as-on-wire), a commit SHA, or '' for skURL.
  ACustomSources is the manifest's [sources] table; needed for
  hkCustom dispatch. }
function FetchURL(const ADep: TDependency; const AResolvedRef: string;
  const ACustomSources: TCustomSourceArray): string;
var Custom: TCustomSource; Repo, User, RepoName: string;
begin
  case ADep.SrcKind of
    skURL:
      Result := ADep.SrcLocator;     { the URL IS the locator, verbatim }
    skGitHost:
    begin
      Repo := RepoBasename(ADep.SrcLocator);
      case ADep.SrcHost of
        hkGitHub:
          Result := BuiltInForgeOrigin(hkGitHub) + ADep.SrcLocator +
                    '/archive/' + AResolvedRef + '.tar.gz';
        hkGitLab:
          Result := BuiltInForgeOrigin(hkGitLab) + ADep.SrcLocator +
                    '/-/archive/' + AResolvedRef + '/'
                    + Repo + '-' + AResolvedRef + '.tar.gz';
        hkBitbucket:
          Result := BuiltInForgeOrigin(hkBitbucket) + ADep.SrcLocator +
                    '/get/' + AResolvedRef + '.tar.gz';
        hkCustom:
        begin
          ResolveCustomSourceOrDie(ADep, ACustomSources, Custom);
          if not SplitOwnerRepo(ADep.SrcLocator, User, RepoName) then
            raise EManifestError.CreateFmt(
              'dependency "%s": custom source locator "%s" must be '
              + '"user/repository" shape (got %d slash-separated parts)',
              [ADep.Name, ADep.SrcLocator, 0]);
          Result := RenderURLTemplate(Custom.ArchiveTemplate,
            User, RepoName, AResolvedRef);
        end;
      end;
    end;
  else
    Result := '';   { skLocal handled outside this function (no URL) }
  end;
end;

{$IFDEF INSTALL_TESTING}
{ ───────────────────────────────────────────────────────────────────
  Test-only archive-fetch redirection. See the ARCHIVE_FETCH_*
  declarations in the interface for the contract this enforces.

  Deliberately NOT a proxy, a mirror, or an origin-selection feature:
  it rewrites nothing but the origin, refuses every value that is not a
  numeric loopback plain-HTTP endpoint, and is inert when unset.
  Compiled only into test builds (ADR-0044).
  ─────────────────────────────────────────────────────────────────── }
const
  LOOPBACK_FIRST_OCTET = 127;
  IPV4_GROUP_COUNT     = 4;
  MAXIMUM_PORT_NUMBER  = 65535;

{ Split "<scheme>://<authority><path>" into its three parts. The path
  keeps its leading '/' and is '' when the URL carries none. }
function SplitURLParts(const AURL: string;
  out AScheme, AAuthority, APath: string): Boolean;
var
  SchemeEnd, PathStart: Integer;
begin
  AScheme := '';
  AAuthority := '';
  APath := '';
  SchemeEnd := Pos('://', AURL);
  Result := SchemeEnd > 1;
  if not Result then Exit;
  AScheme := LowerCase(Copy(AURL, 1, SchemeEnd - 1));
  AAuthority := Copy(AURL, SchemeEnd + 3, MaxInt);
  PathStart := Pos('/', AAuthority);
  if PathStart > 0 then
  begin
    APath := Copy(AAuthority, PathStart, MaxInt);
    AAuthority := Copy(AAuthority, 1, PathStart - 1);
  end;
end;

{ Dotted-quad check with the loopback range baked in. Names are refused
  on purpose: resolving one would need DNS, and "localhost" is exactly
  the value that could silently point somewhere else on a given host. }
function IsNumericLoopbackAddress(const AHost: string): Boolean;
var
  Groups, Value, DigitCount, i: Integer;
  Current: Char;
begin
  Result := False;
  Groups := 0;
  Value := 0;
  DigitCount := 0;
  for i := 1 to Length(AHost) + 1 do
  begin
    if i <= Length(AHost) then Current := AHost[i] else Current := '.';
    if Current = '.' then
    begin
      if (DigitCount = 0) or (DigitCount > 3) or (Value > 255) then Exit;
      Inc(Groups);
      if (Groups = 1) and (Value <> LOOPBACK_FIRST_OCTET) then Exit;
      Value := 0;
      DigitCount := 0;
    end
    else if Current in ['0'..'9'] then
    begin
      Value := Value * 10 + (Ord(Current) - Ord('0'));
      Inc(DigitCount);
    end
    else
      Exit;
  end;
  Result := Groups = IPV4_GROUP_COUNT;
end;

{ Digits only, because StrToIntDef would otherwise accept '$7f' and '+80'. }
function ParseWholeNumber(const AText: string; out AValue: Integer): Boolean;
var
  i: Integer;
begin
  Result := False;
  AValue := 0;
  if (AText = '') or (Length(AText) > 9) then Exit;
  for i := 1 to Length(AText) do
  begin
    if not (AText[i] in ['0'..'9']) then Exit;
    AValue := AValue * 10 + (Ord(AText[i]) - Ord('0'));
  end;
  Result := True;
end;

procedure RejectArchiveFetchOrigin(const AOverride, AReason: string);
begin
  raise EFetchError.CreateFmt(
    '%s is a test-only archive-fetch override and was refused: %s (got "%s")',
    [ARCHIVE_FETCH_ORIGIN_ENV, AReason, AOverride]);
end;

procedure ValidateArchiveFetchOrigin(const AOverride: string);
var
  Scheme, Authority, Path, Host, PortText: string;
  ColonAt, Port: Integer;
begin
  if not SplitURLParts(AOverride, Scheme, Authority, Path) then
    RejectArchiveFetchOrigin(AOverride,
      'it is not a <scheme>://<host>:<port> origin');
  if Scheme <> 'http' then
    RejectArchiveFetchOrigin(AOverride,
      'only the http scheme is accepted');
  if (Path <> '') and (Path <> '/') then
    RejectArchiveFetchOrigin(AOverride,
      'it must be a bare origin carrying no path');
  if Pos('@', Authority) > 0 then
    RejectArchiveFetchOrigin(AOverride,
      'user information is not accepted');
  ColonAt := Pos(':', Authority);
  if ColonAt = 0 then
    RejectArchiveFetchOrigin(AOverride,
      'an explicit port is required');
  Host := Copy(Authority, 1, ColonAt - 1);
  PortText := Copy(Authority, ColonAt + 1, MaxInt);
  {$IFDEF MSWINDOWS}
  if (Host <> '255.255.255.255') and not IsNumericLoopbackAddress(Host) then
  {$ELSE}
  if not IsNumericLoopbackAddress(Host) then
  {$ENDIF}
    RejectArchiveFetchOrigin(AOverride,
      'the host must be a numeric IPv4 loopback address inside 127.0.0.0/8'
      {$IFDEF MSWINDOWS} + ' or the Windows limited-broadcast test target'
      {$ENDIF});
  if (not ParseWholeNumber(PortText, Port))
     or (Port < 1) or (Port > MAXIMUM_PORT_NUMBER) then
    RejectArchiveFetchOrigin(AOverride, Format(
      'the port must be a number between 1 and %d', [MAXIMUM_PORT_NUMBER]));
end;

function ApplyArchiveFetchOrigin(const ACanonicalURL,
  AOverride: string): string;
var
  Scheme, Authority, Path, Origin: string;
begin
  { The whole production contract is this early exit: with no override
    the canonical URL is returned byte for byte. }
  if AOverride = '' then Exit(ACanonicalURL);

  ValidateArchiveFetchOrigin(AOverride);

  { Fail closed. A canonical URL we cannot split is a bug upstream of
    here, and returning it unchanged would let a fixture reach the real
    network instead of the loopback server it asked for. }
  if not SplitURLParts(ACanonicalURL, Scheme, Authority, Path) then
    raise EFetchError.CreateFmt(
      '%s is set but the canonical archive URL "%s" carries no scheme to '
      + 'redirect', [ARCHIVE_FETCH_ORIGIN_ENV, ACanonicalURL]);

  Origin := AOverride;
  if (Origin <> '') and (Origin[Length(Origin)] = '/') then
    Origin := Copy(Origin, 1, Length(Origin) - 1);
  if Path = '' then Path := '/';
  Result := Origin + Path;
end;

function ResolveArchiveFetchTimeout(const ARawMilliseconds: string): Integer;
begin
  if ARawMilliseconds = '' then Exit(DEFAULT_ARCHIVE_FETCH_TIMEOUT);
  if (not ParseWholeNumber(ARawMilliseconds, Result))
     or (Result < 1) or (Result > MAXIMUM_ARCHIVE_FETCH_TIMEOUT) then
    raise EFetchError.CreateFmt(
      '%s must be a whole number of milliseconds between 1 and %d (got "%s")',
      [ARCHIVE_FETCH_TIMEOUT_ENV, MAXIMUM_ARCHIVE_FETCH_TIMEOUT,
       ARawMilliseconds]);
end;
{$ENDIF}

{ Build the git smart-HTTP base URL for tag listing. Same host
  templates as the archive endpoints but pointing at the .git
  endpoint that serves info/refs. For hkCustom we use the user's
  GitTemplate with {user} / {repository} substituted ({ref} is
  meaningless here — info/refs lists ALL refs). }
function GitRepoURL(const ADep: TDependency;
  const ACustomSources: TCustomSourceArray): string;
var Custom: TCustomSource; User, RepoName: string;
begin
  case ADep.SrcHost of
    hkGitHub, hkGitLab, hkBitbucket:
      Result := BuiltInForgeOrigin(ADep.SrcHost) + ADep.SrcLocator + '.git';
    hkCustom:
    begin
      ResolveCustomSourceOrDie(ADep, ACustomSources, Custom);
      if not SplitOwnerRepo(ADep.SrcLocator, User, RepoName) then
        raise EManifestError.CreateFmt(
          'dependency "%s": custom source locator "%s" must be '
          + '"user/repository" shape', [ADep.Name, ADep.SrcLocator]);
      Result := RenderURLTemplate(Custom.GitTemplate,
        User, RepoName, '');
    end;
  else
    Result := '';
  end;
end;

{ ───────────────────────────────────────────────────────────────────
  Tag resolution — turn a (VersionKind, VersionSpec) pair into
  a concrete wire-name git ref. Behavior per ADR-0009 §"Spec parsing":

    vkNone        → '' (caller treats local sources outside this path)
    vkSemverRange → ListRemoteRefs + MaxSatisfying, with v-prefix
                    stripped on the tag-list side for comparison.
                    Returns the matched tag's wire name (with or
                    without v as the repo published it).
    vkSemverExact → try the spec verbatim AND v<spec> against the
                    tag list; first match wins.
    vkCommitSha   → returned verbatim once proven reachable from an
                    advertised branch or tag (ADR-0047).
    vkLiteralTag  → returned verbatim (no SemVer logic). If the tag
                    isn't actually present in the repo, the eventual
                    fetch will 404 — we surface that as EFetchError.
  ─────────────────────────────────────────────────────────────────── }
function StripVPrefix(const S: string): string;
begin
  if (Length(S) > 0) and ((S[1] = 'v') or (S[1] = 'V')) then
    Result := Copy(S, 2, MaxInt)
  else
    Result := S;
end;

{ ===========================================================================
  Registry version negotiation (http source) — tracked in GitHub issue #29

  The skHttp source kind and the registry consumer (NegotiateVersion,
  PickFromIndex) were removed from v1 per ADR-0004. The spike code is
  archived at docs/spikes/http-registry-spike.md as prior art for issue #29,
  which will spec the registry format and re-derive the
  consumer against the spec.
  =========================================================================== }

{ ===========================================================================
  Hardening helpers — atomic writes via .lwpt/tmp/ with EXDEV fallback.

  The contract from AGENTS.md Hard Constraints: every multi-step write
  to a committed path goes through .lwpt/tmp/ + atomic rename. A crash
  mid-write leaves the orphan in tmp (cleaned up by lwpt repair or by
  the next lwpt install's startup pass), never a half-written archive
  / module tree / lockfile / cfg.

  Atomic-rename across filesystems fails with EXDEV on POSIX (28 on
  Darwin/Linux; the constant differs between RTL builds). The fallback
  is byte-copy then delete — still safer than direct overwrite because
  the source remains untouched until the copy completes. ADR-0002
  consequences mentions this; docs/contributor/tooling.md is the canonical reference.
  =========================================================================== }
{ FetchToCache writes the archive atomically into
  ArchivesRoot/<name>-<version>.tar.gz via the tmp dir, and sets
  UnitDir = ModulesRoot/<name>. The graph resolver is responsible
  for the subsequent ExtractArchive call. Returns the archive's sha256
  in AArchiveHash so the resolver can record it in the lockfile.

  Local sources do not produce an archive (skLocal copies the source
  tree directly); AArchive is '' and AArchiveHash is '' in that case. }
function ResolveProjectPath(const AProjectRoot, APath: string): string; inline;
begin
  Result := ResolveStoragePath(AProjectRoot, APath);
end;

function IsPathInside(const AParent, AChild: string): Boolean;
var
  ParentAbs, ChildAbs: string;
begin
  ParentAbs := IncludeTrailingPathDelimiter(ExpandFileName(AParent));
  ChildAbs := IncludeTrailingPathDelimiter(ExpandFileName(AChild));
  {$IFDEF MSWINDOWS}
  Result := SameText(Copy(ChildAbs, 1, Length(ParentAbs)), ParentAbs);
  {$ELSE}
  Result := Copy(ChildAbs, 1, Length(ParentAbs)) = ParentAbs;
  {$ENDIF}
end;

function SafeArchiveTag(const ARef: string): string;
var
  i: Integer;
begin
  Result := '';
  for i := 1 to Length(ARef) do
    if (ARef[i] in ['a'..'z']) or (ARef[i] in ['A'..'Z'])
       or (ARef[i] in ['0'..'9']) or (ARef[i] in ['.', '_', '-']) then
      Result := Result + ARef[i]
    else
      Result := Result + '_';
  if Result = '' then
    Result := 'ref';
end;

function ArchivePathForRef(const AArchivesRoot, AName: string;
  ASrcKind: TSourceKind; const AResolvedRef: string): string;
var ArchiveTag: string;
begin
  if ASrcKind = skURL then
    ArchiveTag := 'url'
  else
    ArchiveTag := SafeArchiveTag(AResolvedRef);
  Result := IncludeTrailingPathDelimiter(AArchivesRoot)
          + AName + '-' + ArchiveTag + '.tar.gz';
end;

{$IFDEF INSTALL_TESTING}
{ Test-build-only archive fixture (ADR-0044), paired with the ref fixture in
  LWPT.GitProtocol: <root>/archives/<name>/<ref>.tar.gz stands in for the
  git-host archive endpoint. }
function LoadTestFixtureArchive(const ARoot, AName, ARef: string;
  out ABody: TBytes): Boolean;
var ArchivePath, RequestPath: string; Stream: TFileStream;
  RequestBytes: RawByteString;
begin
  Result := False;
  ArchivePath := IncludeTrailingPathDelimiter(ARoot) + 'archives/'
    + AName + '/' + SafeArchiveTag(ARef) + '.tar.gz';
  if not FileExists(ArchivePath) then
    raise EFetchError.CreateFmt(
      'test git fixture has no immutable archive for %s@%s (%s)',
      [AName, ARef, ArchivePath]);
  Stream := TFileStream.Create(ArchivePath, fmOpenRead or fmShareDenyNone);
  try
    if Stream.Size > MAX_ARCHIVE_RESPONSE_BYTES then
      raise EFetchError.CreateFmt(
        'test git fixture archive exceeds response bound: %s',
        [ArchivePath]);
    SetLength(ABody, Stream.Size);
    if Length(ABody) > 0 then Stream.ReadBuffer(ABody[0], Length(ABody));
  finally
    Stream.Free;
  end;
  RequestPath := IncludeTrailingPathDelimiter(ARoot) + 'requests.log';
  ForceDirectories(ExtractFileDir(RequestPath));
  if FileExists(RequestPath) then
    Stream := TFileStream.Create(RequestPath,
      fmOpenReadWrite or fmShareDenyNone)
  else
    Stream := TFileStream.Create(RequestPath, fmCreate or fmShareDenyNone);
  try
    Stream.Seek(0, soEnd);
    RequestBytes := RawByteString('archive|' + AName + '|' + ARef
      + LineEnding);
    if Length(RequestBytes) > 0 then
      Stream.WriteBuffer(RequestBytes[1], Length(RequestBytes));
  finally
    Stream.Free;
  end;
  Result := True;
end;
{$ENDIF}

{ A locked identity must reproduce its locked bytes (ADR-0048). AExpected is
  '' when the selection is not a locked identity. Every path that supplies
  archive bytes for a dependency -- a fresh download or a resolver candidate
  another dependency already fetched -- calls this before using them. }
procedure EnsureLockedArchiveIdentity(const ADependency, AContext,
  AExpected, AActual, ARecovery: string); overload;
begin
  if (AExpected <> '') and not SameText(AActual, AExpected) then
    raise EVerifyError.CreateFmt(
      'dependency "%s": %s (locked archive %s, received %s). Nothing was '
      + 'published. %s',
      [ADependency, AContext, AExpected, AActual, ARecovery]);
end;

{ The online form: the recovery is a reviewed `--accept-moved-tags`. }
procedure EnsureLockedArchiveIdentity(const ADependency, AContext,
  AExpected, AActual: string); overload;
begin
  EnsureLockedArchiveIdentity(ADependency, AContext, AExpected, AActual,
    'Review the upstream change, then run `' + PROGRAM_NAME + ' install '
    + '--accept-moved-tags` to accept it.');
end;

{ AVerifyArchiveHash, when set, is the locked content identity the downloaded
  bytes must reproduce (ADR-0048); a mismatch raises EVerifyError naming
  AVerifyContext before the bytes are written, cached, or extracted. }
function FetchToCache(const ADep: TDependency;
  const AResolvedRef, AModulesRoot, AArchivesRoot, ATmpRoot,
    AProjectRoot, AExpectedArchiveHash: string;
  const ACustomSources: TCustomSourceArray;
  const AWorkspaces: TWorkspaceArray;
  const AObjectStore: TLWPTImmutableObjectStore;
  const AVerifyArchiveHash, AVerifyContext: string;
  out AUnitDir, AArchive, AArchiveHash, AResolvedURL: string): Boolean;
var
  URL, LocalPath : string;
  Resp : THTTPResponse;
  NoHeaders : THTTPHeaders;
  HTTPOptions : THTTPRequestOptions;
  EffectiveDep : TDependency;
  k : Integer;
  WSPath : string;
  AvailableNames : string;
  StagePath : string;
  ProducerLease: TLWPTProducerLease;
  {$IFDEF INSTALL_TESTING}
  OriginOverride, FixtureRoot : string;
  {$ENDIF}

  procedure StageLocalCopy(const AMessage: string);
  begin
    StagePath := MakeTmpPath(ATmpRoot, 'local-' + ADep.Name);
    LongPathForceDirectories(StagePath);
    try
      CopyPackageTree(LocalPath, StagePath, ADep.IncludeGlobs, ADep.ExcludeGlobs,
        nil, ADep.Name);
      if not AtomicMoveDir(StagePath, AUnitDir) then
        raise EFetchError.CreateFmt(
          'failed to commit local source "%s" into %s',
          [LocalPath, AUnitDir]);
    except
      on E: Exception do
      begin
        if LongPathDirectoryExists(StagePath) then
          WipeDir(StagePath);
        raise;
      end;
    end;
    WriteLn('  copied ', ADep.Name, AMessage);
  end;

  function WaitForSharedArchive: Boolean;
  var
    Coordinator: TLWPTProducerLeaseCoordinator;
    Snapshot: TLWPTProducerLeaseSnapshot;
    LastProgressAt, WaitNow, WaitStartedAt: QWord;
  begin
    Result := False;
    if (AObjectStore = nil) or (AExpectedArchiveHash = '') then Exit;
    Coordinator := TLWPTProducerLeaseCoordinator.Create(
      ProducerLeaseRoot(ExtractFileDir(AObjectStore.Root)));
    try
      ProducerLease := Coordinator.TryAcquire(
        'dependency:' + LowerCase(AExpectedArchiveHash),
        'dependency archive "' + ADep.Name + '" '
          + LowerCase(AExpectedArchiveHash));
      if not Assigned(ProducerLease) then
      begin
        WaitStartedAt := GetTickCount64;
        LastProgressAt := WaitStartedAt;
        WriteLn('  waiting for dependency archive ', ADep.Name, ' ',
          LowerCase(AExpectedArchiveHash));
        repeat
          Sleep(PRODUCER_LEASE_POLL_MILLISECONDS);
          if AObjectStore.Materialize(AExpectedArchiveHash,
               AArchive, ATmpRoot) then
          begin
            AArchiveHash := AExpectedArchiveHash;
            WriteLn('  reused verified archive for ', ADep.Name,
              ' after waiting for its producer');
            Exit(True);
          end;
          ProducerLease := Coordinator.TryAcquire(
            'dependency:' + LowerCase(AExpectedArchiveHash),
            'dependency archive "' + ADep.Name + '" '
              + LowerCase(AExpectedArchiveHash));
          if Assigned(ProducerLease) then Break;
          WaitNow := GetTickCount64;
          if WaitNow - LastProgressAt >=
             PRODUCER_LEASE_PROGRESS_MILLISECONDS then
          begin
            if Coordinator.Snapshot(
                 'dependency:' + LowerCase(AExpectedArchiveHash),
                 Snapshot) then
              WriteLn('  waiting for ', Snapshot.Description,
                ' (owner ', Snapshot.ProcessId, ', ',
                WaitNow - WaitStartedAt, 'ms)')
            else
              WriteLn('  waiting for dependency archive ', ADep.Name,
                ' (', WaitNow - WaitStartedAt, 'ms)');
            LastProgressAt := WaitNow;
          end;
        until False;
      end;

      { A producer can publish immediately before releasing the guard.
        Revalidate the desired content hash after takeover. }
      if AObjectStore.Materialize(AExpectedArchiveHash,
           AArchive, ATmpRoot) then
      begin
        AArchiveHash := AExpectedArchiveHash;
        FreeAndNil(ProducerLease);
        WriteLn('  reused verified archive for ', ADep.Name,
          ' after producer handoff');
        Exit(True);
      end;
    finally
      Coordinator.Free;
    end;
  end;
begin
  Result := False;
  ProducerLease := nil;
  AUnitDir := IncludeTrailingPathDelimiter(AModulesRoot) + ADep.Name;
  AArchive := '';
  AArchiveHash := '';
  AResolvedURL := '';
  LongPathForceDirectories(AModulesRoot);

  { workspace: protocol resolution (ADR-0014 amendment "Workspaces"
    Q20=a strict semantics). Look up the dep by name in the root's
    discovered workspace set; if found, treat as a skLocal install
    against the workspace's resolved path. If not found, hard error
    naming the available workspaces — never fall through to a
    registry / git-host lookup (strict workspace-only). }
  if ADep.SrcKind = skWorkspace then
  begin
    WSPath := '';
    for k := 0 to High(AWorkspaces) do
      if AWorkspaces[k].Name = ADep.Name then
      begin
        WSPath := AWorkspaces[k].Path; Break;
      end;
    if WSPath = '' then
    begin
      AvailableNames := '';
      for k := 0 to High(AWorkspaces) do
      begin
        if k > 0 then AvailableNames := AvailableNames + ', ';
        AvailableNames := AvailableNames + AWorkspaces[k].Name;
      end;
      if AvailableNames = '' then AvailableNames := '(none — no [workspaces] declared in root manifest)';
      raise EFetchError.CreateFmt(
        'workspace:%s for dependency "%s" not found; available: %s',
        [ADep.VersionSpec, ADep.Name, AvailableNames]);
    end;
    { Rewrite the dep to a synthetic skLocal entry pointing at the
      workspace's path; falls through into the skLocal branch below. }
    EffectiveDep := ADep;
    EffectiveDep.SrcKind    := skLocal;
    EffectiveDep.SrcLocator := WSPath;
    Result := FetchToCache(EffectiveDep, AResolvedRef,
      AModulesRoot, AArchivesRoot, ATmpRoot, AProjectRoot,
      AExpectedArchiveHash,
      ACustomSources, AWorkspaces,
      AObjectStore, AVerifyArchiveHash, AVerifyContext,
      AUnitDir, AArchive, AArchiveHash, AResolvedURL);
    Exit;
  end;

  if ADep.SrcKind = skLocal then
  begin
    LocalPath := ResolveProjectPath(AProjectRoot, ADep.SrcLocator);
    if not LongPathDirectoryExists(LocalPath) then
      raise EFetchError.CreateFmt(
        'local source for "%s" not found: %s', [ADep.Name, LocalPath]);
    { Every local/workspace dependency is a private copied candidate. The
      fixed-point resolver filters and validates these exact bytes before
      publication; no caller can opt back into a live project link. }
    StageLocalCopy('');
    Exit(True);
  end;

  { Network sources (skGitHost / skURL) go through HTTPGet. The URL
    is whatever FetchURL builds — already host-aware for skGitHost,
    or the verbatim URL for skURL. }
  URL := FetchURL(ADep, AResolvedRef, ACustomSources);
  if URL = '' then Exit(False);

  { Project archives keep their existing human/provenance name. The shared
    store is addressed only by the expected raw-content digest from an
    authoritative prior lock entry. }
  AArchive := ArchivePathForRef(AArchivesRoot, ADep.Name, ADep.SrcKind,
    AResolvedRef);
  AResolvedURL := URL;
  if (AObjectStore <> nil) and (AExpectedArchiveHash <> '') then
    try
      if AObjectStore.Materialize(AExpectedArchiveHash, AArchive,
           ATmpRoot) then
      begin
        AArchiveHash := AExpectedArchiveHash;
        WriteLn('  reused verified archive for ', ADep.Name,
          ' from the per-user cache');
        Exit(True);
      end;
    except
      on E: Exception do
        WriteLn(ErrOutput, 'warning: dependency archive cache lookup for ',
          ADep.Name, ' failed: ', E.Message, '; fetching from source');
    end;

  try
    if WaitForSharedArchive then Exit(True);
  except
    on E: Exception do
    begin
      FreeAndNil(ProducerLease);
      WriteLn(ErrOutput, 'warning: dependency archive producer lease for ',
        ADep.Name, ' failed: ', E.Message, '; fetching from source');
    end;
  end;

  { Test-only crash injection after this process has become the producer but
    before it can touch the origin or publish bytes. Abrupt termination skips
    all cleanup so the cross-process integration test observes the same
    operating-system guard release as a producer death. }
  {$IFDEF INSTALL_TESTING}
  if Assigned(ProducerLease)
     and (TestSeamValue('CRASH_DEPENDENCY_PRODUCER') = '1') then
    TerminateAbruptlyForTesting(88);
  {$ENDIF}

  try
  {$IFDEF INSTALL_TESTING}
  { The archive-fetch boundary, and the only place the test-only origin
    override applies: canonical construction above is untouched, and the
    redirect below is inert unless the environment asks for it.
    Record the canonical URL in the lockfile, captured before the redirect.
    The override only aims the fetch at a loopback mock server; the
    loopback origin must never persist into lwpt.lock, so AResolvedURL
    keeps the URL as constructed while URL below carries the rewrite. }
  OriginOverride := SysUtils.GetEnvironmentVariable(ARCHIVE_FETCH_ORIGIN_ENV);
  FixtureRoot := SysUtils.GetEnvironmentVariable(
    PROJECT_NAME + '_TEST_GIT_FIXTURE_DIR');
  { The ref fixture and archive-origin seams compose deliberately. A fixture
    root alone remains a completely file-backed git-host fixture; an explicit
    loopback archive origin keeps ref discovery deterministic while driving
    the real archive transport boundary. }
  if (FixtureRoot <> '') and (OriginOverride = '')
     and (ADep.SrcKind = skGitHost) then
  begin
    Resp := Default(THTTPResponse);
    LoadTestFixtureArchive(FixtureRoot, ADep.Name, AResolvedRef,
      Resp.Body);
    Resp.StatusCode := 200;
  end
  else
  {$ENDIF}
  begin
    NoHeaders := nil;
    { The dependency's destination policy (host allowlist and private-address
      refusal) is enforced on the request and every redirect hop. }
    HTTPOptions := DependencyFetchOptions(ADep, ACustomSources,
      DefaultHTTPRequestOptions);
    HTTPOptions.MaxResponseBodyBytes := MAX_ARCHIVE_RESPONSE_BYTES;
    HTTPOptions.RequestTimeoutMilliseconds :=
      ARCHIVE_REQUEST_TIMEOUT_MILLISECONDS;
    {$IFDEF INSTALL_TESTING}
    URL := ApplyArchiveFetchOrigin(URL, OriginOverride);
    if OriginOverride <> '' then
    begin
      HTTPOptions.RequestTimeoutMilliseconds := ResolveArchiveFetchTimeout(
        SysUtils.GetEnvironmentVariable(ARCHIVE_FETCH_TIMEOUT_ENV));
      { A loopback fixture must not escape through a remote Location header,
        and the validated loopback origin replaces the source's hosts. }
      HTTPOptions.MaximumRedirects := 0;
      HTTPOptions.Destination := Default(THTTPDestinationPolicy);
    end;
    {$ENDIF}
    { Every transport failure below the client (refused connection, read
      timeout, truncated body, malformed response) arrives here as some
      HTTPClient-shaped exception whose text names neither the dependency
      nor what was being attempted. Normalising to EFetchError gives the
      caller one exception type and one message shape to rely on. The
      underlying text is appended rather than replaced so the narrow
      connect/DNS detection the e2e suites use still matches. }
    try
      Resp := HTTPGet(URL, NoHeaders, HTTPOptions);
    except
      on E: EFetchError do
        raise;
      on E: Exception do
        raise EFetchError.CreateFmt(
          'dependency "%s": archive fetch from %s failed: %s',
          [ADep.Name, URL, E.Message]);
    end;
    if (Resp.StatusCode < 200) or (Resp.StatusCode >= 300) then
      raise EFetchError.CreateFmt(
        'dependency "%s": archive fetch from %s failed: HTTP %d %s',
        [ADep.Name, URL, Resp.StatusCode, Resp.StatusText]);
  end;

  { Archive filename uses an escaped resolved ref for git-host sources,
    or the stable "url" tag for direct archive URLs. }
  AArchiveHash := SHA256BytesPrefixed(Resp.Body);
  { Checked before the archive is written, admitted to the shared cache, or
    extracted, so a mismatch leaves no trace in the project or the cache. }
  EnsureLockedArchiveIdentity(ADep.Name, AVerifyContext, AVerifyArchiveHash,
    AArchiveHash);
  AtomicWriteBytes(AArchive, ATmpRoot, Resp.Body);
  if AObjectStore <> nil then
    try
      AObjectStore.Admit(AArchive, AArchiveHash);
    except
      on E: Exception do
        WriteLn(ErrOutput, 'warning: dependency archive cache admission for ',
          ADep.Name, ' failed: ', E.Message,
          '; the project archive remains authoritative');
    end;
    Result := True;
  finally
    ProducerLease.Free;
  end;
end;

{ ===========================================================================
  Archive extraction — gunzip (LWPT.Gzip) then untar.
  GitHub serves .tar.gz; the tar reader reads plain tar, so this is a two-step:
  decompress to a temp .tar, then walk entries and write files under Dest.
  GitHub archives wrap everything in a single top-level dir
  (e.g. GocciaScript-main/...); StripComponents=1 removes it so Dest holds
  the package contents directly, which keeps -Fu paths clean.
  =========================================================================== }
{ StripFirstComponent, TarOctal, and TarStr live in LWPT.Archive, shared
  with the publication archive scan (ADR-0049), so both read a tar header
  the same way. }

{ ===========================================================================
  Archive extraction — gunzip (LWPT.Gzip) then a direct ustar/POSIX tar reader.

  This replaces FPC's libtar, which has an incomplete ustar reader: it
  ignores the 155-byte `prefix` field (header offset 345). GitHub tarballs
  routinely split long paths as prefix + '/' + name (the standard ustar
  way to encode paths up to 255 chars), so libtar silently truncated and
  dropped every entry whose path exceeded 100 bytes. This reader joins
  prefix+name correctly and also follows GNU 'L'/'K' long-name entries.

  Header layout (512-byte block, POSIX 1003.1 ustar):
    0   name      100      124  size       12
    100 mode      8        136  mtime      12
    108 uid       8        148  checksum   8
    116 gid       8        156  typeflag   1
                           157  linkname   100
                           257  magic      6 ("ustar")
                           345  prefix     155
  GitHub archives wrap everything in one top-level dir; StripFirstComponent
  removes it so Dest holds package contents directly (clean -Fu paths).
  =========================================================================== }
{ Re-root a stripped path to a subsection. Given a path already past the
  top-level dir, and a SubDir prefix, returns the path relative to SubDir,
  or '' if the entry is not inside SubDir. SubDir='' means whole archive. }
function ReRootToSubDir(const AStrippedPath, ASubDir: string): string;
var Pfx: string;
begin
  if ASubDir = '' then Exit(AStrippedPath);
  Pfx := ASubDir;
  if (Pfx <> '') and (Pfx[Length(Pfx)] <> '/') then Pfx := Pfx + '/';
  if Copy(AStrippedPath, 1, Length(Pfx)) = Pfx then
    Result := Copy(AStrippedPath, Length(Pfx) + 1, MaxInt)
  else
    Result := '';   { outside the requested subsection — skip }
end;

function PathIsInsideRoot(const ARoot, APath: string): Boolean;
var
  Root, Candidate: string;
begin
  Root := IncludeTrailingPathDelimiter(ExpandFileName(ARoot));
  Candidate := ExpandFileName(APath);
  {$IFDEF MSWINDOWS}
  Result := SameText(Copy(Candidate, 1, Length(Root)), Root);
  {$ELSE}
  Result := Copy(Candidate, 1, Length(Root)) = Root;
  {$ENDIF}
end;

{ LooksLikeAbsoluteArchivePath and ArchiveRelPathHasParentSegment live in
  LWPT.Archive, shared with the publication archive layer (ADR-0049). }

function ResolveArchiveOutputPath(const ADest, ARelName: string): string;
var
  Rel, Candidate: string;
begin
  Rel := StringReplace(ARelName, '\', '/', [rfReplaceAll]);
  if (Rel = '') or LooksLikeAbsoluteArchivePath(Rel)
     or ArchiveRelPathHasParentSegment(Rel) then
    raise EExtractError.CreateFmt(
      'archive entry path escapes extraction root: %s', [ARelName]);
  Candidate := ExpandFileName(IncludeTrailingPathDelimiter(ADest) + Rel);
  if not PathIsInsideRoot(ADest, Candidate) then
    raise EExtractError.CreateFmt(
      'archive entry path escapes extraction root: %s', [ARelName]);
  Result := NativePath(Candidate);
end;

function ResolveArchiveLinkTarget(const ADest, ALinkPath,
  ATargetName, AFromRel: string): string;
var
  Target, Candidate: string;
begin
  Target := StringReplace(ATargetName, '\', '/', [rfReplaceAll]);
  if LooksLikeAbsoluteArchivePath(Target) then
    raise EExtractError.CreateFmt(
      'archive link target escapes extraction root: %s -> %s',
      [AFromRel, ATargetName]);
  Candidate := ExpandFileName(
    IncludeTrailingPathDelimiter(ExtractFileDir(ALinkPath)) + Target);
  if not PathIsInsideRoot(ADest, Candidate) then
    raise EExtractError.CreateFmt(
      'archive link target escapes extraction root: %s -> %s',
      [AFromRel, ATargetName]);
  Result := NativePath(Candidate);
end;

{ Opens the archive through the protected stream helper rather than
  TGZFileStream, whose paszlib gzopen truncates paths over 255 characters
  (issue #309). A partial tar is removed when decoding fails. }
procedure GunzipArchive(const AArchivePath, ATarPath: string);
var
  ArchiveIn, TarOut: TStream;
begin
  ArchiveIn := OpenProtectedFileStream(AArchivePath,
    fmOpenRead or fmShareDenyNone);
  try
    TarOut := OpenProtectedFileStream(ATarPath, fmCreate);
    try
      GunzipStream(ArchiveIn, TarOut);
    except
      TarOut.Free;
      LongPathDeleteFile(ATarPath);
      raise;
    end;
    TarOut.Free;
  finally
    ArchiveIn.Free;
  end;
end;

type
  { One tar entry header, with any GNU long name or ustar prefix folded in
    and the name re-rooted below the extraction root. RelName is '' for an
    entry that is not extracted; its payload must still be skipped. }
  TLWPTTarEntry = record
    TypeFlag: Byte;
    Size: Int64;
    Pad: Integer;
    LinkName, RelName: string;
  end;

{ Reads the next entry header from ATar, leaving the stream at the entry's
  payload. False at the end of the archive. }
function ReadTarEntry(const ATar: TStream; const ASubDir: string;
  out AEntry: TLWPTTarEntry): Boolean;
var
  Hdr: array[0..511] of Byte;
  Name, Prefix, PendingLongName: string;
  ZeroBlocks, Pad, i: Integer;
  AllZero: Boolean;
begin
  AEntry := Default(TLWPTTarEntry);
  PendingLongName := '';
  ZeroBlocks := 0;
  while ATar.Read(Hdr, 512) = 512 do
  begin
    { two consecutive all-zero blocks mark end of archive }
    AllZero := True;
    for i := 0 to 511 do
      if Hdr[i] <> 0 then begin AllZero := False; Break; end;
    if AllZero then
    begin
      Inc(ZeroBlocks);
      if ZeroBlocks >= 2 then Exit(False);
      Continue;
    end;
    ZeroBlocks := 0;

    Name            := TarStr(Hdr, 0, 100);
    AEntry.Size     := TarOctal(Hdr, 124, 12);
    AEntry.TypeFlag := Hdr[156];
    AEntry.LinkName := TarStr(Hdr, 157, 100);
    Prefix          := TarStr(Hdr, 345, 155);

    { GNU long-name ('L') / long-link ('K'): body holds the real name }
    if (AEntry.TypeFlag = Ord('L')) or (AEntry.TypeFlag = Ord('K')) then
    begin
      SetLength(PendingLongName, AEntry.Size);
      if AEntry.Size > 0 then
        ATar.ReadBuffer(PendingLongName[1], AEntry.Size);
      PendingLongName := Trim(StringReplace(PendingLongName, #0, '',
                           [rfReplaceAll]));
      Pad := (512 - (AEntry.Size mod 512)) mod 512;
      if Pad > 0 then ATar.Seek(Pad, soCurrent);
      Continue;   { real entry follows }
    end;

    { full path = prefix + '/' + name, unless a pending GNU long name }
    if PendingLongName <> '' then
      Name := PendingLongName
    else if Prefix <> '' then
      Name := Prefix + '/' + Name;

    AEntry.RelName := StripFirstComponent(Name);
    { if a subsection was requested, keep only entries inside it }
    if ASubDir <> '' then
      AEntry.RelName := ReRootToSubDir(AEntry.RelName, ASubDir);
    AEntry.Pad := Integer((512 - (AEntry.Size mod 512)) mod 512);
    Exit(True);
  end;
  Result := False;
end;

const
  {$IFDEF MSWINDOWS}
  { Extraction deliberately keeps the legacy Win32 MAX_PATH budget: 259
    characters for a file, and 247 for a directory, whose creation reserves
    room for an 8.3 file name. An extracted module tree must stay usable by
    the compiler and by tools that are not long-path aware (#309), so an
    over-long entry fails here, before extraction, with its cause named.
    Toolkit-owned copies of that tree (rollback retention, EXDEV moves) use
    the Core extended-length helpers and may nest deeper (#347). }
  ArchiveFilePathLimit = MAX_PATH - 1;
  ArchiveDirectoryPathLimit = MAX_PATH - 13;
  {$ELSE}
  { PATH_MAX, which counts the terminating NUL. }
  ArchiveFilePathLimit = MaxPathLen - 1;
  ArchiveDirectoryPathLimit = MaxPathLen - 1;
  {$ENDIF}
  { NAME_MAX on Unix; the per-component limit on Windows. }
  ArchiveNameComponentLimit = ARCHIVE_NAME_COMPONENT_LIMIT;

function PlatformPathLength(const APath: string): Integer;
begin
  {$IFDEF MSWINDOWS}
  { Win32 limits count UTF-16 code units. }
  Result := Length(UnicodeString(APath));
  {$ELSE}
  Result := Length(APath);
  {$ENDIF}
end;

{ Raises when writing APath would exceed the platform's path limit. The
  operating system would otherwise fail part-way through extraction with an
  error such as "No such file or directory" that does not name the cause. }
procedure EnsureArchivePathFits(const APath, AEntryName, ADest: string;
  const AIsDirectory: Boolean);
var
  PathLength, ParentLength, Limit, Excess: Integer;
  Kind: string;
begin
  PathLength := PlatformPathLength(ExcludeTrailingPathDelimiter(APath));
  if AIsDirectory then
  begin
    Kind := 'directory';
    Limit := ArchiveDirectoryPathLimit;
    Excess := PathLength - Limit;
  end
  else
  begin
    Kind := 'file';
    Limit := ArchiveFilePathLimit;
    Excess := PathLength - Limit;
    { A file also needs its parent directory created, and on Windows the
      directory budget is the tighter one. }
    ParentLength := PlatformPathLength(
      ExtractFileDir(ExcludeTrailingPathDelimiter(APath)));
    if ParentLength - ArchiveDirectoryPathLimit > Excess then
    begin
      Kind := 'directory';
      PathLength := ParentLength;
      Limit := ArchiveDirectoryPathLimit;
      Excess := PathLength - Limit;
    end;
  end;
  if Excess <= 0 then Exit;
  raise EExtractError.CreateFmt(
    'archive path is too long: entry "%s" needs a %d-character %s path '
    + 'below "%s", but this platform limits %s paths to %d characters; '
    + 'move the project to a path at least %d characters shorter',
    [AEntryName, PathLength, Kind, ADest, Kind, Limit, Excess]);
end;

{ Raises when a component of an entry's relative name is longer than any
  file system accepts. Moving the project cannot fix this. }
procedure EnsureArchiveNameComponentsFit(const AEntryName: string);
var
  Parts: TStringArray;
  i: Integer;
begin
  Parts := StringReplace(AEntryName, '\', '/', [rfReplaceAll]).Split(['/']);
  for i := 0 to High(Parts) do
    if PlatformPathLength(Parts[i]) > ArchiveNameComponentLimit then
      raise EExtractError.CreateFmt(
        'archive entry name is too long: "%s" has a %d-character name '
        + 'component, but this platform limits file names to %d characters; '
        + 'the entry cannot be extracted here',
        [AEntryName, PlatformPathLength(Parts[i]),
         ArchiveNameComponentLimit]);
end;

type
  { The destinations extraction will create, as absolute paths, so that
    directory-link copies can be checked before anything is written. }
  TLWPTArchivePlan = class
  private
    FDest: string;
    FFiles, FDirectories: TStringList;
    procedure AddDirectoryChain(const APath: string);
    procedure CheckAndAdd(const APath, AEntryName: string;
      const AIsDirectory: Boolean);
  public
    constructor Create(const ADest: string);
    destructor Destroy; override;
    procedure AddEntry(const APath, AEntryName: string;
      const AIsDirectory: Boolean);
    procedure AddLink(const ALinkPath, ATargetName, AFromRel: string);
  end;

const
  { Windows file systems resolve names case-insensitively, so the deferred
    link pass finds a target however the link spells it. }
  {$IFDEF MSWINDOWS}
  ArchivePathsCaseSensitive = False;
  {$ELSE}
  ArchivePathsCaseSensitive = True;
  {$ENDIF}

function NewPathList: TStringList;
begin
  Result := TStringList.Create;
  Result.Sorted := True;
  Result.Duplicates := dupIgnore;
  Result.CaseSensitive := ArchivePathsCaseSensitive;
end;

function ArchivePathHasPrefix(const APath, APrefix: string): Boolean;
begin
  if ArchivePathsCaseSensitive then
    Result := Copy(APath, 1, Length(APrefix)) = APrefix
  else
    Result := SameText(Copy(APath, 1, Length(APrefix)), APrefix);
end;

constructor TLWPTArchivePlan.Create(const ADest: string);
begin
  inherited Create;
  FDest := ExcludeTrailingPathDelimiter(ExpandFileName(ADest));
  FFiles := NewPathList;
  FDirectories := NewPathList;
end;

destructor TLWPTArchivePlan.Destroy;
begin
  FFiles.Free;
  FDirectories.Free;
  inherited Destroy;
end;

procedure TLWPTArchivePlan.AddDirectoryChain(const APath: string);
var
  Dir: string;
begin
  Dir := ExcludeTrailingPathDelimiter(APath);
  while (Length(Dir) > Length(FDest)) and (FDirectories.IndexOf(Dir) < 0) do
  begin
    FDirectories.Add(Dir);
    Dir := ExtractFileDir(Dir);
  end;
end;

procedure TLWPTArchivePlan.CheckAndAdd(const APath, AEntryName: string;
  const AIsDirectory: Boolean);
begin
  EnsureArchivePathFits(APath, AEntryName, FDest, AIsDirectory);
  if AIsDirectory then
    AddDirectoryChain(APath)
  else
  begin
    AddDirectoryChain(ExtractFileDir(APath));
    FFiles.Add(APath);
  end;
end;

procedure TLWPTArchivePlan.AddEntry(const APath, AEntryName: string;
  const AIsDirectory: Boolean);
begin
  EnsureArchiveNameComponentsFit(AEntryName);
  CheckAndAdd(ExcludeTrailingPathDelimiter(APath), AEntryName, AIsDirectory);
end;

{ Mirrors the deferred link pass: a file link becomes a copy of its target,
  and a directory link becomes a copy of the target's tree as it stands
  after the links resolved before it. }
procedure TLWPTArchivePlan.AddLink(const ALinkPath, ATargetName,
  AFromRel: string);
var
  Target, LinkPath, Prefix: string;
  Copies: TStringList;
  i: Integer;
begin
  EnsureArchiveNameComponentsFit(AFromRel);
  LinkPath := ExcludeTrailingPathDelimiter(ALinkPath);
  EnsureArchivePathFits(LinkPath, AFromRel, FDest, False);
  Target := ExcludeTrailingPathDelimiter(
    ResolveArchiveLinkTarget(FDest, LinkPath, ATargetName, AFromRel));
  if FFiles.IndexOf(Target) >= 0 then
  begin
    CheckAndAdd(LinkPath, AFromRel, False);
    Exit;
  end;
  if (FDirectories.IndexOf(Target) < 0)
     or PathContains(Target, LinkPath) then
    Exit;
  Prefix := IncludeTrailingPathDelimiter(Target);
  Copies := TStringList.Create;
  try
    { Collected first: CheckAndAdd grows the lists being scanned. }
    for i := 0 to FDirectories.Count - 1 do
      if ArchivePathHasPrefix(FDirectories[i], Prefix) then
        Copies.AddObject(LinkPath + PathDelim
          + Copy(FDirectories[i], Length(Prefix) + 1, MaxInt), TObject(1));
    for i := 0 to FFiles.Count - 1 do
      if ArchivePathHasPrefix(FFiles[i], Prefix) then
        Copies.AddObject(LinkPath + PathDelim
          + Copy(FFiles[i], Length(Prefix) + 1, MaxInt), nil);
    { The deferred pass deletes a file at the link path before copying the
      tree there, so later links must see a directory. }
    i := FFiles.IndexOf(LinkPath);
    if i >= 0 then FFiles.Delete(i);
    CheckAndAdd(LinkPath, AFromRel, True);
    for i := 0 to Copies.Count - 1 do
      CheckAndAdd(Copies[i], AFromRel, Copies.Objects[i] <> nil);
  finally
    Copies.Free;
  end;
end;

function ExtractArchive(const AArchivePath, ADest: string;
  const ASubDir: string = ''): Integer;
type
  TPendingLink = record
    LinkPath, TargetName, FromRel: string;
  end;
var
  TarPath : string;
  TarIn   : TStream;
  Buf     : array[0..65535] of Byte;
  N       : Integer;
  Entry   : TLWPTTarEntry;
  OutName, OutDir : string;
  TypeFlag : Byte;
  Size, Remaining, ToRead : Int64;
  Pad     : Integer;
  FileOut : TFileStream;
  PendingLinks : array of TPendingLink;
  li      : Integer;
  ResolvedTarget : string;
  Plan    : TLWPTArchivePlan;
  Links   : TStringList;
  LinkFields : TStringArray;
begin
  Result := 0;
  PendingLinks := nil;
  if not FileExists(AArchivePath) then
    raise EExtractError.CreateFmt('archive not found: %s', [AArchivePath]);

  { step 1: gunzip AArchivePath -> TarPath }
  TarPath := AArchivePath + '.tar';
  EnsureArchivePathFits(TarPath, ExtractFileName(TarPath),
    ExtractFileDir(TarPath), False);
  GunzipArchive(AArchivePath, TarPath);

  TarIn := OpenProtectedFileStream(TarPath, fmOpenRead or fmShareDenyNone);
  try
    { step 2: check every destination, including directory-link copies,
      before writing any of them, so a traversal or an over-long path fails
      before extraction starts }
    Plan := TLWPTArchivePlan.Create(ADest);
    try
      Links := TStringList.Create;
      try
        while ReadTarEntry(TarIn, ASubDir, Entry) do
        begin
          if Entry.RelName <> '' then
          begin
            OutName := ResolveArchiveOutputPath(ADest, Entry.RelName);
            if Chr(Entry.TypeFlag) in ['1', '2'] then
              Links.Add(OutName + #0 + Entry.LinkName + #0 + Entry.RelName)
            else
              Plan.AddEntry(OutName, Entry.RelName, Chr(Entry.TypeFlag) = '5');
          end;
          TarIn.Seek(Entry.Size + Entry.Pad, soCurrent);
        end;
        for li := 0 to Links.Count - 1 do
        begin
          LinkFields := Links[li].Split([#0]);
          Plan.AddLink(LinkFields[0], LinkFields[1], LinkFields[2]);
        end;
      finally
        Links.Free;
      end;
    finally
      Plan.Free;
    end;
    TarIn.Position := 0;

    { step 3: walk the tar 512-byte blocks directly }
    ForceDirectories(ADest);
    while ReadTarEntry(TarIn, ASubDir, Entry) do
    begin
      Size     := Entry.Size;
      Pad      := Entry.Pad;
      TypeFlag := Entry.TypeFlag;

      if Entry.RelName = '' then
      begin
        { top-level dir entry, outside-subdir entry, or skipped —
          still must consume any data payload }
        if Size > 0 then TarIn.Seek(Size + Pad, soCurrent)
        else if Pad > 0 then TarIn.Seek(Pad, soCurrent);
        Continue;
      end;

      OutName := ResolveArchiveOutputPath(ADest, Entry.RelName);

      case Chr(TypeFlag) of
        '5':   { directory }
          ForceDirectories(OutName);
        '1', '2':   { hardlink ('1') / symlink ('2') — resolve later }
          begin
            SetLength(PendingLinks, Length(PendingLinks) + 1);
            PendingLinks[High(PendingLinks)].LinkPath   := OutName;
            PendingLinks[High(PendingLinks)].TargetName := Entry.LinkName;
            PendingLinks[High(PendingLinks)].FromRel    := Entry.RelName;
          end;
      else
        { '0', #0, or anything else: a regular file }
        begin
          OutDir := ExtractFileDir(OutName);
          if OutDir <> '' then ForceDirectories(OutDir);
          FileOut := TFileStream.Create(OutName, fmCreate);
          try
            Remaining := Size;
            while Remaining > 0 do
            begin
              ToRead := Remaining;
              if ToRead > SizeOf(Buf) then ToRead := SizeOf(Buf);
              N := TarIn.Read(Buf, ToRead);
              if N <= 0 then Break;
              FileOut.WriteBuffer(Buf, N);
              Dec(Remaining, N);
            end;
          finally
            FileOut.Free;
          end;
          Inc(Result);
        end;
      end;

      { skip the data payload + padding for non-file entries; for files
        we already consumed Size, so only padding remains }
      if Chr(TypeFlag) in ['5', '1', '2'] then
      begin
        if Size > 0 then TarIn.Seek(Size, soCurrent);
      end;
      if Pad > 0 then TarIn.Seek(Pad, soCurrent);
    end;
  finally
    TarIn.Free;
  end;

  { Deferred pass: resolve links now that all real files exist. }
  for li := 0 to High(PendingLinks) do
  begin
    ResolvedTarget := ResolveArchiveLinkTarget(ADest,
      PendingLinks[li].LinkPath, PendingLinks[li].TargetName,
      PendingLinks[li].FromRel);
    if FileExists(ResolvedTarget) then
    begin
      OutDir := ExtractFileDir(PendingLinks[li].LinkPath);
      if OutDir <> '' then ForceDirectories(OutDir);
      if not CopyFileContent(ResolvedTarget, PendingLinks[li].LinkPath) then
        WriteLn(ErrOutput, '  warning: failed to copy link target for ',
                PendingLinks[li].FromRel)
      else
        Inc(Result);
    end
    else if DirectoryExists(ResolvedTarget) then
    begin
      { A directory link whose target is its own parent (or any
        ancestor) would copy the directory into its own subtree and
        recurse until the path-length limit. The escape check in
        ResolveArchiveLinkTarget cannot catch this shape — the target
        is still inside the extraction root. Skip it — the link is
        unmaterializable junk, and skipping keeps the extracted tree
        (and so its computedHash) deterministic. }
      if PathContains(ResolvedTarget, PendingLinks[li].LinkPath) then
        WriteLn(ErrOutput,
                '  warning: link target contains the link itself, skipped: ',
                PendingLinks[li].FromRel, ' -> ', PendingLinks[li].TargetName)
      else
      begin
        SysUtils.DeleteFile(PendingLinks[li].LinkPath);
        CopyDirTree(ResolvedTarget, PendingLinks[li].LinkPath);
      end;
    end
    else
      WriteLn(ErrOutput, '  warning: link target missing, skipped: ',
              PendingLinks[li].FromRel, ' -> ', PendingLinks[li].TargetName);
  end;

  SysUtils.DeleteFile(TarPath);   { temp .tar no longer needed }
end;

{ ===========================================================================
  Lockfile  (TOML; one [package.NAME] table per entry, machine-written.
  Mirrors skills-lock.json field names. Round-trips through the TOML reader
  above, so `gpm install --frozen` can re-read it with no extra parser.)
  =========================================================================== }
{ TomlEscape lives in LWPT.Core — shared with LWPT.ManifestEdit so the
  lockfile writer and the manifest editor can't drift apart. }

{ Frozen and offline installs never contact the host, so they cannot prove
  a commit-SHA pin. A lock entry without a valid `reachableFrom` (a ref
  under refs/heads/ or refs/tags/) was written before proofs existed, or by
  hand; it is still installed from its hashes, but the user is told it is
  unproven (ADR-0047). }
procedure WarnUnprovenPin(const AMode, AName: string;
  const AKinds: array of TVersionKind; ASrcKind: TSourceKind;
  const AEntry: TResolved);
var k: Integer; HasCommitPin: Boolean; Commit: string;
begin
  if (ASrcKind <> skGitHost) or IsProvingRefName(AEntry.ReachableFrom) then
    Exit;
  Commit := AEntry.CommitSHA;
  if Commit = '' then Commit := AEntry.Version;
  { Any SHA requirement, alone or beside a named one, needs a proof. }
  HasCommitPin := False;
  for k := 0 to High(AKinds) do
    HasCommitPin := HasCommitPin or (AKinds[k] = vkCommitSha);
  if not HasCommitPin then Exit;
  WriteLn(ErrOutput, 'warning: ', AMode, ' lock entry for "', AName,
    '" pins commit ', LowerCase(Commit), ' without a ',
    'reachability proof; run `', PROGRAM_NAME, ' install` online to prove ',
    'it belongs to the repository''s branches or tags');
end;

procedure RenderLock(ASL: TStringList; const AResolved: array of TResolved;
  const ARegistryTables: TLWPTRegistryLockTableArray);
var
  i  : Integer;

  procedure KV(const AKey, AValue: string);
  begin
    ASL.Add(AKey + ' = "' + TomlEscape(AValue) + '"');
  end;

begin
  ASL.Add('# ' + LWPT.Core.LOCKFILE + ' - generated by ' + PROGRAM_NAME
         + '; do not edit by hand.');
  ASL.Add('version = ' + IntToStr(LOCKFILE_SCHEMA_VERSION));
  for i := 0 to High(AResolved) do
  begin
    { The writer never emits anything but a tree2 digest (ADR-0052): the
      in-memory "unfetched" placeholder, or a legacy value, is an error
      before any lock is written. }
    if not IsTreeDigest(AResolved[i].Hash) then
      raise ELockfileError.CreateFmt(
        'refusing to write %s: "%s" has no %s tree digest (computedHash "%s")',
        [LWPT.Core.LOCKFILE, AResolved[i].Name, TREE_DIGEST_ALGORITHM,
         AResolved[i].Hash]);
    ASL.Add('');
    ASL.Add('[package.' + AResolved[i].Name + ']');
    { Schema v4 (ADR-0009 / ADR-0010 / ADR-0052):
        locator       = the manifest's source string, verbatim. The
                        host + kind are inferable from this string
                        via ParseDependencySource — no separate
                        sourceType field needed.
        resolvedRef   = the concrete git ref (tag/SHA/branch); ''
                        for skLocal + skURL.
        resolvedURL   = the actual archive URL fetched; '' for skLocal.
        computedHash  = sha256-tree2 framed digest of the extracted tree
                        (ADR-0052).
        archiveHash   = sha256 of the cached tarball; '' for skLocal. }
    KV('source',       AResolved[i].SrcOriginal);
    KV('resolvedRef',  AResolved[i].Version);
    { Additive v3 registry evidence (ADR-0051): the origin identity and the
      selected signed record replace the Git commit fields. }
    if AResolved[i].SrcKind = skRegistry then
    begin
      KV('registryOrigin', AResolved[i].RegistryOrigin);
      KV('registryRecord', AResolved[i].RegistryRecord);
    end
    else
      KV('resolvedCommit', AResolved[i].CommitSHA);
    { Additive v3 evidence (ADR-0048), written only for named Git refs. }
    if AResolved[i].RefKind <> '' then
      KV('resolvedRefKind', AResolved[i].RefKind);
    { Additive v3 evidence (ADR-0047): the ref that proved a commit-SHA
      pin reachable. Its absence means the pin was never proven. }
    if AResolved[i].ReachableFrom <> '' then
      KV('reachableFrom', AResolved[i].ReachableFrom);
    KV('sourceIdentity', AResolved[i].SourceIdentity);
    if AResolved[i].PatchHash <> '' then KV('patchHash', AResolved[i].PatchHash);
    KV('constraintFingerprint', AResolved[i].ConstraintFingerprint);
    KV('resolvedURL',  AResolved[i].ResolvedURL);
    KV('computedHash', AResolved[i].Hash);
    KV('archiveHash',  AResolved[i].ArchiveHash);
  end;
  RenderRegistryLockTables(ARegistryTables, ASL);
end;

function ReadFileText(const APath: string): string;
var Stream: TLWPTProtectedFileStream;
begin
  Result := '';
  if not LongPathFileExists(APath) then Exit;
  Stream := OpenProtectedFileStream(APath, fmOpenRead or fmShareDenyNone);
  try
    SetLength(Result, Stream.Size);
    if Length(Result) > 0 then Stream.ReadBuffer(Result[1], Length(Result));
  finally
    Stream.Free;
  end;
end;

function RenderedLockText(const AResolved: array of TResolved;
  const ARegistryTables: TLWPTRegistryLockTableArray): string;
var SL: TStringList;
begin
  SL := TStringList.Create;
  try
    RenderLock(SL, AResolved, ARegistryTables);
    Result := SL.Text;
  finally
    SL.Free;
  end;
end;

{ Writes the lock unless its bytes are already current; a byte-identical
  lock is never rewritten (ADR-0051 decision 11). }
procedure WriteLock(const APath, ATmpRoot: string;
  const AResolved: array of TResolved;
  const ARegistryTables: TLWPTRegistryLockTableArray);
var
  SL : TStringList;
begin
  SL := TStringList.Create;
  try
    RenderLock(SL, AResolved, ARegistryTables);
    if LongPathFileExists(APath) and (ReadFileText(APath) = SL.Text) then Exit;
    AtomicWriteText(APath, ATmpRoot, SL);
  finally
    SL.Free;
  end;
end;

{ ===========================================================================
  cfg emitter — FPC response fragment
  =========================================================================== }
function CfgDisplayPath(const AProjectRoot, APath: string): string;
var
  RootAbs, PathAbs : string;
begin
  if APath = '' then Exit('');
  if AProjectRoot = '' then Exit(APath);

  RootAbs := IncludeTrailingPathDelimiter(ExpandFileName(AProjectRoot));
  PathAbs := ExpandFileName(APath);
  if IsPathInside(RootAbs, PathAbs) then
  begin
    Result := ExtractRelativePath(RootAbs, PathAbs);
    Result := StringReplace(Result, '\', '/', [rfReplaceAll]);
    Exit;
  end;

  Result := APath;
end;

procedure ConfigureUnitPaths(const APath, ATmpRoot: string;
  const AResolved: array of TResolved; const AMan: TManifest;
  const AProjectRoot: string; const ACheckOnly: Boolean);
var
  SL, Current: TStringList;
  i, j: Integer;
  SubPath, Configuration: string;
  Paths: LWPT.Core.TStringArray;
begin
  SL := TStringList.Create;
  try
    if ResolveCfgFile(AMan) = CFG_FILE then
      SL.Add('# ' + CFG_FILE + ' - generated by ' + PROGRAM_NAME
             + '; do not edit. Use:  fpc @' + CFG_FILE + ' <program>.pas')
    else
      SL.Add('# FPC response file generated by ' + PROGRAM_NAME + '; do not edit.');
    { Pascal's convention is that .inc files live next to the .pas
      units that include them. Each dir we expose as a unit search
      path (-Fu) is therefore also exposed as an include search
      path (-Fi). The IncludeDir branch below stays for deps that
      explicitly carve out a separate include tree. }
    for i := 0 to High(AMan.Units) do
    begin
      SL.Add('-Fu' + AMan.Units[i]);
      SL.Add('-Fi' + AMan.Units[i]);
    end;
    for i := 0 to High(AResolved) do
    begin
      if AResolved[i].UnitDir = '' then Continue;
      { Each dep declares its own unit subdirs (typically ["source"])
        in its lwpt.toml. We emit -Fu / -Fi for each subdir UNDER
        the dep's modules root so FPC actually finds the .pas files.
        Pre-2026-05 bug: only the modules root was emitted, missing
        every dep that organised its code under source/ or src/.
        Fallback: when a dep declares no units array (old-style flat
        layout), we emit the modules root itself. }
      if Length(AResolved[i].UnitSubdirs) > 0 then
      begin
        for j := 0 to High(AResolved[i].UnitSubdirs) do
        begin
          SubPath := IncludeTrailingPathDelimiter(AResolved[i].UnitDir)
                   + AResolved[i].UnitSubdirs[j];
          SL.Add('-Fu' + CfgDisplayPath(AProjectRoot, SubPath));
          SL.Add('-Fi' + CfgDisplayPath(AProjectRoot, SubPath));
        end;
      end
      else
      begin
        SL.Add('-Fu' + CfgDisplayPath(AProjectRoot, AResolved[i].UnitDir));
        SL.Add('-Fi' + CfgDisplayPath(AProjectRoot, AResolved[i].UnitDir));
      end;
      if AResolved[i].IncludeDir <> '' then
        SL.Add('-Fi' + CfgDisplayPath(AProjectRoot, AResolved[i].IncludeDir));
    end;
    Paths := nil;
    AppendUnitDirsFromOptions(SL, Paths);
    for i := 0 to High(Paths) do
      Paths[i] := ResolveProjectPath(AProjectRoot, Paths[i]);
    { Select winners in manifest order. FPC must see the same winners
      after prepending paths, with the live variant dispatch path last. }
    WriteSearchOrder(SL);
    ConfigureUnitDispatch(ResolveProjectPath(AProjectRoot, '.'), ATmpRoot,
      Paths, SL, ACheckOnly);
    if not ACheckOnly then AtomicWriteText(APath, ATmpRoot, SL)
    else
    begin
      Current := TStringList.Create;
      try
        if CaptureInputFile(GetCurrentDir, APath, Configuration) <> 'missing' then
          Current.Text := Configuration;
        { Compare the generated lines in order while accepting a checkout's
          line endings. Generated compiler text must not contain NUL bytes. }
        if (Pos(#0, Configuration) > 0) or (Current.Text <> SL.Text) then
          raise ELockfileError.CreateFmt(
            '[frozen] generated unit paths in "%s" are stale. Run %s install --offline',
            [APath, PROGRAM_NAME]);
      finally
        Current.Free;
      end;
    end;
  finally
    SL.Free;
  end;
end;

{ ===========================================================================
  LoadLockfile — used by `lwpt install --frozen` to recover the recorded
  hashes for verification. Rejects v1 lockfiles with a clear migration
  hint; the user runs `lwpt install` (no --frozen) to regenerate.
  =========================================================================== }
function ParseLockfile(const APath: string;
  const AAcceptSchemaV3: Boolean; const ASnapshot: TStream): TResolvedArray;
var
  SL : TStringList;
  Parser : TTOMLParser;
  Root, PkgTable, EntryNode : TTOMLNode;
  Pair : TTOMLNodeMap.TKeyValuePair;
  n, SchemaVer : Integer;
  Entry : TResolved;
  Empty : TCustomSourceArray;
begin
  if (ASnapshot = nil) and not LongPathFileExists(APath) then
    raise ELockfileError.CreateFmt(
      'lockfile not found at %s. Run `' + PROGRAM_NAME
      + ' install` to generate it.',
      [APath]);

  SL := TStringList.Create;
  Parser := TTOMLParser.Create;
  Root := nil;
  try
    if ASnapshot = nil then
      LoadProtectedStrings(SL, APath)
    else
      SL.LoadFromStream(ASnapshot);
    try
      Root := Parser.ParseDocument(SL.Text);
    except
      on E: ETOMLParseError do
        raise ELockfileError.CreateFmt(
          'lockfile %s is corrupt: %s. Delete it and run `' + PROGRAM_NAME
          + ' install` '
          + 'to regenerate from the manifest.', [APath, E.Message]);
    end;
  finally
    SL.Free;
    Parser.Free;
  end;

  try
    { The shared schema gate (ADR-0052): v1 and v2 bail with their
      migration hint, v3 with the `repair` hint unless this is the upgrade,
      and anything newer than v4 names the newer schema. }
    SchemaVer := CheckLockfileSchema(Root, APath, AAcceptSchemaV3);

    PkgTable := TomlGet(Root, 'package');
    SetLength(Result, 0);
    if not TomlIsTable(PkgTable) then Exit;

    for Pair in PkgTable.Children do
    begin
      EntryNode := Pair.Value;
      if not TomlIsTable(EntryNode) then Continue;
      Entry := Default(TResolved);
      Entry.Name        := Pair.Key;
      Entry.SrcOriginal := TomlStr(EntryNode, 'source',      '');
      Entry.Version     := TomlStr(EntryNode, 'resolvedRef', '');
      Entry.CommitSHA   := TomlStr(EntryNode, 'resolvedCommit', '');
      Entry.RefKind     := TomlStr(EntryNode, 'resolvedRefKind', '');
      Entry.ReachableFrom := TomlStr(EntryNode, 'reachableFrom', '');
      Entry.SourceIdentity := TomlStr(EntryNode, 'sourceIdentity', '');
      Entry.PatchHash := TomlStr(EntryNode, 'patchHash', '');
      Entry.ConstraintFingerprint := TomlStr(EntryNode,
        'constraintFingerprint', '');
      Entry.ResolvedURL := TomlStr(EntryNode, 'resolvedURL', '');
      Entry.Hash        := TomlStr(EntryNode, 'computedHash', '');
      Entry.ArchiveHash := TomlStr(EntryNode, 'archiveHash',  '');
      { A v4 lock never holds a legacy digest: a v3 value edited into a v4
        lock would reopen #352. }
      if (SchemaVer = LOCKFILE_SCHEMA_VERSION)
         and not IsTreeDigest(Entry.Hash) then
        raise ELockfileError.CreateFmt(
          'lockfile %s is incompatible: entry "%s" has computedHash "%s", but '
          + 'schema v%d requires "%s" followed by 64 lowercase hex digits. '
          + 'Do not edit %s by hand; restore it from version control.',
          [APath, Entry.Name, Entry.Hash, LOCKFILE_SCHEMA_VERSION,
           TREE_DIGEST_PREFIX, LWPT.Core.LOCKFILE]);
      Entry.RegistryOrigin := TomlStr(EntryNode, 'registryOrigin', '');
      Entry.RegistryRecord := TomlStr(EntryNode, 'registryRecord', '');
      { Infer the source kind + host from the verbatim source string
        in permissive mode — LoadLockfile doesn't have the manifest's
        [sources] context, so unknown prefixes are treated as
        hkCustom without rejection. The resolvedURL carries the
        actual fetch URL, and verification only cares about the
        kind (skLocal vs not) for the archive-hash skip rule. }
      if Entry.SrcOriginal <> '' then
      begin
        SetLength(Empty, 0);
        ParseDependencySourceCore(Entry.SrcOriginal, Empty, True,
          Entry.SrcKind, Entry.SrcHost, Entry.SrcHostName,
          Entry.SrcLocator);
      end;
      n := Length(Result);
      SetLength(Result, n + 1);
      Result[n] := Entry;
    end;
  finally
    Root.Free;
  end;
end;

function LoadLockfile(const APath: string;
  const AAcceptSchemaV3: Boolean): TResolvedArray;
begin
  Result := ParseLockfile(APath, AAcceptSchemaV3, nil);
end;

{ ===========================================================================
  Resolver — flat graph, highest-compatible selection, hard conflict error.

  SPIKE NOTE: a full resolver walks each fetched package's own lwpt.toml to
  discover transitive deps. Here we resolve only the root manifest's direct
  deps and demonstrate the conflict check on the (name, range) pairs. The
  transitive walk is structurally a queue over FetchToCache results.
  =========================================================================== }

{ ---------------------------------------------------------------------------
  Transitive BFS resolver.

  Walks the dependency graph breadth-first starting from the root manifest.
  For each not-yet-seen package: fetch + extract it, read its own lwpt.toml,
  record the version constraint, and enqueue its dependencies. Every
  constraint seen for a given package name is accumulated; after the walk
  each package's constraints must be jointly satisfiable by one concrete
  version (FPC's single global unit namespace forbids coexistence), else a
  hard conflict naming both requirers.

  SPIKE SCOPE: concrete version selection from a registry is not modelled —
  for github/release sources the ref IS the concrete version, so the check
  is "do all requirers point at a compatible ref/range". A flat HTTP
  registry with multiple published versions would add a selection step
  here; the constraint-accumulation and conflict logic is the reusable core.
  --------------------------------------------------------------------------- }
type
  { TResolveNode is declared in the interface (exposed for the fingerprint
    regression test); the resolver's own aggregate stays here. }
  TResolution = record
    Nodes : array of TResolveNode;
  end;

  TPathRollback = record
    OriginalPath: string;
    BackupPath: string;
  end;
  TPathRollbackArray = array of TPathRollback;

procedure ResolutionToResolved(const AResolution: TResolution;
  out AResolved: TResolvedArray);
var i, j: Integer;
begin
  SetLength(AResolved, Length(AResolution.Nodes));
  for i := 0 to High(AResolution.Nodes) do
  begin
    AResolved[i] := Default(TResolved);
    AResolved[i].Name := AResolution.Nodes[i].Name;
    AResolved[i].Version := AResolution.Nodes[i].Version;
    AResolved[i].CommitSHA := AResolution.Nodes[i].CommitSHA;
    AResolved[i].RefKind := AResolution.Nodes[i].RefKind;
    AResolved[i].ReachableFrom := AResolution.Nodes[i].ReachableFrom;
    AResolved[i].SourceIdentity := AResolution.Nodes[i].SourceIdentity;
    AResolved[i].PatchHash := AResolution.Nodes[i].Dep.PatchHash;
    AResolved[i].ConstraintFingerprint :=
      AResolution.Nodes[i].ConstraintFingerprint;
    AResolved[i].SrcOriginal := AResolution.Nodes[i].Dep.SrcOriginal;
    AResolved[i].SrcKind := AResolution.Nodes[i].Dep.SrcKind;
    AResolved[i].SrcHost := AResolution.Nodes[i].Dep.SrcHost;
    AResolved[i].SrcHostName := AResolution.Nodes[i].Dep.SrcHostName;
    AResolved[i].SrcLocator := AResolution.Nodes[i].Dep.SrcLocator;
    AResolved[i].ResolvedURL := AResolution.Nodes[i].ResolvedURL;
    AResolved[i].UnitDir := AResolution.Nodes[i].UnitDir;
    SetLength(AResolved[i].UnitSubdirs,
      Length(AResolution.Nodes[i].UnitSubdirs));
    for j := 0 to High(AResolution.Nodes[i].UnitSubdirs) do
      AResolved[i].UnitSubdirs[j] :=
        AResolution.Nodes[i].UnitSubdirs[j];
    AResolved[i].Archive := AResolution.Nodes[i].Archive;
    AResolved[i].ArchiveHash := AResolution.Nodes[i].ArchiveHash;
    AResolved[i].RegistryOrigin := AResolution.Nodes[i].RegistryOrigin;
    AResolved[i].RegistryRecord := AResolution.Nodes[i].RegistryRecord;
    if AResolution.Nodes[i].Hash <> '' then
      AResolved[i].Hash := AResolution.Nodes[i].Hash
    else
      AResolved[i].Hash := 'sha256:(unfetched)';
  end;
end;

type
  { A network-free install (--offline, --frozen's registry check, or the
    v3-to-v4 upgrade) found that the manifest no longer agrees with the
    lock. Fact is the disagreement alone. The message adds the mode label
    and the hint for an ordinary network-free install, an online install;
    the upgrade gives its own hint instead, because an online install
    refuses the v3 lock it would leave (ADR-0052 section 5). }
  ELockDisagreement = class(EVerifyError)
  private
    FFact: string;
  public
    constructor CreateFact(const AMode, AFact, AHint: string);
    property Fact: string read FFact;
  end;

  { The v3-to-v4 upgrade found no usable copy of a locked archive while
    staging. The transaction replaces it with one message naming every
    missing archive, so one restore covers them all. }
  EUpgradeArchiveMissing = class(ELockfileError);

  { A locked archive the upgrade cannot re-derive a module from: Path is
    project-relative, as the user sees it. }
  TUpgradeMissingArchive = record
    Name, Path: string;
  end;
  TUpgradeMissingArchiveArray = array of TUpgradeMissingArchive;

constructor ELockDisagreement.CreateFact(const AMode, AFact, AHint: string);
begin
  inherited Create(AMode + ' ' + AFact + '. ' + AHint);
  FFact := AFact;
end;

procedure VerifyOfflineAgainstLockfile(const AResolved: array of TResolved;
  const ALockEntries: array of TResolved;
  const ACheckTreeHash: Boolean); forward;

{ A path as the user sees it: project-relative inside the project, with '/'
  separators on every platform. }
function ProjectDisplayPath(const AProjectRoot, APath: string): string;
var RootAbs, PathAbs: string;
begin
  Result := APath;
  if (AProjectRoot <> '') and (APath <> '') then
  begin
    RootAbs := IncludeTrailingPathDelimiter(ExpandFileName(AProjectRoot));
    PathAbs := ExpandFileName(APath);
    if Copy(PathAbs, 1, Length(RootAbs)) = RootAbs then
      Result := Copy(PathAbs, Length(RootAbs) + 1, MaxInt);
  end;
  {$IFDEF MSWINDOWS}
  Result := StringReplace(Result, '\', '/', [rfReplaceAll]);
  {$ENDIF}
end;

const
  SCHEMA_UPGRADE_ALTERNATIVE = ' To give up the version-stable migration, '
    + 'delete `' + LWPT.Core.LOCKFILE + '` and run `' + PROGRAM_NAME
    + ' install`; that needs network access and moves range dependencies '
    + 'to their newest matching versions.';

function SchemaUpgradePrefix: string;
begin
  Result := '`' + PROGRAM_NAME + ' repair` cannot upgrade `'
    + LWPT.Core.LOCKFILE + '` from schema v3: ';
end;

{ A missing or mismatching archive anchor during the v3-to-v4 upgrade
  (ADR-0052 section 5). The --offline hint would point at an online install,
  which refuses the remaining v3 lock. }
function SchemaUpgradeArchiveMessage(const AName, ADisplayPath: string): string;
begin
  Result := SchemaUpgradePrefix + 'the archive for "' + AName + '" at `'
    + ADisplayPath + '` is missing or does not match its locked '
    + '`archiveHash`, and the per-user cache has no matching copy. Restore '
    + 'that exact archive, for example from version control, and run `'
    + PROGRAM_NAME + ' repair` again.' + SCHEMA_UPGRADE_ALTERNATIVE;
end;

{ Every locked archive the upgrade lacks, in one message; a single one
  keeps the message above. }
function SchemaUpgradeArchivesMessage(
  const AMissing: TUpgradeMissingArchiveArray): string;
var Listed: string; i: Integer;
begin
  if Length(AMissing) = 1 then
    Exit(SchemaUpgradeArchiveMessage(AMissing[0].Name, AMissing[0].Path));
  Listed := '';
  for i := 0 to High(AMissing) do
  begin
    if (i > 0) and (Length(AMissing) = 2) then Listed := Listed + ' and '
    else if (i > 0) and (i = High(AMissing)) then Listed := Listed + ', and '
    else if i > 0 then Listed := Listed + ', ';
    Listed := Listed + 'for "' + AMissing[i].Name + '" at `'
      + AMissing[i].Path + '`';
  end;
  Result := SchemaUpgradePrefix + 'the archives ' + Listed + ' are missing '
    + 'or do not match their locked `archiveHash`, and the per-user cache '
    + 'has no matching copy. Restore those exact archives, for example from '
    + 'version control, and run `' + PROGRAM_NAME + ' repair` again.'
    + SCHEMA_UPGRADE_ALTERNATIVE;
end;

function SchemaUpgradeProofMessage(const AName, ADisplayPath: string): string;
begin
  Result := SchemaUpgradePrefix + 'the registry proof document for "' + AName
    + '" at `' + ADisplayPath + '` is missing or does not match its hash, '
    + 'and the per-user document store has no matching copy. Restore that '
    + 'exact document, for example from version control, and run `'
    + PROGRAM_NAME + ' repair` again.' + SCHEMA_UPGRADE_ALTERNATIVE;
end;

{ The upgrade keeps every locked version and never resolves or fetches, so
  it needs the manifest the v3 lock was written from and every archive that
  lock names. One message names all of them: the dependency that
  disagrees, and each locked archive that neither the project nor the
  per-user cache holds, so a single restore makes the next repair succeed.
  Each missing archive is named by its project-relative path. }
function SchemaUpgradeAgreementMessage(const AFact: string;
  const AMissingArchives: TUpgradeMissingArchiveArray): string;
var Restore: string; i: Integer;
begin
  Restore := 'the ' + MANIFEST_FILE + ' that `' + LWPT.Core.LOCKFILE
    + '` was written from';
  if Length(AMissingArchives) = 1 then
    Restore := Restore + ' and the missing locked archive `'
      + AMissingArchives[0].Path + '`'
  else if Length(AMissingArchives) > 1 then
  begin
    Restore := Restore + ' and the missing locked archives ';
    for i := 0 to High(AMissingArchives) do
    begin
      if i > 0 then Restore := Restore + ', ';
      Restore := Restore + '`' + AMissingArchives[i].Path + '`';
    end;
  end;
  Result := SchemaUpgradePrefix + 'the manifest does not agree with the '
    + 'lockfile: ' + AFact + '. Restore ' + Restore + ', for example from '
    + 'version control, run `' + PROGRAM_NAME + ' repair`, and then change '
    + 'the manifest and run `' + PROGRAM_NAME + ' install`.'
    + SCHEMA_UPGRADE_ALTERNATIVE;
end;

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
  Result := Length(ListDirectoryEntries(ARollbackRoot, '*.rollback',
    faAnyFile)) > 0;
end;

function RecoverRollbackRoot(const ARollbackRoot: string): string;
var
  Entries: TLWPTDirectoryEntries;
  BackupPath, Destination: string;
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
    Entries := ListDirectoryEntries(ARollbackRoot, '*.rollback', faAnyFile);
    for EntryIndex := 0 to High(Entries) do
      Markers.Add(ARollbackRoot + '/' + Copy(Entries[EntryIndex].Name, 1,
        Length(Entries[EntryIndex].Name) - Length('.rollback')));
    for MarkerIndex := 0 to Markers.Count - 1 do
    begin
      BackupPath := Markers[MarkerIndex];
      try
        Destination := AtomicRetainedDestination(BackupPath);
        if Destination = '' then
          AppendRollbackFailure(Result,
            'rollback metadata is unreadable: ' + BackupPath)
        else
          TryRollbackRestore(BackupPath, Destination,
            'failed to recover "' + Destination + '" from '
            + BackupPath, Result);
      except
        on E: Exception do
          AppendRollbackFailure(Result,
            'failed to inspect rollback entry "' + BackupPath
            + '": ' + E.Message);
      end;
    end;
  finally
    Markers.Free;
  end;
  if Result = '' then WipeDir(ARollbackRoot);
end;

function RecoverPendingTransactions(const ATmpRoot: string): string;
var
  Entries: TLWPTDirectoryEntries;
  i: Integer;
  Candidate, Failures: string;
begin
  Result := '';
  if not LongPathDirectoryExists(ATmpRoot) then Exit;
  Entries := ListDirectoryEntries(ATmpRoot, '*', faAnyFile);
  for i := 0 to High(Entries) do
  begin
    if (Entries[i].Attr and faDirectory) = 0 then Continue;
    Candidate := IncludeTrailingPathDelimiter(ATmpRoot) + Entries[i].Name;
    if not LongPathFileExists(Candidate + '/transaction.state') then Continue;
    Failures := RecoverRollbackRoot(Candidate);
    if Failures <> '' then
      AppendRollbackFailure(Result, Failures);
  end;
end;

type
  { What a transaction's lockfile diff may prune. Manifest mutations
    (`add`, `remove`, `update`) prune the full diff (ADR-0019, ADR-0039).
    Plain `install` prunes only the replaced archives of packages that stay
    in the lock (ADR-0054). Frozen, offline and schema-upgrade transactions
    prune nothing. }
  TOrphanPruneScope = (
    opsNone,
    opsReplacedArchives,
    opsLockDiff
  );

function CollectOrphanedPackagePaths(
  const AOldLock, ANewLock: array of TResolved;
  const AModulesRoot, AArchivesRoot: string;
  const AScope: TOrphanPruneScope;
  out APaths: TStringArray): Integer; forward;

const
  IncludePolicy = 'include=';
  ExcludePolicy = 'exclude=';

function SourceWithoutPolicy(const ADep: TDependency;
  const ACustomSources: TCustomSourceArray;
  const AProjectRoot: string): string;
var Custom: TCustomSource;
  LocalPath, RootPath: string;
begin
  case ADep.SrcKind of
    skLocal:
    begin
      LocalPath := ResolveProjectPath(AProjectRoot, ADep.SrcLocator);
      RootPath := ExpandFileName(AProjectRoot);
      { Workspace discovery normalizes its local paths to absolute paths.
        Preserve a checkout-independent identity for every source below the
        project root regardless of how the dependency was spelled. }
      if (RootPath <> '') and IsPathInside(RootPath, LocalPath) then
        LocalPath := ExtractRelativePath(
          IncludeTrailingPathDelimiter(RootPath), LocalPath);
      Result := 'local|' + StringReplace(LocalPath, '\', '/', [rfReplaceAll]);
    end;
    skWorkspace:
      Result := 'workspace|' + LowerCase(ADep.Name);
    skURL:
      Result := 'url|' + ADep.SrcLocator;
    { Identity is (origin identity, name); no alias and no contact URL
      (ADR-0051), so moving an origin or its mirrors changes nothing. }
    skRegistry:
      Result := 'registry|' + ADep.RegistryOrigin + '|' + ADep.Name;
    skGitHost:
    begin
      Result := 'git|' + GitRepoURL(ADep, ACustomSources);
      if ADep.SrcHost = hkCustom then
      begin
        ResolveCustomSourceOrDie(ADep, ACustomSources, Custom);
        Result := Result + '|' + Custom.ArchiveTemplate;
      end;
    end;
  end;
end;

function SamePackageSource(const ADep: TDependency; const AEntry: TResolved;
  const ACustomSources: TCustomSourceArray; const AProjectRoot: string): Boolean;
var
  Source, FetchRef: string;
begin
  if AEntry.SrcKind <> ADep.SrcKind then Exit(False);
  { A direct URL can contain the same text as a policy separator. Always
    compare the actual locators parsed from the two declarations. }
  if (ADep.SrcKind = skURL) and (AEntry.SrcLocator <> ADep.SrcLocator) then Exit(False);
  if (ADep.SrcKind = skGitHost) and (ADep.SrcHost = hkCustom) then
  begin
    FetchRef := AEntry.CommitSHA;
    if FetchRef = '' then FetchRef := AEntry.Version;
    if (AEntry.ResolvedURL = '') or
       (FetchURL(ADep, FetchRef, ACustomSources) <> AEntry.ResolvedURL) then Exit(False);
  end;
  if AEntry.SourceIdentity = '' then Exit(AEntry.SrcOriginal = ADep.SrcOriginal);
  Source := SourceWithoutPolicy(ADep, ACustomSources, AProjectRoot);
  Result := (AEntry.SourceIdentity = Source)
    or (Pos(Source + '|' + IncludePolicy, AEntry.SourceIdentity) = 1)
    or (Pos(Source + '|' + ExcludePolicy, AEntry.SourceIdentity) = 1);
end;

function CanonicalDependencyIdentity(const ADep: TDependency;
  const ACustomSources: TCustomSourceArray; const AProjectRoot: string): string;
var
  Policy: TStringList;
  k: Integer;
begin
  Result := SourceWithoutPolicy(ADep, ACustomSources, AProjectRoot);
  Policy := TStringList.Create;
  try
    Policy.Sorted := True;
    Policy.CaseSensitive := True;
    { Manifest intake canonicalizes each extraction-policy set once. Keep
      that exact case-sensitive representation for artifact identity. }
    Policy.Duplicates := dupIgnore;
    for k := 0 to High(ADep.IncludeGlobs) do
      Policy.Add(IncludePolicy + ADep.IncludeGlobs[k]);
    for k := 0 to High(ADep.ExcludeGlobs) do
      Policy.Add(ExcludePolicy + ADep.ExcludeGlobs[k]);
    for k := 0 to Policy.Count - 1 do Result := Result + '|' + Policy[k];
  finally
    Policy.Free;
  end;
end;

function FindWorkspace(const AWorkspaces: TWorkspaceArray;
  const AName: string; out AWorkspace: TWorkspace): Boolean;
var k: Integer;
begin
  for k := 0 to High(AWorkspaces) do
    if SameText(AWorkspaces[k].Name, AName) then
    begin
      AWorkspace := AWorkspaces[k];
      Exit(True);
    end;
  AWorkspace := Default(TWorkspace);
  Result := False;
end;

{ An explicit dependency may share a discovered member's name while
  selecting a different source. Apply the same identity check to the
  staged graph, the locked graph and the frozen source comparison. }
function MatchWorkspaceSource(const AWorkspaces: TWorkspaceArray;
  const AProjectRoot: string; const ADep: TDependency;
  out AMember: TWorkspace): Boolean;
var
  SourcePath, MemberPath: string;
begin
  if (ADep.SrcKind <> skLocal)
     or not FindWorkspace(AWorkspaces, ADep.Name, AMember) then Exit(False);
  SourcePath := ExcludeTrailingPathDelimiter(ResolveProjectPath(
    AProjectRoot, ADep.SrcLocator));
  MemberPath := ExcludeTrailingPathDelimiter(ExpandFileName(AMember.Path));
  Result := (SourcePath = MemberPath) or PathsReferToSameObject(SourcePath, MemberPath);
end;

procedure RequirePatchableSource(const AContext: TManifestContext; const ADep: TDependency);
var
  Member: TWorkspace;
  Path: string;
begin
  if ADep.SrcKind = skWorkspace then
    raise EManifestError.Create('cannot patch a workspace member: ' + ADep.Name);
  if ADep.SrcKind <> skLocal then Exit;
  { A local alias can name a member under another dependency key. }
  Path := ResolveProjectPath(AContext.ProjectRoot, ADep.SrcLocator);
  for Member in AContext.Manifest.Workspaces do
    if PathsReferToSameObject(Path, Member.Path) then
      raise EManifestError.Create('cannot patch a workspace member: ' + ADep.Name);
end;

procedure RequireCurrentMember(const AMember: TWorkspace);
begin
  { A consumer filter can omit a member manifest which contributed edges. }
  if SHA256File(AMember.Path + MANIFEST_FILE) <> AMember.ManifestHash then
    raise EFetchError.CreateFmt(
      'workspace manifest for "%s" changed during resolution, retry install',
      [AMember.Name]);
end;

function ProvesLiteralAlias(const AEntry: TResolved): Boolean;
begin
  { Both locked walks check the fingerprint against the complete graph
    after discovery. A partial walk may still be missing the tag edge. }
  Result := (AEntry.ConstraintFingerprint <> '')
    and (Length(AEntry.CommitSHA) = GIT_OBJECT_ID_LENGTH);
end;

function RequireGitTag(const AKind: TVersionKind; const ARefKind: string;
  const ARequireEvidence: Boolean): Boolean;
begin
  { A version-shaped branch does not prove a SemVer selection. An old
    lock without recorded kind may be read, but a named update needs
    fresh evidence before it can reuse the selection. }
  Result := (AKind in [vkSemverRange, vkSemverExact])
    and (ARefKind <> RefKindTag)
    and ((ARefKind = RefKindBranch) or ARequireEvidence);
end;

procedure CheckGitRequirements(const ANode: TResolveNode);
var k: Integer;
begin
  if ANode.Dep.SrcKind <> skGitHost then Exit;
  for k := 0 to High(ANode.Kinds) do
    if ANode.Kinds[k] = vkNone then
      raise EManifestError.CreateFmt(
        'git dependency "%s" (required by %s) needs a version, ref or commit',
        [ANode.Name, ANode.Requirers[k]]);
end;

function FollowChildDependency(const ADep: TDependency;
  const AIsMember: Boolean): Boolean;
begin
  { A member is a development root only when discovered by this project.
    Loading its manifest as a root would also enable unrelated root settings. }
  Result := AIsMember or (ADep.DeclaredIn <> dsDevDependencies);
end;

function WorkspaceNames(const AWorkspaces: TWorkspaceArray): string;
var k: Integer;
begin
  Result := '';
  for k := 0 to High(AWorkspaces) do
  begin
    if Result <> '' then Result := Result + ', ';
    Result := Result + AWorkspaces[k].Name;
  end;
  if Result = '' then Result := '(none - no [workspaces] declared)';
end;

procedure NormalizeWorkspaceDependency(const ADep: TDependency;
  const ARequiredBy: string; const AWorkspaces: TWorkspaceArray;
  out ANormalized: TDependency);
var Workspace: TWorkspace;
begin
  ANormalized := ADep;
  if ADep.SrcKind <> skWorkspace then Exit;
  if not FindWorkspace(AWorkspaces, ADep.Name, Workspace) then
    raise EManifestError.CreateFmt(
      'workspace dependency "%s" required by %s was not found; '
      + 'available workspaces: %s',
      [ADep.Name, ARequiredBy, WorkspaceNames(AWorkspaces)]);
  case ADep.VersionKind of
    vkNone:;
    vkSemverRange, vkSemverExact:
      if (Valid(Workspace.Version, DefaultSemverOptions) = '')
         or not Satisfies(Workspace.Version, ADep.VersionSpec,
           DefaultSemverOptions) then
        raise EManifestError.CreateFmt(
          'workspace dependency "%s" required by %s wants "%s", '
          + 'but discovered workspace version is "%s"',
          [ADep.Name, ARequiredBy, ADep.VersionSpec, Workspace.Version]);
  else
    raise EManifestError.CreateFmt(
      'workspace dependency "%s" required by %s uses unsupported '
      + 'version requirement "%s"',
      [ADep.Name, ARequiredBy, ADep.VersionSpec]);
  end;
  { A workspace requirement and its auto-discovered root node describe one
    candidate. Preserve the requirement fields for diagnostics/fingerprints,
    but normalize the source to the discovered local path before identity
    comparison, selection, and staging. }
  ANormalized.SrcKind := skLocal;
  ANormalized.SrcLocator := Workspace.Path;
end;

{ Fold an ordered constraint-line set into the fingerprint the frozen
  verifier compares.

  Every line — including the last — is followed by
  CONSTRAINT_FINGERPRINT_SEPARATOR, reproducing TStrings.Text's trailing
  line break. This is a per-line terminator, not a between-lines join:
  tidying it to a join would drop the final separator and silently change
  every committed fingerprint.

  The digest input must be byte-identical on every platform: a lockfile is
  written on one machine and verified on another. TStrings.Text joins with
  the PLATFORM line ending (LF on Unix, CRLF on Windows), so hashing it made
  a lockfile written on POSIX fail `--frozen` on Windows with "accumulated
  constraints changed" on identical constraints — the tree-hash separator
  bug (#78) in a second guise. The separator is therefore pinned rather than
  inherited, exactly like TREE_HASH_PATH_SEPARATOR.

  Pinning to LF keeps every fingerprint ever computed on an LF platform
  byte-identical (committed lockfiles stay valid); only Windows-written
  digests change, and those could never verify anywhere else. }
function ConstraintFingerprintForLines(const ALines: TStrings): string;
var Folded: string; k: Integer;
begin
  Folded := '';
  for k := 0 to ALines.Count - 1 do
    Folded := Folded + ALines[k] + CONSTRAINT_FINGERPRINT_SEPARATOR;
  Result := 'sha256:' + SHA256Hex(BytesOf(Folded));
end;

{ Order the constraint lines by 8-bit ordinal value, byte for byte.
  CompareStr is ordinal on every platform; the locale collations
  (AnsiCompareText, which a default TStringList.Sort applies, and
  AnsiCompareStr, which CaseSensitive := True would apply) both route
  through CompareStringW on Windows, where '-' and ''' are
  primary-ignorable. A dep accumulating two requirement lines that differ
  only in such a character would then sort differently on Windows and
  recompute the fingerprint there — the very cross-platform drift this
  digest exists to prevent, in the ordering rather than the separator. The
  sibling identity folds pin case (CanonicalDependencyIdentity,
  CanonicalizePathGlobs set CaseSensitive := True); this one goes further to
  a fully ordinal comparator because its inputs carry package-name
  punctuation those word-sorts fold away. }
function CompareConstraintLinesOrdinal(AList: TStringList;
  AIndex1, AIndex2: Integer): Integer;
begin
  Result := CompareStr(AList[AIndex1], AList[AIndex2]);
end;

function ConstraintFingerprintForNode(const ANode: TResolveNode;
  const AProjectRoot: string): string;
var Lines: TStringList; k: Integer;
begin
  Lines := TStringList.Create;
  try
    for k := 0 to High(ANode.Specs) do
      Lines.Add(IntToStr(Ord(ANode.Kinds[k])) + '|' + ANode.Specs[k]
        + '|' + ANode.Requirers[k]);
    Lines.Add('source|' + CanonicalDependencyIdentity(ANode.Dep,
      ANode.CustomSources, AProjectRoot));
    Lines.CustomSort(@CompareConstraintLinesOrdinal);
    Result := ConstraintFingerprintForLines(Lines);
  finally
    Lines.Free;
  end;
end;

function FindNode(var R: TResolution; const AName: string): Integer;
var i: Integer;
begin
  Result := -1;
  for i := 0 to High(R.Nodes) do
    if SameText(R.Nodes[i].Name, AName) then Exit(i);
end;

{ Record a constraint on a package, creating its node if new.
  Returns the node index and whether the node was newly created. }
function TouchNode(var R: TResolution; const ADep: TDependency;
  const ARequiredBy, ASourceIdentity: string;
  out AIsNew: Boolean): Integer;
var idx, n: Integer;
begin
  idx := FindNode(R, ADep.Name);
  AIsNew := idx < 0;
  if AIsNew then
  begin
    n := Length(R.Nodes);
    SetLength(R.Nodes, n + 1);
    R.Nodes[n] := Default(TResolveNode);
    R.Nodes[n].Name := ADep.Name;
    R.Nodes[n].Dep  := ADep;
    idx := n;
  end;
  n := Length(R.Nodes[idx].Specs);
  SetLength(R.Nodes[idx].Specs, n + 1);
  SetLength(R.Nodes[idx].Kinds, n + 1);
  SetLength(R.Nodes[idx].Requirers, n + 1);
  SetLength(R.Nodes[idx].SourceIdentities, n + 1);
  R.Nodes[idx].Specs[n]     := ADep.VersionSpec;
  R.Nodes[idx].Kinds[n]     := ADep.VersionKind;
  R.Nodes[idx].Requirers[n] := ARequiredBy;
  R.Nodes[idx].SourceIdentities[n] := ASourceIdentity;
  Result := idx;
end;

{ Locate a module's own manifest inside its extracted/copied tree.

  Include-filtered deps keep their repo-relative path prefix (the
  filter never re-roots the tree — committed zero-install state stays
  byte-identical to what the filter produced), so a monorepo package
  fetched via include = ["packages/<name>/**"] carries its lwpt.toml
  at <UnitDir>/packages/<name>/lwpt.toml, not at the module root.

  The module's manifest is the SHALLOWEST lwpt.toml in the tree
  (breadth-first; the root wins outright when present). Two manifests
  at the same minimal depth are ambiguous — there is no defensible
  winner, so we return False and the caller falls back to the
  manifest-less behavior (emit the module root, walk no deps).
  Hidden dirs (leading '.') and directory symlinks are not descended
  into — skLocal trees can contain links, and walking through one
  invites cycles plus duplicate (falsely "ambiguous") sightings of the
  same manifest. Depth is additionally capped at MAX_MANIFEST_SCAN_DEPTH
  as a backstop for link flavors FindFirst does not report (past the cap
  the module falls back to manifest-less behavior). On success, ARelDir
  is the manifest's directory relative to AUnitDir with '/' separators
  ('' when the manifest sits at the module root). }
function FindModuleManifest(const AUnitDir: string;
  out ARelDir: string): Boolean;
const
  MAX_MANIFEST_SCAN_DEPTH = 16;
var
  Current, Next, Hits: TStringList;
  Entries: TLWPTDirectoryEntries;
  i, EntryIndex, Depth: Integer;
  Name: string;
  Base, RelPrefix: string;
begin
  Result := False;
  ARelDir := '';
  if not LongPathDirectoryExists(AUnitDir) then Exit;

  Current := TStringList.Create;
  Next    := TStringList.Create;
  Hits    := TStringList.Create;
  try
    Current.Add('');
    Depth := 0;
    while (Current.Count > 0) and (Depth < MAX_MANIFEST_SCAN_DEPTH) do
    begin
      Hits.Clear;
      Next.Clear;
      for i := 0 to Current.Count - 1 do
      begin
        Base := IncludeTrailingPathDelimiter(AUnitDir);
        RelPrefix := Current[i];
        if RelPrefix <> '' then
          Base := Base + RelPrefix + '/';
        if LongPathFileExists(Base + MANIFEST_FILE) then
          Hits.Add(RelPrefix);
        Entries := ListDirectoryEntries(Base, '*', faAnyFile or faSymLink);
        for EntryIndex := 0 to High(Entries) do
        begin
          Name := Entries[EntryIndex].Name;
          if (Name <> '') and (Name[1] = '.') then Continue;
          if (Entries[EntryIndex].Attr and faSymLink) <> 0 then Continue;
          if (Entries[EntryIndex].Attr and faDirectory) = 0 then Continue;
          if RelPrefix = '' then
            Next.Add(Name)
          else
            Next.Add(RelPrefix + '/' + Name);
        end;
      end;
      if Hits.Count = 1 then
      begin
        ARelDir := Hits[0];
        Exit(True);
      end;
      if Hits.Count > 1 then Exit(False);
      Current.Assign(Next);
      Inc(Depth);
    end;
  finally
    Current.Free;
    Next.Free;
    Hits.Free;
  end;
end;

{ ===========================================================================
  Locked registry selections (ADR-0051 decision 4)
  =========================================================================== }

{ One committed proof document, which must hash to its name, within the
  per-document verification limit. }
function ReadRegistryProofDocument(const AArchivesRoot, AHash: string): TBytes;
begin
  Result := ReadLockedRegistryDocument(AArchivesRoot, '', AHash,
    DefaultRegistryVerificationLimits.DocumentBytes);
end;

{ Verifies a lock table's committed selection proof against the lock's
  claims for ARecords (ADR-0051 decision 4) and returns the authenticated
  records in the same order, with the exact proof bytes in ASelection. The
  documents are loaded under the bounded policy of
  LoadLockedRegistrySelection; AStateRoot lets a missing one come from the
  per-user document store. }
function VerifyCommittedRegistryProof(const AArchivesRoot, AStateRoot: string;
  const ATable: TLWPTRegistryLockTable; const ATrust: TLWPTRegistryTrust;
  const ARecords: TLWPTRegistryLockedRecordArray;
  out AVerified: TLWPTVerifiedRegistrySelection;
  out ASelection: TLWPTRegistryLockedSelection; out AReason: string): Boolean;
var
  Claims: TLWPTRegistryLockedClaims;
  Hashes: TStringArray;
  Index: Integer;
begin
  Result := False;
  AReason := '';
  AVerified := Default(TLWPTVerifiedRegistrySelection);
  ASelection := Default(TLWPTRegistryLockedSelection);
  try
    if ATable.TrustKeyId <> ATrust.KeyId then
      raise ELWPTRegistryError.CreateStable('registry_pin_changed',
        'trust pin for ' + ATable.Identity + ' changed');
    SetLength(Hashes, Length(ARecords));
    for Index := 0 to High(ARecords) do
      Hashes[Index] := ARecords[Index].RecordHash;
    ASelection := LoadLockedRegistrySelection(AArchivesRoot, AStateRoot, ATable,
      Hashes, DefaultRegistryVerificationLimits);
    Claims := Default(TLWPTRegistryLockedClaims);
    Claims.Checkpoint := ATable.Checkpoint;
    Claims.Signature := ATable.Signature;
    Claims.Snapshot := ATable.Snapshot;
    Claims.KeyId := ATable.KeyId;
    Claims.Sequence := ATable.Sequence;
    Claims.PublishedAt := ATable.PublishedAt;
    Claims.ExpiresAt := ATable.ExpiresAt;
    Claims.Records := Copy(ARecords);
    AVerified := VerifyRegistryLockedSelection(ASelection, ATrust, Claims);
    Result := True;
  except
    on E: Exception do AReason := E.Message;
  end;
end;

{ The lock's claims for AIdentity's registry entries, sorted by record hash
  without repeats. }
function RegistryClaimsFor(const AEntries: array of TResolved;
  const AIdentity: string): TLWPTRegistryLockedRecordArray;
var
  Order: TStringList;
  k: Integer;
  Entry: TResolved;
begin
  Result := nil;
  Order := TStringList.Create;
  try
    Order.Sorted := True;
    Order.Duplicates := dupIgnore;
    Order.CaseSensitive := True;
    for k := 0 to High(AEntries) do
      if (AEntries[k].SrcKind = skRegistry)
         and (AEntries[k].RegistryOrigin = AIdentity)
         and (AEntries[k].RegistryRecord <> '') then
        Order.AddObject(AEntries[k].RegistryRecord, TObject(PtrInt(k)));
    SetLength(Result, Order.Count);
    for k := 0 to Order.Count - 1 do
    begin
      Entry := AEntries[PtrInt(Order.Objects[k])];
      Result[k].RecordHash := Entry.RegistryRecord;
      Result[k].Name := Entry.Name;
      Result[k].Version := Entry.Version;
      Result[k].ArchiveHash := Entry.ArchiveHash;
    end;
  finally
    Order.Free;
  end;
end;

{ A signed record dependency as a graph requirement. The online resolver
  and the frozen walk build it identically, so both graphs, and therefore
  both constraint fingerprints, agree. }
function RegistryRecordRequirement(
  const ADependency: TLWPTRegistryDependency): TDependency;
begin
  Result := Default(TDependency);
  Result.Name := ADependency.Name;
  Result.SrcOriginal := REGISTRY_SOURCE_PREFIX + ':' + ADependency.Name;
  Result.SrcKind := skRegistry;
  Result.SrcLocator := ADependency.Name;
  Result.RegistryOrigin := ADependency.Origin;
  Result.VersionSpec := ADependency.Version;
  if Valid(Result.VersionSpec, DefaultSemverOptions) = Result.VersionSpec then
    Result.VersionKind := vkSemverExact
  else
    Result.VersionKind := vkSemverRange;
end;

procedure RequireInstallableRegistryName(const ARequirer, AName: string);
begin
  if not ValidRegistryPackageName(AName) then
    raise EManifestError.CreateFmt(
      '"%s" requires registry package "%s", whose name cannot be '
      + 'installed: consumers accept only [a-z0-9][a-z0-9_-]{0,127}',
      [ARequirer, AName]);
end;

{ The extracted manifest must name the signed record's package and version
  before any of its bytes are used. }
procedure RequireRegistryManifestIdentity(const AName, AVersion,
  ATree: string);
var RelDir, Path: string; Manifest: TManifest;
begin
  if not FindModuleManifest(ATree, RelDir) then
    raise ELWPTRegistryError.CreateStable(
      'registry_manifest_identity_mismatch', 'archive of ' + AName
      + '@' + AVersion + ' contains no ' + MANIFEST_FILE);
  Path := IncludeTrailingPathDelimiter(ATree);
  if RelDir <> '' then Path := Path + RelDir + '/';
  Manifest := LoadManifest(Path + MANIFEST_FILE, False);
  if (Manifest.Name <> AName) or (Manifest.Version <> AVersion) then
    raise ELWPTRegistryError.CreateStable(
      'registry_manifest_identity_mismatch', 'archive manifest declares '
      + Manifest.Name + '@' + Manifest.Version + ', but the signed record '
      + 'is ' + AName + '@' + AVersion);
end;

{ ADR-0051 decision 5: only the root and workspace members, whose trust
  roots the root owns, declare registry dependencies in this version. }
procedure RefuseNestedRegistryDependency(const ANode: TDependency;
  const AChild: TDependency);
begin
  if AChild.SrcKind = skRegistry then
    raise EManifestError.CreateFmt(
      'dependency "%s" (%s source) declares registry dependency '
      + '"%s" in its %s; registry dependencies may be declared '
      + 'only in the root manifest and workspace members. '
      + 'Declare "%s" in the root %s instead',
      [ANode.Name, SourceKindToStr(ANode.SrcKind), AChild.Name,
       MANIFEST_FILE, AChild.Name, MANIFEST_FILE]);
end;

{ An alias a workspace member shares with the root names the same identity
  and pin (ADR-0051); the member's own table is otherwise used only when it
  is published. }
{ Consult the same discovery snapshot during materialization, offline
  restore and frozen verification. An explicit member can filter out its
  own manifest. A dependency outside the workspace has only its installed
  manifest, possibly below a directory prefix. }
function GraphManifest(const AWorkspaces: TWorkspaceArray;
  const AProjectRoot: string; const ADep: TDependency;
  const AUnitDir: string; out AChild: TManifest;
  out ARelDir: string; out AIsMember: Boolean): Boolean;
var
  Member: TWorkspace;
  Base: string;
begin
  AIsMember := MatchWorkspaceSource(AWorkspaces, AProjectRoot, ADep, Member);
  if AIsMember then
  begin
    ARelDir := '';
    AChild := Default(TManifest);
    AChild.Name := Member.Name;
    AChild.Version := Member.Version;
    AChild.Units := Member.Units;
    AChild.Deps := Member.Deps;
    AChild.CustomSources := Member.CustomSources;
    AChild.Registries := Member.Registries;
    Exit(True);
  end;
  if not FindModuleManifest(AUnitDir, ARelDir) then Exit(False);
  Base := IncludeTrailingPathDelimiter(AUnitDir);
  if ARelDir <> '' then Base := Base + ARelDir + '/';
  AChild := LoadManifest(Base + MANIFEST_FILE, False);
  Result := True;
end;

procedure CheckMemberRegistries(const ARootMan, AMember: TManifest;
  const AMemberName: string; AConsumer: TLWPTRegistryConsumer);
var
  k: Integer;
  RootDeclaration: TLWPTRegistryDeclaration;
begin
  for k := 0 to High(AMember.Registries) do
  begin
    if not FindRegistryDeclaration(ARootMan.Registries,
         AMember.Registries[k].Alias, RootDeclaration) then Continue;
    if (AMember.Registries[k].KeyId <> RootDeclaration.KeyId)
       or (AMember.Registries[k].PublicKey <> RootDeclaration.PublicKey)
       or ((AMember.Registries[k].Identity <> '')
         and (RootDeclaration.Identity <> '')
         and (AMember.Registries[k].Identity <> RootDeclaration.Identity)) then
      raise EManifestError.CreateFmt(
        'workspace member "%s" declares [registries.%s] with a different '
        + 'identity or pin than the root %s; an alias shared with the root '
        + 'must name the same identity and pin',
        [AMemberName, AMember.Registries[k].Alias, MANIFEST_FILE]);
    { The root omits identity: the member's identity constrains the one the
      root declaration locks or establishes, now or later. }
    if (AMember.Registries[k].Identity <> '')
       and (RootDeclaration.Identity = '') then
      AConsumer.SessionForAlias(RootDeclaration.Alias).RequireIdentity(
        AMember.Registries[k].Identity, AMemberName);
  end;
end;

type
  { Network-free verification of locked registry selections for --frozen and
    --offline (ADR-0051 decision 4). Origins resolve from the manifest and
    the lock, never from a contact; each selection is proven from its
    committed proof and the manifest pin, and its signed record supplies the
    node's edges. No registry client or transport is ever constructed. }
  TLockedRegistry = class
  private
    FConsumer: TLWPTRegistryConsumer;
    FRootMan: TManifest;
    FLock: TResolvedArray;
    FArchivesRoot, FStateRoot, FMode: string;
    { Verified claim sets, parallel to FPackages. }
    FVerifiedClaims: TStringList;
    FPackages: TLWPTRegistryPackageArray;
    FNotes: TStringList;
    procedure Fail(const AMessage: string);
    procedure NoteOnce(const AKey, AMessage: string);
  public
    { AStateRoot <> '' lets a missing committed proof document come from the
      per-user document store (--offline). AMode prefixes diagnostics. }
    constructor Create(AConsumer: TLWPTRegistryConsumer;
      const ARootMan: TManifest; const ALock: TResolvedArray;
      const AArchivesRoot, AStateRoot, AMode: string);
    destructor Destroy; override;
    { The origin identity of a registry requirement: a record dependency's
      own origin, else its alias's declared or locked identity. }
    function Origin(const ADep: TDependency; const ARequiredBy: string): string;
    { The authenticated record of AName's locked selection from AOrigin.
      Every call checks the entry, its origin's table, and the manifest pin,
      and binds the record to this entry's own claims; only the proof bytes
      of an identical claim set are verified once. Two entries can
      therefore never share one record. }
    function Verify(const AName, AOrigin: string): TLWPTRegistryPackage;
    { The trust root that pins AIdentity in the root manifest. }
    function TrustFor(const AIdentity, AName: string): TLWPTRegistryTrust;
    property Mode: string read FMode;
  end;

constructor TLockedRegistry.Create(AConsumer: TLWPTRegistryConsumer;
  const ARootMan: TManifest; const ALock: TResolvedArray;
  const AArchivesRoot, AStateRoot, AMode: string);
begin
  inherited Create;
  FConsumer := AConsumer;
  FRootMan := ARootMan;
  FLock := ALock;
  FArchivesRoot := AArchivesRoot;
  FStateRoot := AStateRoot;
  FMode := AMode;
  FNotes := TStringList.Create;
  FVerifiedClaims := TStringList.Create;
  FVerifiedClaims.CaseSensitive := True;
end;

destructor TLockedRegistry.Destroy;
begin
  FVerifiedClaims.Free;
  FNotes.Free;
  inherited Destroy;
end;

procedure TLockedRegistry.Fail(const AMessage: string);
begin
  raise ELockDisagreement.CreateFact(FMode, AMessage, 'Run `' + PROGRAM_NAME
    + ' install` online to resolve and prove it again.');
end;

procedure TLockedRegistry.NoteOnce(const AKey, AMessage: string);
begin
  if FNotes.IndexOf(AKey) >= 0 then Exit;
  FNotes.Add(AKey);
  WriteLn(ErrOutput, 'note: ', AMessage);
end;

function TLockedRegistry.Origin(const ADep: TDependency;
  const ARequiredBy: string): string;
var Session: TLWPTRegistrySession;
begin
  Result := ADep.RegistryOrigin;
  if Result <> '' then Exit;
  Session := FConsumer.SessionForAlias(RegistryAliasFor(FRootMan, ADep));
  Result := Session.Identity;
  if Result = '' then Result := Session.LockedIdentity;
  if Result = '' then
    Fail(Format('registry %s (used by "%s", required by %s) declares no '
      + 'identity, and %s records none for it', [Session.Alias, ADep.Name,
      ARequiredBy, LWPT.Core.LOCKFILE]));
end;

function TLockedRegistry.TrustFor(const AIdentity,
  AName: string): TLWPTRegistryTrust;
var Session: TLWPTRegistrySession; k: Integer;
begin
  for k := 0 to High(FRootMan.Registries) do
  begin
    Session := FConsumer.SessionForAlias(FRootMan.Registries[k].Alias);
    if (Session.Identity = AIdentity)
       or ((Session.Identity = '') and (Session.LockedIdentity = AIdentity)) then
      Exit(Session.Trust);
  end;
  Fail(Format('origin %s of "%s" is not declared by any [registries.<alias>] '
    + 'of the root %s, nor bound to one by %s', [AIdentity, AName,
    MANIFEST_FILE, LWPT.Core.LOCKFILE]));
end;

function TLockedRegistry.Verify(const AName,
  AOrigin: string): TLWPTRegistryPackage;
var
  Entry: TResolved;
  Found: Boolean;
  k: Integer;
  Table: TLWPTRegistryLockTable;
  Trust: TLWPTRegistryTrust;
  Claims: TLWPTRegistryLockedRecordArray;
  Verified: TLWPTVerifiedRegistrySelection;
  Selection: TLWPTRegistryLockedSelection;
  Reason, ClaimKey: string;
begin
  Found := False;
  Entry := Default(TResolved);
  for k := 0 to High(FLock) do
    if SameText(FLock[k].Name, AName) then
    begin
      Entry := FLock[k];
      Found := True;
      Break;
    end;
  if not Found then
    Fail(Format('manifest graph reaches registry dependency "%s" but %s has '
      + 'no entry for it', [AName, LWPT.Core.LOCKFILE]));
  if (Entry.SrcKind <> skRegistry) or (Entry.RegistryOrigin = '')
     or not RegistryHashIsCanonical(Entry.RegistryRecord) then
    Fail(Format('lock entry for "%s" records no registry selection; it is '
      + 'incompatible with a registry dependency', [AName]));
  if Entry.RegistryOrigin <> AOrigin then
    Fail(Format('registry origin of "%s" changed: the manifest resolves to '
      + '%s, but %s records %s', [AName, AOrigin, LWPT.Core.LOCKFILE,
      Entry.RegistryOrigin]));
  Found := False;
  Table := Default(TLWPTRegistryLockTable);
  for k := 0 to High(FConsumer.LockTables) do
    if FConsumer.LockTables[k].Identity = AOrigin then
    begin
      Table := FConsumer.LockTables[k];
      Found := True;
      Break;
    end;
  if not Found then
    Fail(Format('%s has no [registry."%s"] table proving "%s"',
      [LWPT.Core.LOCKFILE, AOrigin, AName]));
  Trust := TrustFor(AOrigin, AName);
  if Table.TrustKeyId <> Trust.KeyId then
    Fail(Format('trust pin for %s changed', [AOrigin]));
  { The signed record must name this node, not merely the lock key. }
  SetLength(Claims, 1);
  Claims[0].RecordHash := Entry.RegistryRecord;
  Claims[0].Name := AName;
  Claims[0].Version := Entry.Version;
  Claims[0].ArchiveHash := Entry.ArchiveHash;
  ClaimKey := AOrigin + #10 + Trust.KeyId + #10 + Trust.PublicKey + #10
    + Table.Checkpoint + #10 + Table.Signature + #10 + Claims[0].RecordHash
    + #10 + Claims[0].Name + #10 + Claims[0].Version + #10
    + Claims[0].ArchiveHash;
  k := FVerifiedClaims.IndexOf(ClaimKey);
  if k >= 0 then Exit(FPackages[k]);
  if not VerifyCommittedRegistryProof(FArchivesRoot, FStateRoot, Table, Trust,
       Claims, Verified, Selection, Reason) then
    Fail(Format('committed selection proof for "%s" from %s does not verify '
      + 'from the manifest pin: %s', [AName, AOrigin, Reason]));
  Result := Verified.Packages[0];
  FVerifiedClaims.Add(ClaimKey);
  SetLength(FPackages, Length(FPackages) + 1);
  FPackages[High(FPackages)] := Result;
  if Verified.ExpiresAt <= RegistryTimestampNow then
    NoteOnce('expired:' + AOrigin, 'the committed proof for ' + AOrigin
      + ' expired at ' + Verified.ExpiresAt + '; locked verification applies '
      + 'no expiry, and an online install renews it');
  if Result.Yanked then
    NoteOnce('yanked:' + AName, 'locked version ' + AName + '@'
      + Result.Version + ' is yanked upstream; it stays locked');
end;

{ Every regular file below ARoot as "file:<relative path>", and every link
  as "link:<relative path>". Directories are walked, not listed: a Git
  checkout keeps no empty directory. }
procedure CollectModuleTreeEntries(const ARoot, ARel: string;
  AList: TStringList);
var Entries: TLWPTDirectoryEntries; i: Integer; Rel: string;
begin
  Entries := ListDirectoryEntries(IncludeTrailingPathDelimiter(ARoot) + ARel,
    '*', faAnyFile or faSymLink);
  for i := 0 to High(Entries) do
  begin
    Rel := ARel + Entries[i].Name;
    if (Entries[i].Attr and faSymLink) <> 0 then
      AList.Add('link:' + Rel)
    else if (Entries[i].Attr and faDirectory) <> 0 then
      CollectModuleTreeEntries(ARoot, Rel + '/', AList)
    else
      AList.Add('file:' + Rel);
  end;
end;

{ The SHA-256 of one file's content, normalized as tree hashing normalizes
  it, so a CRLF checkout compares equal to its LF extraction. Streamed, as
  the tree digest streams it. }
function NormalizedFileDigest(const APath: string): string;
var Stream: TLWPTProtectedFileStream; Size: Int64;
begin
  Stream := OpenProtectedFileStream(APath, fmOpenRead or fmShareDenyNone);
  try
    Result := SHA256DigestHex(TreeContentDigest(Stream, Size));
  finally
    Stream.Free;
  end;
end;

{ '' when AActual holds exactly the regular files of AExpected, at the same
  relative paths, with the same normalized contents, and no link; otherwise
  the first difference. Under schema v4 equal tree digests already prove an
  equal layout (ADR-0052); this comparison only names the first differing
  path after a digest mismatch. }
function ModuleTreeDifference(const AExpected, AActual: string): string;
var Expected, Actual: TStringList; k: Integer;

  function Named(const AEntry: string): string;
  begin
    Result := Copy(AEntry, Pos(':', AEntry) + 1, MaxInt);
  end;

begin
  Result := '';
  Expected := TStringList.Create;
  Actual := TStringList.Create;
  try
    Expected.CaseSensitive := True;
    Actual.CaseSensitive := True;
    Expected.Sorted := True;
    Actual.Sorted := True;
    CollectModuleTreeEntries(AExpected, '', Expected);
    CollectModuleTreeEntries(AActual, '', Actual);
    for k := 0 to Actual.Count - 1 do
      if Copy(Actual[k], 1, 5) = 'link:' then
        Exit('link ' + Named(Actual[k]));
    for k := 0 to Expected.Count - 1 do
    begin
      if Copy(Expected[k], 1, 5) = 'link:' then
        Exit('link ' + Named(Expected[k]) + ' in the archive');
      if Actual.IndexOf(Expected[k]) < 0 then
        Exit('missing ' + Named(Expected[k]));
    end;
    for k := 0 to Actual.Count - 1 do
      if Expected.IndexOf(Actual[k]) < 0 then
        Exit('unexpected ' + Named(Actual[k]));
    for k := 0 to Expected.Count - 1 do
      if NormalizedFileDigest(IncludeTrailingPathDelimiter(AExpected)
           + Named(Expected[k]))
         <> NormalizedFileDigest(IncludeTrailingPathDelimiter(AActual)
           + Named(Expected[k])) then
        Exit('changed ' + Named(Expected[k]));
  finally
    Actual.Free;
    Expected.Free;
  end;
end;

{ Frozen verification and preview each own the lifetime of AScratch.
  Re-derive the selected tree from a private, verified archive copy.
  Extraction writes an intermediate tar next to that copy. }
procedure StageCommittedArchive(const AArchive, AScratch: string;
  const ALock: TResolved; const APackage: TLWPTRegistryPackage;
  const ADep: TDependency; const APreview: PLWPTPackagePreview);
var
  Stream: TLWPTProtectedFileStream;
  Copied, Tree, Mode, Digest: string;
begin
  if APreview = nil then Mode := '[frozen] ' else Mode := '[preview] ';
  if not LongPathFileExists(AArchive) then
    raise EVerifyError.CreateFmt(Mode + 'committed archive for "%s" is '
      + 'missing at %s. Restore it from version control or run `%s install`.',
      [ADep.Name, AArchive, PROGRAM_NAME]);
  LongPathForceDirectories(AScratch);
  Copied := AScratch + '/a.tgz';
  Tree := AScratch + '/t';
  if not CopyFileContent(AArchive, Copied) then
    raise EVerifyError.CreateFmt(Mode + 'cannot read the committed '
      + 'archive for "%s" at %s', [ADep.Name, AArchive]);
  if ALock.ArchiveHash = '' then
    raise EVerifyError.CreateFmt(Mode + 'no locked archive hash for "%s"',
      [ADep.Name]);
  if ADep.SrcKind = skRegistry then
  begin
    Stream := OpenProtectedFileStream(Copied, fmOpenRead or fmShareDenyNone);
    try
      VerifyRegistryArtifact(APackage, Stream);
    finally
      Stream.Free;
    end;
    {$IFDEF INSTALL_TESTING}
    if TestSeamValue('FAIL_REGISTRY_REDERIVE') = '1' then
      TFileStream.Create(Tree, fmCreate).Free;
    {$ENDIF}
    Digest := APackage.ArchiveHash;
  end
  else Digest := 'sha256:' + SHA256File(Copied);
  EnsureLockedArchiveIdentity(ADep.Name, Mode + 'archive bytes changed',
    ALock.ArchiveHash, Digest, 'Restore the committed archive.');
  if APreview <> nil then APreview^.ArchiveHash := Digest;
  try
    ExtractArchive(Copied, Tree, '');
  except
    on E: Exception do
      raise EExtractError.CreateFmt(
        Mode + 'extract failed for "%s" from %s: %s',
        [ADep.Name, AArchive, E.Message]);
  end;
  if ADep.SrcKind = skRegistry then
    RequireRegistryManifestIdentity(APackage.Name, APackage.Version, Tree);
  ApplyIncludeExclude(Tree, ADep.IncludeGlobs, ADep.ExcludeGlobs, APreview, ADep.Name);
end;

procedure VerifyRederivedArchiveTree(const AArchive, ATmpRoot, AInstalled: string;
  const ALock: TResolved; const APackage: TLWPTRegistryPackage;
  const ADep: TDependency);
var
  Scratch, Tree, Rederived, Installed, Difference, Kind: string;
begin
  Scratch := MakeTmpPath(ATmpRoot, 'fz');
  try
    StageCommittedArchive(AArchive, Scratch, ALock, APackage, ADep, nil);
    Tree := Scratch + '/t';
    if ADep.SrcKind = skRegistry then Kind := 'proof-authenticated'
    else Kind := 'committed';
    ApplyDependencyPatch(Tree, Scratch, ADep);
    Rederived := HashTree(Tree);
    Installed := HashTree(AInstalled);
    Difference := '';
    if (Rederived <> ALock.Hash) or (Installed <> Rederived) then
    begin
      Difference := ModuleTreeDifference(Tree, AInstalled);
      if Difference = '' then
        Difference := 'tree hash ' + Rederived + ', installed ' + Installed
          + ', lockfile ' + ALock.Hash
      else
        Difference := Difference + '; tree hash ' + Rederived
          + ', lockfile ' + ALock.Hash;
    end;
    if Rederived <> ALock.Hash then
      raise EVerifyError.CreateFmt(
        '[frozen] locked module tree of "%s" differs from the tree re-derived from '
        + 'its %s archive (%s). Review the package filters with `%s install '
        + '--preview %s` for a direct dependency. Run `%s install` and commit '
        + 'the refreshed state.', [ADep.Name, Kind, Difference, PROGRAM_NAME,
          ADep.Name, PROGRAM_NAME]);
    if Difference <> '' then
      raise EVerifyError.CreateFmt(
        '[frozen] module tree of "%s" differs from the tree re-derived from '
        + 'its %s archive (%s). Restore %s from version '
        + 'control, or run `%s install --offline` to restore it from the '
        + 'archive.', [ADep.Name, Kind, Difference, AInstalled, PROGRAM_NAME]);
  finally
    if LongPathDirectoryExists(Scratch) then WipeDir(Scratch);
  end;
end;

{ Stages into ATarget the tree a local or workspace source materializes to:
  install's own copy (file links read through, directory links dropped)
  under the dependency's include/exclude policy. Its HashTree is the
  computedHash an install of the source at this moment records. }
procedure StageLocalSourceTree(const ASource, ATarget: string;
  const ADep: TDependency; const APreview: PLWPTPackagePreview = nil);
begin
  LongPathForceDirectories(ATarget);
  CopyPackageTree(ASource, ATarget, ADep.IncludeGlobs, ADep.ExcludeGlobs,
    APreview, ADep.Name);
end;

{ --frozen: a local or workspace module is a snapshot of a live source, so
  the committed tree and its lock entry can agree with each other while both
  are stale. Re-derive the snapshot from ASource in a private scratch
  directory below ATmpRoot, removed on every path, and require its tree
  digest to equal computedHash. Nothing committed is written. The caller has
  already proven the installed tree equals computedHash. }
procedure VerifyLocalSourceTree(const ASource, ATmpRoot, AInstalled,
  ALockHash, AProjectRoot: string; const ADep: TDependency;
  const AIsWorkspace: Boolean);
var
  Scratch, Tree, Derived, Difference, Subject, Source, Module: string;

  function Reworded(var AText: string; const AFrom, ATo: string): Boolean;
  begin
    Result := Copy(AText, 1, Length(AFrom)) = AFrom;
    if Result then
      AText := ATo + Copy(AText, Length(AFrom) + 1, MaxInt);
  end;

begin
  Source := ProjectDisplayPath(AProjectRoot,
    ExcludeTrailingPathDelimiter(ASource));
  if AIsWorkspace then
    Subject := 'workspace package "' + ADep.Name + '"'
  else
    Subject := 'local dependency "' + ADep.Name + '"';
  if not LongPathDirectoryExists(ASource) then
    raise EVerifyError.CreateFmt(
      '[frozen] source of %s is missing at %s, so its committed module '
      + 'cannot be proven current. Restore the source, or remove the '
      + 'dependency from %s and run `%s install`.',
      [Subject, Source, MANIFEST_FILE, PROGRAM_NAME]);
  { Short names keep the scratch tree inside the legacy Windows path limit
    in deep projects. }
  Scratch := MakeTmpPath(ATmpRoot, 'fl');
  try
    Tree := Scratch + '/t';
    StageLocalSourceTree(ASource, Tree, ADep);
    ApplyDependencyPatch(Tree, Scratch, ADep);
    Derived := HashTree(Tree);
    if Derived = ALockHash then Exit;
    { Named from the source's side: a file only the source has was added. }
    Difference := ModuleTreeDifference(Tree, AInstalled);
    if not Reworded(Difference, 'missing ', 'added ')
       and not Reworded(Difference, 'unexpected ', 'removed ')
       and (Difference = '') then
      Difference := 'tree layout changed';
    Module := ProjectDisplayPath(AProjectRoot, AInstalled);
    raise EVerifyError.CreateFmt(
      '[frozen] %s at %s changed after it was installed (%s; source tree '
      + 'hash %s, lockfile %s). %s and %s still hold the previous snapshot. '
      + 'Run `%s install` and commit the updated %s and %s.',
      [Subject, Source, Difference, Derived, ALockHash, Module,
       LWPT.Core.LOCKFILE, PROGRAM_NAME, LWPT.Core.LOCKFILE, Module]);
  finally
    if LongPathDirectoryExists(Scratch) then WipeDir(Scratch);
  end;
end;

{ Frozen graph walk. If the dep's modules dir is already present
  (zero-install committed state), proceed using
  it as-is — caller (CmdInstall) then does the hash verification pass.
  Missing modules dir → EFetchError naming the dep + recovery hint. }
procedure ResolveGraphFrozen(const ARootMan: TManifest; var R: TResolution;
  const AModulesRoot, AProjectRoot: string;
  const AWorkspaces: TWorkspaceArray; ALocked: TLockedRegistry;
  AConsumer: TLWPTRegistryConsumer);
type
  TWorkItem = record
    Dep: TDependency;
    RequiredBy: string;
    CustomSources: TCustomSourceArray;
  end;
var
  Queue : array of TWorkItem;
  Head  : Integer;
  i, idx: Integer;
  IsNew : Boolean;
  Item  : TWorkItem;
  NormalizedDep: TDependency;
  ItemSourceIdentity: string;
  UnitDir, Archive, ArchiveHash, ResolvedURL, ManifestRelDir, LinkPath: string;
  ChildMan : TManifest;
  Package: TLWPTRegistryPackage;
  IsMember: Boolean;

  procedure CopyCustomSources(const ASrc: TCustomSourceArray;
    out ADst: TCustomSourceArray);
  var
    k: Integer;
  begin
    SetLength(ADst, Length(ASrc));
    for k := 0 to High(ASrc) do
      ADst[k] := ASrc[k];
  end;

  procedure Enqueue(const D: TDependency; const ABy: string;
    const ACustomSources: TCustomSourceArray);
  var q: Integer;
  begin
    q := Length(Queue);
    SetLength(Queue, q + 1);
    Queue[q].Dep := D;
    Queue[q].RequiredBy := ABy;
    CopyCustomSources(ACustomSources, Queue[q].CustomSources);
  end;

begin
  { seed the queue with the root manifest's direct deps }
  for i := 0 to High(ARootMan.Deps) do
    Enqueue(ARootMan.Deps[i], ARootMan.Name, ARootMan.CustomSources);

  Head := 0;
  while Head < Length(Queue) do
  begin
    Item := Queue[Head];
    Inc(Head);

    NormalizeWorkspaceDependency(Item.Dep, Item.RequiredBy,
      AWorkspaces, NormalizedDep);
    Item.Dep := NormalizedDep;
    { A registry requirement's identity is its origin: declared, or bound
      by the lock; no contact is consulted. }
    if Item.Dep.SrcKind = skRegistry then
      Item.Dep.RegistryOrigin := ALocked.Origin(Item.Dep, Item.RequiredBy);
    ItemSourceIdentity := CanonicalDependencyIdentity(Item.Dep,
      Item.CustomSources, AProjectRoot);
    idx := TouchNode(R, Item.Dep, Item.RequiredBy,
      ItemSourceIdentity, IsNew);
    if not IsNew then
    begin
      if CanonicalDependencyIdentity(R.Nodes[idx].Dep,
           R.Nodes[idx].CustomSources, AProjectRoot)
         <> CanonicalDependencyIdentity(Item.Dep,
           Item.CustomSources, AProjectRoot) then
        raise EVerifyError.CreateFmt(
          '[frozen] requirements for "%s" name different canonical '
          + 'sources. Run `' + PROGRAM_NAME
          + ' install` without --frozen to resolve '
          + 'the graph again.', [Item.Dep.Name]);
      Continue;   { already expanded; constraint recorded above }
    end;
    CopyCustomSources(Item.CustomSources, R.Nodes[idx].CustomSources);

    UnitDir := IncludeTrailingPathDelimiter(AModulesRoot) + Item.Dep.Name;
    Archive := '';
    ArchiveHash := '';
    ResolvedURL := '';

    if not LongPathDirectoryExists(UnitDir) then
      raise EFetchError.CreateFmt(
        '[frozen] missing extracted module for "%s" at %s '
        + '(required by %s). Run `' + PROGRAM_NAME
        + ' install` without --frozen to '
        + 'fetch, or restore the committed ' + MODULES_DIR + ' tree.',
        [Item.Dep.Name, UnitDir, Item.RequiredBy]);
    { LWPT never installs links: extraction materializes archive links as
      copies, and local copies read file links through and drop directory
      links. A link here is invisible to the digest (directory links) or
      reads bytes from outside the module, yet FPC would follow it, so it
      fails for every source kind (ADR-0052). }
    LinkPath := FindTreeLink(UnitDir);
    if LinkPath <> '' then
      raise EVerifyError.CreateFmt(
        '[frozen] module tree of "%s" contains a link at %s/%s. %s never '
        + 'installs links. Restore %s from version control, or run `%s '
        + 'install --offline` to restore it from the locked archive or '
        + 'source.', [Item.Dep.Name, UnitDir, LinkPath, PROGRAM_NAME,
        UnitDir, PROGRAM_NAME]);
    WriteLn('  [frozen] ', Item.Dep.Name,
            '  (required by ', Item.RequiredBy, ')');
    { Archive metadata is recovered from the lockfile during verification. }

    R.Nodes[idx].UnitDir     := UnitDir;
    R.Nodes[idx].Archive     := Archive;
    R.Nodes[idx].ArchiveHash := ArchiveHash;
    R.Nodes[idx].ResolvedURL := ResolvedURL;
    if LongPathDirectoryExists(UnitDir) then
      R.Nodes[idx].Hash := HashTree(UnitDir);

    { A registry node is proven from its committed selection proof and the
      manifest pin, and its edges come from its signed record, exactly as
      online (ADR-0051 decision 4). }
    Package := Default(TLWPTRegistryPackage);
    if Item.Dep.SrcKind = skRegistry then
    begin
      Package := ALocked.Verify(Item.Dep.Name, Item.Dep.RegistryOrigin);
      R.Nodes[idx].RegistryOrigin := Item.Dep.RegistryOrigin;
      R.Nodes[idx].RegistryRecord := Package.RecordHash;
      R.Nodes[idx].Version := Package.Version;
    end;

    if GraphManifest(AWorkspaces, AProjectRoot, Item.Dep, UnitDir,
      ChildMan, ManifestRelDir, IsMember) then
    begin
      { Copy the dep's units list into the resolved node so the cfg
        emitter knows which subdirs hold the .pas files. Without
        this, -Fu would point at UnitDir's top level and miss the
        units in <UnitDir>/source/ (or wherever the dep declared).
        A nested manifest's units dirs are relative to ITS directory,
        so the emitted subdirs carry the manifest's prefix. }
      SetLength(R.Nodes[idx].UnitSubdirs, Length(ChildMan.Units));
      for i := 0 to High(ChildMan.Units) do
        if ManifestRelDir = '' then
          R.Nodes[idx].UnitSubdirs[i] := ChildMan.Units[i]
        else
          R.Nodes[idx].UnitSubdirs[i] :=
            ManifestRelDir + '/' + ChildMan.Units[i];
      { A registry package's archive manifest contributes units only. }
      if Item.Dep.SrcKind <> skRegistry then
      begin
        if IsMember then
          CheckMemberRegistries(ARootMan, ChildMan, Item.Dep.Name, AConsumer);
        for i := 0 to High(ChildMan.Deps) do
        begin
          if not FollowChildDependency(ChildMan.Deps[i], IsMember) then Continue;
          if not IsMember then
            RefuseNestedRegistryDependency(Item.Dep, ChildMan.Deps[i]);
          Enqueue(ChildMan.Deps[i], Item.Dep.Name, ChildMan.CustomSources);
        end;
      end;
    end;
    if Item.Dep.SrcKind = skRegistry then
      for i := 0 to High(Package.Dependencies) do
      begin
        RequireInstallableRegistryName(Item.Dep.Name + '@' + Package.Version,
          Package.Dependencies[i].Name);
        Enqueue(RegistryRecordRequirement(Package.Dependencies[i]),
          Item.Dep.Name, nil);
      end;
  end;
end;

procedure RecheckLocalSources(var R: TResolution; const AWorkspaces: TWorkspaceArray;
  const AProjectRoot, AScratch, APatchFile: string);
var
  k, w: Integer;
  LivePath, RecheckPath: string;
  Member: TWorkspace;
begin
  for k := 0 to High(R.Nodes) do
    if R.Nodes[k].Dep.SrcKind in [skLocal, skWorkspace] then
    begin
      if R.Nodes[k].Dep.SrcKind = skLocal then
        LivePath := ResolveProjectPath(AProjectRoot,
          R.Nodes[k].Dep.SrcLocator)
      else
      begin
        LivePath := '';
        for w := 0 to High(AWorkspaces) do
          if SameText(AWorkspaces[w].Name, R.Nodes[k].Name) then
          begin
            LivePath := AWorkspaces[w].Path;
            Break;
          end;
      end;
      if (APatchFile <> '') and PackageWouldSelect(LivePath,
        PatchFilePath(AProjectRoot, APatchFile), R.Nodes[k].Dep.IncludeGlobs,
        R.Nodes[k].Dep.ExcludeGlobs) then
        raise EManifestError.CreateFmt('the patch would become an input of "%s". '
          + 'Move the patch outside its source or exclude it', [R.Nodes[k].Name]);
      RecheckPath := MakeTmpPath(AScratch,
        'preflight-' + R.Nodes[k].Name);
      try
        StageLocalSourceTree(LivePath, RecheckPath, R.Nodes[k].Dep);
        ApplyDependencyPatch(RecheckPath, AScratch, R.Nodes[k].Dep);
        {$IFDEF INSTALL_TESTING}
        if SameText(TestSeamValue('STALE_LOCAL_SNAPSHOT'),
           R.Nodes[k].Name) then
          R.Nodes[k].Hash := 'sha256:injected-stale-snapshot';
        {$ENDIF}
        if MatchWorkspaceSource(AWorkspaces, AProjectRoot, R.Nodes[k].Dep, Member) then
          RequireCurrentMember(Member);
        if HashTree(RecheckPath) <> R.Nodes[k].Hash then
          raise EFetchError.CreateFmt(
            'local/workspace source "%s" changed during resolution; '
            + 'no dependency state was published, retry install',
            [R.Nodes[k].Name]);
      finally
        if LongPathDirectoryExists(RecheckPath) then WipeDir(RecheckPath);
      end;
    end;
end;

{ Materializing resolution is deliberately separate from the frozen walk.
  Every discovery candidate lives below APlanRoot. A round expands exactly
  one selected candidate per package, then recomputes selections from the
  complete accumulated constraint set. Changed selections start a fresh
  round; a repeated selection vector is an ambiguous oscillation, not an
  invitation to backtrack through lower parent versions. }
procedure ResolveGraphFixedPoint(const ARootMan: TManifest;
  var R: TResolution; const AModulesRoot, AArchivesRoot, ATmpRoot,
  ARollbackRoot, AProjectRoot: string;
  const AWorkspaces: TWorkspaceArray;
  const APriorLock: TResolvedArray;
  const AMutation: TLWPTManifestMutation;
  const AObjectStore: TLWPTImmutableObjectStore;
  const AOffline, AAcceptMovedTags: Boolean;
  const AConsumer: TLWPTRegistryConsumer; ALocked: TLockedRegistry;
  const AUpgrade: Boolean);
type
  TSelectionState = record
    Name, SourceIdentity, RefName, CommitSHA, RefKind, ReachableFrom: string;
    RegistryOrigin, RegistryRecord: string;
  end;
  TSelectionStateArray = array of TSelectionState;
  TRefCacheEntry = record
    RepoURL: string;
    Refs: TGitRefArray;
  end;
  TRefCache = array of TRefCacheEntry;
var
  Previous, Desired: TSelectionStateArray;
  OfflineResolved: TResolvedArray;
  RefCache: TRefCache;
  VerifiedPins: TStringList;
  SeenSignatures: TStringList;
  PlanRoot, PlanModules, PlanArchives, PlanScratch: string;
  Round, i, j, idx, Head: Integer;
  Queue: array of Integer;
  ChildMan: TManifest;
  LockedEntry: TResolved;
  ManifestRelDir, ExtractTmp: string;
  UnitDir, Archive, ArchiveHash, ResolvedURL, CacheArchive,
    ExpectedArchiveHash, VerifyArchiveHash, VerifyContext: string;
  FetchRef, RollbackFailures, StagedRefLabel: string;
  SelectionDeferred, Stable, IsMember: Boolean;
  RegistryPackages: TLWPTRegistryPackageArray;
  RegistryWarnings: TStringList;

  procedure CopyCustomSources(const ASrc: TCustomSourceArray;
    out ADst: TCustomSourceArray);
  var k: Integer;
  begin
    SetLength(ADst, Length(ASrc));
    for k := 0 to High(ASrc) do ADst[k] := ASrc[k];
  end;

  function SourceKey(const ADep: TDependency;
    const ACustomSources: TCustomSourceArray): string;
  begin
    Result := CanonicalDependencyIdentity(ADep, ACustomSources,
      AProjectRoot);
  end;

  function LockSourceMatches(const ANode: TResolveNode;
    const AEntry: TResolved): Boolean;
  begin
    if AEntry.SourceIdentity <> '' then
      Result := AEntry.SourceIdentity = SourceKey(ANode.Dep,
        ANode.CustomSources)
    else
      Result := AEntry.SrcOriginal = ANode.Dep.SrcOriginal;
  end;

  function LockedCommitIdentity(const AEntry: TResolved): string;
  var Kind: TVersionKind; Value: string;
  begin
    Result := AEntry.CommitSHA;
    if Result <> '' then Exit;
    ParseVersionSpec(AEntry.Version, Kind, Value);
    if Kind = vkCommitSha then Result := Value;
  end;

  function FindPriorLock(const ANode: TResolveNode;
    out AEntry: TResolved): Boolean;
  var k: Integer;
  begin
    AEntry := Default(TResolved);
    for k := 0 to High(APriorLock) do
      if SameText(APriorLock[k].Name, ANode.Name)
         and LockSourceMatches(ANode, APriorLock[k]) then
      begin
        AEntry := APriorLock[k];
        Exit(True);
      end;
    Result := False;
  end;

  function PriorSelectionSatisfies(const ANode: TResolveNode;
    const AEntry: TResolved): Boolean;
  var k: Integer; CommitIdentity: string;
  begin
    CommitIdentity := LockedCommitIdentity(AEntry);
    Result := True;
    for k := 0 to High(ANode.Kinds) do
    begin
      if (ANode.Dep.SrcKind = skGitHost)
         and RequireGitTag(ANode.Kinds[k], AEntry.RefKind,
           Length(AMutation.UpdateNames) > 0) then Exit(False);
      case ANode.Kinds[k] of
        vkSemverRange:
          Result := Result and Satisfies(StripVPrefix(AEntry.Version),
            ANode.Specs[k], DefaultSemverOptions);
        vkSemverExact:
          Result := Result and ((AEntry.Version = ANode.Specs[k])
            or (AEntry.Version = 'v' + ANode.Specs[k]));
        vkCommitSha:
          Result := Result and (CommitIdentity <> '')
            and SameText(ANode.Specs[k], Copy(CommitIdentity, 1,
              Length(ANode.Specs[k])));
        vkLiteralTag:
          Result := Result and ((AEntry.Version = ANode.Specs[k])
            or ((ANode.Dep.SrcKind = skGitHost) and ProvesLiteralAlias(AEntry)
              and (AOffline or (AEntry.ConstraintFingerprint =
                ConstraintFingerprintForNode(ANode, AProjectRoot)))));
        vkNone:;
      end;
    end;
  end;

  { A named update keeps a different git dependency at the committed
    selection while it still satisfies the whole graph. A changed source,
    an unproven pin or a new conflicting constraint takes normal resolution. }
  function KeepSelection(const ANode: TResolveNode; out AEntry: TResolved): Boolean;
  var k: Integer;
  begin
    Result := False;
    if (Length(AMutation.UpdateNames) = 0) or (ANode.Dep.SrcKind <> skGitHost) then Exit;
    for k := 0 to High(AMutation.UpdateNames) do
      if SameText(AMutation.UpdateNames[k], ANode.Name) then Exit;
    if not FindPriorLock(ANode, AEntry) or (AEntry.ArchiveHash = '')
       or (Length(LockedCommitIdentity(AEntry)) <> GIT_OBJECT_ID_LENGTH)
       or not PriorSelectionSatisfies(ANode, AEntry) then Exit;
    for k := 0 to High(ANode.Kinds) do
      if (ANode.Kinds[k] = vkCommitSha) and
         ((Length(ANode.Specs[k]) <> GIT_OBJECT_ID_LENGTH)
          or not IsProvingRefName(AEntry.ReachableFrom)) then Exit;
    Result := True;
  end;

  function HaveCommittedSelection(const ANode: TResolveNode): Boolean;
  var Entry: TResolved;
  begin
    Result := KeepSelection(ANode, Entry)
      and (Entry.Version = ANode.Version)
      and SameText(LockedCommitIdentity(Entry), ANode.CommitSHA)
      and LongPathFileExists(ArchivePathForRef(AArchivesRoot, ANode.Name,
        ANode.Dep.SrcKind, Entry.Version));
  end;

  function ExpectedHashForSelection(const ANode: TResolveNode): string;
  var Entry: TResolved;
  begin
    Result := '';
    if not FindPriorLock(ANode, Entry) then Exit;
    if Entry.ArchiveHash = '' then Exit;
    if Entry.Version <> ANode.Version then Exit;
    if (ANode.CommitSHA <> '')
       and ((Entry.CommitSHA = '')
         or not SameText(Entry.CommitSHA, ANode.CommitSHA)) then Exit;
    Result := Entry.ArchiveHash;
  end;

  function IsNetworkBacked(const ANode: TResolveNode): Boolean;
  begin
    Result := not (ANode.Dep.SrcKind in [skLocal, skWorkspace]);
  end;

  function FindRegistryPackage(const ARecord: string;
    out APackage: TLWPTRegistryPackage): Boolean;
  var k: Integer;
  begin
    for k := 0 to High(RegistryPackages) do
      if RegistryPackages[k].RecordHash = ARecord then
      begin
        APackage := RegistryPackages[k];
        Exit(True);
      end;
    APackage := Default(TLWPTRegistryPackage);
    Result := False;
  end;

  procedure RememberRegistryPackage(const APackage: TLWPTRegistryPackage);
  var Existing: TLWPTRegistryPackage;
  begin
    if FindRegistryPackage(APackage.RecordHash, Existing) then Exit;
    SetLength(RegistryPackages, Length(RegistryPackages) + 1);
    RegistryPackages[High(RegistryPackages)] := APackage;
  end;

  procedure SelectLockedNode(const ANode: TResolveNode;
    var AState: TSelectionState);
  var Entry: TResolved;
  begin
    if not FindPriorLock(ANode, Entry) then
      raise ELockDisagreement.CreateFact('[offline]', Format(
        'dependency "%s" has no compatible lock entry for its current '
        + 'source', [ANode.Name]),
        'Run `' + PROGRAM_NAME + ' install` online to resolve it.');
    if not PriorSelectionSatisfies(ANode, Entry) then
      raise ELockDisagreement.CreateFact('[offline]', Format(
        'locked version "%s" no longer satisfies the manifest requirements '
        + 'for "%s"', [Entry.Version, ANode.Name]),
        'Run `' + PROGRAM_NAME + ' install` online to resolve the changed '
        + 'graph.');
    if Entry.ArchiveHash = '' then
      raise EVerifyError.CreateFmt(
        '[offline] lock entry for "%s" has no archive hash. Run '
        + '`' + PROGRAM_NAME
        + ' install` online to regenerate compatible locked evidence.',
        [ANode.Name]);
    AState.RefName := Entry.Version;
    AState.CommitSHA := LockedCommitIdentity(Entry);
    AState.RefKind := Entry.RefKind;
    AState.ReachableFrom := Entry.ReachableFrom;
    WarnUnprovenPin('[offline]', ANode.Name, ANode.Kinds, ANode.Dep.SrcKind,
      Entry);
    { A registry selection is reused only after its committed proof verifies
      from the manifest pin; its signed record supplies the node's edges. }
    if ANode.Dep.SrcKind = skRegistry then
    begin
      RememberRegistryPackage(ALocked.Verify(ANode.Name,
        ANode.Dep.RegistryOrigin));
      AState.CommitSHA := '';
      AState.RegistryOrigin := ANode.Dep.RegistryOrigin;
      AState.RegistryRecord := Entry.RegistryRecord;
    end;
  end;

  procedure StageLockedArchive(const ANode: TResolveNode;
    const AFetchRef: string; out AUnitDir, AArchive, AArchiveHash,
    AResolvedURL: string);
  var
    Entry: TResolved;
    ProjectArchive, ActualHash: string;
    Failure: TLWPTObjectMaterializeFailure;
  begin
    if not FindPriorLock(ANode, Entry) then
      raise EVerifyError.CreateFmt(
        '[offline] dependency "%s" has no compatible lock entry',
        [ANode.Name]);
    AUnitDir := IncludeTrailingPathDelimiter(PlanModules) + ANode.Name;
    AArchive := ArchivePathForRef(PlanArchives, ANode.Name,
      ANode.Dep.SrcKind, AFetchRef);
    AArchiveHash := '';
    AResolvedURL := Entry.ResolvedURL;
    LongPathForceDirectories(ExtractFileDir(AArchive));
    ProjectArchive := ArchivePathForRef(AArchivesRoot, ANode.Name,
      ANode.Dep.SrcKind, Entry.Version);
    if LongPathFileExists(ProjectArchive) then
    begin
      ActualHash := 'sha256:' + SHA256File(ProjectArchive);
      if ActualHash = Entry.ArchiveHash then
      begin
        if not CopyFileContent(ProjectArchive, AArchive) then
          raise EFetchError.CreateFmt(
            '[offline] failed to stage committed archive for "%s"',
            [ANode.Name]);
        AArchiveHash := Entry.ArchiveHash;
        WriteLn('  reused committed archive for ', ANode.Name);
        Exit;
      end;
      { The upgrade may restore the exact archive from the per-user cache;
        --offline keeps its byte-exact committed-archive rule. }
      if not AUpgrade then
        raise EVerifyError.CreateFmt(
          '[offline] archive hash mismatch for "%s": disk=%s lockfile=%s. '
          + 'Restore the committed archive or run `' + PROGRAM_NAME
          + ' install` online.',
          [ANode.Name, ActualHash, Entry.ArchiveHash]);
    end;
    Failure := omfObjectMissing;
    if AObjectStore <> nil then
      try
        if AObjectStore.Materialize(Entry.ArchiveHash, AArchive,
             PlanScratch, Failure) then
        begin
          AArchiveHash := Entry.ArchiveHash;
          WriteLn('  reused verified archive for ', ANode.Name,
            ' from the per-user cache');
          if AUpgrade then
            WriteLn('repair: restoring the archive for "', ANode.Name,
              '" at ', ProjectDisplayPath(AProjectRoot, ProjectArchive),
              ' from the per-user cache');
          Exit;
        end;
      except
        on E: Exception do
          raise EFetchError.CreateFmt(
            '[offline] dependency archive cache failed for "%s": %s',
            [ANode.Name, E.Message]);
      end;
    if AUpgrade then
      raise EUpgradeArchiveMissing.Create(SchemaUpgradeArchiveMessage(
        ANode.Name, ProjectDisplayPath(AProjectRoot, ProjectArchive)));
    raise EFetchError.CreateFmt(
      '[offline] verified archive for "%s" is unavailable '
      + '(expected %s; cache result: %s). Restore the committed archive '
      + 'or run `' + PROGRAM_NAME + ' install` online to seed the cache.',
      [ANode.Name, Entry.ArchiveHash,
       ObjectMaterializeFailureName(Failure)]);
  end;

  function NodeConstraintFingerprint(const ANode: TResolveNode): string;
  begin
    Result := ConstraintFingerprintForNode(ANode, AProjectRoot);
  end;

  procedure RaiseNodeConflict(const ANode: TResolveNode;
    const AExtraRequirer, AExtraSpec, AReason: string);
  var k: Integer; MessageText: string;
  begin
    MessageText := 'unresolvable version conflict on "' + ANode.Name
      + '":' + LineEnding
      + '  canonical source: '
      + SourceKey(ANode.Dep, ANode.CustomSources) + LineEnding;
    for k := 0 to High(ANode.Specs) do
      MessageText := MessageText + '  ' + ANode.Requirers[k] + ' wants "'
        + ANode.Specs[k] + '"' + LineEnding;
    if AExtraRequirer <> '' then
      MessageText := MessageText + '  ' + AExtraRequirer + ' wants "'
        + AExtraSpec + '"' + LineEnding;
    raise EManifestError.Create(MessageText + '  ' + AReason);
  end;

  function NodeHasSourceConflict(const ANode: TResolveNode): Boolean;
  var k: Integer;
  begin
    Result := False;
    for k := 1 to High(ANode.SourceIdentities) do
      if ANode.SourceIdentities[k] <> ANode.SourceIdentities[0] then
        Exit(True);
  end;

  procedure RaiseSourceConflict(const ANode: TResolveNode);
  var k: Integer; MessageText: string;
  begin
    MessageText := 'unresolvable source conflict on "' + ANode.Name
      + '":' + LineEnding;
    for k := 0 to High(ANode.Specs) do
      MessageText := MessageText + '  ' + ANode.Requirers[k] + ' wants "'
        + ANode.Specs[k] + '" from canonical source: '
        + ANode.SourceIdentities[k] + LineEnding;
    raise EManifestError.Create(MessageText
      + '  requirements name different canonical sources; source '
      + 'equivalence is never guessed');
  end;

  procedure WarnOnce(const AKey, AMessage: string);
  begin
    if RegistryWarnings.IndexOf(AKey) >= 0 then Exit;
    RegistryWarnings.Add(AKey);
    WriteLn(ErrOutput, 'warning: ', AMessage);
  end;

  function RegistrySession(const ANode: TResolveNode): TLWPTRegistrySession;
  begin
    Result := AConsumer.SessionForIdentity(ANode.Dep.RegistryOrigin,
      ANode.Name, ANode.Requirers[0], '');
  end;

  { A manifest dependency names an alias; its source identity is the
    alias's origin identity: declared, recorded in the lock, or advertised
    under the pin (ADR-0051 precedence). A record dependency already
    carries its origin. }
  procedure ResolveRegistryOrigin(var ADep: TDependency;
    const ARequiredBy: string);
  var Session: TLWPTRegistrySession;
  begin
    { --offline takes its locked path before any registry client exists:
      the identity is declared or bound by the lock, never acquired. }
    if AOffline then
    begin
      ADep.RegistryOrigin := ALocked.Origin(ADep, ARequiredBy);
      Exit;
    end;
    if ADep.RegistryOrigin <> '' then Exit;
    Session := AConsumer.SessionForAlias(RegistryAliasFor(ARootMan, ADep));
    if (Session.Identity = '') and (Session.LockedIdentity = '') then
      Session.Acquire;
    if Session.Identity <> '' then
      ADep.RegistryOrigin := Session.Identity
    else if Session.LockedIdentity <> '' then
      ADep.RegistryOrigin := Session.LockedIdentity
    else
      raise EFetchError.CreateFmt(
        'registry %s declares no identity and none is recorded in %s, and '
        + 'every contact is unreachable:%s', [Session.Alias,
        LWPT.Core.LOCKFILE, Session.Failures]);
  end;

  function AddRequirement(var AResolution: TResolution;
    const ADep: TDependency; const ARequiredBy: string;
    const ACustomSources: TCustomSourceArray): Integer;
  var IsNew: Boolean; NormalizedDep: TDependency; Identity: string;
  begin
    NormalizeWorkspaceDependency(ADep, ARequiredBy, AWorkspaces,
      NormalizedDep);
    if NormalizedDep.SrcKind = skRegistry then
      ResolveRegistryOrigin(NormalizedDep, ARequiredBy);
    Identity := SourceKey(NormalizedDep, ACustomSources);
    Result := TouchNode(AResolution, NormalizedDep, ARequiredBy,
      Identity, IsNew);
    if IsNew then
      CopyCustomSources(ACustomSources,
        AResolution.Nodes[Result].CustomSources);
  end;

  function CachedRefs(const ANode: TResolveNode): TGitRefArray;
  var RepoURL: string; Refs: TGitRefArray; k, n: Integer;
  begin
    RepoURL := GitRepoURL(ANode.Dep, ANode.CustomSources);
    for k := 0 to High(RefCache) do
      if RefCache[k].RepoURL = RepoURL then Exit(RefCache[k].Refs);
    WriteLn('  resolving tags for ', ANode.Name, '...');
    { A failed advertisement is not a reusable empty advertisement. Resolve
      before extending the cache so a later complete-set selection can take
      the same lock-identity fallback as the discovery pass. }
    Refs := ListRemoteRefs(RepoURL, DependencyFetchOptions(ANode.Dep,
      ANode.CustomSources, DefaultHTTPRequestOptions));
    n := Length(RefCache);
    SetLength(RefCache, n + 1);
    RefCache[n].RepoURL := RepoURL;
    RefCache[n].Refs := Refs;
    Result := RefCache[n].Refs;
  end;

  function FindSelection(const AStates: TSelectionStateArray;
    const AName: string): Integer;
  var k: Integer;
  begin
    Result := -1;
    for k := 0 to High(AStates) do
      if SameText(AStates[k].Name, AName) then Exit(k);
  end;

  function NodeWorkspaceVersion(const ANode: TResolveNode;
    out AVersion: string): Boolean;
  var Workspace: TWorkspace;
  begin
    AVersion := '';
    Result := MatchWorkspaceSource(AWorkspaces, AProjectRoot, ANode.Dep,
      Workspace);
    if Result then AVersion := Workspace.Version;
  end;

  { The kind of the selected ref. A tag and a branch may share a name and
    commit; advertisement order then must not decide the kind. The lock's
    recorded branch is kept; otherwise the tag wins, as the stricter kind. }
  function SelectedRefKind(const ANode: TResolveNode;
    const ARefs: TGitRefArray; const ASelection: TResolverSelection): string;
  var
    Entry: TResolved;
    RefIndex: Integer;
    HasTag, HasBranch: Boolean;
  begin
    HasTag := False;
    HasBranch := False;
    for RefIndex := 0 to High(ARefs) do
      if (ARefs[RefIndex].Name = ASelection.RefName)
         and SameText(RefCommitSHA(ARefs[RefIndex]), ASelection.CommitSHA) then
        if ARefs[RefIndex].Kind = rkTag then HasTag := True
        else HasBranch := True;
    if HasTag and HasBranch then
    begin
      for RefIndex := 0 to High(ANode.Kinds) do
        if ANode.Kinds[RefIndex] in [vkSemverExact, vkSemverRange] then
          Exit(RefKindTag);
      if FindPriorLock(ANode, Entry) and (Entry.RefKind = RefKindBranch)
         and (Entry.Version = ASelection.RefName) then
        Exit(RefKindBranch);
      Exit(RefKindTag);
    end;
    if ASelection.RefKind = rkTag then Result := RefKindTag
    else Result := RefKindBranch;
  end;

  { Two ref names identify the same tag when they are equal, or when both
    are SemVer spellings of one version (`v1.0.0` and `1.0.0`). }
  function SameRefName(const ALocked, ASelected: string): Boolean;
  var LockedVersion: string;
  begin
    if ALocked = ASelected then Exit(True);
    LockedVersion := Valid(StripVPrefix(ALocked), DefaultSemverOptions);
    Result := (LockedVersion <> '')
      and (LockedVersion = Valid(StripVPrefix(ASelected),
        DefaultSemverOptions));
  end;

  procedure RaiseMovedRef(const ANode: TResolveNode; const AMessage: string);
  begin
    raise EVerifyError.Create('dependency "' + ANode.Name + '": ' + AMessage
      + ' Review the upstream change, then run `' + PROGRAM_NAME
      + ' install --accept-moved-tags` to accept it.');
  end;

  { A locked tag is an immutable name for a reviewed commit (ADR-0048).
    Whenever resolution selects the same tag again -- under any manifest
    requirement, deliberately -- it must still be a tag at the locked
    commit. A tag that moved, or that was replaced by a same-named branch,
    fails until the caller accepts it. Branches keep moving, and a branch
    replaced by a same-named tag is not a moved tag. A lock that predates
    `resolvedRefKind` cannot prove a ref was a branch, so a changed commit
    behind a ref that now resolves as a branch also fails closed. A lock
    that predates `resolvedCommit` is checked by archive identity instead
    (ExpectedVerifyHash). }
  procedure RejectMovedRef(const ANode: TResolveNode;
    var ASelection: TSelectionState);
  var Entry: TResolved; LockedCommit: string;
  begin
    if AAcceptMovedTags or not FindPriorLock(ANode, Entry) then Exit;
    if not SameRefName(Entry.Version, ASelection.RefName) then Exit;
    if Entry.RefKind = RefKindBranch then Exit;
    { An unknown locked kind is never promoted to branch without explicit
      acceptance: seeing a branch at the locked commit proves nothing about
      what the ref was, so the lock keeps the kind unknown and a later move
      still fails closed. Promotion to tag only tightens the rule. }
    if (Entry.RefKind = '') and (ASelection.RefKind = RefKindBranch) then
      ASelection.RefKind := '';
    LockedCommit := LockedCommitIdentity(Entry);
    if (Entry.RefKind = RefKindTag)
       and (ASelection.RefKind = RefKindBranch) then
      RaiseMovedRef(ANode, Format('locked tag "%s" (commit %s) is now '
        + 'advertised only as branch "%s" at %s.', [Entry.Version,
        LowerCase(LockedCommit), ASelection.RefName,
        LowerCase(ASelection.CommitSHA)]));
    if (LockedCommit = '')
       or SameText(LockedCommit, ASelection.CommitSHA) then Exit;
    if (Entry.RefKind = RefKindTag)
       or (ASelection.RefKind = RefKindTag) then
      RaiseMovedRef(ANode, Format('tag "%s" moved upstream since it was '
        + 'locked (locked commit %s, now advertised at %s).',
        [ASelection.RefName, LowerCase(LockedCommit),
         LowerCase(ASelection.CommitSHA)]));
    RaiseMovedRef(ANode, Format('ref "%s" now resolves to branch commit %s, '
      + 'but %s pinned commit %s before ref kinds were recorded, so it '
      + 'cannot prove "%s" was a branch that may move.',
      [ASelection.RefName, LowerCase(ASelection.CommitSHA), LWPT.Core.LOCKFILE,
       LowerCase(LockedCommit), ASelection.RefName]));
  end;

  { The locked archive digest that a fresh download for ANode must
    reproduce, or '' when the selection is not the locked identity. Same
    commit means same bytes. A lock without a recorded commit is compared by
    ref name, which is how a tag moved behind a v4 lock without the optional
    identity fields (as repair carries from early v3) is caught. }
  function ExpectedVerifyHash(const ANode: TResolveNode;
    out AContext: string): string;
  var Entry: TResolved; LockedCommit: string;
  begin
    Result := '';
    AContext := '';
    if AAcceptMovedTags or (ANode.Dep.SrcKind <> skGitHost) then Exit;
    if not FindPriorLock(ANode, Entry) or (Entry.ArchiveHash = '') then Exit;
    LockedCommit := LockedCommitIdentity(Entry);
    if LockedCommit <> '' then
    begin
      if (ANode.CommitSHA = '')
         or not SameText(LockedCommit, ANode.CommitSHA) then Exit;
      AContext := Format('the archive served for locked commit %s no longer '
        + 'matches %s', [LowerCase(LockedCommit), LWPT.Core.LOCKFILE]);
    end
    else
    begin
      if not SameRefName(Entry.Version, ANode.Version) then Exit;
      if ANode.RefKind = RefKindTag then
        AContext := Format('tag "%s" moved upstream since it was locked: its '
          + 'archive no longer matches %s', [ANode.Version, LWPT.Core.LOCKFILE])
      else
        AContext := Format('ref "%s" changed upstream since it was locked, '
          + 'and %s records no commit that would allow it to move: its '
          + 'archive no longer matches', [ANode.Version, LWPT.Core.LOCKFILE]);
    end;
    Result := Entry.ArchiveHash;
  end;

  function NewUploadPackTransport(
    const ANode: TResolveNode): TGitUploadPackTransport;
  {$IFDEF INSTALL_TESTING}
  var FixtureRoot: string;
  {$ENDIF}
  begin
    {$IFDEF INSTALL_TESTING}
    FixtureRoot := SysUtils.GetEnvironmentVariable(
      PROJECT_NAME + '_TEST_GIT_FIXTURE_DIR');
    if FixtureRoot <> '' then
      Exit(TGitFixtureUploadPackTransport.Create(FixtureRoot, 0, True));
    {$ENDIF}
    { The same destination policy as ref listing and archive fetches. }
    Result := THTTPGitUploadPackTransport.Create(DependencyFetchOptions(
      ANode.Dep, ANode.CustomSources, DefaultHTTPRequestOptions));
  end;

  { A commit-SHA pin is accepted only when the commit is reachable from an
    advertised refs/heads/* or refs/tags/* tip (ADR-0047): the archive
    endpoint also serves commits that exist only in forks or pull requests.
    The proof runs when the lock entry is created, when its commit changes,
    and when a locked entry lacks `reachableFrom`. An entry for the same
    source at the same commit that records its proving ref is trusted like
    the committed archive it names. Returns the proving ref. }
  function VerifyCommitPin(const ANode: TResolveNode;
    const ACommit: string): string;
  var
    RepoURL: string;
    Entry: TResolved;
    Refs: TGitRefArray;
    Transport: TGitUploadPackTransport;
    Outcome: TGitReachabilityResult;
  begin
    RepoURL := GitRepoURL(ANode.Dep, ANode.CustomSources);
    Result := VerifiedPins.Values[RepoURL + '@' + LowerCase(ACommit)];
    if Result <> '' then Exit;
    { Only an entry that records its proof is trusted; an entry without
      `reachableFrom` (carried from a pre-proof v3 lock) is proven now. }
    if FindPriorLock(ANode, Entry)
       and SameText(LockedCommitIdentity(Entry), ACommit)
       and IsProvingRefName(Entry.ReachableFrom) then
      Exit(Entry.ReachableFrom);
    Refs := CachedRefs(ANode);
    WriteLn('  verifying commit ', LowerCase(ACommit), ' for ', ANode.Name,
      '...');
    Transport := NewUploadPackTransport(ANode);
    try
      try
        Outcome := ProveCommitReachable(Transport, RepoURL, ACommit, Refs);
      except
        on E: ELWPTError do
          raise;
        on E: Exception do
          raise EFetchError.CreateFmt(
            'dependency "%s": cannot verify that commit %s belongs to %s: '
            + '%s. Pin a tag or branch instead, or a commit that is an '
            + 'advertised branch or tag tip.',
            [ANode.Name, LowerCase(ACommit), RepoURL, E.Message]);
      end;
    finally
      Transport.Free;
    end;
    if not Outcome.Known then
      raise EVerifyError.CreateFmt(
        'dependency "%s": commit %s does not exist in %s',
        [ANode.Name, LowerCase(ACommit), RepoURL]);
    if not Outcome.Reachable then
      raise EVerifyError.CreateFmt(
        'dependency "%s": commit %s is not reachable from any branch or tag '
        + 'of %s. It may exist only in a fork or a pull request, or the '
        + 'branch that contained it was deleted or force-pushed. Pin a '
        + 'commit from the repository''s own history.',
        [ANode.Name, LowerCase(ACommit), RepoURL]);
    WriteLn('  verified commit ', LowerCase(ACommit), ' for ', ANode.Name,
      ': reachable from ', Outcome.ProvingRef, ' (', Outcome.Requests,
      ' requests, ', Outcome.BytesReceived, ' bytes)');
    Result := Outcome.ProvingRef;
    VerifiedPins.Values[RepoURL + '@' + LowerCase(ACommit)] := Result;
  end;

  function NodeHasCommitPin(const ANode: TResolveNode): Boolean;
  var k: Integer;
  begin
    Result := False;
    for k := 0 to High(ANode.Kinds) do
      Result := Result or (ANode.Kinds[k] = vkCommitSha);
  end;

  { Decision 8: every contact failed at the request layer. The locked
    selection is reused only while it satisfies every requirement and its
    committed proof verifies from the manifest pin. }
  function ReuseLockedRegistrySelection(const ANode: TResolveNode;
    const ASession: TLWPTRegistrySession; var AState: TSelectionState): string;
  var
    Entry: TResolved;
    k: Integer;
    Table: TLWPTRegistryLockTable;
    Found: Boolean;
    Verified: TLWPTVerifiedRegistrySelection;
    Selection: TLWPTRegistryLockedSelection;
    Claims: TLWPTRegistryLockedRecordArray;
    Package: TLWPTRegistryPackage;
  begin
    Result := '';
    if not FindPriorLock(ANode, Entry) then
      Exit('no compatible lock entry exists');
    if not PriorSelectionSatisfies(ANode, Entry) then
      Exit('locked version ' + Entry.Version
        + ' no longer satisfies every requirement');
    if (Entry.RegistryOrigin <> ANode.Dep.RegistryOrigin)
       or (Entry.RegistryRecord = '') then
      Exit('the lock entry records no registry selection for this origin');
    Found := False;
    for k := 0 to High(AConsumer.LockTables) do
      if AConsumer.LockTables[k].Identity = Entry.RegistryOrigin then
      begin
        Table := AConsumer.LockTables[k];
        Found := True;
        Break;
      end;
    if not Found then
      Exit('the lock has no [registry."' + Entry.RegistryOrigin + '"] table');
    SetLength(Claims, 1);
    Claims[0].RecordHash := Entry.RegistryRecord;
    Claims[0].Name := ANode.Name;
    Claims[0].Version := Entry.Version;
    Claims[0].ArchiveHash := Entry.ArchiveHash;
    if not VerifyCommittedRegistryProof(AArchivesRoot, '', Table,
         ASession.Trust, Claims, Verified, Selection, Result) then
      Exit;
    Package := Verified.Packages[0];
    RememberRegistryPackage(Package);
    AState.RefName := Entry.Version;
    AState.RegistryRecord := Entry.RegistryRecord;
    WarnOnce('unreachable:' + ANode.Name, 'every contact for registry '
      + ASession.Alias + ' failed at the request layer; reusing the locked '
      + 'selection ' + ANode.Name + '@' + Entry.Version
      + ', verified from the committed proof:' + ASession.Failures);
  end;

  procedure SelectRegistryNode(const ANode: TResolveNode;
    var AState: TSelectionState);
  var
    Session: TLWPTRegistrySession;
    Requirements: TResolverRequirementArray;
    Candidates: TResolverVersionCandidateArray;
    Packages: TLWPTRegistryPackageArray;
    Package: TLWPTRegistryPackage;
    PriorEntry: TResolved;
    k, Chosen: Integer;
    LockedVersion, Reason: string;
  begin
    Session := RegistrySession(ANode);
    Session.Acquire;
    AState.RegistryOrigin := ANode.Dep.RegistryOrigin;
    if Session.Unreachable then
    begin
      Reason := ReuseLockedRegistrySelection(ANode, Session, AState);
      if Reason = '' then Exit;
      raise EFetchError.CreateFmt(
        'registry dependency "%s": every contact for registry %s is '
        + 'unreachable, and the locked selection cannot be reused (%s):%s',
        [ANode.Name, Session.Alias, Reason, Session.Failures]);
    end;
    SetLength(Requirements, Length(ANode.Specs));
    for k := 0 to High(Requirements) do
    begin
      Requirements[k].Spec := ANode.Specs[k];
      Requirements[k].Kind := ANode.Kinds[k];
      Requirements[k].Requirer := ANode.Requirers[k];
    end;
    Candidates := nil;
    Packages := nil;
    { The verified head snapshot is the index; package lists are never
      consulted for selection. }
    for k := 0 to High(Session.Verified.Packages) do
      if (Session.Verified.Packages[k].Name = ANode.Name)
         and (Session.Verified.Packages[k].Origin = Session.Identity) then
      begin
        SetLength(Candidates, Length(Candidates) + 1);
        Candidates[High(Candidates)].Version := Session.Verified.Packages[k].Version;
        Candidates[High(Candidates)].Key := Session.Verified.Packages[k].RecordHash;
        Candidates[High(Candidates)].Yanked := Session.Verified.Packages[k].Yanked;
        SetLength(Packages, Length(Packages) + 1);
        Packages[High(Packages)] := Session.Verified.Packages[k];
      end;
    LockedVersion := '';
    if FindPriorLock(ANode, PriorEntry)
       and (PriorEntry.RegistryOrigin = Session.Identity) then
      LockedVersion := PriorEntry.Version;
    try
      Chosen := SelectHighestVersion(ANode.Name, Requirements, Candidates,
        LockedVersion);
    except
      on E: EResolverConflict do
        raise EManifestError.Create(E.Message + LineEnding
          + '  canonical source: ' + SourceKey(ANode.Dep, ANode.CustomSources));
    end;
    Package := Packages[Chosen];
    RememberRegistryPackage(Package);
    AState.RefName := Package.Version;
    AState.RegistryRecord := Package.RecordHash;
    if Package.Yanked then
      WarnOnce('yanked:' + ANode.Name, 'locked version ' + ANode.Name + '@'
        + Package.Version + ' is yanked upstream; it stays locked, but it is '
        + 'never newly selected');
  end;

  { Archive sources, in order: this install's candidate, the committed
    project archive, the per-user CAS by the signed digest, then the contact
    that produced the accepted proof. Every source is verified against the
    signed record before it is extracted. }
  procedure StageRegistryNode(const ANode: TResolveNode;
    const ACacheArchive: string; out AUnitDir, AArchive, AArchiveHash,
    AResolvedURL: string);
  var
    Package: TLWPTRegistryPackage;
    Session: TLWPTRegistrySession;
    ProjectArchive: string;
    Staged: Boolean;
    Bytes: TBytes;
    Stream: TLWPTProtectedFileStream;
    PriorEntry: TResolved;
  begin
    if not FindRegistryPackage(ANode.RegistryRecord, Package) then
      raise EFetchError.CreateFmt(
        'registry dependency "%s": selected record %s is unavailable',
        [ANode.Name, ANode.RegistryRecord]);
    Session := RegistrySession(ANode);
    AUnitDir := IncludeTrailingPathDelimiter(PlanModules) + ANode.Name;
    AArchive := ArchivePathForRef(PlanArchives, ANode.Name, skRegistry,
      ANode.Version);
    LongPathForceDirectories(ExtractFileDir(AArchive));
    ProjectArchive := ArchivePathForRef(AArchivesRoot, ANode.Name, skRegistry,
      ANode.Version);
    Staged := False;
    if LongPathFileExists(ACacheArchive) then
      Staged := CopyFileContent(ACacheArchive, AArchive)
    else if LongPathFileExists(ProjectArchive)
       and ('sha256:' + SHA256File(ProjectArchive) = Package.ArchiveHash) then
    begin
      Staged := CopyFileContent(ProjectArchive, AArchive);
      if Staged then WriteLn('  reused committed archive for ', ANode.Name);
    end;
    if not Staged and (AObjectStore <> nil) then
      try
        Staged := AObjectStore.Materialize(Package.ArchiveHash, AArchive,
          PlanScratch);
        if Staged then
          WriteLn('  reused verified archive for ', ANode.Name,
            ' from the per-user cache');
      except
        on E: Exception do
          WriteLn(ErrOutput, 'warning: dependency archive cache lookup for ',
            ANode.Name, ' failed: ', E.Message, '; fetching from the registry');
      end;
    if not Staged then
    begin
      WriteLn('  fetching ', ANode.Name, '@', ANode.Version, ' from ',
        Session.Contact);
      Bytes := Session.FetchArchive(Package);
      AtomicWriteBytes(AArchive, PlanScratch, Bytes);
      if AObjectStore <> nil then
        try
          AObjectStore.Admit(AArchive, Package.ArchiveHash);
        except
          on E: Exception do
            WriteLn(ErrOutput, 'warning: dependency archive cache admission '
              + 'for ', ANode.Name, ' failed: ', E.Message,
              '; the project archive remains authoritative');
        end;
    end;
    Stream := OpenProtectedFileStream(AArchive, fmOpenRead or fmShareDenyNone);
    try
      VerifyRegistryArtifact(Package, Stream);
    finally
      Stream.Free;
    end;
    AArchiveHash := Package.ArchiveHash;
    if not LongPathFileExists(ACacheArchive) then
    begin
      LongPathForceDirectories(ExtractFileDir(ACacheArchive));
      if not CopyFileContent(AArchive, ACacheArchive) then
        raise EFetchError.CreateFmt(
          'failed to cache resolver candidate "%s"', [ANode.Name]);
    end;
    { The recorded URL is informational and kept while the record is. }
    if FindPriorLock(ANode, PriorEntry)
       and (PriorEntry.RegistryRecord = ANode.RegistryRecord)
       and (PriorEntry.ResolvedURL <> '') then
      AResolvedURL := PriorEntry.ResolvedURL
    else if Session.Acquired then
      AResolvedURL := Session.ArchiveURL(Package)
    else
      AResolvedURL := '';
  end;

  procedure RequireSignedRegistryArchive(const ANode: TResolveNode;
    const AArchive: string);
  var Package: TLWPTRegistryPackage; Stream: TLWPTProtectedFileStream;
  begin
    if not FindRegistryPackage(ANode.RegistryRecord, Package)
       or (Package.Name <> ANode.Name) then
      raise EVerifyError.CreateFmt(
        '[offline] registry dependency "%s": locked record %s was not '
        + 'verified for it', [ANode.Name, ANode.RegistryRecord]);
    if not LongPathFileExists(AArchive) then
      raise EFetchError.CreateFmt(
        '[offline] verified archive for "%s" is unavailable', [ANode.Name]);
    Stream := OpenProtectedFileStream(AArchive, fmOpenRead or fmShareDenyNone);
    try
      VerifyRegistryArtifact(Package, Stream);
    finally
      Stream.Free;
    end;
  end;

  function SelectNode(const ANode: TResolveNode): TSelectionState;
  var
    Requirements: TResolverRequirementArray;
    Refs: TGitRefArray;
    Selection: TResolverSelection;
    k, Longest: Integer;
    AllSHA, HasWorkspaceConstraint: Boolean;
    WorkspaceVersion: string;
    PriorEntry: TResolved;
  begin
    Result := Default(TSelectionState);
    Result.Name := ANode.Name;
    Result.SourceIdentity := SourceKey(ANode.Dep, ANode.CustomSources);
    CheckGitRequirements(ANode);
    if (AOffline and IsNetworkBacked(ANode)) or KeepSelection(ANode, PriorEntry) then
    begin
      SelectLockedNode(ANode, Result);
      Exit;
    end;
    if ANode.Dep.SrcKind = skRegistry then
    begin
      SelectRegistryNode(ANode, Result);
      Exit;
    end;
    if ANode.Dep.SrcKind <> skGitHost then
    begin
      HasWorkspaceConstraint := False;
      if NodeWorkspaceVersion(ANode, WorkspaceVersion) then
      begin
        for k := 0 to High(ANode.Kinds) do
          HasWorkspaceConstraint := HasWorkspaceConstraint
            or (ANode.Kinds[k] <> vkNone);
        if HasWorkspaceConstraint then Result.RefName := WorkspaceVersion;
        Exit;
      end;
      for k := 0 to High(ANode.Kinds) do
        if ANode.Kinds[k] <> vkNone then
          RaiseNodeConflict(ANode, '', '',
            'only git-host sources support version constraints');
      Exit;
    end;

    { Only a full id can be proven or unambiguously compared: an
      abbreviated one could name a different, fork-only commit on a host
      that resolves prefixes. This holds beside named requirements too. }
    for k := 0 to High(ANode.Kinds) do
      if (ANode.Kinds[k] = vkCommitSha)
         and (Length(ANode.Specs[k]) <> GIT_OBJECT_ID_LENGTH) then
        raise EManifestError.CreateFmt(
          'dependency "%s": commit pin "%s" (required by %s) is abbreviated. '
          + '%s verifies that a pinned commit belongs to the repository and '
          + 'needs the full %d-character SHA.', [ANode.Name, ANode.Specs[k],
          ANode.Requirers[k], PROGRAM_NAME, GIT_OBJECT_ID_LENGTH]);

    AllSHA := Length(ANode.Kinds) > 0;
    Longest := 0;
    for k := 0 to High(ANode.Kinds) do
    begin
      AllSHA := AllSHA and (ANode.Kinds[k] = vkCommitSha);
      if Length(ANode.Specs[k]) > Length(ANode.Specs[Longest]) then
        Longest := k;
    end;
    if AllSHA then
    begin
      for k := 0 to High(ANode.Specs) do
        if not SameText(ANode.Specs[k],
             Copy(ANode.Specs[Longest], 1, Length(ANode.Specs[k]))) then
          RaiseNodeConflict(ANode, '', '',
            'SHA requirements do not identify the same commit');
      Result.ReachableFrom := VerifyCommitPin(ANode, ANode.Specs[Longest]);
      Result.RefName := ANode.Specs[Longest];
      Result.CommitSHA := ANode.Specs[Longest];
      Exit;
    end;

    SetLength(Requirements, Length(ANode.Specs));
    for k := 0 to High(Requirements) do
    begin
      Requirements[k].Spec := ANode.Specs[k];
      Requirements[k].Kind := ANode.Kinds[k];
      Requirements[k].Requirer := ANode.Requirers[k];
    end;
    try
      Refs := CachedRefs(ANode);
    except
      on E: Exception do
      begin
        if FindPriorLock(ANode, PriorEntry)
           and PriorSelectionSatisfies(ANode, PriorEntry) then
        begin
          { The fetch that follows must reproduce the locked archive bytes
            (ExpectedVerifyHash), so an unreachable advertisement cannot be
            used to smuggle different content in under the locked identity. }
          { A SHA requirement cannot fall back on an entry that never
            recorded a proof: without the listing it cannot be proven. }
          if NodeHasCommitPin(ANode)
             and not IsProvingRefName(PriorEntry.ReachableFrom) then
            raise;
          Result.RefName := PriorEntry.Version;
          Result.CommitSHA := PriorEntry.CommitSHA;
          Result.RefKind := PriorEntry.RefKind;
          Result.ReachableFrom := PriorEntry.ReachableFrom;
          WriteLn(ErrOutput, 'warning: tag resolution for ', ANode.Name,
            ' failed: ', E.Message, '; reusing verified lockfile identity');
          Exit;
        end;
        raise;
      end;
    end;
    try
      Selection := SelectHighestRef(ANode.Name, Requirements, Refs);
    except
      on E: EResolverConflict do
        raise EManifestError.Create(E.Message + LineEnding
          + '  canonical source: '
          + SourceKey(ANode.Dep, ANode.CustomSources));
    end;
    Result.RefName := Selection.RefName;
    Result.CommitSHA := Selection.CommitSHA;
    Result.RefKind := SelectedRefKind(ANode, Refs, Selection);
    RejectMovedRef(ANode, Result);
    { A SHA requirement beside named ones selects the same commit as the
      named ref, but only through the listing's (possibly peeled) claim.
      It is proven exactly like a lone pin (ADR-0047). }
    for k := 0 to High(ANode.Kinds) do
      if ANode.Kinds[k] = vkCommitSha then
      begin
        Result.ReachableFrom := VerifyCommitPin(ANode, ANode.Specs[k]);
        Break;
      end;
  end;

  procedure EnqueueNode(AIndex: Integer);
  var n: Integer;
  begin
    for n := 0 to High(Queue) do
      if Queue[n] = AIndex then Exit;
    n := Length(Queue);
    SetLength(Queue, n + 1);
    Queue[n] := AIndex;
  end;

  { A registry package's edges come from its signed record, never from the
    archive manifest (ADR-0051). }
  procedure AddRegistryRecordEdges(AIndex: Integer);
  var
    Package: TLWPTRegistryPackage;
    k, Target: Integer;
    Requirement: TDependency;
    Requirer: string;
  begin
    if not FindRegistryPackage(R.Nodes[AIndex].RegistryRecord, Package) then Exit;
    Requirer := R.Nodes[AIndex].Name + '@' + R.Nodes[AIndex].Version;
    for k := 0 to High(Package.Dependencies) do
    begin
      RequireInstallableRegistryName(Requirer, Package.Dependencies[k].Name);
      AConsumer.SessionForIdentity(Package.Dependencies[k].Origin,
        Package.Dependencies[k].Name, Requirer, Package.Origin);
      Requirement := RegistryRecordRequirement(Package.Dependencies[k]);
      Target := AddRequirement(R, Requirement, R.Nodes[AIndex].Name, nil);
      EnqueueNode(Target);
    end;
  end;


  function SelectionSignature(const AStates: TSelectionStateArray): string;
  var k: Integer;
  begin
    Result := '';
    for k := 0 to High(AStates) do
      Result := Result + LowerCase(AStates[k].Name) + '='
        + AStates[k].RefName + '@' + AStates[k].CommitSHA
        + AStates[k].RegistryRecord + ';';
  end;

  function RollbackPublished: string;
  var k: Integer;
  begin
    Result := '';
    for k := High(R.Nodes) downto 0 do
    begin
      if R.Nodes[k].PublishedUnit <> '' then
      begin
        if TryRollbackRestore(R.Nodes[k].UnitBackup,
             R.Nodes[k].PublishedUnit,
             'failed to roll back module "' + R.Nodes[k].Name + '"',
             Result) then
          R.Nodes[k].UnitBackup := '';
      end;
      if R.Nodes[k].PublishedArchive <> '' then
      begin
        if TryRollbackRestore(R.Nodes[k].ArchiveBackup,
             R.Nodes[k].PublishedArchive,
             'failed to roll back archive "' + R.Nodes[k].Name + '"',
             Result) then
          R.Nodes[k].ArchiveBackup := '';
      end;
    end;
  end;

  { The v3-to-v4 upgrade republishes every module from its anchor. A
    committed module that differs from its re-derived tree (drift, or a
    #352-style substitution the v3 hash could not see) is named here, before
    it is replaced (ADR-0052 section 5, step 3). }
  procedure ReportUpgradeDrift;
  var
    k: Integer;
    Committed, Reason, LinkPath: string;
  begin
    for k := 0 to High(R.Nodes) do
    begin
      Committed := IncludeTrailingPathDelimiter(AModulesRoot) + R.Nodes[k].Name;
      Reason := '';
      if not LongPathDirectoryExists(Committed) then
        Reason := 'is missing'
      else
        try
          LinkPath := FindTreeLink(Committed);
          if LinkPath <> '' then
            Reason := 'contains a link at ' + LinkPath
          else if HashTree(Committed) <> R.Nodes[k].Hash then
            Reason := 'differs from the tree re-derived from its '
              + 'archive or source';
        except
          on E: EVerifyError do Reason := 'cannot be hashed: ' + E.Message;
        end;
      if Reason <> '' then
        WriteLn('repair: module "', R.Nodes[k].Name, '" at ',
          ProjectDisplayPath(AProjectRoot, Committed), ' ', Reason,
          '; replacing it with the re-derived tree');
    end;
  end;

  procedure PublishPlan;
  var
    k: Integer;
    FinalUnitDir, FinalArchive: string;
  begin
    { Recheck mutable sources before the first committed move. }
    RecheckLocalSources(R, AWorkspaces, AProjectRoot, PlanScratch, AMutation.PatchFile);

    for k := 0 to High(R.Nodes) do
    begin
      FinalUnitDir := IncludeTrailingPathDelimiter(AModulesRoot)
        + R.Nodes[k].Name;
      R.Nodes[k].PublishedUnit := FinalUnitDir;
      if not AtomicRetainPath(FinalUnitDir, ARollbackRoot,
           'module-' + R.Nodes[k].Name, R.Nodes[k].UnitBackup) then
        raise EFetchError.CreateFmt(
          'failed to retain rollback copy for module "%s"',
          [R.Nodes[k].Name]);
      {$IFDEF INSTALL_TESTING}
      if SameText(TestSeamValue('HALT_AFTER_MODULE_RETAIN'),
         R.Nodes[k].Name) then
        TerminateAbruptlyForTesting(87);
      {$ENDIF}
      FinalArchive := '';
      if not (R.Nodes[k].Dep.SrcKind in [skLocal, skWorkspace]) then
      begin
        FinalArchive := ArchivePathForRef(AArchivesRoot, R.Nodes[k].Name,
          R.Nodes[k].Dep.SrcKind, R.Nodes[k].Version);
        R.Nodes[k].PublishedArchive := FinalArchive;
        if not AtomicRetainPath(FinalArchive, ARollbackRoot,
             'archive-' + R.Nodes[k].Name,
             R.Nodes[k].ArchiveBackup) then
          raise EFetchError.CreateFmt(
            'failed to retain rollback copy for archive "%s"',
            [R.Nodes[k].Name]);
        if (R.Nodes[k].Archive <> '')
           and not AtomicMoveFile(R.Nodes[k].Archive, FinalArchive) then
          raise EFetchError.CreateFmt(
            'failed to publish archive for "%s"', [R.Nodes[k].Name]);
      end;
      { Publish the exact candidate tree whose filtered bytes and child
        manifest drove resolution and preflight validation. Never reread a
        mutable live local/workspace source during the commit phase. }
      if not AtomicMoveDir(R.Nodes[k].UnitDir, FinalUnitDir) then
        raise EFetchError.CreateFmt(
          'failed to publish module tree for "%s"', [R.Nodes[k].Name]);
      R.Nodes[k].UnitDir := FinalUnitDir;
      if R.Nodes[k].Dep.SrcKind in [skLocal, skWorkspace] then
        R.Nodes[k].Archive := ''
      else
        R.Nodes[k].Archive := FinalArchive;
      R.Nodes[k].Hash := HashTree(FinalUnitDir);
      {$IFDEF INSTALL_TESTING}
      if StrToIntDef(TestSeamValue('FAIL_PUBLISH_AFTER'), -1) = k + 1 then
        raise EFetchError.CreateFmt(
          'injected publication failure after package %d', [k + 1]);
      if StrToIntDef(TestSeamValue('HALT_PUBLISH_AFTER'), -1) = k + 1 then
        TerminateAbruptlyForTesting(86);
      {$ENDIF}
    end;
  end;

  { The v3-to-v4 upgrade checks every root requirement against the lock
    before it stages anything, with the checks selection itself applies.
    Staging stops at the first missing archive, so without this a bumped
    or added dependency later in the graph would be reported only once
    that archive was back, one restore at a time (ADR-0052 section 5).
    Requirements that transitive manifests add are still checked as the
    graph is walked. }
  procedure RequireRootAgreement;
  var k, m: Integer; Facts: string; State: TSelectionState;
    Known, SourceMatches: Boolean;

    procedure AddFact(const AFact: string);
    begin
      if Facts <> '' then Facts := Facts + '; ';
      Facts := Facts + AFact;
    end;

  begin
    Facts := '';
    for k := 0 to High(R.Nodes) do
    begin
      if NodeHasSourceConflict(R.Nodes[k]) then Continue;
      Known := False;
      SourceMatches := False;
      for m := 0 to High(APriorLock) do
        if SameText(APriorLock[m].Name, R.Nodes[k].Name) then
        begin
          Known := True;
          if LockSourceMatches(R.Nodes[k], APriorLock[m]) then
            SourceMatches := True;
        end;
      if not Known then
      begin
        AddFact(Format('manifest graph reaches "%s" but the lockfile has '
          + 'no entry', [R.Nodes[k].Name]));
        Continue;
      end;
      { A local or workspace source is read live, so only its identity can
        disagree before the walk: the same check the end of the walk
        applies (VerifyOfflineAgainstLockfile). }
      if not IsNetworkBacked(R.Nodes[k]) then
      begin
        if not SourceMatches then
          AddFact(Format('source or extraction policy changed for "%s"',
            [R.Nodes[k].Name]));
        Continue;
      end;
      try
        State := Default(TSelectionState);
        SelectLockedNode(R.Nodes[k], State);
      except
        on E: ELockDisagreement do AddFact(E.Fact);
      end;
    end;
    if Facts <> '' then
      raise ELockDisagreement.CreateFact('[offline]', Facts, 'Run `'
        + PROGRAM_NAME + ' install` online to resolve the changed graph.');
  end;

begin
  PlanRoot := MakeTmpPath(ATmpRoot, 'resolver-plan');
  PlanModules := PlanRoot + '/modules';
  PlanArchives := PlanRoot + '/archives';
  PlanScratch := PlanRoot + '/scratch';
  Previous := nil;
  RefCache := nil;
  VerifiedPins := TStringList.Create;
  SeenSignatures := TStringList.Create;
  RegistryWarnings := TStringList.Create;
  RegistryPackages := nil;
  try
    Round := 0;
    repeat
      Inc(Round);
      if Round > 128 then
        raise EManifestError.Create(
          'dependency resolution did not reach a fixed point');
      if LongPathDirectoryExists(PlanModules) then WipeDir(PlanModules);
      if LongPathDirectoryExists(PlanArchives) then WipeDir(PlanArchives);
      if LongPathDirectoryExists(PlanScratch) then WipeDir(PlanScratch);
      LongPathForceDirectories(PlanModules);
      LongPathForceDirectories(PlanArchives);
      LongPathForceDirectories(PlanScratch);
      R := Default(TResolution);
      Queue := nil;

      { Collect all root requirements before selecting any root candidate. }
      for i := 0 to High(ARootMan.Deps) do
        AddRequirement(R, ARootMan.Deps[i], ARootMan.Name,
          ARootMan.CustomSources);
      for i := 0 to High(R.Nodes) do EnqueueNode(i);
      if AUpgrade and (Round = 1) then RequireRootAgreement;

      Head := 0;
      while Head < Length(Queue) do
      begin
        idx := Queue[Head];
        Inc(Head);
        SelectionDeferred := False;
        if NodeHasSourceConflict(R.Nodes[idx]) then
          SelectionDeferred := True;
        try
          if not SelectionDeferred then
          begin
            j := FindSelection(Previous, R.Nodes[idx].Name);
            if (j >= 0) and (Previous[j].SourceIdentity =
                 SourceKey(R.Nodes[idx].Dep,
                   R.Nodes[idx].CustomSources)) then
            begin
              R.Nodes[idx].Version := Previous[j].RefName;
              R.Nodes[idx].CommitSHA := Previous[j].CommitSHA;
              R.Nodes[idx].RefKind := Previous[j].RefKind;
              R.Nodes[idx].ReachableFrom := Previous[j].ReachableFrom;
              R.Nodes[idx].RegistryOrigin := Previous[j].RegistryOrigin;
              R.Nodes[idx].RegistryRecord := Previous[j].RegistryRecord;
            end
            else
            begin
              Desired := nil;
              SetLength(Desired, 1);
              Desired[0] := SelectNode(R.Nodes[idx]);
              R.Nodes[idx].Version := Desired[0].RefName;
              R.Nodes[idx].CommitSHA := Desired[0].CommitSHA;
              R.Nodes[idx].RefKind := Desired[0].RefKind;
              R.Nodes[idx].ReachableFrom := Desired[0].ReachableFrom;
              R.Nodes[idx].RegistryOrigin := Desired[0].RegistryOrigin;
              R.Nodes[idx].RegistryRecord := Desired[0].RegistryRecord;
            end;
          end;
        except
          on E: EManifestError do
            SelectionDeferred := True;
        end;
        { A terminal selection error must be emitted only after the rest of
          the reachable queue has contributed its requirements. This node
          cannot become satisfiable as constraints accumulate, so it needs no
          candidate expansion; the complete-set SelectNode pass below emits
          the final diagnostic after every independent node was visited. }
        if SelectionDeferred then Continue;

        WriteLn('  staging ', R.Nodes[idx].Name, ' @ ',
          R.Nodes[idx].Version, ' for resolver round ', Round);
        FetchRef := R.Nodes[idx].CommitSHA;
        if FetchRef = '' then FetchRef := R.Nodes[idx].Version;
        CacheArchive := PlanRoot + '/candidate-cache/'
          + SHA256Hex(BytesOf(SourceKey(R.Nodes[idx].Dep,
          R.Nodes[idx].CustomSources) + '|'
          + FetchRef)) + '.tar.gz';
        if (R.Nodes[idx].Dep.SrcKind = skRegistry) and not AOffline then
          StageRegistryNode(R.Nodes[idx], CacheArchive, UnitDir, Archive,
            ArchiveHash, ResolvedURL)
        else if (AOffline and IsNetworkBacked(R.Nodes[idx]))
             or HaveCommittedSelection(R.Nodes[idx]) then
        begin
          if LongPathFileExists(CacheArchive) then
          begin
            { The candidate was staged for another dependency naming the same
              source and ref, so this node's own locked archive identity is
              checked before its bytes are copied or extracted (ADR-0048). }
            if not FindPriorLock(R.Nodes[idx], LockedEntry) then
              raise EVerifyError.CreateFmt(
                '[offline] dependency "%s" has no compatible lock entry',
                [R.Nodes[idx].Name]);
            if R.Nodes[idx].CommitSHA <> '' then
              StagedRefLabel := 'commit ' + LowerCase(FetchRef)
            else
              StagedRefLabel := 'ref ' + FetchRef;
            EnsureLockedArchiveIdentity(R.Nodes[idx].Name,
              Format('[offline] the archive staged for locked %s by '
                + 'another dependency does not match %s',
                [StagedRefLabel, LWPT.Core.LOCKFILE]),
              LockedEntry.ArchiveHash, 'sha256:' + SHA256File(CacheArchive),
              'Restore the committed archives, or run `' + PROGRAM_NAME
              + ' install` online to resolve the dependency again.');
            UnitDir := IncludeTrailingPathDelimiter(PlanModules)
              + R.Nodes[idx].Name;
            Archive := ArchivePathForRef(PlanArchives, R.Nodes[idx].Name,
              R.Nodes[idx].Dep.SrcKind, FetchRef);
            LongPathForceDirectories(ExtractFileDir(Archive));
            if not CopyFileContent(CacheArchive, Archive) then
              raise EFetchError.CreateFmt(
                '[offline] failed to restore staged candidate "%s"',
                [R.Nodes[idx].Name]);
            ArchiveHash := 'sha256:' + SHA256File(Archive);
            ResolvedURL := LockedEntry.ResolvedURL;
          end
          else
          begin
            StageLockedArchive(R.Nodes[idx], FetchRef, UnitDir, Archive,
              ArchiveHash, ResolvedURL);
            LongPathForceDirectories(ExtractFileDir(CacheArchive));
            if not CopyFileContent(Archive, CacheArchive) then
              raise EFetchError.CreateFmt(
                '[offline] failed to retain staged candidate "%s"',
                [R.Nodes[idx].Name]);
          end;
        end
        else if (R.Nodes[idx].Dep.SrcKind in [skGitHost, skURL])
           and LongPathFileExists(CacheArchive) then
        begin
          { The candidate may have been fetched for another dependency that
            names the same source and commit but has no locked identity of
            its own, so this node's lock is checked before the bytes are
            used. }
          ArchiveHash := 'sha256:' + SHA256File(CacheArchive);
          VerifyArchiveHash := ExpectedVerifyHash(R.Nodes[idx],
            VerifyContext);
          EnsureLockedArchiveIdentity(R.Nodes[idx].Name, VerifyContext,
            VerifyArchiveHash, ArchiveHash);
          UnitDir := IncludeTrailingPathDelimiter(PlanModules)
            + R.Nodes[idx].Name;
          Archive := ArchivePathForRef(PlanArchives, R.Nodes[idx].Name,
            R.Nodes[idx].Dep.SrcKind, FetchRef);
          LongPathForceDirectories(ExtractFileDir(Archive));
          if not CopyFileContent(CacheArchive, Archive) then
            raise EFetchError.CreateFmt(
              'failed to restore cached resolver candidate "%s"',
              [R.Nodes[idx].Name]);
          ArchiveHash := 'sha256:' + SHA256File(Archive);
          ResolvedURL := FetchURL(R.Nodes[idx].Dep, FetchRef,
            R.Nodes[idx].CustomSources);
        end
        else
        begin
          ExpectedArchiveHash := ExpectedHashForSelection(R.Nodes[idx]);
          VerifyArchiveHash := ExpectedVerifyHash(R.Nodes[idx],
            VerifyContext);
          FetchToCache(R.Nodes[idx].Dep, FetchRef,
            PlanModules, PlanArchives, PlanScratch, AProjectRoot,
            ExpectedArchiveHash,
            R.Nodes[idx].CustomSources, AWorkspaces,
            AObjectStore,
            VerifyArchiveHash, VerifyContext,
            UnitDir, Archive, ArchiveHash, ResolvedURL);
          if (Archive <> '') and LongPathFileExists(Archive) then
          begin
            LongPathForceDirectories(ExtractFileDir(CacheArchive));
            if not CopyFileContent(Archive, CacheArchive) then
              raise EFetchError.CreateFmt(
                'failed to cache resolver candidate "%s"',
                [R.Nodes[idx].Name]);
          end;
        end;
        { An offline registry archive, from the committed project or the
          per-user CAS, must also be the signed record's before extraction. }
        if AOffline and (R.Nodes[idx].Dep.SrcKind = skRegistry) then
          RequireSignedRegistryArchive(R.Nodes[idx], Archive);
        if (Archive <> '') and LongPathFileExists(Archive) then
        begin
          ExtractTmp := MakeTmpPath(PlanScratch,
            'extract-' + R.Nodes[idx].Name);
          LongPathForceDirectories(ExtractTmp);
          try
            ExtractArchive(Archive, ExtractTmp, '');
            if R.Nodes[idx].Dep.SrcKind = skRegistry then
              RequireRegistryManifestIdentity(R.Nodes[idx].Name,
                R.Nodes[idx].Version, ExtractTmp);
            ApplyIncludeExclude(ExtractTmp,
              R.Nodes[idx].Dep.IncludeGlobs,
              R.Nodes[idx].Dep.ExcludeGlobs, nil, R.Nodes[idx].Name);
            if not AtomicMoveDir(ExtractTmp, UnitDir) then
              raise EExtractError.CreateFmt(
                'failed to stage module tree for "%s"',
                [R.Nodes[idx].Name]);
          except
            on E: Exception do
            begin
              if LongPathDirectoryExists(ExtractTmp) then WipeDir(ExtractTmp);
              raise EExtractError.CreateFmt(
                'extract failed for "%s" from %s: %s',
                [R.Nodes[idx].Name, Archive, E.Message]);
            end;
          end;
        end;
        R.Nodes[idx].UnitDir := UnitDir;
        R.Nodes[idx].Archive := Archive;
        R.Nodes[idx].ArchiveHash := ArchiveHash;
        R.Nodes[idx].ResolvedURL := ResolvedURL;
        if GraphManifest(AWorkspaces, AProjectRoot, R.Nodes[idx].Dep,
          UnitDir, ChildMan, ManifestRelDir, IsMember) then
        begin
          SetLength(R.Nodes[idx].UnitSubdirs, Length(ChildMan.Units));
          for i := 0 to High(ChildMan.Units) do
            if ManifestRelDir = '' then
              R.Nodes[idx].UnitSubdirs[i] := ChildMan.Units[i]
            else
              R.Nodes[idx].UnitSubdirs[i] := ManifestRelDir + '/'
                + ChildMan.Units[i];
          { A registry package's archive manifest contributes units only. }
          if R.Nodes[idx].Dep.SrcKind <> skRegistry then
          begin
            if IsMember and (AConsumer <> nil) then
              CheckMemberRegistries(ARootMan, ChildMan, R.Nodes[idx].Name,
                AConsumer);
            for i := 0 to High(ChildMan.Deps) do
            begin
              if not FollowChildDependency(ChildMan.Deps[i], IsMember) then Continue;
              if not IsMember then
                RefuseNestedRegistryDependency(R.Nodes[idx].Dep,
                  ChildMan.Deps[i]);
              j := AddRequirement(R, ChildMan.Deps[i], R.Nodes[idx].Name,
                ChildMan.CustomSources);
              EnqueueNode(j);
            end;
          end;
        end;
        if R.Nodes[idx].Dep.SrcKind = skRegistry then
          AddRegistryRecordEdges(idx);
      end;

      SetLength(Desired, Length(R.Nodes));
      Stable := True;
      for i := 0 to High(R.Nodes) do
      begin
        if NodeHasSourceConflict(R.Nodes[i]) then
          RaiseSourceConflict(R.Nodes[i]);
        Desired[i] := SelectNode(R.Nodes[i]);
        R.Nodes[i].SourceIdentity := Desired[i].SourceIdentity;
        R.Nodes[i].ConstraintFingerprint :=
          NodeConstraintFingerprint(R.Nodes[i]);
        Stable := Stable
          and (Desired[i].RefName = R.Nodes[i].Version)
          and SameText(Desired[i].CommitSHA, R.Nodes[i].CommitSHA)
          and (Desired[i].RegistryRecord = R.Nodes[i].RegistryRecord);
        { The node may have been staged before a later round added a SHA
          requirement; the proof belongs to the complete requirement set. }
        if (Desired[i].RefName = R.Nodes[i].Version)
           and SameText(Desired[i].CommitSHA, R.Nodes[i].CommitSHA) then
        begin
          R.Nodes[i].ReachableFrom := Desired[i].ReachableFrom;
          R.Nodes[i].RefKind := Desired[i].RefKind;
        end;
      end;
      if not Stable then
      begin
        if SeenSignatures.IndexOf(SelectionSignature(Desired)) >= 0 then
          raise EManifestError.Create(
            'dependency resolution oscillates between highest-version '
            + 'candidate graphs; backtracking is intentionally disabled');
        SeenSignatures.Add(SelectionSignature(Desired));
        Previous := Desired;
      end;
    until Stable;

    { The solver can visit a version whose sources differ from the
      selected version. Patches cannot change discovery metadata, so
      only apply them to the final, filtered, private source trees. }
    for i := 0 to High(R.Nodes) do
    begin
      ApplyDependencyPatch(R.Nodes[i].UnitDir, PlanScratch, R.Nodes[i].Dep);
      if LongPathDirectoryExists(R.Nodes[i].UnitDir) then
        R.Nodes[i].Hash := HashTree(R.Nodes[i].UnitDir);
      if (AMutation.PatchFile <> '') and (R.Nodes[i].Dep.PatchFile = AMutation.PatchFile)
         and (R.Nodes[i].Hash <> AMutation.EditedTreeHash) then
        raise EConcurrencyError.Create('upstream changed during patch capture for "'
          + R.Nodes[i].Name + '". Move the edit aside and start again.');
    end;
    if AOffline then
    begin
      ResolutionToResolved(R, OfflineResolved);
      VerifyOfflineAgainstLockfile(OfflineResolved, APriorLock,
        not AUpgrade);
    end;
    if AUpgrade then ReportUpgradeDrift;

    try
      { Checkpoint freshness is judged again immediately before the first
        committed move, after every archive transfer. }
      if AConsumer <> nil then AConsumer.RecheckFreshness;
      PublishPlan;
    except
      on E: Exception do
      begin
        RollbackFailures := RollbackPublished;
        if RollbackFailures <> '' then
          raise EExtractError.Create(E.Message + LineEnding
            + 'rollback failures:' + LineEnding + RollbackFailures);
        raise;
      end;
    end;
  finally
    RegistryWarnings.Free;
    SeenSignatures.Free;
    VerifiedPins.Free;
    if LongPathDirectoryExists(PlanRoot) then WipeDir(PlanRoot);
  end;
end;

function RollbackResolutionPublication(var R: TResolution): string;
var i: Integer;
begin
  Result := '';
  for i := High(R.Nodes) downto 0 do
  begin
    if R.Nodes[i].PublishedUnit <> '' then
    begin
      if TryRollbackRestore(R.Nodes[i].UnitBackup,
           R.Nodes[i].PublishedUnit,
           'failed to roll back module "' + R.Nodes[i].Name + '"',
           Result) then
        R.Nodes[i].UnitBackup := '';
    end;
    if R.Nodes[i].PublishedArchive <> '' then
    begin
      if TryRollbackRestore(R.Nodes[i].ArchiveBackup,
           R.Nodes[i].PublishedArchive,
           'failed to roll back archive "' + R.Nodes[i].Name + '"',
           Result) then
        R.Nodes[i].ArchiveBackup := '';
    end;
  end;
end;

procedure FinalizeResolutionPublication(var R: TResolution);
var i: Integer;
begin
  for i := 0 to High(R.Nodes) do
  begin
    if R.Nodes[i].UnitBackup <> '' then
      AtomicDiscardRetainedPath(R.Nodes[i].UnitBackup);
    if R.Nodes[i].ArchiveBackup <> '' then
      AtomicDiscardRetainedPath(R.Nodes[i].ArchiveBackup);
    R.Nodes[i].UnitBackup := '';
    R.Nodes[i].ArchiveBackup := '';
  end;
end;

procedure RetainOrphanedPackagePaths(
  const AOldLock, ANewLock: array of TResolved;
  const AModulesRoot, AArchivesRoot, ATmpRoot: string;
  const AScope: TOrphanPruneScope;
  out ARollbacks: TPathRollbackArray);
var Paths: TStringArray; i, n: Integer; Backup: string;
begin
  ARollbacks := nil;
  CollectOrphanedPackagePaths(AOldLock, ANewLock,
    AModulesRoot, AArchivesRoot, AScope, Paths);
  for i := 0 to High(Paths) do
  begin
    Backup := '';
    if not AtomicRetainPath(Paths[i], ATmpRoot,
         'orphan-' + IntToStr(i + 1), Backup) then
      raise EExtractError.CreateFmt(
        'failed to retain rollback copy for orphan "%s"', [Paths[i]]);
    if Backup = '' then Continue;
    n := Length(ARollbacks);
    SetLength(ARollbacks, n + 1);
    ARollbacks[n].OriginalPath := Paths[i];
    ARollbacks[n].BackupPath := Backup;
    if not AtomicRemovePath(Paths[i]) then
      raise EExtractError.CreateFmt(
        'failed to prune retained orphan "%s"', [Paths[i]]);
    WriteLn('pruned ', Paths[i]);
  end;
end;

function RollbackRetainedPaths(var ARollbacks: TPathRollbackArray): string;
var i: Integer;
begin
  Result := '';
  for i := High(ARollbacks) downto 0 do
    if TryRollbackRestore(ARollbacks[i].BackupPath,
         ARollbacks[i].OriginalPath,
         'failed to restore pruned path "'
         + ARollbacks[i].OriginalPath + '"', Result) then
      ARollbacks[i].BackupPath := '';
  if Result = '' then ARollbacks := nil;
end;

procedure DiscardRetainedPaths(var ARollbacks: TPathRollbackArray);
var i: Integer;
begin
  for i := 0 to High(ARollbacks) do
    if ARollbacks[i].BackupPath <> '' then
      AtomicDiscardRetainedPath(ARollbacks[i].BackupPath);
  ARollbacks := nil;
end;

{ Size of a file by path, as a string; '0' if absent. }
function FileSizeBytes(const APath: string): string;
var Entries: TLWPTDirectoryEntries;
begin
  Result := '0';
  Entries := ListDirectoryEntries(ExtractFileDir(APath),
    ExtractFileName(APath), faAnyFile);
  if Length(Entries) > 0 then Result := IntToStr(Entries[0].Size);
end;


{ ===========================================================================
  CLI
  =========================================================================== }
function FindLockEntry(const AEntries: array of TResolved;
  const AName: string; out AEntry: TResolved): Boolean;
var
  Index: Integer;
begin
  Result := False;
  AEntry := Default(TResolved);
  for Index := 0 to High(AEntries) do
    if SameText(AEntries[Index].Name, AName) then
    begin
      if Result then
        raise EVerifyError.CreateFmt(
          'ambiguous lock entries "%s" and "%s". Run %s install to regenerate the lockfile',
          [AEntry.Name, AEntries[Index].Name, PROGRAM_NAME]);
      AEntry := AEntries[Index];
      Result := True;
    end;
end;

{ Cross-reference a resolution graph against the lockfile entries; raise
  EVerifyError on any mismatch. Both directions matter: a lockfile entry
  without a graph node means the modules tree has been pruned vs the
  lock, and a graph node without a lockfile entry means a new dep was
  added without re-running install (manifest drift). }
procedure VerifyAgainstLockfile(const AResolved: array of TResolved;
  const ALockEntries: array of TResolved);

  function GraphHasEntry(const AName: string): Boolean;
  var k: Integer;
  begin
    for k := 0 to High(AResolved) do
      if SameText(AResolved[k].Name, AName) then Exit(True);
    Result := False;
  end;

var
  i: Integer;
  Lock: TResolved;
begin
  { graph -> lockfile direction }
  for i := 0 to High(AResolved) do
  begin
    if not FindLockEntry(ALockEntries, AResolved[i].Name, Lock) then
      raise EVerifyError.CreateFmt(
        '[frozen] manifest declares "%s" but lockfile has no entry. '
        + 'Run `' + PROGRAM_NAME
        + ' install` (without --frozen) to regenerate the lockfile.',
        [AResolved[i].Name]);

    if AResolved[i].PatchHash <> Lock.PatchHash then
      raise EVerifyError.CreateFmt(
        '[frozen] patch changed for "%s". Run `%s install` and commit the updated state.',
        [AResolved[i].Name, PROGRAM_NAME]);
    if AResolved[i].Hash <> Lock.Hash then
      raise EVerifyError.CreateFmt(
        '[frozen] tree hash mismatch for "%s": disk=%s lockfile=%s. '
        + 'The modules tree was modified after install. Restore from '
        + 'the committed ' + MODULES_DIR + '/ or re-run `' + PROGRAM_NAME
        + ' install`.',
        [AResolved[i].Name, AResolved[i].Hash, Lock.Hash]);

    { Archive hash check, but only when both sides have one. Local
      sources legitimately have no archive; mismatch on one side
      means the lockfile and the on-disk archives disagree. }
    if (AResolved[i].ArchiveHash <> '') or (Lock.ArchiveHash <> '') then
      if AResolved[i].ArchiveHash <> Lock.ArchiveHash then
        raise EVerifyError.CreateFmt(
          '[frozen] archive hash mismatch for "%s": disk=%s lockfile=%s. '
          + 'The ' + ARCHIVES_DIR + '/ tarball was modified after install. '
          + 'Restore it from version control or re-run `' + PROGRAM_NAME
          + ' install`.',
          [AResolved[i].Name, AResolved[i].ArchiveHash, Lock.ArchiveHash]);
  end;

  { lockfile -> graph direction }
  for i := 0 to High(ALockEntries) do
    if not GraphHasEntry(ALockEntries[i].Name) then
      raise EVerifyError.CreateFmt(
        '[frozen] lockfile has "%s" but no manifest dep + child manifest '
        + 'reaches it. The dep was removed from the manifest tree but '
        + 'the lockfile not regenerated. Run `' + PROGRAM_NAME
        + ' install` without --frozen.',
        [ALockEntries[i].Name]);
end;

procedure VerifyOfflineAgainstLockfile(const AResolved: array of TResolved;
  const ALockEntries: array of TResolved; const ACheckTreeHash: Boolean);
const
  CHANGED_GRAPH_HINT = 'Run `' + PROGRAM_NAME
    + ' install` online to resolve the changed graph.';

  function LockedCommitIdentity(const AEntry: TResolved): string;
  var Kind: TVersionKind; Value: string;
  begin
    Result := AEntry.CommitSHA;
    if Result <> '' then Exit;
    ParseVersionSpec(AEntry.Version, Kind, Value);
    if Kind = vkCommitSha then Result := Value;
  end;

  function GraphHasEntry(const AName: string): Boolean;
  var k: Integer;
  begin
    for k := 0 to High(AResolved) do
      if SameText(AResolved[k].Name, AName) then Exit(True);
    Result := False;
  end;

var
  i: Integer;
  Lock: TResolved;
  LockCommit: string;
begin
  for i := 0 to High(AResolved) do
  begin
    if not FindLockEntry(ALockEntries, AResolved[i].Name, Lock) then
      raise ELockDisagreement.CreateFact('[offline]', Format(
        'manifest graph reaches "%s" but the lockfile has no entry',
        [AResolved[i].Name]), CHANGED_GRAPH_HINT);
    if AResolved[i].PatchHash <> Lock.PatchHash then
      raise ELockDisagreement.CreateFact('[offline]', Format(
        'patch changed for "%s"', [AResolved[i].Name]), CHANGED_GRAPH_HINT);
    if ((Lock.SourceIdentity <> '')
        and (AResolved[i].SourceIdentity <> Lock.SourceIdentity))
       or ((Lock.SourceIdentity = '')
        and (AResolved[i].SrcOriginal <> Lock.SrcOriginal)) then
      raise ELockDisagreement.CreateFact('[offline]', Format(
        'source or extraction policy changed for "%s"',
        [AResolved[i].Name]), CHANGED_GRAPH_HINT);
    if (Lock.ConstraintFingerprint <> '')
       and (AResolved[i].ConstraintFingerprint <>
         Lock.ConstraintFingerprint) then
      raise ELockDisagreement.CreateFact('[offline]', Format(
        'accumulated constraints changed for "%s"',
        [AResolved[i].Name]), CHANGED_GRAPH_HINT);
    LockCommit := LockedCommitIdentity(Lock);
    if (AResolved[i].Version <> Lock.Version)
       or not SameText(AResolved[i].CommitSHA, LockCommit)
       or (AResolved[i].RegistryOrigin <> Lock.RegistryOrigin)
       or (AResolved[i].RegistryRecord <> Lock.RegistryRecord) then
      raise ELockDisagreement.CreateFact('[offline]', Format(
        'locked resolution identity changed for "%s"',
        [AResolved[i].Name]), CHANGED_GRAPH_HINT);
    { The v3-to-v4 upgrade never consults a v3 computedHash: it is the
      value the #352 flaw lets a forged tree match (ADR-0052). A local or
      workspace source is copied again, so its mismatch means the source
      changed after the lock was written. }
    if ACheckTreeHash and (AResolved[i].Hash <> Lock.Hash)
       and (AResolved[i].SrcKind = skLocal) then
      raise EVerifyError.CreateFmt(
        '[offline] tree hash mismatch for "%s": staged=%s lockfile=%s. '
        + 'Its local or workspace source changed after it was installed. '
        + 'Run `%s install` and commit the updated %s and module.',
        [AResolved[i].Name, AResolved[i].Hash, Lock.Hash, PROGRAM_NAME,
         LWPT.Core.LOCKFILE]);
    if ACheckTreeHash and (AResolved[i].Hash <> Lock.Hash) then
      raise EVerifyError.CreateFmt(
        '[offline] tree hash mismatch for "%s": staged=%s lockfile=%s. '
        + 'The available source does not reconstruct the locked module tree.',
        [AResolved[i].Name, AResolved[i].Hash, Lock.Hash]);
    if AResolved[i].ArchiveHash <> Lock.ArchiveHash then
      raise EVerifyError.CreateFmt(
        '[offline] archive hash mismatch for "%s": staged=%s '
        + 'lockfile=%s. Restore verified locked content.',
        [AResolved[i].Name, AResolved[i].ArchiveHash, Lock.ArchiveHash]);
  end;
  for i := 0 to High(ALockEntries) do
    if not GraphHasEntry(ALockEntries[i].Name) then
      raise ELockDisagreement.CreateFact('[offline]', Format(
        'lockfile has "%s" but the manifest graph does not reach it',
        [ALockEntries[i].Name]), CHANGED_GRAPH_HINT);
end;

{ Frozen-mode archive-hash recovery helper. The resolver doesn't know
  the archive filename in frozen mode (the resolved ref lives in the
  lockfile, not the manifest); look the entry up and re-hash. }
procedure FillFrozenArchiveHash(var AGraphEntry: TResolved;
  const ALock: TResolved; const AArchivesRoot: string);
var
  Archive: string;
begin
  if ALock.SrcKind = skLocal then Exit;
  Archive := ArchivePathForRef(AArchivesRoot, AGraphEntry.Name,
    ALock.SrcKind, ALock.Version);
  if LongPathFileExists(Archive) then
    AGraphEntry.ArchiveHash := 'sha256:' + SHA256File(Archive);
end;

{ Lockfile-diff pruning (ADR-0019, ADR-0039, ADR-0054). Compare the old
  and new lock entries. Under opsLockDiff, removed packages lose their
  module trees and archives. Under opsReplacedArchives, a removed package
  keeps everything, and only a package in both locks can lose its old
  archive. Either way an old archive is removed only when the new lock no
  longer uses it. }
function CollectOrphanedPackagePaths(
  const AOldLock, ANewLock: array of TResolved;
  const AModulesRoot, AArchivesRoot: string;
  const AScope: TOrphanPruneScope;
  out APaths: TStringArray): Integer;
var
  NewArchives: TStringArray;
  i: Integer;
  Kept: Boolean;

  function NewLockKeepsPackage(const AName: string): Boolean;
  var k: Integer;
  begin
    for k := 0 to High(ANewLock) do
      if SameText(ANewLock[k].Name, AName) then
        Exit(True);
    Result := False;
  end;

  { True when one directory lists two entries named exactly A and B.
    Links, dangling ones included, are listed as entries and never
    followed. A case-insensitive filesystem can never list both. }
  function DistinctEntries(const A, B: string): Boolean;
  var Entries: TLWPTDirectoryEntries; k: Integer; FoundA, FoundB: Boolean;
  begin
    Result := False;
    if ExtractFilePath(A) <> ExtractFilePath(B) then Exit;
    FoundA := False;
    FoundB := False;
    Entries := ListDirectoryEntries(ExtractFileDir(A), '*',
      faAnyFile or faSymLink);
    for k := 0 to High(Entries) do
    begin
      if Entries[k].Name = ExtractFileName(A) then FoundA := True;
      if Entries[k].Name = ExtractFileName(B) then FoundB := True;
    end;
    Result := FoundA and FoundB;
  end;

  procedure AddPath(const APath: string);
  var k, n: Integer;
  begin
    if APath = '' then Exit;
    { Only an existing entry, a link included and never followed, is
      pruned. An absent path has nothing to remove, and collecting it
      first could hide an existing case variant below. }
    if not (LongPathFileExists(APath) or LongPathDirectoryExists(APath)
            or IsDirSymlinkOrJunction(APath)) then
      Exit;
    { Case-distinct lock keys can name one entry on a case-insensitive
      filesystem. Retaining it twice would journal it once with its bytes
      and once as absent, and crash recovery could then delete what it had
      just restored. A case variant is a separate path only when its
      directory lists both names. }
    for k := 0 to High(APaths) do
      if (APaths[k] = APath)
         or (SameText(APaths[k], APath)
             and not DistinctEntries(APaths[k], APath)) then
        Exit;
    n := Length(APaths);
    SetLength(APaths, n + 1);
    APaths[n] := APath;
  end;

  procedure AddUnusedArchive(const AOldEntry: TResolved);
  var OldArchive, NewArchive: string;
  begin
    { Local and workspace entries have no archive (publication writes
      none for them), so no path is derived from their versions. }
    if AOldEntry.SrcKind in [skLocal, skWorkspace] then Exit;
    OldArchive := ArchivePathForRef(AArchivesRoot, AOldEntry.Name,
      AOldEntry.SrcKind, AOldEntry.Version);
    for NewArchive in NewArchives do
    begin
      { A change in package or ref spelling can name the same file on
        a case-insensitive filesystem. Compare identities for these pairs. }
      if (NewArchive = OldArchive)
         or (SameText(NewArchive, OldArchive)
             and PathsReferToSameObject(NewArchive, OldArchive)) then
        Exit;
    end;
    AddPath(OldArchive);
  end;

begin
  APaths := nil;
  Result := 0;
  if AScope = opsNone then Exit;
  SetLength(NewArchives, Length(ANewLock));
  for i := 0 to High(ANewLock) do
    if not (ANewLock[i].SrcKind in [skLocal, skWorkspace]) then
      NewArchives[i] := ArchivePathForRef(AArchivesRoot, ANewLock[i].Name,
        ANewLock[i].SrcKind, ANewLock[i].Version);
  for i := 0 to High(AOldLock) do
  begin
    Kept := NewLockKeepsPackage(AOldLock[i].Name);
    { A package that left the lock through a hand edit keeps its module
      and archive under plain install; `remove` drops it. No path is
      derived from its name, so it is not validated either. }
    if (not Kept) and (AScope = opsReplacedArchives) then Continue;
    { The names steer WipeDir/DeleteFile under .lwpt/. lwpt.lock is
      machine-written, but it sits on disk and is committed — a
      crafted key like "../.." must never become a deletion path.
      A name outside the package grammar was not written by LWPT:
      refuse loudly rather than skip silently. }
    if not ValidPackageName(AOldLock[i].Name) then
      raise ELockfileError.CreateFmt(
        'lockfile contains unsafe package key "%s"; refusing to prune',
        [AOldLock[i].Name]);

    if not Kept then
    begin
      AddPath(IncludeTrailingPathDelimiter(AModulesRoot) + AOldLock[i].Name);
      Inc(Result);
    end;
    AddUnusedArchive(AOldLock[i]);
  end;
end;

function PruneOrphanedPackages(const AOldLock, ANewLock: array of TResolved;
  const AModulesRoot, AArchivesRoot: string): Integer;
var Paths: TStringArray; i: Integer;
begin
  Result := CollectOrphanedPackagePaths(AOldLock, ANewLock,
    AModulesRoot, AArchivesRoot, opsLockDiff, Paths);
  for i := 0 to High(Paths) do
    if LongPathFileExists(Paths[i]) or LongPathDirectoryExists(Paths[i])
       or IsDirSymlinkOrJunction(Paths[i]) then
    begin
      if not AtomicRemovePath(Paths[i]) then
        raise EExtractError.CreateFmt(
          'failed to prune committed package path "%s"', [Paths[i]]);
      WriteLn('pruned ', Paths[i]);
    end;
end;

{ ===========================================================================
  Registry lock state and committed proof documents (ADR-0051)
  =========================================================================== }
type
  TRegistryProofDocument = record
    Hash: string;
    Bytes: TBytes;
  end;
  TRegistryProofDocumentArray = array of TRegistryProofDocument;
  TRegistryConsumerStateArray = array of TLWPTRegistryConsumerState;

procedure AddRegistryProofDocument(var ADocuments: TRegistryProofDocumentArray;
  const ABytes: TBytes);
var Hash: string; k: Integer;
begin
  Hash := SHA256BytesPrefixed(ABytes);
  for k := 0 to High(ADocuments) do
    if ADocuments[k].Hash = Hash then Exit;
  SetLength(ADocuments, Length(ADocuments) + 1);
  ADocuments[High(ADocuments)].Hash := Hash;
  ADocuments[High(ADocuments)].Bytes := ABytes;
end;

function SortedRegistryRecords(const AEntries: array of TResolved;
  const AIdentity: string): TStringArray;
var Records: TStringList; k: Integer;
begin
  Records := TStringList.Create;
  try
    Records.Sorted := True;
    Records.Duplicates := dupIgnore;
    Records.CaseSensitive := True;
    for k := 0 to High(AEntries) do
      if (AEntries[k].SrcKind = skRegistry)
         and (AEntries[k].RegistryOrigin = AIdentity)
         and (AEntries[k].RegistryRecord <> '') then
        Records.Add(AEntries[k].RegistryRecord);
    SetLength(Result, Records.Count);
    for k := 0 to Records.Count - 1 do Result[k] := Records[k];
  finally
    Records.Free;
  end;
end;

function SameStringArrays(const ALeft, ARight: TStringArray): Boolean;
var k: Integer;
begin
  Result := Length(ALeft) = Length(ARight);
  if not Result then Exit;
  for k := 0 to High(ALeft) do
    if ALeft[k] <> ARight[k] then Exit(False);
end;

{ The recorded accepted state is never behind the selection proof. }
procedure LiftAcceptedToProof(var AMerged: TLWPTRegistryConsumerState;
  const ATable: TLWPTRegistryLockTable);
begin
  if AMerged.State.Sequence >= ATable.Sequence then Exit;
  AMerged.State.Origin := ATable.Identity;
  AMerged.State.KeyId := ATable.KeyId;
  AMerged.State.Sequence := ATable.Sequence;
  AMerged.State.Snapshot := ATable.Snapshot;
  AMerged.State.CheckpointHash := ATable.Checkpoint;
  AMerged.State.PublishedAt := ATable.PublishedAt;
  AMerged.State.ExpiresAt := ATable.ExpiresAt;
  AMerged.State.ClockFloor := RegistryLaterTimestamp(AMerged.State.ClockFloor,
    ATable.PublishedAt);
  AMerged.Rotations := ATable.Rotations;
end;

{ One per-origin table for every origin with selected packages. A selection
  proof and its documents are carried forward byte for byte unless the set
  of selected records changed, the pin changed, or the retained proof fails
  verification. Tables carry the lock's previous recorded accepted state;
  AMerged holds the merged maximum written when the lock changes. }
procedure PlanRegistryLockState(AConsumer: TLWPTRegistryConsumer;
  const AResolved, AOldLock: TResolvedArray; const AArchivesRoot: string;
  out ATables: TLWPTRegistryLockTableArray;
  out AMerged: TRegistryConsumerStateArray;
  out ADocuments: TRegistryProofDocumentArray);
var
  SessionIndex, k, n: Integer;
  Session: TLWPTRegistrySession;
  Identity, Reason: string;
  Records, OldRecords: TStringArray;
  OldTable, Table: TLWPTRegistryLockTable;
  HasOld, Carry: Boolean;
  Verified: TLWPTVerifiedRegistrySelection;
  Selection: TLWPTRegistryLockedSelection;
  Checkpoint: TLWPTUntrustedRegistryCheckpoint;
  UserState, Merged: TLWPTRegistryConsumerState;
  Bytes: TBytes;

  procedure AddCommitted(const AHash: string);
  begin
    AddRegistryProofDocument(ADocuments,
      ReadRegistryProofDocument(AArchivesRoot, AHash));
  end;

  procedure AddVerified(const APath: string);
  begin
    if not Session.DocumentBytes(APath, Bytes) then
      raise EFetchError.CreateFmt(
        'registry %s: verified proof document %s is unavailable',
        [Session.Alias, APath]);
    AddRegistryProofDocument(ADocuments, Bytes);
  end;

begin
  ATables := nil;
  AMerged := nil;
  ADocuments := nil;
  if AConsumer = nil then Exit;
  for SessionIndex := 0 to AConsumer.Count - 1 do
  begin
    Session := AConsumer.Sessions[SessionIndex];
    Identity := Session.Identity;
    if Identity = '' then Identity := Session.LockedIdentity;
    if Identity = '' then Continue;
    Records := SortedRegistryRecords(AResolved, Identity);
    if Length(Records) = 0 then Continue;
    OldRecords := SortedRegistryRecords(AOldLock, Identity);
    HasOld := False;
    OldTable := Default(TLWPTRegistryLockTable);
    for k := 0 to High(AConsumer.LockTables) do
      if (AConsumer.LockTables[k].Identity = Identity)
         and (AConsumer.LockTables[k].TrustKeyId = Session.Declaration.KeyId) then
      begin
        OldTable := AConsumer.LockTables[k];
        HasOld := True;
        Break;
      end;
    { The new entries' claims: a carried proof must still name exactly the
      selected records, versions, and archives. }
    Carry := HasOld and SameStringArrays(Records, OldRecords)
      and VerifyCommittedRegistryProof(AArchivesRoot, '', OldTable,
        Session.Trust, RegistryClaimsFor(AResolved, Identity), Verified,
        Selection, Reason);
    if Carry then
    begin
      Table := OldTable;
      AddCommitted(Table.Checkpoint);
      AddCommitted(Table.Signature);
      for k := 0 to High(Table.Rotations) do AddCommitted(Table.Rotations[k]);
      AddCommitted(Table.Snapshot);
      for k := 0 to High(Records) do AddCommitted(Records[k]);
    end
    else
    begin
      if not Session.Acquired then
        raise EFetchError.CreateFmt(
          'registry %s: the selection for %s changed, but no contact could '
          + 'be verified to prove it:%s', [Session.Alias, Identity,
          Session.Failures]);
      Checkpoint := InspectRegistryCheckpoint(Session.Verified.Proof.Checkpoint);
      Table := Default(TLWPTRegistryLockTable);
      Table.Identity := Identity;
      Table.TrustKeyId := Session.Declaration.KeyId;
      Table.KeyId := Checkpoint.KeyId;
      Table.Sequence := Checkpoint.Sequence;
      Table.Snapshot := Checkpoint.Snapshot;
      Table.Checkpoint := SHA256BytesPrefixed(Session.Verified.Proof.Checkpoint);
      Table.Signature := SHA256BytesPrefixed(Session.Verified.Proof.Signature);
      Table.PublishedAt := Checkpoint.PublishedAt;
      Table.ExpiresAt := Checkpoint.ExpiresAt;
      Table.Rotations := RegistryRotationHashes(Session.ProofRotations);
      AddRegistryProofDocument(ADocuments, Session.Verified.Proof.Checkpoint);
      AddRegistryProofDocument(ADocuments, Session.Verified.Proof.Signature);
      for k := 0 to High(Session.ProofRotations) do
      begin
        AddRegistryProofDocument(ADocuments, Session.ProofRotations[k].Document);
        AddRegistryProofDocument(ADocuments, Session.ProofRotations[k].OldSignature);
        AddRegistryProofDocument(ADocuments, Session.ProofRotations[k].NewSignature);
      end;
      AddVerified('snapshots/sha256/' + RegistryDigestHex(Table.Snapshot) + '.toml');
      for k := 0 to High(Records) do
        AddVerified('records/sha256/' + RegistryDigestHex(Records[k]) + '.toml');
      if HasOld then Table.Accepted := OldTable.Accepted;
    end;
    { AMerged is the maximum of the old lock, per-user state, and this
      install's acquisition; it is written only when the lock changes. }
    UserState := Default(TLWPTRegistryConsumerState);
    LoadRegistryConsumerState(Identity, Session.Declaration.KeyId, UserState);
    Merged := MergeRegistryAcceptedStates(UserState, Session.Accepted);
    if HasOld then Merged := MergeRegistryAcceptedStates(OldTable.Accepted, Merged);
    LiftAcceptedToProof(Merged, Table);
    if not HasOld or (Table.Accepted.State.Sequence = 0) then
      Table.Accepted := Merged;
    n := Length(ATables);
    SetLength(ATables, n + 1);
    ATables[n] := Table;
    SetLength(AMerged, n + 1);
    AMerged[n] := Merged;
  end;
end;

{ --offline: exactly the proof documents the unchanged lock references, read
  from the committed proofs or, when one is absent, the per-user document
  store, and verified from the manifest pin again before publication. }
function LockedRegistryProofDocuments(ALocked: TLockedRegistry;
  AConsumer: TLWPTRegistryConsumer; const ALock: TResolvedArray;
  const AArchivesRoot, AStateRoot: string): TRegistryProofDocumentArray;
var
  k, n: Integer;
  Table: TLWPTRegistryLockTable;
  Claims: TLWPTRegistryLockedRecordArray;
  Verified: TLWPTVerifiedRegistrySelection;
  Selection: TLWPTRegistryLockedSelection;
  Reason: string;
begin
  Result := nil;
  for k := 0 to High(AConsumer.LockTables) do
  begin
    Table := AConsumer.LockTables[k];
    Claims := RegistryClaimsFor(ALock, Table.Identity);
    if Length(Claims) = 0 then Continue;
    if not VerifyCommittedRegistryProof(AArchivesRoot, AStateRoot, Table,
         ALocked.TrustFor(Table.Identity, Claims[0].Name), Claims, Verified,
         Selection, Reason) then
      raise EVerifyError.CreateFmt(
        '%s committed selection proof for %s does not verify from the '
        + 'manifest pin: %s. Run `%s install` online to prove it again.',
        [ALocked.Mode, Table.Identity, Reason, PROGRAM_NAME]);
    AddRegistryProofDocument(Result, Selection.Checkpoint);
    AddRegistryProofDocument(Result, Selection.Signature);
    for n := 0 to High(Selection.Rotations) do
    begin
      AddRegistryProofDocument(Result, Selection.Rotations[n].Document);
      AddRegistryProofDocument(Result, Selection.Rotations[n].OldSignature);
      AddRegistryProofDocument(Result, Selection.Rotations[n].NewSignature);
    end;
    AddRegistryProofDocument(Result, Selection.Snapshot);
    for n := 0 to High(Selection.Records) do
      AddRegistryProofDocument(Result, Selection.Records[n]);
  end;
end;

{ The v3-to-v4 upgrade (ADR-0052): every origin's table and selection proof
  are carried forward byte for byte; because the lock changes, each records
  the merged accepted state of the v3 lock and per-user state (ADR-0051
  decision 11). No contact is consulted. }
function UpgradedRegistryLockTables(AConsumer: TLWPTRegistryConsumer;
  ALocked: TLockedRegistry;
  const ALock: TResolvedArray): TLWPTRegistryLockTableArray;
var
  k, n: Integer;
  Table: TLWPTRegistryLockTable;
  Claims: TLWPTRegistryLockedRecordArray;
  Trust: TLWPTRegistryTrust;
  UserState, Merged: TLWPTRegistryConsumerState;
begin
  Result := nil;
  for k := 0 to High(AConsumer.LockTables) do
  begin
    Table := AConsumer.LockTables[k];
    Claims := RegistryClaimsFor(ALock, Table.Identity);
    if Length(Claims) = 0 then Continue;
    Trust := ALocked.TrustFor(Table.Identity, Claims[0].Name);
    UserState := Default(TLWPTRegistryConsumerState);
    LoadRegistryConsumerState(Table.Identity, Trust.KeyId, UserState);
    Merged := MergeRegistryAcceptedStates(Table.Accepted, UserState);
    LiftAcceptedToProof(Merged, Table);
    Table.Accepted := Merged;
    n := Length(Result);
    SetLength(Result, n + 1);
    Result[n] := Table;
  end;
end;

type
  { A TOML key path as its components: never joined, so no key can alias a
    path however its characters are escaped. }
  TLockKeyPath = array of string;
  TLockPermittedKey = record
    Path: TLockKeyPath;
    Expected: string;   { the TOML value text the key must hold }
  end;
  TLockPermittedKeys = array of TLockPermittedKey;

function LockKeyPath(const AComponents: array of string): TLockKeyPath;
var i: Integer;
begin
  SetLength(Result, Length(AComponents));
  for i := 0 to High(AComponents) do Result[i] := AComponents[i];
end;

function SameLockKeyPath(const ALeft, ARight: TLockKeyPath): Boolean;
var i: Integer;
begin
  Result := Length(ALeft) = Length(ARight);
  if not Result then Exit;
  for i := 0 to High(ALeft) do
    if ALeft[i] <> ARight[i] then Exit(False);
end;

function IsPermittedLockPath(const APath: TLockKeyPath;
  const APermitted: TLockPermittedKeys): Boolean;
var i: Integer;
begin
  for i := 0 to High(APermitted) do
    if SameLockKeyPath(APath, APermitted[i].Path) then Exit(True);
  Result := False;
end;

{ Length-prefixed, so no component or scalar text can be read as a
  boundary. }
function LockReprField(const AText: string): string;
begin
  Result := IntToStr(Length(AText)) + ':' + AText;
end;

{ A canonical, order-independent rendering of a TOML value: table keys are
  sorted, and a scalar is its kind and text. Keys at a permitted path are
  left out. }
function LockValueRepr(ANode: TTOMLNode; const APath: TLockKeyPath;
  const ASkip: TLockPermittedKeys): string;
var
  Keys: TStringList;
  Pair: TTOMLNodeMap.TKeyValuePair;
  Child: TTOMLNode;
  i: Integer;
  ChildPath: TLockKeyPath;
begin
  if ANode = nil then Exit('n');
  case ANode.Kind of
    tnkScalar:
      Result := 's' + IntToStr(Ord(ANode.ScalarKind))
        + LockReprField(ANode.ScalarText);
    tnkArray, tnkArrayOfTables:
      begin
        Result := 'a' + IntToStr(ANode.Items.Count) + '[';
        for i := 0 to ANode.Items.Count - 1 do
          Result := Result + LockReprField(LockValueRepr(ANode.Items[i],
            nil, nil));
        Result := Result + ']';
      end;
  else
    begin
      Keys := TStringList.Create;
      try
        Keys.CaseSensitive := True;
        Keys.Sorted := True;
        for Pair in ANode.Children do Keys.Add(Pair.Key);
        Result := 't{';
        for i := 0 to Keys.Count - 1 do
        begin
          ChildPath := Copy(APath);
          SetLength(ChildPath, Length(ChildPath) + 1);
          ChildPath[High(ChildPath)] := Keys[i];
          if IsPermittedLockPath(ChildPath, ASkip) then Continue;
          ANode.Children.TryGetValue(Keys[i], Child);
          Result := Result + LockReprField(Keys[i])
            + LockReprField(LockValueRepr(Child, ChildPath, ASkip));
        end;
        Result := Result + '}';
      finally
        Keys.Free;
      end;
    end;
  end;
end;

function LockNodeAt(ARoot: TTOMLNode; const APath: TLockKeyPath): TTOMLNode;
var i: Integer;
begin
  Result := ARoot;
  for i := 0 to High(APath) do
    if (Result = nil) or (Result.Kind <> tnkTable)
       or not Result.Children.TryGetValue(APath[i], Result) then
      Exit(nil);
end;

function LockKeyPathText(const APath: TLockKeyPath): string;
var i: Integer;
begin
  Result := '';
  for i := 0 to High(APath) do
  begin
    if i > 0 then Result := Result + '.';
    Result := Result + APath[i];
  end;
end;

procedure RaiseUnsafeLockEdit(const AReason: string);
begin
  raise ELockfileError.Create(SchemaUpgradePrefix + 'it cannot be edited '
    + 'safely: ' + AReason + '. Only the form ' + PROGRAM_NAME + ' writes is '
    + 'upgraded; restore the machine-written `' + LWPT.Core.LOCKFILE + '`, '
    + 'for example from version control, and run `' + PROGRAM_NAME
    + ' repair` again.' + SCHEMA_UPGRADE_ALTERNATIVE);
end;

function ParseLockText(const AText, ALabel: string): TTOMLNode;
var Parser: TTOMLParser;
begin
  Parser := TTOMLParser.Create;
  try
    try
      Result := Parser.ParseDocument(AText);
    except
      on E: ETOMLParseError do
        RaiseUnsafeLockEdit('the ' + ALabel + ' cannot be parsed ('
          + E.Message + ')');
    end;
  finally
    Parser.Free;
  end;
end;

function IsLockBareKey(const AText: string): Boolean;
var i: Integer;
begin
  Result := AText <> '';
  for i := 1 to Length(AText) do
    if not (AText[i] in ['A'..'Z', 'a'..'z', '0'..'9', '_', '-']) then
      Exit(False);
end;

{ One component of a table header as the writer emits it: a bare key, or a
  basic string without escapes, double quotes, or control characters. An
  apostrophe is literal there, and registry URL paths may hold one. }
function IsLockHeaderComponent(const AText: string): Boolean;
var i: Integer; Inner: string;
begin
  if IsLockBareKey(AText) then Exit(True);
  Result := (Length(AText) >= 3) and (AText[1] = '"')
    and (AText[Length(AText)] = '"');
  if not Result then Exit;
  Inner := Copy(AText, 2, Length(AText) - 2);
  for i := 1 to Length(Inner) do
    if (Inner[i] in ['"', '\']) or (Ord(Inner[i]) < $20)
       or (Ord(Inner[i]) = $7F) then
      Exit(False);
end;

{ The header of a line in the writer's form without any trailing comment,
  or '' when the line is not a well-formed single table header. The
  closing bracket is found outside quotes, so a quoted component may hold
  any character the writer leaves unescaped. }
function LockHeaderOf(const ATrimmed: string): string;
var Body, Component, Rest: string; i, Close, Start: Integer; Quoted: Boolean;
begin
  Result := '';
  if (Copy(ATrimmed, 1, 1) <> '[') or (Copy(ATrimmed, 1, 2) = '[[') then Exit;
  Close := 0;
  Quoted := False;
  for i := 2 to Length(ATrimmed) do
    if ATrimmed[i] = '"' then Quoted := not Quoted
    else if (ATrimmed[i] = ']') and not Quoted then
    begin
      Close := i;
      Break;
    end;
  if Close = 0 then Exit;
  Rest := Trim(Copy(ATrimmed, Close + 1, MaxInt));
  if (Rest <> '') and (Copy(Rest, 1, 1) <> '#') then Exit;
  Body := Copy(ATrimmed, 2, Close - 2);
  Start := 1;
  Quoted := False;
  for i := 1 to Length(Body) + 1 do
  begin
    if (i <= Length(Body)) and (Body[i] = '"') then Quoted := not Quoted;
    if (i > Length(Body)) or ((Body[i] = '.') and not Quoted) then
    begin
      Component := Copy(Body, Start, i - Start);
      if not IsLockHeaderComponent(Component) then Exit;
      Start := i + 1;
    end;
  end;
  Result := '[' + Body + ']';
end;

{ The problem with one single-line value as the writer emits it, or '':
  strings are read lexically, so a triple quote inside a basic or literal
  string is ordinary text. A value that opens a multiline string, holds an
  inline table, or leaves a string or an array open at the end of its line
  is refused; the structural check parses everything else. }
function LockValueProblem(const AValue: string): string;
var
  i, Depth: Integer;
  Token: string;
  ValueEnded: Boolean;
begin
  Result := '';
  if AValue = '' then Exit('has no value');
  Depth := 0;
  ValueEnded := False;
  i := 1;
  while i <= Length(AValue) do
  begin
    Token := Copy(AValue, i, 3);
    if (Token = '"""') or (Token = '''''''') then
      Exit('contains a multiline string');
    case AValue[i] of
      '#':
        Break;
      '{':
        Exit('holds an inline table');
      '"':
        begin
          Inc(i);
          while (i <= Length(AValue)) and (AValue[i] <> '"') do
          begin
            if AValue[i] = '\' then Inc(i);
            Inc(i);
          end;
          if i > Length(AValue) then Exit('leaves a string open');
        end;
      '''':
        begin
          Inc(i);
          while (i <= Length(AValue)) and (AValue[i] <> '''') do Inc(i);
          if i > Length(AValue) then Exit('leaves a string open');
        end;
      '[':
        Inc(Depth);
      ']':
        Dec(Depth);
    end;
    if (Depth = 0) and not (AValue[i] in [' ', #9]) then ValueEnded := True;
    Inc(i);
  end;
  if Depth <> 0 then Exit('leaves an array open');
  if not ValueEnded then Exit('has no value');
end;

{ Refuses every form the lock writer never emits (ADR-0052 section 5): the
  upgrade edits machine-written documents only. Every line must be blank, a
  comment, a single table header in the writer's form, or `bare-key =
  value` with a single-line value that is not a multiline string or an
  inline table. }
procedure RequireMachineWrittenLockForm(const AText: string);
var
  Lines: TStringList;
  i: Integer;
  Trimmed, Key, Value, Problem: string;
begin
  Lines := TStringList.Create;
  try
    Lines.Text := AText;
    for i := 0 to Lines.Count - 1 do
    begin
      Trimmed := Trim(Lines[i]);
      if (Trimmed = '') or (Copy(Trimmed, 1, 1) = '#') then Continue;
      if Copy(Trimmed, 1, 1) = '[' then
      begin
        if LockHeaderOf(Trimmed) = '' then
          RaiseUnsafeLockEdit(Format('line %d is not a table header %s '
            + 'writes', [i + 1, PROGRAM_NAME]));
        Continue;
      end;
      if Pos('=', Trimmed) = 0 then
        RaiseUnsafeLockEdit(Format('line %d is neither a key nor a table '
          + 'header', [i + 1]));
      Key := Trim(Copy(Trimmed, 1, Pos('=', Trimmed) - 1));
      Value := Trim(Copy(Trimmed, Pos('=', Trimmed) + 1, MaxInt));
      if not IsLockBareKey(Key) then
        RaiseUnsafeLockEdit(Format('line %d has the key %s, which is not a '
          + 'bare key %s writes', [i + 1, Key, PROGRAM_NAME]));
      Problem := LockValueProblem(Value);
      if Problem <> '' then
        RaiseUnsafeLockEdit(Format('line %d %s, which %s never writes',
          [i + 1, Problem, PROGRAM_NAME]));
    end;
  finally
    Lines.Free;
  end;
end;

{ The fail-closed guarantee of the in-place edit (ADR-0052 section 5, step
  4): the original and the edited document must be structurally identical
  except for the permitted keys, compared by key components, and each
  permitted key must hold exactly its expected value. }
procedure RequireOnlyPermittedLockChanges(const AOriginal, AEdited: string;
  const APermitted: TLockPermittedKeys);
var
  OldRoot, NewRoot, ExpectedRoot: TTOMLNode;
  i: Integer;
  Difference: string;
begin
  Difference := '';
  OldRoot := nil;
  NewRoot := nil;
  try
    OldRoot := ParseLockText(AOriginal, 'schema-v3 lockfile');
    NewRoot := ParseLockText(AEdited, 'edited lockfile');
    if LockValueRepr(OldRoot, nil, APermitted)
       <> LockValueRepr(NewRoot, nil, APermitted) then
      Difference := 'a key other than version, computedHash, or registry '
        + 'accepted state would change';
    for i := 0 to High(APermitted) do
    begin
      if Difference <> '' then Break;
      ExpectedRoot := ParseLockText('v = ' + APermitted[i].Expected,
        'expected value');
      try
        if LockValueRepr(LockNodeAt(NewRoot, APermitted[i].Path), nil, nil)
           <> LockValueRepr(TomlGet(ExpectedRoot, 'v'), nil, nil) then
          Difference := LockKeyPathText(APermitted[i].Path)
            + ' would not hold its upgraded value';
      finally
        ExpectedRoot.Free;
      end;
    end;
  finally
    NewRoot.Free;
    OldRoot.Free;
  end;
  if Difference <> '' then RaiseUnsafeLockEdit(Difference);
end;

{ Writes the v4 lock of the v3-to-v4 upgrade by editing the v3 document
  rather than rendering a new one (ADR-0052 section 5, step 4): only the
  `version` line, every entry's `computedHash`, and the accepted-state lines
  of an origin whose merged accepted state moved (decision 11) change. Every
  other line keeps its bytes and line ending. The document must be in the
  form the writer emits (RequireMachineWrittenLockForm), and the edit is
  verified structurally before it is written. }
procedure WriteUpgradedLock(const APath, ATmpRoot: string;
  const AResolved: TResolvedArray;
  const AOldTables, ANewTables: TLWPTRegistryLockTableArray);
type
  TLockLine = record
    Content, Ending: string;
  end;
var
  Source: string;
  Lines: array of TLockLine;
  Output: array of TLockLine;
  Ending, Header, Trimmed, Key, Written: string;
  i, k, Start, SectionLast, EntryIndex, TableIndex: Integer;
  VersionSeen: Boolean;
  HashWritten: array of Boolean;
  Accepted: TStringList;
  AcceptedWritten: array of Boolean;
  Reloaded: TResolvedArray;
  Permitted: TLockPermittedKeys;

  function AcceptedChanged(ATable: Integer): Boolean;
  var Old: TLWPTRegistryLockTable; j: Integer;
  begin
    Old := Default(TLWPTRegistryLockTable);
    for j := 0 to High(AOldTables) do
      if AOldTables[j].Identity = ANewTables[ATable].Identity then
        Old := AOldTables[j];
    Result := not RegistryAcceptedStatesEqual(Old.Accepted,
      ANewTables[ATable].Accepted);
    if not Result then
    begin
      Result := Length(Old.Accepted.Rotations)
        <> Length(ANewTables[ATable].Accepted.Rotations);
      if not Result then
        for j := 0 to High(Old.Accepted.Rotations) do
          if Old.Accepted.Rotations[j]
             <> ANewTables[ATable].Accepted.Rotations[j] then
            Exit(True);
    end;
  end;

  procedure Emit(const AContent, AEnding: string);
  begin
    SetLength(Output, Length(Output) + 1);
    Output[High(Output)].Content := AContent;
    Output[High(Output)].Ending := AEnding;
  end;

  { Inserts a missing line after the section's last non-blank line. }
  procedure InsertInSection(const AContent: string);
  var j, At: Integer; LineEnding: string;
  begin
    At := SectionLast + 1;
    LineEnding := Ending;
    { After an unterminated last line, the new line becomes the last one. }
    if (At > 0) and (Output[At - 1].Ending = '') then
    begin
      Output[At - 1].Ending := Ending;
      LineEnding := '';
    end;
    SetLength(Output, Length(Output) + 1);
    for j := High(Output) downto At + 1 do Output[j] := Output[j - 1];
    Output[At].Content := AContent;
    Output[At].Ending := LineEnding;
    SectionLast := At;
  end;

  function EntryOf(const AHeader: string): Integer;
  var j: Integer;
  begin
    for j := 0 to High(AResolved) do
      if AHeader = '[package.' + AResolved[j].Name + ']' then Exit(j);
    Result := -1;
  end;

  function TableOf(const AHeader: string): Integer;
  var j: Integer;
  begin
    for j := 0 to High(ANewTables) do
      if AHeader = '[registry."' + TomlEscape(ANewTables[j].Identity)
           + '"]' then
        Exit(j);
    Result := -1;
  end;

  procedure CloseSection;
  var j: Integer;
  begin
    if (EntryIndex >= 0) and not HashWritten[EntryIndex] then
    begin
      InsertInSection('computedHash = "' + AResolved[EntryIndex].Hash + '"');
      HashWritten[EntryIndex] := True;
    end;
    if TableIndex >= 0 then
      for j := 0 to Accepted.Count - 1 do
        if not AcceptedWritten[j] then
          InsertInSection(Accepted[j]);
  end;

  procedure OpenSection(const AHeader: string);
  var j: Integer;
  begin
    Header := AHeader;
    EntryIndex := EntryOf(AHeader);
    TableIndex := TableOf(AHeader);
    Accepted.Clear;
    if (TableIndex >= 0) and AcceptedChanged(TableIndex) then
      RenderRegistryAcceptedState(ANewTables[TableIndex].Accepted, Accepted)
    else
      TableIndex := -1;
    SetLength(AcceptedWritten, Accepted.Count);
    for j := 0 to High(AcceptedWritten) do AcceptedWritten[j] := False;
  end;

  procedure Permit(const APathComponents: array of string;
    const AExpected: string);
  begin
    SetLength(Permitted, Length(Permitted) + 1);
    Permitted[High(Permitted)].Path := LockKeyPath(APathComponents);
    Permitted[High(Permitted)].Expected := AExpected;
  end;

begin
  for i := 0 to High(AResolved) do
    if not IsTreeDigest(AResolved[i].Hash) then
      raise ELockfileError.CreateFmt(
        'refusing to write %s: "%s" has no %s tree digest (computedHash "%s")',
        [LWPT.Core.LOCKFILE, AResolved[i].Name, TREE_DIGEST_ALGORITHM,
         AResolved[i].Hash]);
  Source := ReadFileText(APath);
  RequireMachineWrittenLockForm(Source);
  { Split into lines, keeping each line's own terminator. }
  Lines := nil;
  Start := 1;
  i := 1;
  while i <= Length(Source) do
  begin
    if Source[i] = #10 then
    begin
      SetLength(Lines, Length(Lines) + 1);
      if (i > Start) and (Source[i - 1] = #13) then
      begin
        Lines[High(Lines)].Content := Copy(Source, Start, i - 1 - Start);
        Lines[High(Lines)].Ending := #13#10;
      end
      else
      begin
        Lines[High(Lines)].Content := Copy(Source, Start, i - Start);
        Lines[High(Lines)].Ending := #10;
      end;
      Start := i + 1;
    end;
    Inc(i);
  end;
  if Start <= Length(Source) then
  begin
    SetLength(Lines, Length(Lines) + 1);
    Lines[High(Lines)].Content := Copy(Source, Start, MaxInt);
    Lines[High(Lines)].Ending := '';
  end;
  Ending := #10;
  for i := 0 to High(Lines) do
    if Lines[i].Ending <> '' then
    begin
      Ending := Lines[i].Ending;
      Break;
    end;

  SetLength(HashWritten, Length(AResolved));
  for i := 0 to High(HashWritten) do HashWritten[i] := False;
  Accepted := TStringList.Create;
  try
    Output := nil;
    VersionSeen := False;
    Header := '';
    EntryIndex := -1;
    TableIndex := -1;
    SectionLast := -1;
    for i := 0 to High(Lines) do
    begin
      Trimmed := Trim(Lines[i].Content);
      { RequireMachineWrittenLockForm admitted only single-line values, so
        a line opening with '[' is a header. }
      if Copy(Trimmed, 1, 1) = '[' then
      begin
        CloseSection;
        OpenSection(LockHeaderOf(Trimmed));
        Emit(Lines[i].Content, Lines[i].Ending);
        SectionLast := High(Output);
        Continue;
      end;
      Written := Lines[i].Content;
      if (Trimmed <> '') and (Copy(Trimmed, 1, 1) <> '#') then
      begin
        Key := Trim(Copy(Trimmed, 1, Pos('=', Trimmed) - 1));
        if (Header = '') and (Key = 'version') then
        begin
          if StringReplace(Trimmed, ' ', '', [rfReplaceAll])
             <> 'version=' + IntToStr(LOCKFILE_SCHEMA_V3) then
            RaiseUnsafeLockEdit('its version line is not `version = 3`');
          Written := 'version = ' + IntToStr(LOCKFILE_SCHEMA_VERSION);
          VersionSeen := True;
        end
        else if (EntryIndex >= 0) and (Key = 'computedHash') then
        begin
          Written := 'computedHash = "' + AResolved[EntryIndex].Hash + '"';
          HashWritten[EntryIndex] := True;
        end
        else if TableIndex >= 0 then
          for k := 0 to Accepted.Count - 1 do
            if Copy(Accepted[k], 1, Length(Key) + 3) = Key + ' = ' then
            begin
              Written := Accepted[k];
              AcceptedWritten[k] := True;
              Break;
            end;
      end;
      Emit(Written, Lines[i].Ending);
      if Trimmed <> '' then SectionLast := High(Output);
    end;
    CloseSection;
  finally
    Accepted.Free;
  end;
  if not VersionSeen then
    RaiseUnsafeLockEdit('it has no top-level `version = 3` line');
  for i := 0 to High(AResolved) do
    if not HashWritten[i] then
      RaiseUnsafeLockEdit('it has no [package.' + AResolved[i].Name
        + '] table to carry the new digest');

  Written := '';
  for i := 0 to High(Output) do
    Written := Written + Output[i].Content + Output[i].Ending;

  { Fail closed: the edit may change nothing but the permitted keys, and
    each must hold exactly its upgraded value. }
  Permitted := nil;
  Permit(['version'], IntToStr(LOCKFILE_SCHEMA_VERSION));
  for i := 0 to High(AResolved) do
    Permit(['package', AResolved[i].Name, 'computedHash'],
      '"' + AResolved[i].Hash + '"');
  Accepted := TStringList.Create;
  try
    for TableIndex := 0 to High(ANewTables) do
    begin
      if not AcceptedChanged(TableIndex) then Continue;
      Accepted.Clear;
      RenderRegistryAcceptedState(ANewTables[TableIndex].Accepted, Accepted);
      for k := 0 to Accepted.Count - 1 do
        Permit(['registry', ANewTables[TableIndex].Identity,
          Copy(Accepted[k], 1, Pos(' = ', Accepted[k]) - 1)],
          Copy(Accepted[k], Pos(' = ', Accepted[k]) + 3, MaxInt));
    end;
  finally
    Accepted.Free;
  end;
  RequireOnlyPermittedLockChanges(Source, Written, Permitted);
  AtomicWriteBytes(APath, ATmpRoot, BytesOf(Written));

  { The written document must load as v4 with exactly these digests. }
  Reloaded := LoadLockfile(APath);
  for i := 0 to High(AResolved) do
  begin
    k := -1;
    for EntryIndex := 0 to High(Reloaded) do
      if SameText(Reloaded[EntryIndex].Name, AResolved[i].Name) then
        k := EntryIndex;
    if (k < 0) or (Reloaded[k].Hash <> AResolved[i].Hash) then
      raise ELockfileError.CreateFmt(
        'internal: the upgraded %s does not record the re-derived digest of '
        + '"%s"', [LWPT.Core.LOCKFILE, AResolved[i].Name]);
  end;
end;

{ The upgrade's proof anchors, checked before anything is staged: every
  document a v3 lock table references must be committed under its hash or,
  when absent, available from the per-user document store. A missing or
  corrupt one fails with the migration message naming its hash path. }
procedure RequireUpgradeProofDocuments(AConsumer: TLWPTRegistryConsumer;
  const ALock: TResolvedArray; const AArchivesRoot, AProjectRoot: string);
var
  k, n: Integer;
  Table: TLWPTRegistryLockTable;
  Claims: TLWPTRegistryLockedRecordArray;
  Records: TStringArray;
begin
  for k := 0 to High(AConsumer.LockTables) do
  begin
    Table := AConsumer.LockTables[k];
    Claims := RegistryClaimsFor(ALock, Table.Identity);
    if Length(Claims) = 0 then Continue;
    SetLength(Records, Length(Claims));
    for n := 0 to High(Claims) do Records[n] := Claims[n].RecordHash;
    { The bounded loader checks the rotation count and repeats before any
      read, and every size before allocation, exactly as --frozen and
      --offline do. }
    try
      LoadLockedRegistrySelection(AArchivesRoot, RegistryStateRoot, Table,
        Records, DefaultRegistryVerificationLimits);
    except
      on E: ELWPTRegistryDocumentError do
        raise ELockfileError.Create(SchemaUpgradeProofMessage(Claims[0].Name,
          ProjectDisplayPath(AProjectRoot, E.DocumentPath)));
      on E: ELWPTRegistryError do
        raise ELockfileError.Create(SchemaUpgradePrefix
          + 'the committed selection proof of ' + Table.Identity + ' for "'
          + Claims[0].Name + '" cannot be loaded within the verification '
          + 'limits (' + E.Message + '). Restore the committed proof '
          + 'documents and the lock table, for example from version control, '
          + 'and run `' + PROGRAM_NAME + ' repair` again.'
          + SCHEMA_UPGRADE_ALTERNATIVE);
    end;
  end;
end;

{ True when ARoot holds exactly ADocuments, each under its own hash. }
function RegistryProofsCurrent(const ARoot: string;
  const ADocuments: TRegistryProofDocumentArray): Boolean;
var
  Entries: TLWPTDirectoryEntries;
  Count, i, k: Integer;
  Known: Boolean;
begin
  if not LongPathDirectoryExists(ARoot) then Exit(Length(ADocuments) = 0);
  Count := 0;
  Entries := ListDirectoryEntries(ARoot + '/sha256', '*', faAnyFile);
  for i := 0 to High(Entries) do
  begin
    Known := False;
    for k := 0 to High(ADocuments) do
      if RegistryDigestHex(ADocuments[k].Hash) + '.toml' = Entries[i].Name then
      begin
        Known := True;
        Break;
      end;
    if not Known then Exit(False);
    if SHA256File(ARoot + '/sha256/' + Entries[i].Name)
       <> Copy(Entries[i].Name, 1, 64) then Exit(False);
    Inc(Count);
  end;
  Result := Count = Length(ADocuments);
end;

{ Stages exactly the referenced proof set and publishes it in place of the
  committed directory, retaining the old one for rollback. Unreferenced
  documents leave with the old directory. }
procedure PublishRegistryProofs(const AArchivesRoot, ATmpRoot,
  ARollbackRoot: string; const ADocuments: TRegistryProofDocumentArray;
  out ABackup, APublishedPath: string);
var Root, Staged, Backup: string; k: Integer;
begin
  ABackup := '';
  APublishedPath := '';
  Root := IncludeTrailingPathDelimiter(AArchivesRoot) + REGISTRY_PROOFS_DIR;
  if RegistryProofsCurrent(Root, ADocuments) then Exit;
  { The retained copy nests sha256/<64 hex>.toml below the journaled
    transaction root. Its hint stays short, but a deep project can still
    pass the legacy Windows MAX_PATH here; the Core helpers address every
    such path by its extended-length spelling (#347). The outputs are set
    only once the copy is validated: a failed retention has nothing to
    restore. }
  Backup := '';
  if not AtomicRetainPath(Root, ARollbackRoot, 'p', Backup) then
    raise EExtractError.Create('failed to retain registry proof rollback copy');
  ABackup := Backup;
  APublishedPath := Root;
  {$IFDEF INSTALL_TESTING}
  { Leaves the retained proof copy on disk for crash-recovery tests. }
  if TestSeamValue('HALT_AFTER_PROOF_RETAIN') = '1' then
    TerminateAbruptlyForTesting(89);
  {$ENDIF}
  if Length(ADocuments) = 0 then
  begin
    if not AtomicRemovePath(Root) then
      raise EExtractError.Create('failed to remove unreferenced registry proofs');
    Exit;
  end;
  Staged := MakeTmpPath(ATmpRoot, 'p');
  LongPathForceDirectories(Staged + '/sha256');
  for k := 0 to High(ADocuments) do
    AtomicWriteBytes(Staged + '/sha256/' + RegistryDigestHex(ADocuments[k].Hash)
      + '.toml', ATmpRoot, ADocuments[k].Bytes);
  if not AtomicMoveDir(Staged, Root) then
    raise EExtractError.Create('failed to publish registry proof documents');
end;

{ A declaration without identity keeps the identity its contacts advertised
  when it was locked. The binding is recovered from the lock entries of every
  registry dependency the root or a workspace member declares through that
  alias; failing that, from the only unclaimed lock table pinned to its key.
  A binding that cannot be decided is marked ambiguous: acquiring it fails
  rather than treating an advertisement as first discovery (decision 2). }
procedure AssignLockedRegistryIdentities(AConsumer: TLWPTRegistryConsumer;
  const AProjectRoot: string; const AMan: TManifest; const AOldLock: TResolvedArray);
var
  Deps: array of TDependency;
  Bound: array of TStringList;
  Claimed: TStringList;
  DeclarationIndex, DepIndex, LockIndex, WorkspaceIndex, Matches: Integer;
  Selected: TDependency;
  Member: TWorkspace;
  Declaration: TLWPTRegistryDeclaration;
  Alias, Candidate: string;

  procedure AddDeps(const AFrom: array of TDependency);
  var k: Integer;
  begin
    for k := 0 to High(AFrom) do
      if AFrom[k].SrcKind = skRegistry then
      begin
        SetLength(Deps, Length(Deps) + 1);
        Deps[High(Deps)] := AFrom[k];
      end;
  end;

  function Names(AList: TStringList): string;
  var k: Integer;
  begin
    Result := '';
    for k := 0 to AList.Count - 1 do
    begin
      if Result <> '' then Result := Result + ', ';
      Result := Result + AList[k];
    end;
  end;

begin
  Deps := nil;
  AddDeps(AMan.Deps);
  for WorkspaceIndex := 0 to High(AMan.Deps) do
    if AMan.Deps[WorkspaceIndex].SrcKind in [skLocal, skWorkspace] then
    begin
      NormalizeWorkspaceDependency(AMan.Deps[WorkspaceIndex], AMan.Name,
        AMan.Workspaces, Selected);
      if MatchWorkspaceSource(AMan.Workspaces, AProjectRoot, Selected, Member) then
        AddDeps(Member.Deps);
    end;
  SetLength(Bound, Length(AMan.Registries));
  Claimed := TStringList.Create;
  try
    Claimed.Sorted := True;
    Claimed.Duplicates := dupIgnore;
    Claimed.CaseSensitive := True;
    for DeclarationIndex := 0 to High(AMan.Registries) do
    begin
      Bound[DeclarationIndex] := TStringList.Create;
      Bound[DeclarationIndex].Sorted := True;
      Bound[DeclarationIndex].Duplicates := dupIgnore;
      Bound[DeclarationIndex].CaseSensitive := True;
      if AMan.Registries[DeclarationIndex].Identity <> '' then
        Claimed.Add(AMan.Registries[DeclarationIndex].Identity);
    end;
    for DepIndex := 0 to High(Deps) do
    begin
      try
        Alias := RegistryAliasFor(AMan, Deps[DepIndex]);
      except
        on E: EManifestError do Continue;
      end;
      for DeclarationIndex := 0 to High(AMan.Registries) do
        if AMan.Registries[DeclarationIndex].Alias = Alias then
          for LockIndex := 0 to High(AOldLock) do
            if SameText(AOldLock[LockIndex].Name, Deps[DepIndex].Name)
               and (AOldLock[LockIndex].SrcKind = skRegistry)
               and (AOldLock[LockIndex].RegistryOrigin <> '') then
            begin
              Bound[DeclarationIndex].Add(AOldLock[LockIndex].RegistryOrigin);
              Claimed.Add(AOldLock[LockIndex].RegistryOrigin);
            end;
    end;
    for DeclarationIndex := 0 to High(AMan.Registries) do
    begin
      Declaration := AMan.Registries[DeclarationIndex];
      if Declaration.Identity <> '' then Continue;
      if Bound[DeclarationIndex].Count > 1 then
      begin
        AConsumer.SessionForAlias(Declaration.Alias).MarkAmbiguous(Format(
          '%s records several origins (%s) for [registries.%s], which '
          + 'declares no identity. Declare identity = "<origin>" in '
          + '[registries.%s]; an advertised identity is never chosen anew',
          [LWPT.Core.LOCKFILE, Names(Bound[DeclarationIndex]),
           Declaration.Alias, Declaration.Alias]));
        Continue;
      end;
      if Bound[DeclarationIndex].Count = 1 then
      begin
        AConsumer.SessionForAlias(Declaration.Alias).LockedIdentity :=
          Bound[DeclarationIndex][0];
        Continue;
      end;
      Matches := 0;
      Candidate := '';
      for LockIndex := 0 to High(AConsumer.LockTables) do
        if (AConsumer.LockTables[LockIndex].TrustKeyId = Declaration.KeyId)
           and (Claimed.IndexOf(AConsumer.LockTables[LockIndex].Identity) < 0) then
        begin
          Inc(Matches);
          Candidate := Candidate + ' ' + AConsumer.LockTables[LockIndex].Identity;
        end;
      if Matches = 1 then
        AConsumer.SessionForAlias(Declaration.Alias).LockedIdentity :=
          Trim(Candidate)
      else if Matches > 1 then
        AConsumer.SessionForAlias(Declaration.Alias).MarkAmbiguous(Format(
          '%s records several origins pinned to the key of [registries.%s] '
          + '(%s), and none is bound to it by a locked dependency. Declare '
          + 'identity = "<origin>" in [registries.%s]; an advertised '
          + 'identity is never chosen anew',
          [LWPT.Core.LOCKFILE, Declaration.Alias, Trim(Candidate),
           Declaration.Alias]));
    end;
  finally
    for DeclarationIndex := 0 to High(Bound) do Bound[DeclarationIndex].Free;
    Claimed.Free;
  end;
end;

{ The locked archives the v3-to-v4 upgrade could not re-derive a module
  from: those that neither the project (with the locked archiveHash) nor
  the per-user cache holds. Checked only once the upgrade has failed, so its
  message can name every file to restore. A lock key outside the package
  grammar was not written by LWPT and never becomes a path. An archive
  that cannot be read, or that is reached through a link (a linked archive
  or archives directory), counts as missing and is never read. }
function UpgradeMissingArchives(const AOldLock: TResolvedArray;
  const AArchivesRoot, AProjectRoot: string;
  AObjectStore: TLWPTImmutableObjectStore): TUpgradeMissingArchiveArray;
var
  i: Integer;
  ArchivePath, CachedPath: string;
  Present, RootLinked: Boolean;
begin
  Result := nil;
  RootLinked := IsDirSymlinkOrJunction(
    ExcludeTrailingPathDelimiter(AArchivesRoot));
  for i := 0 to High(AOldLock) do
  begin
    if not (AOldLock[i].SrcKind in [skGitHost, skURL, skRegistry]) then
      Continue;
    if (AOldLock[i].ArchiveHash = '')
       or not ValidPackageName(AOldLock[i].Name) then
      Continue;
    ArchivePath := ArchivePathForRef(AArchivesRoot, AOldLock[i].Name,
      AOldLock[i].SrcKind, AOldLock[i].Version);
    try
      Present := not RootLinked
        and not IsDirSymlinkOrJunction(ArchivePath)
        and LongPathFileExists(ArchivePath)
        and ('sha256:' + SHA256File(ArchivePath) = AOldLock[i].ArchiveHash);
    except
      on E: Exception do Present := False;
    end;
    if not Present and (AObjectStore <> nil) then
      try
        Present := AObjectStore.Lookup(AOldLock[i].ArchiveHash, CachedPath);
      except
        { An unreadable cache holds no copy the upgrade could use. }
        on E: Exception do Present := False;
      end;
    if Present then Continue;
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)].Name := AOldLock[i].Name;
    Result[High(Result)].Path := ProjectDisplayPath(AProjectRoot,
      ArchivePath);
  end;
end;

{ An agreement failure during the upgrade names the migration, not the
  online install an ordinary network-free install suggests: that install
  would refuse the remaining v3 lock (ADR-0052 section 5). }
function UpgradeDisagreementError(AError: EVerifyError;
  const AOldLock: TResolvedArray; const AArchivesRoot, AProjectRoot: string;
  AObjectStore: TLWPTImmutableObjectStore): ELockfileError;
var Fact: string;
begin
  if AError is ELockDisagreement then
    Fact := ELockDisagreement(AError).Fact
  else
    Fact := AError.Message;
  Result := ELockfileError.Create(SchemaUpgradeAgreementMessage(Fact,
    UpgradeMissingArchives(AOldLock, AArchivesRoot, AProjectRoot,
      AObjectStore)));
end;

{ Staging stops at the first missing archive; the message names every
  locked archive that is missing, so one restore covers them all. }
function UpgradeArchivesError(AError: EUpgradeArchiveMissing;
  const AOldLock: TResolvedArray; const AArchivesRoot, AProjectRoot: string;
  AObjectStore: TLWPTImmutableObjectStore): ELockfileError;
var Missing: TUpgradeMissingArchiveArray;
begin
  Missing := UpgradeMissingArchives(AOldLock, AArchivesRoot, AProjectRoot,
    AObjectStore);
  if Length(Missing) = 0 then
    Result := ELockfileError.Create(AError.Message)
  else
    Result := ELockfileError.Create(SchemaUpgradeArchivesMessage(Missing));
end;

function LoadMutationContext(const APath: string;
  out AMutation: TLWPTManifestMutation): TManifestContext;
var
  LockPath: string;
  Stream: TLWPTProtectedFileStream;
  Snapshot: TMemoryStream;
begin
  Result := LoadManifestContext(APath, AMutation.Content, AMutation.ManifestHash);
  { A remove or replacement may drop the very declaration which proves
    that a redirected temporary root contains authored files. }
  RequirePatchLayout(Result.ProjectRoot, Result.Manifest);
  LockPath := ResolveProjectPath(Result.ProjectRoot, LWPT.Core.LOCKFILE);
  AMutation.PatchFile := '';
  AMutation.PatchText := '';
  AMutation.PriorPatchHash := '';
  AMutation.EditedTreeHash := '';
  AMutation.Planned := True;
  AMutation.UpdateNames := nil;
  AMutation.Lock := nil;
  AMutation.LockHash := '';
  { Refuse an old lock before running hooks (ADR-0052). A planned update
    and its lock fingerprint must describe the same bytes. }
  if not LongPathFileExists(LockPath) then Exit;
  Snapshot := TMemoryStream.Create;
  try
    Stream := OpenProtectedFileStream(LockPath, fmOpenRead or fmShareDenyNone);
    try
      Snapshot.LoadFromStream(Stream);
    finally
      Stream.Free;
    end;
    AMutation.LockHash := SHA256Stream(Snapshot);
    AMutation.Lock := ParseLockfile(LockPath, False, Snapshot);
  finally
    Snapshot.Free;
  end;
end;

const
  EditConflict = '%s changed while planning this edit. Review the changes and retry.';

procedure RequireCurrentManifest(const AMutation: TLWPTManifestMutation;
  const AManifestPath: string);
begin
  if SHA256File(AManifestPath) <> AMutation.ManifestHash then
    raise EManifestError.CreateFmt(EditConflict, [AManifestPath]);
end;

procedure RequireCurrentMutation(const AMutation: TLWPTManifestMutation;
  const AManifestPath, ALockfilePath: string);
begin
  RequireCurrentManifest(AMutation, AManifestPath);
  if SHA256File(ALockfilePath) <> AMutation.LockHash then
    raise ELockfileError.CreateFmt(EditConflict, [ALockfilePath]);
end;

procedure PublishEditedManifest(const AMutation: TLWPTManifestMutation;
  const APath, ARollbackRoot: string; const ALines: TStringList;
  out ABackup: string);
var
  Staged, Digest: string;
  Changed: Boolean;
  {$IFDEF INSTALL_TESTING}
  procedure SimulateSave;
  var Saved: TStringList;
  begin
    Saved := TStringList.Create;
    try
      LoadProtectedStrings(Saved, APath);
      Saved.Add('# editor save');
      AtomicWriteText(APath, ARollbackRoot, Saved);
    finally
      Saved.Free;
    end;
  end;
  {$ENDIF}
begin
  { Defer retention until resolution and staging are over. A rollback
    during a fetch has no reason to touch the authored document. }
  Staged := MakeTmpPath(ARollbackRoot, 'edit');
  AtomicWriteText(Staged, ARollbackRoot, ALines);
  Digest := SHA256File(Staged);
  {$IFDEF INSTALL_TESTING}
  if TestSeamValue('SAVE_BEFORE_MANIFEST') = '1' then SimulateSave;
  {$ENDIF}
  RequireCurrentManifest(AMutation, APath);
  if Digest = AMutation.ManifestHash then Exit;
  if not AtomicRetainPath(APath, ARollbackRoot, 'manifest', ABackup, Digest) then
    raise EManifestError.Create('failed to retain manifest rollback copy');
  if SHA256File(ABackup) <> AMutation.ManifestHash then
    raise EManifestError.CreateFmt(EditConflict, [APath]);
  { A platform replacement can throw after publication. Keep the journal
    until the outer rollback compares the destination with Digest. }
  if not AtomicMoveFileIfUnchanged(Staged, APath, AMutation.ManifestHash,
    Changed) then
  begin
    if Changed then raise EManifestError.CreateFmt(EditConflict, [APath]);
    raise EManifestError.CreateFmt('could not replace %s', [APath]);
  end;
  {$IFDEF INSTALL_TESTING}
  if TestSeamValue('SAVE_AFTER_MANIFEST') = '1' then SimulateSave;
  if TestSeamValue('HALT_AFTER_MANIFEST') = '1' then
    TerminateAbruptlyForTesting(90);
  if TestSeamValue('FAIL_AFTER_MANIFEST') = '1' then
    raise EManifestError.Create('injected failure after manifest publication');
  {$ENDIF}
end;

{ Journal the patch under the same lock as the manifest and modules.
  A failed resolution restores the old patch or removes the new file. }
procedure PublishDependencyPatch(const AMutation: TLWPTManifestMutation;
  const AContext: TManifestContext; const ARollback: string;
  out APath, ABackup: string);
var
  Staged, Digest: string;
  Changed: Boolean;
begin
  APath := PatchFilePath(AContext.ProjectRoot, AMutation.PatchFile);
  RequirePatchStorage(AContext.ProjectRoot, AContext.Manifest, APath);
  if LongPathFileExists(APath) <> (AMutation.PriorPatchHash <> '') then
    raise EManifestError.CreateFmt(EditConflict, [APath]);
  if (AMutation.PriorPatchHash <> '') and (SHA256File(APath) <> AMutation.PriorPatchHash) then
    raise EManifestError.CreateFmt(EditConflict, [APath]);
  Staged := MakeTmpPath(ARollback, 'patch');
  AtomicWriteBytes(Staged, ARollback, PatchBytes(AMutation.PatchText));
  Digest := SHA256File(Staged);
  if not AtomicRetainPath(APath, ARollback, 'patch', ABackup, Digest) then
    raise EManifestError.Create('failed to retain patch rollback copy');
  if LongPathFileExists(ABackup) <> (AMutation.PriorPatchHash <> '') then
    raise EManifestError.CreateFmt(EditConflict, [APath]);
  if AMutation.PriorPatchHash <> '' then
  begin
    if ReplaceAuthoredPatch(Staged, APath, AMutation.PriorPatchHash, Changed) then Exit;
  end
  else if AtomicMoveFileIfUnchanged(Staged, APath, '', Changed, True) then Exit;
  if Changed then
  begin
    AtomicDiscardRetainedPath(ABackup);
    ABackup := '';
  end;
  raise EManifestError.CreateFmt('could not publish patch "%s", check for concurrent edits', [APath]);
end;

{ Add, remove and update prune orphaned module trees and archives by
  comparing the old and new locks (ADR-0019, ADR-0039); plain install
  prunes only the replaced archives of packages that stay in the lock
  (ADR-0054). Mutation commands capture the old lock before hooks.
  Under the writer lock we validate that snapshot after recovery, then
  retain rollback state, prune and publish through the transaction's
  crash journal. An in-range update prunes with nil
  AManifestLines, so there is no manifest publication to roll back.
  AAcceptMovedTags lets resolution re-pin a locked tag that the host now
  advertises at a different commit (`install --accept-moved-tags`). }
function RunInstallTransactionCore(const AContext: TManifestContext;
  const AMode: TInstallTransactionMode;
  const AManifestLines: TStringList;
  const APruneScope: TOrphanPruneScope; const AMutation: TLWPTManifestMutation;
  const AAcceptMovedTags: Boolean): TInstallTransactionResult;
var
  Man : TManifest;
  R   : TResolution;
  Resolved : TResolvedArray;
  FrozenEntries, OldLock : TResolvedArray;
  Lock : TLWPTInstallLock;
  ObjectStore : TLWPTImmutableObjectStore;
  ModulesRoot, ArchivesRoot, TmpRoot, CfgPath, LockPath, LockfilePath,
    ManifestPath, RollbackRoot, RecoveryFailures, RollbackFailures : string;
  i, j : Integer;
  Frozen, Offline, Upgrade : Boolean;
  FrozenLock: TResolved;
  LockedVersionKind: TVersionKind;
  LockedVersionValue, CurrentSourceIdentity,
    CurrentConstraintFingerprint: string;
  HasCommitConstraint: Boolean;
  PublicationPending: Boolean;
  LockfileBackup, CfgBackup, ManifestBackup, PatchBackup, PatchPath: string;
  OrphanRollbacks: TPathRollbackArray;
  Consumer: TLWPTRegistryConsumer;
  RegistryTables: TLWPTRegistryLockTableArray;
  RegistryMerged: TRegistryConsumerStateArray;
  RegistryDocuments: TRegistryProofDocumentArray;
  ProofsBackup, ProofsPublished: string;
  LockChanged: Boolean;
  Locked: TLockedRegistry;
  RegistryPackage: TLWPTRegistryPackage;
  LocalSourcePath: string;
  LocalMember: TWorkspace;
  IsMember: Boolean;
  {$IFDEF INSTALL_TESTING}
  TestCorruption: TStringList;
  {$ENDIF}
begin
  Man := AContext.Manifest;
  Frozen := AMode = itmFrozenVerify;
  Upgrade := AMode = itmSchemaUpgrade;
  { The upgrade restores exactly what --offline restores, from the same
    network-free anchors, and then writes the v4 lock. }
  Offline := (AMode = itmOfflineMaterialize) or Upgrade;

  ModulesRoot  := ResolveProjectPath(AContext.ProjectRoot, ResolveModulesDir(Man));
  ArchivesRoot := ResolveProjectPath(AContext.ProjectRoot, ResolveArchivesDir(Man));
  TmpRoot      := ResolveProjectPath(AContext.ProjectRoot, ResolveTmpDir(Man));
  CfgPath      := ResolveProjectPath(AContext.ProjectRoot, ResolveCfgFile(Man));
  LockPath     := ResolveProjectPath(AContext.ProjectRoot, INSTALL_LOCK);
  LockfilePath := ResolveProjectPath(AContext.ProjectRoot, LWPT.Core.LOCKFILE);
  ManifestPath := ExpandFileName(AContext.Path);

  { The shared lock gate runs before the install lock, transaction recovery,
    tmp cleanup, rollback retention, and any manifest write, so a refused
    v3 lock leaves every file as it was (ADR-0052). Only the upgrade reads
    v3. }
  if not Upgrade then
  begin
    try
      RequireCurrentLockfileSchema(LockfilePath);
    except
      on E: ELockfileError do
      begin
        { Preserve the agreed legacy migration message. For an intervening
          partial write, report the conflict before suggesting any repair. }
        if AMutation.Planned and (E.Message <> LockfileSchemaV3Message) then
          RequireCurrentMutation(AMutation, ManifestPath, LockfilePath);
        raise;
      end;
    end;
  end
  else if ReadLockfileSchemaVersion(LockfilePath) <> LOCKFILE_SCHEMA_V3 then
    raise ELockfileError.CreateFmt(
      'internal: the schema upgrade needs a schema-v3 %s at %s',
      [LWPT.Core.LOCKFILE, LockfilePath]);
  { The upgrade edits only documents in the form the writer emits; any
    other form is refused before anything is touched. }
  if Upgrade then RequireMachineWrittenLockForm(ReadFileText(LockfilePath));
  RequirePatchLayout(AContext.ProjectRoot, Man);

  Lock := TLWPTInstallLock.Create(LockPath, INSTALL_LOCK_HOLDER_INSTALL);
  ObjectStore := nil;
  Consumer := nil;
  Locked := nil;
  try
    PublicationPending := False;
    ProofsBackup := '';
    ProofsPublished := '';
    LockChanged := False;
    LockfileBackup := '';
    CfgBackup := '';
    ManifestBackup := '';
    PatchBackup := '';
    PatchPath := '';
    RollbackRoot := '';
    OrphanRollbacks := nil;
    try
    if not Frozen then
    begin
      { Recover an interrupted writer before deleting any tmp state. Frozen
        verification is strictly read-only and never enters this path. }
      RecoveryFailures := RecoverPendingTransactions(TmpRoot);
      if RecoveryFailures <> '' then
        raise EExtractError.Create('could not recover interrupted install:'
          + LineEnding + RecoveryFailures);
      { Recovery may itself restore an older document. Validate under the
        writer lock before staging anything or taking rollback copies. }
      if AMutation.Planned then
        RequireCurrentMutation(AMutation, ManifestPath, LockfilePath)
      else if AMutation.ManifestHash <> '' then
        RequireCurrentManifest(AMutation, ManifestPath);
      if LongPathDirectoryExists(TmpRoot) then WipeDir(TmpRoot);
      LongPathForceDirectories(TmpRoot);
      RollbackRoot := MakeTmpPath(TmpRoot, 'install-transaction');
      WriteTransactionState(RollbackRoot, 'pending');
      { Every rollback snapshot belongs to one journaled transaction root.
        Retention copies and validates the old value without removing it. }
      if not AtomicRetainPath(LockfilePath, RollbackRoot,
           'lockfile', LockfileBackup) then
        raise ELockfileError.Create(
          'failed to retain lockfile rollback copy');
      if not AtomicRetainPath(CfgPath, RollbackRoot,
           'cfg', CfgBackup) then
        raise EExtractError.Create('failed to retain cfg rollback copy');
    end;

    { A prior lock supplies content identity for cache lookup and a safe
      offline selection fallback. Mutation flows also use the same snapshot
      for their orphan diff after WriteLock replaces it. }
    if AMutation.Planned then
      OldLock := AMutation.Lock
    else if Frozen or LongPathFileExists(LockfilePath) then
      OldLock := LoadLockfile(LockfilePath, Upgrade)
    else
      OldLock := nil;
    if Offline and not LongPathFileExists(LockfilePath) then
      raise ELockfileError.CreateFmt(
        '[offline] lockfile not found at %s. Run `' + PROGRAM_NAME
        + ' install` online '
        + 'to resolve and lock dependencies first.', [LockfilePath]);

    { --frozen and --offline bind registry identities from the manifest
      and the lock only: no contact is selected and no registry client or
      transport is constructed (ADR-0051). }
    Consumer := TLWPTRegistryConsumer.Create(Man,
      LoadRegistryLockTables(LockfilePath, Upgrade), ArchivesRoot);
    Consumer.NetworkFree := Frozen or Offline;
    { Snapshot only consumer-owned declarations, never instructions in
      a downloaded manifest. All resolution rounds use these same bytes. }
    Man.Deps := Copy(Man.Deps, 0, Length(Man.Deps));
    for i := 0 to High(Man.Deps) do
      if Man.Deps[i].PatchFile <> '' then
      begin
        RequirePatchableSource(AContext, Man.Deps[i]);
        if Man.Deps[i].PatchFile = AMutation.PatchFile then
        begin
          Man.Deps[i].PatchText := AMutation.PatchText;
          Man.Deps[i].PatchHash := SHA256BytesPrefixed(PatchBytes(AMutation.PatchText));
        end
        else PreparePatch(AContext.ProjectRoot, Man, Man.Deps[i]);
      end;
    AssignLockedRegistryIdentities(Consumer, AContext.ProjectRoot, Man, OldLock);
    if Frozen then
      Locked := TLockedRegistry.Create(Consumer, Man, OldLock, ArchivesRoot,
        '', '[frozen]')
    else if Upgrade then
      Locked := TLockedRegistry.Create(Consumer, Man, OldLock, ArchivesRoot,
        RegistryStateRoot, '[repair]')
    else if Offline then
      Locked := TLockedRegistry.Create(Consumer, Man, OldLock, ArchivesRoot,
        RegistryStateRoot, '[offline]');
    if Upgrade then
      RequireUpgradeProofDocuments(Consumer, OldLock, ArchivesRoot,
        AContext.ProjectRoot);

    if not Frozen then
      try
        ObjectStore := TLWPTImmutableObjectStore.Create(
          DependencyArchiveStoreRoot(ResolveCacheRoot), ResolveCacheRoot,
          DEPENDENCY_ARCHIVE_NAMESPACE);
      except
        on E: Exception do
          WriteLn(ErrOutput,
            'warning: per-user dependency archive cache is unavailable: ',
            E.Message, '; continuing with project-owned archives');
      end;

    R := Default(TResolution);
    WriteLn('resolving dependency graph (', Length(Man.Deps), ' direct)...');
    if Frozen then
    begin
      ResolveGraphFrozen(Man, R, ModulesRoot, AContext.ProjectRoot,
                         Man.Workspaces, Locked, Consumer);
    end
    else
    begin
      try
        ResolveGraphFixedPoint(Man, R, ModulesRoot, ArchivesRoot, TmpRoot,
                               RollbackRoot, AContext.ProjectRoot,
                               Man.Workspaces, OldLock, AMutation,
                               ObjectStore, Offline,
                               AAcceptMovedTags, Consumer, Locked, Upgrade);
      except
        on E: EVerifyError do
          if Upgrade then
            raise UpgradeDisagreementError(E, OldLock, ArchivesRoot,
              AContext.ProjectRoot, ObjectStore)
          else
            raise;
        on E: EUpgradeArchiveMissing do
          raise UpgradeArchivesError(E, OldLock, ArchivesRoot,
            AContext.ProjectRoot, ObjectStore);
      end;
      PublicationPending := True;
    end;
    WriteLn('resolved ', Length(R.Nodes), ' packages, no conflicts.');

    ResolutionToResolved(R, Resolved);

    if Frozen then
    begin
      SetLength(FrozenEntries, Length(Resolved));
      for i := 0 to High(Resolved) do
      begin
        if not FindLockEntry(OldLock, Resolved[i].Name, FrozenEntries[i]) then Continue;
        FrozenLock := FrozenEntries[i];
        CurrentSourceIdentity := CanonicalDependencyIdentity(
          R.Nodes[i].Dep, R.Nodes[i].CustomSources,
          AContext.ProjectRoot);
        CurrentConstraintFingerprint := ConstraintFingerprintForNode(
          R.Nodes[i], AContext.ProjectRoot);
        Resolved[i].SourceIdentity := CurrentSourceIdentity;
        Resolved[i].ConstraintFingerprint := CurrentConstraintFingerprint;
        if FrozenLock.SourceIdentity <> '' then
        begin
          if CurrentSourceIdentity <> FrozenLock.SourceIdentity then
            raise EVerifyError.CreateFmt(
              '[frozen] source or extraction policy changed for "%s". '
              + 'Run `' + PROGRAM_NAME
              + ' install` without --frozen to resolve again.',
              [Resolved[i].Name]);
        end
        else if FrozenLock.SrcOriginal <> Resolved[i].SrcOriginal then
          raise EVerifyError.CreateFmt(
            '[frozen] legacy v3 source evidence is ambiguous for "%s". '
            + 'Run `' + PROGRAM_NAME
            + ' install` without --frozen to regenerate the '
            + 'machine-written lockfile; do not edit it.',
            [Resolved[i].Name]);
        if (FrozenLock.ConstraintFingerprint <> '')
           and (CurrentConstraintFingerprint <>
             FrozenLock.ConstraintFingerprint) then
          raise EVerifyError.CreateFmt(
            '[frozen] accumulated constraints changed for "%s". '
            + 'Run `' + PROGRAM_NAME
            + ' install` without --frozen to resolve again.',
            [Resolved[i].Name]);
        Resolved[i].Version := FrozenLock.Version;
        Resolved[i].CommitSHA := FrozenLock.CommitSHA;
        Resolved[i].RefKind := FrozenLock.RefKind;
        Resolved[i].ReachableFrom := FrozenLock.ReachableFrom;
        WarnUnprovenPin('[frozen]', Resolved[i].Name, R.Nodes[i].Kinds,
          Resolved[i].SrcKind, FrozenLock);
        HasCommitConstraint := False;
        for j := 0 to High(R.Nodes[i].Kinds) do
          HasCommitConstraint := HasCommitConstraint
            or (R.Nodes[i].Kinds[j] = vkCommitSha);
        if (Resolved[i].SrcKind = skGitHost)
           and (Resolved[i].CommitSHA = '') then
        begin
          ParseVersionSpec(FrozenLock.Version, LockedVersionKind,
            LockedVersionValue);
          if LockedVersionKind = vkCommitSha then
            Resolved[i].CommitSHA := LockedVersionValue
          else if HasCommitConstraint then
            raise EVerifyError.CreateFmt(
              '[frozen] legacy v3 lock entry "%s" combines a mutable '
              + 'or named ref with a SHA constraint but records no '
              + 'authoritative commit identity. Run `' + PROGRAM_NAME
              + ' install` '
              + 'without --frozen to regenerate the machine-written '
              + 'lockfile; do not edit it.', [Resolved[i].Name]);
        end;
        CheckGitRequirements(R.Nodes[i]);
        for j := 0 to High(R.Nodes[i].Kinds) do
        begin
          if (Resolved[i].SrcKind = skGitHost)
             and RequireGitTag(R.Nodes[i].Kinds[j], FrozenLock.RefKind, False) then
            raise EVerifyError.CreateFmt(
              '[frozen] locked branch "%s" does not satisfy a version requirement for "%s"',
              [FrozenLock.Version, Resolved[i].Name]);
          case R.Nodes[i].Kinds[j] of
            vkSemverRange:
              if not Satisfies(StripVPrefix(FrozenLock.Version),
                   R.Nodes[i].Specs[j], DefaultSemverOptions) then
                raise EVerifyError.CreateFmt(
                  '[frozen] locked ref "%s" no longer satisfies "%s" '
                  + 'for "%s"', [FrozenLock.Version,
                  R.Nodes[i].Specs[j], Resolved[i].Name]);
            vkSemverExact:
              if (FrozenLock.Version <> R.Nodes[i].Specs[j])
                 and (FrozenLock.Version <> 'v' + R.Nodes[i].Specs[j]) then
                raise EVerifyError.CreateFmt(
                  '[frozen] locked ref "%s" does not satisfy exact "%s" '
                  + 'for "%s"', [FrozenLock.Version,
                  R.Nodes[i].Specs[j], Resolved[i].Name]);
            vkCommitSha:
              if not SameText(R.Nodes[i].Specs[j],
                   Copy(Resolved[i].CommitSHA, 1,
                     Length(R.Nodes[i].Specs[j]))) then
                raise EVerifyError.CreateFmt(
                  '[frozen] locked commit does not satisfy SHA "%s" '
                  + 'for "%s"', [R.Nodes[i].Specs[j], Resolved[i].Name]);
            vkLiteralTag:
              if (FrozenLock.Version <> R.Nodes[i].Specs[j])
                 and not ProvesLiteralAlias(FrozenLock) then
                raise EVerifyError.CreateFmt(
                  '[frozen] legacy v3 locked ref "%s" does not prove '
                  + 'literal ref "%s" for "%s". Run `' + PROGRAM_NAME
                  + ' install` '
                  + 'without --frozen to regenerate authoritative '
                  + 'identity evidence.', [FrozenLock.Version,
                  R.Nodes[i].Specs[j], Resolved[i].Name]);
            vkNone:;
          end;
        end;
        if Resolved[i].SrcKind <> skLocal then
          FillFrozenArchiveHash(Resolved[i], FrozenLock, ArchivesRoot);
      end;
      VerifyAgainstLockfile(Resolved, OldLock);
      { A local or workspace node's installed tree and computedHash are both
        a snapshot of a live source; agreeing with each other proves
        nothing when both are stale. Re-derive each from its source. }
      for i := 0 to High(Resolved) do
      begin
        if R.Nodes[i].Dep.SrcKind <> skLocal then Continue;
        LocalSourcePath := ResolveProjectPath(AContext.ProjectRoot,
          R.Nodes[i].Dep.SrcLocator);
        IsMember := MatchWorkspaceSource(Man.Workspaces, AContext.ProjectRoot,
          R.Nodes[i].Dep, LocalMember);
        if IsMember then RequireCurrentMember(LocalMember);
        VerifyLocalSourceTree(LocalSourcePath, TmpRoot, R.Nodes[i].UnitDir,
          Resolved[i].Hash, AContext.ProjectRoot, R.Nodes[i].Dep, IsMember);
      end;
      { A tree and its lock hash may agree while both reflect an old
        extraction policy. Recompute the selection from committed bytes.
        Registry packages also require their complete signed proof. }
      for i := 0 to High(Resolved) do
      begin
        if Resolved[i].SrcKind = skLocal then Continue;
        RegistryPackage := Default(TLWPTRegistryPackage);
        if Resolved[i].SrcKind = skRegistry then
          RegistryPackage := Locked.Verify(Resolved[i].Name,
            Resolved[i].RegistryOrigin);
        FrozenLock := FrozenEntries[i];
        VerifyRederivedArchiveTree(ArchivePathForRef(ArchivesRoot,
          Resolved[i].Name, FrozenLock.SrcKind, FrozenLock.Version), TmpRoot,
          R.Nodes[i].UnitDir, FrozenLock, RegistryPackage, R.Nodes[i].Dep);
      end;
      for i := 0 to High(Man.Deps) do CheckPatchSnapshot(AContext.ProjectRoot, Man.Deps[i]);
      ConfigureUnitPaths(CfgPath, TmpRoot, Resolved, Man, AContext.ProjectRoot, True);
      if AMutation.ManifestHash <> '' then
        RequireCurrentManifest(AMutation, ManifestPath);
      WriteLn('[frozen] ', Length(Resolved),
              ' packages verified against ', LWPT.Core.LOCKFILE,
              ' (archive + tree hashes both match).');
      Result.PackageCount := Length(Resolved);
      Result.LockfilePath := LockfilePath;
      Result.CfgPath := CfgPath;
      Result.Resolved := Resolved;
      Exit;
    end;

    if Offline then
    begin
      try
        VerifyOfflineAgainstLockfile(Resolved, OldLock, not Upgrade);
      except
        on E: EVerifyError do
          if Upgrade then
            raise UpgradeDisagreementError(E, OldLock, ArchivesRoot,
              AContext.ProjectRoot, ObjectStore)
          else
            raise;
      end;
      { Missing proof documents are restored from verified locked content
        with the modules and cfg; the lock stays byte-identical. }
      PublishRegistryProofs(ArchivesRoot, TmpRoot, RollbackRoot,
        LockedRegistryProofDocuments(Locked, Consumer, OldLock, ArchivesRoot,
          RegistryStateRoot), ProofsBackup, ProofsPublished);
      { The upgrade is a real lock change: it writes `version = 4`, every
        computedHash as a tree2 digest, and, by decision 11, every origin's
        merged accepted state. Nothing else moves. }
      if Upgrade then
      begin
        LockChanged := True;
        WriteUpgradedLock(LockfilePath, TmpRoot, Resolved,
          Consumer.LockTables, UpgradedRegistryLockTables(Consumer, Locked,
            OldLock));
      end;
    end
    else
    begin
      PlanRegistryLockState(Consumer, Resolved, OldLock, ArchivesRoot,
        RegistryTables, RegistryMerged, RegistryDocuments);
      { Decision 11: acquisition progress alone never rewrites the lock.
        Any lock change carries every origin's merged accepted state. }
      LockChanged := RenderedLockText(Resolved, RegistryTables)
        <> ReadFileText(LockfilePath);
      if LockChanged then
      begin
        for i := 0 to High(RegistryTables) do
          RegistryTables[i].Accepted := RegistryMerged[i];
        WriteLock(LockfilePath, TmpRoot, Resolved, RegistryTables);
      end;
      PublishRegistryProofs(ArchivesRoot, TmpRoot, RollbackRoot,
        RegistryDocuments, ProofsBackup, ProofsPublished);
    end;
    {$IFDEF INSTALL_TESTING}
    if ((not Offline) or Upgrade)
       and (TestSeamValue('FAIL_AFTER_LOCK_WRITE') = '1') then
    begin
      if TestSeamValue('CORRUPT_ROLLBACK_FOR') <> '' then
        for i := 0 to High(R.Nodes) do
          if SameText(R.Nodes[i].Name,
               TestSeamValue('CORRUPT_ROLLBACK_FOR'))
             and (R.Nodes[i].UnitBackup <> '') then
          begin
            LongPathForceDirectories(R.Nodes[i].UnitBackup);
            TestCorruption := TStringList.Create;
            try
              TestCorruption.Add('corrupt');
              TestCorruption.SaveToFile(
                R.Nodes[i].UnitBackup + '/corrupt.txt');
            finally
              TestCorruption.Free;
            end;
          end;
      raise ELockfileError.Create(
        'injected failure after lockfile publication');
    end;
    {$ENDIF}
    ConfigureUnitPaths(CfgPath, TmpRoot, Resolved, Man, AContext.ProjectRoot, False);
    if Upgrade then
      WriteLn('repair: upgraded ', LWPT.Core.LOCKFILE, ' from schema v',
        LOCKFILE_SCHEMA_V3, ' to v', LOCKFILE_SCHEMA_VERSION, ' (',
        Length(Resolved), ' packages, versions unchanged) and wrote ',
        CfgPath, '. Please ', UpgradeCommitAdvice('`' + ResolveCfgFile(Man) + '`'))
    else if Offline then
      WriteLn('[offline] restored ', Length(Resolved),
        ' packages and wrote ', CfgPath, '; ', LWPT.Core.LOCKFILE,
        ' was left unchanged')
    else if LockChanged then
      WriteLn('wrote ', LWPT.Core.LOCKFILE, ' (', Length(Resolved),
              ' packages) and ', CfgPath)
    else
      WriteLn(LWPT.Core.LOCKFILE, ' is current (', Length(Resolved),
              ' packages); wrote ', CfgPath);

    if APruneScope <> opsNone then
    begin
      RetainOrphanedPackagePaths(OldLock, Resolved, ModulesRoot,
        ArchivesRoot, RollbackRoot, APruneScope, OrphanRollbacks);
      {$IFDEF INSTALL_TESTING}
      { Leaves the journaled orphan copies for crash-recovery tests. }
      if TestSeamValue('HALT_AFTER_ORPHAN_PRUNE') = '1' then
        TerminateAbruptlyForTesting(90);
      if TestSeamValue('FAIL_AFTER_ORPHAN_RETAIN') = '1' then
        raise EExtractError.Create(
          'injected failure after orphan retention');
      {$ENDIF}
    end;
    if AMutation.PatchFile <> '' then
      PublishDependencyPatch(AMutation, AContext, RollbackRoot, PatchPath, PatchBackup);
    for i := 0 to High(Man.Deps) do CheckPatchSnapshot(AContext.ProjectRoot, Man.Deps[i]);
    if AManifestLines <> nil then
      PublishEditedManifest(AMutation, ManifestPath, RollbackRoot,
        AManifestLines, ManifestBackup)
    else if AMutation.ManifestHash <> '' then
      RequireCurrentManifest(AMutation, ManifestPath);

    { A source can follow a link to the newly published patch, including
      one that was dangling before publication. Recheck while the journal
      can still roll back every published file. }
    if AMutation.PatchFile <> '' then
      RecheckLocalSources(R, Man.Workspaces, AContext.ProjectRoot, TmpRoot, '');

    Result.PackageCount := Length(Resolved);
    Result.LockfilePath := LockfilePath;
    Result.CfgPath := CfgPath;
    Result.Resolved := Resolved;
    if AMutation.PatchFile <> '' then
      Result.PatchEditBase := SHA256File(ManifestPath) + #10 + SHA256File(LockfilePath) + #10;
    { Per-user accepted state advances on every successful acquisition,
      whether or not the lock changed (decision 11). When the lock does not
      change it is the only record of the new high-water mark, so failing to
      persist it fails the install and rolls project state back. }
    if Consumer <> nil then Consumer.PersistAcceptedState;
    MarkTransactionCommitted(RollbackRoot);
    FinalizeResolutionPublication(R);
    PublicationPending := False;
    DiscardRetainedPaths(OrphanRollbacks);
    AtomicDiscardRetainedPath(LockfileBackup);
    AtomicDiscardRetainedPath(CfgBackup);
    if ProofsBackup <> '' then AtomicDiscardRetainedPath(ProofsBackup);
    if ManifestBackup <> '' then
      AtomicDiscardRetainedPath(ManifestBackup);
    if PatchBackup <> '' then
      AtomicDiscardRetainedPath(PatchBackup);
    if LongPathDirectoryExists(RollbackRoot) then WipeDir(RollbackRoot);
    { Per-user document eviction runs after the project transaction and
      only warns on failure: losing a document costs only re-transfer. }
    if Consumer <> nil then Consumer.EnforceStateBudget;
    except
      on E: Exception do
      begin
        RollbackFailures := '';
        if PublicationPending then
          AppendRollbackFailure(RollbackFailures,
            RollbackResolutionPublication(R));
        AppendRollbackFailure(RollbackFailures,
          RollbackRetainedPaths(OrphanRollbacks));
        if LockfileBackup <> '' then
          TryRollbackRestore(LockfileBackup, LockfilePath,
            'failed to restore lockfile', RollbackFailures);
        if CfgBackup <> '' then
          TryRollbackRestore(CfgBackup, CfgPath,
            'failed to restore cfg', RollbackFailures);
        if PatchBackup <> '' then
          TryRollbackRestore(PatchBackup, PatchPath,
            'failed to restore dependency patch', RollbackFailures);
        if ManifestBackup <> '' then
          TryRollbackRestore(ManifestBackup, ManifestPath,
            'failed to restore manifest', RollbackFailures);
        if (ProofsBackup <> '') and (ProofsPublished <> '') then
          TryRollbackRestore(ProofsBackup, ProofsPublished,
            'failed to restore registry proofs', RollbackFailures);
        if (RollbackRoot <> '') and LongPathDirectoryExists(RollbackRoot)
           and not RollbackRootHasMarkers(RollbackRoot) then
          WipeDir(RollbackRoot);
        if RollbackFailures <> '' then
          raise EExtractError.Create(E.Message + LineEnding
            + 'rollback failures:' + LineEnding + RollbackFailures
            + LineEnding + 'validated recovery state retained under '
            + RollbackRoot);
        raise;
      end;
    end;
  finally
    Locked.Free;
    Consumer.Free;
    ObjectStore.Free;
    Lock.Free;
  end;
end;

function RunInstallTransaction(const AContext: TManifestContext; const AMode: TInstallTransactionMode; const AAcceptMovedTags: Boolean): TInstallTransactionResult;
var
  PruneScope: TOrphanPruneScope;
  Snapshot: TLWPTManifestMutation;
begin
  { Only an ordinary online install can change the lock, so only it can
    replace an archive. Frozen verification writes nothing; offline restore
    and the schema upgrade keep every locked selection (ADR-0054). }
  if AMode = itmMaterialize then
    PruneScope := opsReplacedArchives
  else
    PruneScope := opsNone;
  Snapshot := Default(TLWPTManifestMutation);
  Snapshot.ManifestHash := AContext.ContentHash;
  Result := RunInstallTransactionCore(AContext, AMode, nil, PruneScope,
    Snapshot, AAcceptMovedTags);
end;

procedure RequireProjectLockfileSchema(const AContext: TManifestContext);
begin
  RequireCurrentLockfileSchema(ResolveProjectPath(AContext.ProjectRoot,
    LWPT.Core.LOCKFILE));
end;

function PreviewDependency(const AManifest: TManifest;
  const AName: string): TDependency;
var
  Dep: TDependency;
  Found: Boolean;
begin
  Found := False;
  for Dep in AManifest.Deps do
    if SameText(Dep.Name, AName) then
    begin
      if Found then
        raise EManifestError.CreateFmt(
          'ambiguous direct dependency "%s". Keep one declaration per package', [AName]);
      NormalizeWorkspaceDependency(Dep, AManifest.Name,
        AManifest.Workspaces, Result);
      Found := True;
    end;
  if Found then Exit;
  raise EManifestError.CreateFmt(
    'no direct dependency or workspace named "%s"', [AName]);
end;

procedure StageUnpatchedDependency(const AContext: TManifestContext;
  const ADep: TDependency; const AScratch: string; const APreview: PLWPTPackagePreview);
var
  Consumer: TLWPTRegistryConsumer;
  Locked: TLockedRegistry;
  Package: TLWPTRegistryPackage;
  Entry: TResolved;
  Entries: TResolvedArray;
  Manifest: TManifest;
  Archives, LockPath: string;
  Dep: TDependency;
begin
  if ADep.SrcKind = skLocal then
  begin
    StageLocalSourceTree(ResolveProjectPath(AContext.ProjectRoot, ADep.SrcLocator),
      AScratch + '/t', ADep, APreview);
    Exit;
  end;
  Manifest := AContext.Manifest;
  LockPath := ResolveProjectPath(AContext.ProjectRoot, LWPT.Core.LOCKFILE);
  Archives := ResolveProjectPath(AContext.ProjectRoot, ResolveArchivesDir(Manifest));
  Entries := LoadLockfile(LockPath);
  if not FindLockEntry(Entries, ADep.Name, Entry) or (Entry.SrcKind <> ADep.SrcKind) then
    raise EVerifyError.CreateFmt(
      'preview of "%s" needs a matching committed archive and lock entry',
      [ADep.Name]);

  Dep := ADep;
  Package := Default(TLWPTRegistryPackage);
  if Dep.SrcKind = skRegistry then
  begin
    Consumer := TLWPTRegistryConsumer.Create(Manifest,
      LoadRegistryLockTables(LockPath, False), Archives);
    try
      Consumer.NetworkFree := True;
      AssignLockedRegistryIdentities(Consumer, AContext.ProjectRoot, Manifest, Entries);
      Locked := TLockedRegistry.Create(Consumer, Manifest, Entries, Archives,
        '', '[preview]');
      try
        Dep.RegistryOrigin := Locked.Origin(Dep, Manifest.Name);
        Package := Locked.Verify(Dep.Name, Dep.RegistryOrigin);
      finally
        Locked.Free;
      end;
    finally
      Consumer.Free;
    end;
  end;
  { An author may be editing the consumer filters. Preview the locked
    revision using today's filters, never the archive of another source. }
  if not SamePackageSource(Dep, Entry, Manifest.CustomSources,
    AContext.ProjectRoot) then
    raise EVerifyError.CreateFmt(
      'preview of "%s" cannot use an archive from a different source', [Dep.Name]);
  if APreview <> nil then APreview^.ResolvedRef := Entry.Version;
  StageCommittedArchive(ArchivePathForRef(Archives, Entry.Name,
    Entry.SrcKind, Entry.Version), AScratch, Entry, Package, Dep, APreview);
end;

function PreviewTempInside(const ARoot, AParent: string): Boolean;
var
  Current, Parent: string;
begin
  if PathContains(ARoot, AParent) then Exit(True);
  Current := ResolvedDirectory(AParent);
  if Current = '' then Exit(True);
  repeat
    if PathsReferToSameObject(ARoot, Current) then Exit(True);
    Parent := ExtractFileDir(ExcludeTrailingPathDelimiter(Current));
    if (Parent = '') or (Parent = Current) then Break;
    Current := Parent;
  until False;
  Result := False;
end;

function PreviewPackageFiles(const AContext: TManifestContext;
  const AName: string): TLWPTPackagePreview;
var
  Dep: TDependency;
  Scratch, Source, Tree, Parent: string;

  function InsideStorage(const APath: string): Boolean;
  begin
    Result := PreviewTempInside(ResolveProjectPath(AContext.ProjectRoot, APath), Parent);
  end;

begin
  Result := Default(TLWPTPackagePreview);
  Dep := PreviewDependency(AContext.Manifest, AName);
  if Dep.PatchFile <> '' then RequirePatchableSource(AContext, Dep);
  PreparePatch(AContext.ProjectRoot, AContext.Manifest, Dep);
  { Remote preview checks the schema while reading the locked revision. }
  if Dep.SrcKind = skLocal then RequireProjectLockfileSchema(AContext);
  Result.Name := Dep.Name;
  Parent := GetTempDir(False);
  if (Parent = '') or not LongPathDirectoryExists(Parent)
     or PreviewTempInside(AContext.ProjectRoot, Parent)
     or InsideStorage(LWPT_DIR)
     or InsideStorage(ResolveModulesDir(AContext.Manifest))
     or InsideStorage(ResolveArchivesDir(AContext.Manifest))
     or InsideStorage(ResolveTmpDir(AContext.Manifest))
     or InsideStorage(BuildSessionsProjectRoot(AContext.ProjectRoot,
       ResolveBuildSessionsRoot(AContext.ProjectRoot,
         ResolveSessionsDir(AContext.Manifest), AContext.ProjectRoot))) then
    raise EVerifyError.Create('preview needs a temporary directory outside the project');
  Parent := ExpandFileName(Parent);
  if Dep.SrcKind = skLocal then
  begin
    Source := ResolveProjectPath(AContext.ProjectRoot, Dep.SrcLocator);
    if not LongPathDirectoryExists(Source) then
      raise EVerifyError.CreateFmt('missing source directory for "%s" at %s',
        [Dep.Name, Source]);
    if PreviewTempInside(Source, Parent) then
      raise EVerifyError.Create('preview needs a temporary directory outside the source');
  end;
  Scratch := MakeTmpPath(Parent, PROGRAM_NAME + '-preview');
  if not LongPathCreateDir(Scratch) then
    raise EVerifyError.CreateFmt('cannot create preview directory "%s"', [Scratch]);
  try
    Tree := Scratch + '/t';
    StageUnpatchedDependency(AContext, Dep, Scratch, @Result);
    ApplyDependencyPatch(Tree, Scratch, Dep, @Result);
    Result.ComputedHash := HashTree(Tree);
  finally
    WipeDir(Scratch);
  end;
end;

procedure RecoverInterruptedInstall(const AContext: TManifestContext);
var TmpRoot, Failures: string;
begin
  TmpRoot := ResolveProjectPath(AContext.ProjectRoot,
    ResolveTmpDir(AContext.Manifest));
  Failures := RecoverPendingTransactions(TmpRoot);
  if Failures <> '' then
    raise EExtractError.Create('could not recover interrupted install:'
      + LineEnding + Failures);
end;

function RunManifestMutationTransaction(const AContext: TManifestContext;
  const AMutation: TLWPTManifestMutation;
  const AManifestLines: TStringList): TInstallTransactionResult;
begin
  Result := RunInstallTransactionCore(AContext, itmMaterialize, AManifestLines,
    opsLockDiff, AMutation, False);
end;

end.

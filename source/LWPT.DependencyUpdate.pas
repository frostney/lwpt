{ LWPT.DependencyUpdate — compare locked git-host deps to advertised
  tags and rewrite authored constraints (ADR-0039).

  `lwpt outdated` and `lwpt update` share this unit so the skip rules,
  SemVer comparison, and ^/~ bump stay one implementation. Remote refs
  are listed through the existing git smart-HTTP path (injected as
  TListRemoteRefsFn so unit tests never touch the network).

  An update never proposes an older revision than the pinned one (ADR-0077).
  Versions compare as SemVer. A commit, or a ref whose name is not a version,
  compares by commit history (injected as TCompareCommitsFn). }
unit LWPT.DependencyUpdate;

{$I Shared.inc}
{$J-}
{$modeswitch nestedcomments+}

interface

uses
  SysUtils,

  HTTPClient,
  LWPT.GitProtocol,
  LWPT.Install,
  LWPT.Manifest;

type
  TOutdatedStatus = (ousCurrent, ousNewer, ousMajor,
    ousAhead,      { newer than the latest tag; it stays }
    ousUnknown);   { its order against the latest tag is not known; it stays }

  TOutdatedEntry = record
    Name       : string;
    Source     : string;
    Locator    : string;
    Constraint : string;
    Locked     : string;
    Latest     : string;
    LatestRef  : string;
    Status     : TOutdatedStatus;
    Reason     : string;       { why the order is not known; '' otherwise }
    Kind       : TVersionKind;
    Dep        : TDependency;
  end;
  TOutdatedEntryArray = array of TOutdatedEntry;

  TListRemoteRefsFn = function(const ARepoURL: string;
    const AOptions: THTTPRequestOptions): TGitRefArray;

  TCompareCommitsFn = function(const ARepoURL, ACommit, ATagObject: string;
    const AOptions: THTTPRequestOptions): TGitCommitOrder;

function StripVersionPrefix(const S: string): string;
function IsUpdatableSource(const ADep: TDependency): Boolean;
function GitHostRepoURL(const ADep: TDependency;
  const ACustomSources: TCustomSourceArray): string;
function HighestSemverTag(const ARefs: TGitRefArray;
  out ARefName, AVersion, AObject: string): Boolean;
function ClassifyOutdatedStatus(const ALocked,
  ALatest: string): TOutdatedStatus;
function ConstraintSatisfiesLatest(const AConstraint: string;
  AKind: TVersionKind; const ALatest, ALatestRef: string): Boolean;
function BumpConstraint(const AConstraint: string; AKind: TVersionKind;
  const ALatest, ALatestRef: string): string;
function OutdatedStatusName(AStatus: TOutdatedStatus): string;
function CollectOutdated(const AManifest: TManifest;
  const ALock: TResolvedArray; const AListRefs: TListRemoteRefsFn;
  const ACompareCommits: TCompareCommitsFn = nil): TOutdatedEntryArray;
{ True when an update to the latest tag is due. }
function HasUpdate(const AEntry: TOutdatedEntry): Boolean;
function HasUpdates(const AEntries: TOutdatedEntryArray): Boolean;
{ Why an entry stays although it is not the latest tag; '' when there is
  nothing to explain. }
function KeptReason(const AEntry: TOutdatedEntry): string;
function FilterNamedEntries(const AEntries: TOutdatedEntryArray;
  const ANames: array of string): TOutdatedEntryArray;
function FormatOutdatedTable(const AEntries: TOutdatedEntryArray): string;
function FormatOutdatedJSON(const AEntries: TOutdatedEntryArray): string;
function FindLockVersion(const ALock: TResolvedArray;
  const AName: string): string;

implementation

uses
  LWPT.Core,
  LWPT.FetchPolicy,
  Semver;

function StripVersionPrefix(const S: string): string;
begin
  if (Length(S) > 0) and ((S[1] = 'v') or (S[1] = 'V')) then
    Result := Copy(S, 2, MaxInt)
  else
    Result := S;
end;

function IsUpdatableSource(const ADep: TDependency): Boolean;
begin
  Result := ADep.SrcKind = skGitHost;
end;

function SplitOwnerRepo(const ASlug: string;
  out AUser, ARepo: string): Boolean;
var
  Slash: Integer;
begin
  Slash := Pos('/', ASlug);
  Result := (Slash > 1) and (Slash < Length(ASlug));
  if not Result then Exit;
  AUser := Copy(ASlug, 1, Slash - 1);
  ARepo := Copy(ASlug, Slash + 1, MaxInt);
end;

function RenderURLTemplate(const ATemplate, AUser, ARepo,
  AResolvedRef: string): string;
begin
  Result := StringReplace(ATemplate, PLACEHOLDER_USER, AUser, [rfReplaceAll]);
  Result := StringReplace(Result, PLACEHOLDER_REPOSITORY, ARepo, [rfReplaceAll]);
  Result := StringReplace(Result, PLACEHOLDER_REF, AResolvedRef, [rfReplaceAll]);
end;

function GitHostRepoURL(const ADep: TDependency;
  const ACustomSources: TCustomSourceArray): string;
var
  Custom: TCustomSource;
  User, RepoName: string;
begin
  Result := '';
  if ADep.SrcKind <> skGitHost then Exit;
  case ADep.SrcHost of
    hkGitHub, hkGitLab, hkBitbucket:
      Result := BuiltInForgeOrigin(ADep.SrcHost) + ADep.SrcLocator + '.git';
    hkCustom:
    begin
      if not FindCustomSource(ACustomSources, ADep.SrcHostName, Custom) then
        raise EManifestError.CreateFmt(
          'dependency "%s" uses custom prefix "%s:" but no [sources.%s] '
          + 'table is declared in %s',
          [ADep.Name, ADep.SrcHostName, ADep.SrcHostName, MANIFEST_FILE]);
      if not SplitOwnerRepo(ADep.SrcLocator, User, RepoName) then
        raise EManifestError.CreateFmt(
          'dependency "%s": custom source locator "%s" must be '
          + '"user/repository" shape', [ADep.Name, ADep.SrcLocator]);
      Result := RenderURLTemplate(Custom.GitTemplate, User, RepoName, '');
    end;
  else
    Result := '';
  end;
end;

function HighestSemverTag(const ARefs: TGitRefArray;
  out ARefName, AVersion, AObject: string): Boolean;
var
  i: Integer;
  Candidate: string;
begin
  Result := False;
  ARefName := '';
  AVersion := '';
  AObject := '';
  for i := 0 to High(ARefs) do
  begin
    if ARefs[i].Kind <> rkTag then Continue;
    Candidate := StripVersionPrefix(ARefs[i].Name);
    if Valid(Candidate, DefaultSemverOptions) = '' then Continue;
    if (not Result)
       or (Compare(Candidate, AVersion, DefaultSemverOptions) > 0) then
    begin
      ARefName := ARefs[i].Name;
      AVersion := Candidate;
      AObject := ARefs[i].SHA;
      Result := True;
    end;
  end;
end;

function ClassifyOutdatedStatus(const ALocked,
  ALatest: string): TOutdatedStatus;
var
  LockedVersion, LatestVersion: string;
begin
  LockedVersion := StripVersionPrefix(ALocked);
  LatestVersion := StripVersionPrefix(ALatest);
  if LatestVersion = '' then Exit(ousCurrent);
  if LockedVersion = '' then
  begin
    if Valid(LatestVersion, DefaultSemverOptions) = '' then
      Exit(ousNewer);
    Exit(ousMajor);
  end;
  if (Valid(LockedVersion, DefaultSemverOptions) = '')
     or (Valid(LatestVersion, DefaultSemverOptions) = '') then
  begin
    if SameText(LockedVersion, LatestVersion)
       or SameText(ALocked, ALatest) then
      Exit(ousCurrent);
    Exit(ousNewer);
  end;
  if Compare(LatestVersion, LockedVersion, DefaultSemverOptions) <= 0 then
    Exit(ousCurrent);
  if MajorOf(LatestVersion, DefaultSemverOptions)
     <> MajorOf(LockedVersion, DefaultSemverOptions) then
    Exit(ousMajor);
  if (MajorOf(LockedVersion, DefaultSemverOptions) = 0)
     and (MinorOf(LatestVersion, DefaultSemverOptions)
       <> MinorOf(LockedVersion, DefaultSemverOptions)) then
    Exit(ousMajor);
  Result := ousNewer;
end;

function ConstraintSatisfiesLatest(const AConstraint: string;
  AKind: TVersionKind; const ALatest, ALatestRef: string): Boolean;
var
  LatestVersion: string;
begin
  LatestVersion := StripVersionPrefix(ALatest);
  if LatestVersion = '' then Exit(False);
  case AKind of
    vkSemverRange:
      Result := (Valid(LatestVersion, DefaultSemverOptions) <> '')
        and (ValidRange(AConstraint, DefaultSemverOptions) <> '')
        and Satisfies(LatestVersion, AConstraint, DefaultSemverOptions);
    vkSemverExact:
      Result := SameText(StripVersionPrefix(AConstraint), LatestVersion);
    vkLiteralTag:
      Result := (AConstraint = ALatestRef)
        or SameText(StripVersionPrefix(AConstraint), LatestVersion);
    vkCommitSha, vkNone:
      Result := False;
  else
    Result := False;
  end;
end;

function BumpConstraint(const AConstraint: string; AKind: TVersionKind;
  const ALatest, ALatestRef: string): string;
var
  LatestVersion: string;
begin
  LatestVersion := StripVersionPrefix(ALatest);
  if LatestVersion = '' then
  begin
    if ALatestRef <> '' then Exit(ALatestRef);
    Exit(AConstraint);
  end;
  if (AConstraint <> '') and (AConstraint[1] = '^') then
    Exit('^' + LatestVersion);
  if (AConstraint <> '') and (AConstraint[1] = '~') then
    Exit('~' + LatestVersion);
  if AKind = vkSemverExact then Exit(LatestVersion);
  if AKind = vkSemverRange then Exit('^' + LatestVersion);
  if ALatestRef <> '' then Exit(ALatestRef);
  Result := LatestVersion;
end;

function OutdatedStatusName(AStatus: TOutdatedStatus): string;
begin
  case AStatus of
    ousCurrent: Result := 'current';
    ousNewer  : Result := 'newer';
    ousMajor  : Result := 'major';
    ousAhead  : Result := 'ahead';
    ousUnknown: Result := 'unknown';
  else
    Result := 'current';
  end;
end;

function FindLockVersion(const ALock: TResolvedArray;
  const AName: string): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(ALock) do
    if SameText(ALock[i].Name, AName) then
      Exit(ALock[i].Version);
end;

{ The manifest asks for a version, so SemVer orders it against a tag. }
function AsksForVersion(const ADep: TDependency): Boolean;
begin
  case ADep.VersionKind of
    vkSemverRange, vkSemverExact: Result := True;
    vkLiteralTag: Result := Valid(StripVersionPrefix(ADep.VersionSpec),
      DefaultSemverOptions) <> '';
  else
    Result := False;
  end;
end;

{ A version request compares the locked version, and also the request itself:
  a missing or stale lock must not turn a newer request into an older one. }
function VersionStatus(const ADep: TDependency; const ALocked,
  ALatest: string): TOutdatedStatus;
var LockedVersion, Request, LowestVersion: string;
begin
  LockedVersion := StripVersionPrefix(ALocked);
  Request := StripVersionPrefix(ADep.VersionSpec);
  LowestVersion := MinVersion(Request, DefaultSemverOptions);
  if (LowestVersion <> '')
     and not Satisfies(ALatest, Request, DefaultSemverOptions)
     and (Compare(LowestVersion, ALatest, DefaultSemverOptions) > 0) then
    Exit(ousAhead);
  if (Valid(LockedVersion, DefaultSemverOptions) <> '')
     and (Compare(LockedVersion, ALatest, DefaultSemverOptions) > 0) then
    Exit(ousAhead);
  Result := ClassifyOutdatedStatus(ALocked, ALatest);
end;

{ The commit a pin stands for. A commit pin names it. A tag is what the lock
  installed, or what the host advertises when the lock has no such ref. A
  branch pin follows its branch, so the advertised tip counts even when the
  lock is older. }
function PinnedCommit(const ADep: TDependency; const ALock: TResolvedArray;
  const ARefs: TGitRefArray): string;
var
  i: Integer;
  Branch, Locked, LockedKind, Tag: string;
begin
  if (ADep.VersionKind = vkCommitSha)
     and (Length(ADep.VersionSpec) = 40) then
    Exit(ADep.VersionSpec);
  if ADep.VersionKind <> vkLiteralTag then Exit('');
  Branch := '';
  Locked := '';
  LockedKind := '';
  Tag := '';
  for i := 0 to High(ALock) do
    if SameText(ALock[i].Name, ADep.Name)
       and (ALock[i].Version = ADep.VersionSpec) then
    begin
      Locked := ALock[i].CommitSHA;
      LockedKind := ALock[i].RefKind;
    end;
  for i := 0 to High(ARefs) do
    if ARefs[i].Name = ADep.VersionSpec then
      if ARefs[i].Kind = rkBranch then Branch := ARefs[i].SHA
      else if ARefs[i].PeeledSHA <> '' then Tag := ARefs[i].PeeledSHA
      else Tag := ARefs[i].SHA;
  { A tag wins over a branch of the same name, as it does in resolution,
    unless the lock says that the pin is the branch. }
  if (Branch <> '') and ((Tag = '') or (LockedKind = RefKindBranch)) then
    Exit(Branch);
  if Locked <> '' then Exit(Locked);
  Result := Tag;
end;

{ Text a host may have sent, safe for a terminal and for JSON. }
function PlainText(const AText: string): string;
const MAX_LENGTH = 300;
var i: Integer;
begin
  Result := Copy(AText, 1, MAX_LENGTH);
  for i := 1 to Length(Result) do
    if not (Result[i] in [#32..#126]) then Result[i] := '?';
end;

{ A commit or a ref whose name is not a version has no SemVer order, so the
  repository's history decides. }
procedure CompareHistory(var AEntry: TOutdatedEntry; const ACommit, ARepoURL,
  ATagObject: string; const AOptions: THTTPRequestOptions;
  const ACompareCommits: TCompareCommitsFn);
var Order: TGitCommitOrder;
begin
  AEntry.Status := ousUnknown;
  if ACommit = '' then
  begin
    if AEntry.Kind = vkCommitSha then
      AEntry.Reason := 'the pin is not a full 40-character commit id'
    else
      AEntry.Reason := 'the repository has no such branch or tag';
    Exit;
  end;
  try
    if Assigned(ACompareCommits) then
      Order := ACompareCommits(ARepoURL, ACommit, ATagObject, AOptions)
    else
      Order := CompareCommits(ARepoURL, ACommit, ATagObject, AOptions);
  except
    on E: EGitProtocolError do
    begin
      AEntry.Reason := PlainText(E.Message);
      Exit;
    end;
  end;
  case Order of
    gcoSame: AEntry.Status := ousCurrent;
    gcoAhead: AEntry.Status := ousAhead;
    gcoBehind:
      AEntry.Status := ClassifyOutdatedStatus(AEntry.Locked, AEntry.Latest);
    gcoDiverged:
      AEntry.Reason := 'neither commit is in the other''s history';
  end;
end;

function CollectOutdated(const AManifest: TManifest;
  const ALock: TResolvedArray; const AListRefs: TListRemoteRefsFn;
  const ACompareCommits: TCompareCommitsFn): TOutdatedEntryArray;
var
  i, N: Integer;
  Refs: TGitRefArray;
  Entry: TOutdatedEntry;
  RepoURL, LatestRef, LatestVersion, LatestObject: string;
  FetchOptions: THTTPRequestOptions;
begin
  SetLength(Result, 0);
  N := 0;
  for i := 0 to High(AManifest.Deps) do
  begin
    if not IsUpdatableSource(AManifest.Deps[i]) then Continue;
    Entry := Default(TOutdatedEntry);
    Entry.Dep := AManifest.Deps[i];
    Entry.Name := AManifest.Deps[i].Name;
    Entry.Source := AManifest.Deps[i].SrcOriginal;
    Entry.Locator := AManifest.Deps[i].SrcLocator;
    Entry.Constraint := AManifest.Deps[i].VersionSpec;
    Entry.Kind := AManifest.Deps[i].VersionKind;
    Entry.Locked := FindLockVersion(ALock, Entry.Name);
    RepoURL := GitHostRepoURL(AManifest.Deps[i], AManifest.CustomSources);
    if RepoURL = '' then Continue;
    FetchOptions := DependencyFetchOptions(AManifest.Deps[i],
      AManifest.CustomSources, DefaultHTTPRequestOptions);
    if Assigned(AListRefs) then
      Refs := AListRefs(RepoURL, FetchOptions)
    else
      Refs := ListRemoteRefs(RepoURL, FetchOptions);
    if not HighestSemverTag(Refs, LatestRef, LatestVersion,
         LatestObject) then Continue;
    Entry.LatestRef := LatestRef;
    Entry.Latest := LatestVersion;
    if AsksForVersion(Entry.Dep) then
      Entry.Status := VersionStatus(Entry.Dep, Entry.Locked, LatestVersion)
    else
      CompareHistory(Entry, PinnedCommit(Entry.Dep, ALock, Refs), RepoURL,
        LatestObject, FetchOptions, ACompareCommits);
    SetLength(Result, N + 1);
    Result[N] := Entry;
    Inc(N);
  end;
end;

function HasUpdate(const AEntry: TOutdatedEntry): Boolean;
begin
  Result := AEntry.Status in [ousNewer, ousMajor];
end;

function HasUpdates(const AEntries: TOutdatedEntryArray): Boolean;
var
  i: Integer;
begin
  for i := 0 to High(AEntries) do
    if HasUpdate(AEntries[i]) then Exit(True);
  Result := False;
end;

function KeptReason(const AEntry: TOutdatedEntry): string;
begin
  case AEntry.Status of
    ousAhead:
      Result := Format('%s is ahead of %s',
        [AEntry.Constraint, AEntry.LatestRef]);
    ousUnknown:
      Result := Format('%s cannot be ordered against %s: %s',
        [AEntry.Constraint, AEntry.LatestRef, AEntry.Reason]);
  else
    Result := '';
  end;
end;

function FilterNamedEntries(const AEntries: TOutdatedEntryArray;
  const ANames: array of string): TOutdatedEntryArray;
var
  i, j, N: Integer;
  Found: Boolean;
begin
  SetLength(Result, 0);
  N := 0;
  for i := 0 to High(ANames) do
  begin
    Found := False;
    for j := 0 to High(AEntries) do
      if SameText(AEntries[j].Name, ANames[i]) then
      begin
        SetLength(Result, N + 1);
        Result[N] := AEntries[j];
        Inc(N);
        Found := True;
        Break;
      end;
    if not Found then
      raise EManifestError.CreateFmt(
        'no updatable git-host dependency named "%s"', [ANames[i]]);
  end;
end;

function PadRight(const S: string; AWidth: Integer): string;
begin
  Result := S;
  while Length(Result) < AWidth do
    Result := Result + ' ';
end;

function FormatOutdatedTable(const AEntries: TOutdatedEntryArray): string;
var
  i: Integer;
  Widths: array[0..4] of Integer;
  Headers: array[0..4] of string;
  Cells: array of array[0..4] of string;
  Line: string;

  procedure Consider(ACol: Integer; const AText: string);
  begin
    if Length(AText) > Widths[ACol] then Widths[ACol] := Length(AText);
  end;

begin
  if Length(AEntries) = 0 then
    Exit('No updatable git-host dependencies.' + #10);

  Headers[0] := 'NAME';
  Headers[1] := 'CONSTRAINT';
  Headers[2] := 'LOCKED';
  Headers[3] := 'LATEST';
  Headers[4] := 'STATUS';
  for i := 0 to 4 do Widths[i] := Length(Headers[i]);
  SetLength(Cells, Length(AEntries));
  for i := 0 to High(AEntries) do
  begin
    Cells[i][0] := AEntries[i].Name;
    Cells[i][1] := AEntries[i].Constraint;
    Cells[i][2] := AEntries[i].Locked;
    Cells[i][3] := AEntries[i].Latest;
    Cells[i][4] := OutdatedStatusName(AEntries[i].Status);
    Consider(0, Cells[i][0]);
    Consider(1, Cells[i][1]);
    Consider(2, Cells[i][2]);
    Consider(3, Cells[i][3]);
    Consider(4, Cells[i][4]);
  end;

  Line := PadRight(Headers[0], Widths[0]) + '  '
    + PadRight(Headers[1], Widths[1]) + '  '
    + PadRight(Headers[2], Widths[2]) + '  '
    + PadRight(Headers[3], Widths[3]) + '  '
    + Headers[4];
  Result := Line + #10;
  for i := 0 to High(AEntries) do
  begin
    Line := PadRight(Cells[i][0], Widths[0]) + '  '
      + PadRight(Cells[i][1], Widths[1]) + '  '
      + PadRight(Cells[i][2], Widths[2]) + '  '
      + PadRight(Cells[i][3], Widths[3]) + '  '
      + Cells[i][4];
    Result := Result + Line + #10;
  end;
  for i := 0 to High(AEntries) do
    if AEntries[i].Status = ousUnknown then
      Result := Result + AEntries[i].Name + ' stays: '
        + KeptReason(AEntries[i]) + #10;
end;

function JSONEscape(const AValue: string): string;
var
  i: Integer;
  ValueByte: Byte;
begin
  Result := '"';
  for i := 1 to Length(AValue) do
  begin
    ValueByte := Byte(AValue[i]);
    case AValue[i] of
      '"': Result := Result + '\"';
      '\': Result := Result + '\\';
      #8: Result := Result + '\b';
      #9: Result := Result + '\t';
      #10: Result := Result + '\n';
      #12: Result := Result + '\f';
      #13: Result := Result + '\r';
    else
      if ValueByte < 32 then
        Result := Result + '\u00' + IntToHex(ValueByte, 2)
      else
        Result := Result + AValue[i];
    end;
  end;
  Result := Result + '"';
end;

{ Version 1 of the report says what to do in `status`: a pin that stays needs
  no update, so it is `current` there and `kept` says why it stays. }
function FormatOutdatedJSON(const AEntries: TOutdatedEntryArray): string;
var
  i: Integer;
  Status, Kept: string;
begin
  Result := '{"schema":"' + PROGRAM_NAME + '.outdated","version":1,"packages":[';
  for i := 0 to High(AEntries) do
  begin
    if i > 0 then Result := Result + ',';
    Status := OutdatedStatusName(AEntries[i].Status);
    Kept := '';
    if AEntries[i].Status in [ousAhead, ousUnknown] then
    begin
      Kept := Status;
      Status := OutdatedStatusName(ousCurrent);
    end;
    Result := Result + '{"name":' + JSONEscape(AEntries[i].Name)
      + ',"source":' + JSONEscape(AEntries[i].Source)
      + ',"locator":' + JSONEscape(AEntries[i].Locator)
      + ',"constraint":' + JSONEscape(AEntries[i].Constraint)
      + ',"locked":' + JSONEscape(AEntries[i].Locked)
      + ',"latest":' + JSONEscape(AEntries[i].Latest)
      + ',"latestRef":' + JSONEscape(AEntries[i].LatestRef)
      + ',"status":' + JSONEscape(Status)
      + ',"kept":' + JSONEscape(Kept)
      + ',"reason":' + JSONEscape(AEntries[i].Reason)
      + '}';
  end;
  Result := Result + ']}'#10;
end;

end.

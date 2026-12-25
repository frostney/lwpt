{ LWPT.DependencyUpdate.Test — constraint comparison, skip rules, and
  mocked remote-tag collection (ADR-0039). No network. }
program LWPT.DependencyUpdate.Test;

{$I Shared.inc}

uses
  SysUtils,

  HTTPClient,
  LWPT.Core,
  LWPT.DependencyUpdate,
  LWPT.GitProtocol,
  LWPT.Install,
  LWPT.Manifest,
  TestingPascalLibrary;

type
  TConstraintSuite = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestCaretInsideRangeIsCurrentWhenLockedMatchesLatest;
    procedure TestPatchInsideCaretIsNewer;
    procedure TestMajorOutsideCaretIsMajor;
    procedure TestZeroMinorBumpIsMajor;
    procedure TestLiteralNonSemverEqualityIsCurrent;
    procedure TestEmptyLockedWithLatestIsMajor;
  end;

  TSkipSuite = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestWorkspaceAndLocalAreNotUpdatable;
    procedure TestGitHostIsUpdatable;
    procedure TestCollectSkipsWorkspaceLocalAndURL;
  end;

  TBumpSuite = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestPreservesCaretAndTilde;
    procedure TestExactBecomesLatest;
    procedure TestOtherRangeBecomesCaret;
    procedure TestConstraintSatisfiesUsesSemverRange;
  end;

  TMockRefsSuite = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestHighestTagStripsVPrefix;
    procedure TestCollectUsesInjectedRefs;
    procedure TestFilterUnknownNameFails;
    procedure TestJSONAndTableAreDeterministic;
  end;

  { A pin is never moved to an older revision (ADR-0077). }
  TPinOrderSuite = class(TTestSuite)
  private
    function Entry(const ASpec: string; const ALock: TResolvedArray):
      TOutdatedEntry;
    function Status(const ASpec, ALocked: string): string;
  public
    procedure SetupTests; override;
    procedure TestVersionRequestAheadStays;
    procedure TestStaleLockDoesNotMoveARequestBack;
    procedure TestHistoryOrdersCommitsAndNamedRefs;
    procedure TestTagPinUsesTheAdvertisedCommit;
    procedure TestBranchPinUsesTheBranchTip;
    procedure TestUnknownOrderKeepsThePinWithAReason;
  end;

function GitDep(const AName, ASource, ASpec: string): TDependency;
begin
  Result := Default(TDependency);
  Result.Name := AName;
  ParseBareDepString(ASource + '@' + ASpec, nil, Result);
  Result.Name := AName;
end;

function LocalDep(const AName, APath: string): TDependency;
begin
  Result := Default(TDependency);
  Result.Name := AName;
  ParseBareDepString(APath, nil, Result);
  Result.Name := AName;
end;

function WorkspaceDep(const AName: string): TDependency;
begin
  Result := Default(TDependency);
  Result.Name := AName;
  Result.SrcOriginal := 'workspace:auto';
  Result.SrcKind := skWorkspace;
  Result.VersionSpec := 'auto';
  Result.VersionKind := vkNone;
end;

function LockEntry(const AName, AVersion: string): TResolved;
begin
  Result := Default(TResolved);
  Result.Name := AName;
  Result.Version := AVersion;
end;

function Tag(const AName, ASHA: string): TGitRef;
begin
  Result := Default(TGitRef);
  Result.Kind := rkTag;
  Result.Name := AName;
  Result.SHA := ASHA;
end;

var
  { The destination policy the last mocked ref listing was asked to use. }
  LastListOptions: THTTPRequestOptions;

function MockLeafRefs(const ARepoURL: string;
  const AOptions: THTTPRequestOptions): TGitRefArray;
begin
  LastListOptions := AOptions;
  SetLength(Result, 0);
  if Pos('leaf', ARepoURL) > 0 then
  begin
    SetLength(Result, 3);
    Result[0] := Tag('v0.6.0', StringOfChar('a', 40));
    Result[1] := Tag('v0.6.1', StringOfChar('b', 40));
    Result[2] := Tag('v0.7.0', StringOfChar('c', 40));
  end
  else if Pos('widget', ARepoURL) > 0 then
  begin
    SetLength(Result, 2);
    Result[0] := Tag('v1.2.0', StringOfChar('d', 40));
    Result[1] := Tag('v1.2.3', StringOfChar('e', 40));
  end;
end;

procedure TConstraintSuite.TestCaretInsideRangeIsCurrentWhenLockedMatchesLatest;
begin
  Expect<Integer>(Ord(ClassifyOutdatedStatus('0.6.1', '0.6.1')))
    .ToBe(Ord(ousCurrent));
  Expect<Integer>(Ord(ClassifyOutdatedStatus('v1.2.3', '1.2.3')))
    .ToBe(Ord(ousCurrent));
end;

procedure TConstraintSuite.TestPatchInsideCaretIsNewer;
begin
  Expect<Integer>(Ord(ClassifyOutdatedStatus('1.2.0', '1.2.3')))
    .ToBe(Ord(ousNewer));
  Expect<Integer>(Ord(ClassifyOutdatedStatus('1.2.0', '1.3.0')))
    .ToBe(Ord(ousNewer));
end;

procedure TConstraintSuite.TestMajorOutsideCaretIsMajor;
begin
  Expect<Integer>(Ord(ClassifyOutdatedStatus('1.9.0', '2.0.0')))
    .ToBe(Ord(ousMajor));
end;

procedure TConstraintSuite.TestZeroMinorBumpIsMajor;
begin
  Expect<Integer>(Ord(ClassifyOutdatedStatus('0.6.1', '0.7.0')))
    .ToBe(Ord(ousMajor));
  Expect<Integer>(Ord(ClassifyOutdatedStatus('0.6.1', '0.6.2')))
    .ToBe(Ord(ousNewer));
end;

procedure TConstraintSuite.TestLiteralNonSemverEqualityIsCurrent;
begin
  Expect<Integer>(Ord(ClassifyOutdatedStatus('stable', 'stable')))
    .ToBe(Ord(ousCurrent));
  Expect<Integer>(Ord(ClassifyOutdatedStatus('stable', 'next')))
    .ToBe(Ord(ousNewer));
end;

procedure TConstraintSuite.TestEmptyLockedWithLatestIsMajor;
begin
  Expect<Integer>(Ord(ClassifyOutdatedStatus('', '1.0.0')))
    .ToBe(Ord(ousMajor));
end;

procedure TConstraintSuite.SetupTests;
begin
  Test('locked matching latest is current',
    TestCaretInsideRangeIsCurrentWhenLockedMatchesLatest);
  Test('same-major newer tag is newer', TestPatchInsideCaretIsNewer);
  Test('major bump is major', TestMajorOutsideCaretIsMajor);
  Test('0.x minor bump is major', TestZeroMinorBumpIsMajor);
  Test('non-semver tags compare as text', TestLiteralNonSemverEqualityIsCurrent);
  Test('missing lock with a latest tag is major',
    TestEmptyLockedWithLatestIsMajor);
end;

procedure TSkipSuite.TestWorkspaceAndLocalAreNotUpdatable;
begin
  Expect<Boolean>(IsUpdatableSource(WorkspaceDep('testing'))).ToBe(False);
  Expect<Boolean>(IsUpdatableSource(LocalDep('leaf', './vendor/leaf'))).ToBe(False);
  Expect<Boolean>(IsUpdatableSource(LocalDep('abs', '/tmp/leaf'))).ToBe(False);
end;

procedure TSkipSuite.TestGitHostIsUpdatable;
begin
  Expect<Boolean>(IsUpdatableSource(GitDep('leaf', 'acme/leaf', '^0.6.0')))
    .ToBe(True);
  Expect<Boolean>(IsUpdatableSource(GitDep('leaf', 'gitlab:acme/leaf', '^1.0.0')))
    .ToBe(True);
end;

procedure TSkipSuite.TestCollectSkipsWorkspaceLocalAndURL;
var
  Manifest: TManifest;
  Lock: TResolvedArray;
  Entries: TOutdatedEntryArray;
begin
  Manifest := Default(TManifest);
  SetLength(Manifest.Deps, 4);
  Manifest.Deps[0] := WorkspaceDep('testing');
  Manifest.Deps[1] := LocalDep('cli', './packages/cli');
  Manifest.Deps[2] := GitDep('leaf', 'acme/leaf', '^0.6.0');
  Manifest.Deps[3] := Default(TDependency);
  Manifest.Deps[3].Name := 'dist';
  ParseBareDepString('https://example.com/dist.tar.gz', nil, Manifest.Deps[3]);
  Manifest.Deps[3].Name := 'dist';
  SetLength(Lock, 1);
  Lock[0] := LockEntry('leaf', 'v0.6.1');
  LastListOptions := Default(THTTPRequestOptions);
  Entries := CollectOutdated(Manifest, Lock, @MockLeafRefs);
  Expect<Integer>(Length(Entries)).ToBe(1);
  Expect<string>(Entries[0].Name).ToBe('leaf');
  Expect<string>(Entries[0].Latest).ToBe('0.7.0');
  Expect<Integer>(Ord(Entries[0].Status)).ToBe(Ord(ousMajor));
  { outdated/update list refs under the same destination policy as install
    (ADR-0048): the forge's own hosts, https on every hop, no private
    address. }
  Expect<Boolean>(LastListOptions.Destination.RequireHTTPS).ToBe(True);
  Expect<Boolean>(LastListOptions.Destination.PrivateAddressPolicy = papDeny)
    .ToBe(True);
  Expect<Integer>(Length(LastListOptions.Destination.AllowedHosts)).ToBe(2);
  Expect<string>(LastListOptions.Destination.AllowedHosts[0])
    .ToBe('github.com');
end;

procedure TSkipSuite.SetupTests;
begin
  Test('workspace and local sources are not updatable',
    TestWorkspaceAndLocalAreNotUpdatable);
  Test('git-host sources are updatable', TestGitHostIsUpdatable);
  Test('collect skips workspace, local, and URL deps',
    TestCollectSkipsWorkspaceLocalAndURL);
end;

procedure TBumpSuite.TestPreservesCaretAndTilde;
begin
  Expect<string>(BumpConstraint('^0.6.0', vkSemverRange, '0.7.0', 'v0.7.0'))
    .ToBe('^0.7.0');
  Expect<string>(BumpConstraint('~1.2.0', vkSemverRange, '1.3.0', 'v1.3.0'))
    .ToBe('~1.3.0');
end;

procedure TBumpSuite.TestExactBecomesLatest;
begin
  Expect<string>(BumpConstraint('1.2.0', vkSemverExact, '1.2.3', 'v1.2.3'))
    .ToBe('1.2.3');
end;

procedure TBumpSuite.TestOtherRangeBecomesCaret;
begin
  Expect<string>(BumpConstraint('>=1.0.0 <2.0.0', vkSemverRange, '2.0.0',
    'v2.0.0')).ToBe('^2.0.0');
end;

procedure TBumpSuite.TestConstraintSatisfiesUsesSemverRange;
begin
  Expect<Boolean>(ConstraintSatisfiesLatest('^0.6.0', vkSemverRange,
    '0.6.2', 'v0.6.2')).ToBe(True);
  Expect<Boolean>(ConstraintSatisfiesLatest('^0.6.0', vkSemverRange,
    '0.7.0', 'v0.7.0')).ToBe(False);
  Expect<Boolean>(ConstraintSatisfiesLatest('1.2.3', vkSemverExact,
    '1.2.3', 'v1.2.3')).ToBe(True);
end;

procedure TBumpSuite.SetupTests;
begin
  Test('bump keeps a leading caret or tilde', TestPreservesCaretAndTilde);
  Test('exact specs become the latest version', TestExactBecomesLatest);
  Test('other ranges rewrite as caret-latest', TestOtherRangeBecomesCaret);
  Test('constraint satisfaction uses the SemVer range',
    TestConstraintSatisfiesUsesSemverRange);
end;

procedure TMockRefsSuite.TestHighestTagStripsVPrefix;
var
  Refs: TGitRefArray;
  RefName, Version, TagObject: string;
begin
  SetLength(Refs, 3);
  Refs[0] := Tag('v1.0.0', StringOfChar('a', 40));
  Refs[1] := Tag('not-a-version', StringOfChar('b', 40));
  Refs[2] := Tag('v1.4.0', StringOfChar('c', 40));
  Expect<Boolean>(HighestSemverTag(Refs, RefName, Version,
    TagObject)).ToBe(True);
  Expect<string>(RefName).ToBe('v1.4.0');
  Expect<string>(Version).ToBe('1.4.0');
  Expect<string>(TagObject).ToBe(StringOfChar('c', 40));
end;

procedure TMockRefsSuite.TestCollectUsesInjectedRefs;
var
  Manifest: TManifest;
  Lock: TResolvedArray;
  Entries: TOutdatedEntryArray;
begin
  Manifest := Default(TManifest);
  SetLength(Manifest.Deps, 2);
  Manifest.Deps[0] := GitDep('leaf', 'acme/leaf', '^0.6.0');
  Manifest.Deps[1] := GitDep('widget', 'acme/widget', '^1.2.0');
  SetLength(Lock, 2);
  Lock[0] := LockEntry('leaf', 'v0.6.1');
  Lock[1] := LockEntry('widget', 'v1.2.3');
  Entries := CollectOutdated(Manifest, Lock, @MockLeafRefs);
  Expect<Integer>(Length(Entries)).ToBe(2);
  Expect<string>(Entries[0].LatestRef).ToBe('v0.7.0');
  Expect<Integer>(Ord(Entries[0].Status)).ToBe(Ord(ousMajor));
  Expect<string>(Entries[1].Latest).ToBe('1.2.3');
  Expect<Integer>(Ord(Entries[1].Status)).ToBe(Ord(ousCurrent));
  Expect<Boolean>(HasUpdates(Entries)).ToBe(True);
end;

procedure TMockRefsSuite.TestFilterUnknownNameFails;
var
  Manifest: TManifest;
  Entries: TOutdatedEntryArray;
  Raised: Boolean;
begin
  Manifest := Default(TManifest);
  SetLength(Manifest.Deps, 1);
  Manifest.Deps[0] := GitDep('leaf', 'acme/leaf', '^0.6.0');
  Entries := CollectOutdated(Manifest, nil, @MockLeafRefs);
  Raised := False;
  try
    FilterNamedEntries(Entries, ['nope']);
  except
    on E: EManifestError do
      Raised := Pos('nope', E.Message) > 0;
  end;
  Expect<Boolean>(Raised).ToBe(True);
end;

procedure TMockRefsSuite.TestJSONAndTableAreDeterministic;
var
  Manifest: TManifest;
  Lock: TResolvedArray;
  Entries: TOutdatedEntryArray;
  FirstTable, SecondTable, FirstJSON, SecondJSON: string;
begin
  Manifest := Default(TManifest);
  SetLength(Manifest.Deps, 1);
  Manifest.Deps[0] := GitDep('widget', 'acme/widget', '^1.2.0');
  SetLength(Lock, 1);
  Lock[0] := LockEntry('widget', 'v1.2.0');
  Entries := CollectOutdated(Manifest, Lock, @MockLeafRefs);
  FirstTable := FormatOutdatedTable(Entries);
  SecondTable := FormatOutdatedTable(Entries);
  FirstJSON := FormatOutdatedJSON(Entries);
  SecondJSON := FormatOutdatedJSON(Entries);
  Expect<string>(FirstTable).ToBe(SecondTable);
  Expect<string>(FirstJSON).ToBe(SecondJSON);
  Expect<string>(FormatOutdatedJSON(nil)).ToBe('{"schema":"' + PROGRAM_NAME
    + '.outdated","version":1,"packages":[]}'#10);
  Expect<Boolean>(Pos('"status":"newer"', FirstJSON) > 0).ToBe(True);
  Expect<Boolean>(Pos('widget', FirstTable) > 0).ToBe(True);
end;

procedure TMockRefsSuite.SetupTests;
begin
  Test('highest SemVer tag ignores non-version tags',
    TestHighestTagStripsVPrefix);
  Test('collect uses the injected ref list', TestCollectUsesInjectedRefs);
  Test('filtering an unknown name is an error', TestFilterUnknownNameFails);
  Test('human and JSON reports are deterministic',
    TestJSONAndTableAreDeterministic);
end;

var
  ComparedCommit, ComparedTag: string;
  MockOrder: TGitCommitOrder;
  MockError: string;

function MockCompare(const ARepoURL, ACommit, ATagObject: string;
  const AOptions: THTTPRequestOptions): TGitCommitOrder;
begin
  ComparedCommit := ACommit;
  ComparedTag := ATagObject;
  if MockError <> '' then raise EGitReachabilityError.Create(MockError);
  Result := MockOrder;
end;

{ The latest tag of widget is v1.2.3. }
function MockPinRefs(const ARepoURL: string;
  const AOptions: THTTPRequestOptions): TGitRefArray;
begin
  Result := MockLeafRefs(ARepoURL, AOptions);
  SetLength(Result, 5);
  Result[4] := Tag('main', StringOfChar('6', 40));
  Result[4].Kind := rkBranch;
  Result[2] := Tag('nightly', StringOfChar('1', 40));
  Result[2].PeeledSHA := StringOfChar('2', 40);
  Result[3] := Tag('nightly', StringOfChar('3', 40));
  Result[3].Kind := rkBranch;
end;

function TPinOrderSuite.Entry(const ASpec: string;
  const ALock: TResolvedArray): TOutdatedEntry;
var Manifest: TManifest; Entries: TOutdatedEntryArray;
begin
  Manifest := Default(TManifest);
  SetLength(Manifest.Deps, 1);
  Manifest.Deps[0] := GitDep('widget', 'acme/widget', ASpec);
  ComparedCommit := '';
  ComparedTag := '';
  Entries := CollectOutdated(Manifest, ALock, @MockPinRefs, @MockCompare);
  Expect<Integer>(Length(Entries)).ToBe(1);
  Result := Entries[0];
end;

function TPinOrderSuite.Status(const ASpec, ALocked: string): string;
var Lock: TResolvedArray;
begin
  Lock := nil;
  if ALocked <> '' then
  begin
    SetLength(Lock, 1);
    Lock[0] := LockEntry('widget', ALocked);
    Lock[0].CommitSHA := StringOfChar('4', 40);
  end;
  Result := OutdatedStatusName(Entry(ASpec, Lock).Status);
end;

procedure TPinOrderSuite.TestVersionRequestAheadStays;
begin
  Expect<string>(Status('1.3.0-rc.1', '1.3.0-rc.1')).ToBe('ahead');
  Expect<string>(Status('v1.3.0-rc.1', 'v1.3.0-rc.1')).ToBe('ahead');
  Expect<string>(Status('^1.3.0', 'v1.3.0')).ToBe('ahead');
  Expect<string>(Status('>=1.0.0', '1.3.0-rc.1')).ToBe('ahead');
  Expect<string>(Status('1.2.3', 'v1.2.3')).ToBe('current');
  Expect<string>(Status('1.2.3-rc.1', '1.2.3-rc.1')).ToBe('newer');
  { No version comparison asks the host for history. }
  Expect<string>(ComparedTag).ToBe('');
end;

procedure TPinOrderSuite.TestStaleLockDoesNotMoveARequestBack;
begin
  Expect<string>(Status('1.3.0-rc.1', 'v1.2.0')).ToBe('ahead');
  Expect<string>(Status('^1.3.0', '')).ToBe('ahead');
  Expect<string>(Status('^1.2.0', '')).ToBe('major');
end;

procedure TPinOrderSuite.TestHistoryOrdersCommitsAndNamedRefs;
var Pin: string;
begin
  Pin := StringOfChar('5', 40);
  MockError := '';
  MockOrder := gcoAhead;
  { The lock still holds an earlier release; the pin decides. }
  Expect<string>(Status(Pin, 'v1.2.0')).ToBe('ahead');
  Expect<string>(ComparedCommit).ToBe(Pin);
  Expect<string>(ComparedTag).ToBe(StringOfChar('e', 40));
  MockOrder := gcoBehind;
  Expect<string>(Status(Pin, Pin)).ToBe('newer');
  MockOrder := gcoSame;
  Expect<string>(Status(Pin, Pin)).ToBe('current');
  MockOrder := gcoAhead;
  Expect<string>(Status('nightly', 'nightly')).ToBe('ahead');
  MockOrder := gcoBehind;
  Expect<string>(Status('nightly', 'nightly')).ToBe('newer');
end;

procedure TPinOrderSuite.TestTagPinUsesTheAdvertisedCommit;
begin
  MockError := '';
  MockOrder := gcoAhead;
  { The lock holds an earlier commit of the tag. The tag counts, not the
    branch of the same name. }
  Status('nightly', 'nightly');
  Expect<string>(ComparedCommit).ToBe(StringOfChar('2', 40));
  Status('nightly', 'v1.2.0');
  Expect<string>(ComparedCommit).ToBe(StringOfChar('2', 40));
  { A ref that the host no longer lists stands for its locked commit. }
  Status('gone', 'gone');
  Expect<string>(ComparedCommit).ToBe(StringOfChar('4', 40));
end;

procedure TPinOrderSuite.TestBranchPinUsesTheBranchTip;
var Lock: TResolvedArray;
begin
  MockError := '';
  MockOrder := gcoAhead;
  { The lock holds an earlier commit of the branch. }
  Status('main', 'main');
  Expect<string>(ComparedCommit).ToBe(StringOfChar('6', 40));
  Expect<string>(Status('main', '')).ToBe('ahead');
  Expect<string>(ComparedCommit).ToBe(StringOfChar('6', 40));
  { A tag of the same name counts only when the lock did not take the
    branch. }
  SetLength(Lock, 1);
  Lock[0] := LockEntry('widget', 'nightly');
  Lock[0].CommitSHA := StringOfChar('4', 40);
  Lock[0].RefKind := RefKindBranch;
  Entry('nightly', Lock);
  Expect<string>(ComparedCommit).ToBe(StringOfChar('3', 40));
  Lock[0].RefKind := RefKindTag;
  Entry('nightly', Lock);
  Expect<string>(ComparedCommit).ToBe(StringOfChar('2', 40));
end;

procedure TPinOrderSuite.TestUnknownOrderKeepsThePinWithAReason;
var Apart, Failed, Missing: TOutdatedEntry; Entries: TOutdatedEntryArray;
begin
  MockError := '';
  MockOrder := gcoDiverged;
  Apart := Entry(StringOfChar('5', 40), nil);
  Expect<string>(OutdatedStatusName(Apart.Status)).ToBe('unknown');
  Expect<Boolean>(HasUpdate(Apart)).ToBe(False);
  Expect<Boolean>(Pos('history', Apart.Reason) > 0).ToBe(True);
  MockError := 'remote'#27'[31m'#10'"refused"'#$C3;
  Failed := Entry(StringOfChar('5', 40), nil);
  MockError := '';
  Expect<string>(OutdatedStatusName(Failed.Status)).ToBe('unknown');
  { Host text reaches the terminal and the JSON report without controls. }
  Expect<string>(Failed.Reason).ToBe('remote?[31m?"refused"?');
  Missing := Entry('stable', nil);
  Expect<Boolean>(Pos('no such branch or tag', Missing.Reason) > 0)
    .ToBe(True);
  SetLength(Entries, 1);
  Entries[0] := Failed;
  Expect<Boolean>(HasUpdates(Entries)).ToBe(False);
  Expect<Boolean>(Pos('widget stays: ' + StringOfChar('5', 40)
    + ' cannot be ordered against v1.2.3: remote',
    FormatOutdatedTable(Entries)) > 0).ToBe(True);
  Expect<Boolean>(Pos('"status":"current","kept":"unknown",'
    + '"reason":"remote?[31m?\"refused\"?"}',
    FormatOutdatedJSON(Entries)) > 0).ToBe(True);
end;

procedure TPinOrderSuite.SetupTests;
begin
  Test('a version request above the latest tag stays',
    TestVersionRequestAheadStays);
  Test('a stale or missing lock does not move a request back',
    TestStaleLockDoesNotMoveARequestBack);
  Test('commit history orders commits and named refs',
    TestHistoryOrdersCommitsAndNamedRefs);
  Test('a tag is compared at its advertised commit',
    TestTagPinUsesTheAdvertisedCommit);
  Test('a branch is compared at its advertised tip',
    TestBranchPinUsesTheBranchTip);
  Test('an unknown order keeps the pin and says why',
    TestUnknownOrderKeepsThePinWithAReason);
end;

begin
  TestRunnerProgram.AddSuite(TConstraintSuite.Create(
    PROJECT_NAME + '.DependencyUpdate: status'));
  TestRunnerProgram.AddSuite(TSkipSuite.Create(
    PROJECT_NAME + '.DependencyUpdate: skip rules'));
  TestRunnerProgram.AddSuite(TBumpSuite.Create(
    PROJECT_NAME + '.DependencyUpdate: constraint bump'));
  TestRunnerProgram.AddSuite(TMockRefsSuite.Create(
    PROJECT_NAME + '.DependencyUpdate: mocked refs'));
  TestRunnerProgram.AddSuite(TPinOrderSuite.Create(
    PROJECT_NAME + '.DependencyUpdate: pin order'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

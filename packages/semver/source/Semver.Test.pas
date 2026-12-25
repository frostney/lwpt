{ Semver.Test — covers the semver paths LWPT's resolver depends on.

  The resolver's correctness rests on three Semver entry points:

    Satisfies(version, range)       — does a concrete version satisfy a range?
    RangeIntersects(rangeA, rangeB) — do two ranges share any version?
    MaxSatisfying(versions, range)  — pick the highest matching version

  All three are part of the LWPT-canonical Semver package (a full
  node-semver port); the basic happy path is covered upstream of this
  test by the port's own internal tests, but the LWPT-relevant edge
  cases (the ones the conflict-detection logic in CheckNodeConstraints
  leans on) warrant their own assertions here. }

program Semver.Test;

{$mode delphi}{$H+}

uses
  SysUtils,

  Semver,
  TestingPascalLibrary;

type
  TSemverHappyPath = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestSatisfiesCaret;
    procedure TestSatisfiesTilde;
    procedure TestSatisfiesExact;
    procedure TestSatisfiesCompleteHyphenRange;
    procedure TestSatisfiesPartialHyphenRange;
    procedure TestHyphenRangesIncludePrereleasesWhenRequested;
    procedure TestPrereleaseExcludedByDefault;
  end;

  TSemverConflictMatrix = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestCaretAndCaretSameMajorIntersect;
    procedure TestCaretAcrossMajorBoundaryDoesNotIntersect;
    procedure TestExactAndCaretWithinIntersect;
    procedure TestExactAndCaretOutsideDoesNotIntersect;
    procedure TestUnionRangeIntersectsWhenEitherBranchOverlaps;
  end;

  TSemverMaxSatisfying = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestPicksHighestInRange;
    procedure TestReturnsEmptyWhenNoneMatch;
    procedure TestIgnoresOutOfRangeVersions;
  end;

  { Expected values are node-semver's. }
  TSemverRangeBounds = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestCaretAndTildeKeepThePrerelease;
    procedure TestPrereleaseRangeAcceptsItsRelease;
    procedure TestMinVersion;
    procedure TestLessThanRange;
    procedure TestIncrementKeepsThePrerelease;
    procedure TestGreaterThanRange;
  end;

{ ───────── helpers ───────── }

function Sat(const AVersion, ARange: string): Boolean;
begin
  Result := Satisfies(AVersion, ARange, DefaultSemverOptions);
end;

function Inter(const ARangeA, ARangeB: string): Boolean;
begin
  Result := RangeIntersects(ARangeA, ARangeB, DefaultSemverOptions);
end;

function PickMax(const AVersions: array of string; const ARange: string): string;
begin
  Result := MaxSatisfying(AVersions, ARange, DefaultSemverOptions);
end;

{ ───────── TSemverHappyPath ───────── }

procedure TSemverHappyPath.TestSatisfiesCaret;
begin
  Expect<Boolean>(Sat('1.2.3', '^1.2.0')).ToBe(True);
  Expect<Boolean>(Sat('1.9.0', '^1.2.0')).ToBe(True);
  Expect<Boolean>(Sat('2.0.0', '^1.2.0')).ToBe(False);
  Expect<Boolean>(Sat('1.1.9', '^1.2.0')).ToBe(False);
end;

procedure TSemverHappyPath.TestSatisfiesTilde;
begin
  Expect<Boolean>(Sat('1.2.5', '~1.2.0')).ToBe(True);
  Expect<Boolean>(Sat('1.3.0', '~1.2.0')).ToBe(False);
  Expect<Boolean>(Sat('1.2.0', '~1.2.0')).ToBe(True);
end;

procedure TSemverHappyPath.TestSatisfiesExact;
begin
  Expect<Boolean>(Sat('1.2.3', '1.2.3')).ToBe(True);
  Expect<Boolean>(Sat('1.2.4', '1.2.3')).ToBe(False);
end;

procedure TSemverHappyPath.TestSatisfiesCompleteHyphenRange;
begin
  Expect<Boolean>(Sat('1.2.3', '1.2.3 - 2.3.4')).ToBe(True);
  Expect<Boolean>(Sat('2.3.4', '1.2.3 - 2.3.4')).ToBe(True);
  Expect<Boolean>(Sat('2.3.5', '1.2.3 - 2.3.4')).ToBe(False);
end;

procedure TSemverHappyPath.TestSatisfiesPartialHyphenRange;
begin
  Expect<Boolean>(Sat('1.2.0', '1.2 - 2.3')).ToBe(True);
  Expect<Boolean>(Sat('2.3.99', '1.2 - 2.3')).ToBe(True);
  Expect<Boolean>(Sat('2.4.0', '1.2 - 2.3')).ToBe(False);
end;

procedure TSemverHappyPath.TestHyphenRangesIncludePrereleasesWhenRequested;
var
  Options: TSemverOptions;
begin
  Options := DefaultSemverOptions;
  Options.IncludePrerelease := True;
  Expect<Boolean>(Satisfies('1.2.3-rc.1', '1.2.3 - 2.3.4', Options)).
    ToBe(True);
  Expect<Boolean>(Satisfies('2.3.4-rc.1', '1.2.3 - 2.3.4', Options)).
    ToBe(True);
  Expect<Boolean>(Satisfies('2.3.5-0', '1.2.3 - 2.3.4', Options)).
    ToBe(False);
  Expect<Boolean>(Satisfies('1.2.0-rc.1', '1.2 - 2.3', Options)).ToBe(True);
  Expect<Boolean>(Satisfies('2.3.99-rc.1', '1.2 - 2.3', Options)).ToBe(True);
  Expect<Boolean>(Satisfies('2.4.0-0', '1.2 - 2.3', Options)).ToBe(False);
end;

procedure TSemverHappyPath.TestPrereleaseExcludedByDefault;
begin
  { With the default options, prereleases on one side of the range do
    not "leak" into satisfaction of a non-prerelease range. The resolver
    relies on this: a manifest range "^1.2.0" should not pull in 2.0.0-rc.1. }
  Expect<Boolean>(Sat('2.0.0-rc.1', '^1.2.0')).ToBe(False);
end;

procedure TSemverHappyPath.SetupTests;
begin
  Test('satisfies caret happy path', TestSatisfiesCaret);
  Test('satisfies tilde happy path', TestSatisfiesTilde);
  Test('satisfies exact match',     TestSatisfiesExact);
  Test('satisfies complete hyphen range', TestSatisfiesCompleteHyphenRange);
  Test('satisfies partial hyphen range', TestSatisfiesPartialHyphenRange);
  Test('hyphen ranges include prereleases only when requested',
    TestHyphenRangesIncludePrereleasesWhenRequested);
  Test('prereleases excluded from non-prerelease ranges by default',
    TestPrereleaseExcludedByDefault);
end;

{ ───────── TSemverConflictMatrix ─────────
  CheckNodeConstraints uses RangeIntersects on every pair of accumulated
  constraints. These tests cover the cases the resolver leans on. }

procedure TSemverConflictMatrix.TestCaretAndCaretSameMajorIntersect;
begin
  { Two callers both want ^1.x — clearly compatible. }
  Expect<Boolean>(Inter('^1.2.0', '^1.5.0')).ToBe(True);
end;

procedure TSemverConflictMatrix.TestCaretAcrossMajorBoundaryDoesNotIntersect;
begin
  { Caller A wants ^1.0, caller B wants ^2.0. FPC's one-version-per-name
    rule turns this into a hard conflict. }
  Expect<Boolean>(Inter('^1.0.0', '^2.0.0')).ToBe(False);
end;

procedure TSemverConflictMatrix.TestExactAndCaretWithinIntersect;
begin
  Expect<Boolean>(Inter('1.2.3', '^1.2.0')).ToBe(True);
end;

procedure TSemverConflictMatrix.TestExactAndCaretOutsideDoesNotIntersect;
begin
  Expect<Boolean>(Inter('1.0.0', '^1.2.0')).ToBe(False);
end;

procedure TSemverConflictMatrix.TestUnionRangeIntersectsWhenEitherBranchOverlaps;
begin
  { Union ranges (||) intersect iff any branch overlaps the other range.
    The resolver doesn't construct union ranges itself, but a dependency
    manifest could declare one, and we must handle the case correctly. }
  Expect<Boolean>(Inter('^1.0.0 || ^3.0.0', '^3.5.0')).ToBe(True);
  Expect<Boolean>(Inter('^1.0.0 || ^3.0.0', '^2.0.0')).ToBe(False);
end;

procedure TSemverConflictMatrix.SetupTests;
begin
  Test('caret + caret same major intersect',
    TestCaretAndCaretSameMajorIntersect);
  Test('caret + caret across major boundary does not intersect',
    TestCaretAcrossMajorBoundaryDoesNotIntersect);
  Test('exact + caret within range intersects',
    TestExactAndCaretWithinIntersect);
  Test('exact + caret outside range does not intersect',
    TestExactAndCaretOutsideDoesNotIntersect);
  Test('union range intersects when either branch overlaps',
    TestUnionRangeIntersectsWhenEitherBranchOverlaps);
end;

{ ───────── TSemverMaxSatisfying ─────────
  Used by the (now-deferred) http registry consumer; also useful when a
  future workstream restores version negotiation. }

procedure TSemverMaxSatisfying.TestPicksHighestInRange;
begin
  Expect<string>(PickMax(['1.0.0', '1.2.0', '1.5.3', '1.9.0'], '^1.2.0'))
    .ToBe('1.9.0');
end;

procedure TSemverMaxSatisfying.TestReturnsEmptyWhenNoneMatch;
begin
  Expect<string>(PickMax(['0.1.0', '0.2.0'], '^1.0.0')).ToBe('');
end;

procedure TSemverMaxSatisfying.TestIgnoresOutOfRangeVersions;
begin
  Expect<string>(PickMax(['0.9.0', '1.0.0', '1.4.0', '2.0.0'], '^1.0.0'))
    .ToBe('1.4.0');
end;

procedure TSemverMaxSatisfying.SetupTests;
begin
  Test('picks highest in range',           TestPicksHighestInRange);
  Test('returns empty when none match',    TestReturnsEmptyWhenNoneMatch);
  Test('ignores out-of-range versions',    TestIgnoresOutOfRangeVersions);
end;

{ ───────── TSemverRangeBounds ───────── }

function Text(const ARange: string): string;
begin
  Result := ValidRange(ARange, DefaultSemverOptions);
end;

function Lowest(const ARange: string): string;
begin
  Result := MinVersion(ARange, DefaultSemverOptions);
end;

function Below(const AVersion, ARange: string): Boolean;
begin
  Result := LessThanRange(AVersion, ARange, DefaultSemverOptions);
end;

function Above(const AVersion, ARange: string): Boolean;
begin
  Result := GreaterThanRange(AVersion, ARange, DefaultSemverOptions);
end;

procedure TSemverRangeBounds.TestCaretAndTildeKeepThePrerelease;
var
  Loose: TSemverOptions;
begin
  Loose := DefaultSemverOptions;
  Loose.Loose := True;
  Expect<string>(ValidRange('^1.5.0-01', Loose)).ToBe('>=1.5.0-1 <2.0.0-0');
  Expect<string>(Text('^1.5.0-01')).ToBe('');
  Expect<string>(Text('^1.5.0-rc.1')).ToBe('>=1.5.0-rc.1 <2.0.0-0');
  Expect<string>(Text('~1.5.0-rc.1')).ToBe('>=1.5.0-rc.1 <1.6.0-0');
  Expect<string>(Text('^0.5.0-rc.1')).ToBe('>=0.5.0-rc.1 <0.6.0-0');
  Expect<string>(Text('^0.0.5-rc.1')).ToBe('>=0.0.5-rc.1 <0.0.6-0');
  Expect<string>(Text('^1.5.0')).ToBe('>=1.5.0 <2.0.0-0');
  Expect<string>(Text('~1.5.0')).ToBe('>=1.5.0 <1.6.0-0');
  { A number too large for a safe integer is valid and compares as one. }
  Expect<string>(Text('^1.5.0-99999999999999999999'))
    .ToBe('>=1.5.0-99999999999999999999 <2.0.0-0');
  Expect<Boolean>(Sat('1.5.0-100000000000000000000',
    '^1.5.0-99999999999999999999')).ToBe(True);
  Expect<Boolean>(Sat('1.5.0-2', '^1.5.0-99999999999999999999')).ToBe(False);
  Expect<Boolean>(Sat('1.5.0-rc', '^1.5.0-99999999999999999999')).ToBe(True);
end;

procedure TSemverRangeBounds.TestPrereleaseRangeAcceptsItsRelease;
begin
  Expect<Boolean>(Sat('1.5.0-rc.1', '^1.5.0-rc.1')).ToBe(True);
  Expect<Boolean>(Sat('1.5.0-rc.2', '^1.5.0-rc.1')).ToBe(True);
  Expect<Boolean>(Sat('1.5.0', '^1.5.0-rc.1')).ToBe(True);
  Expect<Boolean>(Sat('1.5.0-beta', '^1.5.0-rc.1')).ToBe(False);
  Expect<Boolean>(Sat('1.6.0-rc.1', '^1.5.0-rc.1')).ToBe(False);
end;

procedure TSemverRangeBounds.TestMinVersion;
begin
  Expect<string>(Lowest('^1.5.0-rc.1')).ToBe('1.5.0-rc.1');
  Expect<string>(Lowest('^2.0.0 || ^1.5.0')).ToBe('1.5.0');
  Expect<string>(Lowest('^1.0.0 >0.0.1')).ToBe('1.0.0');
end;

procedure TSemverRangeBounds.TestIncrementKeepsThePrerelease;

  function Next(const AVersion, AIdentifier: string): string;
  begin
    Result := Increment(AVersion, 'pre', DefaultSemverOptions,
      AIdentifier, False, False);
  end;

begin
  { The values are node-semver's. }
  Expect<string>(Next('1.2.3-alpha.99999999999999999999', 'alpha'))
    .ToBe('1.2.3-alpha.99999999999999999999.0');
  Expect<string>(Next('1.2.3-99999999999999999999', ''))
    .ToBe('1.2.3-99999999999999999999.0');
  Expect<string>(Next('1.2.3-alpha.beta', '')).ToBe('1.2.3-alpha.beta.0');
  Expect<string>(Next('1.2.3-alpha.1.beta', ''))
    .ToBe('1.2.3-alpha.2.beta');
  Expect<string>(Next('1.2.3-alpha.1', 'alpha')).ToBe('1.2.3-alpha.2');
  Expect<string>(Next('1.2.3-alpha', 'alpha')).ToBe('1.2.3-alpha.0');
  Expect<string>(Next('1.2.3-alpha.1', 'beta')).ToBe('1.2.3-beta.0');
end;

procedure TSemverRangeBounds.TestLessThanRange;
begin
  Expect<Boolean>(Below('1.4.0', '^1.5.0')).ToBe(True);
  Expect<Boolean>(Below('1.4.0', '1.5.0')).ToBe(True);
  Expect<Boolean>(Below('1.4.0', '>1.4.0')).ToBe(True);
  Expect<Boolean>(Below('1.4.0', '^2.0.0 || ^1.5.0')).ToBe(True);
  Expect<Boolean>(Below('1.4.0', '^1.0.0')).ToBe(False);
  Expect<Boolean>(Below('1.4.0', '<1.0.0')).ToBe(False);
  Expect<Boolean>(Below('1.4.0', '0.9.0-nightly.1')).ToBe(False);
  Expect<Boolean>(Below('1.4.0', '^1.0.0 || ^2.0.0')).ToBe(False);
end;

procedure TSemverRangeBounds.TestGreaterThanRange;
begin
  Expect<Boolean>(Above('9.0.0', '^1.5.0')).ToBe(True);
  Expect<Boolean>(Above('9.0.0', '1.5.0')).ToBe(True);
  Expect<Boolean>(Above('9.0.0', '>1.5.0')).ToBe(False);
  Expect<Boolean>(Above('1.4.0', '^1.5.0')).ToBe(False);
end;

procedure TSemverRangeBounds.SetupTests;
begin
  Test('caret and tilde keep the prerelease of their version',
    TestCaretAndTildeKeepThePrerelease);
  Test('a prerelease range accepts its prereleases and release',
    TestPrereleaseRangeAcceptsItsRelease);
  Test('the lowest version is the highest lower bound', TestMinVersion);
  Test('a version below everything a range accepts', TestLessThanRange);
  Test('a version above everything a range accepts', TestGreaterThanRange);
  Test('a prerelease increment keeps every identifier',
    TestIncrementKeepsThePrerelease);
end;

begin
  TestRunnerProgram.AddSuite(TSemverHappyPath.Create('Semver: happy path'));
  TestRunnerProgram.AddSuite(TSemverConflictMatrix.Create('Semver: conflict matrix'));
  TestRunnerProgram.AddSuite(TSemverMaxSatisfying.Create('Semver: MaxSatisfying'));
  TestRunnerProgram.AddSuite(TSemverRangeBounds.Create('Semver: range bounds'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

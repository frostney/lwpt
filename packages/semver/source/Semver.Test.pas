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
  StrUtils,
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
    procedure TestOutsideRefusesAnotherDirection;
  end;

  { How text is read as a range or a version. Expected values are
    node-semver's; an empty one is node-semver's null. }
  TSemverReading = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestSpaceAfterOperator;
    procedure TestMalformedRanges;
    procedure TestMalformedVersions;
    procedure TestLooseMode;
    procedure TestHyphenRangeSides;
    procedure TestAnyAndNoVersion;
    procedure TestIncludePrereleaseBounds;
    procedure TestWhitespace;
    procedure TestComparatorLength;
  end;

  { Expected values are node-semver's. }
  TSemverFunctions = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestSubset;
    procedure TestSubsetPrereleases;
    procedure TestSubsetWithoutVersions;
    procedure TestIncrementPrereleaseTypes;
    procedure TestIncrementRefusesItsArguments;
    procedure TestCoerce;
    procedure TestCoerceFromTheRight;
    procedure TestCoerceGeneratedTexts;
    procedure TestCoerceLongText;
    procedure TestSimplifyRangeSortsVersions;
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
  Expect<string>(Lowest('>1.0.9007199254740991')).
    ToBe('1.0.9007199254740992');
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

{ A version within the range, or a range without bounds, must not hide it. }
procedure TSemverRangeBounds.TestOutsideRefusesAnotherDirection;
const
  RANGES: array[0..2] of string = ('^1.2.3', '*', '>2.0.0');
var
  Range: string;
  Refused: Boolean;
begin
  for Range in RANGES do
  begin
    Refused := False;
    try
      Outside('1.2.3', Range, 'x', DefaultSemverOptions);
    except
      on ESemverTypeError do
        Refused := True;
    end;
    Expect<Boolean>(Refused).ToBe(True);
  end;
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
  Test('only < and > are directions outside a range',
    TestOutsideRefusesAnotherDirection);
  Test('a prerelease increment keeps every identifier',
    TestIncrementKeepsThePrerelease);
end;

{ ───────── TSemverReading ───────── }

function LooseOptions: TSemverOptions;
begin
  Result := DefaultSemverOptions;
  Result.Loose := True;
end;

function PrereleaseOptions: TSemverOptions;
begin
  Result := DefaultSemverOptions;
  Result.IncludePrerelease := True;
end;

procedure TSemverReading.TestSpaceAfterOperator;
begin
  Expect<Boolean>(Sat('1.2.3', '> 1.2.3')).ToBe(False);
  Expect<Boolean>(Sat('1.2.4', '> 1.2.3')).ToBe(True);
  Expect<string>(Text('> 1.2.3')).ToBe('>1.2.3');
  Expect<string>(Text('>= 1.2.3')).ToBe('>=1.2.3');
  Expect<string>(Text('< 1.2.3')).ToBe('<1.2.3');
  Expect<string>(Text('<= 1.2.3')).ToBe('<=1.2.3');
  Expect<string>(Text('= 1.2.3')).ToBe('1.2.3');
  Expect<string>(Text('~ 1.2.3')).ToBe('>=1.2.3 <1.3.0-0');
  Expect<string>(Text('~> 1.2.3')).ToBe('>=1.2.3 <1.3.0-0');
  Expect<string>(Text('^ 1.2.3')).ToBe('>=1.2.3 <2.0.0-0');
  Expect<string>(Text('>=   1.2.3   <   2.0.0')).ToBe('>=1.2.3 <2.0.0');
  Expect<string>(Text('>= 1.2 < 2 || ^ 3.1')).
    ToBe('>=1.2.0 <2.0.0-0||>=3.1.0 <4.0.0-0');
  { Removing the build leaves two spaces, of which `~` takes one. }
  Expect<string>(Text('~ +1 >=1.2.3')).ToBe('');
end;

procedure TSemverReading.TestMalformedRanges;
begin
  Expect<string>(Text('-2.3.4')).ToBe('');
  Expect<string>(Text('1.2.3 -2.3.4')).ToBe('');
  Expect<string>(Text('1.')).ToBe('');
  Expect<string>(Text('1.2-beta')).ToBe('');
  Expect<string>(Text('>==1.2.3')).ToBe('');
  Expect<string>(Text('^V1.2.3')).ToBe('');
  Expect<string>(Text('^01.2.3')).ToBe('');
  Expect<string>(Text('1.2.3 foo')).ToBe('');
  Expect<string>(Text('1.2.3 >')).ToBe('');
  Expect<string>(Text('>1.2.3 - 2.3.4')).ToBe('');
  Expect<string>(Text('>v1.2.3')).ToBe('>1.2.3');
  Expect<Boolean>(Sat('9.0.0', '-2.3.4')).ToBe(False);
  Expect<string>(Text('1.2.3+' + StringOfChar('a', 300))).ToBe('1.2.3');
end;

procedure TSemverReading.TestMalformedVersions;
begin
  Expect<string>(Valid('1.2.3-', DefaultSemverOptions)).ToBe('');
  Expect<string>(Valid('1.2.3+', DefaultSemverOptions)).ToBe('');
  Expect<string>(Valid('V1.2.3', DefaultSemverOptions)).ToBe('');
  Expect<string>(Valid('=1.2.3', DefaultSemverOptions)).ToBe('');
  Expect<string>(Valid('vv1.2.3', DefaultSemverOptions)).ToBe('');
  Expect<string>(Valid('1.2.3-rc..1', DefaultSemverOptions)).ToBe('');
  Expect<string>(Valid('01.2.3', DefaultSemverOptions)).ToBe('');
  Expect<string>(Valid('1.2.3beta.4', DefaultSemverOptions)).ToBe('');
  Expect<string>(Valid(' v1.2.3+b ', DefaultSemverOptions)).ToBe('1.2.3');
  Expect<string>(Clean(' =v1.2.3 ', DefaultSemverOptions)).ToBe('1.2.3');
end;

procedure TSemverReading.TestLooseMode;
begin
  Expect<string>(Valid('01.2.3', LooseOptions)).ToBe('1.2.3');
  Expect<string>(Valid('=V1.2.3', LooseOptions)).ToBe('');
  Expect<string>(Valid('= v1.2.3', LooseOptions)).ToBe('1.2.3');
  Expect<string>(Valid('1.2.3beta.4', LooseOptions)).ToBe('1.2.3-beta.4');
  Expect<string>(ValidRange('1.2.3 foo', LooseOptions)).ToBe('1.2.3');
  Expect<string>(ValidRange('foo', LooseOptions)).ToBe('');
  Expect<string>(ValidRange('foo *', LooseOptions)).ToBe('*');
  Expect<string>(ValidRange('foo * foo', LooseOptions)).ToBe('');
  Expect<string>(ValidRange('>1.2.3 - 2.3.4', LooseOptions)).
    ToBe('>1.2.3 2.3.4');
  Expect<string>(ValidRange('1.2.3 -2.3.4', LooseOptions)).ToBe('1.2.3');
  Expect<string>(ValidRange('>==1.2.3', LooseOptions)).ToBe('>=1.2.3');
  Expect<string>(ValidRange('-2.3.4', LooseOptions)).ToBe('');
  Expect<string>(ValidRange('1.', LooseOptions)).ToBe('');
  Expect<string>(ValidRange('1.2-beta', LooseOptions)).ToBe('');
  Expect<string>(Valid('1.2.3-', LooseOptions)).ToBe('1.2.3--');
  Expect<string>(Valid('1.2.3+', LooseOptions)).ToBe('');
  Expect<string>(Valid('V1.2.3', LooseOptions)).ToBe('');
  Expect<string>(ValidRange('^V1.2.3', LooseOptions)).ToBe('');
end;

procedure TSemverReading.TestHyphenRangeSides;
begin
  Expect<string>(Text('1.x.3 - 2')).ToBe('>=1.0.0 <3.0.0-0');
  Expect<string>(Text('1.2.x-beta - 2')).ToBe('>=1.2.0 <3.0.0-0');
  Expect<string>(Text('1.2.3-beta - 2')).ToBe('>=1.2.3-beta <3.0.0-0');
  Expect<string>(Text('* - 2.3')).ToBe('<2.4.0-0');
  Expect<string>(Text('+b +c 1.2.3 - 2')).ToBe('>=1.2.3 <3.0.0-0');
  Expect<string>(Text('1.2.3 - 2.3.4 +b')).ToBe('>=1.2.3 <=2.3.4');
  Expect<string>(ValidRange('1 - 2 +b', LooseOptions)).
    ToBe('>=1.0.0 <3.0.0-0');
  Expect<string>(Text('1. - 2')).ToBe('');
  Expect<string>(Text('1.2.3 - =2.3.4')).ToBe('');
end;

procedure TSemverReading.TestAnyAndNoVersion;
begin
  Expect<string>(Text('>*')).ToBe('<0.0.0-0');
  Expect<string>(Text('<*')).ToBe('<0.0.0-0');
  Expect<string>(Text('>=*')).ToBe('*');
  Expect<Boolean>(Sat('1.0.0', '>*')).ToBe(False);
  Expect<string>(Text('1.2.3 ||')).ToBe('*');
  Expect<string>(Text('||')).ToBe('*');
  Expect<string>(Text('1.2.3 1.2.3')).ToBe('1.2.3');
  Expect<string>(Text('<0.0.0-0 1')).ToBe('<0.0.0-0');
  Expect<string>(Text('>* || 1.2.3')).ToBe('1.2.3');
  Expect<string>(Text('* 1.2.3')).ToBe('1.2.3');
  Expect<string>(ValidRange('>=0.0.0', PrereleaseOptions)).ToBe('>=0.0.0');
  Expect<string>(ValidRange('>=0.0.0-0', PrereleaseOptions)).ToBe('*');
end;

procedure TSemverReading.TestIncludePrereleaseBounds;
begin
  Expect<string>(ValidRange('^1.2.3', PrereleaseOptions)).
    ToBe('>=1.2.3 <2.0.0-0');
  Expect<string>(ValidRange('^0.2.3', PrereleaseOptions)).
    ToBe('>=0.2.3 <0.3.0-0');
  Expect<string>(ValidRange('~1.2.3', PrereleaseOptions)).
    ToBe('>=1.2.3 <1.3.0-0');
  Expect<string>(ValidRange('~1.2', PrereleaseOptions)).
    ToBe('>=1.2.0-0 <1.3.0-0');
  Expect<Boolean>(Satisfies('1.2.3-alpha', '^1.2.3', PrereleaseOptions)).
    ToBe(False);
end;

procedure TSemverReading.TestWhitespace;
const
  { UTF-8 of the no-break space and the byte order mark, which JavaScript's
    `\s` takes as whitespace. }
  NO_BREAK_SPACE = #$C2#$A0;
  BYTE_ORDER_MARK = #$EF#$BB#$BF;
begin
  Expect<string>(Text('1.2.3' + NO_BREAK_SPACE + '- 2.3.4')).
    ToBe('>=1.2.3 <=2.3.4');
  Expect<string>(Text(BYTE_ORDER_MARK + '>' + #9#12 + '1.2.3')).ToBe('>1.2.3');
  Expect<string>(ValidRange('1.2.3' + NO_BREAK_SPACE + '- 2.3.4',
    LooseOptions)).ToBe('>=1.2.3 <=2.3.4');
  Expect<string>(Valid(NO_BREAK_SPACE + '1.2.3' + #11, DefaultSemverOptions)).
    ToBe('1.2.3');
  Expect<string>(Valid('1.2.3'#1, DefaultSemverOptions)).ToBe('');
  Expect<string>(Text(#1'1.2.3 || >'#1'2')).ToBe('');
end;

{ The space after an operator is no part of the version, which alone has the
  length limit. }
procedure TSemverReading.TestComparatorLength;
var
  Longest: string;
begin
  Longest := '1.2.3-' + StringOfChar('a', MAX_SEMVER_LENGTH - 6);
  Expect<string>(ParseComparator('< ' + Longest, DefaultSemverOptions).Value).
    ToBe('<' + Longest);
end;

procedure TSemverReading.SetupTests;
begin
  Test('an operator applies to the version after a space',
    TestSpaceAfterOperator);
  Test('a malformed range is no range', TestMalformedRanges);
  Test('a malformed version is no version', TestMalformedVersions);
  Test('loose mode reads what node-semver reads', TestLooseMode);
  Test('the sides of a hyphen range', TestHyphenRangeSides);
  Test('ranges that accept every version or none', TestAnyAndNoVersion);
  Test('lower bounds with prereleases included',
    TestIncludePrereleaseBounds);
  Test('whitespace is what JavaScript calls whitespace', TestWhitespace);
  Test('a comparator holds the longest version', TestComparatorLength);
end;

{ ───────── TSemverFunctions ───────── }

function Subset(const ASubRange, ADomainRange: string): Boolean;
begin
  Result := IsSubset(ASubRange, ADomainRange, DefaultSemverOptions);
end;

procedure TSemverFunctions.TestSubset;
begin
  Expect<Boolean>(Subset('1.2.x', '1.x')).ToBe(True);
  Expect<Boolean>(Subset('1.x', '1.2.x')).ToBe(False);
  Expect<Boolean>(Subset('1.x', '2.x')).ToBe(False);
  Expect<Boolean>(Subset('*', '1.x')).ToBe(False);
  Expect<Boolean>(Subset('1.x', '*')).ToBe(True);
  Expect<Boolean>(Subset('>=1.0.0', '<2.0.0')).ToBe(False);
  Expect<Boolean>(Subset('<2.0.0', '>=1.0.0')).ToBe(False);
  Expect<Boolean>(Subset('>=1.0.0', '1.0.0')).ToBe(False);
  Expect<Boolean>(Subset('>=1.0.0 <=1.0.0', '1.0.0')).ToBe(True);
  Expect<Boolean>(Subset('>=1.0.0', '>1.0.0')).ToBe(False);
  Expect<Boolean>(Subset('>1.0.0', '>=1.0.0')).ToBe(True);
  Expect<Boolean>(Subset('<=2.0.0', '<2.0.0')).ToBe(False);
  Expect<Boolean>(Subset('1.x || 3.x', '2.x || 3.x')).ToBe(False);
  Expect<Boolean>(Subset('1.x || 3.x', '3.x || 1.x')).ToBe(True);
  Expect<Boolean>(Subset('1.5.0', '1.x')).ToBe(True);
  Expect<Boolean>(Subset('1.5.0', '2.x')).ToBe(False);
end;

procedure TSemverFunctions.TestSubsetPrereleases;
begin
  Expect<Boolean>(Subset('>1.0.0-rc.1', '>=0.5.0')).ToBe(False);
  Expect<Boolean>(Subset('>1.0.0-rc.1', '>=1.0.0-0')).ToBe(True);
  Expect<Boolean>(Subset('<2.0.0-rc.1', '<3.0.0')).ToBe(False);
  Expect<Boolean>(Subset('<2.0.0-0', '<3.0.0')).ToBe(True);
  Expect<Boolean>(IsSubset('>1.0.0-rc.1', '>=0.5.0', PrereleaseOptions)).
    ToBe(True);
  Expect<Boolean>(IsSubset('*', '>=0.0.0', PrereleaseOptions)).ToBe(False);
  Expect<Boolean>(Subset('*', '>=0.0.0')).ToBe(True);
end;

procedure TSemverFunctions.TestSubsetWithoutVersions;
begin
  Expect<Boolean>(Subset('1.0.0 2.0.0', '3.x')).ToBe(True);
  Expect<Boolean>(Subset('>2.0.0 <1.0.0', '3.x')).ToBe(True);
  Expect<Boolean>(Subset('>1.0.0 <1.0.0', '3.x')).ToBe(True);
  Expect<Boolean>(Subset('1.0.0 >2.0.0', '3.x')).ToBe(True);
  { node-semver looks at an alternative without versions only when no other
    came before it. }
  Expect<Boolean>(Subset('1.0.0 2.0.0 || 3.1.0', '3.x')).ToBe(True);
  Expect<Boolean>(Subset('3.1.0 || 1.0.0 2.0.0', '3.x')).ToBe(False);
end;

procedure TSemverFunctions.TestIncrementPrereleaseTypes;

  function Next(const AVersion, ARelease, AIdentifier: string): string;
  begin
    Result := Increment(AVersion, ARelease, DefaultSemverOptions,
      AIdentifier, False, False);
  end;

begin
  Expect<string>(Next('1.2.3', 'prerelease', '')).ToBe('1.2.4-0');
  Expect<string>(Next('1.2.3-beta.1', 'prerelease', '')).ToBe('1.2.3-beta.2');
  Expect<string>(Next('1.2.3', 'premajor', '')).ToBe('2.0.0-0');
  Expect<string>(Next('1.2.3', 'preminor', 'x.y')).ToBe('1.3.0-x.y.0');
  Expect<string>(Next('1.2.3', 'prepatch', 'rc')).ToBe('1.2.4-rc.0');
  Expect<string>(Next('1.2.3-x.y.4', 'prerelease', 'x.y')).ToBe('1.2.3-x.y.5');
  Expect<string>(Next('1.2.3-x.y.z', 'prerelease', 'x.y')).ToBe('1.2.3-x.y.0');
  Expect<string>(Next('1.2.3-9007199254740991', 'prerelease', '')).
    ToBe('1.2.3-9007199254740991.0');
  Expect<string>(Next('1.2.3', 'prerelease', StringOfChar('1', 257))).
    ToBe('1.2.4-' + StringOfChar('1', 257) + '.0');
end;

procedure TSemverFunctions.TestIncrementRefusesItsArguments;

  function Next(const AVersion, AIdentifier: string): string;
  begin
    if not TryIncrement(AVersion, 'prerelease', DefaultSemverOptions,
      AIdentifier, True, False, Result) then
      Result := '';
  end;

begin
  Expect<string>(Next('1.2.3', 'rc')).ToBe('1.2.4-rc');
  Expect<string>(Next('1.2.3', '')).ToBe('');
  Expect<string>(Next('1.2.3-rc', 'rc')).ToBe('');
  Expect<string>(Next('1.2.3', 'rc.')).ToBe('');
  Expect<string>(Next('1.2.3', 'a_b')).ToBe('');
  Expect<string>(Next('1.2.3', '01')).ToBe('');
end;

function Coerced(const AText: string; const AOptions: TSemverOptions): string;
var
  Version: TSemver;
begin
  if Coerce(AText, AOptions, Version) then
    Result := Version.Version
  else
    Result := '';
end;

procedure TSemverFunctions.TestCoerce;
begin
  Expect<string>(Coerced('1.2.3.4', DefaultSemverOptions)).ToBe('1.2.3');
  Expect<string>(Coerced('v1.2.a3', DefaultSemverOptions)).ToBe('1.2.0');
  Expect<string>(Coerced('1..2', DefaultSemverOptions)).ToBe('1.0.0');
  Expect<string>(Coerced('12345678901234567 1.2.3', DefaultSemverOptions)).
    ToBe('1.2.3');
  Expect<string>(Coerced('1.2.12345678901234567', DefaultSemverOptions)).
    ToBe('1.2.0');
  Expect<string>(Coerced('01.2.3', DefaultSemverOptions)).ToBe('');
  Expect<string>(Coerced('01.2.3', LooseOptions)).ToBe('1.2.3');
  Expect<string>(Coerced('none', DefaultSemverOptions)).ToBe('');
  Expect<string>(Coerced('1.2.3-rc.1+b.2', DefaultSemverOptions)).ToBe('1.2.3');
  Expect<string>(Coerced('1.2.3-rc.1+b.2', PrereleaseOptions)).
    ToBe('1.2.3-rc.1');
  Expect<string>(Coerced('1.2.3-rc.01', PrereleaseOptions)).ToBe('1.2.3-rc');
  Expect<string>(Coerced('1.2.3-01', PrereleaseOptions)).ToBe('1.2.3');
  { A prerelease has room for 251 characters, a build for 250. }
  Expect<string>(Coerced('1.2-a' + StringOfChar('1', 300), PrereleaseOptions)).
    ToBe('1.2.0');
  Expect<string>(Coerced('1.2.3+' + StringOfChar('b', 300),
    PrereleaseOptions)).ToBe('1.2.3');
end;

procedure TSemverFunctions.TestCoerceFromTheRight;
var
  Options: TSemverOptions;
begin
  Options := DefaultSemverOptions;
  Options.RTL := True;
  Expect<string>(Coerced('1.2.3.4', Options)).ToBe('2.3.4');
  Expect<string>(Coerced('v1000.4.5', Options)).ToBe('1000.4.5');
  Expect<string>(Coerced('1.2.3 4.5', Options)).ToBe('4.5.0');
  Options.IncludePrerelease := True;
  Expect<string>(Coerced('1.2.3.4-rc.x', Options)).ToBe('2.3.4-rc.x');
  { "é" is one character, so the version before it ends the text. }
  Expect<string>(Coerced('2-12rc'#$C3#$A9, Options)).ToBe('2.0.0-12rc');

  { Versions within the prerelease or the build of an earlier one. }
  Expect<string>(Coerced('1-a.2-b.3-c', Options)).ToBe('1.0.0-a.2-b.3-c');
  Expect<string>(Coerced('1-a.2-b.3-c!', Options)).ToBe('1.0.0-a.2-b.3-c');
  Expect<string>(Coerced('1-a.2-b.3-c.x!4', Options)).ToBe('4.0.0');
  Expect<string>(Coerced('1-a.2-b..3-c!', Options)).ToBe('3.0.0-c');
  Expect<string>(Coerced('1-a.2.x!', Options)).ToBe('1.0.0-a.2.x');
  Expect<string>(Coerced('1-a.2.x!!', Options)).ToBe('2.0.0');
  Expect<string>(Coerced('1-a.2+b.3+c.d!', Options)).ToBe('3.0.0');
  Expect<string>(Coerced('1-a.2-b.01', Options)).ToBe('');
  Expect<string>(Coerced('5-' + StringOfChar('a', 100) + '.6-b', Options)).
    ToBe('5.0.0-' + StringOfChar('a', 100) + '.6-b');
end;

{ The fingerprint of what Coerce gave for these texts while it still read every
  prerelease and build anew for each number (semver 0.1.4). }
procedure TSemverFunctions.TestCoerceGeneratedTexts;
const
  PARTS: array[0..15] of string = ('0', '1', '12', '.', '.', '-', '+', 'a',
    'rc', 'x', #$C3#$A9, ' ', '1.2.3', '-a.', '+b.', '.1');
  TEXTS = 40000;
  { A linear congruential generator, so that every compiler makes the same
    texts. }
  GENERATOR_SEED = 709;
  GENERATOR_MULTIPLIER = 1103515245;
  GENERATOR_INCREMENT = 12345;
  GENERATOR_MASK = $7FFFFFFF;
  { FNV-1a with 32 bits. }
  FNV_OFFSET_BASIS = 2166136261;
  FNV_PRIME = 16777619;
  FINGERPRINT = 325759717;
var
  Hash, Seed: LongWord;
  I, J, Mode: Integer;
  Options: TSemverOptions;
  Text: string;
  Version: TSemver;

  function Next(const ALimit: Integer): Integer;
  begin
    Seed := LongWord((QWord(Seed) * GENERATOR_MULTIPLIER +
      GENERATOR_INCREMENT) and GENERATOR_MASK);
    Result := Integer(Seed shr 8) mod ALimit;
  end;

  procedure AddToHash(const AText: string);
  var
    K: Integer;
  begin
    for K := 1 to Length(AText) do
      Hash := LongWord((QWord(Hash xor Ord(AText[K])) * FNV_PRIME) and
        High(LongWord));
  end;

begin
  Seed := GENERATOR_SEED;
  Hash := FNV_OFFSET_BASIS;
  for I := 1 to TEXTS do
  begin
    Text := '';
    for J := 0 to Next(18) do
      if Next(60) = 0 then
        { Around the longest identifier a version can have. }
        Text := Text + StringOfChar('a', 245 + Next(15))
      else
        Text := Text + PARTS[Next(Length(PARTS))];
    for Mode := 0 to 3 do
    begin
      Options := DefaultSemverOptions;
      Options.RTL := Odd(Mode);
      Options.IncludePrerelease := Mode >= 2;
      if Coerce(Text, Options, Version) then
        AddToHash(SemverToString(Version));
      AddToHash(#10);
    end;
  end;
  Expect<Int64>(Hash).ToBe(FINGERPRINT);
end;

{ Each number starts a version whose prerelease, build or last character reaches
  to the end of the repeated text, so reading that anew would take minutes. }
procedure TSemverFunctions.TestCoerceLongText;
const
  VERSIONS = 250000;
var
  Options: TSemverOptions;
begin
  Options := PrereleaseOptions;
  Options.RTL := True;
  Expect<string>(Coerced(DupeString('1-a.', VERSIONS) + '! 4.5.6', Options)).
    ToBe('4.5.6');
  Expect<string>(Coerced(DupeString('1-a.', VERSIONS) + 'a+' +
    DupeString('b.', VERSIONS) + '! 4.5.6', Options)).ToBe('4.5.6');
  Expect<string>(Coerced(DupeString('1-a.', VERSIONS) +
    StringOfChar(#$80, VERSIONS) + ' 4.5.6', Options)).ToBe('4.5.6');
end;

procedure TSemverFunctions.TestSimplifyRangeSortsVersions;
begin
  Expect<string>(SimplifyRange(['2.0.0', '1.0.0', '1.5.0'],
    '>=1.0.0 <2.0.0', DefaultSemverOptions)).ToBe('<=1.5.0');
  Expect<string>(SimplifyRange(['3.0.0', '2.0.0', '1.0.0', '1.5.0'],
    '1.0.0 || 1.5.0 || 2.0.0', DefaultSemverOptions)).ToBe('<=2.0.0');
  Expect<string>(SimplifyRange(['2.0.0', '1.0.0'], '1.x',
    DefaultSemverOptions)).ToBe('1.x');
end;

procedure TSemverFunctions.SetupTests;
begin
  Test('a range within another', TestSubset);
  Test('a subset with prereleases', TestSubsetPrereleases);
  Test('a range without versions is within every range',
    TestSubsetWithoutVersions);
  Test('increment to a prerelease', TestIncrementPrereleaseTypes);
  Test('increment refuses an identifier it cannot use',
    TestIncrementRefusesItsArguments);
  Test('coerce text to a version', TestCoerce);
  Test('coerce from the right', TestCoerceFromTheRight);
  Test('coerce generated texts as before', TestCoerceGeneratedTexts);
  Test('coerce a long text from the right', TestCoerceLongText);
  Test('simplify a range over unsorted versions',
    TestSimplifyRangeSortsVersions);
end;

begin
  TestRunnerProgram.AddSuite(TSemverHappyPath.Create('Semver: happy path'));
  TestRunnerProgram.AddSuite(TSemverConflictMatrix.Create('Semver: conflict matrix'));
  TestRunnerProgram.AddSuite(TSemverMaxSatisfying.Create('Semver: MaxSatisfying'));
  TestRunnerProgram.AddSuite(TSemverRangeBounds.Create('Semver: range bounds'));
  TestRunnerProgram.AddSuite(TSemverReading.Create('Semver: reading ranges and versions'));
  TestRunnerProgram.AddSuite(TSemverFunctions.Create('Semver: functions over ranges and versions'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

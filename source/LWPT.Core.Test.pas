{ LWPT.Core.Test — unit coverage for the testable internals
  exposed in a later cycle: SHA256Hex against NIST vectors, LoadManifest happy
  and error paths, plus per-section parsing for [lwpt], [format],
  hook sections (ADR-0011), and placeholder interpolation (ADR-0012).

  Integration-style tests that exercise the resolver + extractor + cfg
  emission live under tests/integration/. This file stays at the unit
  level: in-memory data, pure functions, temp manifests written out
  inline. }

program LWPT.Core.Test;

{$mode delphi}{$H+}
{$modeswitch nestedcomments+}

{$IF DEFINED(LINUX) AND DEFINED(ENDIAN_LITTLE) AND
  (DEFINED(CPUAARCH64) OR DEFINED(CPUX86_64))}
  {$DEFINE TEST_SHA256_INSTRUCTIONS}
{$ENDIF}

uses
  {$IFDEF UNIX}
  cthreads,
  BaseUnix,
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Windows,
  Process,
  {$ENDIF}
  Classes,
  SysUtils,

  LWPT.Core,
  LWPT.GitProtocol,
  LWPT.Install,
  LWPT.Manifest,
  LWPT.PackageFiles,
  LWPT.Registry.Consumer,
  TestingPascalLibrary,
  Tests.ProcessSupport,
  Tests.Scratch,
  TOML;

type
  TSHA256NISTVectors = class(TTestSuite)
  {$IFDEF MSWINDOWS}
  private
    FProgressCalls: Integer;
    procedure AbortHashAfterFirstRead;
  {$ENDIF}
  public
    procedure SetupTests; override;
    procedure TestEmptyString;
    procedure TestAbc;
    procedure TestExactlyOneBlock;
    procedure TestSpansTwoBlocks;
    {$IFDEF MSWINDOWS}
    procedure TestStreamAbortReleasesHash;
    {$IFDEF CPU64}
    procedure TestUpdateOverWindowsCountLimit;
    {$ENDIF}
    {$ENDIF}
    procedure TestLongLength;
    {$IFDEF TEST_SHA256_INSTRUCTIONS}
    procedure TestInstructionDispatch;
    procedure TestForcedPortableVectors;
    procedure TestVariedStreamingUpdates;
    {$ENDIF}
  end;

  THashTreePaths = class(TTestSuite)
  private
    FScratch: string;
    procedure ResetScratch;
  protected
    procedure AfterAll; override;
    procedure BeforeAll; override;
  public
    procedure SetupTests; override;
    procedure TestCanonicalPathReplacesSourceDelimiter;
    procedure TestNormalizeConvertsCrlfToLf;
    procedure TestNormalizePreservesLoneCr;
    procedure TestNormalizeLeavesBinaryVerbatim;
    procedure TestNormalizeEmptyInput;
    procedure TestCrlfTreeHashesEqualLf;
  end;

  { The framed sha256-tree2 digest of ADR-0052: every vector of its section
    2, streaming, path validation, links, and rollback snapshots. }
  TTreeDigestV2 = class(TTestSuite)
  private
    FScratch: string;
    procedure ResetScratch;
    procedure Put(const ARelative: string; const AContent: string);
    procedure ExpectDigest(const ATree2: string);
    procedure ExpectDigestFailure(const AContains: string);
  protected
    procedure AfterAll; override;
    procedure BeforeAll; override;
  public
    procedure SetupTests; override;
    procedure TestEmptyDirectoryVector;
    procedure TestNestedVector;
    procedure TestFoldOrderVector;
    procedure TestIssue352Vectors;
    procedure TestContentVectors;
    procedure TestNonAsciiVectors;
    procedure TestCaseCollisionVector;
    procedure TestComparatorTiebreak;
    procedure TestRecordEncoding;
    procedure TestStreamingEqualsBuffered;
    procedure TestTreeIsNotBuffered;
    procedure TestStrictUTF16Conversion;
    procedure TestWellFormedPaths;
    procedure TestMalformedPosixNameFails;
    procedure TestMalformedWindowsNamesFail;
    procedure TestCopyDirTreeLinkParity;
    procedure TestFindTreeLinkNamesEveryLinkKind;
    procedure TestMissingDirectoryFails;
    procedure TestIsTreeDigest;
    procedure TestRetentionRecordsTree2Snapshot;
    procedure TestUnsupportedSidecarIsRefused;
  end;

  TLoadManifestHappy = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestMinimalManifestNameAndVersion;
    procedure TestPackageUnitsArrayParsed;
    procedure TestBuildEntriesTable;
    procedure TestVersionSection;
    procedure TestManifestSnapshotBindsParsedBytes;
    procedure TestRootCompilerProfilesParsed;
    procedure TestBuildTargetTupleParsed;
    procedure TestDependencyCompilerPolicyIgnored;
  end;

  TLoadManifestValidation = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestBareStringDepShorthandRejected;
    procedure TestDepWithoutSourceRejected;
    procedure TestDepWithHttpSourceRejected;
    procedure TestUnknownSourceKindRejected;
    procedure TestMissingManifestRejected;
    procedure TestBuildEntryTraversalNameRootOnly;
    procedure TestBuildDependsMustBeStringArray;
    procedure TestBuildFlagsMustBeStringArrayAndAreRootOnly;
    procedure TestTestFlagsMustBeStringArrayAndAreRootOnly;
    procedure TestUndeclaredCompilerProfilesAreRejected;
    procedure TestArrayCannotBecomeTablePath;
    procedure TestUnsupportedRunnableFieldsAreRejected;
  end;

  TLoadManifestExtensions = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestLwptOverridesParsed;
    procedure TestFormatExcludesParsed;
    procedure TestPrebuildHookEntriesParsed;
    procedure TestHookShorthandStringForm;
    procedure TestHookPairedInputsOutputRequired;
    procedure TestHookArraysAreStrict;
    procedure TestPerEntryHooksParsed;
    procedure TestUnknownSectionEmitsWarning;
  end;

  { LoadLockfile + schema-versioning + corruption recovery. }
  TLockfileLoading = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestMissingLockfileRaisesELockfileError;
    procedure TestCorruptTOMLRaisesELockfileError;
    procedure TestMissingSchemaVersionRaisesELockfileError;
    procedure TestUnsupportedSchemaIsRejected;
    procedure TestNewerSchemaNamesTheReader;
    procedure TestLegacyDigestInV4Fails;
    procedure TestRegistryTablesShareTheGate;
    procedure TestMalformedTablesAreNotEmpty;
    procedure TestEmptyPackageTableReturnsEmptyArray;
    procedure TestPackageEntriesRoundTripFields;
    procedure TestEscapedStringsRoundTripEveryCharacter;
  end;

  { VerifyAgainstLockfile cross-checks. Exercises every mismatch
    path that --frozen guards against, without requiring a network
    source. Local-source diamond's frozen-tamper integration test
    covers the tree-hash path end-to-end; these unit tests cover the
    archive-hash + missing-entry paths that the diamond can't reach
    (local source = no archive). }
  TVerifyAgainstLockfile = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestMatchingEntriesPass;
    procedure TestTreeHashMismatchRaises;
    procedure TestArchiveHashMismatchRaises;
    procedure TestManifestDepWithoutLockEntryRaises;
    procedure TestLockEntryWithoutGraphNodeRaises;
    procedure TestLocalSourceWithEmptyArchiveHashPasses;
  end;

  { The frozen verifier's accumulated-constraints fingerprint. A lockfile
    is written on one machine and verified on another, so both the digest
    input and the line ORDER must be platform-invariant — hashing
    TStrings.Text made a POSIX-written lockfile fail --frozen on Windows,
    and a locale-collated sort would reintroduce the same class through
    line ordering. The pinned vectors below are the LF-terminated fold and
    the ordinal node sort; they fail on any platform (Windows CI included)
    whose fold or sort drifts. }
  TConstraintFingerprintFold = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestPinnedFingerprintForFixedConstraintSet;
    procedure TestFoldReproducesPlatformTextOnLineFeedPlatforms;
    procedure TestNodeFingerprintPinsOrdinalSort;
  end;

  { ParseDependencySource: every prefix shape + default github +
    path forms + the unambiguous-error path. }
  TParseDependencySource = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestBareOwnerRepoDefaultsToGitHub;
    procedure TestGitLabPrefix;
    procedure TestBitbucketPrefix;
    procedure TestGithubPrefixExplicit;
    procedure TestUnknownPrefixRejected;
    procedure TestHttpsURLIsURLKind;
    procedure TestHttpURLRejected;
    procedure TestLocalDotSlashPath;
    procedure TestLocalParentSlashPath;
    procedure TestLocalAbsolutePath;
    procedure TestLocalWindowsAbsolutePath;
    procedure TestLocalTildeSlashPath;
    procedure TestLocalExplicitPrefix;
    procedure TestEmptyStringRejected;
    procedure TestNoSlashRejected;
  end;

  { ParseVersionSpec: the four buckets + the load-bearing
    v-prefix-as-literal-tag rule. }
  TParseVersionSpec = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestEmptySpecIsNone;
    procedure TestSemverRangeCaret;
    procedure TestSemverRangeTilde;
    procedure TestSemverRangeGtLt;
    procedure TestSemverExactSimple;
    procedure TestSemverExactPrerelease;
    procedure TestVPrefixedIsLiteralTagNotSemver;
    procedure TestCommitShaShort;
    procedure TestCommitShaFull;
    procedure TestLiteralBranchName;
    procedure TestLiteralReleaseTag;
  end;

  { pkt-line + ParseInfoRefs against captured GitHub fixture-shape
    payloads. Exercises the service-announce skip, the capability NUL
    stripping, the peel-suffix discard (annotated tags), and the
    tags/heads classification. }
  TGitProtocolParsing = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestEmptyPayloadReturnsEmpty;
    procedure TestServiceAnnounceIsSkipped;
    procedure TestHeadWithCapabilitiesIsRecognised;
    procedure TestTagsAndBranchesAreSeparated;
    procedure TestPeelSuffixRecordsCommitIdentity;
    procedure TestMultipleTags;
  end;

  { ApplyIncludeExclude against synthesised file trees.
    Covers the formatter-mirror semantics: neither set \u2192 keep all;
    include-only \u2192 keep only matching files; exclude-only \u2192 drop
    matching files; both \u2192 include first, then exclude from that
    set; empty directories are reaped. }
  TApplyIncludeExclude = class(TTestSuite)
  private
    FScratch: string;
    procedure ResetScratch;
    procedure PlantTree;
    function  Exists(const ARel: string): Boolean;
  protected
    procedure BeforeAll; override;
  public
    procedure SetupTests; override;
    procedure TestNeitherSetKeepsEverything;
    procedure TestIncludeOnlyKeepsMatches;
    procedure TestExcludeOnlyDropsMatches;
    procedure TestBothCombines;
    procedure TestEmptyDirectoriesReaped;
    procedure TestExcludeOverridesInclude;
  end;

  { CopyDirTree's recursion guards: directory symlinks are never
    followed (a link cycle would recurse until the OS path-length
    limit), file symlinks are copied through, and a destination
    inside the source raises instead of recursing forever. The link
    fixtures are Unix-only (FpSymlink); the dst-inside-src cases run
    everywhere. }
  TCopyDirTreeGuards = class(TTestSuite)
  private
    FScratch: string;
    function  Src: string;
    function  Dst: string;
    procedure ResetScratch;
  protected
    procedure BeforeAll; override;
  public
    procedure SetupTests; override;
    procedure TestCopiesNestedTree;
    procedure TestDirSymlinkCycleTerminatesAndIsNotCopied;
    procedure TestFileSymlinkCopiedThrough;
    procedure TestDanglingFileSymlinkSkipped;
    procedure TestDstInsideSrcRaises;
    procedure TestDstEqualsSrcRaises;
    procedure TestDstInsideAliasedSrcRaises;
    procedure TestAliasedSrcToDisjointDstCopies;
    procedure TestPathContainsBoundaries;
  end;

  { WipeDir against symlink entries. The dangling case is the
    regression: without faSymLink in the FindFirst mask a dangling
    link (including one whose target the wipe itself just deleted)
    is invisible to the enumeration, survives, and the final
    RemoveDir fails. Links must also never be followed — a link to a
    directory outside the wiped tree must lose the link, not the
    target's contents. Unix-only fixtures (FpSymlink). }
  { The Core filesystem helpers past the Win32 MAX_PATH ceiling (#347).
    Every fixture path is asserted to exceed it, so a shallow scratch root
    cannot make a case pass vacuously. On Windows the helpers must address
    these paths by their extended-length spelling; Wine does not enforce
    the ceiling, so native Windows CI is the proof there. On Unix the same
    cases pin that the delegating helpers keep working at that depth. }
  TLongPathHelpers = class(TTestSuite)
  private
    FScratch: string;
    function DeepPath(const ALabel: string): string;
    procedure WriteLong(const APath, AContent: string);
    function ReadLong(const APath: string): string;
  protected
    procedure AfterAll; override;
    procedure BeforeAll; override;
  public
    procedure SetupTests; override;
    procedure TestCreateListRenameDelete;
    procedure TestAtomicWritesAndMovesPastLimit;
    procedure TestCopyHashAndWipeTree;
    {$IFDEF UNIX}
    procedure TestListsEntriesAsFindFirstDoes;
    procedure TestBackslashNamesSurvive;
    {$ENDIF}
    procedure TestRetainAndRestoreThroughDeepRollbackRoot;
    procedure TestModificationStampKeepsSubSecondOrder;
    procedure TestModificationStampOnCoarseFilesystem;
    procedure TestModificationStampSpansWideDates;
    {$IFDEF MSWINDOWS}
    procedure TestExtendedPathSpelling;
    procedure TestExtendedPathKeepsWin32Meaning;
    procedure TestRootRelativeUnderUncCurrentDirectory;
    procedure TestExtendedSpellingStaysLiteral;
    {$ENDIF}
  end;

  TWipeDirSymlinks = class(TTestSuite)
  private
    FScratch: string;
    procedure ResetScratch;
  protected
    procedure BeforeAll; override;
  public
    procedure SetupTests; override;
    procedure TestDanglingLinkIsRemoved;
    procedure TestLinkTargetOutsideTreeSurvives;
  end;

  { Shared reads of toolkit state (#372): OpenProtectedFileStream with
    fmOpenRead or fmShareDenyNone never conflicts with an atomic
    replacement of the file, on Windows as on Unix. }
  TProtectedSharedReads = class(TTestSuite)
  private
    FScratch: string;
    function Fixture(const AName, AContent: string): string;
  protected
    procedure AfterAll; override;
    procedure BeforeAll; override;
  public
    procedure SetupTests; override;
    procedure TestReplacementKeepsASharedReaderOpen;
    procedure TestMissingFileIsNotRetried;
    {$IFDEF MSWINDOWS}
    procedure TestSharedReadSharesADeleteHandle;
    procedure TestSharedReadRetriesASharingViolation;
    procedure TestSharedReadRetriesDeletePendingUntilItClears;
    procedure TestSharedReadFailsPastItsRetryBound;
    {$ENDIF}
  end;

  { MatchPathGlob: path-vs-glob matching for [dependencies]
    include / exclude. Covers single-segment wildcards (`*`, `?`),
    recursive wildcard (`**`), and the edge cases that trip naive
    implementations (trailing `**`, leading `**`, `**` matching zero
    segments). }
  TPathGlobMatching = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestExactPathMatch;
    procedure TestSingleStarMatchesOneSegment;
    procedure TestSingleStarRejectsSlash;
    procedure TestDoubleStarMatchesAnyDepth;
    procedure TestDoubleStarMatchesZeroSegments;
    procedure TestQuestionMatchesOneChar;
    procedure TestExtensionGlob;
    procedure TestTrailingDoubleStar;
    procedure TestLeadingDoubleStar;
    procedure TestNoMatchOnDifferentFile;
  end;

  { SanitisePathSegment — the shared flattener behind session-private
    build jobs and per-test build dirs. }
  TSanitisePathSegmentSuite = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestPlainNameUnchanged;
    procedure TestSeparatorsFlattened;
    procedure TestDistinctInputsCanCollide;
  end;

  TMakeTmpPathThread = class(TThread)
  private
    FHint: string;
    FPaths: TStringList;
    FRoot: string;
    FErrorText: string;
  protected
    procedure Execute; override;
  public
    constructor Create(const ARoot, AHint: string);
    destructor Destroy; override;
    property ErrorText: string read FErrorText;
    property Paths: TStringList read FPaths;
  end;

  TEnvironmentCopyThread = class(TThread)
  private
    FCopy: TStringList;
    FErrorText: string;
  protected
    procedure Execute; override;
  public
    constructor Create;
    destructor Destroy; override;
    property Copied: TStringList read FCopy;
    property ErrorText: string read FErrorText;
  end;

  TMakeTmpPathSuite = class(TTestSuite)
  private
    FScratch: string;
    procedure ResetScratch;
  protected
    procedure AfterAll; override;
    procedure BeforeAll; override;
  public
    procedure SetupTests; override;
    procedure TestExistingCandidateIsSkipped;
    procedure TestManyCallsAreDistinct;
    procedure TestSiblingCallsAreDistinct;
    procedure TestSiblingExistingCandidateIsSkipped;
    procedure TestThreadedBurstIsDistinct;
  end;

  { AppendProcessEnvironment must stay safe under concurrent first use:
    the RTL's GetEnvironmentVariableCount lazily initialises a shared
    global without synchronisation, and unsynchronised parallel sweeps
    truncated child environments (the aarch64-darwin fpc-proxy
    misroute). Every concurrent copy must be complete and identical. }
  TAppendProcessEnvironmentSuite = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestConcurrentCopiesAreCompleteAndIdentical;
  end;

  { AtomicMoveFile / AtomicMoveDir with a bare relative destination
    (no directory component). ExtractFileDir of such a path is '',
    which the sibling tmp-path generator used to expand to the
    filesystem root, so the rename-aside backup of an existing
    destination landed at '/<name>.old.…' and the move failed. The
    suite chdirs into a scratch directory so bare names resolve
    inside it. }
  TAtomicMoveBareDestination = class(TTestSuite)
  private
    FOrigDir: string;
    FScratch: string;
    {$IFDEF UNIX}
    FCrossDeviceBase: string;
    FCrossDeviceSkipReason: string;
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    FJunctionSkipReason: string;
    {$ENDIF}
  protected
    procedure AfterAll; override;
    procedure BeforeAll; override;
    procedure BeforeEach; override;
  public
    procedure SetupTests; override;
    procedure TestSiblingOfBareFilenameStaysRelative;
    procedure TestMoveFileReplacesExistingBareDestination;
    procedure TestExclusiveMoveKeepsWhatExists;
    procedure TestConditionalRollback;
    {$IF DEFINED(BSD) AND NOT DEFINED(DARWIN)}
    procedure TestRollbackFindsDisplacedPatch;
    {$ENDIF}
    procedure TestMoveDirReplacesExistingBareDestination;
    procedure TestRetiredExecutableSweepMatchesOnlyRetiredImages;
    procedure TestRetiredExecutableSweepStaysInsideOwnerRoot;
    {$IFDEF MSWINDOWS}
    procedure TestReplaceFileAtDeepExistingDestination;
    procedure TestReplaceFileRejectsDirectorySource;
    procedure TestReplaceExecutableRetiresMappedImage;
    procedure TestReplaceFileStaysStrictForMappedImage;
    procedure TestRetiredExecutableSweepRefusesJunctions;
    {$ENDIF}
    {$IFDEF UNIX}
    procedure TestMoveFileReplacesExistingAcrossFilesystems;
    procedure TestRetiredExecutableSweepSkipsFileLinks;
    procedure TestRetiredExecutableSweepRefusesDirectoryLinks;
    {$ENDIF}
  end;

  { [sources] custom-prefix declaration with placeholder URL
    templates + LoadManifest validation + dep parsing against
    custom-source context + URL rendering. Per ADR-0009: each entry
    declares an `archive` URL template and a `git` URL template with
    [user]/[repository]/[ref] placeholders. No template-name shortcut. }
  TCustomSources = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestEmptyManifestHasNoCustomSources;
    procedure TestSingleCustomSourceParsed;
    procedure TestMissingArchiveTemplateRejected;
    procedure TestMissingGitTemplateRejected;
    procedure TestArchiveTemplateMissingRefPlaceholderRejected;
    procedure TestArchiveTemplateMissingUserPlaceholderRejected;
    procedure TestGitTemplateMissingRepositoryPlaceholderRejected;
    procedure TestArchiveTemplateHttpRejected;
    procedure TestGitTemplateHttpRejected;
    procedure TestRefPlaceholderInHostRejected;
    procedure TestShadowingBuiltinPrefixRejected;
    procedure TestDepWithCustomPrefixRoutes;
    procedure TestDepWithUndeclaredCustomPrefixRejected;
    procedure TestLockfilePermissiveOnUnknownPrefix;
  end;

  { ADR-0019 — lockfile-diff pruning behind `lwpt add` / `lwpt remove`. }
  TPruneOrphans = class(TTestSuite)
  private
    function  SetupPruneDirs(const ASuffix: string;
      out AModules, AArchives: string): string;
    function  MakeEntry(const AName: string; AKind: TSourceKind;
      const AVersion: string): TResolved;
  public
    procedure SetupTests; override;
    procedure TestRemovedPackagePrunesModulesAndArchive;
    procedure TestKindChangeToLocalPrunesOldArchive;
    procedure TestVersionBumpPrunesStaleArchive;
    procedure TestUnchangedEntryPrunesNothing;
    procedure TestUnsafeLockfileKeyRefusesToPrune;
  end;

const
  TMP_DIR = 'build/tests/fixtures/core';

{ ── helpers ───────────────────────────────────────────────────────── }

function WriteManifest(const ASuffix, AContent: string): string;
var
  SL: TStringList;
begin
  ForceDirectories(TMP_DIR);
  Result := TMP_DIR + '/' + ASuffix + '.toml';
  SL := TStringList.Create;
  try
    SL.Text := AContent;
    SL.SaveToFile(Result);
  finally
    SL.Free;
  end;
end;

{ Plant one fixture file, creating parent dirs. Shared by the
  tree-planting suites (TApplyIncludeExclude, TCopyDirTreeGuards). }
procedure WriteFixtureFile(const APath, AText: string);
var
  SL: TStringList;
begin
  ForceDirectories(ExtractFileDir(APath));
  SL := TStringList.Create;
  try
    SL.Text := AText;
    SL.SaveToFile(APath);
  finally
    SL.Free;
  end;
end;

procedure WriteFixtureBytes(const APath: string; const ABytes: TBytes);
var
  FS: TFileStream;
begin
  ForceDirectories(ExtractFileDir(APath));
  FS := TFileStream.Create(APath, fmCreate);
  try
    if Length(ABytes) > 0 then
      FS.WriteBuffer(ABytes[0], Length(ABytes));
  finally
    FS.Free;
  end;
end;

function StringAsBytes(const S: string): TBytes;
var i: Integer;
begin
  SetLength(Result, Length(S));
  for i := 1 to Length(S) do
    Result[i - 1] := Ord(S[i]);
end;

function RepeatBytes(const AByte: Byte; const ACount: Integer): TBytes;
var i: Integer;
begin
  SetLength(Result, ACount);
  for i := 0 to ACount - 1 do Result[i] := AByte;
end;

{ Assert that loading APath raises EManifestError whose message
  contains AMessageContains. Inlined here (not a helper that takes a
  proc reference) because FPC 3.2.2 + delphi mode is fussy about TProc
  visibility and anonymous-method syntax. The bookkeeping is small
  enough to read at each call site. }
procedure ExpectManifestLoadError(const APath, AMessageContains: string;
  ASuite: TTestSuite);
var
  Raised: Boolean;
begin
  Raised := False;
  try
    LoadManifest(APath);
  except
    on E: EManifestError do
    begin
      Raised := True;
      if Pos(AMessageContains, E.Message) = 0 then
        ASuite.Fail(Format(
          'Expected EManifestError message to contain "%s"; got: %s',
          [AMessageContains, E.Message]));
    end;
  end;
  if not Raised then
    ASuite.Fail(Format(
      'Expected EManifestError loading %s; nothing was raised', [APath]));
  { Satisfy the framework's "test had an assertion" gate. }
  Expect<Boolean>(Raised).ToBe(True);
end;

{ ── TSHA256NISTVectors ────────────────────────────────────────────── }

{ NIST FIPS 180-4 test vectors. Catches drift in the inlined SHA-256
  the resolver uses for tree-hash + for archive verification. }

procedure TSHA256NISTVectors.TestEmptyString;
const EXPECTED = 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';
begin
  Expect<string>(SHA256Hex(StringAsBytes(''))).ToBe(EXPECTED);
end;

procedure TSHA256NISTVectors.TestAbc;
const EXPECTED = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad';
begin
  Expect<string>(SHA256Hex(StringAsBytes('abc'))).ToBe(EXPECTED);
end;

procedure TSHA256NISTVectors.TestExactlyOneBlock;
const
  { 448-bit string (56 bytes) — the boundary case where the 0x80 pad
    fits in the same block as the message but the length doesn't,
    forcing a second padding block. }
  EXPECTED = '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1';
begin
  Expect<string>(SHA256Hex(StringAsBytes(
    'abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq'))).ToBe(EXPECTED);
end;

procedure TSHA256NISTVectors.TestSpansTwoBlocks;
const
  EXPECTED = 'cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0';
var
  Bytes: TBytes;
  Stream: TBytesStream;
  {$IF DEFINED(DARWIN) OR DEFINED(MSWINDOWS)}
  NativeCount: SizeInt;
  {$ENDIF}
begin
  { 1,000,000 repetitions of "a" — the standard "long message" NIST
    vector. Exercises the multi-block iteration path proper. }
  Bytes := RepeatBytes(Ord('a'), 1000000);
  {$IF DEFINED(DARWIN) OR DEFINED(MSWINDOWS)}
  NativeCount := NativeSHA256Count;
  {$ENDIF}
  Expect<string>(SHA256Hex(Bytes)).ToBe(EXPECTED);
  {$IF DEFINED(DARWIN) OR DEFINED(MSWINDOWS)}
  Expect<SizeInt>(NativeSHA256Count - NativeCount).ToBe(1);
  {$ENDIF}
  Stream := TBytesStream.Create(Bytes);
  try
    Stream.Position := Stream.Size;
    Expect<string>(SHA256Stream(Stream)).ToBe(EXPECTED);
    Expect<Int64>(Stream.Position).ToBe(0);
  finally
    Stream.Free;
  end;
end;

{$IFDEF MSWINDOWS}
procedure TSHA256NISTVectors.AbortHashAfterFirstRead;
begin
  Inc(FProgressCalls);
  if FProgressCalls = 2 then
    raise EAbort.Create('stop after the first SHA-256 read');
end;

procedure TSHA256NISTVectors.TestStreamAbortReleasesHash;
var
  Stream: TBytesStream;
  Aborted: Boolean;
  ActiveCount: LongInt;
  CompletedCount: SizeInt;
begin
  Stream := TBytesStream.Create(StringAsBytes('abc'));
  try
    FProgressCalls := 0;
    ActiveCount := NativeSHA256ActiveCount;
    CompletedCount := NativeSHA256StreamCount;
    Aborted := False;
    try
      SHA256Stream(Stream, AbortHashAfterFirstRead);
    except
      on E: EAbort do Aborted := True;
    end;
    Expect<Boolean>(Aborted).ToBe(True);
    Expect<Int64>(Stream.Position).ToBe(0);
    Expect<LongInt>(NativeSHA256ActiveCount).ToBe(ActiveCount);
    Expect<SizeInt>(NativeSHA256StreamCount).ToBe(CompletedCount);
  finally
    Stream.Free;
  end;
end;

{$IFDEF CPU64}
procedure TSHA256NISTVectors.TestUpdateOverWindowsCountLimit;
const
  INPUT_SIZE = (SizeInt(1) shl 32) + 19;
  EXPECTED = '0f5106db209170f5ace30065ff93658678b899ffd5712b6e62f49558ffc30d9f';
var
  Bytes: PByte;
  Context: TSHA256Context;
  Digest: TSHA256Digest;
begin
  { Demand-zero pages avoid allocating and first writing a second copy.
    Two distinct bytes in the tail catch truncation or a wrong split offset. }
  Bytes := VirtualAlloc(nil, INPUT_SIZE, MEM_RESERVE or MEM_COMMIT,
    PAGE_READWRITE);
  if Bytes = nil then RaiseLastOSError;
  try
    PByte(PtrUInt(Bytes) + High(LongWord))^ := $A5;
    PByte(PtrUInt(Bytes) + INPUT_SIZE - 1)^ := $5A;
    SHA256Init(Context);
    try
      SHA256Update(Context, Bytes^, INPUT_SIZE);
      SHA256Final(Context, Digest);
      Expect<string>(SHA256DigestHex(Digest)).ToBe(EXPECTED);
    finally
      SHA256Discard(Context);
    end;
  finally
    VirtualFree(Bytes, 0, MEM_RELEASE);
  end;
end;
{$ENDIF}
{$ENDIF}

procedure TSHA256NISTVectors.TestLongLength;
const
  EXPECTED = '3c9b75a36d169a01e7de8f7892f948dbc31147fd84a3538e195190e2f21c8507';
var
  Context: TSHA256Context;
  Digest: TSHA256Digest;
  Bytes: array[0..65535] of Byte;
  Chunk: Integer;
begin
  { 4 GiB plus 19 zero bytes. Feed it incrementally to check the length
    counter and final padding with bounded memory, including on 32-bit. }
  FillChar(Bytes, SizeOf(Bytes), 0);
  SHA256Init(Context);
  for Chunk := 1 to 65536 do
    SHA256Update(Context, Bytes[0], SizeOf(Bytes));
  SHA256Update(Context, Bytes[0], 19);
  SHA256Final(Context, Digest);
  Expect<string>(SHA256DigestHex(Digest)).ToBe(EXPECTED);
end;

{$IFDEF TEST_SHA256_INSTRUCTIONS}
function LinuxReportsSHA256Instructions: Boolean;
var
  CPUInfo: TextFile;
  Line, Features: string;
  Delimiter: SizeInt;
begin
  { Cross-check LWPT's CPUID or auxiliary-vector probe with the kernel's
    documented /proc feature names. In a chroot without procfs, the
    capability can still be exercised by the digest comparison below. }
  if not FileExists('/proc/cpuinfo') then
    Exit(False);
  AssignFile(CPUInfo, '/proc/cpuinfo');
  Reset(CPUInfo);
  try
    while not EOF(CPUInfo) do
    begin
      ReadLn(CPUInfo, Line);
      Delimiter := Pos(':', Line);
      Features := ' ' + Trim(Copy(Line, Delimiter + 1, MaxInt)) + ' ';
      {$IFDEF CPUAARCH64}
      if Trim(Copy(Line, 1, Delimiter - 1)) = 'Features' then
        Exit(Pos(' sha2 ', Features) > 0);
      {$ELSE}
      if Trim(Copy(Line, 1, Delimiter - 1)) = 'flags' then
        Exit((Pos(' sha_ni ', Features) > 0) and
          (Pos(' ssse3 ', Features) > 0) and (Pos(' sse4_1 ', Features) > 0));
      {$ENDIF}
    end;
    Result := False;
  finally
    CloseFile(CPUInfo);
  end;
end;

procedure TSHA256NISTVectors.TestInstructionDispatch;
var
  BeforeCount: SizeInt;
begin
  BeforeCount := SHA256InstructionBlocks;
  TestAbc;
  if LinuxReportsSHA256Instructions then
    Expect<SizeInt>(SHA256InstructionBlocks - BeforeCount).ToBe(1);
end;

procedure TSHA256NISTVectors.TestForcedPortableVectors;
var
  BeforeCount: SizeInt;
begin
  BeforeCount := SHA256InstructionBlocks;
  SHA256ForcePortable := True;
  try
    TestEmptyString;
    TestAbc;
    TestExactlyOneBlock;
    TestSpansTwoBlocks;
    TestLongLength;
    Expect<SizeInt>(SHA256InstructionBlocks - BeforeCount).ToBe(0);
  finally
    SHA256ForcePortable := False;
  end;
end;

procedure TSHA256NISTVectors.TestVariedStreamingUpdates;
var
  Context: TSHA256Context;
  Digest: TSHA256Digest;
  Bytes: TBytes;
  Expected: string;
  Sample, Index, Offset, Take: Integer;
  Seed: Cardinal;

  function NextRandom(const AUpperBound: Cardinal): Cardinal;
  begin
    Seed := Seed xor (Seed shl 13);
    Seed := Seed xor (Seed shr 17);
    Seed := Seed xor (Seed shl 5);
    Result := Seed mod AUpperBound;
  end;

begin
  Seed := $e551f96c;
  for Sample := 0 to 511 do
  begin
    if Sample < 256 then SetLength(Bytes, Sample)
    else SetLength(Bytes, NextRandom(65537));
    for Index := 0 to High(Bytes) do
      Bytes[Index] := Byte(NextRandom(256));

    SHA256ForcePortable := True;
    try
      Expected := SHA256Hex(Bytes);
    finally
      SHA256ForcePortable := False;
    end;

    SHA256Init(Context);
    Offset := 0;
    while Offset < Length(Bytes) do
    begin
      Take := 1 + NextRandom(257);
      if Take > Length(Bytes) - Offset then Take := Length(Bytes) - Offset;
      SHA256Update(Context, Bytes[Offset], Take);
      Inc(Offset, Take);
    end;
    SHA256Final(Context, Digest);
    Expect<string>(SHA256DigestHex(Digest)).ToBe(Expected);
  end;
end;
{$ENDIF}

procedure TSHA256NISTVectors.SetupTests;
begin
  Test('empty string vector',                  TestEmptyString);
  Test('"abc" vector',                         TestAbc);
  Test('56-byte vector (block-boundary pad)',  TestExactlyOneBlock);
  Test('1,000,000 "a" vector (multi-block)',   TestSpansTwoBlocks);
  {$IFDEF MSWINDOWS}
  Test('aborting a hash rewinds the stream and releases its Windows handle',
    TestStreamAbortReleasesHash);
  {$IFDEF CPU64}
  Test('an incremental update crosses the Windows hash count limit',
    TestUpdateOverWindowsCountLimit);
  {$ENDIF}
  {$ENDIF}
  Test('length exceeds 4 GiB', TestLongLength);
  {$IFDEF TEST_SHA256_INSTRUCTIONS}
  Test('a capable CPU handles a complete SHA-256 block', TestInstructionDispatch);
  Test('known answers with forced portable compression', TestForcedPortableVectors);
  Test('varied streaming updates match the portable digest', TestVariedStreamingUpdates);
  {$ENDIF}
end;

{ ── THashTreePaths ───────────────────────────────────────────────── }

procedure THashTreePaths.ResetScratch;
begin
  WipeDir(FScratch);
  ForceDirectories(FScratch);
end;

procedure THashTreePaths.BeforeAll;
begin
  FScratch := ExpandFileName('build/tests/tmp/hash-tree-'
    + IntToStr(GetProcessID));
  ResetScratch;
end;

procedure THashTreePaths.AfterAll;
begin
  WipeDir(FScratch);
end;

procedure THashTreePaths.TestCanonicalPathReplacesSourceDelimiter;
begin
  Expect<string>(CanonicalTreeHashPath('nested\file.txt', '\'))
    .ToBe('nested' + TREE_HASH_PATH_SEPARATOR + 'file.txt');
  { A backslash is a legal filename character on POSIX: with '/' as the
    source delimiter it must survive canonicalisation untouched. }
  Expect<string>(CanonicalTreeHashPath('nested\file.txt', '/'))
    .ToBe('nested\file.txt');
end;

procedure THashTreePaths.TestNormalizeConvertsCrlfToLf;
begin
  { CRLF text folds to exactly its LF form — the content analogue of the
    path canonicalisation, so a Windows checkout hashes as its LF tree. }
  Expect<string>(SHA256Hex(NormalizeTreeHashContent(
    StringAsBytes('a'#13#10'b'#13#10'c'))))
    .ToBe(SHA256Hex(StringAsBytes('a'#10'b'#10'c')));
end;

procedure THashTreePaths.TestNormalizePreservesLoneCr;
begin
  { A CR not followed by LF survives untouched (git's convention). }
  Expect<string>(SHA256Hex(NormalizeTreeHashContent(
    StringAsBytes('a'#13'b'#13))))
    .ToBe(SHA256Hex(StringAsBytes('a'#13'b'#13)));
end;

procedure THashTreePaths.TestNormalizeLeavesBinaryVerbatim;
var
  Bin: TBytes;
begin
  { A NUL byte marks the content binary: its embedded CRLF must NOT fold,
    so the exact bytes reach the digest. }
  Bin := StringAsBytes('a'#13#10#0'b'#13#10);
  Expect<string>(SHA256Hex(NormalizeTreeHashContent(Bin)))
    .ToBe(SHA256Hex(Bin));
end;

procedure THashTreePaths.TestNormalizeEmptyInput;
begin
  Expect<Integer>(Length(NormalizeTreeHashContent(nil))).ToBe(0);
end;

procedure THashTreePaths.TestCrlfTreeHashesEqualLf;
var
  CrlfDigest, LfDigest: string;
begin
  { End-to-end: a CRLF working tree and its LF twin produce one digest. }
  ResetScratch;
  WriteFixtureBytes(FScratch + PathDelim + 'unit.pas',
    StringAsBytes('unit A;'#13#10'begin'#13#10'end.'#13#10));
  CrlfDigest := HashTree(FScratch);
  ResetScratch;
  WriteFixtureBytes(FScratch + PathDelim + 'unit.pas',
    StringAsBytes('unit A;'#10'begin'#10'end.'#10));
  LfDigest := HashTree(FScratch);
  Expect<string>(CrlfDigest).ToBe(LfDigest);
end;

procedure THashTreePaths.SetupTests;
begin
  Test('canonical path replaces the supplied source delimiter',
    TestCanonicalPathReplacesSourceDelimiter);
  Test('normalize folds CRLF content to its LF form',
    TestNormalizeConvertsCrlfToLf);
  Test('normalize preserves a lone CR',
    TestNormalizePreservesLoneCr);
  Test('normalize leaves NUL-bearing binary verbatim',
    TestNormalizeLeavesBinaryVerbatim);
  Test('normalize returns empty for empty input',
    TestNormalizeEmptyInput);
  Test('CRLF tree hashes equal its LF twin',
    TestCrlfTreeHashesEqualLf);
end;

function ReadFixtureText(const APath: string): RawByteString;
var Stream: TFileStream;
begin
  Stream := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    SetLength(Result, Stream.Size);
    if Length(Result) > 0 then Stream.ReadBuffer(Result[1], Length(Result));
  finally
    Stream.Free;
  end;
end;

{ ── TTreeDigestV2 ──────────────────────────────────────────────── }

{ Heap tracking for the streaming bound: a wrapper memory manager counts the
  bytes live between Begin and End and records their peak. The test runs
  single-threaded while it is installed. }
var
  TrackedPrevious: TMemoryManager;
  TrackedCurrent, TrackedPeak: PtrInt;

function TrackedGetMem(ASize: PtrUInt): Pointer;
begin
  Result := TrackedPrevious.GetMem(ASize);
  if Result <> nil then
  begin
    Inc(TrackedCurrent, PtrInt(TrackedPrevious.MemSize(Result)));
    if TrackedCurrent > TrackedPeak then TrackedPeak := TrackedCurrent;
  end;
end;

function TrackedFreeMem(APointer: Pointer): PtrUInt;
begin
  if APointer <> nil then
    Dec(TrackedCurrent, PtrInt(TrackedPrevious.MemSize(APointer)));
  Result := TrackedPrevious.FreeMem(APointer);
end;

function TrackedFreeMemSize(APointer: Pointer; ASize: PtrUInt): PtrUInt;
begin
  if APointer <> nil then
    Dec(TrackedCurrent, PtrInt(TrackedPrevious.MemSize(APointer)));
  Result := TrackedPrevious.FreeMemSize(APointer, ASize);
end;

function TrackedAllocMem(ASize: PtrUInt): Pointer;
begin
  Result := TrackedPrevious.AllocMem(ASize);
  if Result <> nil then
  begin
    Inc(TrackedCurrent, PtrInt(TrackedPrevious.MemSize(Result)));
    if TrackedCurrent > TrackedPeak then TrackedPeak := TrackedCurrent;
  end;
end;

function TrackedReAllocMem(var APointer: Pointer; ASize: PtrUInt): Pointer;
var Before: PtrInt;
begin
  Before := 0;
  if APointer <> nil then Before := PtrInt(TrackedPrevious.MemSize(APointer));
  Result := TrackedPrevious.ReAllocMem(APointer, ASize);
  Dec(TrackedCurrent, Before);
  if APointer <> nil then
    Inc(TrackedCurrent, PtrInt(TrackedPrevious.MemSize(APointer)));
  if TrackedCurrent > TrackedPeak then TrackedPeak := TrackedCurrent;
end;

procedure BeginHeapTracking;
var Tracking: TMemoryManager;
begin
  GetMemoryManager(TrackedPrevious);
  Tracking := TrackedPrevious;
  Tracking.GetMem := TrackedGetMem;
  Tracking.FreeMem := TrackedFreeMem;
  Tracking.FreeMemSize := TrackedFreeMemSize;
  Tracking.AllocMem := TrackedAllocMem;
  Tracking.ReAllocMem := TrackedReAllocMem;
  TrackedCurrent := 0;
  TrackedPeak := 0;
  SetMemoryManager(Tracking);
end;

procedure EndHeapTracking;
begin
  SetMemoryManager(TrackedPrevious);
end;

{ A fixture file whose name is given as UTF-16. Windows creates it through
  CreateFileW, so no ANSI code page is involved; POSIX creates the strictly
  converted UTF-8 bytes. }
procedure WriteNamedFixture(const ADirectory: string;
  const AName: UnicodeString; const ABytes: TBytes);
{$IFDEF MSWINDOWS}
var Handle: THandle; Written: DWORD;
begin
  ForceDirectories(ADirectory);
  Handle := CreateFileW(PWideChar(UnicodeString(ADirectory) + '\' + AName),
    GENERIC_WRITE, 0, nil, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, 0);
  if Handle = INVALID_HANDLE_VALUE then
    raise Exception.Create('fixture: CreateFileW failed for '
      + EscapeUTF16Name(AName));
  try
    Written := 0;
    if (Length(ABytes) > 0)
       and not WriteFile(Handle, ABytes[0], Length(ABytes), Written, nil) then
      raise Exception.Create('fixture: WriteFile failed');
  finally
    CloseHandle(Handle);
  end;
end;
{$ELSE}
var Name: RawByteString;
begin
  if not StrictUTF16ToUTF8(AName, Name) then
    raise Exception.Create('fixture: malformed UTF-16 name');
  WriteFixtureBytes(ADirectory + '/' + Name, ABytes);
end;
{$ENDIF}

{ Removes the flat fixture files of ADirectory by their UTF-16 names: the
  ANSI-path WipeDir cannot name a file outside the code page on Windows. }
procedure RemoveNamedFixtures(const ADirectory: string);
{$IFDEF MSWINDOWS}
var Find: THandle; Data: TWin32FindDataW; Name: UnicodeString;
begin
  Find := FindFirstFileW(PWideChar(UnicodeString(ADirectory) + '\*'), Data);
  if Find = INVALID_HANDLE_VALUE then Exit;
  try
    repeat
      Name := PWideChar(@Data.cFileName[0]);
      if (Name = '.') or (Name = '..') then Continue;
      if (Data.dwFileAttributes and FILE_ATTRIBUTE_DIRECTORY) = 0 then
        DeleteFileW(PWideChar(UnicodeString(ADirectory) + '\' + Name));
    until not FindNextFileW(Find, Data);
  finally
    Windows.FindClose(Find);
  end;
end;
{$ELSE}
begin
end;
{$ENDIF}

function Utf16(const ACodeUnits: array of Word): UnicodeString;
var i: Integer;
begin
  SetLength(Result, Length(ACodeUnits));
  for i := 0 to High(ACodeUnits) do Result[i + 1] := WideChar(ACodeUnits[i]);
end;

function BytesToHex(const ABytes: RawByteString): string;
var i: Integer;
begin
  Result := '';
  for i := 1 to Length(ABytes) do
    Result := Result + LowerCase(IntToHex(Ord(ABytes[i]), 2));
end;

procedure TTreeDigestV2.ResetScratch;
begin
  WipeDir(FScratch);
  ForceDirectories(FScratch);
end;

procedure TTreeDigestV2.BeforeAll;
begin
  FScratch := ExpandFileName('build/tests/tmp/tree2-'
    + IntToStr(GetProcessID));
  ResetScratch;
end;

procedure TTreeDigestV2.AfterAll;
begin
  WipeDir(FScratch);
end;

procedure TTreeDigestV2.Put(const ARelative: string; const AContent: string);
begin
  WriteFixtureBytes(FScratch + PathDelim + StringReplace(ARelative, '/',
    PathDelim, [rfReplaceAll]), StringAsBytes(AContent));
end;

procedure TTreeDigestV2.ExpectDigest(const ATree2: string);
begin
  Expect<string>(HashTree(FScratch)).ToBe(TREE_DIGEST_PREFIX + ATree2);
end;

procedure TTreeDigestV2.TestEmptyDirectoryVector;
begin
  ResetScratch;
  ExpectDigest(
    '27822f587b72b705a08f0c9865fe020a44bbd681b87df7462f2cc46af0e33ab7');
end;

procedure TTreeDigestV2.TestNestedVector;
begin
  ResetScratch;
  Put('alpha.txt', 'alpha');
  Put('nested/beta.bin', 'beta');
  Put('nested/deeper/gamma.txt', 'gamma');
  ExpectDigest(
    '24a5a83e163c4c78a47b5c93c5f7061ed40cff21bf794d2237e88d40114947ae');
end;

procedure TTreeDigestV2.TestFoldOrderVector;
begin
  ResetScratch;
  Put('leaf-ca-true.cnf', 'ca=true'#10);
  Put('leaf.cnf', 'leaf'#10);
  Put('README.md', '# fixture'#10);
  Put('sub/a-b.pas', 'unit ab;'#10);
  Put('sub/ab.pas', 'unit ab2;'#10);
  ExpectDigest(
    'c832919ae78620edac02c29d991b78b2895023c181110c3095d4b1759ed666b1');
end;

const
  JSON_MANIFEST = '[package]'#10'name = "json"'#10'version = "1.3.0"'#10
    + 'units = ["source"]'#10;
  JSON_UNIT_TAIL = '{ 1.3.0 }'#10'interface'#10'implementation'#10'end.'#10;

procedure TTreeDigestV2.TestIssue352Vectors;
var Tree2Original: string;
begin
  { #352 moved bytes from a unit to a filename. }
  ResetScratch;
  Put('lwpt.toml', JSON_MANIFEST);
  Put('source/json.pas', 'unit json;'#10 + JSON_UNIT_TAIL);
  ExpectDigest(
    '10e083e1804357e2376467dedbb598b3059e7a69bd18f125498e5e92efca1c1a');
  Tree2Original := HashTree(FScratch);
  ResetScratch;
  Put('lwpt.toml', JSON_MANIFEST);
  Put('source/json.pas', '');
  Put('unit json;', JSON_UNIT_TAIL);
  ExpectDigest(
    '67817df420cfac5318569f13b72d82082cc28f3e889aacaf392e37bfaf14943d');
  Expect<Boolean>(HashTree(FScratch) <> Tree2Original).ToBe(True);
end;

procedure TTreeDigestV2.TestContentVectors;
begin
  ResetScratch;
  Put('unit.pas', 'unit A;'#13#10'begin'#13#10'end.'#13#10);
  ExpectDigest(
    '7c177c9e38d6e6f87d4fcbc81e5af3e89d41ab13806c2ecc13cedcd74681bd8c');
  ResetScratch;
  Put('unit.pas', 'unit A;'#10'begin'#10'end.'#10);
  ExpectDigest(
    '7c177c9e38d6e6f87d4fcbc81e5af3e89d41ab13806c2ecc13cedcd74681bd8c');
  ResetScratch;
  Put('blob.bin', 'a'#13#10#0'b'#13#10);
  ExpectDigest(
    'cf31319e6c1d6b3e75f2fbece1f5f6d4d97f9105a455a7ca4511a123808c3836');
  ResetScratch;
  Put('blob.bin', 'a'#10#0'b'#10);
  ExpectDigest(
    'e51425a5ce78cb9d69d51f068373e691b794c9b31c8b65ec522c5761a6650d7e');
  ResetScratch;
  Put('cr.txt', 'a'#13'b'#13);
  ExpectDigest(
    '6767b67a1459191651578f01c861b4e6b7681825da5449dbdb7087c74bb1b5eb');
  ResetScratch;
  Put('empty.pas', '');
  ExpectDigest(
    '86d302c47f0b9d1c94fd0385467be28c3d31fef8f03df93345c0203295b9df32');
end;

procedure TTreeDigestV2.TestNonAsciiVectors;
begin
  ResetScratch;
  try
    WriteNamedFixture(FScratch, Utf16([Ord('s'), $00FC, $00DF, Ord('.'),
      Ord('p'), Ord('a'), Ord('s')]), StringAsBytes('unit s;'#10));
    ExpectDigest(
      '8398b468076302b8f9cf0a930f6e7d129f7201c6896bafabe2674385c7a25069');
  finally
    RemoveNamedFixtures(FScratch);
  end;
  { U+1D518 is the surrogate pair D835 DD18: on Windows this exercises the
    pair's conversion to its four-byte UTF-8 form. }
  ResetScratch;
  try
    WriteNamedFixture(FScratch, Utf16([$D835, $DD18, Ord('.'), Ord('p'),
      Ord('a'), Ord('s')]), StringAsBytes('unit u;'#10));
    ExpectDigest(
      '07c9aecdbc478349c8f2c275ff6e01717a166118cd2e2e8f1089b9be5486fe8a');
  finally
    RemoveNamedFixtures(FScratch);
  end;
end;

procedure TTreeDigestV2.TestCaseCollisionVector;
begin
  { Only case-sensitive filesystems can hold both names; each creation
    order must give the tiebreak's digest. }
  ResetScratch;
  Put('a.pas', 'unit a;'#10);
  Put('A.pas', 'unit A;'#10);
  ExpectDigest(
    'ce003a228b9696df3a9f38e525a88fc8e295feb855f7850e9ac49a6615c4256a');
  ResetScratch;
  Put('A.pas', 'unit A;'#10);
  Put('a.pas', 'unit a;'#10);
  ExpectDigest(
    'ce003a228b9696df3a9f38e525a88fc8e295feb855f7850e9ac49a6615c4256a');
end;

procedure TTreeDigestV2.TestComparatorTiebreak;
var Paths: TStringList;
begin
  Paths := TStringList.Create;
  try
    Paths.Add('a.pas');
    Paths.Add('A.pas');
    Paths.CustomSort(@TreeHashPathCompare);
    Expect<string>(Paths[0] + '|' + Paths[1]).ToBe('A.pas|a.pas');
    Paths.Clear;
    Paths.Add('A.pas');
    Paths.Add('a.pas');
    Paths.CustomSort(@TreeHashPathCompare);
    Expect<string>(Paths[0] + '|' + Paths[1]).ToBe('A.pas|a.pas');
  finally
    Paths.Free;
  end;
end;

procedure TTreeDigestV2.TestRecordEncoding;
var Expected: TBytes; Stream: string; Size: Int64; Digest: TSHA256Digest;
  Bytes: TBytesStream;
  {$IF DEFINED(DARWIN) OR DEFINED(MSWINDOWS)}
  NativeCount: SizeInt;
  {$ENDIF}
begin
  { One file `alpha.txt` holding `alpha`: magic, then 01, 00000009, the
    path, 0000000000000005, and SHA-256("alpha"). }
  Bytes := TBytesStream.Create(StringAsBytes('alpha'));
  try
    {$IF DEFINED(DARWIN) OR DEFINED(MSWINDOWS)}
    NativeCount := NativeSHA256Count;
    {$ENDIF}
    Digest := TreeContentDigest(Bytes, Size);
    {$IF DEFINED(DARWIN) OR DEFINED(MSWINDOWS)}
    Expect<Boolean>(NativeSHA256Count > NativeCount).ToBe(True);
    {$ENDIF}
  finally
    Bytes.Free;
  end;
  Expect<Int64>(Size).ToBe(5);
  Expect<string>(SHA256DigestHex(Digest))
    .ToBe(SHA256Hex(StringAsBytes('alpha')));
  Stream := 'sha256-tree2'#0 + #1 + #0#0#0#9 + 'alpha.txt'
    + #0#0#0#0#0#0#0#5;
  Expected := StringAsBytes(Stream);
  SetLength(Expected, Length(Expected) + 32);
  Move(Digest[0], Expected[Length(Stream)], 32);
  ResetScratch;
  Put('alpha.txt', 'alpha');
  Expect<string>(HashTree(FScratch))
    .ToBe(TREE_DIGEST_PREFIX + SHA256Hex(Expected));
end;

procedure TTreeDigestV2.TestStreamingEqualsBuffered;

  procedure Check(const ALabel: string; const AData: TBytes);
  var Stream: TBytesStream; Size: Int64; Digest: TSHA256Digest;
    Normalized: TBytes;
  begin
    Normalized := NormalizeTreeHashContent(AData);
    Stream := TBytesStream.Create(AData);
    try
      Digest := TreeContentDigest(Stream, Size);
    finally
      Stream.Free;
    end;
    if SHA256DigestHex(Digest) <> SHA256Hex(Normalized) then
      Fail('streamed digest differs for ' + ALabel);
    Expect<string>(SHA256DigestHex(Digest)).ToBe(SHA256Hex(Normalized));
    Expect<Int64>(Size).ToBe(Length(Normalized));
  end;

  function Text(const ACount: Integer): TBytes;
  var i: Integer;
  begin
    SetLength(Result, ACount);
    for i := 0 to ACount - 1 do Result[i] := Ord('a') + i mod 23;
  end;

var
  Chunk, i: Integer;
  Data: TBytes;
begin
  Chunk := TREE_DIGEST_CHUNK_BYTES;
  Check('empty', nil);
  for i := -1 to 1 do
  begin
    Data := Text(Chunk + i);
    Data[10] := TREE_HASH_BYTE_CR;
    Data[11] := TREE_HASH_BYTE_LF;
    Check('size chunk' + IntToStr(i), Data);
  end;
  { A CR as the last byte of a chunk followed by an LF in the next. }
  Data := Text(Chunk + 5);
  Data[Chunk - 1] := TREE_HASH_BYTE_CR;
  Data[Chunk] := TREE_HASH_BYTE_LF;
  Check('CR at chunk end before LF', Data);
  { A CR as the last byte of a chunk followed by another byte, or a CR. }
  Data := Text(Chunk + 5);
  Data[Chunk - 1] := TREE_HASH_BYTE_CR;
  Check('lone CR at chunk end', Data);
  Data := Text(Chunk + 5);
  Data[Chunk - 1] := TREE_HASH_BYTE_CR;
  Data[Chunk] := TREE_HASH_BYTE_CR;
  Data[Chunk + 1] := TREE_HASH_BYTE_LF;
  Check('CR CR LF across the chunk end', Data);
  { A CR at end of file, at a chunk boundary and inside a chunk. }
  Data := Text(Chunk);
  Data[Chunk - 1] := TREE_HASH_BYTE_CR;
  Check('CR at end of file on the chunk boundary', Data);
  Data := Text(7);
  Data[6] := TREE_HASH_BYTE_CR;
  Check('CR at end of a short file', Data);
  { A NUL only in the last chunk, after CRLFs in the first: binary. }
  Data := Text(Chunk + 100);
  for i := 0 to 20 do
  begin
    Data[i * 3] := TREE_HASH_BYTE_CR;
    Data[i * 3 + 1] := TREE_HASH_BYTE_LF;
  end;
  Data[Chunk + 50] := TREE_HASH_BYTE_NUL;
  Check('NUL in the last chunk after CRLFs', Data);
end;

procedure TTreeDigestV2.TestTreeIsNotBuffered;
const
  FILE_MEBIBYTES = 64;
  LIMIT_BYTES = 1024 * 1024;
var
  Stream: TFileStream;
  Block: TBytes;
  i: Integer;
  Digest: string;
  Peak: PtrInt;
begin
  { One 64 MiB file of NUL bytes: binary, so the normalized context stops at
    the first byte and only the raw context runs. }
  ResetScratch;
  SetLength(Block, 1024 * 1024);
  FillChar(Block[0], Length(Block), 0);
  Stream := TFileStream.Create(FScratch + PathDelim + 'large.bin', fmCreate);
  try
    for i := 1 to FILE_MEBIBYTES do Stream.WriteBuffer(Block[0], Length(Block));
  finally
    Stream.Free;
  end;
  SetLength(Block, 0);
  { The tracker is live: a 2 MiB allocation shows in its peak. }
  BeginHeapTracking;
  try
    SetLength(Block, 2 * LIMIT_BYTES);
    Peak := TrackedPeak;
    SetLength(Block, 0);
  finally
    EndHeapTracking;
  end;
  Expect<Boolean>(Peak >= 2 * LIMIT_BYTES).ToBe(True);
  BeginHeapTracking;
  try
    Digest := HashTree(FScratch);
  finally
    EndHeapTracking;
  end;
  Peak := TrackedPeak;
  Expect<Boolean>(IsTreeDigest(Digest)).ToBe(True);
  if Peak >= LIMIT_BYTES then
    Fail('hashing a 64 MiB file raised peak heap use by '
      + IntToStr(Peak) + ' bytes');
  Expect<Boolean>(Peak < LIMIT_BYTES).ToBe(True);
end;

procedure TTreeDigestV2.TestStrictUTF16Conversion;
var UTF8: RawByteString;
begin
  { A correctly paired surrogate converts to its four-byte form. }
  Expect<Boolean>(StrictUTF16ToUTF8(Utf16([$D835, $DD18]), UTF8)).ToBe(True);
  Expect<string>(BytesToHex(UTF8)).ToBe('f09d9498');
  Expect<Boolean>(StrictUTF16ToUTF8(Utf16([Ord('s'), $00FC, $00DF]), UTF8))
    .ToBe(True);
  Expect<string>(BytesToHex(UTF8)).ToBe('73c3bcc39f');
  { Unpaired or reversed surrogates fail; they are never replaced with
    U+FFFD, which would merge distinct names. }
  Expect<Boolean>(StrictUTF16ToUTF8(Utf16([Ord('a'), $D800]), UTF8))
    .ToBe(False);
  Expect<Boolean>(StrictUTF16ToUTF8(Utf16([$DC00, Ord('a')]), UTF8))
    .ToBe(False);
  Expect<Boolean>(StrictUTF16ToUTF8(Utf16([$DC00, $D800]), UTF8)).ToBe(False);
  Expect<Boolean>(StrictUTF16ToUTF8(Utf16([$D800, Ord('b')]), UTF8))
    .ToBe(False);
  Expect<string>(EscapeUTF16Name(Utf16([Ord('a'), $D800])))
    .ToBe('a\ud800');
end;

procedure TTreeDigestV2.TestWellFormedPaths;
begin
  Expect<Boolean>(IsWellFormedTreePath('source/json.pas')).ToBe(True);
  Expect<Boolean>(IsWellFormedTreePath('s'#$C3#$BC#$C3#$9F'.pas')).ToBe(True);
  Expect<Boolean>(IsWellFormedTreePath(#$F0#$9D#$94#$98'.pas')).ToBe(True);
  Expect<Boolean>(IsWellFormedTreePath('')).ToBe(False);
  Expect<Boolean>(IsWellFormedTreePath('bad'#$FF'.pas')).ToBe(False);
  { Overlong '/', a UTF-8-encoded surrogate, beyond U+10FFFF, truncated. }
  Expect<Boolean>(IsWellFormedTreePath(#$C0#$AF)).ToBe(False);
  Expect<Boolean>(IsWellFormedTreePath(#$ED#$A0#$80)).ToBe(False);
  Expect<Boolean>(IsWellFormedTreePath(#$F4#$90#$80#$80)).ToBe(False);
  Expect<Boolean>(IsWellFormedTreePath('a'#$C3)).ToBe(False);
  Expect<Boolean>(IsWellFormedTreePath('a'#0'b')).ToBe(False);
  Expect<string>(EscapeTreePath('bad'#$FF'.pas')).ToBe('bad\xff.pas');
end;

procedure TTreeDigestV2.ExpectDigestFailure(const AContains: string);
var Raised: Boolean;
begin
  Raised := False;
  try
    HashTree(FScratch);
  except
    on E: EVerifyError do
    begin
      Raised := True;
      if Pos(AContains, E.Message) = 0 then
        Fail('expected the digest error to name ' + AContains + '; got: '
          + E.Message);
    end;
  end;
  Expect<Boolean>(Raised).ToBe(True);
end;

procedure TTreeDigestV2.TestMalformedPosixNameFails;
begin
  { Linux stores any byte string; the digest fails closed and names it. }
  ResetScratch;
  Put('ok.pas', 'unit ok;'#10);
  WriteFixtureBytes(FScratch + '/bad'#$FF'.pas', StringAsBytes('x'));
  ExpectDigestFailure('bad\xff.pas');
end;

procedure TTreeDigestV2.TestMalformedWindowsNamesFail;

  { NTFS stores unpaired surrogates. Wine maps names onto a host
    filesystem that cannot, so there only the conversion is checked. }
  function RunningUnderWine: Boolean;
  {$IFDEF MSWINDOWS}
  var Module: HMODULE;
  begin
    Module := GetModuleHandle('ntdll.dll');
    Result := (Module <> 0)
      and (GetProcAddress(Module, 'wine_get_version') <> nil);
  end;
  {$ELSE}
  begin
    Result := False;
  end;
  {$ENDIF}

  procedure Check(const ANames: array of UnicodeString; const AContains: string);
  var k: Integer; UTF8: RawByteString;
  begin
    ResetScratch;
    try
      if RunningUnderWine then
      begin
        for k := 0 to High(ANames) do
          Expect<Boolean>(StrictUTF16ToUTF8(ANames[k], UTF8)).ToBe(False);
        Exit;
      end;
      for k := 0 to High(ANames) do
        WriteNamedFixture(FScratch, ANames[k], StringAsBytes('x'));
      ExpectDigestFailure(AContains);
    finally
      RemoveNamedFixtures(FScratch);
    end;
  end;

begin
  Check([Utf16([Ord('a'), $D800, Ord('.'), Ord('p')])], 'a\ud800.p');
  Check([Utf16([Ord('a'), $DC00, Ord('.'), Ord('p')])], 'a\udc00.p');
  Check([Utf16([Ord('a'), $DC00, $D800, Ord('.'), Ord('p')])],
    'a\udc00\ud800.p');
  { Two names that U+FFFD replacement would merge never yield a digest. }
  Check([Utf16([Ord('m'), $D800]), Utf16([Ord('m'), $DC00])], 'm\ud');
end;

{$IFDEF UNIX}
procedure TTreeDigestV2.TestCopyDirTreeLinkParity;
var Source, Copied: string;
begin
  { A file link is read through and a directory link is omitted, exactly as
    CopyDirTree copies them, so rollback retention validates. }
  ResetScratch;
  Source := FScratch + '/src';
  Copied := FScratch + '/copy';
  WriteFixtureBytes(Source + '/real.pas', StringAsBytes('unit real;'#10));
  WriteFixtureBytes(Source + '/dir/inner.pas', StringAsBytes('unit inner;'#10));
  if FpSymlink('real.pas', PAnsiChar(Source + '/link.pas')) <> 0 then
    raise Exception.Create('fixture: file link failed');
  if FpSymlink('dir', PAnsiChar(Source + '/dirlink')) <> 0 then
    raise Exception.Create('fixture: directory link failed');
  ForceDirectories(Copied);
  CopyDirTree(Source, Copied);
  Expect<string>(HashTree(Copied)).ToBe(HashTree(Source));
  Expect<Boolean>(FileExists(Copied + '/link.pas')).ToBe(True);
  Expect<Boolean>(DirectoryExists(Copied + '/dirlink')).ToBe(False);
end;

procedure TTreeDigestV2.TestFindTreeLinkNamesEveryLinkKind;
begin
  ResetScratch;
  Put('source/a.pas', 'unit a;'#10);
  Expect<string>(FindTreeLink(FScratch)).ToBe('');
  if FpSymlink('a.pas', PAnsiChar(FScratch + '/source/f.pas')) <> 0 then
    raise Exception.Create('fixture: file link failed');
  Expect<string>(FindTreeLink(FScratch)).ToBe('source/f.pas');
  ResetScratch;
  Put('source/a.pas', 'unit a;'#10);
  if FpSymlink('source', PAnsiChar(FScratch + '/d')) <> 0 then
    raise Exception.Create('fixture: directory link failed');
  Expect<string>(FindTreeLink(FScratch)).ToBe('d');
  ResetScratch;
  Put('source/a.pas', 'unit a;'#10);
  if FpSymlink('missing', PAnsiChar(FScratch + '/source/gone')) <> 0 then
    raise Exception.Create('fixture: dangling link failed');
  Expect<string>(FindTreeLink(FScratch)).ToBe('source/gone');
end;
{$ELSE}
procedure TTreeDigestV2.TestCopyDirTreeLinkParity;
begin
end;

procedure TTreeDigestV2.TestFindTreeLinkNamesEveryLinkKind;
begin
end;
{$ENDIF}

procedure TTreeDigestV2.TestMissingDirectoryFails;
var Raised: Boolean;
begin
  Raised := False;
  try
    HashTree(FScratch + PathDelim + 'absent');
  except
    on E: EVerifyError do Raised := True;
  end;
  Expect<Boolean>(Raised).ToBe(True);
end;

procedure TTreeDigestV2.TestIsTreeDigest;
begin
  Expect<Boolean>(IsTreeDigest(TREE_DIGEST_PREFIX + StringOfChar('a', 64)))
    .ToBe(True);
  Expect<Boolean>(IsTreeDigest('sha256:' + StringOfChar('a', 64))).ToBe(False);
  Expect<Boolean>(IsTreeDigest(TREE_DIGEST_PREFIX + StringOfChar('A', 64)))
    .ToBe(False);
  Expect<Boolean>(IsTreeDigest(TREE_DIGEST_PREFIX + StringOfChar('a', 63)))
    .ToBe(False);
  Expect<Boolean>(IsTreeDigest('sha256:(unfetched)')).ToBe(False);
end;

procedure TTreeDigestV2.TestRetentionRecordsTree2Snapshot;
var Live, Backup: string; Meta: TStringList;
begin
  ResetScratch;
  Live := FScratch + PathDelim + 'module';
  WriteFixtureBytes(Live + PathDelim + 'a.pas', StringAsBytes('unit a;'#10));
  Expect<Boolean>(AtomicRetainPath(Live, FScratch, 'm', Backup)).ToBe(True);
  Meta := TStringList.Create;
  try
    Meta.LoadFromFile(Backup + '.rollback');
    Expect<string>(Meta[1]).ToBe('tree:' + HashTree(Live));
  finally
    Meta.Free;
  end;
  AtomicDiscardRetainedPath(Backup);
end;

procedure TTreeDigestV2.TestUnsupportedSidecarIsRefused;
var Live, Backup: string; Meta: TStringList;
begin
  ResetScratch;
  Live := FScratch + PathDelim + 'module';
  Backup := FScratch + PathDelim + 'rollback-module';
  { The previous writer's pinned digest below matches exactly this tree. }
  WriteFixtureBytes(Backup + PathDelim + 'alpha.txt', StringAsBytes('alpha'));
  WriteFixtureBytes(Backup + PathDelim + 'nested' + PathDelim + 'beta.bin',
    StringAsBytes('beta'));
  WriteFixtureBytes(Backup + PathDelim + 'nested' + PathDelim + 'deeper'
    + PathDelim + 'gamma.txt', StringAsBytes('gamma'));
  WriteFixtureBytes(Live + PathDelim + 'a.pas', StringAsBytes('changed'#10));
  Meta := TStringList.Create;
  try
    Meta.Add(Live);
    Meta.Add('tree:sha256:5c970f737e82874a0c3c6bde83813385951ef2a78125d709ac4b46f5812ba4d4');
    Meta.SaveToFile(Backup + '.rollback');
  finally
    Meta.Free;
  end;
  Expect<Boolean>(AtomicRestorePath(Backup, Live)).ToBe(False);
  Expect<string>(BytesToHex(ReadFixtureText(Live + PathDelim + 'a.pas')))
    .ToBe(BytesToHex('changed'#10));
  Expect<Boolean>(FileExists(Backup + '.rollback')).ToBe(True);
end;

procedure TTreeDigestV2.SetupTests;
begin
  Test('ADR-0052 vector: empty directory', TestEmptyDirectoryVector);
  Test('ADR-0052 vector: nested tree', TestNestedVector);
  Test('ADR-0052 vector: fold order', TestFoldOrderVector);
  Test('ADR-0052 vector: the #352 substitution changes the tree digest',
    TestIssue352Vectors);
  Test('ADR-0052 vectors: CRLF, LF, binary, lone CR, and empty content',
    TestContentVectors);
  Test('ADR-0052 vectors: non-ASCII and supplementary-plane names',
    TestNonAsciiVectors);
  {$IFDEF LINUX}
  Test('ADR-0052 vector: case collision in either creation order',
    TestCaseCollisionVector);
  {$ELSE}
  Skip('ADR-0052 vector: case collision in either creation order',
    TestCaseCollisionVector,
    'the default filesystem cannot hold names differing only in case');
  {$ENDIF}
  Test('the comparator orders a case collision A.pas first in either order',
    TestComparatorTiebreak);
  Test('one record is magic, type, length, path, size, and digest',
    TestRecordEncoding);
  Test('streamed per-file digests equal the buffered definition',
    TestStreamingEqualsBuffered);
  Test('hashing a 64 MiB file raises peak heap use by less than 1 MiB',
    TestTreeIsNotBuffered);
  Test('strict UTF-16 conversion rejects unpaired surrogates',
    TestStrictUTF16Conversion);
  Test('tree paths must be well-formed UTF-8', TestWellFormedPaths);
  {$IFDEF LINUX}
  Test('a name that is not UTF-8 fails the digest and is named',
    TestMalformedPosixNameFails);
  {$ELSE}
  Skip('a name that is not UTF-8 fails the digest and is named',
    TestMalformedPosixNameFails,
    'only Linux filesystems store arbitrary name bytes');
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Test('names with lone or reversed surrogates fail the digest',
    TestMalformedWindowsNamesFail);
  {$ELSE}
  Skip('names with lone or reversed surrogates fail the digest',
    TestMalformedWindowsNamesFail, 'UTF-16 names exist only on Windows');
  {$ENDIF}
  {$IFDEF UNIX}
  Test('a CopyDirTree copy with file and directory links hashes alike',
    TestCopyDirTreeLinkParity);
  Test('FindTreeLink names file, directory, and dangling links',
    TestFindTreeLinkNamesEveryLinkKind);
  {$ELSE}
  Skip('a CopyDirTree copy with file and directory links hashes alike',
    TestCopyDirTreeLinkParity, 'link fixtures need FpSymlink');
  Skip('FindTreeLink names file, directory, and dangling links',
    TestFindTreeLinkNamesEveryLinkKind, 'link fixtures need FpSymlink');
  {$ENDIF}
  Test('a missing directory fails the digest', TestMissingDirectoryFails);
  Test('IsTreeDigest accepts only the canonical tree2 form', TestIsTreeDigest);
  Test('rollback retention records a tree2 snapshot',
    TestRetentionRecordsTree2Snapshot);
  Test('a rollback with an unsupported tree digest leaves the module alone',
    TestUnsupportedSidecarIsRefused);
end;

{ ── TLoadManifestHappy ────────────────────────────────────────────── }

procedure TLoadManifestHappy.TestMinimalManifestNameAndVersion;
const
  INPUT =
    '[package]'#10 +
    'name = "minimal"'#10 +
    'version = "0.1.2"'#10;
var Man: TManifest;
begin
  Man := LoadManifest(WriteManifest('minimal', INPUT));
  Expect<string>(Man.Name).ToBe('minimal');
  Expect<string>(Man.Version).ToBe('0.1.2');
  Expect<Integer>(Length(Man.Deps)).ToBe(0);
  Expect<Integer>(Length(Man.BuildEntries)).ToBe(0);
end;

procedure TLoadManifestHappy.TestPackageUnitsArrayParsed;
const
  INPUT =
    '[package]'#10 +
    'name = "with-units"'#10 +
    'version = "0.1.0"'#10 +
    'units = ["src", "shared", "tools"]'#10;
var Man: TManifest;
begin
  Man := LoadManifest(WriteManifest('units', INPUT));
  Expect<Integer>(Length(Man.Units)).ToBe(3);
  Expect<string>(Man.Units[0]).ToBe('src');
  Expect<string>(Man.Units[1]).ToBe('shared');
  Expect<string>(Man.Units[2]).ToBe('tools');
end;

procedure TLoadManifestHappy.TestBuildEntriesTable;
const
  INPUT =
    '[package]'#10 +
    'name = "with-build-items"'#10 +
    'version = "1.0.0"'#10 +
    ''#10 +
    '[build]'#10 +
    'cli = { source = "src/cli.pas", output = "bin/cli" }'#10 +
    'tool = { source = "src/tool.pas", depends = ["cli"], '
    + 'flags = ["-dTOOL", "-k-ld_classic"] }'#10;
var Man: TManifest;
begin
  Man := LoadManifest(WriteManifest('build-items', INPUT));
  Expect<Integer>(Length(Man.BuildEntries)).ToBe(2);
  Expect<string>(Man.BuildEntries[0].Name).ToBe('cli');
  Expect<string>(Man.BuildEntries[0].Source).ToBe('src/cli.pas');
  Expect<string>(Man.BuildEntries[0].Output).ToBe('bin/cli');
  Expect<string>(Man.BuildEntries[1].Name).ToBe('tool');
  Expect<string>(Man.BuildEntries[1].Source).ToBe('src/tool.pas');
  Expect<string>(Man.BuildEntries[1].Output).ToBe('');
  Expect<Integer>(Length(Man.BuildEntries[1].Depends)).ToBe(1);
  Expect<string>(Man.BuildEntries[1].Depends[0]).ToBe('cli');
  Expect<Integer>(Length(Man.BuildEntries[1].Flags)).ToBe(2);
  Expect<string>(Man.BuildEntries[1].Flags[0]).ToBe('-dTOOL');
  Expect<string>(Man.BuildEntries[1].Flags[1]).ToBe('-k-ld_classic');
end;

procedure TLoadManifestHappy.TestVersionSection;
const
  INPUT =
    '[package]'#10 +
    'name = "with-version-baking"'#10 +
    'version = "2.0.0"'#10 +
    ''#10 +
    '[version]'#10 +
    'output = "src/Version.Generated.inc"'#10 +
    'prefix = "APP"'#10;
var Man: TManifest;
begin
  Man := LoadManifest(WriteManifest('version', INPUT));
  Expect<string>(Man.VersionIncOut).ToBe('src/Version.Generated.inc');
  Expect<string>(Man.VersionPrefix).ToBe('APP');
end;

procedure TLoadManifestHappy.TestManifestSnapshotBindsParsedBytes;
const
  INPUT =
    '[package]'#10 +
    'name = "snapshot"'#10 +
    'version = "1.2.3"'#10;
var
  ContentHash, Path: string;
  Man: TManifest;
begin
  Path := WriteManifest('snapshot', INPUT);
  Man := LoadManifestSnapshot(Path, ContentHash);

  Expect<string>(ContentHash).ToBe(SHA256File(Path));
  Expect<string>(Man.Name).ToBe('snapshot');
  Expect<string>(Man.Version).ToBe('1.2.3');
end;

procedure TLoadManifestHappy.TestRootCompilerProfilesParsed;
const
  INPUT =
    '[package]'#10 +
    'name = "compiler-profiles"'#10 +
    'version = "1.0.0"'#10 +
    ''#10 +
    '[compiler]'#10 +
    'default = "native"'#10 +
    ''#10 +
    '[compiler.profiles.native]'#10 +
    'driver = "fpc"'#10 +
    'command = "custom-fpc"'#10 +
    'args = ["--wrapped", "", "fpc"]'#10 +
    'version = "^3.2.0"'#10 +
    'inputs = ["tools/app.order", "toolchain"]'#10 +
    ''#10 +
    '[build]'#10 +
    'source = "source/app.pas"'#10 +
    'compiler = "native"'#10;
var
  Man: TManifest;
begin
  Man := LoadManifest(WriteManifest('compiler-profiles', INPUT));
  Expect<string>(Man.CompilerDefault).ToBe('native');
  Expect<Integer>(Length(Man.CompilerProfiles)).ToBe(1);
  Expect<string>(Man.CompilerProfiles[0].Driver).ToBe('fpc');
  Expect<string>(Man.CompilerProfiles[0].Runnable.Command).ToBe('custom-fpc');
  Expect<Integer>(Length(Man.CompilerProfiles[0].Runnable.Args)).ToBe(3);
  Expect<string>(Man.CompilerProfiles[0].Runnable.Args[0]).ToBe('--wrapped');
  Expect<string>(Man.CompilerProfiles[0].Runnable.Args[1]).ToBe('');
  Expect<string>(Man.CompilerProfiles[0].VersionConstraint).ToBe('^3.2.0');
  Expect<Integer>(Length(Man.CompilerProfiles[0].Inputs)).ToBe(2);
  Expect<string>(Man.CompilerProfiles[0].Inputs[0]).ToBe('tools/app.order');
  Expect<string>(Man.CompilerProfiles[0].Inputs[1]).ToBe('toolchain');
  Expect<string>(Man.BuildEntries[0].CompilerProfile).ToBe('native');
end;

procedure TLoadManifestHappy.TestBuildTargetTupleParsed;
const
  INPUT =
    '[package]'#10 +
    'name = "targeted"'#10 +
    'version = "1.0.0"'#10 +
    ''#10 +
    '[build.server]'#10 +
    'source = "source/server.pas"'#10 +
    'target = { os = "linux", architecture = "aarch64", abi = "gnu", environment = "container" }'#10;
var
  Man: TManifest;
begin
  Man := LoadManifest(WriteManifest('target-tuple', INPUT));
  Expect<Boolean>(Man.BuildEntries[0].HasTarget).ToBe(True);
  Expect<string>(Man.BuildEntries[0].Target.OS).ToBe('linux');
  Expect<string>(Man.BuildEntries[0].Target.Architecture).ToBe('aarch64');
  Expect<string>(Man.BuildEntries[0].Target.ABI).ToBe('gnu');
  Expect<string>(Man.BuildEntries[0].Target.Environment).ToBe('container');
end;

procedure TLoadManifestHappy.TestDependencyCompilerPolicyIgnored;
const
  INPUT =
    '[package]'#10 +
    'name = "dependency-compiler"'#10 +
    'version = "1.0.0"'#10 +
    ''#10 +
    '[compiler]'#10 +
    'default = "foreign"'#10 +
    ''#10 +
    '[compiler.profiles.foreign]'#10 +
    'driver = "foreign"'#10 +
    'command = "foreign-driver"'#10 +
    ''#10 +
    '[build]'#10 +
    'source = "source/app.pas"'#10 +
    'compiler = "foreign"'#10;
var
  Man: TManifest;
begin
  Man := LoadManifest(WriteManifest('dependency-compiler', INPUT), False);
  Expect<string>(Man.CompilerDefault).ToBe('');
  Expect<Integer>(Length(Man.CompilerProfiles)).ToBe(0);
  Expect<string>(Man.BuildEntries[0].CompilerProfile).ToBe('');
end;

procedure TLoadManifestHappy.SetupTests;
begin
  Test('minimal manifest: name + version',  TestMinimalManifestNameAndVersion);
  Test('[package] units array parsed',      TestPackageUnitsArrayParsed);
  Test('[build] table with output + bare-source entries', TestBuildEntriesTable);
  Test('[version] section parsed',          TestVersionSection);
  Test('manifest snapshot hashes the bytes it parses',
    TestManifestSnapshotBindsParsedBytes);
  Test('root compiler profiles and build selection are parsed',
    TestRootCompilerProfilesParsed);
  Test('build entries parse an independent complete target tuple',
    TestBuildTargetTupleParsed);
  Test('dependency compiler policy is ignored',
    TestDependencyCompilerPolicyIgnored);
end;

{ ── TLoadManifestValidation ───────────────────────────────────────── }

procedure TLoadManifestValidation.TestBareStringDepShorthandRejected;
const
  INPUT =
    '[package]'#10 +
    'name = "bare-shorthand"'#10 +
    'version = "0.1.0"'#10 +
    ''#10 +
    '[dependencies]'#10 +
    'horse = "^1.0.0"'#10;
begin
  { bare-string shorthand IS valid now, but "^1.0.0" doesn't parse
    as a source string (it looks like a SemVer range, not a locator). }
  ExpectManifestLoadError(
    WriteManifest('bare-shorthand', INPUT),
    'cannot parse dependency source',
    Self);
end;

procedure TLoadManifestValidation.TestDepWithoutSourceRejected;
const
  INPUT =
    '[package]'#10 +
    'name = "no-source"'#10 +
    'version = "0.1.0"'#10 +
    ''#10 +
    '[dependencies]'#10 +
    'horse = { version = "^1.0.0" }'#10;
begin
  ExpectManifestLoadError(
    WriteManifest('no-source', INPUT),
    'missing required "source"',
    Self);
end;

procedure TLoadManifestValidation.TestDepWithHttpSourceRejected;
const
  INPUT =
    '[package]'#10 +
    'name = "http-source"'#10 +
    'version = "0.1.0"'#10 +
    ''#10 +
    '[dependencies]'#10 +
    'horse = { version = "^1.0.0", source = "http" }'#10;
begin
  ExpectManifestLoadError(
    WriteManifest('http-source', INPUT),
    'cannot parse dependency source',
    Self);
end;

procedure TLoadManifestValidation.TestUnknownSourceKindRejected;
const
  INPUT =
    '[package]'#10 +
    'name = "unknown-source"'#10 +
    'version = "0.1.0"'#10 +
    ''#10 +
    '[dependencies]'#10 +
    'horse = { version = "^1.0.0", source = "svn:owner/horse" }'#10;
begin
  { unknown source prefix surfaces from ParseDependencySource. }
  ExpectManifestLoadError(
    WriteManifest('unknown-source', INPUT),
    'unknown source prefix',
    Self);
end;

procedure TLoadManifestValidation.TestMissingManifestRejected;
begin
  ExpectManifestLoadError(
    TMP_DIR + '/does-not-exist.toml',
    'no manifest at',
    Self);
end;

procedure TLoadManifestValidation.TestBuildEntryTraversalNameRootOnly;
const
  INPUT =
    '[package]'#10 +
    'name = "traversal"'#10 +
    'version = "0.1.0"'#10 +
    ''#10 +
    '[build]'#10 +
    '".." = { source = "src/x.pas" }'#10;
var
  Path : string;
  Man  : TManifest;
begin
  { Root manifest: ".." would make build/entries/.. resolve to build/
    itself — rejected at load. }
  Path := WriteManifest('traversal-build-name', INPUT);
  ExpectManifestLoadError(Path, 'invalid [build] entry name', Self);

  { Dependency manifest (AIsRoot=False): its build entries are never built
    by the consumer (parse-and-drop posture, ADR-0011) — a broken or
    hostile dep manifest must not block `lwpt install`. }
  Man := LoadManifest(Path, False);
  Expect<Integer>(Length(Man.BuildEntries)).ToBe(1);
end;

procedure TLoadManifestValidation.TestBuildDependsMustBeStringArray;
const
  SINGLE_ENTRY =
    '[package]'#10 +
    'name = "single"'#10 +
    'version = "0.1.0"'#10 +
    ''#10 +
    '[build]'#10 +
    'source = "src/single.pas"'#10 +
    'depends = "base"'#10;
  NAMED_ENTRY =
    '[package]'#10 +
    'name = "named"'#10 +
    'version = "0.1.0"'#10 +
    ''#10 +
    '[build]'#10 +
    'app = { source = "src/app.pas", depends = ["base", 1] }'#10;
begin
  ExpectManifestLoadError(
    WriteManifest('single-build-depends', SINGLE_ENTRY),
    'build.depends must be an array of strings', Self);
  ExpectManifestLoadError(
    WriteManifest('named-build-depends', NAMED_ENTRY),
    'build.app.depends[1] must be a string', Self);
end;

procedure TLoadManifestValidation.
  TestBuildFlagsMustBeStringArrayAndAreRootOnly;
const
  SCALAR_FLAGS =
    '[package]'#10 +
    'name = "scalar-flags"'#10 +
    'version = "0.1.0"'#10 +
    ''#10 +
    '[build]'#10 +
    'source = "src/app.pas"'#10 +
    'flags = "-dAPP"'#10;
  MIXED_FLAGS =
    '[package]'#10 +
    'name = "mixed-flags"'#10 +
    'version = "0.1.0"'#10 +
    ''#10 +
    '[build]'#10 +
    'app = { source = "src/app.pas", flags = ["-dAPP", 1] }'#10;
  EMPTY_FLAGS =
    '[package]'#10 +
    'name = "empty-flags"'#10 +
    'version = "0.1.0"'#10 +
    ''#10 +
    '[build]'#10 +
    'app = { source = "src/app.pas", flags = [""] }'#10;
var
  Man: TManifest;
  Path: string;
begin
  ExpectManifestLoadError(
    WriteManifest('scalar-build-flags', SCALAR_FLAGS),
    'build.flags must be an array of strings', Self);
  Path := WriteManifest('mixed-build-flags', MIXED_FLAGS);
  ExpectManifestLoadError(Path,
    'build.app.flags[1] must be a string', Self);
  ExpectManifestLoadError(
    WriteManifest('empty-build-flags', EMPTY_FLAGS),
    'build.app.flags[0] must not be empty', Self);

  { Dependency build entries never execute in the consuming project.
    Their flag values are therefore dropped without validation so a
    dependency cannot widen the root project's compiler argument surface. }
  Man := LoadManifest(Path, False);
  Expect<Integer>(Length(Man.BuildEntries)).ToBe(1);
  Expect<Integer>(Length(Man.BuildEntries[0].Flags)).ToBe(0);
end;

procedure TLoadManifestValidation.
  TestTestFlagsMustBeStringArrayAndAreRootOnly;
const
  VALID_FLAGS =
    '[package]'#10 +
    'name = "valid-test-flags"'#10 +
    'version = "0.1.0"'#10 +
    ''#10 +
    '[test]'#10 +
    'flags = ["-dFIRST", "-k-ld_classic", "-dFIRST"]'#10;
  SCALAR_FLAGS =
    '[package]'#10 +
    'name = "scalar-test-flags"'#10 +
    'version = "0.1.0"'#10 +
    ''#10 +
    '[test]'#10 +
    'flags = "-dAPP"'#10;
  MIXED_FLAGS =
    '[package]'#10 +
    'name = "mixed-test-flags"'#10 +
    'version = "0.1.0"'#10 +
    ''#10 +
    '[test]'#10 +
    'flags = ["-dAPP", 1]'#10;
  EMPTY_FLAGS =
    '[package]'#10 +
    'name = "empty-test-flags"'#10 +
    'version = "0.1.0"'#10 +
    ''#10 +
    '[test]'#10 +
    'flags = [""]'#10;
var
  Man: TManifest;
  Path: string;
begin
  Man := LoadManifest(WriteManifest('valid-test-flags', VALID_FLAGS));
  Expect<Integer>(Length(Man.TestFlags)).ToBe(3);
  Expect<string>(Man.TestFlags[0]).ToBe('-dFIRST');
  Expect<string>(Man.TestFlags[1]).ToBe('-k-ld_classic');
  Expect<string>(Man.TestFlags[2]).ToBe('-dFIRST');

  ExpectManifestLoadError(
    WriteManifest('scalar-test-flags', SCALAR_FLAGS),
    'test.flags must be an array of strings', Self);
  Path := WriteManifest('mixed-test-flags', MIXED_FLAGS);
  ExpectManifestLoadError(Path, 'test.flags[1] must be a string', Self);
  ExpectManifestLoadError(
    WriteManifest('empty-test-flags', EMPTY_FLAGS),
    'test.flags[0] must not be empty', Self);

  { A dependency never compiles tests in the consuming project. Its test
    flags are therefore dropped without validation, matching build flags. }
  Man := LoadManifest(Path, False);
  Expect<Integer>(Length(Man.TestFlags)).ToBe(0);
end;

procedure TLoadManifestValidation.TestUndeclaredCompilerProfilesAreRejected;
const
  UNKNOWN_DEFAULT =
    '[package]'#10 +
    'name = "unknown-default"'#10 +
    'version = "1.0.0"'#10 +
    ''#10 +
    '[compiler]'#10 +
    'default = "typo"'#10;
  UNKNOWN_ENTRY =
    '[package]'#10 +
    'name = "unknown-entry"'#10 +
    'version = "1.0.0"'#10 +
    ''#10 +
    '[compiler.profiles.native]'#10 +
    'driver = "fpc"'#10 +
    ''#10 +
    '[build]'#10 +
    'app = { source = "source/app.pas", compiler = "typo" }'#10;
  DUPLICATE_CASE =
    '[package]'#10 +
    'name = "duplicate-profile-case"'#10 +
    'version = "1.0.0"'#10 +
    ''#10 +
    '[compiler.profiles.Native]'#10 +
    'driver = "fpc"'#10 +
    ''#10 +
    '[compiler.profiles.native]'#10 +
    'driver = "fpc"'#10;
  PATTERN_INPUT_HEAD =
    '[package]'#10 +
    'name = "pattern-input"'#10 +
    'version = "1.0.0"'#10 +
    ''#10 +
    '[compiler.profiles.native]'#10 +
    'driver = "fpc"'#10;
  PATTERN_INPUTS: array[0..3] of string = (
    'tools/*.order', 'tools/app?.order', 'tools/[ab].order',
    'tools/{a,b}.order');
  EMPTY_INPUT =
    '[package]'#10 +
    'name = "empty-input"'#10 +
    'version = "1.0.0"'#10 +
    ''#10 +
    '[compiler.profiles.native]'#10 +
    'driver = "fpc"'#10 +
    'inputs = [""]'#10;
var
  i: Integer;
begin
  for i := 0 to High(PATTERN_INPUTS) do
    ExpectManifestLoadError(
      WriteManifest('compiler-profile-pattern-input-' + IntToStr(i),
        PATTERN_INPUT_HEAD + 'inputs = ["' + PATTERN_INPUTS[i] + '"]'#10),
      '[compiler.profiles.native] inputs entry "' + PATTERN_INPUTS[i]
        + '" is a pattern', Self);
  ExpectManifestLoadError(
    WriteManifest('compiler-profile-empty-input', EMPTY_INPUT),
    'inputs[0] must not be empty', Self);
  ExpectManifestLoadError(
    WriteManifest('unknown-compiler-default', UNKNOWN_DEFAULT),
    '[compiler] default names undeclared compiler profile "typo"', Self);
  ExpectManifestLoadError(
    WriteManifest('unknown-entry-compiler', UNKNOWN_ENTRY),
    'build.app.compiler names undeclared compiler profile "typo"', Self);
  ExpectManifestLoadError(
    WriteManifest('duplicate-compiler-profile-case', DUPLICATE_CASE),
    '[compiler.profiles] duplicate profile name "native" '
      + '(profile names are case-insensitive)', Self);
end;

procedure TLoadManifestValidation.TestArrayCannotBecomeTablePath;
const
  REGULAR_TABLE =
    'a = [1]'#10 +
    '[a.b]'#10;
  ARRAY_OF_TABLES =
    'a = [1]'#10 +
    '[[a.b]]'#10;
var
  Parser: TTOMLParser;
  Raised: Boolean;
  Root: TTOMLNode;
begin
  Parser := TTOMLParser.Create;
  try
    Root := nil;
    Raised := False;
    try
      Root := Parser.ParseDocument(REGULAR_TABLE);
    except
      on E: ETOMLParseError do
      begin
        Raised := Pos('after assigning it a value', E.Message) > 0;
        if not Raised then
          Fail('regular table error did not identify the assigned value');
      end;
    end;
    Root.Free;
    Expect<Boolean>(Raised).ToBe(True);

    Root := nil;
    Raised := False;
    try
      Root := Parser.ParseDocument(ARRAY_OF_TABLES);
    except
      on E: ETOMLParseError do
      begin
        Raised := Pos('after assigning it a value', E.Message) > 0;
        if not Raised then
          Fail('array-of-tables error did not identify the assigned value');
      end;
    end;
    Root.Free;
    Expect<Boolean>(Raised).ToBe(True);
  finally
    Parser.Free;
  end;
end;

procedure TLoadManifestValidation.TestUnsupportedRunnableFieldsAreRejected;
const
  LEGACY_HOOK =
    '[package]'#10 + 'name = "legacy-hook"'#10 + 'version = "1.0.0"'#10 +
    '[prebuild]'#10 + 'old = { script = "scripts/old.pas" }'#10;
  LEGACY_RUN =
    '[package]'#10 + 'name = "legacy-run"'#10 + 'version = "1.0.0"'#10 +
    '[deploy]'#10 + 'script = "scripts/deploy.pas"'#10;
  LEGACY_COMPILER =
    '[package]'#10 + 'name = "legacy-compiler"'#10 + 'version = "1.0.0"'#10 +
    '[compiler.profiles.old]'#10 + 'driver = "fpc"'#10 +
    'executable = "fpc"'#10;
begin
  ExpectManifestLoadError(WriteManifest('legacy-hook', LEGACY_HOOK),
    'unknown field "script"', Self);
  ExpectManifestLoadError(WriteManifest('legacy-run', LEGACY_RUN),
    'unknown field "script"', Self);
  ExpectManifestLoadError(WriteManifest('legacy-compiler', LEGACY_COMPILER),
    'unsupported field "executable"', Self);
end;

procedure TLoadManifestValidation.SetupTests;
begin
  Test('a version range alone is not a dependency source',
    TestBareStringDepShorthandRejected);
  Test('dep without "source" key rejected', TestDepWithoutSourceRejected);
  Test('dep with source = "http" rejected (ADR-0004)',
    TestDepWithHttpSourceRejected);
  Test('unknown source kind rejected',      TestUnknownSourceKindRejected);
  Test('missing manifest path rejected',    TestMissingManifestRejected);
  Test('traversal [build] name rejected for root, tolerated for deps',
    TestBuildEntryTraversalNameRootOnly);
  Test('[build] depends requires only string array values',
    TestBuildDependsMustBeStringArray);
  Test('[build] flags are strict root-owned string arrays',
    TestBuildFlagsMustBeStringArrayAndAreRootOnly);
  Test('[test] flags are strict root-owned string arrays',
    TestTestFlagsMustBeStringArrayAndAreRootOnly);
  Test('compiler defaults and build entries name declared profiles',
    TestUndeclaredCompilerProfilesAreRejected);
  Test('value arrays cannot become table paths',
    TestArrayCannotBecomeTablePath);
  Test('unsupported runnable fields are refused',
    TestUnsupportedRunnableFieldsAreRejected);
end;

{ ── TLoadManifestExtensions ───────────────────────────────────────── }

procedure TLoadManifestExtensions.TestLwptOverridesParsed;
const
  INPUT =
    '[package]'#10 +
    'name = "lwpt-overrides"'#10 +
    'version = "0.1.0"'#10 +
    ''#10 +
    '[lwpt]'#10 +
    'modules-dir = "vendor/modules"'#10 +
    'archives-dir = "vendor/archives"'#10 +
    'tmp-dir = ".cache/lwpt-tmp"'#10 +
    'sessions-dir = "/tmp/lwpt-sessions"'#10 +
    'cfg-file = "fpc.cfg"'#10;
var Man: TManifest;
begin
  Man := LoadManifest(WriteManifest('lwpt-overrides', INPUT));
  Expect<string>(Man.ModulesDirOverride).ToBe('vendor/modules');
  Expect<string>(Man.ArchivesDirOverride).ToBe('vendor/archives');
  Expect<string>(Man.TmpDirOverride).ToBe('.cache/lwpt-tmp');
  Expect<string>(Man.SessionsDirOverride).ToBe('/tmp/lwpt-sessions');
  Expect<string>(Man.CfgFileOverride).ToBe('fpc.cfg');
end;

procedure TLoadManifestExtensions.TestFormatExcludesParsed;
const
  INPUT =
    '[package]'#10 +
    'name = "format-excludes"'#10 +
    'version = "0.1.0"'#10 +
    ''#10 +
    '[format]'#10 +
    'exclude = ["src/legacy/Vendored.pas", "src/legacy/Other.pas"]'#10;
var Man: TManifest;
begin
  Man := LoadManifest(WriteManifest('format-excludes', INPUT));
  Expect<Integer>(Length(Man.FormatExcludes)).ToBe(2);
  Expect<string>(Man.FormatExcludes[0]).ToBe('src/legacy/Vendored.pas');
  Expect<string>(Man.FormatExcludes[1]).ToBe('src/legacy/Other.pas');
end;

procedure TLoadManifestExtensions.TestPrebuildHookEntriesParsed;
const
  INPUT =
    '[package]'#10 +
    'name = "prebuild-test"'#10 +
    'version = "0.1.0"'#10 +
    ''#10 +
    '[prebuild]'#10 +
    'embed = { command = "instantfpc", args = ["scripts/stamp-version.pas"], inputs = ["src/Source.pas"], output = "src/Embedded.inc" }'#10 +
    'codegen = { command = "tools/codegen", args = ["--flag", "v"], inputs = ["a.pas", "b.pas"], output = "src/Other.inc" }'#10;
var Man: TManifest;
begin
  Man := LoadManifest(WriteManifest('prebuild', INPUT));
  Expect<Integer>(Length(Man.PreBuild)).ToBe(2);

  { Insertion order preserved via OrderedStringMap (ADR-0011). }
  Expect<string>(Man.PreBuild[0].Name).ToBe('embed');
  Expect<string>(Man.PreBuild[0].Runnable.Command).ToBe('instantfpc');
  Expect<Integer>(Length(Man.PreBuild[0].Inputs)).ToBe(1);
  Expect<string>(Man.PreBuild[0].Inputs[0]).ToBe('src/Source.pas');
  Expect<string>(Man.PreBuild[0].Output).ToBe('src/Embedded.inc');

  Expect<string>(Man.PreBuild[1].Name).ToBe('codegen');
  Expect<string>(Man.PreBuild[1].Runnable.Command).ToBe('tools/codegen');
  Expect<Integer>(Length(Man.PreBuild[1].Runnable.Args)).ToBe(2);
  Expect<string>(Man.PreBuild[1].Runnable.Args[0]).ToBe('--flag');
  Expect<string>(Man.PreBuild[1].Runnable.Args[1]).ToBe('v');
  Expect<Integer>(Length(Man.PreBuild[1].Inputs)).ToBe(2);
end;

procedure TLoadManifestExtensions.TestHookShorthandStringForm;
const
  { Bare-string shorthand: equivalent to { command = "..." } per
    ADR-0011 §"Entry shape". }
  INPUT =
    '[package]'#10 +
    'name = "hook-shorthand"'#10 +
    'version = "0.1.0"'#10 +
    ''#10 +
    '[postinstall]'#10 +
    'notify = "scripts/notify.pas"'#10;
var Man: TManifest;
begin
  Man := LoadManifest(WriteManifest('hook-shorthand', INPUT));
  Expect<Integer>(Length(Man.PostInstall)).ToBe(1);
  Expect<string>(Man.PostInstall[0].Name).ToBe('notify');
  Expect<string>(Man.PostInstall[0].Runnable.Command).ToBe('scripts/notify.pas');
  Expect<Integer>(Length(Man.PostInstall[0].Inputs)).ToBe(0);
  Expect<string>(Man.PostInstall[0].Output).ToBe('');
end;

procedure TLoadManifestExtensions.TestHookPairedInputsOutputRequired;
const
  { Mismatched declaration: inputs without output (or vice versa) is
    a hard error so the staleness gate stays unambiguous. ADR-0011. }
  INPUT =
    '[package]'#10 +
    'name = "hook-half-pair"'#10 +
    'version = "0.1.0"'#10 +
    ''#10 +
    '[prebuild]'#10 +
    'half = { command = "tools/x", inputs = ["a.pas"] }'#10;
begin
  ExpectManifestLoadError(
    WriteManifest('hook-half-pair', INPUT),
    'paired option',
    Self);
end;

procedure TLoadManifestExtensions.TestHookArraysAreStrict;
const
  BAD_ARGS =
    '[package]'#10 + 'name = "bad-args"'#10 + 'version = "1.0.0"'#10 +
    '[prebuild]'#10 + 'bad = { command = "tool", args = "--bad" }'#10;
  BAD_INPUTS =
    '[package]'#10 + 'name = "bad-inputs"'#10 + 'version = "1.0.0"'#10 +
    '[prebuild]'#10 +
    'bad = { command = "tool", inputs = "source.pas", output = "out" }'#10;
begin
  ExpectManifestLoadError(WriteManifest('hook-bad-args', BAD_ARGS),
    'args must be an array of strings', Self);
  ExpectManifestLoadError(WriteManifest('hook-bad-inputs', BAD_INPUTS),
    'inputs must be an array of strings', Self);
end;

procedure TLoadManifestExtensions.TestPerEntryHooksParsed;
const
  INPUT =
    '[package]'#10 +
    'name = "per-item-hooks"'#10 +
    'version = "0.1.0"'#10 +
    ''#10 +
    '[build]'#10 +
    'cli = { source = "src/cli.pas", output = "build/cli",'#10 +
    '        prebuild  = { stamp = "scripts/stamp.pas" },'#10 +
    '        postbuild = { sign = { command = "tools/sign", args = ["{item.output}"] } } }'#10 +
    'plain = { source = "src/plain.pas",'#10 +
    '          postbuild = { sign = { command = "tools/sign", args = ["{item.output}"] } } }'#10;
var Man: TManifest;
begin
  Man := LoadManifest(WriteManifest('per-item-hooks', INPUT));
  Expect<Integer>(Length(Man.BuildEntries)).ToBe(2);
  Expect<Integer>(Length(Man.BuildEntries[0].PreBuild)).ToBe(1);
  Expect<string>(Man.BuildEntries[0].PreBuild[0].Name).ToBe('stamp');
  Expect<string>(Man.BuildEntries[0].PreBuild[0].Runnable.Command).ToBe('scripts/stamp.pas');
  Expect<Integer>(Length(Man.BuildEntries[0].PostBuild)).ToBe(1);
  Expect<string>(Man.BuildEntries[0].PostBuild[0].Name).ToBe('sign');
  Expect<string>(Man.BuildEntries[0].PostBuild[0].Runnable.Command).ToBe('tools/sign');
  Expect<Integer>(Length(Man.BuildEntries[0].PostBuild[0].Runnable.Args)).ToBe(1);
  { {item.output} interpolates to the resolved output value. }
  Expect<string>(Man.BuildEntries[0].PostBuild[0].Runnable.Args[0]).ToBe('build/cli');
  { Without a declared output it names the default. }
  Expect<string>(Man.BuildEntries[1].PostBuild[0].Runnable.Args[0]).ToBe('src/plain');
end;

procedure TLoadManifestExtensions.TestUnknownSectionEmitsWarning;
const
  { [generated] joins the unknown-section policy on equal footing
    with [teddybear] — silently dropped, single warning to stderr
    (ADR-0011 §"[generated] migration" Q10). We can't easily capture
    stderr in-process here, so we just assert that the manifest
    load *succeeds* (the warning is non-fatal). }
  INPUT =
    '[package]'#10 +
    'name = "unknown-sections"'#10 +
    'version = "0.1.0"'#10 +
    ''#10 +
    '[generated]'#10 +
    '"old.inc" = { generator = "scripts/old.pas", inputs = ["a.pas"] }'#10 +
    ''#10 +
    '[teddybear]'#10 +
    'fluffy = true'#10;
var Man: TManifest;
begin
  Man := LoadManifest(WriteManifest('unknown-sections', INPUT));
  Expect<string>(Man.Name).ToBe('unknown-sections');
  { No fields on TManifest carry [generated] or [teddybear] —
    they're silently dropped. The warning to stderr is best-effort
    user feedback. }
end;

procedure TLoadManifestExtensions.SetupTests;
begin
  Test('[lwpt] overrides parsed into TManifest', TestLwptOverridesParsed);
  Test('[format] exclude list parsed',           TestFormatExcludesParsed);
  Test('[prebuild] hook entries parsed (ADR-0011)',
    TestPrebuildHookEntriesParsed);
  Test('hook bare-string shorthand expands to { command = "..." }',
    TestHookShorthandStringForm);
  Test('hook inputs/output is a paired option (half-pair rejected)',
    TestHookPairedInputsOutputRequired);
  Test('hook arguments and staleness inputs are strict arrays',
    TestHookArraysAreStrict);
  Test('[build].<entry>.prebuild / postbuild parsed + {item.output} expanded',
    TestPerEntryHooksParsed);
  Test('unknown top-level section dropped silently with stderr warning',
    TestUnknownSectionEmitsWarning);
end;

{ ── TLockfileLoading ──────────────────────────────────────────── }

const
  LOCK_TMP_DIR = 'build/tests/fixtures/core/lockfiles';

function WriteLockfileContent(const ASuffix, AContent: string): string;
var SL: TStringList;
begin
  ForceDirectories(LOCK_TMP_DIR);
  Result := LOCK_TMP_DIR + '/' + ASuffix + '.lock';
  SL := TStringList.Create;
  try
    SL.Text := AContent;
    SL.SaveToFile(Result);
  finally
    SL.Free;
  end;
end;

procedure ExpectLockfileLoadError(const APath, AMessageContains: string;
  ASuite: TTestSuite);
var Raised: Boolean;
begin
  Raised := False;
  try
    LoadLockfile(APath);
  except
    on E: ELockfileError do
    begin
      Raised := True;
      if Pos(AMessageContains, E.Message) = 0 then
        ASuite.Fail(Format(
          'Expected ELockfileError to contain "%s"; got: %s',
          [AMessageContains, E.Message]));
    end;
  end;
  if not Raised then
    ASuite.Fail(Format(
      'Expected ELockfileError loading %s; nothing was raised', [APath]));
  Expect<Boolean>(Raised).ToBe(True);
end;

procedure TLockfileLoading.TestMissingLockfileRaisesELockfileError;
begin
  ExpectLockfileLoadError(LOCK_TMP_DIR + '/no-such-file.lock',
    'lockfile not found', Self);
end;

procedure TLockfileLoading.TestCorruptTOMLRaisesELockfileError;
begin
  ExpectLockfileLoadError(
    WriteLockfileContent('corrupt',
      'this is { not = valid TOML at [all'#10),
    'corrupt', Self);
end;

procedure TLockfileLoading.TestMissingSchemaVersionRaisesELockfileError;
begin
  ExpectLockfileLoadError(
    WriteLockfileContent('no-schema',
      '[package.foo]'#10 +
      'version = "1.0.0"'#10),
    'no integer schema version', Self);
end;

procedure TLockfileLoading.TestUnsupportedSchemaIsRejected;
var
  Version: Integer;
  Path: string;
begin
  for Version := 1 to LOCKFILE_SCHEMA_VERSION - 1 do
  begin
    Path := WriteLockfileContent('schema-v' + IntToStr(Version),
      'version = ' + IntToStr(Version) + #10 + '[package.alpha]'#10);
    ExpectLockfileLoadError(Path, 'schema v' + IntToStr(Version), Self);
  end;
end;

procedure TLockfileLoading.TestNewerSchemaNamesTheReader;
begin
  ExpectLockfileLoadError(WriteLockfileContent('schema-v5', 'version = 5'#10),
    'schema v5. This ' + PROGRAM_NAME + ' requires v4', Self);
end;

procedure TLockfileLoading.TestLegacyDigestInV4Fails;
begin
  { A v4 lock never holds a legacy digest; the entry is named. }
  ExpectLockfileLoadError(WriteLockfileContent('v4-legacy-digest',
    'version = 4'#10 + '[package.forged]'#10 + 'source = "owner/forged"'#10
    + 'computedHash = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"'#10),
    'entry "forged" has computedHash', Self);
end;

procedure TLockfileLoading.TestRegistryTablesShareTheGate;

  procedure Refuse(const AName, AText, AReason: string);
  var
    Path: string;
    Raised: Boolean;
  begin
    Path := WriteLockfileContent(AName, AText);
    Raised := False;
    try
      LoadRegistryLockTables(Path);
    except
      on E: ELockfileError do Raised := Pos(AReason, E.Message) > 0;
    end;
    Expect<Boolean>(Raised).ToBe(True);
  end;

begin
  Refuse('registry-v3', 'version = 3'#10, 'requires v4');
  Refuse('registry-broken', '[registry.'#10, 'corrupt');
  Refuse('registry-scalar', 'version = 4'#10'registry = true'#10, 'expects a table');
  Refuse('registry-entry', 'version = 4'#10'[registry]'#10'broken = 3'#10,
    'expects a table for registry "broken"');
end;

procedure TLockfileLoading.TestMalformedTablesAreNotEmpty;
const
  ENTRY = 'version = 4'#10'[package.alpha]'#10
    + 'computedHash = "sha256-tree2:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"'#10;
  SOURCE = 'source = "owner/alpha"'#10;
  IDENTITY = 'sourceIdentity = "git|github|owner/alpha"'#10;
  FINGERPRINT = 'constraintFingerprint = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"'#10;
  COMMIT = 'resolvedCommit = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"'#10;
begin
  ExpectLockfileLoadError(WriteLockfileContent('missing-source', ENTRY
    + IDENTITY + FINGERPRINT + COMMIT), 'requires source.', Self);
  ExpectLockfileLoadError(WriteLockfileContent('missing-identity', ENTRY
    + SOURCE + FINGERPRINT + COMMIT), 'requires sourceIdentity.', Self);
  ExpectLockfileLoadError(WriteLockfileContent('missing-constraints', ENTRY
    + SOURCE + IDENTITY + COMMIT), 'requires constraintFingerprint.', Self);
  ExpectLockfileLoadError(WriteLockfileContent('malformed-source', ENTRY
    + 'source = "broken"'#10 + IDENTITY + FINGERPRINT + COMMIT),
    'entry "alpha" has invalid source', Self);
  ExpectLockfileLoadError(WriteLockfileContent('short-commit', ENTRY
    + SOURCE + IDENTITY + FINGERPRINT + 'resolvedCommit = "bbbbbbb"'#10),
    'requires a full resolvedCommit', Self);
  ExpectLockfileLoadError(WriteLockfileContent('package-scalar',
    'version = 4'#10'package = "broken"'#10), 'expects a table for "package"', Self);
  ExpectLockfileLoadError(WriteLockfileContent('package-entry',
    'version = 4'#10'[package]'#10'broken = 3'#10),
    'expects a table for package "broken"', Self);
end;

procedure TLockfileLoading.TestEmptyPackageTableReturnsEmptyArray;
var Entries: TResolvedArray;
begin
  Entries := LoadLockfile(
    WriteLockfileContent('empty',
      'version = 4'#10));
  Expect<Integer>(Length(Entries)).ToBe(0);
end;

procedure TLockfileLoading.TestPackageEntriesRoundTripFields;
var Entries: TResolvedArray;
begin
  Entries := LoadLockfile(
    WriteLockfileContent('three-pkgs',
      'version = 4'#10 +
      ''#10 +
      '[package.alpha]'#10 +
      'source = "owner/alpha"'#10 +
      'sourceIdentity = "git|github|owner/alpha"'#10 +
      'constraintFingerprint = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"'#10 +
      'resolvedCommit = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"'#10 +
      'resolvedRef = "v1.2.3"'#10 +
      'resolvedURL = "https://github.com/owner/alpha/archive/v1.2.3.tar.gz"'#10 +
      'computedHash = "sha256-tree2:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"'#10 +
      'archiveHash = "sha256:bbb"'#10 +
      ''#10 +
      '[package.beta]'#10 +
      'source = "../local-beta"'#10 +
      'sourceIdentity = "local|../local-beta/"'#10 +
      'constraintFingerprint = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"'#10 +
      'resolvedRef = ""'#10 +
      'resolvedURL = ""'#10 +
      'computedHash = "sha256-tree2:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"'#10 +
      'archiveHash = ""'#10));
  {$IFDEF INSTALL_TESTING}
  Entries := LoadLockfile(WriteLockfileContent('roundtrip',
    RenderPackageLockForTesting(Entries)));
  {$ENDIF}
  Expect<Integer>(Length(Entries)).ToBe(2);
  Expect<string>(Entries[0].Name).ToBe('alpha');
  Expect<string>(Entries[0].Version).ToBe('v1.2.3');
  Expect<string>(Entries[0].SrcOriginal).ToBe('owner/alpha');
  Expect<string>(Entries[0].SrcLocator).ToBe('owner/alpha');
  Expect<string>(Entries[0].Hash).ToBe('sha256-tree2:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');
  Expect<string>(Entries[0].ArchiveHash).ToBe('sha256:bbb');
  Expect<string>(Entries[1].Name).ToBe('beta');
  Expect<string>(Entries[1].SrcOriginal).ToBe('../local-beta');
  Expect<string>(Entries[1].ArchiveHash).ToBe('');
  {$IFDEF INSTALL_TESTING}
  Entries[0].SourceIdentity := '';
  try
    RenderPackageLockForTesting(Entries);
    Fail('the writer accepted a package without its source identity');
  except
    on E: ELockfileError do
      if Pos('requires sourceIdentity.', E.Message) = 0 then raise;
  end;
  {$ENDIF}
end;

{ A dependency's manifest chooses strings that end up in lwpt.lock. }
procedure TLockfileLoading.TestEscapedStringsRoundTripEveryCharacter;
var
  Code: Integer;
  Parser: TTOMLParser;
  Root: TTOMLNode;
  Value: string;
begin
  Value := '';
  for Code := 0 to 127 do Value := Value + Chr(Code);
  Parser := TTOMLParser.Create;
  try
    Root := Parser.ParseDocument('a = "' + TomlEscape(Value) + '"'#10);
    try
      Expect<string>(TomlGet(Root, 'a').ScalarText).ToBe(Value);
    finally
      Root.Free;
    end;
  finally
    Parser.Free;
  end;
end;

procedure TLockfileLoading.SetupTests;
begin
  Test('an escaped string keeps every ASCII character',
    TestEscapedStringsRoundTripEveryCharacter);
  Test('missing lockfile raises ELockfileError naming the recovery',
    TestMissingLockfileRaisesELockfileError);
  Test('corrupt TOML raises ELockfileError naming the corruption',
    TestCorruptTOMLRaisesELockfileError);
  Test('missing schema version raises ELockfileError',
    TestMissingSchemaVersionRaisesELockfileError);
  Test('earlier lock schemas are refused before reading package entries',
    TestUnsupportedSchemaIsRejected);
  Test('a newer schema names the version this reader expects',
    TestNewerSchemaNamesTheReader);
  Test('a legacy computedHash in a v4 lock fails and names the entry',
    TestLegacyDigestInV4Fails);
  Test('registry lock tables share the schema gate',
    TestRegistryTablesShareTheGate);
  Test('malformed package tables do not represent a project without dependencies',
    TestMalformedTablesAreNotEmpty);
  Test('empty [package] table returns empty array (legal: 0 deps)',
    TestEmptyPackageTableReturnsEmptyArray);
  Test('package entries round-trip every field',
    TestPackageEntriesRoundTripFields);
end;

{ ── TVerifyAgainstLockfile ────────────────────────────────────── }

function MakeResolved(const AName, AVersion, ATreeHash, AArchiveHash: string;
  const ASrcKind: TSourceKind = skLocal): TResolved;
begin
  Result := Default(TResolved);
  Result.Name        := AName;
  Result.Version     := AVersion;
  Result.SrcKind     := ASrcKind;
  Result.Hash        := ATreeHash;
  Result.ArchiveHash := AArchiveHash;
  if ASrcKind = skGitHost then
    Result.SrcOriginal := AName + '/repo'
  else if ASrcKind = skURL then
    Result.SrcOriginal := 'https://example.com/' + AName + '.tar.gz'
  else
    Result.SrcOriginal := '../' + AName;
end;

procedure ExpectVerifyError(const AGraph, ALock: TResolvedArray;
  const AMessageContains: string; ASuite: TTestSuite);
var Raised: Boolean;
begin
  Raised := False;
  try
    VerifyAgainstLockfile(AGraph, ALock);
  except
    on E: EVerifyError do
    begin
      Raised := True;
      if Pos(AMessageContains, E.Message) = 0 then
        ASuite.Fail(Format(
          'Expected EVerifyError to contain "%s"; got: %s',
          [AMessageContains, E.Message]));
    end;
  end;
  Expect<Boolean>(Raised).ToBe(True);
end;

procedure TVerifyAgainstLockfile.TestMatchingEntriesPass;
var Graph, Lock: TResolvedArray;
begin
  SetLength(Graph, 1);
  SetLength(Lock,  1);
  Graph[0] := MakeResolved('alpha', '1.0.0', 'sha256:abc', 'sha256:def', skGitHost);
  Lock[0]  := MakeResolved('alpha', '1.0.0', 'sha256:abc', 'sha256:def', skGitHost);
  { No raise expected; this is the happy-path assertion. }
  VerifyAgainstLockfile(Graph, Lock);
  Expect<Boolean>(True).ToBe(True);
end;

procedure TVerifyAgainstLockfile.TestTreeHashMismatchRaises;
var Graph, Lock: TResolvedArray;
begin
  SetLength(Graph, 1);
  SetLength(Lock,  1);
  Graph[0] := MakeResolved('alpha', '1.0.0', 'sha256:NEW', 'sha256:def', skGitHost);
  Lock[0]  := MakeResolved('alpha', '1.0.0', 'sha256:OLD', 'sha256:def', skGitHost);
  ExpectVerifyError(Graph, Lock, 'tree hash mismatch', Self);
end;

procedure TVerifyAgainstLockfile.TestArchiveHashMismatchRaises;
var Graph, Lock: TResolvedArray;
begin
  SetLength(Graph, 1);
  SetLength(Lock,  1);
  Graph[0] := MakeResolved('beta', '2.0.0', 'sha256:abc', 'sha256:NEW', skGitHost);
  Lock[0]  := MakeResolved('beta', '2.0.0', 'sha256:abc', 'sha256:OLD', skGitHost);
  ExpectVerifyError(Graph, Lock, 'archive hash mismatch', Self);
end;

procedure TVerifyAgainstLockfile.TestManifestDepWithoutLockEntryRaises;
var Graph, Lock: TResolvedArray;
begin
  SetLength(Graph, 1);
  SetLength(Lock,  0);
  Graph[0] := MakeResolved('orphan', '1.0.0', 'sha256:abc', '', skLocal);
  ExpectVerifyError(Graph, Lock,
    'manifest declares "orphan" but lockfile has no entry', Self);
end;

procedure TVerifyAgainstLockfile.TestLockEntryWithoutGraphNodeRaises;
var Graph, Lock: TResolvedArray;
begin
  SetLength(Graph, 0);
  SetLength(Lock,  1);
  Lock[0] := MakeResolved('stale', '1.0.0', 'sha256:abc', '', skLocal);
  ExpectVerifyError(Graph, Lock,
    'lockfile has "stale" but no manifest dep', Self);
end;

procedure TVerifyAgainstLockfile.TestLocalSourceWithEmptyArchiveHashPasses;
var Graph, Lock: TResolvedArray;
begin
  { Both sides have ArchiveHash = '' (legitimate for skLocal). The
    verifier must skip the archive check, not flag a mismatch. }
  SetLength(Graph, 1);
  SetLength(Lock,  1);
  Graph[0] := MakeResolved('local', '*', 'sha256:abc', '', skLocal);
  Lock[0]  := MakeResolved('local', '*', 'sha256:abc', '', skLocal);
  VerifyAgainstLockfile(Graph, Lock);
  Expect<Boolean>(True).ToBe(True);
end;

procedure TVerifyAgainstLockfile.SetupTests;
begin
  Test('matching graph + lock entries: passes silently',
    TestMatchingEntriesPass);
  Test('tree hash mismatch raises EVerifyError naming the dep',
    TestTreeHashMismatchRaises);
  Test('archive hash mismatch raises EVerifyError naming the dep',
    TestArchiveHashMismatchRaises);
  Test('manifest dep without lockfile entry raises EVerifyError',
    TestManifestDepWithoutLockEntryRaises);
  Test('lockfile entry not reached by the graph raises EVerifyError',
    TestLockEntryWithoutGraphNodeRaises);
  Test('skLocal with empty ArchiveHash on both sides: no false mismatch',
    TestLocalSourceWithEmptyArchiveHashPasses);
end;

{ ── TConstraintFingerprintFold ────────────────────────────────── }

{ The exact list the resolver hands to the fingerprint: sorted, duplicates
  accepted, one line per accumulated requirement plus the canonical source
  identity. }
function FixedConstraintLines: TStringList;
begin
  Result := TStringList.Create;
  try
    Result.Sorted := True;
    Result.Duplicates := dupAccept;
    Result.Add('1|^1.0.0|lwpt');
    Result.Add('1|^1.2.0|widget');
    Result.Add('source|git|https://github.com/acme/widget');
  except
    Result.Free;
    raise;
  end;
end;

procedure TConstraintFingerprintFold.TestPinnedFingerprintForFixedConstraintSet;
const
  { sha256 of "1|^1.0.0|lwpt\n1|^1.2.0|widget\n"
    + "source|git|https://github.com/acme/widget\n" }
  EXPECTED = 'sha256:81583af3bb365d31608e77e1a4b034feb09fe13a4fa93ef9e3d3b5'
    + 'a8fca355c9';
var Lines: TStringList;
begin
  Lines := FixedConstraintLines;
  try
    Expect<string>(ConstraintFingerprintForLines(Lines)).ToBe(EXPECTED);
  finally
    Lines.Free;
  end;
end;

procedure TConstraintFingerprintFold.TestFoldReproducesPlatformTextOnLineFeedPlatforms;
var Lines: TStringList; CarriageReturnFold: string;
begin
  Lines := FixedConstraintLines;
  try
    { The pin's whole purpose: on an LF platform the pinned fold must be
      byte-identical to the platform TStrings.Text fold it replaced, so
      every fingerprint an LF machine ever wrote stays valid. TStrings.Text
      terminates every line — including the last — with the platform line
      ending, which is why the separator is a terminator, not a join. On
      Windows Text uses CRLF, so the equality only holds off Windows. }
    {$IFNDEF MSWINDOWS}
    Expect<string>(ConstraintFingerprintForLines(Lines)).ToBe(
      'sha256:' + SHA256Hex(BytesOf(Lines.Text)));
    {$ENDIF}
    { The separator is pinned to LF and must stay distinguishable from CRLF,
      so a platform-inherited fold cannot pass by coincidence on any host. }
    CarriageReturnFold := 'sha256:' + SHA256Hex(StringAsBytes(
      '1|^1.0.0|lwpt'#13#10'1|^1.2.0|widget'#13#10
      + 'source|git|https://github.com/acme/widget'#13#10));
    Expect<Boolean>(ConstraintFingerprintForLines(Lines) = CarriageReturnFold)
      .ToBe(False);
    Expect<string>(string(CONSTRAINT_FINGERPRINT_SEPARATOR)).ToBe(string(#10));
  finally
    Lines.Free;
  end;
end;

procedure TConstraintFingerprintFold.TestNodeFingerprintPinsOrdinalSort;
const
  { Two requirement lines identical but for a hyphen in the requirer:
    'appcore' is added FIRST, so the assertion only holds if the node fold
    reorders them by 8-bit ordinal ('app-core' wins because '-' = $2D <
    'c' = $63). A locale word-sort folds the hyphen away and would leave the
    input order, changing the digest. Folded (each line LF-terminated):
      1|^1.0.0|app-core\n1|^1.0.0|appcore\nsource|workspace|widget\n }
  EXPECTED = 'sha256:d8dd5ec45301a80b19936b1fef484def270eee9ce723692183a8b6b'
    + 'a3c3705b3';
var Node: TResolveNode;
begin
  Node := Default(TResolveNode);
  Node.Name := 'widget';
  Node.Dep.Name := 'widget';
  Node.Dep.SrcKind := skWorkspace;
  SetLength(Node.Specs, 2);
  SetLength(Node.Kinds, 2);
  SetLength(Node.Requirers, 2);
  Node.Specs[0] := '^1.0.0'; Node.Kinds[0] := vkSemverRange;
  Node.Requirers[0] := 'appcore';
  Node.Specs[1] := '^1.0.0'; Node.Kinds[1] := vkSemverRange;
  Node.Requirers[1] := 'app-core';
  Expect<string>(ConstraintFingerprintForNode(Node, '')).ToBe(EXPECTED);
end;

procedure TConstraintFingerprintFold.SetupTests;
begin
  Test('fixed constraint set folds to the pinned cross-platform digest',
    TestPinnedFingerprintForFixedConstraintSet);
  Test('fold reproduces the platform Text join on LF platforms',
    TestFoldReproducesPlatformTextOnLineFeedPlatforms);
  Test('node fold orders requirement lines by ordinal byte value',
    TestNodeFingerprintPinsOrdinalSort);
end;

{ ── TParseDependencySource ────────────────────────────────────── }

procedure ExpectSource(const AInput: string;
  AExpectedKind: TSourceKind; AExpectedHost: THostKind;
  const AExpectedLocator: string; ASuite: TTestSuite);
var K: TSourceKind; H: THostKind; L: string;
begin
  ParseDependencySource(AInput, K, H, L);
  if K <> AExpectedKind then
    ASuite.Fail(Format('Source "%s": kind mismatch (got %d, want %d)',
      [AInput, Ord(K), Ord(AExpectedKind)]));
  if (K = skGitHost) and (H <> AExpectedHost) then
    ASuite.Fail(Format('Source "%s": host mismatch (got %d, want %d)',
      [AInput, Ord(H), Ord(AExpectedHost)]));
  if L <> AExpectedLocator then
    ASuite.Fail(Format('Source "%s": locator mismatch (got "%s", want "%s")',
      [AInput, L, AExpectedLocator]));
  Expect<Boolean>(True).ToBe(True);
end;

procedure ExpectSourceRejected(const AInput, AMessagePart: string;
  ASuite: TTestSuite);
var K: TSourceKind; H: THostKind; L: string; Raised: Boolean;
begin
  Raised := False;
  try
    ParseDependencySource(AInput, K, H, L);
  except
    on E: EManifestError do
    begin
      Raised := True;
      if Pos(AMessagePart, E.Message) = 0 then
        ASuite.Fail(Format(
          'Source "%s": expected EManifestError containing "%s"; got: %s',
          [AInput, AMessagePart, E.Message]));
    end;
  end;
  Expect<Boolean>(Raised).ToBe(True);
end;

procedure TParseDependencySource.TestBareOwnerRepoDefaultsToGitHub;
begin
  ExpectSource('octocat/Hello-World', skGitHost, hkGitHub,
    'octocat/Hello-World', Self);
end;

procedure TParseDependencySource.TestGitLabPrefix;
begin
  ExpectSource('gitlab:gitlab-org/release-cli', skGitHost, hkGitLab,
    'gitlab-org/release-cli', Self);
end;

procedure TParseDependencySource.TestBitbucketPrefix;
begin
  ExpectSource('bitbucket:atlassian/atlaskit', skGitHost, hkBitbucket,
    'atlassian/atlaskit', Self);
end;

procedure TParseDependencySource.TestGithubPrefixExplicit;
begin
  ExpectSource('github:owner/repo', skGitHost, hkGitHub,
    'owner/repo', Self);
end;

procedure TParseDependencySource.TestUnknownPrefixRejected;
begin
  ExpectSourceRejected('svn:owner/repo', 'unknown source prefix', Self);
end;

procedure TParseDependencySource.TestHttpsURLIsURLKind;
begin
  ExpectSource('https://example.com/foo.tar.gz', skURL, hkGitHub,
    'https://example.com/foo.tar.gz', Self);
end;

procedure TParseDependencySource.TestHttpURLRejected;
begin
  ExpectSourceRejected('http://internal/foo.tar.gz', 'plain HTTP', Self);
end;

procedure TParseDependencySource.TestLocalDotSlashPath;
begin
  ExpectSource('./relative', skLocal, hkGitHub, './relative', Self);
end;

procedure TParseDependencySource.TestLocalParentSlashPath;
begin
  ExpectSource('../sibling', skLocal, hkGitHub, '../sibling', Self);
end;

procedure TParseDependencySource.TestLocalAbsolutePath;
begin
  ExpectSource('/abs/path', skLocal, hkGitHub, '/abs/path', Self);
end;

procedure TParseDependencySource.TestLocalWindowsAbsolutePath;
begin
  ExpectSource('C:/work/dep', skLocal, hkGitHub, 'C:/work/dep', Self);
  ExpectSource('C:\work\dep', skLocal, hkGitHub, 'C:\work\dep', Self);
end;

procedure TParseDependencySource.TestLocalTildeSlashPath;
begin
  ExpectSource('~/lib/foo', skLocal, hkGitHub, '~/lib/foo', Self);
end;

procedure TParseDependencySource.TestLocalExplicitPrefix;
begin
  ExpectSource('local:./relative', skLocal, hkGitHub, './relative', Self);
end;

procedure TParseDependencySource.TestEmptyStringRejected;
begin
  ExpectSourceRejected('', 'empty', Self);
end;

procedure TParseDependencySource.TestNoSlashRejected;
begin
  ExpectSourceRejected('justaword',
    'cannot parse dependency source', Self);
end;

procedure TParseDependencySource.SetupTests;
begin
  Test('bare "owner/repo" defaults to GitHub',
    TestBareOwnerRepoDefaultsToGitHub);
  Test('"gitlab:owner/repo" prefix routes to hkGitLab', TestGitLabPrefix);
  Test('"bitbucket:owner/repo" prefix routes to hkBitbucket',
    TestBitbucketPrefix);
  Test('"github:owner/repo" explicit prefix accepted',
    TestGithubPrefixExplicit);
  Test('unknown "svn:" prefix rejected with clear error',
    TestUnknownPrefixRejected);
  Test('"https://..." is skURL with the URL as locator',
    TestHttpsURLIsURLKind);
  Test('"http://..." is rejected; dependency URLs must use HTTPS',
    TestHttpURLRejected);
  Test('"./path" implicit local', TestLocalDotSlashPath);
  Test('"../path" implicit local', TestLocalParentSlashPath);
  Test('"/abs/path" absolute implicit local', TestLocalAbsolutePath);
  Test('"C:/path" Windows absolute implicit local',
    TestLocalWindowsAbsolutePath);
  Test('"~/path" HOME-relative implicit local', TestLocalTildeSlashPath);
  Test('"local:./path" explicit prefix', TestLocalExplicitPrefix);
  Test('empty string rejected', TestEmptyStringRejected);
  Test('bare non-slash word rejected (not owner/repo, not a path)',
    TestNoSlashRejected);
end;

{ ── TParseVersionSpec ──────────────────────────────────────────── }

procedure ExpectVersionKind(const AInput: string;
  AExpectedKind: TVersionKind; ASuite: TTestSuite);
var K: TVersionKind; V: string;
begin
  ParseVersionSpec(AInput, K, V);
  if K <> AExpectedKind then
    ASuite.Fail(Format('Spec "%s": kind mismatch (got %d, want %d)',
      [AInput, Ord(K), Ord(AExpectedKind)]));
  Expect<Boolean>(True).ToBe(True);
end;

procedure TParseVersionSpec.TestEmptySpecIsNone;
begin
  ExpectVersionKind('', vkNone, Self);
end;

procedure TParseVersionSpec.TestSemverRangeCaret;
begin
  ExpectVersionKind('^1.0.0', vkSemverRange, Self);
end;

procedure TParseVersionSpec.TestSemverRangeTilde;
begin
  ExpectVersionKind('~1.2', vkSemverRange, Self);
end;

procedure TParseVersionSpec.TestSemverRangeGtLt;
begin
  { node-semver canonical form uses space, not comma. }
  ExpectVersionKind('>=1.0.0 <2.0.0', vkSemverRange, Self);
end;

procedure TParseVersionSpec.TestSemverExactSimple;
begin
  ExpectVersionKind('1.0.0', vkSemverExact, Self);
end;

procedure TParseVersionSpec.TestSemverExactPrerelease;
begin
  ExpectVersionKind('2.3.4-beta.1', vkSemverExact, Self);
end;

procedure TParseVersionSpec.TestVPrefixedIsLiteralTagNotSemver;
begin
  { Load-bearing per ADR-0009 / SemVer 2.0.0: "v1.0.0" is NOT a
    SemVer; it's a Git tag string. Goes through the literal-tag
    path, not the SemVer-exact path. }
  ExpectVersionKind('v1.0.0', vkLiteralTag, Self);
  ExpectVersionKind('v0.16.0', vkLiteralTag, Self);
end;

procedure TParseVersionSpec.TestCommitShaShort;
begin
  ExpectVersionKind('7fd1a60', vkCommitSha, Self);
end;

procedure TParseVersionSpec.TestCommitShaFull;
begin
  ExpectVersionKind('7fd1a60b01f91b314f59955a4e4d4e80d8edf11d',
    vkCommitSha, Self);
end;

procedure TParseVersionSpec.TestLiteralBranchName;
begin
  ExpectVersionKind('main', vkLiteralTag, Self);
  ExpectVersionKind('develop', vkLiteralTag, Self);
end;

procedure TParseVersionSpec.TestLiteralReleaseTag;
begin
  ExpectVersionKind('release-2024-01', vkLiteralTag, Self);
end;

procedure TParseVersionSpec.SetupTests;
begin
  Test('empty spec is vkNone',                     TestEmptySpecIsNone);
  Test('"^1.0.0" parses as vkSemverRange',         TestSemverRangeCaret);
  Test('"~1.2" parses as vkSemverRange',           TestSemverRangeTilde);
  Test('">=1.0.0,<2.0.0" parses as vkSemverRange', TestSemverRangeGtLt);
  Test('"1.0.0" parses as vkSemverExact',          TestSemverExactSimple);
  Test('"2.3.4-beta.1" parses as vkSemverExact',   TestSemverExactPrerelease);
  Test('"v1.0.0" parses as vkLiteralTag (NOT vkSemverExact)',
    TestVPrefixedIsLiteralTagNotSemver);
  Test('short SHA (7 hex chars) parses as vkCommitSha',
    TestCommitShaShort);
  Test('full SHA (40 hex chars) parses as vkCommitSha',
    TestCommitShaFull);
  Test('branch names parse as vkLiteralTag',       TestLiteralBranchName);
  Test('arbitrary release-style tags parse as vkLiteralTag',
    TestLiteralReleaseTag);
end;

{ ── TGitProtocolParsing ────────────────────────────────────────── }

procedure TGitProtocolParsing.TestEmptyPayloadReturnsEmpty;
begin
  Expect<Integer>(Length(ParseInfoRefs(''))).ToBe(0);
end;

procedure TGitProtocolParsing.TestServiceAnnounceIsSkipped;
const
  PAYLOAD =
    '001e# service=git-upload-pack'#10 +
    '0000' +
    '0000';
begin
  { Service-announce line + its flush, then an advertisement with no refs
    and its own terminating flush. Should yield an empty array, not error
    out. (Without the second flush the advertisement is truncated.) }
  Expect<Integer>(Length(ParseInfoRefs(PAYLOAD))).ToBe(0);
end;

procedure TGitProtocolParsing.TestHeadWithCapabilitiesIsRecognised;
const
  { 4-char hex length + payload. 40-char SHA + space + "HEAD"
    + NUL + capability string (19) + LF. Total payload = 66 chars,
    +4 prefix = 70 = $0046. (The length was once 3c; the lenient parser
    stopped at the short frame and returned the same empty result, which
    hid the error. The strict parser refuses a frame that overruns.)
    HEAD is dropped by the filter, so the result is still empty. }
  PAYLOAD =
    '00460123456789012345678901234567890123456789 HEAD'#0 +
    'multi_ack thin-pack'#10 +
    '0000';
begin
  Expect<Integer>(Length(ParseInfoRefs(PAYLOAD))).ToBe(0);
end;

procedure TGitProtocolParsing.TestTagsAndBranchesAreSeparated;
const
  PAYLOAD =
    { 0x3d = 61: 4 prefix + 40 sha + 1 space + "refs/heads/main" (15) + 1 LF }
    '003daaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa refs/heads/main'#10 +
    { 0x3e = 62: 4 prefix + 40 sha + 1 space + "refs/tags/v1.0.0" (16) + 1 LF }
    '003ebbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb refs/tags/v1.0.0'#10 +
    '0000';
var Refs: TGitRefArray;
begin
  Refs := ParseInfoRefs(PAYLOAD);
  Expect<Integer>(Length(Refs)).ToBe(2);
  Expect<Integer>(Ord(Refs[0].Kind)).ToBe(Ord(rkBranch));
  Expect<string>(Refs[0].Name).ToBe('main');
  Expect<Integer>(Ord(Refs[1].Kind)).ToBe(Ord(rkTag));
  Expect<string>(Refs[1].Name).ToBe('v1.0.0');
end;

procedure TGitProtocolParsing.TestPeelSuffixRecordsCommitIdentity;
const
  (* Both lines refer to the same tag; the ^{} line is the peeled
     commit SHA. The parser keeps one tag and attaches the commit
     identity advertised by Git. *)
  PAYLOAD =
    '003ebbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb refs/tags/v1.0.0'#10 +
    (* 0x41 = 65: 4 prefix + 40 sha + 1 space + 19-char peel-suffix
       ref name + 1 LF *)
    '0041cccccccccccccccccccccccccccccccccccccccc refs/tags/v1.0.0^{}'#10 +
    '0000';
var Refs: TGitRefArray;
begin
  Refs := ParseInfoRefs(PAYLOAD);
  Expect<Integer>(Length(Refs)).ToBe(1);
  Expect<string>(Refs[0].Name).ToBe('v1.0.0');
  Expect<string>(Refs[0].PeeledSHA)
    .ToBe('cccccccccccccccccccccccccccccccccccccccc');
end;

procedure TGitProtocolParsing.TestMultipleTags;
const
  PAYLOAD =
    '003eaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa refs/tags/v1.0.0'#10 +
    '003ebbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb refs/tags/v1.1.0'#10 +
    '003ecccccccccccccccccccccccccccccccccccccccc refs/tags/v2.0.0'#10 +
    '0000';
var Refs: TGitRefArray;
begin
  Refs := ParseInfoRefs(PAYLOAD);
  Expect<Integer>(Length(Refs)).ToBe(3);
  Expect<string>(Refs[0].Name).ToBe('v1.0.0');
  Expect<string>(Refs[2].Name).ToBe('v2.0.0');
end;

procedure TGitProtocolParsing.SetupTests;
begin
  Test('empty payload returns empty array',
    TestEmptyPayloadReturnsEmpty);
  Test('service-announce line is skipped (not a ref)',
    TestServiceAnnounceIsSkipped);
  Test('HEAD entry with capabilities is recognised + dropped',
    TestHeadWithCapabilitiesIsRecognised);
  Test('refs/heads/ and refs/tags/ are classified correctly',
    TestTagsAndBranchesAreSeparated);
  Test('peel-suffix lines attach the authoritative commit identity',
    TestPeelSuffixRecordsCommitIdentity);
  Test('multiple tags are returned in order',
    TestMultipleTags);
end;

{ ── TApplyIncludeExclude ───────────────────────────────────────── }

procedure TApplyIncludeExclude.ResetScratch;

  procedure WipeRec(const ADir: string);
  var SR: TSearchRec; Base: string;
  begin
    if not DirectoryExists(ADir) then Exit;
    Base := IncludeTrailingPathDelimiter(ADir);
    if FindFirst(Base + '*', faAnyFile, SR) = 0 then
      try
        repeat
          if (SR.Name = '.') or (SR.Name = '..') then Continue;
          if (SR.Attr and faDirectory) <> 0 then WipeRec(Base + SR.Name)
          else DeleteFile(Base + SR.Name);
        until FindNext(SR) <> 0;
      finally
        FindClose(SR);
      end;
    RemoveDir(ADir);
  end;

begin
  WipeRec(FScratch);
  ForceDirectories(FScratch);
end;

procedure TApplyIncludeExclude.PlantTree;

  procedure W(const ARel: string);
  begin
    WriteFixtureFile(FScratch + '/' + ARel,
      'placeholder content for ' + ARel);
  end;

begin
  { Synthesised tree:
      src/main.pas
      src/middleware/horse.pas
      src/middleware/jhonson.pas
      src/utils/foo.pas
      tests/a.pas
      tests/b.pas
      docs/readme.md }
  W('src/main.pas');
  W('src/middleware/horse.pas');
  W('src/middleware/jhonson.pas');
  W('src/utils/foo.pas');
  W('tests/a.pas');
  W('tests/b.pas');
  W('docs/readme.md');
end;

function TApplyIncludeExclude.Exists(const ARel: string): Boolean;
begin
  Result := FileExists(FScratch + '/' + ARel);
end;

procedure TApplyIncludeExclude.BeforeAll;
begin
  FScratch := ExpandFileName('build/tests/tmp/apply-include-exclude');
end;

procedure TApplyIncludeExclude.TestNeitherSetKeepsEverything;
var Empty: TStringArray;
begin
  ResetScratch; PlantTree;
  SetLength(Empty, 0);
  ApplyIncludeExclude(FScratch, Empty, Empty);
  Expect<Boolean>(Exists('src/main.pas')).ToBe(True);
  Expect<Boolean>(Exists('docs/readme.md')).ToBe(True);
end;

procedure TApplyIncludeExclude.TestIncludeOnlyKeepsMatches;
var Include, ExcludeEmpty: TStringArray;
  {$IFDEF MSWINDOWS}
  OriginalPage: TSystemCodePage;
  Native: RawByteString;
  Name: string;
  {$ENDIF}
begin
  ResetScratch; PlantTree;
  SetLength(Include, 1); Include[0] := 'src/middleware/**';
  SetLength(ExcludeEmpty, 0);
  ApplyIncludeExclude(FScratch, Include, ExcludeEmpty);
  Expect<Boolean>(Exists('src/middleware/horse.pas')).ToBe(True);
  Expect<Boolean>(Exists('src/middleware/jhonson.pas')).ToBe(True);
  Expect<Boolean>(Exists('src/main.pas')).ToBe(False);
  Expect<Boolean>(Exists('src/utils/foo.pas')).ToBe(False);
  Expect<Boolean>(Exists('tests/a.pas')).ToBe(False);
  Expect<Boolean>(Exists('docs/readme.md')).ToBe(False);
  {$IFDEF MSWINDOWS}
  { The pre-author filter matches a question mark against one native byte. }
  OriginalPage := DefaultSystemCodePage;
  try
    SetMultiByteConversionCodePage(1252);
    Native := 'x.pas';
    Native[1] := #$E9;
    SetCodePage(Native, 1252, False);
    Name := FScratch + '/' + Native;
    OpenProtectedFileStream(Name, fmCreate).Free;
    Include[0] := '?.pas';
    ApplyIncludeExclude(FScratch, Include, ExcludeEmpty);
    Expect<Boolean>(LongPathFileExists(Name)).ToBe(True);
    OpenProtectedFileStream(FScratch + '/' + PackageIgnoreFile, fmCreate).Free;
    ApplyIncludeExclude(FScratch, Include, ExcludeEmpty);
    Expect<Boolean>(LongPathFileExists(Name)).ToBe(True);
    Expect<Boolean>(LongPathDeleteFile(Name)).ToBe(True);
  finally
    SetMultiByteConversionCodePage(OriginalPage);
  end;
  {$ENDIF}
end;

procedure TApplyIncludeExclude.TestExcludeOnlyDropsMatches;
var IncludeEmpty, Exclude: TStringArray;
begin
  ResetScratch; PlantTree;
  SetLength(IncludeEmpty, 0);
  SetLength(Exclude, 2);
  Exclude[0] := 'tests/**';
  Exclude[1] := 'docs/**';
  ApplyIncludeExclude(FScratch, IncludeEmpty, Exclude);
  Expect<Boolean>(Exists('src/main.pas')).ToBe(True);
  Expect<Boolean>(Exists('src/middleware/horse.pas')).ToBe(True);
  Expect<Boolean>(Exists('tests/a.pas')).ToBe(False);
  Expect<Boolean>(Exists('docs/readme.md')).ToBe(False);
end;

procedure TApplyIncludeExclude.TestBothCombines;
var Include, Exclude: TStringArray;
begin
  ResetScratch; PlantTree;
  { Include only src/**, then drop src/utils/**. Result: src/main +
    src/middleware/*, nothing else. }
  SetLength(Include, 1); Include[0] := 'src/**';
  SetLength(Exclude, 1); Exclude[0] := 'src/utils/**';
  ApplyIncludeExclude(FScratch, Include, Exclude);
  Expect<Boolean>(Exists('src/main.pas')).ToBe(True);
  Expect<Boolean>(Exists('src/middleware/horse.pas')).ToBe(True);
  Expect<Boolean>(Exists('src/utils/foo.pas')).ToBe(False);
  Expect<Boolean>(Exists('tests/a.pas')).ToBe(False);
end;

procedure TApplyIncludeExclude.TestEmptyDirectoriesReaped;
var Include, ExcludeEmpty: TStringArray;
begin
  ResetScratch; PlantTree;
  SetLength(Include, 1); Include[0] := 'src/main.pas';
  SetLength(ExcludeEmpty, 0);
  ApplyIncludeExclude(FScratch, Include, ExcludeEmpty);
  Expect<Boolean>(Exists('src/main.pas')).ToBe(True);
  { Sibling dirs that became empty after pruning should be gone. }
  Expect<Boolean>(DirectoryExists(FScratch + '/tests')).ToBe(False);
  Expect<Boolean>(DirectoryExists(FScratch + '/docs')).ToBe(False);
  Expect<Boolean>(DirectoryExists(FScratch + '/src/middleware')).ToBe(False);
  Expect<Boolean>(DirectoryExists(FScratch + '/src/utils')).ToBe(False);
end;

procedure TApplyIncludeExclude.TestExcludeOverridesInclude;
var Include, Exclude: TStringArray;
begin
  ResetScratch; PlantTree;
  SetLength(Include, 1); Include[0] := '**/*.pas';
  SetLength(Exclude, 1); Exclude[0] := '**/jhonson.pas';
  ApplyIncludeExclude(FScratch, Include, Exclude);
  Expect<Boolean>(Exists('src/middleware/horse.pas')).ToBe(True);
  Expect<Boolean>(Exists('src/middleware/jhonson.pas')).ToBe(False);
end;

procedure TApplyIncludeExclude.SetupTests;
begin
  Test('neither include nor exclude set: keep everything',
    TestNeitherSetKeepsEverything);
  Test('include only: keep files matching any include glob',
    TestIncludeOnlyKeepsMatches);
  Test('exclude only: drop files matching any exclude glob',
    TestExcludeOnlyDropsMatches);
  Test('include + exclude: include is additive, exclude subtracts',
    TestBothCombines);
  Test('empty directories are reaped after file pruning',
    TestEmptyDirectoriesReaped);
  Test('exclude overrides include for matching files',
    TestExcludeOverridesInclude);
end;

{ ── TCopyDirTreeGuards ─────────────────────────────────────────── }

function TCopyDirTreeGuards.Src: string;
begin
  Result := FScratch + '/src';
end;

function TCopyDirTreeGuards.Dst: string;
begin
  Result := FScratch + '/dst';
end;

procedure TCopyDirTreeGuards.ResetScratch;

  procedure W(const ARel: string);
  begin
    WriteFixtureFile(Src + '/' + ARel, 'content of ' + ARel);
  end;

begin
  { WipeDir (not a naive recursive delete) — fixtures plant symlinks,
    and the wipe must remove the link, not follow it. }
  WipeDir(FScratch);
  ForceDirectories(FScratch);
  W('a.txt');
  W('sub/b.txt');
end;

procedure TCopyDirTreeGuards.BeforeAll;
begin
  FScratch := ExpandFileName('build/tests/tmp/copy-dir-tree-guards');
end;

procedure TCopyDirTreeGuards.TestCopiesNestedTree;
begin
  ResetScratch;
  CopyDirTree(Src, Dst);
  Expect<Boolean>(FileExists(Dst + '/a.txt')).ToBe(True);
  Expect<Boolean>(FileExists(Dst + '/sub/b.txt')).ToBe(True);
end;

procedure TCopyDirTreeGuards.TestDirSymlinkCycleTerminatesAndIsNotCopied;
begin
  {$IFDEF UNIX}
  ResetScratch;
  { loop -> . resolves to its own parent: the minimal directory cycle. }
  if FpSymlink('.', PAnsiChar(Src + '/loop')) <> 0 then
    raise Exception.Create('fixture: FpSymlink failed for cycle link');
  { The regression assertion: this returns at all. }
  CopyDirTree(Src, Dst);
  Expect<Boolean>(FileExists(Dst + '/a.txt')).ToBe(True);
  Expect<Boolean>(FileExists(Dst + '/sub/b.txt')).ToBe(True);
  Expect<Boolean>(DirectoryExists(Dst + '/loop')).ToBe(False);
  {$ELSE}
  { The symlink fixture needs FpSymlink; the guard itself is portable. }
  Expect<Boolean>(True).ToBe(True);
  {$ENDIF}
end;

procedure TCopyDirTreeGuards.TestFileSymlinkCopiedThrough;
var SL: TStringList;
begin
  {$IFDEF UNIX}
  ResetScratch;
  if FpSymlink('a.txt', PAnsiChar(Src + '/link.txt')) <> 0 then
    raise Exception.Create('fixture: FpSymlink failed for file link');
  CopyDirTree(Src, Dst);
  Expect<Boolean>(FileExists(Dst + '/link.txt')).ToBe(True);
  SL := TStringList.Create;
  try
    SL.LoadFromFile(Dst + '/link.txt');
    Expect<Boolean>(Pos('content of a.txt', SL.Text) > 0).ToBe(True);
  finally
    SL.Free;
  end;
  {$ELSE}
  SL := nil;
  if SL = nil then Expect<Boolean>(True).ToBe(True);
  {$ENDIF}
end;

procedure TCopyDirTreeGuards.TestDanglingFileSymlinkSkipped;
begin
  {$IFDEF UNIX}
  ResetScratch;
  if FpSymlink('no-such-target',
       PAnsiChar(Src + '/dangling.txt')) <> 0 then
    raise Exception.Create('fixture: FpSymlink failed for dangling link');
  { Must skip the unresolvable link (CollectFiles skips it too), not
    raise on the failed copy-through. }
  CopyDirTree(Src, Dst);
  Expect<Boolean>(FileExists(Dst + '/a.txt')).ToBe(True);
  Expect<Boolean>(FileExists(Dst + '/dangling.txt')).ToBe(False);
  {$ELSE}
  Expect<Boolean>(True).ToBe(True);
  {$ENDIF}
end;

procedure TCopyDirTreeGuards.TestDstInsideSrcRaises;
var Raised: Boolean;
begin
  ResetScratch;
  Raised := False;
  try
    CopyDirTree(Src, Src + '/sub/dst');
  except
    on E: EExtractError do Raised := True;
  end;
  Expect<Boolean>(Raised).ToBe(True);
  { Nothing was written before the guard fired. }
  Expect<Boolean>(DirectoryExists(Src + '/sub/dst')).ToBe(False);
end;

procedure TCopyDirTreeGuards.TestDstEqualsSrcRaises;
var Raised: Boolean;
begin
  ResetScratch;
  Raised := False;
  try
    CopyDirTree(Src, Src);
  except
    on E: EExtractError do Raised := True;
  end;
  Expect<Boolean>(Raised).ToBe(True);
end;

procedure TCopyDirTreeGuards.TestDstInsideAliasedSrcRaises;
var Raised: Boolean;
begin
  {$IFDEF UNIX}
  ResetScratch;
  { alias -> src: the source reached through a link while the
    destination names the real tree. Lexically disjoint, physically
    dst-inside-src — the shape the PathContains check cannot see. }
  if FpSymlink('src', PAnsiChar(FScratch + '/alias')) <> 0 then
    raise Exception.Create('fixture: FpSymlink failed for alias link');
  Raised := False;
  try
    CopyDirTree(FScratch + '/alias', Src + '/sub/dst');
  except
    on E: EExtractError do Raised := True;
  end;
  Expect<Boolean>(Raised).ToBe(True);
  { The guard fired before ForceDirectories polluted the source. }
  Expect<Boolean>(DirectoryExists(Src + '/sub/dst')).ToBe(False);
  {$ELSE}
  Raised := False;
  if not Raised then Expect<Boolean>(True).ToBe(True);
  {$ENDIF}
end;

procedure TCopyDirTreeGuards.TestAliasedSrcToDisjointDstCopies;
begin
  {$IFDEF UNIX}
  ResetScratch;
  { Copying FROM a symlinked root into a disjoint destination is
    legal and must keep working — the identity walk only rejects
    destinations that resolve into the source. }
  if FpSymlink('src', PAnsiChar(FScratch + '/alias')) <> 0 then
    raise Exception.Create('fixture: FpSymlink failed for alias link');
  CopyDirTree(FScratch + '/alias', Dst);
  Expect<Boolean>(FileExists(Dst + '/a.txt')).ToBe(True);
  Expect<Boolean>(FileExists(Dst + '/sub/b.txt')).ToBe(True);
  {$ELSE}
  Expect<Boolean>(True).ToBe(True);
  {$ENDIF}
end;

procedure TCopyDirTreeGuards.TestPathContainsBoundaries;
begin
  { The compare CopyDirTree's guard and the extractor's link-cycle
    skip both ride on: equality counts as contained, and a sibling
    sharing a name prefix does not. }
  Expect<Boolean>(PathContains(Src, Src)).ToBe(True);
  Expect<Boolean>(PathContains(Src, Src + '/sub')).ToBe(True);
  Expect<Boolean>(PathContains(Src, Src + 'ling')).ToBe(False);
  Expect<Boolean>(PathContains(Src + '/sub', Src)).ToBe(False);
end;

procedure TCopyDirTreeGuards.SetupTests;
begin
  Test('copies a nested tree (baseline)', TestCopiesNestedTree);
  Test('terminates on a directory-symlink cycle; link not copied',
    TestDirSymlinkCycleTerminatesAndIsNotCopied);
  Test('file symlink is copied through (target bytes)',
    TestFileSymlinkCopiedThrough);
  Test('dangling file symlink is skipped, not a copy failure',
    TestDanglingFileSymlinkSkipped);
  Test('destination inside source raises EExtractError',
    TestDstInsideSrcRaises);
  Test('destination equal to source raises EExtractError',
    TestDstEqualsSrcRaises);
  Test('destination inside symlink-aliased source raises (identity walk)',
    TestDstInsideAliasedSrcRaises);
  Test('symlink-aliased source root copies to a disjoint destination',
    TestAliasedSrcToDisjointDstCopies);
  Test('PathContains: equality contained, prefix-sibling not',
    TestPathContainsBoundaries);
end;

{ ── TLongPathHelpers ─────────────────────────────────────────────── }

const
  { Win32 MAX_PATH, including the terminating NUL. }
  LEGACY_WINDOWS_MAX_PATH = 260;
  {$IFDEF MSWINDOWS}
  UNC_PROBE_DIRECTORY = '\\localhost\C$\Windows';
  {$ENDIF}

procedure TLongPathHelpers.BeforeAll;
begin
  FScratch := ExpandFileName('build/tests/tmp/long-path-'
    + IntToStr(GetProcessID));
  if LongPathDirectoryExists(FScratch) then WipeDir(FScratch);
  LongPathForceDirectories(FScratch);
end;

procedure TLongPathHelpers.AfterAll;
begin
  WipeDir(FScratch);
end;

{ An absolute directory path below the scratch root that is longer than
  MAX_PATH by itself, built from components well inside NAME_MAX. }
function TLongPathHelpers.DeepPath(const ALabel: string): string;
begin
  Result := IncludeTrailingPathDelimiter(FScratch) + ALabel;
  while Length(Result) <= LEGACY_WINDOWS_MAX_PATH + 20 do
    Result := Result + '/' + StringOfChar('d', 48);
end;

procedure TLongPathHelpers.WriteLong(const APath, AContent: string);
var Stream: TLWPTProtectedFileStream;
begin
  Stream := OpenProtectedFileStream(APath, fmCreate);
  try
    if AContent <> '' then Stream.WriteBuffer(AContent[1], Length(AContent));
  finally
    Stream.Free;
  end;
end;

function TLongPathHelpers.ReadLong(const APath: string): string;
var Stream: TLWPTProtectedFileStream;
begin
  Stream := OpenProtectedFileStream(APath, fmOpenRead or fmShareDenyNone);
  try
    SetLength(Result, Stream.Size);
    if Length(Result) > 0 then Stream.ReadBuffer(Result[1], Length(Result));
  finally
    Stream.Free;
  end;
end;

procedure TLongPathHelpers.TestCreateListRenameDelete;
var
  Dir, FilePath, Renamed: string;
  Entries: TLWPTDirectoryEntries;
begin
  Dir := DeepPath('crud');
  Expect<Boolean>(Length(Dir) > LEGACY_WINDOWS_MAX_PATH).ToBe(True);
  Expect<Boolean>(LongPathDirectoryExists(Dir)).ToBe(False);
  Expect<Boolean>(LongPathForceDirectories(Dir)).ToBe(True);
  Expect<Boolean>(LongPathDirectoryExists(Dir)).ToBe(True);
  Expect<Boolean>(LongPathFileExists(Dir)).ToBe(False);
  { Forcing an existing directory is a no-op success. }
  Expect<Boolean>(LongPathForceDirectories(Dir + '/')).ToBe(True);

  FilePath := Dir + '/file.txt';
  WriteLong(FilePath, 'abc');
  Expect<Boolean>(LongPathFileExists(FilePath)).ToBe(True);
  Expect<Boolean>(LongPathDirectoryExists(FilePath)).ToBe(False);
  Expect<string>(SHA256File(FilePath)).ToBe(SHA256Hex(BytesOf('abc')));

  Expect<Boolean>(LongPathCreateDir(Dir + '/sub')).ToBe(True);
  Expect<Boolean>(LongPathCreateDir(Dir + '/sub')).ToBe(False);
  Entries := ListDirectoryEntries(Dir, '*', faAnyFile);
  Expect<Integer>(Length(Entries)).ToBe(2);
  Entries := ListDirectoryEntries(Dir, '*.txt', faAnyFile);
  Expect<Integer>(Length(Entries)).ToBe(1);
  Expect<string>(Entries[0].Name).ToBe('file.txt');
  Expect<Int64>(Entries[0].Size).ToBe(3);
  Expect<Integer>(Length(ListDirectoryEntries(Dir, '*.none', faAnyFile)))
    .ToBe(0);
  Expect<Integer>(Length(ListDirectoryEntries(Dir + '/missing', '*',
    faAnyFile))).ToBe(0);

  Renamed := Dir + '/sub/renamed.txt';
  Expect<Boolean>(LongPathRenameFile(FilePath, Renamed)).ToBe(True);
  Expect<Boolean>(LongPathFileExists(FilePath)).ToBe(False);
  Expect<string>(ReadLong(Renamed)).ToBe('abc');
  {$IFDEF MSWINDOWS}
  { MoveFileW never replaces an existing destination (POSIX rename does). }
  WriteLong(FilePath, 'other');
  Expect<Boolean>(LongPathRenameFile(FilePath, Renamed)).ToBe(False);
  Expect<string>(ReadLong(Renamed)).ToBe('abc');
  {$ENDIF}

  Expect<Boolean>(LongPathRemoveDir(Dir + '/sub')).ToBe(False);
  Expect<Boolean>(LongPathDeleteFile(Renamed)).ToBe(True);
  Expect<Boolean>(LongPathFileExists(Renamed)).ToBe(False);
  Expect<Boolean>(LongPathRemoveDir(Dir + '/sub')).ToBe(True);
  Expect<Boolean>(LongPathDirectoryExists(Dir + '/sub')).ToBe(False);

  WipeDir(IncludeTrailingPathDelimiter(FScratch) + 'crud');
  Expect<Boolean>(LongPathDirectoryExists(Dir)).ToBe(False);
  Expect<Boolean>(LongPathDirectoryExists(
    IncludeTrailingPathDelimiter(FScratch) + 'crud')).ToBe(False);
end;

procedure TLongPathHelpers.TestAtomicWritesAndMovesPastLimit;
var
  Dir, TmpRoot, Target, Staged, MovedDir: string;
  Lines: TStringList;
begin
  Dir := DeepPath('atomic');
  TmpRoot := Dir + '/tmp';
  Target := Dir + '/state/value.txt';
  Expect<Boolean>(Length(Target) > LEGACY_WINDOWS_MAX_PATH).ToBe(True);
  Lines := TStringList.Create;
  try
    Lines.Add('one');
    { The write stages below a deep tmp root and creates the target's
      missing parent. }
    AtomicWriteText(Target, TmpRoot, Lines);
    LoadProtectedStrings(Lines, Target);
    Expect<string>(Lines[0]).ToBe('one');
  finally
    Lines.Free;
  end;
  AtomicWriteBytes(Target, TmpRoot, BytesOf('two'));
  Expect<string>(ReadLong(Target)).ToBe('two');
  Expect<Integer>(Length(ListDirectoryEntries(TmpRoot, '*', faAnyFile)))
    .ToBe(0);

  Staged := Dir + '/incoming.tmp';
  WriteLong(Staged, 'three');
  Expect<Boolean>(AtomicReplaceFile(Staged, Target)).ToBe(True);
  Expect<string>(ReadLong(Target)).ToBe('three');
  Expect<Boolean>(LongPathFileExists(Staged)).ToBe(False);

  Expect<Boolean>(AtomicMoveFile(Target, Dir + '/moved/value.txt'))
    .ToBe(True);
  Expect<Boolean>(LongPathFileExists(Target)).ToBe(False);
  Expect<string>(ReadLong(Dir + '/moved/value.txt')).ToBe('three');

  { AtomicMoveDir over an existing destination renames the old tree aside
    and removes it after the move. }
  MovedDir := Dir + '/published';
  LongPathForceDirectories(MovedDir);
  WriteLong(MovedDir + '/old.txt', 'old');
  Expect<Boolean>(AtomicMoveDir(Dir + '/moved', MovedDir)).ToBe(True);
  Expect<Boolean>(LongPathDirectoryExists(Dir + '/moved')).ToBe(False);
  Expect<Boolean>(LongPathFileExists(MovedDir + '/old.txt')).ToBe(False);
  Expect<string>(ReadLong(MovedDir + '/value.txt')).ToBe('three');
  Expect<Boolean>(AtomicRemovePath(MovedDir)).ToBe(True);
  Expect<Boolean>(LongPathDirectoryExists(MovedDir)).ToBe(False);
  WipeDir(IncludeTrailingPathDelimiter(FScratch) + 'atomic');
end;

procedure TLongPathHelpers.TestCopyHashAndWipeTree;
var
  Source, Copied, CopyRoot: string;
  Globs, NoGlobs: TStringArray;
begin
  Source := IncludeTrailingPathDelimiter(FScratch) + 'tree-source';
  LongPathForceDirectories(Source + '/nested/inner');
  WriteLong(Source + '/top.txt', 'top'#13#10);
  WriteLong(Source + '/nested/a.pas', 'unit a;');
  WriteLong(Source + '/nested/inner/b.bin', 'b'#0'c');
  Copied := DeepPath('tree-copy');
  Expect<Boolean>(Length(Copied + '/nested/inner/b.bin')
    > LEGACY_WINDOWS_MAX_PATH).ToBe(True);

  CopyDirTree(Source, Copied);
  Expect<string>(ReadLong(Copied + '/nested/inner/b.bin')).ToBe('b'#0'c');
  Expect<string>(HashTree(Copied)).ToBe(HashTree(Source));
  Expect<string>(FindTreeLink(Copied)).ToBe('');

  SetLength(Globs, 1);
  Globs[0] := 'top.txt';
  NoGlobs := nil;
  ApplyIncludeExclude(Copied, NoGlobs, Globs);
  Expect<Boolean>(LongPathFileExists(Copied + '/top.txt')).ToBe(False);
  Expect<Boolean>(LongPathFileExists(Copied + '/nested/a.pas')).ToBe(True);

  CopyRoot := IncludeTrailingPathDelimiter(FScratch) + 'tree-copy';
  WipeDir(CopyRoot);
  Expect<Boolean>(LongPathDirectoryExists(CopyRoot)).ToBe(False);
  WipeDir(Source);
end;

procedure TLongPathHelpers.TestRetainAndRestoreThroughDeepRollbackRoot;
var
  Live, RollbackRoot, Backup, FileBackup, Original: string;
  Authored: Boolean;
begin
  Live := IncludeTrailingPathDelimiter(FScratch) + 'live';
  LongPathForceDirectories(Live + '/sha256');
  WriteLong(Live + '/sha256/' + StringOfChar('a', 64) + '.toml', 'proof');
  WriteLong(Live + '/top.txt', 'top');
  Original := HashTree(Live);
  RollbackRoot := DeepPath('rollback');

  { The registry-proof shape of #347: the live tree is shallow, but its
    retained copy nests a 64-hex name below a deep rollback root. }
  Expect<Boolean>(AtomicRetainPath(Live, RollbackRoot, 'p', Backup))
    .ToBe(True);
  Expect<Boolean>(Length(Backup + '/sha256/' + StringOfChar('a', 64)
    + '.toml') > LEGACY_WINDOWS_MAX_PATH).ToBe(True);
  Expect<string>(ReadLong(Backup + '/sha256/' + StringOfChar('a', 64)
    + '.toml')).ToBe('proof');
  Expect<string>(AtomicRetainedDestination(Backup, Authored)).ToBe(Live);
  Expect<Boolean>(Authored).ToBe(False);

  WriteLong(Live + '/sha256/' + StringOfChar('b', 64) + '.toml', 'new');
  WriteLong(Live + '/top.txt', 'changed');
  Expect<Boolean>(HashTree(Live) <> Original).ToBe(True);

  Expect<Boolean>(AtomicRestorePath(Backup, Live)).ToBe(True);
  Expect<string>(HashTree(Live)).ToBe(Original);
  Expect<Boolean>(LongPathDirectoryExists(Backup)).ToBe(False);
  Expect<Boolean>(LongPathFileExists(Backup + '.rollback')).ToBe(False);

  { A retained file below the same root, discarded after commit. }
  Expect<Boolean>(AtomicRetainPath(Live + '/top.txt', RollbackRoot,
    'lockfile', FileBackup)).ToBe(True);
  Expect<Boolean>(Length(FileBackup) > LEGACY_WINDOWS_MAX_PATH).ToBe(True);
  Expect<string>(ReadLong(FileBackup)).ToBe('top');
  AtomicDiscardRetainedPath(FileBackup);
  Expect<Boolean>(LongPathFileExists(FileBackup)).ToBe(False);
  Expect<Boolean>(LongPathFileExists(FileBackup + '.rollback')).ToBe(False);

  WipeDir(IncludeTrailingPathDelimiter(FScratch) + 'rollback');
  WipeDir(Live);
end;

{$IFDEF MSWINDOWS}
procedure TLongPathHelpers.TestExtendedPathSpelling;
var Current: string;
begin
  Expect<string>(string(WindowsExtendedPath(''))).ToBe('');
  { Win32 folds '.', '..' and doubled separators, and keeps a trailing
    separator: a directory spelling never becomes a file operand. }
  Expect<string>(string(WindowsExtendedPath('C:\a\.\b\..\c//d\')))
    .ToBe('\\?\C:\a\c\d\');
  Expect<string>(string(WindowsExtendedPath('C:\a\.\b\..\c//d')))
    .ToBe('\\?\C:\a\c\d');
  Expect<string>(string(WindowsExtendedPath('C:/a/b'))).ToBe('\\?\C:\a\b');
  Expect<string>(string(WindowsExtendedPath('C:\'))).ToBe('\\?\C:\');
  Expect<string>(string(WindowsExtendedPath('\\server\share\x')))
    .ToBe('\\?\UNC\server\share\x');
  Expect<string>(string(WindowsExtendedPath('\\?\C:\already')))
    .ToBe('\\?\C:\already');
  Expect<string>(string(WindowsExtendedPath('\\.\pipe\name')))
    .ToBe('\\.\pipe\name');
  Current := ExcludeTrailingPathDelimiter(GetCurrentDir);
  Expect<string>(string(WindowsExtendedPath('rel\x')))
    .ToBe('\\?\' + Current + '\rel\x');
end;

{ CR-1: the extended spelling must name what the ordinary path named. }
procedure TLongPathHelpers.TestExtendedPathKeepsWin32Meaning;
var Dir, FilePath, Drive: string;
begin
  { Trailing dots and spaces are dropped by the Win32 parse. }
  Expect<string>(string(WindowsExtendedPath('C:\a\file.txt.')))
    .ToBe('\\?\C:\a\file.txt');
  Expect<string>(string(WindowsExtendedPath('C:\a\file.txt  ')))
    .ToBe('\\?\C:\a\file.txt');
  { A bare reserved device name keeps its device meaning instead of
    becoming a literal file named NUL in the current directory. }
  Expect<string>(string(WindowsExtendedPath('NUL'))).ToBe('\\.\NUL');
  Expect<string>(string(WindowsExtendedPath('CON'))).ToBe('\\.\CON');
  { Root-relative resolves against the current drive. }
  Drive := Copy(GetCurrentDir, 1, 2);
  Expect<string>(string(WindowsExtendedPath('\foo\bar')))
    .ToBe('\\?\' + Drive + '\foo\bar');

  Dir := DeepPath('meaning');
  LongPathForceDirectories(Dir);
  FilePath := Dir + '\file.txt';
  WriteLong(FilePath, 'x');
  Expect<Boolean>(LongPathFileExists(FilePath + '.')).ToBe(True);
  Expect<Boolean>(LongPathFileExists(FilePath + ' ')).ToBe(True);
  { A trailing separator names a directory: a file never matches it. }
  Expect<Boolean>(LongPathFileExists(FilePath + '\')).ToBe(False);
  Expect<Boolean>(LongPathFileExists(FilePath + '/')).ToBe(False);
  Expect<Boolean>(LongPathDirectoryExists(FilePath + '\')).ToBe(False);
  Expect<Boolean>(LongPathDirectoryExists(Dir + '\')).ToBe(True);
  Expect<Integer>(Length(ListDirectoryEntries(Dir + '\', '*', faAnyFile)))
    .ToBe(1);
  WipeDir(IncludeTrailingPathDelimiter(FScratch) + 'meaning');
end;

{ CR-7: an extended spelling is literal for every helper. Recursive creation
  must keep a trailing dot that the ordinary parse would fold away, and must
  not create the folded sibling instead. }
procedure TLongPathHelpers.TestExtendedSpellingStaysLiteral;
var Parent, Literal, Inner: string;
begin
  Parent := '\\?\' + ExcludeTrailingPathDelimiter(
    StringReplace(FScratch, '/', '\', [rfReplaceAll])) + '\dotted';
  Literal := Parent + '\literal.';
  Inner := Literal + '\inner';
  Expect<Boolean>(LongPathForceDirectories(Inner)).ToBe(True);
  Expect<Boolean>(LongPathDirectoryExists(Inner)).ToBe(True);
  Expect<Boolean>(LongPathDirectoryExists(Literal)).ToBe(True);
  Expect<Boolean>(LongPathDirectoryExists(Parent + '\literal')).ToBe(False);
  Expect<Integer>(Length(ListDirectoryEntries(Parent, '*', faAnyFile)))
    .ToBe(1);
  Expect<string>(ListDirectoryEntries(Parent, '*', faAnyFile)[0].Name)
    .ToBe('literal.');
  { Cleanup addresses the literal name through the extended parent. }
  WipeDir(Parent);
  Expect<Boolean>(LongPathDirectoryExists(Parent)).ToBe(False);
end;

{ Root-relative paths under a UNC current directory resolve on its share,
  not on a pseudo-drive built from the directory's first character. }
procedure TLongPathHelpers.TestRootRelativeUnderUncCurrentDirectory;
var Saved, Current, Share: string; Parts: TStringArray;
begin
  Saved := GetCurrentDir;
  Expect<Boolean>(SetCurrentDir(UNC_PROBE_DIRECTORY)).ToBe(True);
  try
    Current := GetCurrentDir;
    Parts := Copy(Current, 3, MaxInt).Split(['\']);
    Share := '\\' + Parts[0] + '\' + Parts[1];
    Expect<string>(string(WindowsExtendedPath('\foo')))
      .ToBe('\\?\UNC\' + Copy(Share, 3, MaxInt) + '\foo');
  finally
    SetCurrentDir(Saved);
  end;
end;
{$ENDIF}

const
  { An even second, so the 2-second DOS tick FileAge reports on Windows
    covers every sub-second stamp in it. }
  StampBaseSeconds = 1700000000;
  EarlierStampNanoseconds = 100000000;
  LaterStampNanoseconds = 101000000;

{ #367: two writes inside one FileAge tick keep their order, an equal time
  stays equal, and a directory or missing path has no stamp. The times are
  set explicitly, so no sleep is needed to cross a tick. Registered only
  where the filesystem keeps sub-second times; see
  TestModificationStampOnCoarseFilesystem. }
procedure TLongPathHelpers.TestModificationStampKeepsSubSecondOrder;
var
  Dir, Earlier, Later, Twin: string;
  EarlierStamp, LaterStamp, TwinStamp, Missing: TLWPTModificationStamp;
begin
  Dir := DeepPath('stamp');
  Expect<Boolean>(LongPathForceDirectories(Dir)).ToBe(True);
  Earlier := Dir + '/earlier.txt';
  Later := Dir + '/later.txt';
  Twin := Dir + '/twin.txt';
  WriteLong(Earlier, 'a');
  WriteLong(Later, 'b');
  WriteLong(Twin, 'c');
  SetFileModificationTime(Earlier, StampBaseSeconds, EarlierStampNanoseconds);
  SetFileModificationTime(Later, StampBaseSeconds, LaterStampNanoseconds);
  SetFileModificationTime(Twin, StampBaseSeconds, EarlierStampNanoseconds);

  Expect<Boolean>(LongPathModificationStamp(Earlier, EarlierStamp))
    .ToBe(True);
  Expect<Boolean>(LongPathModificationStamp(Later, LaterStamp)).ToBe(True);
  Expect<Boolean>(LongPathModificationStamp(Twin, TwinStamp)).ToBe(True);
  Expect<Int64>(EarlierStamp.Seconds).ToBe(StampBaseSeconds);
  Expect<Int64>(EarlierStamp.Nanoseconds).ToBe(EarlierStampNanoseconds);
  { FileAge cannot tell the two writes apart; the stamp can. }
  Expect<Integer>(LongPathFileAge(Later)).ToBe(LongPathFileAge(Earlier));
  Expect<Integer>(CompareModificationStamps(LaterStamp, EarlierStamp))
    .ToBe(1);
  Expect<Integer>(CompareModificationStamps(EarlierStamp, LaterStamp))
    .ToBe(-1);
  Expect<Integer>(CompareModificationStamps(TwinStamp, EarlierStamp))
    .ToBe(0);

  Expect<Boolean>(LongPathModificationStamp(Dir, Missing)).ToBe(False);
  Expect<Boolean>(LongPathModificationStamp(Dir + '/absent.txt', Missing))
    .ToBe(False);
  Expect<Int64>(Missing.Seconds).ToBe(0);
  Expect<Int64>(Missing.Nanoseconds).ToBe(0);
  WipeDir(IncludeTrailingPathDelimiter(FScratch) + 'stamp');
end;

{ The counterpart on a filesystem that drops sub-second times: two writes in
  one tick read as equal, never reversed. }
procedure TLongPathHelpers.TestModificationStampOnCoarseFilesystem;
var
  Dir, Earlier, Later: string;
  EarlierStamp, LaterStamp: TLWPTModificationStamp;
begin
  Dir := DeepPath('stamp-coarse');
  Expect<Boolean>(LongPathForceDirectories(Dir)).ToBe(True);
  Earlier := Dir + '/earlier.txt';
  Later := Dir + '/later.txt';
  WriteLong(Earlier, 'a');
  WriteLong(Later, 'b');
  SetFileModificationTime(Earlier, StampBaseSeconds, EarlierStampNanoseconds);
  SetFileModificationTime(Later, StampBaseSeconds, LaterStampNanoseconds);
  Expect<Boolean>(LongPathModificationStamp(Earlier, EarlierStamp))
    .ToBe(True);
  Expect<Boolean>(LongPathModificationStamp(Later, LaterStamp)).ToBe(True);
  Expect<Integer>(CompareModificationStamps(LaterStamp, EarlierStamp))
    .ToBe(0);
  WipeDir(IncludeTrailingPathDelimiter(FScratch) + 'stamp-coarse');
end;

{ Times a 64-bit nanosecond count since 1970 cannot hold (2300) and times
  before 1970 compare by their seconds and nanoseconds, with the
  nanoseconds of a pre-1970 time counted forward within its second. }
procedure TLongPathHelpers.TestModificationStampSpansWideDates;
const
  QuarterSecondNanoseconds = 250000000;
  { FreeBSD and other BSDs read -1 as a time that is not given. }
  JustBeforeSeconds = {$IF DEFINED(BSD) AND NOT DEFINED(DARWIN)}-2{$ELSE}-1{$ENDIF};
var
  Dir, Present, Future, PreEpoch, JustBefore, Epoch: string;
  PresentStamp, FutureStamp, PreEpochStamp, JustBeforeStamp,
    EpochStamp: TLWPTModificationStamp;
begin
  Dir := DeepPath('stamp-wide');
  Expect<Boolean>(LongPathForceDirectories(Dir)).ToBe(True);
  Present := Dir + '/present.txt';
  Future := Dir + '/future.txt';
  PreEpoch := Dir + '/pre-epoch.txt';
  JustBefore := Dir + '/just-before.txt';
  Epoch := Dir + '/epoch.txt';
  WriteLong(Present, 'a');
  WriteLong(Future, 'b');
  WriteLong(PreEpoch, 'c');
  WriteLong(JustBefore, 'd');
  WriteLong(Epoch, 'e');
  SetFileModificationTime(Present, StampBaseSeconds, EarlierStampNanoseconds);
  SetFileModificationTime(Future, FarFutureUnixSeconds, 0);
  SetFileModificationTime(PreEpoch, PreEpochUnixSeconds, 0);
  SetFileModificationTime(JustBefore, JustBeforeSeconds,
    QuarterSecondNanoseconds);
  SetFileModificationTime(Epoch, 0, 0);
  Expect<Boolean>(LongPathModificationStamp(Present, PresentStamp))
    .ToBe(True);
  Expect<Boolean>(LongPathModificationStamp(Future, FutureStamp)).ToBe(True);
  Expect<Boolean>(LongPathModificationStamp(PreEpoch, PreEpochStamp))
    .ToBe(True);
  Expect<Boolean>(LongPathModificationStamp(JustBefore, JustBeforeStamp))
    .ToBe(True);
  Expect<Boolean>(LongPathModificationStamp(Epoch, EpochStamp)).ToBe(True);

  Expect<Int64>(FutureStamp.Seconds).ToBe(FarFutureUnixSeconds);
  Expect<Int64>(FutureStamp.Nanoseconds).ToBe(0);
  Expect<Integer>(CompareModificationStamps(FutureStamp, PresentStamp))
    .ToBe(1);
  Expect<Int64>(PreEpochStamp.Seconds).ToBe(PreEpochUnixSeconds);
  Expect<Integer>(CompareModificationStamps(PreEpochStamp, PresentStamp))
    .ToBe(-1);
  Expect<Int64>(JustBeforeStamp.Seconds).ToBe(JustBeforeSeconds);
  Expect<Int64>(JustBeforeStamp.Nanoseconds).ToBe(QuarterSecondNanoseconds);
  Expect<Integer>(CompareModificationStamps(JustBeforeStamp, EpochStamp))
    .ToBe(-1);
  Expect<Integer>(CompareModificationStamps(PreEpochStamp, JustBeforeStamp))
    .ToBe(-1);
  WipeDir(IncludeTrailingPathDelimiter(FScratch) + 'stamp-wide');
end;

{$IFDEF UNIX}
procedure TLongPathHelpers.TestListsEntriesAsFindFirstDoes;
const
  Masks: array[0..4] of string = ('*', '*.txt', '?ile.*', 'file.txt', '..');
  Selections: array[0..3] of LongInt = (faAnyFile, faAnyFile or faSymLink,
    faDirectory, 0);
var
  Actual, Expected: TStringList;
  Attributes: LongInt;
  Dir, Mask: string;
  Entry: TLWPTDirectoryEntry;
  Search: TSearchRec;
begin
  Dir := FScratch + '/listing';
  LongPathForceDirectories(Dir + '/directory.txt');
  WriteLong(Dir + '/file.txt', 'abc');
  WriteLong(Dir + '/.hidden', '');
  WriteLong(Dir + '/readonly.txt', 'r');
  Expect<Integer>(FpChmod(Dir + '/readonly.txt', &444)).ToBe(0);
  Expect<Integer>(FpMkfifo(Dir + '/fifo', &600)).ToBe(0);
  Expect<Integer>(FpSymlink('file.txt', PChar(Dir + '/file-link'))).ToBe(0);
  Expect<Integer>(FpSymlink('directory.txt', PChar(Dir + '/dir-link'))).ToBe(0);
  Expect<Integer>(FpSymlink('missing', PChar(Dir + '/dangling'))).ToBe(0);
  Actual := TStringList.Create;
  Expected := TStringList.Create;
  try
    for Mask in Masks do
      for Attributes in Selections do
      begin
        Actual.Clear;
        Expected.Clear;
        for Entry in ListDirectoryEntries(Dir, Mask, Attributes) do
          Actual.Add(Format('%s %x %d', [Entry.Name, Entry.Attr, Entry.Size]));
        if SysUtils.FindFirst(Dir + '/' + Mask, Attributes, Search) = 0 then
        begin
          repeat
            if (Search.Name <> '.') and (Search.Name <> '..') then
              Expected.Add(Format('%s %x %d',
                [Search.Name, Search.Attr, Search.Size]));
          until SysUtils.FindNext(Search) <> 0;
          SysUtils.FindClose(Search);
        end;
        Actual.Sort;
        Expected.Sort;
        Expect<string>(Actual.Text).ToBe(Expected.Text);
      end;
  finally
    Expected.Free;
    Actual.Free;
  end;
end;

procedure TLongPathHelpers.TestBackslashNamesSurvive;
var
  Copied, Source: string;
  Entry: TLWPTDirectoryEntry;
  Globs, NoGlobs: TStringArray;
  Names: TStringList;
begin
  Source := FScratch + '/backslash\';
  Expect<Boolean>(LongPathForceDirectories(Source + '/new\/b\c')).ToBe(True);
  Expect<Boolean>(LongPathDirectoryExists(Source + '/new\/b\c')).ToBe(True);
  Expect<Boolean>(LongPathDirectoryExists(FScratch + '/backslash')).ToBe(False);
  Expect<Boolean>(LongPathDirectoryExists(Source + '/new\/b')).ToBe(False);
  PlantBackslashNames(Source);
  Names := TStringList.Create;
  try
    for Entry in ListDirectoryEntries(Source, '*', faAnyFile or faSymLink) do
      Names.Add(Entry.Name);
    Names.Sort;
    Names.LineBreak := '|';
    Expect<string>(Names.Text).ToBe('\|a\|b\c|b\f.txt|c\|new\|');
  finally
    Names.Free;
  end;

  Copied := FScratch + '/copied\';
  CopyDirTree(Source, Copied);
  Expect<string>(HashTree(Copied)).ToBe(HashTree(Source));
  Expect<string>(ReadLong(Copied + '/a\/\/deep\.txt')).ToBe('a\/\/deep\.txt');
  SetLength(Globs, 1);
  Globs[0] := '**/y.txt';
  NoGlobs := nil;
  ApplyIncludeExclude(Copied, NoGlobs, Globs);
  Expect<Boolean>(LongPathFileExists(Copied + '/a\/y.txt')).ToBe(False);
  Expect<Boolean>(LongPathFileExists(Copied + '/b\c/z.txt')).ToBe(True);
  WipeDir(Copied);
  WipeDir(Source);
  Expect<Boolean>(LongPathDirectoryExists(Copied)).ToBe(False);
  Expect<Boolean>(LongPathDirectoryExists(Source)).ToBe(False);
end;
{$ENDIF}

procedure TLongPathHelpers.SetupTests;
var
  Support: TTimestampSupport;
begin
  Test('creates, lists, renames and deletes past MAX_PATH',
    TestCreateListRenameDelete);
  Test('atomic writes, replacement and moves past MAX_PATH',
    TestAtomicWritesAndMovesPastLimit);
  Test('copies, hashes, filters and wipes a tree past MAX_PATH',
    TestCopyHashAndWipeTree);
  {$IFDEF UNIX}
  Test('lists entries as FindFirst does', TestListsEntriesAsFindFirstDoes);
  Test('keeps names holding a backslash', TestBackslashNamesSurvive);
  {$ENDIF}
  Test('retains and restores through a rollback root past MAX_PATH',
    TestRetainAndRestoreThroughDeepRollbackRoot);
  Support := ProbeTimestampSupport;
  if Support.SubSecond then
    Test('orders sub-second modification stamps past MAX_PATH',
      TestModificationStampKeepsSubSecondOrder)
  else
    Test('reads two writes in one coarse timestamp tick as equal past '
      + 'MAX_PATH (filesystem keeps no sub-second times)',
      TestModificationStampOnCoarseFilesystem);
  if Support.WideDates and Support.SubSecond then
    Test('orders modification stamps from before 1970 and after 2262',
      TestModificationStampSpansWideDates)
  else
    Skip('orders modification stamps from before 1970 and after 2262',
      TestModificationStampSpansWideDates,
      'the filesystem does not keep sub-second times or these dates');
  {$IFDEF MSWINDOWS}
  Test('spells absolute, UNC and relative extended-length paths',
    TestExtendedPathSpelling);
  Test('keeps the Win32 meaning of dots, devices and separators',
    TestExtendedPathKeepsWin32Meaning);
  Test('keeps an extended spelling literal when creating directories',
    TestExtendedSpellingStaysLiteral);
  { The administrative share is the only UNC directory a CI runner is
    guaranteed to reach; Wine and locked-down hosts expose none. }
  if DirectoryExists(UNC_PROBE_DIRECTORY) then
    Test('resolves root-relative paths under a UNC current directory',
      TestRootRelativeUnderUncCurrentDirectory)
  else
    Skip('resolves root-relative paths under a UNC current directory',
      TestRootRelativeUnderUncCurrentDirectory,
      UNC_PROBE_DIRECTORY + ' is not reachable on this host');
  {$ENDIF}
end;

{ ── TProtectedSharedReads ──────────────────────────────────────── }

procedure TProtectedSharedReads.BeforeAll;
begin
  FScratch := ExpandFileName('build/tests/tmp/shared-read-'
    + IntToStr(GetProcessID));
  if LongPathDirectoryExists(FScratch) then WipeDir(FScratch);
  LongPathForceDirectories(FScratch + '/tmp');
end;

procedure TProtectedSharedReads.AfterAll;
begin
  WipeDir(FScratch);
end;

function TProtectedSharedReads.Fixture(const AName, AContent: string): string;
begin
  Result := FScratch + '/' + AName;
  AtomicWriteBytes(Result, FScratch + '/tmp', BytesOf(AContent));
end;

function ReadStreamText(const AStream: TStream): string;
begin
  AStream.Position := 0;
  SetLength(Result, AStream.Size);
  if Length(Result) > 0 then AStream.ReadBuffer(Result[1], Length(Result));
end;

function ReadSharedText(const APath: string): string;
var Stream: TLWPTProtectedFileStream;
begin
  Stream := OpenProtectedFileStream(APath, fmOpenRead or fmShareDenyNone);
  try
    Result := ReadStreamText(Stream);
  finally
    Stream.Free;
  end;
end;

{ The publisher side: an atomic replacement succeeds while a shared reader
  holds the destination open, the reader keeps the bytes it opened, and
  once it closes nothing but the destination remains. On Windows this is
  ReplaceFileW's contract with a reader that shares delete access. }
procedure TProtectedSharedReads.TestReplacementKeepsASharedReaderOpen;
var
  Path: string;
  Reader: TLWPTProtectedFileStream;
  Entries: TLWPTDirectoryEntries;
begin
  LongPathForceDirectories(FScratch + '/replace');
  Path := Fixture('replace/state.toml', 'one');
  Reader := OpenProtectedFileStream(Path, fmOpenRead or fmShareDenyNone);
  try
    AtomicWriteBytes(Path, FScratch + '/tmp', BytesOf('two'));
    Expect<string>(ReadStreamText(Reader)).ToBe('one');
    Expect<string>(ReadSharedText(Path)).ToBe('two');
  finally
    Reader.Free;
  end;
  Entries := ListDirectoryEntries(FScratch + '/replace', '*', faAnyFile);
  Expect<Integer>(Length(Entries)).ToBe(1);
  Expect<string>(Entries[0].Name).ToBe('state.toml');
end;

{ Only a sharing violation is retried: a missing file fails at once. }
procedure TProtectedSharedReads.TestMissingFileIsNotRetried;
var Baseline: LongInt; Failed: Boolean;
begin
  Baseline := InterLockedExchangeAdd(ProtectedReadSharingRetries, 0);
  Failed := False;
  try
    ReadSharedText(FScratch + '/missing.toml');
  except
    on E: EFOpenError do Failed := True;
  end;
  Expect<Boolean>(Failed).ToBe(True);
  Expect<LongInt>(InterLockedExchangeAdd(ProtectedReadSharingRetries, 0))
    .ToBe(Baseline);
end;

{$IFDEF MSWINDOWS}
const
  DELETE_ACCESS_TEST = $00010000;
  FileDispositionInfoClass = 4;

function SetFileInformationByHandleTest(AFile: THandle; AClass: DWORD;
  AInfo: Pointer; ASize: DWORD): BOOL; stdcall;
  external 'kernel32' name 'SetFileInformationByHandle';

var
  { The exclusive handle the retry hook releases at the first retry. }
  HeldExclusiveHandle: THandle = 0;
  { Optional content to restore once HeldExclusiveHandle closes on retry. }
  RestoreContentOnRetry: string = '';

procedure ReleaseHeldHandleOnRetry(const APath: string);
var
  Stream: TLWPTProtectedFileStream;
begin
  if HeldExclusiveHandle = 0 then Exit;
  Windows.CloseHandle(HeldExclusiveHandle);
  HeldExclusiveHandle := 0;
  if RestoreContentOnRetry <> '' then
  begin
    Stream := OpenProtectedFileStream(APath, fmCreate);
    try
      Stream.WriteBuffer(RestoreContentOnRetry[1],
        Length(RestoreContentOnRetry));
    finally
      Stream.Free;
    end;
  end;
end;

function HoldTestHandle(const APath: string; const AAccess,
  AShare: DWORD): THandle;
begin
  Result := Windows.CreateFileW(PWideChar(WindowsExtendedPath(APath)),
    AAccess, AShare, nil, Windows.OPEN_EXISTING,
    Windows.FILE_ATTRIBUTE_NORMAL, 0);
  if Result = Windows.INVALID_HANDLE_VALUE then RaiseLastOSError;
end;

{ Uses classic FileDispositionInfo (not POSIX delete) so NTFS keeps the
  directory entry in STATUS_DELETE_PENDING until the returned handle closes. }
function HoldDeletePendingHandle(const APath: string): THandle;
var
  DeleteOnClose: Byte;
begin
  Result := HoldTestHandle(APath, DELETE_ACCESS_TEST or Windows.GENERIC_READ,
    Windows.FILE_SHARE_READ or Windows.FILE_SHARE_WRITE
      or Windows.FILE_SHARE_DELETE);
  DeleteOnClose := 1;
  if not SetFileInformationByHandleTest(Result, FileDispositionInfoClass,
       @DeleteOnClose, SizeOf(DeleteOnClose)) then
  begin
    Windows.CloseHandle(Result);
    RaiseLastOSError;
  end;
end;

{ A write-through rename keeps its handle, with delete access, open while
  the renamed file is already visible. A shared read opens beside it; a
  read that denies writing, which keeps FPC's meaning and so does not
  share delete access, fails against the same handle. }
procedure TProtectedSharedReads.TestSharedReadSharesADeleteHandle;
var
  Path: string;
  Handle: THandle;
  Denied: Boolean;
begin
  Path := Fixture('published.toml', 'complete = true');
  Handle := HoldTestHandle(Path, DELETE_ACCESS_TEST or Windows.GENERIC_READ,
    Windows.FILE_SHARE_READ or Windows.FILE_SHARE_WRITE
      or Windows.FILE_SHARE_DELETE);
  try
    Expect<string>(ReadSharedText(Path)).ToBe('complete = true');
    Denied := False;
    try
      OpenProtectedFileStream(Path, fmOpenRead or fmShareDenyWrite).Free;
    except
      on E: EFOpenError do Denied := True;
    end;
    Expect<Boolean>(Denied).ToBe(True);
  finally
    Windows.CloseHandle(Handle);
  end;
end;

{ A handle that shares nothing makes every open fail with a sharing
  violation. The retry hook releases it at the first retry, on the reading
  thread, so the read must then succeed with no timing involved. }
procedure TProtectedSharedReads.TestSharedReadRetriesASharingViolation;
var
  Path, Content: string;
  Baseline: LongInt;
begin
  Path := Fixture('held.toml', 'held = true');
  HeldExclusiveHandle := HoldTestHandle(Path, Windows.GENERIC_READ, 0);
  Baseline := InterLockedExchangeAdd(ProtectedReadSharingRetries, 0);
  ProtectedReadSharingRetryTestHook := ReleaseHeldHandleOnRetry;
  try
    Content := ReadSharedText(Path);
  finally
    ProtectedReadSharingRetryTestHook := nil;
    if HeldExclusiveHandle <> 0 then
    begin
      Windows.CloseHandle(HeldExclusiveHandle);
      HeldExclusiveHandle := 0;
    end;
  end;
  Expect<Boolean>(InterLockedExchangeAdd(ProtectedReadSharingRetries, 0)
    > Baseline).ToBe(True);
  Expect<string>(Content).ToBe('held = true');
end;

{ A file deleted while another FILE_SHARE_DELETE handle is still open enters
  STATUS_DELETE_PENDING on Windows NTFS, causing CreateFileW to fail with
  ERROR_ACCESS_DENIED until that handle closes. A shared read retries until
  the replacement is visible or the deletion settles to file-not-found. }
procedure TProtectedSharedReads.TestSharedReadRetriesDeletePendingUntilItClears;
var
  Path, Content, Failure: string;
  Baseline: LongInt;
begin
  Path := Fixture('delete-pending-restore.toml', 'old = true');
  HeldExclusiveHandle := HoldDeletePendingHandle(Path);
  RestoreContentOnRetry := 'restored = true';
  Baseline := InterLockedExchangeAdd(ProtectedReadSharingRetries, 0);
  ProtectedReadSharingRetryTestHook := ReleaseHeldHandleOnRetry;
  try
    Content := ReadSharedText(Path);
  finally
    ProtectedReadSharingRetryTestHook := nil;
    RestoreContentOnRetry := '';
    if HeldExclusiveHandle <> 0 then
    begin
      Windows.CloseHandle(HeldExclusiveHandle);
      HeldExclusiveHandle := 0;
    end;
  end;
  Expect<Boolean>(InterLockedExchangeAdd(ProtectedReadSharingRetries, 0)
    > Baseline).ToBe(True);
  Expect<string>(Content).ToBe('restored = true');

  Path := Fixture('delete-pending-gone.toml', 'old = true');
  HeldExclusiveHandle := HoldDeletePendingHandle(Path);
  RestoreContentOnRetry := '';
  Baseline := InterLockedExchangeAdd(ProtectedReadSharingRetries, 0);
  ProtectedReadSharingRetryTestHook := ReleaseHeldHandleOnRetry;
  Failure := '';
  try
    try
      ReadSharedText(Path);
    except
      on E: EFOpenError do Failure := E.Message;
    end;
  finally
    ProtectedReadSharingRetryTestHook := nil;
    if HeldExclusiveHandle <> 0 then
    begin
      Windows.CloseHandle(HeldExclusiveHandle);
      HeldExclusiveHandle := 0;
    end;
  end;
  Expect<Boolean>(Failure <> '').ToBe(True);
  Expect<Boolean>(InterLockedExchangeAdd(ProtectedReadSharingRetries, 0)
    > Baseline).ToBe(True);
  Expect<Integer>(Pos('Access is denied', Failure)).ToBe(0);
end;

{ Held past PROTECTED_READ_SHARING_RETRY_MILLISECONDS, with no hook to
  release it, the sharing violation fails the read after retrying it. }
procedure TProtectedSharedReads.TestSharedReadFailsPastItsRetryBound;
var
  Path, Failure: string;
  Handle: THandle;
  Baseline: LongInt;
begin
  Path := Fixture('exclusive.toml', 'exclusive = true');
  Handle := HoldTestHandle(Path, Windows.GENERIC_READ, 0);
  try
    Baseline := InterLockedExchangeAdd(ProtectedReadSharingRetries, 0);
    Failure := '';
    try
      ReadSharedText(Path);
    except
      on E: EFOpenError do Failure := E.Message;
    end;
    Expect<Boolean>(Failure <> '').ToBe(True);
    Expect<Boolean>(InterLockedExchangeAdd(ProtectedReadSharingRetries, 0)
      > Baseline).ToBe(True);
  finally
    Windows.CloseHandle(Handle);
  end;
end;
{$ENDIF}

procedure TProtectedSharedReads.SetupTests;
begin
  Test('an atomic replacement keeps a shared reader open on its old bytes',
    TestReplacementKeepsASharedReaderOpen);
  Test('a shared read of a missing file fails without retrying',
    TestMissingFileIsNotRetried);
  {$IFDEF MSWINDOWS}
  Test('a shared read opens beside a handle holding delete access',
    TestSharedReadSharesADeleteHandle);
  Test('a shared read retries a sharing violation until it clears',
    TestSharedReadRetriesASharingViolation);
  Test('a shared read retries a delete-pending file until it clears',
    TestSharedReadRetriesDeletePendingUntilItClears);
  Test('a shared read fails once a sharing violation outlasts its bound',
    TestSharedReadFailsPastItsRetryBound);
  {$ENDIF}
end;

{ ── TWipeDirSymlinks ───────────────────────────────────────────── }

procedure TWipeDirSymlinks.ResetScratch;
begin
  WipeDir(FScratch);
  ForceDirectories(FScratch);
end;

procedure TWipeDirSymlinks.BeforeAll;
begin
  FScratch := ExpandFileName('build/tests/tmp/wipe-dir-symlinks');
end;

procedure TWipeDirSymlinks.TestDanglingLinkIsRemoved;
begin
  {$IFDEF UNIX}
  ResetScratch;
  ForceDirectories(FScratch + '/victim');
  if FpSymlink('no-such-target',
       PAnsiChar(FScratch + '/victim/dangling')) <> 0 then
    raise Exception.Create('fixture: FpSymlink failed for dangling link');
  WipeDir(FScratch + '/victim');
  Expect<Boolean>(DirectoryExists(FScratch + '/victim')).ToBe(False);
  {$ELSE}
  Expect<Boolean>(True).ToBe(True);
  {$ENDIF}
end;

procedure TWipeDirSymlinks.TestLinkTargetOutsideTreeSurvives;
begin
  {$IFDEF UNIX}
  ResetScratch;
  ForceDirectories(FScratch + '/victim');
  WriteFixtureFile(FScratch + '/outside/keep.txt',
    'must survive the wipe');
  if FpSymlink('../outside',
       PAnsiChar(FScratch + '/victim/link')) <> 0 then
    raise Exception.Create('fixture: FpSymlink failed for outside link');
  WipeDir(FScratch + '/victim');
  Expect<Boolean>(DirectoryExists(FScratch + '/victim')).ToBe(False);
  Expect<Boolean>(FileExists(FScratch + '/outside/keep.txt')).ToBe(True);
  {$ELSE}
  Expect<Boolean>(True).ToBe(True);
  {$ENDIF}
end;

procedure TWipeDirSymlinks.SetupTests;
begin
  Test('dangling symlink entry is removed (wipe completes)',
    TestDanglingLinkIsRemoved);
  Test('link to a directory outside the tree: link dies, target survives',
    TestLinkTargetOutsideTreeSurvives);
end;

{ ── TPathGlobMatching ──────────────────────────────────────────── }

procedure ExpectMatch(const APath, APattern: string;
  AExpected: Boolean; ASuite: TTestSuite);
var Got: Boolean;
begin
  Got := MatchPathGlob(APath, APattern);
  if Got <> AExpected then
    ASuite.Fail(Format(
      'MatchPathGlob("%s", "%s") = %s; expected %s',
      [APath, APattern, BoolToStr(Got, True), BoolToStr(AExpected, True)]));
  Expect<Boolean>(True).ToBe(True);
end;

procedure TPathGlobMatching.TestExactPathMatch;
begin
  ExpectMatch('src/foo.pas', 'src/foo.pas', True, Self);
  ExpectMatch('src/foo.pas', 'src/bar.pas', False, Self);
end;

procedure TPathGlobMatching.TestSingleStarMatchesOneSegment;
begin
  ExpectMatch('src/foo.pas',     'src/*.pas',      True, Self);
  ExpectMatch('src/bar.pas',     'src/*.pas',      True, Self);
end;

procedure TPathGlobMatching.TestSingleStarRejectsSlash;
begin
  { `*` should NOT cross segment boundaries. }
  ExpectMatch('src/a/b.pas',     'src/*.pas',      False, Self);
end;

procedure TPathGlobMatching.TestDoubleStarMatchesAnyDepth;
begin
  ExpectMatch('src/a.pas',       'src/**',         True, Self);
  ExpectMatch('src/a/b.pas',     'src/**',         True, Self);
  ExpectMatch('src/a/b/c.pas',   'src/**',         True, Self);
  ExpectMatch('lib/a.pas',       'src/**',         False, Self);
end;

procedure TPathGlobMatching.TestDoubleStarMatchesZeroSegments;
begin
  { `**/foo.pas` matches `foo.pas` (zero intermediate segments) AND
    `a/foo.pas` AND `a/b/foo.pas`. }
  ExpectMatch('foo.pas',         '**/foo.pas',     True, Self);
  ExpectMatch('a/foo.pas',       '**/foo.pas',     True, Self);
  ExpectMatch('a/b/foo.pas',     '**/foo.pas',     True, Self);
end;

procedure TPathGlobMatching.TestQuestionMatchesOneChar;
begin
  ExpectMatch('src/foo.pas',     'src/fo?.pas',    True, Self);
  ExpectMatch('src/fooo.pas',    'src/fo?.pas',    False, Self);
end;

procedure TPathGlobMatching.TestExtensionGlob;
begin
  ExpectMatch('src/a/b/c.pas',   'src/**/*.pas',   True, Self);
  ExpectMatch('src/a/b/c.inc',   'src/**/*.pas',   False, Self);
end;

procedure TPathGlobMatching.TestTrailingDoubleStar;
begin
  ExpectMatch('tests',           'tests/**',       True, Self);
  ExpectMatch('tests/a/b.pas',   'tests/**',       True, Self);
end;

procedure TPathGlobMatching.TestLeadingDoubleStar;
begin
  ExpectMatch('any/depth/foo.pas','**/foo.pas',    True, Self);
  ExpectMatch('foo.pas',          '**/foo.pas',    True, Self);
end;

procedure TPathGlobMatching.TestNoMatchOnDifferentFile;
begin
  ExpectMatch('src/foo.pas',     'tests/**',       False, Self);
  ExpectMatch('docs/readme.md',  '**/*.pas',       False, Self);
end;

procedure TPathGlobMatching.SetupTests;
begin
  Test('exact path matches itself, mismatches others', TestExactPathMatch);
  Test('"*" matches a single segment',                 TestSingleStarMatchesOneSegment);
  Test('"*" does NOT cross "/" boundaries',            TestSingleStarRejectsSlash);
  Test('"**" matches paths at any depth',              TestDoubleStarMatchesAnyDepth);
  Test('"**" matches zero intermediate segments',      TestDoubleStarMatchesZeroSegments);
  Test('"?" matches exactly one character',            TestQuestionMatchesOneChar);
  Test('"src/**/*.pas" matches by extension at depth', TestExtensionGlob);
  Test('"tests/**" matches the dir and all descendants', TestTrailingDoubleStar);
  Test('"**/foo.pas" matches at any depth INCLUDING the root', TestLeadingDoubleStar);
  Test('no false positives on unrelated paths',        TestNoMatchOnDifferentFile);
end;

{ ── TCustomSources ──────────────────────────────────────────── }

function WriteCustomSourceManifest(const ASuffix, ABody: string): string;
var SL: TStringList;
begin
  ForceDirectories(TMP_DIR);
  Result := TMP_DIR + '/' + ASuffix + '.toml';
  SL := TStringList.Create;
  try
    SL.Text := ABody;
    SL.SaveToFile(Result);
  finally
    SL.Free;
  end;
end;

procedure TCustomSources.TestEmptyManifestHasNoCustomSources;
var Man: TManifest;
begin
  Man := LoadManifest(WriteCustomSourceManifest('empty-sources',
    '[package]'#10'name = "x"'#10'version = "0"'#10));
  Expect<Integer>(Length(Man.CustomSources)).ToBe(0);
end;

{ Inline-table form (ADR-0009): every entry under [sources] is an
  inline table assigned to the prefix name. }
function GiteaSourceLine(const ASectionName: string): string;
begin
  Result :=
    ASectionName + ' = { '
    + 'archive = "https://git.example.com/{user}/{repository}/archive/{ref}.tar.gz", '
    + 'git = "https://git.example.com/{user}/{repository}.git"'
    + ' }'#10;
end;

procedure TCustomSources.TestSingleCustomSourceParsed;
var Man: TManifest;
begin
  Man := LoadManifest(WriteCustomSourceManifest('one-source',
    '[package]'#10 +
    'name = "x"'#10 +
    'version = "0"'#10 +
    ''#10 +
    '[sources]'#10 +
    GiteaSourceLine('gitea')));
  Expect<Integer>(Length(Man.CustomSources)).ToBe(1);
  Expect<string>(Man.CustomSources[0].Name).ToBe('gitea');
  Expect<string>(Man.CustomSources[0].ArchiveTemplate).ToBe(
    'https://git.example.com/{user}/{repository}/archive/{ref}.tar.gz');
  Expect<string>(Man.CustomSources[0].GitTemplate).ToBe(
    'https://git.example.com/{user}/{repository}.git');
end;

procedure TCustomSources.TestMissingArchiveTemplateRejected;
begin
  ExpectManifestLoadError(WriteCustomSourceManifest('no-archive',
    '[package]'#10 +
    'name = "x"'#10 +
    'version = "0"'#10 +
    ''#10 +
    '[sources]'#10 +
    'gitea = { git = "https://git.example.com/{user}/{repository}.git" }'#10),
    '"archive" and "git" URL templates', Self);
end;

procedure TCustomSources.TestMissingGitTemplateRejected;
begin
  ExpectManifestLoadError(WriteCustomSourceManifest('no-git',
    '[package]'#10 +
    'name = "x"'#10 +
    'version = "0"'#10 +
    ''#10 +
    '[sources]'#10 +
    'gitea = { archive = "https://git.example.com/{user}/{repository}/archive/{ref}.tar.gz" }'#10),
    '"archive" and "git" URL templates', Self);
end;

procedure TCustomSources.TestArchiveTemplateMissingRefPlaceholderRejected;
begin
  ExpectManifestLoadError(WriteCustomSourceManifest('no-ref',
    '[package]'#10 +
    'name = "x"'#10 +
    'version = "0"'#10 +
    ''#10 +
    '[sources]'#10 +
    'gitea = { '
    + 'archive = "https://git.example.com/{user}/{repository}/HEAD.tar.gz", '
    + 'git = "https://git.example.com/{user}/{repository}.git"'
    + ' }'#10),
    'must contain all of {user}, {repository}, and {ref}', Self);
end;

procedure TCustomSources.TestArchiveTemplateMissingUserPlaceholderRejected;
begin
  ExpectManifestLoadError(WriteCustomSourceManifest('no-user',
    '[package]'#10 +
    'name = "x"'#10 +
    'version = "0"'#10 +
    ''#10 +
    '[sources]'#10 +
    'gitea = { '
    + 'archive = "https://git.example.com/{repository}/{ref}.tar.gz", '
    + 'git = "https://git.example.com/{user}/{repository}.git"'
    + ' }'#10),
    'must contain all of {user}, {repository}, and {ref}', Self);
end;

procedure TCustomSources.TestGitTemplateMissingRepositoryPlaceholderRejected;
begin
  ExpectManifestLoadError(WriteCustomSourceManifest('no-repo-git',
    '[package]'#10 +
    'name = "x"'#10 +
    'version = "0"'#10 +
    ''#10 +
    '[sources]'#10 +
    'gitea = { '
    + 'archive = "https://git.example.com/{user}/{repository}/archive/{ref}.tar.gz", '
    + 'git = "https://git.example.com/{user}.git"'
    + ' }'#10),
    'must contain both {user} and {repository}', Self);
end;

procedure TCustomSources.TestArchiveTemplateHttpRejected;
begin
  ExpectManifestLoadError(WriteCustomSourceManifest('http-archive',
    '[package]'#10 +
    'name = "x"'#10 +
    'version = "0"'#10 +
    ''#10 +
    '[sources]'#10 +
    'gitea = { '
    + 'archive = "http://git.example.com/{user}/{repository}/archive/{ref}.tar.gz", '
    + 'git = "https://git.example.com/{user}/{repository}.git"'
    + ' }'#10),
    'must use https://', Self);
end;

procedure TCustomSources.TestGitTemplateHttpRejected;
begin
  ExpectManifestLoadError(WriteCustomSourceManifest('http-git',
    '[package]'#10 +
    'name = "x"'#10 +
    'version = "0"'#10 +
    ''#10 +
    '[sources]'#10 +
    'gitea = { '
    + 'archive = "https://git.example.com/{user}/{repository}/archive/{ref}.tar.gz", '
    + 'git = "http://git.example.com/{user}/{repository}.git"'
    + ' }'#10),
    'must use https://', Self);
end;

procedure TCustomSources.TestRefPlaceholderInHostRejected;
var Man: TManifest;
begin
  ExpectManifestLoadError(WriteCustomSourceManifest('ref-in-archive-host',
    '[package]'#10 +
    'name = "x"'#10 +
    'version = "0"'#10 +
    ''#10 +
    '[sources]'#10 +
    'gitea = { '
    + 'archive = "https://{ref}.downloads.example/{user}/{repository}.tar.gz", '
    + 'git = "https://git.example.com/{user}/{repository}.git"'
    + ' }'#10),
    'must not use {ref} in its host', Self);
  ExpectManifestLoadError(WriteCustomSourceManifest('ref-in-git-host',
    '[package]'#10 +
    'name = "x"'#10 +
    'version = "0"'#10 +
    ''#10 +
    '[sources]'#10 +
    'gitea = { '
    + 'archive = "https://git.example.com/{user}/{repository}/{ref}.tar.gz", '
    + 'git = "https://{ref}.git.example.com/{user}/{repository}.git"'
    + ' }'#10),
    'must not use {ref} in its host', Self);
  { User and repository may name the host; ref in the path stays valid. }
  Man := LoadManifest(WriteCustomSourceManifest('user-in-host',
    '[package]'#10 +
    'name = "x"'#10 +
    'version = "0"'#10 +
    ''#10 +
    '[sources]'#10 +
    'pages = { '
    + 'archive = "https://{user}.pages.example/{repository}/{ref}.tar.gz", '
    + 'git = "https://{user}.pages.example/{repository}.git"'
    + ' }'#10));
  Expect<Integer>(Length(Man.CustomSources)).ToBe(1);
end;

procedure TCustomSources.TestShadowingBuiltinPrefixRejected;
begin
  ExpectManifestLoadError(WriteCustomSourceManifest('shadow-github',
    '[package]'#10 +
    'name = "x"'#10 +
    'version = "0"'#10 +
    ''#10 +
    '[sources]'#10 +
    GiteaSourceLine('github')),
    'shadows a built-in prefix', Self);
end;

procedure TCustomSources.TestDepWithCustomPrefixRoutes;
var Man: TManifest;
begin
  Man := LoadManifest(WriteCustomSourceManifest('dep-with-custom',
    '[package]'#10 +
    'name = "x"'#10 +
    'version = "0"'#10 +
    ''#10 +
    '[sources]'#10 +
    GiteaSourceLine('gitea') +
    ''#10 +
    '[dependencies]'#10 +
    'mylib = "gitea:team/mylib@v1.0.0"'#10));
  Expect<Integer>(Length(Man.Deps)).ToBe(1);
  Expect<string>(Man.Deps[0].Name).ToBe('mylib');
  Expect<Integer>(Ord(Man.Deps[0].SrcKind)).ToBe(Ord(skGitHost));
  Expect<Integer>(Ord(Man.Deps[0].SrcHost)).ToBe(Ord(hkCustom));
  Expect<string>(Man.Deps[0].SrcHostName).ToBe('gitea');
  Expect<string>(Man.Deps[0].SrcLocator).ToBe('team/mylib');
end;

procedure TCustomSources.TestDepWithUndeclaredCustomPrefixRejected;
begin
  { No [sources.gitea] declared; dep references gitea: prefix. }
  ExpectManifestLoadError(WriteCustomSourceManifest('undeclared',
    '[package]'#10 +
    'name = "x"'#10 +
    'version = "0"'#10 +
    ''#10 +
    '[dependencies]'#10 +
    'mylib = "gitea:team/mylib@v1.0.0"'#10),
    'unknown source prefix', Self);
end;

procedure TCustomSources.TestLockfilePermissiveOnUnknownPrefix;
var Entries: TResolvedArray;
begin
  { Lockfile entries with a "gitea:" source must load even when
    LoadLockfile has no manifest context. The kind is inferred as
    skGitHost; the host is hkCustom; the prefix is preserved for
    diagnostics; verification works via the resolvedURL + hashes. }
  Entries := LoadLockfile(
    WriteLockfileContent('permissive',
      'version = 4'#10 +
      ''#10 +
      '[package.mylib]'#10 +
      'source = "gitea:team/mylib"'#10 +
      'sourceIdentity = "git|gitea|team/mylib"'#10 +
      'constraintFingerprint = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"'#10 +
      'resolvedCommit = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"'#10 +
      'resolvedRef = "v1.0.0"'#10 +
      'resolvedURL = "https://git.example.com/team/mylib/archive/v1.0.0.tar.gz"'#10 +
      'computedHash = "sha256-tree2:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"'#10 +
      'archiveHash = "sha256:def"'#10));
  Expect<Integer>(Length(Entries)).ToBe(1);
  Expect<Integer>(Ord(Entries[0].SrcKind)).ToBe(Ord(skGitHost));
  Expect<Integer>(Ord(Entries[0].SrcHost)).ToBe(Ord(hkCustom));
  Expect<string>(Entries[0].SrcHostName).ToBe('gitea');
end;

procedure TCustomSources.SetupTests;
begin
  Test('empty manifest produces zero custom sources',
    TestEmptyManifestHasNoCustomSources);
  Test('[sources] gitea = { archive, git } inline-table parsed',
    TestSingleCustomSourceParsed);
  Test('[sources] entry missing archive template hard-errors',
    TestMissingArchiveTemplateRejected);
  Test('[sources] entry missing git template hard-errors',
    TestMissingGitTemplateRejected);
  Test('archive template missing {ref} placeholder hard-errors',
    TestArchiveTemplateMissingRefPlaceholderRejected);
  Test('archive template missing {user} placeholder hard-errors',
    TestArchiveTemplateMissingUserPlaceholderRejected);
  Test('git template missing {repository} placeholder hard-errors',
    TestGitTemplateMissingRepositoryPlaceholderRejected);
  Test('archive template using plain HTTP hard-errors',
    TestArchiveTemplateHttpRejected);
  Test('git template using plain HTTP hard-errors',
    TestGitTemplateHttpRejected);
  Test('a ref placeholder in a template host hard-errors',
    TestRefPlaceholderInHostRejected);
  Test('[sources] entry shadowing a built-in name hard-errors',
    TestShadowingBuiltinPrefixRejected);
  Test('dep with custom prefix routes to hkCustom + correct host name',
    TestDepWithCustomPrefixRoutes);
  Test('dep with undeclared custom prefix hard-errors at LoadManifest',
    TestDepWithUndeclaredCustomPrefixRejected);
  Test('lockfile read is permissive on unknown prefixes (no manifest context)',
    TestLockfilePermissiveOnUnknownPrefix);
end;

{ ── TPruneOrphans ─────────────────────────────────────────────────── }

function TPruneOrphans.SetupPruneDirs(const ASuffix: string;
  out AModules, AArchives: string): string;
begin
  Result := TMP_DIR + '/prune-' + ASuffix;
  AModules  := Result + '/modules';
  AArchives := Result + '/archives';
  if DirectoryExists(Result) then WipeDir(Result);
  ForceDirectories(AModules);
  ForceDirectories(AArchives);
end;

function TPruneOrphans.MakeEntry(const AName: string; AKind: TSourceKind;
  const AVersion: string): TResolved;
begin
  Result := Default(TResolved);
  Result.Name    := AName;
  Result.SrcKind := AKind;
  Result.Version := AVersion;
end;

procedure TPruneOrphans.TestRemovedPackagePrunesModulesAndArchive;
var
  Modules, Archives, Archive: string;
  OldLock, NewLock: TResolvedArray;
begin
  SetupPruneDirs('removed', Modules, Archives);
  ForceDirectories(Modules + '/foo/source');
  Archive := Archives + '/foo-v1.0.0.tar.gz';
  with TStringList.Create do
  try
    Text := 'fake tarball';
    SaveToFile(Archive);
  finally
    Free;
  end;

  SetLength(OldLock, 1);
  OldLock[0] := MakeEntry('foo', skGitHost, 'v1.0.0');
  NewLock := nil;

  Expect<Integer>(
    PruneOrphanedPackages(OldLock, NewLock, Modules, Archives)).ToBe(1);
  Expect<Boolean>(DirectoryExists(Modules + '/foo')).ToBe(False);
  Expect<Boolean>(FileExists(Archive)).ToBe(False);
end;

procedure TPruneOrphans.TestKindChangeToLocalPrunesOldArchive;
var
  Modules, Archives, Archive: string;
  OldLock, NewLock: TResolvedArray;
begin
  { Re-pointing a dep from a git host to a local path: the old cached
    archive must go, the (re-materialized) modules tree must stay. }
  SetupPruneDirs('kindchange', Modules, Archives);
  ForceDirectories(Modules + '/foo');
  Archive := Archives + '/foo-v1.0.0.tar.gz';
  with TStringList.Create do
  try
    Text := 'fake tarball';
    SaveToFile(Archive);
  finally
    Free;
  end;

  SetLength(OldLock, 1);
  OldLock[0] := MakeEntry('foo', skGitHost, 'v1.0.0');
  SetLength(NewLock, 1);
  NewLock[0] := MakeEntry('foo', skLocal, '');

  Expect<Integer>(
    PruneOrphanedPackages(OldLock, NewLock, Modules, Archives)).ToBe(0);
  Expect<Boolean>(FileExists(Archive)).ToBe(False);
  Expect<Boolean>(DirectoryExists(Modules + '/foo')).ToBe(True);
end;

procedure TPruneOrphans.TestVersionBumpPrunesStaleArchive;
var
  Modules, Archives, OldArchive, NewArchive: string;
  OldLock, NewLock: TResolvedArray;
begin
  SetupPruneDirs('bump', Modules, Archives);
  OldArchive := Archives + '/foo-v1.0.0.tar.gz';
  NewArchive := Archives + '/foo-v2.0.0.tar.gz';
  with TStringList.Create do
  try
    Text := 'fake tarball';
    SaveToFile(OldArchive);
    SaveToFile(NewArchive);
  finally
    Free;
  end;

  SetLength(OldLock, 1);
  OldLock[0] := MakeEntry('foo', skGitHost, 'v1.0.0');
  SetLength(NewLock, 1);
  NewLock[0] := MakeEntry('foo', skGitHost, 'v2.0.0');

  Expect<Integer>(
    PruneOrphanedPackages(OldLock, NewLock, Modules, Archives)).ToBe(0);
  Expect<Boolean>(FileExists(OldArchive)).ToBe(False);
  Expect<Boolean>(FileExists(NewArchive)).ToBe(True);
end;

procedure TPruneOrphans.TestUnchangedEntryPrunesNothing;
var
  Modules, Archives, Archive: string;
  OldLock, NewLock: TResolvedArray;
begin
  SetupPruneDirs('unchanged', Modules, Archives);
  ForceDirectories(Modules + '/foo');
  Archive := Archives + '/foo-v1.0.0.tar.gz';
  with TStringList.Create do
  try
    Text := 'fake tarball';
    SaveToFile(Archive);
  finally
    Free;
  end;

  SetLength(OldLock, 1);
  OldLock[0] := MakeEntry('foo', skGitHost, 'v1.0.0');
  NewLock := Copy(OldLock);

  Expect<Integer>(
    PruneOrphanedPackages(OldLock, NewLock, Modules, Archives)).ToBe(0);
  Expect<Boolean>(FileExists(Archive)).ToBe(True);
  Expect<Boolean>(DirectoryExists(Modules + '/foo')).ToBe(True);
end;

procedure TPruneOrphans.TestUnsafeLockfileKeyRefusesToPrune;
var
  Modules, Archives, Marker: string;
  OldLock, NewLock: TResolvedArray;
  Raised: Boolean;
begin
  { LoadLockfile refuses such a key. Should one still get here, it must
    not become a deletion path outside the modules root. }
  SetupPruneDirs('unsafe', Modules, Archives);
  Marker := TMP_DIR + '/prune-unsafe-sibling';
  ForceDirectories(Marker);

  SetLength(OldLock, 1);
  OldLock[0] := MakeEntry('../prune-unsafe-sibling', skGitHost, 'v1.0.0');
  NewLock := nil;

  Raised := False;
  try
    PruneOrphanedPackages(OldLock, NewLock, Modules, Archives);
  except
    on EExtractError do Raised := True;
  end;
  Expect<Boolean>(Raised).ToBe(True);
  Expect<Boolean>(DirectoryExists(Marker)).ToBe(True);
end;

procedure TPruneOrphans.SetupTests;
begin
  Test('a removed package loses its modules tree and archive',
    TestRemovedPackagePrunesModulesAndArchive);
  Test('a git-host → local re-point prunes the old archive',
    TestKindChangeToLocalPrunesOldArchive);
  Test('a version bump prunes the stale old archive only',
    TestVersionBumpPrunesStaleArchive);
  Test('an unchanged entry prunes nothing',
    TestUnchangedEntryPrunesNothing);
  Test('an unsafe package name is never pruned',
    TestUnsafeLockfileKeyRefusesToPrune);
end;

{ ── TSanitisePathSegmentSuite ─────────────────────────────────────── }

procedure TSanitisePathSegmentSuite.TestPlainNameUnchanged;
begin
  Expect<string>(SanitisePathSegment('alpha')).ToBe('alpha');
  Expect<string>(SanitisePathSegment('my-tool_2')).ToBe('my-tool_2');
end;

procedure TSanitisePathSegmentSuite.TestSeparatorsFlattened;
begin
  Expect<string>(SanitisePathSegment('a/b')).ToBe('a_b');
  Expect<string>(SanitisePathSegment('a\b')).ToBe('a_b');
  Expect<string>(SanitisePathSegment('C:tool')).ToBe('C_tool');
  Expect<string>(SanitisePathSegment('a/b\c:d')).ToBe('a_b_c_d');
end;

procedure TSanitisePathSegmentSuite.TestDistinctInputsCanCollide;
begin
  { Documented contract: callers keying dirs off the result must
    detect collisions themselves (CmdBuild does). }
  Expect<string>(SanitisePathSegment('a:b'))
    .ToBe(SanitisePathSegment('a_b'));
end;

procedure TSanitisePathSegmentSuite.SetupTests;
begin
  Test('plain names pass through unchanged', TestPlainNameUnchanged);
  Test('separators and colons flatten to underscores',
    TestSeparatorsFlattened);
  Test('distinct inputs can collide (callers must guard)',
    TestDistinctInputsCanCollide);
end;

{ ── TMakeTmpPathSuite ───────────────────────────────────────────── }

const
  TmpPathCallCount = 1000;
  TmpPathThreadCount = 4;
  TmpPathThreadCallCount = 250;
  EnvironmentCopyThreadCount = 8;

var
  { LongInt + Interlocked* (the codebase's cross-thread flag idiom, cf.
    TLWPTProcessTree.FImmediateTerminationRequested) so the start signal
    does not rely on unsynchronised Boolean visibility. The ready counter
    makes the barrier real: the gate opens only after every thread has
    checked in, so all copies genuinely start together. }
  EnvironmentCopyGate: LongInt = 0;
  EnvironmentCopyReady: LongInt = 0;

{ Predicts the generator's next candidate for an occupied-path test by
  advancing the trailing sequence of a previously returned path. }
function ComputeNextSequenceCandidate(const APath: string): string;
var
  Stem, Counter: string;
  Separator: Integer;
begin
  Stem := Copy(APath, 1, Length(APath) - Length(TmpPathExtension));
  Separator := LastDelimiter(TmpPathDelimiter, Stem);
  Counter := Copy(Stem, Separator + 1, MaxInt);
  Result := Copy(Stem, 1, Separator)
    + IntToStr(StrToInt64(Counter) + 1) + TmpPathExtension;
end;

constructor TMakeTmpPathThread.Create(const ARoot, AHint: string);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FRoot := ARoot;
  FHint := AHint;
  FPaths := TStringList.Create;
end;

destructor TMakeTmpPathThread.Destroy;
begin
  FPaths.Free;
  inherited Destroy;
end;

procedure TMakeTmpPathThread.Execute;
var
  Index: Integer;
begin
  try
    for Index := 1 to TmpPathThreadCallCount do
      FPaths.Add(MakeTmpPath(FRoot, FHint));
  except
    on E: Exception do FErrorText := E.Message;
  end;
end;

procedure TMakeTmpPathSuite.ResetScratch;
begin
  WipeDir(FScratch);
  ForceDirectories(FScratch);
end;

procedure TMakeTmpPathSuite.BeforeAll;
begin
  { Process-unique root: concurrent test binaries must not wipe each
    other's occupied-candidate fixtures. }
  FScratch := ExpandFileName('build/tests/tmp/make-tmp-path-'
    + IntToStr(GetProcessID));
  ResetScratch;
end;

procedure TMakeTmpPathSuite.AfterAll;
begin
  WipeDir(FScratch);
end;

procedure TMakeTmpPathSuite.TestManyCallsAreDistinct;
var
  Index: Integer;
  Paths: TStringList;
begin
  Paths := TStringList.Create;
  try
    Paths.Sorted := True;
    Paths.Duplicates := dupIgnore;
    for Index := 1 to TmpPathCallCount do
      Paths.Add(MakeTmpPath(FScratch, 'burst'));
    Expect<Integer>(Paths.Count).ToBe(TmpPathCallCount);
  finally
    Paths.Free;
  end;
end;

procedure TMakeTmpPathSuite.TestExistingCandidateIsSkipped;
var
  Candidate, ResultPath: string;
begin
  Candidate := ComputeNextSequenceCandidate(MakeTmpPath(FScratch, 'existing'));
  WriteFixtureFile(Candidate, 'occupied');

  ResultPath := MakeTmpPath(FScratch, 'existing');

  Expect<Boolean>(FileExists(Candidate)).ToBe(True);
  Expect<Boolean>(ResultPath <> Candidate).ToBe(True);
end;

procedure TMakeTmpPathSuite.TestThreadedBurstIsDistinct;
var
  AllPaths: TStringList;
  Index: Integer;
  Threads: array[0..TmpPathThreadCount - 1] of TMakeTmpPathThread;
begin
  AllPaths := TStringList.Create;
  try
    AllPaths.Sorted := True;
    AllPaths.Duplicates := dupIgnore;
    for Index := 0 to High(Threads) do
      Threads[Index] := TMakeTmpPathThread.Create(FScratch, 'threaded');
    for Index := 0 to High(Threads) do Threads[Index].Start;
    for Index := 0 to High(Threads) do Threads[Index].WaitFor;
    for Index := 0 to High(Threads) do
    begin
      Expect<string>(Threads[Index].ErrorText).ToBe('');
      AllPaths.AddStrings(Threads[Index].Paths);
    end;
    Expect<Integer>(AllPaths.Count)
      .ToBe(TmpPathThreadCount * TmpPathThreadCallCount);
  finally
    for Index := 0 to High(Threads) do Threads[Index].Free;
    AllPaths.Free;
  end;
end;

procedure TMakeTmpPathSuite.TestSiblingCallsAreDistinct;
var
  BasePath: string;
  Index: Integer;
  Paths: TStringList;
begin
  BasePath := IncludeTrailingPathDelimiter(FScratch) + 'target.txt';
  Paths := TStringList.Create;
  try
    Paths.Sorted := True;
    Paths.Duplicates := dupIgnore;
    for Index := 1 to TmpPathCallCount do
      Paths.Add(MakeSiblingTmpPath(BasePath, 'old'));
    Expect<Integer>(Paths.Count).ToBe(TmpPathCallCount);
    for Index := 0 to Paths.Count - 1 do
    begin
      Expect<string>(ExtractFileDir(Paths[Index]))
        .ToBe(ExcludeTrailingPathDelimiter(FScratch));
      Expect<Boolean>(Pos('target.txt.old.', ExtractFileName(Paths[Index])) = 1)
        .ToBe(True);
    end;
  finally
    Paths.Free;
  end;
end;

procedure TMakeTmpPathSuite.TestSiblingExistingCandidateIsSkipped;
var
  BasePath, Candidate, ResultPath: string;
begin
  BasePath := IncludeTrailingPathDelimiter(FScratch) + 'target.txt';
  Candidate := ComputeNextSequenceCandidate(MakeSiblingTmpPath(BasePath, 'old'));
  WriteFixtureFile(Candidate, 'occupied');

  ResultPath := MakeSiblingTmpPath(BasePath, 'old');

  Expect<Boolean>(FileExists(Candidate)).ToBe(True);
  Expect<Boolean>(ResultPath <> Candidate).ToBe(True);
end;

constructor TEnvironmentCopyThread.Create;
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FCopy := TStringList.Create;
  FErrorText := '';
end;

destructor TEnvironmentCopyThread.Destroy;
begin
  FCopy.Free;
  inherited Destroy;
end;

procedure TEnvironmentCopyThread.Execute;
begin
  try
    { Check in, then spin until the gate opens so every thread's copy
      starts inside the same few microseconds -- the shape that raced the
      RTL's lazy env count before AppendProcessEnvironment serialised the
      sweep. }
    InterlockedIncrement(EnvironmentCopyReady);
    while InterlockedExchangeAdd(EnvironmentCopyGate, 0) = 0 do
      ThreadSwitch;
    AppendProcessEnvironment(FCopy);
  except
    on E: Exception do FErrorText := E.Message;
  end;
end;

procedure TAppendProcessEnvironmentSuite
  .TestConcurrentCopiesAreCompleteAndIdentical;
var
  Index: Integer;
  Reference: TStringList;
  Threads: array[0..EnvironmentCopyThreadCount - 1] of
    TEnvironmentCopyThread;
begin
  Reference := TStringList.Create;
  try
    InterlockedExchange(EnvironmentCopyGate, 0);
    InterlockedExchange(EnvironmentCopyReady, 0);
    for Index := 0 to High(Threads) do
      Threads[Index] := TEnvironmentCopyThread.Create;
    for Index := 0 to High(Threads) do Threads[Index].Start;
    while InterlockedExchangeAdd(EnvironmentCopyReady, 0)
      < EnvironmentCopyThreadCount do
      ThreadSwitch;
    InterlockedExchange(EnvironmentCopyGate, 1);
    for Index := 0 to High(Threads) do Threads[Index].WaitFor;

    { The reference copy is taken after the burst on purpose: every
      concurrent copy must already match the settled snapshot. }
    AppendProcessEnvironment(Reference);
    Expect<Boolean>(Reference.Count > 0).ToBe(True);
    for Index := 0 to High(Threads) do
    begin
      Expect<string>(Threads[Index].ErrorText).ToBe('');
      Expect<Integer>(Threads[Index].Copied.Count).ToBe(Reference.Count);
      Expect<Boolean>(Threads[Index].Copied.Text = Reference.Text)
        .ToBe(True);
    end;
  finally
    for Index := 0 to High(Threads) do Threads[Index].Free;
    Reference.Free;
  end;
end;

procedure TAppendProcessEnvironmentSuite.SetupTests;
begin
  Test('concurrent environment copies are complete and identical',
    TestConcurrentCopiesAreCompleteAndIdentical);
end;

procedure TMakeTmpPathSuite.SetupTests;
begin
  Test('tight loop with one root and hint returns distinct paths',
    TestManyCallsAreDistinct);
  Test('pre-existing candidate is skipped',
    TestExistingCandidateIsSkipped);
  Test('multi-threaded burst returns distinct paths',
    TestThreadedBurstIsDistinct);
  Test('sibling paths for one base path are distinct',
    TestSiblingCallsAreDistinct);
  Test('pre-existing sibling candidate is skipped',
    TestSiblingExistingCandidateIsSkipped);
end;

{ ── TAtomicMoveBareDestination ──────────────────────────────────── }

procedure WriteBareFile(const AName, AText: string);
var
  SL: TStringList;
begin
  SL := TStringList.Create;
  try
    SL.Text := AText;
    SL.SaveToFile(AName);
  finally
    SL.Free;
  end;
end;

function ReadBareFile(const AName: string): string;
var
  SL: TStringList;
begin
  SL := TStringList.Create;
  try
    SL.LoadFromFile(AName);
    Result := Trim(SL.Text);
  finally
    SL.Free;
  end;
end;

function CountDirEntries(const APath: string): Integer;
var
  SR: TSearchRec;
begin
  Result := 0;
  if SysUtils.FindFirst(IncludeTrailingPathDelimiter(APath) + '*',
      faAnyFile or faSymLink, SR) = 0 then
    try
      repeat
        if (SR.Name <> '.') and (SR.Name <> '..') then Inc(Result);
      until SysUtils.FindNext(SR) <> 0;
    finally
      SysUtils.FindClose(SR);
    end;
end;

function CountRetiredExecutables(const APath: string): Integer;
var
  SR: TSearchRec;
begin
  Result := 0;
  if SysUtils.FindFirst(IncludeTrailingPathDelimiter(APath) + '*',
      faAnyFile, SR) = 0 then
    try
      repeat
        if IsRetiredExecutableName(SR.Name) then Inc(Result);
      until SysUtils.FindNext(SR) <> 0;
    finally
      SysUtils.FindClose(SR);
    end;
end;

{$IFDEF MSWINDOWS}
const
  SEC_IMAGE_TEST = $01000000;
  GENERIC_EXECUTE_TEST = $20000000;

type
  { An executable mapped as an image section, the way the loader maps a
    running program: the file handle closes once the section exists. }
  TMappedImage = record
    Section: THandle;
    View: Pointer;
  end;

function MapExecutableImage(const APath: string;
  out AImage: TMappedImage): Boolean;
var
  FileHandle: THandle;
begin
  AImage.Section := 0;
  AImage.View := nil;
  FileHandle := Windows.CreateFileW(PWideChar(UnicodeString(
    ExpandFileName(APath))), GENERIC_READ or GENERIC_EXECUTE_TEST,
    FILE_SHARE_READ or FILE_SHARE_DELETE, nil, OPEN_EXISTING, 0, 0);
  if FileHandle = INVALID_HANDLE_VALUE then Exit(False);
  try
    AImage.Section := Windows.CreateFileMappingW(FileHandle, nil,
      PAGE_READONLY or SEC_IMAGE_TEST, 0, 0, nil);
  finally
    Windows.CloseHandle(FileHandle);
  end;
  if AImage.Section = 0 then Exit(False);
  AImage.View := Windows.MapViewOfFile(AImage.Section, FILE_MAP_READ,
    0, 0, 0);
  Result := AImage.View <> nil;
end;

procedure UnmapExecutableImage(var AImage: TMappedImage);
begin
  if AImage.View <> nil then Windows.UnmapViewOfFile(AImage.View);
  if AImage.Section <> 0 then Windows.CloseHandle(AImage.Section);
  AImage.View := nil;
  AImage.Section := 0;
end;
{$ENDIF}

{$IFDEF UNIX}
function FindCrossDeviceBase(const AReferencePath: string;
  out AReason: string): string;
var
  ReferenceInfo, CandidateInfo: BaseUnix.Stat;
  Candidates: TStringList;
  Candidate, Probe: string;
  i: Integer;
begin
  Result := '';
  AReason := '';
  if FpStat(AReferencePath, ReferenceInfo) <> 0 then
  begin
    AReason := 'could not inspect the destination filesystem';
    Exit;
  end;

  Candidates := TStringList.Create;
  try
    Candidate := GetEnvironmentVariable(
      PROJECT_NAME + '_TEST_CROSS_DEVICE_DIR');
    if Candidate <> '' then Candidates.Add(Candidate);
    Candidates.Add('/dev/shm');
    Candidates.Add(GetTempDir(False));
    for i := 0 to Candidates.Count - 1 do
    begin
      Candidate := ExcludeTrailingPathDelimiter(Candidates[i]);
      if (Candidate = '') or not DirectoryExists(Candidate) then Continue;
      if (FpStat(Candidate, CandidateInfo) <> 0)
         or (CandidateInfo.st_dev = ReferenceInfo.st_dev) then Continue;
      Probe := IncludeTrailingPathDelimiter(Candidate)
        + PROGRAM_NAME + '-cross-device-probe-'
        + IntToStr(GetProcessID);
      try
        ForceDirectories(Probe);
        if DirectoryExists(Probe) then Exit(Candidate);
      finally
        if DirectoryExists(Probe) then WipeDir(Probe);
      end;
    end;
  finally
    Candidates.Free;
  end;
  AReason := 'no writable second filesystem is available on this host';
end;
{$ENDIF}

procedure TAtomicMoveBareDestination.BeforeAll;
begin
  FOrigDir := GetCurrentDir;
  { Process-unique root: concurrent test binaries must not wipe each
    other's fixtures. }
  FScratch := ExpandFileName('build/tests/tmp/atomic-move-bare-'
    + IntToStr(GetProcessID));
  WipeDir(FScratch);
  ForceDirectories(FScratch);
end;

procedure TAtomicMoveBareDestination.BeforeEach;
begin
  SetCurrentDir(FOrigDir);
  WipeDir(FScratch);
  ForceDirectories(FScratch);
  SetCurrentDir(FScratch);
end;

procedure TAtomicMoveBareDestination.AfterAll;
begin
  SetCurrentDir(FOrigDir);
  WipeDir(FScratch);
end;

procedure TAtomicMoveBareDestination.TestSiblingOfBareFilenameStaysRelative;
var
  Sibling: string;
begin
  Sibling := MakeSiblingTmpPath('target.txt', 'old');
  Expect<string>(ExtractFileDir(Sibling)).ToBe('.');
end;

procedure TAtomicMoveBareDestination.TestMoveFileReplacesExistingBareDestination;
begin
  WriteBareFile('dest.txt', 'stale');
  WriteBareFile('incoming.tmp', 'fresh');

  Expect<Boolean>(AtomicMoveFile('incoming.tmp', 'dest.txt')).ToBe(True);

  Expect<string>(ReadBareFile('dest.txt')).ToBe('fresh');
  Expect<Boolean>(FileExists('incoming.tmp')).ToBe(False);
  { No rename-aside backup left behind. }
  Expect<Integer>(CountDirEntries('.')).ToBe(1);
end;

procedure TAtomicMoveBareDestination.TestExclusiveMoveKeepsWhatExists;
begin
  WriteBareFile('incoming.tmp', 'new');
  WriteBareFile('kept', 'old');
  Expect<Boolean>(AtomicCreatePath('incoming.tmp', 'kept')).ToBe(False);
  Expect<string>(ReadBareFile('kept')).ToBe('old');
  Expect<string>(ReadBareFile('incoming.tmp')).ToBe('new');
  Expect<Boolean>(AtomicCreatePath('incoming.tmp', 'created')).ToBe(True);
  Expect<string>(ReadBareFile('created')).ToBe('new');
  Expect<Boolean>(FileExists('incoming.tmp')).ToBe(False);

  ForceDirectories('incoming');
  WriteBareFile('incoming/content', 'new');
  ForceDirectories('empty');
  Expect<Boolean>(AtomicCreatePath('incoming', 'empty')).ToBe(False);
  Expect<Boolean>(DirectoryExists('empty')).ToBe(True);
  Expect<string>(ReadBareFile('incoming/content')).ToBe('new');
  Expect<Boolean>(AtomicCreatePath('incoming', 'moved')).ToBe(True);
  Expect<string>(ReadBareFile('moved/content')).ToBe('new');
  Expect<Boolean>(DirectoryExists('incoming')).ToBe(False);
end;

{$IF DEFINED(BSD) AND NOT DEFINED(DARWIN)}
procedure TAtomicMoveBareDestination.TestRollbackFindsDisplacedPatch;
var
  Backup: string;
  AfterPublication: Boolean;
begin
  { ReplaceAuthoredPatch stopped with the old name free: first while it
    published, then while a rollback put the old content back. }
  for AfterPublication := False to True do
  begin
    WriteBareFile('some.patch', 'initial');
    WriteBareFile('incoming.tmp', 'publish');
    Expect<Boolean>(AtomicRetainPath('some.patch', FScratch, 'patch',
      Backup, SHA256File('incoming.tmp'))).ToBe(True);
    if AfterPublication then WriteBareFile('some.patch', 'publish');
    Expect<Boolean>(RenameFile('some.patch', 'some.patch.saved.1.a.1.tmp')).ToBe(True);
    Expect<Boolean>(AtomicRestorePath(Backup, 'some.patch')).ToBe(True);
    Expect<string>(ReadBareFile('some.patch')).ToBe('initial');
    Expect<Boolean>(FileExists('some.patch.saved.1.a.1.tmp')).ToBe(False);
  end;
  { Content that neither digest names came from an editor. Keep the journal
    until the user has placed it. }
  Expect<Boolean>(AtomicRetainPath('some.patch', FScratch, 'patch',
    Backup, SHA256File('some.patch'))).ToBe(True);
  WriteBareFile('some.patch', 'edited');
  Expect<Boolean>(RenameFile('some.patch', 'some.patch.saved.1.a.2.tmp')).ToBe(True);
  Expect<Boolean>(AtomicRestorePath(Backup, 'some.patch')).ToBe(False);
  Expect<string>(ReadBareFile('some.patch.saved.1.a.2.tmp')).ToBe('edited');
  Expect<Boolean>(RenameFile('some.patch.saved.1.a.2.tmp', 'some.patch')).ToBe(True);
  Expect<Boolean>(AtomicRestorePath(Backup, 'some.patch')).ToBe(True);
  Expect<string>(ReadBareFile('some.patch')).ToBe('edited');
end;
{$ENDIF}

procedure TAtomicMoveBareDestination.TestConditionalRollback;
var
  Backup, Expected, Marker, Proposed: string;
  Changed: Boolean;
begin
  WriteBareFile('manifest', 'initial');
  WriteBareFile('incoming.tmp', 'publish');
  Expected := SHA256File('manifest');
  Proposed := SHA256File('incoming.tmp');
  Expect<Boolean>(AtomicRetainPath('manifest', FScratch, 'manifest',
    Backup, Proposed)).ToBe(True);
  Expect<Boolean>(AtomicMoveFileIfUnchanged('incoming.tmp', 'manifest',
    Proposed, Changed)).ToBe(False);
  Expect<Boolean>(Changed).ToBe(True);
  Expect<string>(ReadBareFile('manifest')).ToBe('initial');
  Expect<Boolean>(AtomicMoveFileIfUnchanged('incoming.tmp', 'manifest',
    Expected, Changed)).ToBe(True);
  Marker := ReadBareFile(Backup + '.rollback');
  WriteBareFile(Backup + '.rollback', StringReplace(Marker, Proposed,
    StringOfChar('x', Length(Proposed)), []));
  Expect<Boolean>(AtomicRestorePath(Backup, 'manifest')).ToBe(False);
  Expect<string>(ReadBareFile('manifest')).ToBe('publish');
  Expect<string>(ReadBareFile(Backup)).ToBe('initial');
  Expect<Boolean>(FileExists(Backup + '.rollback')).ToBe(True);
  WriteBareFile(Backup + '.rollback', Marker);
  Expect<Boolean>(AtomicRestorePath(Backup, 'manifest')).ToBe(True);
  Expect<string>(ReadBareFile('manifest')).ToBe('initial');

  WriteBareFile('incoming.tmp', 'publish');
  Expect<Boolean>(AtomicRetainPath('new.patch', FScratch, 'patch',
    Backup, Proposed)).ToBe(True);
  Expect<Boolean>(AtomicMoveFileIfUnchanged('incoming.tmp', 'new.patch',
    '', Changed, True)).ToBe(True);
  WriteBareFile('new.patch', 'editor save');
  Expect<Boolean>(AtomicRestorePath(Backup, 'new.patch')).ToBe(True);
  Expect<string>(ReadBareFile('new.patch')).ToBe('editor save');
  WriteBareFile('incoming.tmp', 'publish');
  Expect<Boolean>(AtomicMoveFileIfUnchanged('incoming.tmp', 'new.patch',
    '', Changed, True)).ToBe(False);
  Expect<Boolean>(Changed).ToBe(True);
  Expect<string>(ReadBareFile('new.patch')).ToBe('editor save');
end;

procedure TAtomicMoveBareDestination.TestMoveDirReplacesExistingBareDestination;
begin
  ForceDirectories('destdir');
  WriteBareFile('destdir/stale.txt', 'stale');
  ForceDirectories('incoming');
  WriteBareFile('incoming/fresh.txt', 'fresh');

  Expect<Boolean>(AtomicMoveDir('incoming', 'destdir')).ToBe(True);

  Expect<Boolean>(FileExists('destdir/fresh.txt')).ToBe(True);
  Expect<Boolean>(FileExists('destdir/stale.txt')).ToBe(False);
  Expect<Boolean>(DirectoryExists('incoming')).ToBe(False);
  { No rename-aside backup left behind. }
  Expect<Integer>(CountDirEntries('.')).ToBe(1);
end;

procedure TAtomicMoveBareDestination.
  TestRetiredExecutableSweepMatchesOnlyRetiredImages;
const
  RetiredName = RetiredExecutablePrefix + '4242-1f1huft3e-7'
    + TmpPathExtension;
var
  Retained: Integer;
begin
  Expect<Boolean>(IsRetiredExecutableName(RetiredName)).ToBe(True);
  Expect<Boolean>(IsRetiredExecutableName(RetiredExecutablePrefix
    + '4242-1F1-7' + TmpPathExtension)).ToBe(False);
  Expect<Boolean>(IsRetiredExecutableName(RetiredExecutablePrefix
    + '4242-1f1' + TmpPathExtension)).ToBe(False);
  Expect<Boolean>(IsRetiredExecutableName(RetiredExecutablePrefix
    + '4242-1f1-7-8' + TmpPathExtension)).ToBe(False);
  Expect<Boolean>(IsRetiredExecutableName('.r-4242-1f1huft3e-7'
    + TmpPathExtension)).ToBe(False);

  WriteBareFile('app', 'current');
  WriteBareFile(RetiredName, 'retired');
  { An in-flight replacement backup and a look-alike stay untouched. }
  WriteBareFile('.r-4242-1f1huft3e-8' + TmpPathExtension, 'in flight');
  WriteBareFile(RetiredExecutablePrefix + 'notes' + TmpPathExtension, 'user');
  ForceDirectories(RetiredExecutablePrefix + '4242-1f1huft3e-9'
    + TmpPathExtension);

  Expect<Integer>(RemoveRetiredExecutables('.', '.', Retained)).ToBe(1);
  Expect<Integer>(Retained).ToBe(0);
  Expect<Boolean>(FileExists(RetiredName)).ToBe(False);
  Expect<Integer>(CountDirEntries('.')).ToBe(4);
  Expect<Integer>(RemoveRetiredExecutables('.', 'missing-dir', Retained))
    .ToBe(0);
  Expect<Integer>(Retained).ToBe(0);
end;

const
  SweepFixtureName = RetiredExecutablePrefix + '4242-1f1huft3e-7'
    + TmpPathExtension;

procedure TAtomicMoveBareDestination.
  TestRetiredExecutableSweepStaysInsideOwnerRoot;
var
  Retained: Integer;
begin
  ForceDirectories('outside');
  WriteBareFile('outside' + PathDelim + SweepFixtureName, 'foreign');
  ForceDirectories('project' + PathDelim + 'build');
  WriteBareFile('project' + PathDelim + 'build' + PathDelim
    + SweepFixtureName, 'retired');

  { A directory outside the owner root is never swept, however it is
    spelled. }
  Expect<Boolean>(RetiredExecutableSweepAllowed('project', 'outside'))
    .ToBe(False);
  Expect<Boolean>(RetiredExecutableSweepAllowed('project',
    'project' + PathDelim + '..' + PathDelim + 'outside')).ToBe(False);
  Expect<Integer>(RemoveRetiredExecutables('project', 'outside', Retained))
    .ToBe(0);
  Expect<Integer>(Retained).ToBe(0);
  Expect<Boolean>(FileExists('outside' + PathDelim + SweepFixtureName))
    .ToBe(True);

  Expect<Boolean>(RetiredExecutableSweepAllowed('project', 'project'))
    .ToBe(True);
  Expect<Integer>(RemoveRetiredExecutables('project',
    'project' + PathDelim + 'build', Retained)).ToBe(1);
  Expect<Boolean>(FileExists('project' + PathDelim + 'build' + PathDelim
    + SweepFixtureName)).ToBe(False);
end;

{$IFDEF UNIX}
function LinkEntryExists(const APath: string): Boolean;
var
  Info: BaseUnix.Stat;
begin
  Result := (FpLstat(APath, Info) = 0) and FpS_ISLNK(Info.st_mode);
end;

procedure TAtomicMoveBareDestination.TestRetiredExecutableSweepSkipsFileLinks;
const
  LiveLink = RetiredExecutablePrefix + '4242-1f1huft3e-8' + TmpPathExtension;
  DanglingLink = RetiredExecutablePrefix + '4242-1f1huft3e-9'
    + TmpPathExtension;
var
  Retained: Integer;
begin
  WriteBareFile('link-target', 'user-owned');
  WriteBareFile(SweepFixtureName, 'retired');
  Expect<Integer>(FpSymlink('link-target', LiveLink)).ToBe(0);
  Expect<Integer>(FpSymlink('missing-target', DanglingLink)).ToBe(0);

  { Only the regular retired image goes; matching links, live or dangling,
    are neither followed nor removed. }
  Expect<Integer>(RemoveRetiredExecutables('.', '.', Retained)).ToBe(1);
  Expect<Integer>(Retained).ToBe(0);
  Expect<Boolean>(FileExists(SweepFixtureName)).ToBe(False);
  Expect<Boolean>(LinkEntryExists(LiveLink)).ToBe(True);
  Expect<Boolean>(LinkEntryExists(DanglingLink)).ToBe(True);
  Expect<string>(ReadBareFile('link-target')).ToBe('user-owned');
end;

procedure TAtomicMoveBareDestination.
  TestRetiredExecutableSweepRefusesDirectoryLinks;
var
  Retained: Integer;
begin
  ForceDirectories('project');
  ForceDirectories('elsewhere/bin');
  WriteBareFile('elsewhere/' + SweepFixtureName, 'foreign');
  WriteBareFile('elsewhere/bin/' + SweepFixtureName, 'foreign');
  Expect<Integer>(FpSymlink('../elsewhere', 'project/build')).ToBe(0);
  Expect<Integer>(FpSymlink('../elsewhere', 'project/redirect')).ToBe(0);

  { The output directory itself is a link. }
  Expect<Boolean>(RetiredExecutableSweepAllowed('project', 'project/build'))
    .ToBe(False);
  Expect<Integer>(RemoveRetiredExecutables('project', 'project/build',
    Retained)).ToBe(0);
  { A link on an ancestor redirects an ordinary-looking directory. }
  Expect<Boolean>(RetiredExecutableSweepAllowed('project',
    'project/redirect/bin')).ToBe(False);
  Expect<Integer>(RemoveRetiredExecutables('project', 'project/redirect/bin',
    Retained)).ToBe(0);
  Expect<Boolean>(FileExists('elsewhere/' + SweepFixtureName)).ToBe(True);
  Expect<Boolean>(FileExists('elsewhere/bin/' + SweepFixtureName))
    .ToBe(True);
end;
{$ENDIF}

{$IFDEF MSWINDOWS}
{ mklink /J reports success under Wine without creating anything, so the
  result is the junction's presence, not the exit status. }
function TryCreateJunction(const ALink, ATarget: string): Boolean;
var
  Command: TProcess;
begin
  Command := TProcess.Create(nil);
  try
    Command.Executable := SysUtils.GetEnvironmentVariable('COMSPEC');
    if Command.Executable = '' then Command.Executable := 'cmd.exe';
    Command.Parameters.Add('/C');
    Command.Parameters.Add('mklink /J "' + ExpandFileName(ALink) + '" "'
      + ExpandFileName(ATarget) + '"');
    Command.Options := [poNoConsole];
    try
      Command.Execute;
      { A cmd.exe past the deadline is ended and raises. }
      FinishChild(Command, CHILD_COMPLETION_TIMEOUT_MILLISECONDS, 'mklink');
    except
      Exit(False);
    end;
  finally
    Command.Free;
  end;
  Result := IsDirSymlinkOrJunction(ALink);
end;

function JunctionSkipReason: string;
var
  Probe: string;
begin
  Probe := ExpandFileName('build\tests\tmp\junction-probe-'
    + IntToStr(GetProcessID));
  ForceDirectories(Probe + '\target');
  try
    if TryCreateJunction(Probe + '\link', Probe + '\target') then
      Result := ''
    else
      Result := 'directory junctions cannot be created on this host';
  finally
    Windows.RemoveDirectoryW(PWideChar(UnicodeString(Probe + '\link')));
    WipeDir(Probe);
  end;
end;

procedure TAtomicMoveBareDestination.
  TestRetiredExecutableSweepRefusesJunctions;
var
  Retained: Integer;
begin
  ForceDirectories('project');
  ForceDirectories('elsewhere\bin');
  WriteBareFile('elsewhere\' + SweepFixtureName, 'foreign');
  WriteBareFile('elsewhere\bin\' + SweepFixtureName, 'foreign');
  Expect<Boolean>(TryCreateJunction('project\build', 'elsewhere'))
    .ToBe(True);
  Expect<Boolean>(TryCreateJunction('project\redirect', 'elsewhere'))
    .ToBe(True);
  try
    Expect<Integer>(RemoveRetiredExecutables('project', 'project\build',
      Retained)).ToBe(0);
    Expect<Integer>(RemoveRetiredExecutables('project',
      'project\redirect\bin', Retained)).ToBe(0);
    Expect<Boolean>(FileExists('elsewhere\' + SweepFixtureName)).ToBe(True);
    Expect<Boolean>(FileExists('elsewhere\bin\' + SweepFixtureName))
      .ToBe(True);
  finally
    Windows.RemoveDirectoryW(PWideChar(UnicodeString(
      ExpandFileName('project\build'))));
    Windows.RemoveDirectoryW(PWideChar(UnicodeString(
      ExpandFileName('project\redirect'))));
  end;
end;
{$ENDIF}

{$IFDEF MSWINDOWS}
procedure TAtomicMoveBareDestination.TestReplaceExecutableRetiresMappedImage;
var
  Image: TMappedImage;
  Retained: Integer;
begin
  ForceDirectories('images');
  Expect<Boolean>(CopyFileContent(ParamStr(0), 'images\app.exe')).ToBe(True);
  WriteBareFile('images\incoming.tmp', 'fresh');
  Expect<Boolean>(MapExecutableImage('images\app.exe', Image)).ToBe(True);
  try
    { A self-hosted rebuild replaces the image it is running from. The
      replacement commits and the undeletable old image is retired. }
    Expect<Boolean>(AtomicReplaceExecutable('images\incoming.tmp',
      'images\app.exe', '.')).ToBe(True);
    Expect<string>(ReadBareFile('images\app.exe')).ToBe('fresh');
    Expect<Boolean>(FileExists('images\incoming.tmp')).ToBe(False);
    Expect<Integer>(CountRetiredExecutables('images')).ToBe(1);
    Expect<Integer>(CountDirEntries('images')).ToBe(2);
    { A sweep while the image is still mapped retains it. }
    Expect<Integer>(RemoveRetiredExecutables('.', 'images', Retained))
      .ToBe(0);
    Expect<Integer>(Retained).ToBe(1);
  finally
    UnmapExecutableImage(Image);
  end;

  { Once the image is released, the next executable replacement in the
    directory removes the retired image. }
  WriteBareFile('images\incoming.tmp', 'newer');
  Expect<Boolean>(AtomicReplaceExecutable('images\incoming.tmp',
    'images\app.exe', '.')).ToBe(True);
  Expect<string>(ReadBareFile('images\app.exe')).ToBe('newer');
  Expect<Integer>(CountDirEntries('images')).ToBe(1);
end;

procedure TAtomicMoveBareDestination.TestReplaceFileStaysStrictForMappedImage;
var
  Image: TMappedImage;
  Raised: Boolean;
begin
  ForceDirectories('images');
  Expect<Boolean>(CopyFileContent(ParamStr(0), 'images\app.exe')).ToBe(True);
  WriteBareFile('images\incoming.tmp', 'fresh');
  Expect<Boolean>(MapExecutableImage('images\app.exe', Image)).ToBe(True);
  try
    { Toolkit state keeps the strict contract: an undeletable backup is
      reported, never silently retired. }
    Raised := False;
    try
      AtomicReplaceFile('images\incoming.tmp', 'images\app.exe');
    except
      on E: EExtractError do Raised := True;
    end;
    Expect<Boolean>(Raised).ToBe(True);
    Expect<string>(ReadBareFile('images\app.exe')).ToBe('fresh');
    Expect<Integer>(CountRetiredExecutables('images')).ToBe(0);
  finally
    UnmapExecutableImage(Image);
  end;
end;

procedure TAtomicMoveBareDestination.TestReplaceFileAtDeepExistingDestination;
const
  DestinationName = 'destination-with-existing-bytes.txt';
  LegacyWindowsPathCeiling = 260;
var
  DeepDir, DestinationPath, LegacyBackupPath, SourcePath: string;
  PaddingLength: Integer;
begin
  PaddingLength := 245 - Length(IncludeTrailingPathDelimiter(FScratch))
    - 1 - Length(DestinationName);
  Expect<Boolean>(PaddingLength > 0).ToBe(True);
  DeepDir := IncludeTrailingPathDelimiter(FScratch)
    + StringOfChar('d', PaddingLength);
  ForceDirectories(DeepDir);
  DestinationPath := IncludeTrailingPathDelimiter(DeepDir) + DestinationName;
  SourcePath := IncludeTrailingPathDelimiter(DeepDir) + 'incoming.tmp';
  WriteBareFile(DestinationPath, 'stale');
  WriteBareFile(SourcePath, 'fresh');

  { The former destination-derived backup crosses the legacy Win32 ceiling,
    while both caller-owned paths remain below it and are valid fixtures. }
  LegacyBackupPath := MakeSiblingTmpPath(DestinationPath, 'replace-backup');
  Expect<Boolean>(Length(DestinationPath) < LegacyWindowsPathCeiling)
    .ToBe(True);
  Expect<Boolean>(Length(SourcePath) < LegacyWindowsPathCeiling).ToBe(True);
  Expect<Boolean>(Length(LegacyBackupPath) >= LegacyWindowsPathCeiling)
    .ToBe(True);

  Expect<Boolean>(AtomicReplaceFile(SourcePath, DestinationPath)).ToBe(True);
  Expect<string>(ReadBareFile(DestinationPath)).ToBe('fresh');
  Expect<Boolean>(FileExists(SourcePath)).ToBe(False);
  Expect<Integer>(CountDirEntries(DeepDir)).ToBe(1);
end;

procedure TAtomicMoveBareDestination.TestReplaceFileRejectsDirectorySource;
begin
  ForceDirectories('incoming-dir');

  Expect<Boolean>(AtomicReplaceFile('incoming-dir', 'dest.txt')).ToBe(False);
  Expect<Boolean>(DirectoryExists('incoming-dir')).ToBe(True);
  Expect<Boolean>(FileExists('dest.txt')).ToBe(False);
end;
{$ENDIF}

{$IFDEF UNIX}
procedure TAtomicMoveBareDestination.
  TestMoveFileReplacesExistingAcrossFilesystems;
var
  CrossScratch, SourcePath, DestinationPath, Backup: string;
  Changed: Boolean;
  SourceInfo, DestinationInfo: BaseUnix.Stat;
begin
  CrossScratch := IncludeTrailingPathDelimiter(FCrossDeviceBase)
    + PROGRAM_NAME + '-atomic-move-' + IntToStr(GetProcessID);
  SourcePath := CrossScratch + '/incoming.tmp';
  DestinationPath := FScratch + '/cross-device-destination.txt';
  try
    ForceDirectories(CrossScratch);
    WriteBareFile(SourcePath, 'fresh');
    WriteBareFile(DestinationPath, 'stale');
    Expect<Integer>(FpStat(SourcePath, SourceInfo)).ToBe(0);
    Expect<Integer>(FpStat(DestinationPath, DestinationInfo)).ToBe(0);
    Expect<Boolean>(SourceInfo.st_dev <> DestinationInfo.st_dev).ToBe(True);

    Expect<Boolean>(AtomicRetainPath(DestinationPath, CrossScratch, 'manifest',
      Backup, SHA256File(SourcePath))).ToBe(True);
    Expect<Boolean>(AtomicMoveFileIfUnchanged(SourcePath, DestinationPath,
      SHA256File(DestinationPath), Changed)).ToBe(True);
    Expect<Boolean>(Changed).ToBe(False);
    Expect<string>(ReadBareFile(DestinationPath)).ToBe('fresh');
    Expect<Boolean>(AtomicRestorePath(Backup, DestinationPath)).ToBe(True);
    Expect<string>(ReadBareFile(DestinationPath)).ToBe('stale');
    Expect<Boolean>(FileExists(SourcePath)).ToBe(False);
    { The EXDEV copy is staged beside the destination and leaves no sibling. }
    Expect<Integer>(CountDirEntries(FScratch)).ToBe(1);
  finally
    if DirectoryExists(CrossScratch) then WipeDir(CrossScratch);
  end;
end;
{$ENDIF}

procedure TAtomicMoveBareDestination.SetupTests;
begin
  {$IFDEF UNIX}
  FCrossDeviceBase := FindCrossDeviceBase(GetCurrentDir,
    FCrossDeviceSkipReason);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  FJunctionSkipReason := JunctionSkipReason;
  {$ENDIF}
  Test('sibling of a bare filename resolves under the current directory',
    TestSiblingOfBareFilenameStaysRelative);
  Test('bare-filename destination with existing file is replaced',
    TestMoveFileReplacesExistingBareDestination);
  Test('an exclusive move keeps an existing file or directory',
    TestExclusiveMoveKeepsWhatExists);
  Test('malformed publication marker retains recovery evidence', TestConditionalRollback);
  {$IF DEFINED(BSD) AND NOT DEFINED(DARWIN)}
  Test('rollback finds a patch whose name was given up',
    TestRollbackFindsDisplacedPatch);
  {$ENDIF}
  Test('bare-dirname destination with existing directory is replaced',
    TestMoveDirReplacesExistingBareDestination);
  Test('retired-image sweep removes only retired executable images',
    TestRetiredExecutableSweepMatchesOnlyRetiredImages);
  Test('retired-image sweep stays inside its owner root',
    TestRetiredExecutableSweepStaysInsideOwnerRoot);
  {$IFDEF MSWINDOWS}
  Test('deep existing destination is replaced without a longer-path backup',
    TestReplaceFileAtDeepExistingDestination);
  Test('file replacement rejects a directory source',
    TestReplaceFileRejectsDirectorySource);
  Test('executable replacement retires a mapped image and cleans it later',
    TestReplaceExecutableRetiresMappedImage);
  Test('file replacement stays strict when its backup is a mapped image',
    TestReplaceFileStaysStrictForMappedImage);
  if FJunctionSkipReason = '' then
    Test('retired-image sweep refuses junction-redirected directories',
      TestRetiredExecutableSweepRefusesJunctions)
  else
    Skip('retired-image sweep refuses junction-redirected directories',
      TestRetiredExecutableSweepRefusesJunctions, FJunctionSkipReason);
  {$ENDIF}
  {$IFDEF UNIX}
  Test('retired-image sweep never follows or removes file links',
    TestRetiredExecutableSweepSkipsFileLinks);
  Test('retired-image sweep refuses link-redirected directories',
    TestRetiredExecutableSweepRefusesDirectoryLinks);
  if FCrossDeviceBase <> '' then
    Test('existing file is atomically replaced across filesystems',
      TestMoveFileReplacesExistingAcrossFilesystems)
  else
    Skip('existing file is atomically replaced across filesystems',
      TestMoveFileReplacesExistingAcrossFilesystems,
      FCrossDeviceSkipReason);
  {$ENDIF}
end;

begin
  TestRunnerProgram.AddSuite(TSHA256NISTVectors.Create(
    PROJECT_NAME + '.Core: SHA-256 NIST vectors'));
  TestRunnerProgram.AddSuite(THashTreePaths.Create(
    PROJECT_NAME + '.Core: HashTree paths'));
  TestRunnerProgram.AddSuite(TTreeDigestV2.Create(
    PROJECT_NAME + '.Core: sha256-tree2 digest (ADR-0052)'));
  TestRunnerProgram.AddSuite(TLoadManifestHappy.Create(
    PROJECT_NAME + '.Manifest: LoadManifest happy path'));
  TestRunnerProgram.AddSuite(TLoadManifestValidation.Create(
    PROJECT_NAME + '.Manifest: LoadManifest validation'));
  TestRunnerProgram.AddSuite(TLoadManifestExtensions.Create(
    PROJECT_NAME + '.Manifest: LoadManifest extensions ([' + PROGRAM_NAME
    + '] / [format] / [generated])'));
  TestRunnerProgram.AddSuite(TLockfileLoading.Create(
    PROJECT_NAME + '.Install: LoadLockfile'));
  TestRunnerProgram.AddSuite(TVerifyAgainstLockfile.Create(
    PROJECT_NAME + '.Install: VerifyAgainstLockfile'));
  TestRunnerProgram.AddSuite(TConstraintFingerprintFold.Create(
    PROJECT_NAME + '.Install: ConstraintFingerprintForNode'));
  TestRunnerProgram.AddSuite(TParseDependencySource.Create(
    PROJECT_NAME + '.Manifest: ParseDependencySource'));
  TestRunnerProgram.AddSuite(TParseVersionSpec.Create(
    PROJECT_NAME + '.Manifest: ParseVersionSpec'));
  TestRunnerProgram.AddSuite(TGitProtocolParsing.Create(
    PROJECT_NAME + '.GitProtocol: ParseInfoRefs'));
  TestRunnerProgram.AddSuite(TCustomSources.Create(
    PROJECT_NAME + '.Manifest: Custom [sources]'));
  TestRunnerProgram.AddSuite(TPathGlobMatching.Create(
    PROJECT_NAME + '.Core: MatchPathGlob'));
  TestRunnerProgram.AddSuite(TSanitisePathSegmentSuite.Create(
    PROJECT_NAME + '.Core: SanitisePathSegment'));
  TestRunnerProgram.AddSuite(TMakeTmpPathSuite.Create(
    PROJECT_NAME + '.Core: MakeTmpPath uniqueness'));
  TestRunnerProgram.AddSuite(TAppendProcessEnvironmentSuite.Create(
    PROJECT_NAME + '.Core: AppendProcessEnvironment concurrency'));
  TestRunnerProgram.AddSuite(TAtomicMoveBareDestination.Create(
    PROJECT_NAME + '.Core: atomic move, bare relative destination'));
  TestRunnerProgram.AddSuite(TApplyIncludeExclude.Create(
    PROJECT_NAME + '.Core: ApplyIncludeExclude'));
  TestRunnerProgram.AddSuite(TCopyDirTreeGuards.Create(
    PROJECT_NAME + '.Core: CopyDirTree recursion guards'));
  TestRunnerProgram.AddSuite(TLongPathHelpers.Create(
    PROJECT_NAME + '.Core: long-path helpers past MAX_PATH'));
  TestRunnerProgram.AddSuite(TProtectedSharedReads.Create(
    PROJECT_NAME + '.Core: shared reads beside atomic replacement'));
  TestRunnerProgram.AddSuite(TWipeDirSymlinks.Create(
    PROJECT_NAME + '.Core: WipeDir symlink handling'));
  TestRunnerProgram.AddSuite(TPruneOrphans.Create(
    PROJECT_NAME + '.Install: PruneOrphanedPackages'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

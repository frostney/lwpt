{ LWPT.BuildSession — private compiler staging and atomic publication. }
unit LWPT.BuildSession;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,
  SysUtils,

  LWPT.BuildRequest,
  LWPT.CompilerOptions,
  LWPT.Core;

const
  BUILD_SESSION_SCHEMA_VERSION = 1;
  BUILD_PUBLICATION_FINGERPRINT_SCHEMA_VERSION = 5;
  { Older programs and private units ignored source substitutions and
    the default FPC configuration. Retire both identities together. }
  BUILD_CACHE_FINGERPRINT_SCHEMA_VERSION = 9;
  UnitSourceDigestLength = 64;
  BUILD_CACHE_OPERATION_BUILD_ENTRY = 'build-entry';
  BUILD_CACHE_OPERATION_TEST_PROGRAM = 'test-program';
  BUILD_SESSIONS_DIR = LWPT_DIR + '/sessions';
  BUILD_SESSION_DIR_ENV = PROJECT_NAME + '_SESSION_DIR';
  BUILD_SESSION_ROOT_LEDGER = LWPT_DIR + '/session-roots';
  ObservabilityLogsDirectory = '/logs/';
  ObservabilityLogExtension = '.log';
  { FPC's RTL FileRec/TextRec name buffer holds this many characters. The
    compiler writes .s assembly files and link scripts through that API and
    silently truncates longer paths: the assembly lands under a truncated
    name while the assembler command line carries the full path, so clang
    fails with "no such file or directory: ....s". Session staging must
    keep every compiler-written path within this budget. }
  COMPILER_PATH_LIMIT = 255;

type
  TLWPTProjectSearchState = record
    FileState, GeneratedOptions: string;
    CheckIncludes: Boolean;
  end;
  TLWPTBuildPublicationRequest = record
    BuildRequest: TLWPTBuildRequest;
    CompilerExecutable: string;
    CompilerArguments: TStringArray;
    UnitViewKey: string;
    ProjectSearch: TLWPTProjectSearchState;
    CheckUnitView, UnitViewSearchesRoot, ConfiguredCompiler, ProgramIndependent: Boolean;
    ManifestContentHash: string;
    PublicOutput: string;
    Environment: TStringArray;
    SearchesProjectRoot: Boolean;
    CompilerImplicitInputs: TStringArray;
    { What the compiler command reads that its arguments do not name: the
      selected driver's CacheInputs. }
    CompilerCommandInputs: TStringArray;
    WorkspacePaths: TStringArray;
    PrerequisiteOutputs: TStringArray;
    HookDefinition: TStringArray;
    HookInputs: TStringArray;
    ExcludedPaths: TStringArray;
  end;

  TLWPTLinkedInput = record
    Path, State: string;
  end;
  { What FPC reads for a unit or program beside its own source. }
  TLWPTUnitLinks = record
    Source: string;
    { Every include, also one that another include reads. Only a traced
      set lists them. }
    Includes: array of TLWPTLinkedInput;
    { Each resource as written and in the spellings of another case, up
      to the first that exists. State is empty while no file is there. FPC copies the one it
      finds beside the compiled unit. }
    Resources: array of TLWPTLinkedInput;
    { FPC looks for an object relative to the unit, so a stored unit would
      no longer find it. }
    Objects: Boolean;
  end;
  TLWPTUnitLinksArray = array of TLWPTUnitLinks;
  { Optional input to the FPC unit cache. A source edit keeps Context
    stable while its individual digest changes. These are the same reads
    that address the complete executable and guard its publication. }
  TLWPTUnitInputs = record
    Context: string;
    { Links names every unit of the program with all its includes. Without
      it Context covers the content of every include. }
    Traced: Boolean;
    Sources, RequiredPaths: TStringArray;
    Links: TLWPTUnitLinksArray;
    { Where FPC finds units, precompiled ones too. }
    UnitDirectories: TStringArray;
    { Why the units cannot be reused: the first input that a source names
      itself, or what left Context empty. }
    ExplicitInput, Bypass: string;
  end;
  PLWPTUnitInputs = ^TLWPTUnitInputs;

  { The reusable address and the publication precondition are derived from
    the same reads. A compile with an empty Cache key is never stored. }
  TLWPTBuildFingerprints = record
    Publication, Cache, CacheBypass: string;
  end;

  TLWPTBuildPublicationResult = (bprPublished, bprStale);

  { Only a requested launch needs a receipt. Its snapshot is taken inside
    publication, before a graph's final hook can replace the executable. }
  TLWPTPublishedBuild = class
  private
    FProjectRoot, FSessionsRoot, FOutput, FIdentity, FDigest: string;
    procedure Remember(const AProjectRoot, ASessionsRoot, AOutput: string);
  public
    { Release this guard immediately after starting the process. }
    function AcquireLaunchGuard: TObject;
    property ProjectRoot: string read FProjectRoot;
    property Output: string read FOutput;
  end;

  { Raised by CaptureBuildCacheFingerprint when the compile's arguments may
    make the compiler read inputs that no fixed path holds, so a reusable
    result cannot be addressed. }
  ELWPTUnboundedCompilerInputs = class(ELWPTError);

  { Compiler-input content at one moment: each distinct path once, with the
    content the build cache fingerprint would hash for it. Contents[i]
    belongs to Paths[i]. }
  TLWPTInputSnapshot = record
    Paths: TStringArray;
    Contents: TStringArray;
  end;

  TLWPTBuildSession = class
  private
    FProjectRoot: string;
    FSessionsRoot: string;
    FDefaultSessionsRoot: Boolean;
    FSessionID: string;
    FSessionRoot: string;
    FSessionOwnerGuardPath: string;
    FSessionOwnerGuard: TObject;
    FFinished: Boolean;
    FProgramJobs: TStringList;
    FProjectIdentity: string;
    FCleanupWarnings: TStringList;
    FCompilerProbeCount: LongInt;
    function JobLogPath(const AName: string): string;
    procedure WriteLog(const APath, AOutput: string);
    procedure WriteState(const AState: string);
    procedure PruneSupersededJobs;
    procedure ReleaseOwnerGuard;
  public
    constructor Create(const AProjectRoot: string); overload;
    constructor Create(const AProjectRoot, ASessionsRoot: string); overload;
    destructor Destroy; override;
    { One build job's private staging. A later session that stages the same
      job supersedes the whole directory. }
    function JobRoot(const AName: string): string;
    { A job root holding one directory per program (test programs). A later
      session supersedes each program directory on its own, so a run of
      selected programs leaves the others' staging alone. Call it from the
      thread that owns the session, before workers start. }
    function ProgramJobsRoot(const AName: string): string;
    function JobLogReference(const AName: string): string;
    function SessionReference: string;
    procedure WriteJobLog(const AName, AOutput: string);
    procedure WriteCompilerProbeLog(const ARecord: string);
    procedure Finish(ASuccess: Boolean; const ADetail: string = '');
    { Superseded staging this session could not remove when it finished,
      one line each, for the command to report. Empty on a clean sweep. }
    property CleanupWarnings: TStringList read FCleanupWarnings;
    property SessionID: string read FSessionID;
    property SessionRoot: string read FSessionRoot;
    property SessionsRoot: string read FSessionsRoot;
  end;

function FilesystemIdentity(const APath: string): string;
{ One file at a time for interruptible polling. Never block on a FIFO. }
function SnapshotFileState(const APath: string): string;
function ResolveBuildSessionsRoot(const AProjectRoot,
  AManifestSessionsDir, AEnvironmentBase: string): string;
function BuildSessionsProjectRoot(const AProjectRoot,
  AConfiguredRoot: string): string;

{ FPC can resolve an include from its working directory irrespective of
  extension. Return only root files, in a stable checkout-relative order. }
function ProjectRootCompilerInputs(const AProjectRoot: string;
  const AExcludedPaths: TStringArray): TStringArray;
{ The names among AFiles, all in the project root, that no compile of this
  request can read. Empty when LWPT cannot tell. }
function UnreadRootFiles(const AProjectRoot: string; const ARequest: TLWPTBuildPublicationRequest;
  const AFiles: TStringArray): TStringArray;
function CaptureBuildFingerprints(
  const AProjectRoot, AManifestPath, ACfgPath, ALockPath,
  AModulesPath: string;
  const ARequest: TLWPTBuildPublicationRequest;
  const AUnits: PLWPTUnitInputs = nil): TLWPTBuildFingerprints;
function CaptureBuildPublicationFingerprint(
  const AProjectRoot, AManifestPath, ACfgPath, ALockPath,
  AModulesPath: string;
  const ARequest: TLWPTBuildPublicationRequest): string;
function CaptureBuildCacheFingerprint(
  const AProjectRoot, AManifestPath, ACfgPath, ALockPath,
  AModulesPath: string;
  const ARequest: TLWPTBuildPublicationRequest;
  const AOperation: string = BUILD_CACHE_OPERATION_BUILD_ENTRY;
  const AUnits: PLWPTUnitInputs = nil): string;
function NeutralBuildCacheRequest(const ARequest: TLWPTBuildRequest;
  const APublicOutput: string): TLWPTBuildRequest;
{ Fingerprint each distinct path in APaths once, walking directories with the
  build cache's walk and AExcludedPaths. Relative paths resolve against
  AProjectRoot. A file that cannot be read is recorded by its size and time
  instead of failing the capture. }
function CaptureInputSnapshot(const AProjectRoot: string;
  const APaths, AExcludedPaths: TStringArray): TLWPTInputSnapshot;
{ Fingerprint ASnapshot's paths again and return the first one whose content
  differs, or '' when every path still matches. }
function FirstChangedInput(const AProjectRoot: string;
  const ASnapshot: TLWPTInputSnapshot;
  const AExcludedPaths: TStringArray; const AIgnored: TStrings = nil): string;
{ Read the file at APath (relative paths resolve against AProjectRoot) once,
  without blocking, and return the state an input snapshot records for it,
  with the bytes that state describes in AContent: 'missing' and no content
  when nothing or a directory is there. Raises ELWPTError when the path is
  another kind of special file or cannot be read. }
function CaptureInputFile(const AProjectRoot, APath: string;
  out AContent: string): string;
{ The state ASnapshot recorded for APath, or '' when it has no such path. }
function InputSnapshotState(const AProjectRoot: string;
  const ASnapshot: TLWPTInputSnapshot; const APath: string): string;
function BuildSessionPathKey(const AValue: string): string;
function CaptureCompilerOptions(const AProjectRoot: string;
  const AArguments: array of string; const ARequest: TLWPTBuildRequest;
  const ADefaults: TStringArray = nil): TLWPTOptionFiles;
procedure AppendUnitDirsFromOptions(const AOptions: TStrings;
  var ADirs: TStringArray);
function AppendUnitDirsFromCfg(const ACfgPath: string;
  var ADirs: TStringArray): string;
{ Appends the directories that the unit, include, object and library search
  options among AOptions (-Fu, -Fi, -Fo, -Fl, -I) can make the compiler
  read, resolved as FPC 3.2 resolves them. An option lists entries separated
  by ";", and outside Windows also by ":". An entry may be Pascal-quoted. A
  leading "=" names a path below the sysroot, which -XR sets for -Fl and
  which is empty for every other option. Macros are replaced first, as
  ExpandSearchMacros describes. A "*" wildcard, and an $FPC* macro whose
  value only the compiler knows, make an entry add its fixed leading
  directory, which holds every directory it can resolve to unless a ".."
  follows. An "=" entry of -Fl adds one
  directory per -XR value in AOptions and one without a sysroot, because the
  sysroot that applies depends on option order. An empty entry names the
  current directory, which this adds nothing for. }
procedure AppendCompilerSearchDirectories(const AOptions: array of string;
  var ADirectories: TStringArray); overload;
{ The same, also naming in AUnbounded (when it is '') the first option with
  an entry whose fixed leading directory may not hold what it resolves to:
  a ".." after a wildcard or an $FPC* macro. }
procedure AppendCompilerSearchDirectories(const AOptions: array of string;
  var ADirectories: TStringArray; var AUnbounded: string); overload;
{ Appends what AArguments make the compiler read through its options: each
  option file that an "@file" argument names and each file those include,
  and the directories that AppendCompilerSearchDirectories finds among the
  options, those of the files read included. Files are read as FPC 3.2's
  Interpret_file reads them: one option per line, spaces, tabs and commas
  around it removed; ";" lines are comments; "#INCLUDE <file>" reads another
  file and "#CFGDIR <dirs>" adds directories to look for such files in
  first, both after macro expansion; and the lines of every #IFDEF branch
  count, since any of them may apply. A file FPC looks for in #CFGDIR
  directories appends every place it may be found and reads each one that
  exists, since the branches decide which #CFGDIR lines applied. Relative
  paths resolve against AProjectRoot. A file is read without blocking,
  once, and one that is not a regular file or cannot be read names nothing
  more. }
procedure AppendCompilerArgumentInputs(const AProjectRoot: string;
  const AArguments: array of string; var APaths: TStringArray); overload;
{ The same, also appending each option file it read to AReadFiles and the
  state CaptureInputFile gave it to AReadStates, '' where that read failed
  or met a file that is not regular. }
procedure AppendCompilerArgumentInputs(const AProjectRoot: string;
  const AArguments: array of string;
  var APaths, AReadFiles, AReadStates: TStringArray); overload;
{ The same, also naming in AUnbounded (when it is '') the first argument,
  option or directive that may make the compiler read beyond APaths: a
  ".." after a wildcard or an $FPC* macro, an option file named through an
  $FPC* macro, a #CFGDIR entry with a wildcard or such a macro, a macro
  expansion that reached its bound, or option files nested past FPC's
  limit. }
procedure AppendCompilerArgumentInputs(const AProjectRoot: string;
  const AArguments: array of string;
  var APaths, AReadFiles, AReadStates: TStringArray;
  var AUnbounded: string); overload;
{ True when ARecorded, the state an input snapshot or fingerprint recorded
  for a file, still describes ACaptured, the state CaptureInputFile gave it
  ('' when that read failed). }
function InputStateMatchesCapture(const ARecorded,
  ACaptured: string): Boolean;
function LongestCompiledBaseNameLength(const ADirectories: TStringArray;
  const AEntrySource: string): Integer;
procedure EnsureCompilerPathBudget(const AUnitDirectory,
  AExecutableDirectory: string; ALongestBaseNameLength: Integer);
function BuildPublicationLockPath(const ASessionsRoot, AOutput: string): string;
{ The identity of the file at AOutput that every spelling of it shares: its
  parent directory's filesystem identity and its name, folded to lower case
  where the filesystem usually ignores case. Creates the parent directory,
  so the identity stays the same once the file exists. }
function BuildOutputIdentity(const AOutput: string): string;
{ Take the project's build-coordination lock, the session-root ledger lock
  that every build's publication already shares across processes, threads
  and relocated session roots, for a short project-wide critical section.
  Free the result to release it. }
function AcquireBuildCoordinationLock(const AProjectRoot: string): TObject;
{ The primitives behind build sessions, for other per-project coordination
  state. AcquireOwnerGuard creates APath and holds it under a
  non-inherited operating-system lock (fcntl on Unix, LockFileEx on Windows)
  until the result is freed or the process exits; it raises when the guard
  cannot be taken. OwnerGuardHeld probes another process's guard: it opens
  and closes APath, so a process must never probe a guard it holds itself.
  AcquireShortLock takes the advisory lock at APath for a short critical
  section, waiting at most as long as a build publication does, and raises
  EConcurrencyError when that wait runs out or when APath is a link, which
  it never opens through. Free its result to release it. }
function AcquireOwnerGuard(const APath, ADescription: string): TObject;
function OwnerGuardHeld(const APath: string): Boolean;
function AcquireShortLock(const APath: string): TObject;
{ Creates APath and its parents, retrying while concurrent processes create
  the same components; True when the directory exists afterwards. }
function EnsureSharedDirectory(const APath: string): Boolean;
{$IFDEF OBJECTSTORE_TESTING}
type
  TLWPTSessionFinishTestHook = procedure(const ASessionRoot: string);
  TLWPTOptionFileReadTestHook = procedure(const APath: string);

var
  { Test-only: called by a failing Finish while it still holds the
    build-coordination lock, after its terminal state and owner guard are
    settled. Production code must leave it nil. }
  SessionFinishBeforeCoordinationReleaseTestHook: TLWPTSessionFinishTestHook;
  { Test-only: called by AppendCompilerArgumentInputs right after it reads
    an option file, with the path it read. Production code must leave it
    nil. }
  OptionFileReadTestHook: TLWPTOptionFileReadTestHook;

{$ENDIF}
function PublishBuildArtifact(const AProjectRoot, ACandidatePath,
  ADestinationPath, AExpectedFingerprint, AManifestPath, ACfgPath,
  ALockPath, AModulesPath: string;
  const ARequest: TLWPTBuildPublicationRequest;
  const ASessionsRoot: string = '';
  const AReceipt: TLWPTPublishedBuild = nil): TLWPTBuildPublicationResult;
procedure RepairBuildSessions(const AProjectRoot: string;
  out ARemoved, ARetained: Integer); overload;
procedure RepairBuildSessions(const AProjectRoot, ATemporaryRoot: string;
  out ARemoved, ARetained: Integer;
  out ATemporaryRootCleaned: Boolean); overload;
{ Collect every reason, so that fixing one does not only reveal the next.
  The text has to fit one line of a log. }
procedure AddBypass(var ABypass: string; const AReason: string);

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  Unix,
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Windows,
  {$ENDIF}
  contnrs,
  DateUtils,
  StrUtils,

  LWPT.Analysis.Pascal,
  LWPT.Analysis.References,
  LWPT.DependencyGraph,
  LWPT.UnitView,
  LWPT.WatchState;

const
  PUBLICATION_LOCK_WAIT_MILLISECONDS = 30000;
  UNREADABLE_INPUT_PREFIX = 'file:unreadable';
  SESSION_PARTIAL_GRACE_MILLISECONDS = 5000;
  SESSION_ROOT_LEDGER_SCHEMA_VERSION = 1;
  SESSION_ROOT_IDENTITY_SCHEMA_VERSION = 2;
  SESSION_ROOT_IDENTITY_FILE = 'project.identity';
  {$IFDEF UNIX}
  {$IFDEF LINUX}
  F_WRLCK_LWPT = 1;
  F_UNLCK_LWPT = 2;
  {$ELSE}
  F_WRLCK_LWPT = F_WRLCK;
  F_UNLCK_LWPT = F_UNLCK;
  {$ENDIF}
  {$ENDIF}
  {$I LWPT.FileFlags.inc}
  {$IFDEF MSWINDOWS}
  LOCKFILE_EXCLUSIVE_LOCK_LWPT = $00000002;
  LOCKFILE_FAIL_IMMEDIATELY_LWPT = $00000001;
  {$ENDIF}

var
  NextSessionCounter: QWord;
  PublicationCriticalSections:
    array[0..63] of TRTLCriticalSection;
  { Sessions whose owner guard this process holds. Unix record locks belong
    to the process, so probing such a guard from the same process succeeds
    and closing the probe descriptor drops the owner's lock. The
    inactivity predicate consults this list instead of probing. }
  LiveSessionIDs: TStringList;
  LiveSessionCriticalSection: TRTLCriticalSection;

type
  ELWPTParsedManifestChanged = class(ELWPTError);

  {$IFDEF UNIX}
  {$IFDEF LINUX}
  TLWPTFlock = BaseUnix.FLock;
  {$ELSE}
  TLWPTFlock = TFlock;
  {$ENDIF}
  {$ENDIF}

  TLWPTPublicationLock = class
  private
    FPath: string;
    FRefuseLinks: Boolean;
    FCriticalSectionIndex: Integer;
    FCriticalSectionEntered: Boolean;
    {$IFDEF UNIX}
    FDescriptor: LongInt;
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    FHandle: THandle;
    {$ENDIF}
  public
    constructor Create(const APath: string;
      const ARefuseLinks: Boolean = False; const ACancellable: Boolean = False);
    destructor Destroy; override;
  end;

  TLWPTPublicationGuards = class
  private
    FCoordinator, FOutput: TLWPTPublicationLock;
  public
    constructor Create(const AProjectRoot, ASessionsRoot, AOutput: string);
    destructor Destroy; override;
  end;

  TLWPTSessionOwnerGuard = class
  private
    FPath: string;
    FLocked: Boolean;
    {$IFDEF UNIX}
    FDescriptor: LongInt;
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    FHandle: THandle;
    {$ENDIF}
  public
    constructor Create(const APath: string;
      const ADescription: string = 'build session owner guard');
    destructor Destroy; override;
  end;

function RootedPath(const AProjectRoot, APath: string): string;
begin
  if APath = '' then Exit('');
  if (APath[1] = '/') or (APath[1] = '\')
    or ((Length(APath) >= 2) and (APath[1] in ['a'..'z', 'A'..'Z'])
      and (APath[2] = ':')) then
    Exit(ExpandFileName(APath));
  Result := ExpandFileName(IncludeTrailingPathDelimiter(AProjectRoot) + APath);
end;

function TextHash(const AText: string): string;
var
  Bytes: TBytes;
begin
  SetLength(Bytes, Length(AText));
  if Length(AText) > 0 then
    Move(AText[1], Bytes[0], Length(AText));
  Result := SHA256BytesPrefixed(Bytes);
end;

function ResolveBuildSessionsRoot(const AProjectRoot,
  AManifestSessionsDir, AEnvironmentBase: string): string;
var
  EnvironmentValue: string;
begin
  EnvironmentValue := SysUtils.GetEnvironmentVariable(
    BUILD_SESSION_DIR_ENV);
  if EnvironmentValue <> '' then
    Exit(RootedPath(AEnvironmentBase, EnvironmentValue));
  if AManifestSessionsDir <> '' then
    Exit(RootedPath(AProjectRoot, AManifestSessionsDir));
  Result := RootedPath(AProjectRoot, BUILD_SESSIONS_DIR);
end;

function BuildSessionPathKey(const AValue: string): string;
var
  BaseName, Digest: string;
  i: Integer;
begin
  { Keys sit inside compiler staging paths that must stay within
    COMPILER_PATH_LIMIT, so the readable prefix and the digest are both
    kept short. 12 hex digits (48 bits) still make accidental collisions
    between the handful of keys inside one session implausible. }
  BaseName := SanitisePathSegment(ChangeFileExt(ExtractFileName(AValue), ''));
  if BaseName = '' then BaseName := 'job';
  { Avoid splitting a UTF-8 or native multibyte character in a path
    used by logs and reports. The digest still covers the full name. }
  if Length(BaseName) > 16 then SetLength(BaseName, 16);
  for i := 1 to Length(BaseName) do
    if Ord(BaseName[i]) >= 128 then BaseName[i] := '_';
  Digest := TextHash(AValue);
  Result := BaseName + '-' + Copy(Digest, 8, 12);
end;

{ Drivers that need individual directories and the install planner
  extract -Fu directories from the same list of options. }
procedure AppendUnitDirsFromOptions(const AOptions: TStrings;
  var ADirs: TStringArray);
var
  i, Count: Integer;
  Line: string;
begin
  for i := 0 to AOptions.Count - 1 do
  begin
    Line := Trim(AOptions[i]);
    if Copy(Line, 1, 3) <> '-Fu' then Continue;
    Count := Length(ADirs);
    SetLength(ADirs, Count + 1);
    ADirs[Count] := Copy(Line, 4, MaxInt);
  end;
end;

function AppendUnitDirsFromCfg(const ACfgPath: string;
  var ADirs: TStringArray): string;
var
  Lines: TStringList;
  Content: string;
begin
  { A test can replace the live configuration after a run captured its
    private copy. Never block on a pipe while revalidating unit selection. }
  Result := CaptureInputFile(GetCurrentDir, ACfgPath, Content);
  if Result = 'missing' then Exit;
  Lines := TStringList.Create;
  try
    Lines.Text := Content;
    if not HasConfigurationDirectives(Lines) then
    begin
      InlineSearchOrder(Lines);
      AppendUnitDirsFromOptions(Lines, ADirs);
    end;
  finally
    Lines.Free;
  end;
end;

procedure AppendCompilerSearchDirectories(const AOptions: array of string;
  var ADirectories: TStringArray; var AUnbounded: string);
const
  SEARCH_OPTIONS: array[0..4] of string = ('-Fu', '-Fi', '-Fo', '-Fl', '-I');
  SYSROOT_OPTION = '-XR';
var
  Sysroots: TStringArray;
  Count, i, j: Integer;
  Option: string;
  Unbounded: Boolean;
begin
  SetLength(Sysroots, 0);
  for i := 0 to High(AOptions) do
  begin
    Option := Trim(AOptions[i]);
    if (Length(Option) > Length(SYSROOT_OPTION))
       and (Copy(Option, 1, Length(SYSROOT_OPTION)) = SYSROOT_OPTION) then
    begin
      Count := Length(Sysroots);
      SetLength(Sysroots, Count + 1);
      Unbounded := False;
      Sysroots[Count] := ExpandSearchMacros(
        Copy(Option, Length(SYSROOT_OPTION) + 1, MaxInt), Unbounded);
      if Unbounded and (AUnbounded = '') then
        AUnbounded := 'option "' + Option + '"';
    end;
  end;
  for i := 0 to High(AOptions) do
  begin
    Option := Trim(AOptions[i]);
    for j := 0 to High(SEARCH_OPTIONS) do
      if (Length(Option) > Length(SEARCH_OPTIONS[j]))
         and (Copy(Option, 1, Length(SEARCH_OPTIONS[j]))
           = SEARCH_OPTIONS[j]) then
      begin
        Unbounded := False;
        AppendSearchEntries(ExpandSearchMacros(Copy(Option,
          Length(SEARCH_OPTIONS[j]) + 1, MaxInt), Unbounded),
          SEARCH_OPTIONS[j] = '-Fl', False, Sysroots, ADirectories,
          Unbounded);
        if Unbounded and (AUnbounded = '') then
          AUnbounded := 'option "' + Option + '"';
        Break;
      end;
  end;
end;

procedure AppendCompilerSearchDirectories(const AOptions: array of string;
  var ADirectories: TStringArray);
var
  Unbounded: string;
begin
  Unbounded := '';
  AppendCompilerSearchDirectories(AOptions, ADirectories, Unbounded);
end;

function LongestCompiledBaseNameLength(const ADirectories: TStringArray;
  const AEntrySource: string): Integer;
var
  i, Len: Integer;
  Search: TSearchRec;
  Dir, Ext: string;
begin
  { The compiler writes '<unit>.s' into the staging unit directory for the
    entry program and for every unit it recompiles from the search paths.
    Scanning the search paths for the longest Pascal base name makes the
    path budget below exact instead of guessing an allowance. A long-named
    unit that the entry never uses still counts — refusing such a compile
    is deliberate: any unit on a search path is one uses-clause edit away
    from compiling, and a deterministic setup error beats the truncation
    failure appearing only once that edit lands. }
  Result := Length(ChangeFileExt(ExtractFileName(AEntrySource), ''));
  for i := 0 to High(ADirectories) do
  begin
    if ADirectories[i] = '' then Continue;
    Dir := IncludeTrailingPathDelimiter(ExpandFileName(ADirectories[i]));
    if SysUtils.FindFirst(Dir + '*', faAnyFile, Search) <> 0 then Continue;
    try
      repeat
        if (Search.Attr and faDirectory) <> 0 then Continue;
        Ext := LowerCase(ExtractFileExt(Search.Name));
        if (Ext <> '.pas') and (Ext <> '.pp') and (Ext <> '.p') then Continue;
        Len := Length(ChangeFileExt(Search.Name, ''));
        if Len > Result then Result := Len;
      until SysUtils.FindNext(Search) <> 0;
    finally
      SysUtils.FindClose(Search);
    end;
  end;
end;

procedure EnsureCompilerPathBudget(const AUnitDirectory,
  AExecutableDirectory: string; ALongestBaseNameLength: Integer);
const
  { Longest fixed-name artefact FPC writes beside the executable
    ('symbol_order.fpc'; 'ppaslink.sh' and 'link.res' are shorter). }
  LINK_ARTEFACT_LENGTH = 16;
var
  UnitDirectory, ExecutableDirectory: string;
  WorstLength, LinkLength: Integer;
begin
  UnitDirectory := ExpandFileName(AUnitDirectory);
  ExecutableDirectory := ExpandFileName(AExecutableDirectory);
  WorstLength := Length(UnitDirectory) + 1 + ALongestBaseNameLength
    + Length('.s');
  LinkLength := Length(ExecutableDirectory) + 1 + LINK_ARTEFACT_LENGTH;
  if LinkLength > WorstLength then WorstLength := LinkLength;
  if WorstLength <= COMPILER_PATH_LIMIT then Exit;
  raise ELWPTError.CreateFmt(
    'compiler staging path is too long: files below "%s" would reach %d '
    + 'characters, but FPC''s file API silently truncates paths over %d '
    + 'characters and the compile then fails with a missing .s file; '
    + 'shorten the project path by at least %d characters',
    [UnitDirectory, WorstLength, COMPILER_PATH_LIMIT,
     WorstLength - COMPILER_PATH_LIMIT]);
end;

function SameExpandedPath(const AFirst, ASecond: string): Boolean;
begin
  {$IFDEF MSWINDOWS}
  Result := SameText(AFirst, ASecond);
  {$ELSE}
  Result := AFirst = ASecond;
  {$ENDIF}
end;

function SamePath(const AFirst, ASecond: string): Boolean;
begin
  Result := SameExpandedPath(ExpandFileName(AFirst), ExpandFileName(ASecond));
end;

{ Search paths are rooted once per walk. Expand each candidate only once,
  even when the project declares many separate outputs. }
function RootExclusions(const AProjectRoot: string;
  const AExcludedPaths: TStringArray): TStringArray;
var
  ExclusionIndex: Integer;
begin
  Result := nil;
  SetLength(Result, Length(AExcludedPaths));
  for ExclusionIndex := 0 to High(AExcludedPaths) do
    Result[ExclusionIndex] := RootedPath(AProjectRoot,
      AExcludedPaths[ExclusionIndex]);
end;

function PathIsExcluded(const APath: string;
  const ARootedExclusions: TStringArray): Boolean;
var
  Candidate: string;
  i: Integer;
begin
  if Length(ARootedExclusions) = 0 then Exit(False);
  Candidate := ExpandFileName(APath);
  for i := 0 to High(ARootedExclusions) do
    if (ARootedExclusions[i] <> '')
       and SameExpandedPath(Candidate, ARootedExclusions[i]) then
      Exit(True);
  Result := False;
end;

function FilesystemIdentity(const APath: string): string;
{$IFDEF UNIX}
var
  Info: BaseUnix.Stat;
begin
  if FpStat(APath, Info) <> 0 then Exit('');
  Result := IntToStr(Info.st_dev) + ':' + IntToStr(Info.st_ino);
end;
{$ENDIF}
{$IFDEF MSWINDOWS}
var
  Handle: THandle;
  Info: TByHandleFileInformation;
begin
  Result := '';
  Handle := Windows.CreateFileW(PWideChar(WindowsExtendedPath(APath)), 0,
    Windows.FILE_SHARE_READ or Windows.FILE_SHARE_WRITE
      or Windows.FILE_SHARE_DELETE,
    nil, Windows.OPEN_EXISTING, Windows.FILE_FLAG_BACKUP_SEMANTICS, 0);
  if Handle = THandle(Windows.INVALID_HANDLE_VALUE) then Exit;
  try
    if Windows.GetFileInformationByHandle(Handle, Info) then
      Result := IntToStr(Info.dwVolumeSerialNumber) + ':'
        + IntToStr(Info.nFileIndexHigh) + ':'
        + IntToStr(Info.nFileIndexLow);
  finally
    Windows.CloseHandle(Handle);
  end;
end;
{$ENDIF}

type
  TLWPTInputDigests = class(TFPStringHashTable)
  public
    { The first path that could not be read. }
    Unreadable: string;
    procedure MarkUnreadable(const APath: string);
  end;

  TLWPTUnitInputDigests = class(TLWPTInputDigests)
    Files: TStringList;
    constructor Create;
    destructor Destroy; override;
  end;

procedure TLWPTInputDigests.MarkUnreadable(const APath: string);
begin
  if Unreadable = '' then Unreadable := APath;
end;

constructor TLWPTUnitInputDigests.Create;
begin
  inherited Create;
  Files := TStringList.Create;
  Files.CaseSensitive := True;
end;

destructor TLWPTUnitInputDigests.Destroy;
begin
  Files.Free;
  inherited Destroy;
end;

procedure AddBypass(var ABypass: string; const AReason: string);
const
  MaximumLength = 2048;
  More = '; and more';
begin
  if ABypass = '' then ABypass := AReason
  else if EndsStr(More, ABypass) or (Pos(AReason, ABypass) > 0) then Exit
  else if Length(ABypass) + Length(AReason) > MaximumLength then ABypass := ABypass + More
  else ABypass := ABypass + '; ' + AReason;
end;

{ An unreadable candidate in a broad directory walk may never be
  selected. Record its metadata for publication and snapshots, but
  never use a partial inventory for either cache. Direct inputs
  remain mandatory unless the caller accepts metadata. Both open
  without blocking and hash only a regular file through the descriptor they
  classified, so a FIFO (even one swapped in after a check) never blocks
  them: another kind of file is recorded by its type and mode. ADigests
  reuses a file already hashed in this scan through an overlapping path. }
function InputFileContent(const APath: string; const ASnapshot: Boolean;
  const ADigests: TLWPTInputDigests): string;

  function Metadata: string;
  var
    Info: TSearchRec;
  begin
    if ADigests <> nil then ADigests.MarkUnreadable(APath);
    Result := 'unreadable';
    if SysUtils.FindFirst(APath, faAnyFile or faSymLink, Info) = 0 then
    try
      Result := Result + ':' + IntToStr(Info.Size) + ':'
        + IntToStr(Info.Time) + ':' + IntToStr(Info.Attr);
    finally
      SysUtils.FindClose(Info);
    end;
  end;

var
  Known: THTStringNode;
  {$IFDEF UNIX}
  Descriptor, ErrorNumber: LongInt;
  Status: BaseUnix.Stat;
  Stream: TLWPTProtectedFileStream;
  {$ENDIF}
begin
  if ADigests <> nil then
  begin
    Known := THTStringNode(ADigests.Find(APath));
    if Known <> nil then Exit(Known.Data);
  end;
  {$IFDEF UNIX}
  Descriptor := OpenProtectedDescriptor(APath, O_RDONLY or O_NONBLOCK, 0);
  if Descriptor < 0 then
  begin
    ErrorNumber := FpGetErrNo;
    { The cache records a file removed since it was listed as SHA256File
      does, and fails on any other file it cannot open. }
    if ASnapshot then Result := Metadata
    else if ErrorNumber = ESysENOENT then Result := ''
    else
      raise ELWPTError.Create('cannot read ' + APath + ': '
        + SysErrorMessage(ErrorNumber));
  end
  else if (FpFStat(Descriptor, Status) = 0)
     and not fpS_ISREG(Status.st_mode) then
  begin
    FpClose(Descriptor);
    Result := 'special:' + IntToStr(Status.st_mode);
  end
  else
  begin
    Stream := TLWPTProtectedFileStream.Create(THandle(Descriptor));
    try
      if not ASnapshot then
        Result := SHA256Stream(Stream)
      else
        try
          Result := SHA256Stream(Stream);
        except
          on E: Exception do Result := Metadata;
        end;
    finally
      Stream.Free;
    end;
  end;
  {$ELSE}
  if not ASnapshot then
    Result := SHA256File(APath)
  else
    try
      Result := SHA256File(APath);
    except
      on E: Exception do Result := Metadata;
    end;
  {$ENDIF}
  if ADigests <> nil then ADigests.Add(APath, Result);
  if ADigests is TLWPTUnitInputDigests then
    TLWPTUnitInputDigests(ADigests).Files.Add(ExpandFileName(APath) + #0 + Result);
end;

function SnapshotFileState(const APath: string): string;
begin
  Result := InputFileContent(APath, True, nil);
end;

type
  TLWPTDirectoryScan = (dsNames, dsUnitSources, dsAccessible);

{ With -Fd, FPC can read a known filename even in a directory it
  cannot list. Distinguish an empty directory from a failed scan.
  Default unit paths only need the first source name. Most installed
  directories contain hundreds of PPUs and no source files. }
function ScanInputDirectory(const ADirectory: string; const AMode: TLWPTDirectoryScan;
  const ANames: TStrings; out AUnreadable: Boolean): Boolean;
var
  Error: Integer;
  {$IFDEF UNIX}
  Directory: pDir;
  Entry: pDirent;
  {$ELSE}
  Handle: THandle;
  Data: TWin32FindDataW;
  {$ENDIF}

  function Visit(const AName: string): Boolean;
  begin
    if AMode = dsUnitSources then
      Exit(MatchText(ExtractFileExt(AName), UnitSourceExtensions));
    if (AName <> '.') and (AName <> '..') then ANames.Add(AName);
    Result := False;
  end;

begin
  Result := False;
  AUnreadable := False;
  {$IFDEF UNIX}
  { Only names matter. Avoid a stat per object or a pass per suffix. }
  Directory := FpOpenDir(PChar(ADirectory));
  if Directory = nil then
  begin
    Error := OpenDirectoryError(ADirectory);
    if not (Error in [ESysENOENT, ESysENOTDIR]) then AUnreadable := True;
    Exit;
  end;
  try
    if AMode = dsAccessible then Exit(True);
    repeat
      FpSetErrno(0);
      Entry := FpReadDir(Directory^);
      if Entry = nil then
      begin
        if FpGetErrno <> 0 then AUnreadable := True;
        Break;
      end;
      if Visit(StrPas(PChar(@Entry^.d_name[0]))) then Exit(True);
    until False;
  finally
    FpCloseDir(Directory^);
  end;
  {$ELSE}
  Handle := FindFirstFileW(PWideChar(WindowsExtendedPath(DirectoryPrefix(ADirectory) + '*')), Data);
  if Handle = INVALID_HANDLE_VALUE then
  begin
    Error := GetLastError;
    if (Error <> ERROR_FILE_NOT_FOUND) and (Error <> ERROR_PATH_NOT_FOUND) then
      AUnreadable := True;
    Exit;
  end;
  try
    if AMode = dsAccessible then Exit(True);
    repeat
      if Visit(string(UnicodeString(PWideChar(@Data.cFileName[0])))) then Exit(True);
    until not FindNextFileW(Handle, Data);
    if GetLastError <> ERROR_NO_MORE_FILES then AUnreadable := True;
  finally
    Windows.FindClose(Handle);
  end;
  {$ENDIF}
end;

{ The sorted "<length>:<relative path>=<content>" entries of every file below
  ARoot, joined by LF. The cache hashes this text; an input snapshot keeps it
  so a change can be named by file. }
function InputDirectoryListing(const AProjectRoot, ARoot: string;
  const ARootedExclusions: TStringArray;
  const ADigests: TLWPTInputDigests): string;
var
  Files, VisitedDirectories: TStringList;
  SessionsRoot: string;
  SessionsIdentity: string;

  procedure Collect(const ADir, ARelative: string);
  var
    Entries: TStringList;
    Search: TSearchRec;
    Base, Full, Relative, Identity: string;
    Attr, i: Integer;
    Unreadable: Boolean;
  begin
    if PathContains(SessionsRoot, ADir) then Exit;
    Identity := FilesystemIdentity(ADir);
    if (Identity <> '') and (Identity = SessionsIdentity) then Exit;
    if (Identity <> '') and (VisitedDirectories.IndexOf(Identity) >= 0) then
      Exit;
    if Identity <> '' then VisitedDirectories.Add(Identity);
    Base := IncludeTrailingPathDelimiter(ADir);
    Entries := TStringList.Create;
    Entries.CaseSensitive := True;
    try
      ScanInputDirectory(ADir, dsNames, Entries, Unreadable);
      if Unreadable and (ADigests <> nil) then ADigests.MarkUnreadable(ADir);
      Entries.Sort;
      for i := 0 to Entries.Count - 1 do
      begin
        Full := Base + Entries[i];
        if SysUtils.FindFirst(Full, faAnyFile or faSymLink, Search) <> 0 then
        begin
          if ADigests <> nil then ADigests.MarkUnreadable(Full);
          Continue;
        end;
        try
          Attr := Search.Attr;
        finally
          SysUtils.FindClose(Search);
        end;
        Relative := ARelative + Entries[i];
        if PathIsExcluded(Full, ARootedExclusions) then Continue;
        if (Attr and faSymLink) <> 0 then
        begin
          if DirectoryExists(Full) then
            Collect(Full, Relative + '/')
          else if FileExists(Full) then
            Files.Add(IntToStr(Length(Relative)) + ':' + Relative + '='
              + InputFileContent(Full, True, ADigests));
        end
        else if (Attr and faDirectory) <> 0 then
        begin
          if not PathContains(SessionsRoot, Full) then
            Collect(Full, Relative + '/');
        end
        else
          Files.Add(IntToStr(Length(Relative)) + ':' + Relative + '='
            + InputFileContent(Full, True, ADigests));
      end;
    finally
      Entries.Free;
    end;
  end;

begin
  Files := TStringList.Create;
  VisitedDirectories := TStringList.Create;
  try
    SessionsRoot := RootedPath(AProjectRoot, BUILD_SESSIONS_DIR);
    SessionsIdentity := FilesystemIdentity(SessionsRoot);
    Collect(ARoot, '');
    Files.Sort;
    { Hash inputs never inherit the platform line ending: TStrings.Text joins
      with CRLF on Windows and LF elsewhere. LF keeps LF-platform digests
      byte-identical. }
    Files.LineBreak := #10;
    Result := Files.Text;
  finally
    VisitedDirectories.Free;
    Files.Free;
  end;
end;

{ A path's content as the cache sees it. ASnapshot keeps a directory's full
  listing instead of its hash and records unreadable files by metadata. }
function PathState(const AProjectRoot, APath: string;
  const AExcludedPaths: TStringArray; const ASnapshot: Boolean;
  const ADigests: TLWPTInputDigests): string;
var
  Full, Listing: string;
  RootedExclusions: TStringArray;
begin
  Full := RootedPath(AProjectRoot, APath);
  if Full = '' then Exit('<none>');
  { Explicit files remain inputs even when they are also declared outputs.
    Exclusions apply to broad tree walks so unrelated published artifacts do
    not invalidate another target. }
  if FileExists(Full) then
    Exit('file:' + InputFileContent(Full, ASnapshot, ADigests));
  RootedExclusions := RootExclusions(AProjectRoot, AExcludedPaths);
  if PathIsExcluded(Full, RootedExclusions) then Exit('<excluded>');
  if DirectoryExists(Full) then
  begin
    Listing := InputDirectoryListing(AProjectRoot, Full, RootedExclusions, ADigests);
    if ASnapshot then Exit('tree:' + Listing);
    Exit('tree:' + TextHash(Listing));
  end;
  Result := 'missing';
end;

{ A path's content as the cache hashes it. ADigests reuses a file already
  hashed in the same fingerprint through another path. }
function PathFingerprint(const AProjectRoot, APath: string;
  const AExcludedPaths: TStringArray;
  const ADigests: TLWPTInputDigests): string;
begin
  Result := PathState(AProjectRoot, APath, AExcludedPaths, False, ADigests);
end;

{ The first file whose entry differs between two directory listings, as a
  full path. '' when none can be named, or when only files in AIgnored
  differ. }
function FirstChangedListingEntry(const ADirectory, ABefore, AAfter: string;
  const AIgnored: TStrings; out AOnlyIgnored: Boolean): string;
var
  Before, After: TStringList;

  function EntryPath(const AEntry: string): string;
  var
    Colon: Integer;
  begin
    Colon := Pos(':', AEntry);
    Result := Copy(AEntry, Colon + 1,
      StrToIntDef(Copy(AEntry, 1, Colon - 1), 0));
  end;

  function FirstMissing(const AFrom, AIn: TStringList): string;
  var
    i, Index: Integer;
  begin
    for i := 0 to AFrom.Count - 1 do
      if not AIn.Find(AFrom[i], Index) then
      begin
        Result := IncludeTrailingPathDelimiter(ADirectory) + EntryPath(AFrom[i]);
        if (AIgnored = nil) or (AIgnored.IndexOf(Result) < 0) then Exit;
        AOnlyIgnored := True;
      end;
    Result := '';
  end;

begin
  AOnlyIgnored := False;
  Before := TStringList.Create;
  After := TStringList.Create;
  try
    Before.CaseSensitive := True;
    After.CaseSensitive := True;
    Before.LineBreak := #10;
    After.LineBreak := #10;
    Before.Text := ABefore;
    After.Text := AAfter;
    Before.Sorted := True;
    After.Sorted := True;
    Result := FirstMissing(After, Before);
    if Result = '' then Result := FirstMissing(Before, After);
  finally
    After.Free;
    Before.Free;
  end;
end;

function CaptureInputSnapshot(const AProjectRoot: string;
  const APaths, AExcludedPaths: TStringArray): TLWPTInputSnapshot;
var
  Digests: TLWPTInputDigests;
  Unique: TStringList;
  Full: string;
  i: Integer;
begin
  Digests := TLWPTInputDigests.Create;
  Unique := TStringList.Create;
  try
    {$IFDEF MSWINDOWS}
    Unique.CaseSensitive := False;
    {$ELSE}
    Unique.CaseSensitive := True;
    {$ENDIF}
    Unique.Sorted := True;
    Unique.Duplicates := dupIgnore;
    for i := 0 to High(APaths) do
    begin
      Full := RootedPath(AProjectRoot, APaths[i]);
      if Full <> '' then Unique.Add(ExcludeTrailingPathDelimiter(Full));
    end;
    SetLength(Result.Paths, Unique.Count);
    SetLength(Result.Contents, Unique.Count);
    for i := 0 to Unique.Count - 1 do
    begin
      Result.Paths[i] := Unique[i];
      Result.Contents[i] := PathState(AProjectRoot, Unique[i],
        AExcludedPaths, True, Digests);
    end;
  finally
    Unique.Free;
    Digests.Free;
  end;
end;

function FirstChangedInput(const AProjectRoot: string;
  const ASnapshot: TLWPTInputSnapshot;
  const AExcludedPaths: TStringArray; const AIgnored: TStrings = nil): string;
var
  Current, Entry: string;
  Digests: TLWPTInputDigests;
  OnlyIgnored: Boolean;
  i: Integer;
begin
  Result := '';
  { One digest table per scan: a file reached through two overlapping
    paths is hashed once, and a later scan reads it again. }
  Digests := TLWPTInputDigests.Create;
  try
    for i := 0 to High(ASnapshot.Paths) do
    begin
      Current := PathState(AProjectRoot, ASnapshot.Paths[i], AExcludedPaths,
        True, Digests);
      if Current = ASnapshot.Contents[i] then Continue;
      if (AIgnored <> nil) and (AIgnored.IndexOf(ASnapshot.Paths[i]) >= 0) then Continue;
      Result := ASnapshot.Paths[i];
      if (Copy(Current, 1, 5) = 'tree:')
         and (Copy(ASnapshot.Contents[i], 1, 5) = 'tree:') then
      begin
        Entry := FirstChangedListingEntry(Result, Copy(ASnapshot.Contents[i], 6, MaxInt),
          Copy(Current, 6, MaxInt), AIgnored, OnlyIgnored);
        if (Entry = '') and OnlyIgnored then
        begin
          Result := '';
          Continue;
        end;
        if Entry <> '' then Result := Entry;
      end;
      Exit;
    end;
  finally
    Digests.Free;
  end;
end;

function CaptureInputFile(const AProjectRoot, APath: string;
  out AContent: string): string;
var
  Bytes: TMemoryStream;
  Full: string;
  Stream: TStream;
  {$IFDEF UNIX}
  Descriptor: LongInt;
  Status: BaseUnix.Stat;
  {$ENDIF}
begin
  AContent := '';
  Full := RootedPath(AProjectRoot, APath);
  if (Full = '') or not LongPathFileExists(Full) then Exit('missing');
  {$IFDEF UNIX}
  { Opening a FIFO for reading blocks until a writer appears, so open
    without blocking and read only the regular file that descriptor names. }
  Descriptor := OpenProtectedDescriptor(Full, O_RDONLY or O_NONBLOCK, 0);
  if Descriptor < 0 then
    raise ELWPTError.Create('cannot read ' + APath + ': '
      + SysErrorMessage(FpGetErrNo));
  if (FpFStat(Descriptor, Status) <> 0)
     or not fpS_ISREG(Status.st_mode) then
  begin
    FpClose(Descriptor);
    raise ELWPTError.Create(APath + ' is not a regular file');
  end;
  Stream := TLWPTProtectedFileStream.Create(THandle(Descriptor));
  {$ELSE}
  try
    Stream := OpenProtectedFileStream(Full, fmOpenRead or fmShareDenyNone);
  except
    on E: Exception do
      raise ELWPTError.Create('cannot read ' + APath + ': ' + E.Message);
  end;
  {$ENDIF}
  Bytes := TMemoryStream.Create;
  try
    try
      Bytes.CopyFrom(Stream, 0);
    finally
      Stream.Free;
    end;
    SetString(AContent, PAnsiChar(Bytes.Memory), Bytes.Size);
    { The digest InputFileContent takes of the same bytes. }
    Bytes.Position := 0;
    Result := 'file:' + SHA256Stream(Bytes);
  finally
    Bytes.Free;
  end;
end;

function InputSnapshotState(const AProjectRoot: string;
  const ASnapshot: TLWPTInputSnapshot; const APath: string): string;
var
  Full: string;
  i: Integer;
begin
  Result := '';
  Full := RootedPath(AProjectRoot, APath);
  if Full = '' then Exit;
  Full := ExcludeTrailingPathDelimiter(Full);
  for i := 0 to High(ASnapshot.Paths) do
    {$IFDEF MSWINDOWS}
    if SameText(ASnapshot.Paths[i], Full) then
    {$ELSE}
    if ASnapshot.Paths[i] = Full then
    {$ENDIF}
      Exit(ASnapshot.Contents[i]);
end;

procedure AddField(AFields: TStrings; const AName, AValue: string);
begin
  AFields.Add(AName + '=' + IntToStr(Length(AValue)) + ':' + AValue);
end;

procedure AddPathArray(AFields: TStrings; const AProjectRoot, AName: string;
  const APaths, AExcludedPaths: TStringArray;
  const ADigests: TLWPTInputDigests; const ARecordUnreadable: Boolean = False);
var
  i: Integer;
begin
  AddField(AFields, AName + '.count', IntToStr(Length(APaths)));
  for i := 0 to High(APaths) do
  begin
    AddField(AFields, AName + '.' + IntToStr(i) + '.path', APaths[i]);
    AddField(AFields, AName + '.' + IntToStr(i) + '.content',
      PathState(AProjectRoot, APaths[i], AExcludedPaths, ARecordUnreadable, ADigests));
  end;
end;

function UnverifiedInputFile(const AState: string): Boolean;
const
  Special = 'file:special:';
begin
  Result := StartsStr(Special, AState) or StartsStr(UNREADABLE_INPUT_PREFIX, AState);
end;

function InputStateMatchesCapture(const ARecorded,
  ACaptured: string): Boolean;
begin
  { A read that failed or met a special file named nothing; it holds while
    the file is still no regular file that could be read. }
  if ACaptured = '' then
    Exit((Copy(ARecorded, 1, 5) <> 'file:')
      or UnverifiedInputFile(ARecorded));
  if ACaptured = 'missing' then Exit(Copy(ARecorded, 1, 5) <> 'file:');
  Result := ARecorded = ACaptured;
end;

type
  PLWPTOptionRequest = ^TLWPTBuildRequest;

procedure InspectCompilerArguments(const AProjectRoot: string;
  const AArguments: array of string;
  var AFiles: TLWPTOptionFiles; const ARequest: PLWPTOptionRequest = nil;
  const ADefaults: TStringArray = nil);
var
  ConfigurationDirectories, Options, ReadPaths, ReadContents: TStringArray;
  Parsed: TStringList;
  Depth: Integer;
  ReadingDefaults: Boolean;

  procedure Append(var AList: TStringArray; const AValue: string);
  begin
    SetLength(AList, Length(AList) + 1);
    AList[High(AList)] := AValue;
  end;

  procedure MarkUnbounded(const AReason: string);
  begin
    AddBypass(AFiles.Unbounded, AReason);
  end;

  function ReadIndex(const APath: string): Integer;
  var
    i: Integer;
  begin
    for i := 0 to High(ReadPaths) do
      if SamePath(RootedPath(AProjectRoot, ReadPaths[i]),
           RootedPath(AProjectRoot, APath)) then Exit(i);
    Result := -1;
  end;

  { The #CFGDIR directories in effect, as one key. }
  function LookupContext: string;
  var
    i: Integer;
  begin
    Result := '';
    for i := 0 to High(ConfigurationDirectories) do
      Result := Result + #0 + ConfigurationDirectories[i];
  end;

  { FPC's #CFGDIR: AddPath appends each directory not already listed. }
  procedure AddConfigurationDirectories(const AOperand, ADescription: string);
  var
    Added: TStringArray;
    Known: Boolean;
    Unbounded: Boolean;
    i, j: Integer;
  begin
    SetLength(Added, 0);
    { Follow the current matches for selection, but do not reuse results
      when the order of a directory enumeration can change the winner. }
    Unbounded := (Pos('*', AOperand) > 0) or (Pos('?', AOperand) > 0);
    AppendConfigurationPaths(AProjectRoot, AOperand, Added, Unbounded);
    if Unbounded then MarkUnbounded(ADescription);
    for i := 0 to High(Added) do
    begin
      Known := False;
      for j := 0 to High(ConfigurationDirectories) do
        if SamePath(RootedPath(AProjectRoot, ConfigurationDirectories[j]),
             RootedPath(AProjectRoot, Added[i])) then Known := True;
      if not Known then Append(ConfigurationDirectories, Added[i]);
    end;
  end;

  procedure ReadCandidate(const APath, ADescription: string); forward;

  { FPC's Interpret_file for AName. A relative name opens from the first
    #CFGDIR directory that has it, trying it as written, in lower case and
    in upper case (FileExistsNonCase on a case-sensitive system), and
    otherwise as named. Which #CFGDIR lines applied depends on #IFDEF
    branches this does not evaluate, and what is there may change, so every
    candidate is an input and every one that exists is read: that names
    every directory any of them could. }
  procedure ReadFile(const AName, ADescription: string);
  var
    Candidate: string;
  begin
    if AName = '' then Exit;
    if Pos(UNKNOWN_SEARCH_SEGMENT, AName) > 0 then
    begin
      MarkUnbounded(ADescription);
      Exit;
    end;
    for Candidate in ConfigurationCandidates(ConfigurationDirectories, AName) do
      ReadCandidate(Candidate, ADescription);
  end;

  { Reads APath once and parses it once for each #CFGDIR context it is
    reached in, since FPC parses an included file again each time and a
    later #CFGDIR changes what its own #INCLUDE lines find. }
  procedure ReadCandidate(const APath, ADescription: string);
  var
    Content, Directive, Key, Line, Operand, State: string;
    Lines: TStringList;
    Exhausted: Boolean;
    i, Index: Integer;
  begin
    Append(AFiles.Directories, APath);
    Index := ReadIndex(APath);
    if Index >= 0 then Content := ReadContents[Index]
    else
    begin
      { A file that cannot be read, or is not a regular file, names nothing
        more. Its state, 'missing' included, is held to the snapshot or
        fingerprint, so a file that appears or changes since is seen. }
      try
        State := CaptureInputFile(AProjectRoot, APath, Content);
      except
        on E: ELWPTError do
        begin
          if ReadingDefaults then MarkUnbounded('unreadable FPC configuration ' + APath);
          State := '';
          Content := '';
        end;
      end;
      Append(AFiles.Names, APath);
      Append(AFiles.States, State);
      Append(ReadPaths, APath);
      Append(ReadContents, Content);
      {$IFDEF OBJECTSTORE_TESTING}
      if Assigned(OptionFileReadTestHook) then OptionFileReadTestHook(APath);
      {$ENDIF}
    end;
    if Content = '' then Exit;
    Key := ExcludeTrailingPathDelimiter(RootedPath(AProjectRoot, APath))
      + LookupContext;
    if Parsed.IndexOf(Key) >= 0 then Exit;
    if Depth >= MAXIMUM_OPTION_FILE_DEPTH then
    begin
      MarkUnbounded(ADescription);
      Exit;
    end;
    Parsed.Add(Key);
    Inc(Depth);
    Lines := TStringList.Create;
    try
      Lines.Text := Content;
      for i := 0 to Lines.Count - 1 do
      begin
        Line := WithoutSeparators(Lines[i]);
        if Line = '' then Continue;
        if Line[1] = '-' then
        begin
          { An installed configuration describes the toolchain too. Bind
            its bytes and expansions, without walking every SDK directory
            or injecting machine defaults into project unit selection. }
          if not ReadingDefaults then Append(Options, Line)
          else
          begin
            Exhausted := False;
            Operand := ExpandedOption(ARequest^, Line, Exhausted);
            if Exhausted then
              MarkUnbounded('option "' + Line + '" in default FPC configuration ' + APath);
            Append(AFiles.DefaultOptions, Operand);
          end;
        end
        else if Line[1] = '#' then
        begin
          SplitConfigurationDirective(Line, Directive, Operand);
          Exhausted := False;
          if Assigned(ARequest) and (ARequest^.Target.OS <> '')
            and (ARequest^.Target.Architecture <> '') then
            Operand := ExpandedOption(ARequest^, Operand, Exhausted)
          else Operand := ExpandSearchMacros(Operand, Exhausted);
          if Exhausted then
            MarkUnbounded('directive "' + Line + '" in ' + APath);
          if Directive = 'INCLUDE' then
            ReadFile(Operand, 'directive "' + Line + '" in ' + APath)
          else if Directive = 'CFGDIR' then
            AddConfigurationDirectories(Operand,
              'directive "' + Line + '" in ' + APath);
        end;
        { ";" starts a comment, and FPC refuses a nested "@file". }
      end;
    finally
      Lines.Free;
      Dec(Depth);
    end;
  end;

  { The name that a macOS library records, such as @rpath/libfoo.dylib. The
    linker reads @path as a response file only when that file exists. }
  function IsRecordedName(const AIndex: Integer): Boolean;
  begin
    Result := (AIndex > 0) and (AArguments[AIndex - 1] = '-k-install_name')
      and StartsStr('-k@', AArguments[AIndex])
      and not LongPathFileExists(RootedPath(AProjectRoot, Copy(AArguments[AIndex], 4, MaxInt)));
  end;

var
  i, First: Integer;
  Candidate: string;
begin
  SetLength(ConfigurationDirectories, 0);
  SetLength(Options, 0);
  SetLength(ReadPaths, 0);
  SetLength(ReadContents, 0);
  Depth := 0;
  Parsed := TStringList.Create;
  try
    {$IFDEF MSWINDOWS}
    Parsed.CaseSensitive := False;
    {$ELSE}
    Parsed.CaseSensitive := True;
    {$ENDIF}
    Parsed.Sorted := True;
    ReadingDefaults := True;
    for Candidate in ADefaults do
    begin
      if Candidate = '' then
      begin
        MarkUnbounded('unresolved FPC configuration directory');
        Break;
      end;
      { HOME, PPC_CONFIG_PATH and the current directory can coincide. }
      if ReadIndex(Candidate) >= 0 then Continue;
      First := Length(AFiles.States);
      ReadCandidate(Candidate, 'default FPC configuration');
      if AFiles.States[First] <> 'missing' then
      begin
        AFiles.ProjectDefault := ExtractFilePath(Candidate) = '';
        Break;
      end;
    end;
    { An explicit response can name the same file as the defaults. }
    ReadingDefaults := False;
    Parsed.Clear;
    for i := 0 to High(AArguments) do
      if (Length(AArguments[i]) > 1) and (AArguments[i][1] = '@') then
        ReadFile(Copy(AArguments[i], 2, MaxInt),
          'argument "' + AArguments[i] + '"')
      else if not IsRecordedName(i) then
        Append(Options, AArguments[i]);
  finally
    Parsed.Free;
  end;
  AFiles.Contents := ReadContents;
  AFiles.PotentialOptions := Options;
  AppendCompilerSearchDirectories(Options, AFiles.Directories, AFiles.Unbounded);
end;

procedure AppendCompilerArgumentInputs(const AProjectRoot: string;
  const AArguments: array of string;
  var APaths, AReadFiles, AReadStates: TStringArray;
  var AUnbounded: string);
var
  Files: TLWPTOptionFiles;
begin
  Files := Default(TLWPTOptionFiles);
  Files.Directories := APaths;
  Files.Names := AReadFiles;
  Files.States := AReadStates;
  Files.Unbounded := AUnbounded;
  InspectCompilerArguments(AProjectRoot, AArguments, Files);
  APaths := Files.Directories;
  AReadFiles := Files.Names;
  AReadStates := Files.States;
  AUnbounded := Files.Unbounded;
end;

function CaptureCompilerOptions(const AProjectRoot: string;
  const AArguments: array of string; const ARequest: TLWPTBuildRequest;
  const ADefaults: TStringArray): TLWPTOptionFiles;
begin
  Result := Default(TLWPTOptionFiles);
  InspectCompilerArguments(AProjectRoot, AArguments, Result, @ARequest, ADefaults);
end;

procedure AppendCompilerArgumentInputs(const AProjectRoot: string;
  const AArguments: array of string;
  var APaths, AReadFiles, AReadStates: TStringArray);
var
  Unbounded: string;
begin
  Unbounded := '';
  AppendCompilerArgumentInputs(AProjectRoot, AArguments, APaths, AReadFiles,
    AReadStates, Unbounded);
end;

procedure AppendCompilerArgumentInputs(const AProjectRoot: string;
  const AArguments: array of string; var APaths: TStringArray);
var
  ReadFiles, ReadStates: TStringArray;
begin
  SetLength(ReadFiles, 0);
  SetLength(ReadStates, 0);
  AppendCompilerArgumentInputs(AProjectRoot, AArguments, APaths, ReadFiles,
    ReadStates);
end;

{ What the compile's arguments make the compiler read beyond the request's
  unit and include paths, which the fingerprints hash already: the inputs
  AppendCompilerArgumentInputs finds in the compiler arguments, which carry
  the cfg (expanded or as "@file") and the compiler profile's arguments, and
  in the request's extra arguments ([build] or [test] flags), which a driver
  may pass outside its argument list. Each path appears once, in the order
  the arguments name it. AFiles holds the option files
  read and the states they were read in, and AUnbounded names what may make
  the compiler read beyond these paths ('' when nothing does). }
function CompilerArgumentInputs(const AProjectRoot: string;
  const ARequest: TLWPTBuildPublicationRequest;
  out AFiles: TLWPTOptionFiles;
  out AUnbounded: string): TStringArray;
var
  Arguments: TStringArray;
  Known: TStringList;
  i: Integer;

  function Remember(const APath: string): Boolean;
  var
    Key: string;
  begin
    Key := ExcludeTrailingPathDelimiter(RootedPath(AProjectRoot, APath));
    Result := (Key <> '') and (Known.IndexOf(Key) < 0);
    if Result then Known.Add(Key);
  end;

begin
  SetLength(Result, 0);
  SetLength(Arguments, 0);
  for i := 0 to High(ARequest.CompilerArguments) do
  begin
    SetLength(Arguments, Length(Arguments) + 1);
    Arguments[High(Arguments)] := ARequest.CompilerArguments[i];
  end;
  for i := 0 to High(ARequest.BuildRequest.Inputs.ExtraArguments) do
  begin
    SetLength(Arguments, Length(Arguments) + 1);
    Arguments[High(Arguments)] :=
      ARequest.BuildRequest.Inputs.ExtraArguments[i];
  end;
  AFiles := CaptureCompilerOptions(AProjectRoot, Arguments, ARequest.BuildRequest,
    DefaultFPCConfigurations(ARequest.BuildRequest, ARequest.CompilerExecutable, Arguments));
  AUnbounded := AFiles.Unbounded;
  Known := TStringList.Create;
  try
    {$IFDEF MSWINDOWS}
    Known.CaseSensitive := False;
    {$ELSE}
    Known.CaseSensitive := True;
    {$ENDIF}
    Known.Sorted := True;
    for i := 0 to High(ARequest.BuildRequest.Inputs.UnitPaths) do
      Remember(ARequest.BuildRequest.Inputs.UnitPaths[i]);
    for i := 0 to High(ARequest.BuildRequest.Inputs.IncludePaths) do
      Remember(ARequest.BuildRequest.Inputs.IncludePaths[i]);
    for i := 0 to High(AFiles.Directories) do
      if Remember(AFiles.Directories[i]) then
      begin
        SetLength(Result, Length(Result) + 1);
        Result[High(Result)] := AFiles.Directories[i];
      end;
  finally
    Known.Free;
  end;
end;

{ The option files that CompilerArgumentInputs derived search inputs from
  must match both the hash in the fingerprint and a fresh read. A root
  scan can already have memoized an option file before parsing its paths.
  For an unreadable candidate in a possibly inactive branch, reuse is
  disabled. Record its metadata for publication and let FPC decide
  whether it needs the file. }
procedure RequireOptionFilesUnchanged(const AProjectRoot: string;
  const AReadFiles, AReadStates: TStringArray;
  const ADigests: TLWPTInputDigests; var ABypass: string);
var
  i: Integer;
  Recorded: string;
begin
  for i := 0 to High(AReadFiles) do
  begin
    Recorded := PathState(AProjectRoot, AReadFiles[i], nil, AReadStates[i] = '', ADigests);
    if StartsStr(UNREADABLE_INPUT_PREFIX, Recorded) then
      AddBypass(ABypass, 'unreadable compiler option file ' + AReadFiles[i]);
    if not InputStateMatchesCapture(Recorded, AReadStates[i])
       or not InputStateMatchesCapture(PathState(AProjectRoot,
         AReadFiles[i], nil, AReadStates[i] = '', nil), AReadStates[i]) then
      raise ELWPTError.Create('compiler option file ' + AReadFiles[i]
        + ' changed while it was fingerprinted');
  end;
end;

procedure AddStringArray(AFields: TStrings; const AName: string;
  const AValues: TStringArray);
var
  i: Integer;
begin
  AddField(AFields, AName + '.count', IntToStr(Length(AValues)));
  for i := 0 to High(AValues) do
    AddField(AFields, AName + '.' + IntToStr(i), AValues[i]);
end;

function ProjectRootCompilerInputs(const AProjectRoot: string;
  const AExcludedPaths: TStringArray): TStringArray;
var
  Entries: TStringList;
  RootedExclusions: TStringArray;
  FileIndex: Integer;
  {$IFDEF UNIX}
  Directory: pDir;
  Entry: pDirent;
  Info: BaseUnix.Stat;
  {$ELSE}
  Handle: THandle;
  Data: TWin32FindDataW;
  {$ENDIF}
  Error: Integer;

  procedure Refuse(const AError: Integer);
  begin
    raise ELWPTError.CreateFmt('cannot finish listing compiler inputs in "%s": %s',
      [AProjectRoot, SysErrorMessage(AError)]);
  end;

  procedure Add(const AName: string);
  var FullPath: string;
  begin
    if (AName = '.') or (AName = '..') or (AName = '.git') then Exit;
    FullPath := IncludeTrailingPathDelimiter(AProjectRoot) + AName;
    if PathIsExcluded(FullPath, RootedExclusions) then Exit;
    {$IFDEF UNIX}
    if FpStat(PChar(FullPath), Info) <> 0 then
    begin
      Error := FpGetErrno;
      if Error = ESysENOENT then Exit;
      Refuse(Error);
    end;
    if fpS_ISDIR(Info.st_mode) then Exit;
    {$ENDIF}
    Entries.Add(AName);
  end;

begin
  Result := nil;
  RootedExclusions := RootExclusions(AProjectRoot, AExcludedPaths);
  Entries := TStringList.Create;
  Entries.CaseSensitive := True;
  try
    { A partial enumeration cannot prove that a new file did not shadow
      an older include. Distinguish end-of-directory from read errors. }
    {$IFDEF UNIX}
    Directory := FpOpenDir(PChar(AProjectRoot));
    if Directory = nil then Refuse(OpenDirectoryError(AProjectRoot));
    try
      repeat
        FpSetErrno(0);
        Entry := FpReadDir(Directory^);
        if Entry = nil then
        begin
          Error := FpGetErrno;
          if Error <> 0 then Refuse(Error);
          Break;
        end;
        Add(StrPas(PChar(@Entry^.d_name[0])));
      until False;
    finally
      FpCloseDir(Directory^);
    end;
    {$ELSE}
    Handle := FindFirstFileW(PWideChar(UnicodeString(
      IncludeTrailingPathDelimiter(AProjectRoot) + '*')), Data);
    if Handle = INVALID_HANDLE_VALUE then
    begin
      Error := GetLastError;
      if Error = ERROR_FILE_NOT_FOUND then Exit;
      Refuse(Error);
    end;
    try
      repeat
        if (Data.dwFileAttributes and FILE_ATTRIBUTE_DIRECTORY) = 0 then
          Add(string(UnicodeString(PWideChar(@Data.cFileName[0]))));
        if not FindNextFileW(Handle, Data) then
        begin
          Error := GetLastError;
          if Error <> ERROR_NO_MORE_FILES then Refuse(Error);
          Break;
        end;
      until False;
    finally
      Windows.FindClose(Handle);
    end;
    {$ENDIF}
    Entries.Sort;
    SetLength(Result, Entries.Count);
    for FileIndex := 0 to Entries.Count - 1 do
      Result[FileIndex] := Entries[FileIndex];
  finally
    Entries.Free;
  end;
end;

function NeutralBuildCacheRequest(const ARequest: TLWPTBuildRequest;
  const APublicOutput: string): TLWPTBuildRequest;
const
  NEUTRAL_SESSION_ROOT = '<build-session>';
begin
  Result := ARequest;
  Result.Outputs.Artifact := APublicOutput;
  Result.Outputs.ExecutableDirectory := NEUTRAL_SESSION_ROOT + '/bin';
  Result.Outputs.UnitDirectory := NEUTRAL_SESSION_ROOT + '/units';
  Result.Outputs.ObjectDirectory := NEUTRAL_SESSION_ROOT + '/units';
  Result.Outputs.ResourceDirectory := NEUTRAL_SESSION_ROOT + '/resources';
end;

const
  { The longest matching ending comes first. }
  LibraryEndings: array[0..6] of string = ('.dll.a', '.a', '.so', '.dylib', '.tbd', '.dll', '.lib');
  SharedLibraryEndings: array[0..2] of string = ('.so', '.dylib', '.dll');

{ Only the linker reads these. Every compile links again, so they affect
  no unit but the one that names a resource or an object. }
function IsLinkerFile(const AName: string): Boolean;
var
  Ending: string;
begin
  for Ending in LibraryEndings do
    if EndsText(Ending, AName) then Exit(True);
  if MatchText(ExtractFileExt(AName), ['.res', '.o', '.obj']) then Exit(True);
  Result := Pos(SharedLibraryEndings[0] + '.', ExtractFileName(AName)) > 0;
end;

{ Only compiler-owned outputs and the final program operand differ
  between test programs with the same options. Retain the working root
  because PPUs contain concrete source names. Every non-source byte,
  dependency, path and effective option belongs to the stable group. }
procedure DescribeUnitInputs(const ARoot, AOperation, AModules, ASubstitutions: string;
  const ARequest: TLWPTBuildPublicationRequest; const AOptions: TLWPTOptionFiles;
  const AView: TLWPTUnitView; const ASearchInputs: TStringArray;
  const ADigests: TLWPTUnitInputDigests; var AUnits: TLWPTUnitInputs);
var
  Fields, Sources: TStringList;
  Neutral: TLWPTBuildRequest;
  Name, Item: string;
  IsSource: Boolean;
  I, Sep: Integer;
  Configuration: TLWPTConfiguration;

  function Incompatible(const AOption: string): Boolean;
  begin
    Result := (AOption = '-B') or (AOption = '-B+')
      or (Copy(AOption, 1, 3) = '-Ur') or (Copy(AOption, 1, 2) = '-v');
    if Result then AUnits.Bypass := 'option ' + AOption;
  end;

begin
  if ARequest.UnitViewKey <> '' then AUnits.Bypass := 'platform unit variants'
  else if AView.Search.DynamicUnit <> '' then
    AUnits.Bypass := 'dynamic unit search path ' + AView.Search.DynamicUnit
  else if AView.Search.DynamicInclude <> '' then
    AUnits.Bypass := 'dynamic include search path ' + AView.Search.DynamicInclude
  else if AView.Search.DynamicLink then AUnits.Bypass := 'dynamic link search path'
  else if AView.Search.Unreadable <> '' then
    AUnits.Bypass := 'unreadable search path ' + AView.Search.Unreadable;
  if AUnits.Bypass <> '' then Exit;
  AUnits.Bypass := 'compiler arguments without a separate program';
  if Length(ARequest.CompilerArguments) < 2 then Exit;
  Neutral := NeutralBuildCacheRequest(ARequest.BuildRequest, '<unit-cache>');
  if Length(Neutral.Inputs.Sources) <> 1 then Exit;
  if ARequest.CompilerArguments[High(ARequest.CompilerArguments)] <> Neutral.Inputs.EntryPoint then Exit;
  AUnits.Bypass := '';
  { A wrapper can inspect the program operand and silently select different
    defines for siblings. Its profile can state that it does not. }
  if (AOperation = BUILD_CACHE_OPERATION_TEST_PROGRAM)
    and (ARequest.ProgramIndependent or not ARequest.ConfiguredCompiler) then
  begin
    Neutral.Inputs.EntryPoint := '<test-program>';
    Neutral.Inputs.Sources := nil;
    SetLength(Neutral.Inputs.Sources, 1);
    Neutral.Inputs.Sources[0] := Neutral.Inputs.EntryPoint;
  end;
  Fields := TStringList.Create;
  Sources := TStringList.Create;
  try
    AddField(Fields, 'schema', 'private-fpc-units-v5');
    AddField(Fields, 'traced', BoolToStr(AUnits.Traced, True));
    AddField(Fields, 'substitutions', ASubstitutions);
    AddField(Fields, 'operation', AOperation);
    AddField(Fields, 'root', ExpandFileName(ARoot));
    { FPC searches beside the main program first, even without -Fu. }
    AddField(Fields, 'program-directory', ExtractFileDir(ExpandFileName(
      ARequest.BuildRequest.Inputs.EntryPoint)));
    AddField(Fields, 'compiler', ARequest.CompilerExecutable);
    AddField(Fields, 'compiler-build', Neutral.Compiler.BuildIdentity);
    AddField(Fields, 'request', SerializeBuildRequest(Neutral));
    AddField(Fields, 'modules', AModules);
    AddStringArray(Fields, 'environment', ARequest.Environment);
    AddStringArray(Fields, 'hook', ARequest.HookDefinition);
    AddStringArray(Fields, 'options', AOptions.States);
    AddStringArray(Fields, 'default-options', AOptions.DefaultOptions);
    { Keep the effective order, including paths that resolve to directories
      already present in the source inventory. A wrapper can read arbitrary
      declared bytes, including Pascal files that select compiler flags. }
    AddStringArray(Fields, 'option-names', AOptions.Names);
    AddStringArray(Fields, 'search', ASearchInputs);
    AddStringArray(Fields, 'expanded-search', AView.Search.ExpandedSearch);
    AddStringArray(Fields, 'units', AView.Paths);
    AddStringArray(Fields, 'includes', AView.Search.IncludePaths);
    AddStringArray(Fields, 'libraries', AView.Search.LinkPaths);
    AddStringArray(Fields, 'wildcards', AView.Search.WildcardRoots);
    AddPathArray(Fields, ARoot, 'compiler-command-inputs', ARequest.CompilerCommandInputs,
      ARequest.ExcludedPaths, ADigests);
    AddPathArray(Fields, ARoot, 'resources', ARequest.BuildRequest.Inputs.Resources,
      ARequest.ExcludedPaths, ADigests);
    if ARequest.ConfiguredCompiler or (AView.Search.Uncertain <> '') then
      for Item in AOptions.PotentialOptions do
        if Incompatible(Item) then Exit;
    for Configuration in AView.Search.Configurations do
      for Item in Configuration.Lines do
      begin
        if Incompatible(Item) then Exit;
        AddField(Fields, 'configuration', Item);
      end;
    for I := 0 to High(ARequest.CompilerArguments) - 2 do
    begin
      Item := ARequest.CompilerArguments[I];
      if Incompatible(Item) then Exit;
      AddField(Fields, 'arg', Item);
    end;
    ADigests.Files.Sort;
    for Item in ADigests.Files do
    begin
      Sep := Pos(#0, Item);
      Name := Copy(Item, 1, Sep - 1);
      IsSource := MatchText(ExtractFileExt(Name), UnitSourceExtensions);
      { Each unit keeps its own includes. FPC reads no other file. }
      if AUnits.Traced and not IsSource then Continue;
      if (Sep = 0) or (Length(Item) - Sep <> UnitSourceDigestLength) then
      begin
        AUnits.Bypass := 'unverified compiler input ' + ProjectRelativePath(ARoot, Copy(Item, 1, Pos(#0, Item + #0) - 1));
        Exit;
      end;
      { A configured command can read any of its inputs. }
      if IsLinkerFile(Name) and not ARequest.ConfiguredCompiler then Continue;
      if not IsSource then
      begin
        AddField(Fields, 'input', Item);
        Continue;
      end;
      { The trace says which file supplies each unit. }
      if not AUnits.Traced then AddField(Fields, 'source', Name);
      Sources.Add(Copy(Item, Sep + 1, UnitSourceDigestLength) + Name);
    end;
    if Sources.Count = 0 then
    begin
      AUnits.Bypass := 'no source files in the search path';
      Exit;
    end;
    SetLength(AUnits.Sources, Sources.Count);
    for I := 0 to Sources.Count - 1 do AUnits.Sources[I] := Sources[I];
    AUnits.Context := TextHash(Fields.Text);
  finally
    Sources.Free;
    Fields.Free;
  end;
end;

{ FPC resolves resources relative to the owning module, even when the
  directive lives in a shared include. Objects can also come from the
  working directory or a unit or object search path. Hash every existing
  candidate, so a new shadowing file changes the next capture as well. }
procedure CaptureLinkedFiles(const AFields: TStrings; const ARoot: string;
  const AOptions: TLWPTOptionFiles; const AGraph: TLWPTDependencyGraph; const ADigests: TLWPTInputDigests;
  var ABypass: string);
var
  Directories: TStringList;
  Sysroots: TStringArray;
  Path, Name: string;
  Found: Boolean;
  Digests: TLWPTInputDigests;

  procedure Capture(const AFile: string);
  var
    Digest: string;
  begin
    if not LongPathFileExists(AFile) then Exit;
    try
      Digest := InputFileContent(AFile, False, Digests);
    except
      { The compile may not need this candidate. }
      on ELWPTError do Digest := '';
    end;
    if Length(Digest) <> UnitSourceDigestLength then
      AddBypass(ABypass, UnverifiedLinkReason + ' ' + ProjectRelativePath(ARoot, AFile));
    AddField(AFields, 'linked-candidate', ProjectRelativePath(ARoot, AFile));
    AddField(AFields, 'linked-content', Digest);
    Found := True;
  end;

  procedure CaptureCandidates(const AName: string);
  var
    Directory, Spelling: string;
  begin
    Found := False;
    for Spelling in IncludeSpellings(NativePath(StringReplace(AName, '\', '/', [rfReplaceAll]))) do
      if (Spelling[1] = PathDelim) or (ExtractFileDrive(Spelling) <> '') then Capture(Spelling)
      else
        for Directory in Directories do
          Capture(ResolveStoragePath(Directory, Spelling));
  end;

  { These replace or extend the search that CaptureLibraries models. }
  procedure CheckLinkerOption(const AOption: string);
  begin
    {$IFDEF DARWIN}
    { This is usual on macOS, where the SDK has the system's libraries. FPC
      passes it on as -syslibroot, and the linker then looks below it for
      each absolute directory first. }
    if StartsStr('-XR/', AOption) and (Pos('$', AOption) = 0) then
    begin
      SetLength(Sysroots, Length(Sysroots) + 1);
      Sysroots[High(Sysroots)] := ExcludeTrailingPathDelimiter(Copy(AOption, 4, MaxInt));
      Exit;
    end;
    {$ENDIF}
    if StartsStr('-XLA', AOption) or StartsStr('-XR', AOption) or (StartsStr('-k', AOption) and ((Pos('-L', AOption) > 0)
      or (Pos('-T', AOption) > 0) or (Pos('@', AOption) > 0) or (Pos('--library-path', AOption) > 0)
      or (Pos('--script', AOption) > 0) or (Pos('--sysroot', AOption) > 0))) then
      AddBypass(ABypass, 'unverified linker option ' + AOption);
  end;

  { FPC removes a leading "lib", in this spelling only, and the linker
    adds it again. }
  procedure CaptureNames(const AFolder, ABase: string);
  const
    Prefix = 'lib';
  var
    Ending: string;
  begin
    if ABase = '' then Exit;
    for Ending in LibraryEndings do
    begin
      CaptureCandidates(AFolder + ABase + Ending);
      CaptureCandidates(AFolder + Prefix + ABase + Ending);
      if StartsStr(Prefix, ABase) and (Length(ABase) > Length(Prefix)) then
        CaptureCandidates(AFolder + Copy(ABase, Length(Prefix) + 1, MaxInt) + Ending);
    end;
  end;

  { The contents of every -Fl directory are already in the key. FPC and
    the linker also look in the working directory, in directories that
    only the default configuration names and in those of the system. A
    file there that could supply the library changes the key. Without
    one it comes from the compiler's or the linker's own directory and
    belongs to the toolchain, as the units themselves do. }
  procedure CaptureLibraries;
  var
    Defaults: TStringArray;
    Option, Folder, Base, Bare, Ending, Sysroot: string;
    Cut: Integer;
  begin
    Sysroots := nil;
    for Option in AOptions.PotentialOptions do CheckLinkerOption(Option);
    for Option in AOptions.DefaultOptions do CheckLinkerOption(Option);
    if not DefaultLibraryPaths(AOptions.DefaultOptions, Defaults, Option) then
      AddBypass(ABypass, 'unresolved default library search path ' + Option);
    Digests := nil;
    Directories.Clear;
    Directories.Add(ARoot);
    for Path in Defaults do Directories.Add(Path);
    for Path in SystemLibraryPaths do Directories.Add(Path);
    for Sysroot in Sysroots do
    begin
      for Path in SystemLibraryPaths(Sysroot) do Directories.Add(Path);
      for Path in Defaults do Directories.Add(Sysroot + Path);
      for Path in AGraph.Inputs.View.Search.LinkPaths do Directories.Add(Sysroot + RootedPath(ARoot, Path));
    end;
    for Name in AGraph.LinkedLibraries do
    begin
      AddField(AFields, 'linked-library', Name);
      Base := NativePath(StringReplace(Name, '\', '/', [rfReplaceAll]));
      Folder := ExtractFilePath(Base);
      Base := ExtractFileName(Base);
      { A path can leave an -Fl directory. }
      if Folder <> '' then
        for Path in AGraph.Inputs.View.Search.LinkPaths do Directories.Add(RootedPath(ARoot, Path));
      CaptureCandidates(Name);
      Bare := Base;
      for Ending in LibraryEndings do
        if EndsText(Ending, Bare) then
        begin
          SetLength(Bare, Length(Bare) - Length(Ending));
          Break;
        end;
      if Bare <> Base then CaptureNames(Folder, Bare);
      { An ending of another target stays in the name: -lfoo.dylib. }
      CaptureNames(Folder, Base);
      { -lsub/foo is libsub/foo.so in one of the directories. }
      if Folder <> '' then CaptureNames('', Folder + Bare);
      { FPC passes a versioned name such as m.so.6 on as -lm. }
      for Ending in SharedLibraryEndings do
      begin
        Cut := Pos(Ending, Base);
        if (Cut > 0) and (Cut + Length(Ending) <= Length(Base)) then
          CaptureNames(Folder, Copy(Base, 1, Cut - 1));
      end;
    end;
  end;

begin
  if (Length(AGraph.LinkedResources) = 0) and (Length(AGraph.LinkedObjects) = 0)
    and (Length(AGraph.LinkedLibraries) = 0) then Exit;
  Digests := ADigests;
  Directories := TStringList.Create;
  try
    Directories.CaseSensitive := True;
    Directories.Sorted := True;
    Directories.Duplicates := dupIgnore;
    for Path in AGraph.Files do
      Directories.Add(ExtractFileDir(RootedPath(ARoot, Path)));
    { FPC requires each active resource beside its owning module or at its
      absolute path. With no candidate it cannot have compiled that branch.
      Keep the name in the key and capture the file as soon as it appears. }
    for Name in AGraph.LinkedResources do
    begin
      AddField(AFields, 'linked-resource', Name);
      if Name[1] = '*' then
      begin
        for Path in AGraph.Files do
          CaptureCandidates(ChangeFileExt(RootedPath(ARoot, Path), ExtractFileExt(Name)));
      end
      else
      begin
        CaptureCandidates(Name);
        CaptureCandidates(ExtractFileName(NativePath(Name)));
      end;
    end;
    if Length(AGraph.LinkedObjects) > 0 then
    begin
      Directories.Add(ARoot);
      for Path in AGraph.Inputs.View.Paths do Directories.Add(RootedPath(ARoot, Path));
      for Path in AGraph.Inputs.View.Search.LinkPaths do Directories.Add(RootedPath(ARoot, Path));
    end;
    for Name in AGraph.LinkedObjects do
    begin
      AddField(AFields, 'linked-file', Name);
      CaptureCandidates(Name);
      if not Found then AddBypass(ABypass, 'unresolved linker input ' + Name);
    end;
    if Length(AGraph.LinkedLibraries) > 0 then CaptureLibraries;
  finally
    Directories.Free;
  end;
end;

{ FPC looks for a resource beside the main source of the module, also
  when an include names it. It keeps only the bare name for the linker,
  which looks there again and only then for the copy beside the unit. }
function DescribeLinks(const ARoot: string; const AGraph: TLWPTDependencyGraph;
  const ATraced: Boolean; const ADigests: TLWPTInputDigests): TLWPTUnitLinksArray;
var
  Module: TLWPTDependencyModule;
  Links: ^TLWPTUnitLinks;
  Name: string;
  I: Integer;

  procedure AddResource(const AName: string);
  var
    Spelling, Path: string;
    I: Integer;
  begin
    for Spelling in IncludeSpellings(AName) do
    begin
      Path := ResolveStoragePath(ExtractFileDir(Links^.Source), Spelling);
      I := Length(Links^.Resources);
      SetLength(Links^.Resources, I + 1);
      Links^.Resources[I].Path := Path;
      if not LongPathFileExists(Path) then Continue;
      Links^.Resources[I].State := InputFileContent(Path, False, ADigests);
      Break;
    end;
  end;

begin
  Result := nil;
  for Module in AGraph.Modules do
  begin
    if not ATraced and (Length(Module.LinkedObjects) = 0)
      and (Length(Module.LinkedResources) = 0) then Continue;
    SetLength(Result, Length(Result) + 1);
    Links := @Result[High(Result)];
    Links^.Source := RootedPath(ARoot, Module.Path);
    if ATraced then
    begin
      SetLength(Links^.Includes, Length(Module.Includes));
      for I := 0 to High(Links^.Includes) do
      begin
        Links^.Includes[I].Path := RootedPath(ARoot, Module.Includes[I]);
        Links^.Includes[I].State := InputFileContent(Links^.Includes[I].Path, False, ADigests);
      end;
    end;
    Links^.Objects := Length(Module.LinkedObjects) > 0;
    for Name in Module.LinkedResources do
    begin
      AddResource(EffectiveIncludeName(Module.Path, Name));
      if ExtractFileName(NativePath(Name)) <> Name then AddResource(ExtractFileName(NativePath(Name)));
    end;
  end;
end;

{ FPC handles built-ins before consulting the environment. The trace
  already reported a clock or an invalid name with its location. Only
  the digest of the named inputs leaves this capture. }
function SourceSubstitutions(const ARoot: string; const ANames: TStringArray): string;
var
  Bindings: TStringList;
  Name: string;
begin
  Result := '';
  if Length(ANames) = 0 then Exit;
  Bindings := TStringList.Create;
  try
    for Name in ANames do
    begin
      { Already bound by the compiler, target and source identities. }
      if MatchStr(Name, ['FPCVERSION', 'FPCDATE', 'FPCTARGET', 'FPCTARGETCPU',
        'FPCTARGETOS', 'LINE', 'LINENUM', 'CURRENTROUTINE'])
        or ClockSubstitution(Name) then Continue;
      { The same checkout at a new root can embed a different source path. }
      if Name = 'FILE' then AddField(Bindings, Name, ExpandFileName(ARoot))
      else if IsValidIdent(Name) then
        AddField(Bindings, Name, TextHash(SysUtils.GetEnvironmentVariable(Name)));
    end;
    Result := TextHash(Bindings.Text);
  finally
    Bindings.Free;
  end;
end;

{ Every name that FPC can look for because of a source, without its
  directory. FPC imports the listed units by itself. ShadowsCompiledUnit
  covers what precompiled units import. }
procedure AddReferencedNames(const AGraph: TLWPTDependencyGraph; const ANames: TStrings);
const
  CompilerUnits: array[0..25] of string = ('system', 'sysinit', 'sysinitpas', 'variants',
    'heaptrc', 'cmem', 'lineinfo', 'lnfogdb', 'lnfodwrf', 'softfpu', 'fpextres', 'fpintres',
    'objpas', 'macpas', 'iso7185', 'extpas', 'blockrtl', 'uuchar', 'uachar', 'objc', 'objcbase',
    'profile', 'fpcylix', 'dynlibs', 'cvt_jmp', 'cvt_rjmp');
var
  Edge: TLWPTDependencyEdge;
  Name: string;

  procedure AddUnit(const AName: string);
  var
    Ext: string;
  begin
    for Ext in UnitSourceExtensions do ANames.Add(AName + Ext);
    ANames.Add(AName + CompiledUnitExtension);
  end;

  procedure AddFiles(const APaths: TStringArray);
  var
    Path, Spelling: string;
  begin
    for Path in APaths do
      for Spelling in IncludeSpellings(NativePath(StringReplace(Path, '\', '/', [rfReplaceAll]))) do
        ANames.Add(ExtractFileName(Spelling));
  end;

begin
  for Name in CompilerUnits do AddUnit(Name);
  for Edge in AGraph.Edges do
    if Edge.Reference.Kind = rkInclude then
    begin
      for Name in IncludeNames(EffectiveIncludeName(Edge.Source, Edge.Reference.Name)) do
        ANames.Add(ExtractFileName(Name));
    end
    else
    begin
      AddUnit(Edge.Reference.Name);
      if Edge.Reference.ExplicitPath <> '' then
        AddUnit(ChangeFileExt(ExtractFileName(NativePath(Edge.Reference.ExplicitPath)), ''));
    end;
  { A linked file can have any ending. }
  AddFiles(AGraph.LinkedObjects);
  AddFiles(AGraph.LinkedResources);
  AddFiles(AGraph.LinkedLibraries);
end;

{ An explicit path can step outside every search directory, so its
  content must guard complete results as well as unit restoration. Keep
  unsuccessful candidates too, in case one later shadows the winner. }
procedure CaptureExplicitInputs(const AFields: TStrings; const ARoot: string;
  const AView: TLWPTUnitView; const AOptions: TLWPTOptionFiles; const ADigests: TLWPTInputDigests;
  const ANames: TStrings; out AUnits: TLWPTUnitInputs; out ASubstitutions: string;
  var ABypass: string);
var
  Index: TLWPTDependencyIndex;
  Inputs: TLWPTDependencyInputs;
  Graph: TLWPTDependencyGraph;
  Edge: TLWPTDependencyEdge;
  Units, Includes, SourceScopes: TStringArray;
  I, SourceMacroCount: Integer;
  Location, Option, Problem: string;

  procedure MarkExplicit(const AReason: string);
  begin
    if AUnits.ExplicitInput = '' then AUnits.ExplicitInput := AReason;
  end;

  procedure AddDirectories(const ASource: TStringArray; const AMode: TLWPTDirectoryScan;
    out APaths: TStringArray);
  var
    Directory: string;
    Unreadable: Boolean;
  begin
    APaths := nil;
    for Directory in ASource do
    begin
      if ScanInputDirectory(Directory, AMode, nil, Unreadable) then
      begin
        SetLength(APaths, Length(APaths) + 1);
        APaths[High(APaths)] := Directory;
      end;
      if Unreadable then ADigests.MarkUnreadable(Directory);
    end;
  end;

begin
  AUnits := Default(TLWPTUnitInputs);
  Inputs := Default(TLWPTDependencyInputs);
  Inputs.EntryPath := RootedPath(ARoot, AView.Request.Inputs.EntryPoint);
  Inputs.View := AView;
  if not DefaultSourcePaths(AOptions.DefaultOptions, Units, Includes, Option) then
    AddBypass(ABypass, 'unresolved default compiler search path ' + Option);
  AUnits.UnitDirectories := Copy(Units, 0, Length(Units));
  for Option in AView.Paths do
  begin
    SetLength(AUnits.UnitDirectories, Length(AUnits.UnitDirectories) + 1);
    AUnits.UnitDirectories[High(AUnits.UnitDirectories)] := RootedPath(ARoot, Option);
  end;
  Inputs.ForFingerprint := True;
  AddDirectories(Units, dsUnitSources, Inputs.DefaultUnits);
  AddDirectories(Includes, dsAccessible, Inputs.DefaultIncludes);
  Inputs.Uncertain := AView.Search.Unsupported;
  Index := TLWPTDependencyIndex.Create(AView.Request.Inputs.Defines);
  try
    Graph := Index.Trace(Inputs);
    if not Graph.Aliases
      and (AView.Search.Unsupported = '') and (AView.Search.Uncertain = '') then
      AUnits.RequiredPaths := Graph.Files;
    { A possible macro expansion affects freshness. Only the original
      dependencies count towards a producer's scheduling coverage. }
    SourceMacroCount := Length(Graph.UnitMacros);
    Inputs.UnitMacros := Graph.UnitMacros;
    if not CollectCompilerImports(AOptions, Inputs.UnitMacros, Inputs.UnitScopes, Inputs.AutoUnits,
      Option) then AddBypass(ABypass, 'unverified compiler import ' + Option);
    SourceScopes := Graph.UnitScopes;
    I := Length(Inputs.UnitScopes);
    SetLength(Inputs.UnitScopes, I + Length(SourceScopes));
    for Option in SourceScopes do
    begin
      Inputs.UnitScopes[I] := Option;
      Inc(I);
    end;
    if (Length(Inputs.UnitMacros) > 0) or (Length(Inputs.UnitScopes) > 0)
      or (Length(Inputs.AutoUnits) > 0) then
    begin
      Graph := Index.Trace(Inputs);
      { A newly discovered source can define another alias. Do not
        reuse a result if the second trace would itself need expanding. }
      if Length(Graph.UnitMacros) <> SourceMacroCount then
      begin
        Graph.TraceFailed := True;
        if Length(Graph.UnitMacros) > SourceMacroCount then
          AddBypass(ABypass, 'a unit named by a macro defines the macro '
            + Graph.UnitMacros[High(Graph.UnitMacros)].Name)
        else AddBypass(ABypass, 'the macros that name units changed');
      end;
      if Length(Graph.UnitScopes) <> Length(SourceScopes) then
      begin
        Graph.TraceFailed := True;
        AddBypass(ABypass, 'a unit found through a namespace adds another namespace');
      end;
    end;
    if Graph.UsesDefaultSource then
    begin
      AddStringArray(AFields, 'default-unit-paths', Inputs.DefaultUnits);
      AddStringArray(AFields, 'default-include-paths', Inputs.DefaultIncludes);
      { For an incomplete trace only publication is still possible. Keep
        the metadata of unreadable candidates in its input record. }
      AddPathArray(AFields, ARoot, 'traced-sources', Graph.Files, nil, ADigests, Graph.TraceFailed);
    end;
    ASubstitutions := SourceSubstitutions(ARoot, Graph.Substitutions);
    AddField(AFields, 'substitutions', ASubstitutions);
    CaptureLinkedFiles(AFields, ARoot, AOptions, Graph, ADigests, ABypass);
    { A configured command adds its own uncertainty to the comment mode.
      -Fw names a file that is neither a source nor an include. }
    AUnits.Traced := not Graph.Aliases and not Graph.TraceFailed and not Graph.UnverifiedLink
      and not Graph.ChangesSearchPath and (AView.Search.Unsupported = '')
      and (AView.Search.Uncertain = '') and not AView.Search.Comments.Uncertain;
    for Option in AOptions.PotentialOptions do
      if StartsStr('-Fw', Option) then AUnits.Traced := False;
    for Option in AOptions.DefaultOptions do
      if StartsStr('-Fw', Option) then AUnits.Traced := False;
    if ANames <> nil then AddReferencedNames(Graph, ANames);
    AUnits.Links := DescribeLinks(ARoot, Graph, AUnits.Traced, ADigests);
    if Graph.UsesDefaultSource then MarkExplicit('source from the FPC configuration');
    for Edge in Graph.Edges do
    begin
      Location := SourceLocation(Edge.Source, Edge.Reference.Line) + ': ';
      if (Edge.Reference.Kind = rkInclude) and (Edge.Resolved = '') then
        AddBypass(ABypass, Location + 'unresolved include "' + Edge.Reference.Name + '"');
      if Edge.ExplicitPath or (Edge.Reference.ExplicitPath <> '') then
      begin
        MarkExplicit(Location + 'explicit path');
        AddPathArray(AFields, ARoot, 'explicit', Edge.Candidates, nil, ADigests, Graph.TraceFailed);
        if Edge.Resolved <> '' then
          AddField(AFields, 'resolved', PathState(ARoot, Edge.Resolved, nil, Graph.TraceFailed, ADigests))
        else if Edge.Reference.Kind = rkUnit then
          AddBypass(ABypass, Location + 'unresolved unit "' + Edge.Reference.Name + '"');
      end;
    end;
    for Problem in Graph.Problems do AddBypass(ABypass, Problem);
    { Never depend on a reason to refuse a result. }
    if Graph.TraceFailed then AddBypass(ABypass, 'incomplete compiler input trace');
    if Graph.UnverifiedLink then AddBypass(ABypass, UnverifiedLinkReason);
    { A source directive can shadow a restored PPU or read an include
      outside the fingerprinted directories. Serializing the compiles
      cannot make either the unit set or the final executable reusable. }
    if Graph.ChangesSearchPath then AddBypass(ABypass, 'source changes the compiler search path');
  finally
    Index.Free;
  end;
end;

function RootNames: TStringList;
begin
  Result := TStringList.Create;
  Result.CaseSensitive := False;
  Result.Sorted := True;
  Result.Duplicates := dupIgnore;
end;

{ FPC looks in its working directory for includes, units and the files
  that an option names. A file there counts when one of them has its name,
  so a new file that would win the search counts too. The linker files
  stay, because a compiled unit can name one. }
function SelectUnreadFiles(const AFiles: TStringArray; const ANames: TStrings;
  const AUnitDirectories: TStringArray; const ARequest: TLWPTBuildPublicationRequest;
  const AOptions: TLWPTOptionFiles): TStringArray;
var
  Name, Item: string;
  Count: Integer;

  procedure AddNames(const APaths: TStringArray);
  var
    Path: string;
  begin
    for Path in APaths do ANames.Add(ExtractFileName(NativePath(Path)));
  end;

  { A linker script or response file can name further inputs. FPC adds an
    ending to the operand of -Fm, and both parts to that of -t. It runs
    the tools that a relative path in -FD, -e or -XP leads to. }
  function OpensOtherFiles(const AOption: string): Boolean;

    { A place outside the project belongs to the toolchain. }
    function IsRelative(const APath: string): Boolean;
    begin
      Result := (APath <> '') and not (APath[1] in ['/', '\', '$', '%'])
        and (Copy(APath, 2, 1) <> ':');
    end;

  begin
    Result := StartsStr('-Fm', AOption) or StartsStr('-t', AOption)
      or (StartsStr('-FD', AOption) and IsRelative(Copy(AOption, 4, MaxInt)))
      or (StartsStr('-e', AOption) and IsRelative(Copy(AOption, 3, MaxInt)))
      or (StartsStr('-XP', AOption) and ((Pos('/', AOption) > 0) or (Pos('\', AOption) > 0))
      and IsRelative(Copy(AOption, 4, MaxInt)))
      or (StartsStr('-k', AOption) and ((Pos('@', AOption) > 0) or (Pos('-T', AOption) > 0)
      or (Pos('--script', AOption) > 0)));
  end;

  function HasCompiledUnit(const AName: string): Boolean;
  var
    Directory, Stem: string;
  begin
    Stem := ChangeFileExt(AName, '');
    for Directory in AUnitDirectories do
      if LongPathFileExists(ResolveStoragePath(Directory, LowerCase(Stem) + CompiledUnitExtension))
        or LongPathFileExists(ResolveStoragePath(Directory, Stem + CompiledUnitExtension)) then Exit(True);
    Result := False;
  end;

  { A precompiled unit can import a unit that no source names, and FPC
    looks for its source in the working directory first. FPC finds its
    own units without any option when it is installed as it expects. }
  function ShadowsCompiledUnit(const AName: string): Boolean;
  begin
    if not MatchText(ExtractFileExt(AName), UnitSourceExtensions)
      and not EndsText(CompiledUnitExtension, AName) then Exit(False);
    Result := HasCompiledUnit(AName) or not HasCompiledUnit('system');
  end;

  function NamedByOption(const AName: string; const AValues: TStringArray): Boolean;
  var
    Option: string;
  begin
    for Option in AValues do
      if ContainsText(Option, AName) then Exit(True);
    Result := False;
  end;

begin
  Result := nil;
  for Item in AOptions.PotentialOptions do
    if OpensOtherFiles(Item) then Exit;
  for Item in AOptions.DefaultOptions do
    if OpensOtherFiles(Item) then Exit;
  AddNames(AOptions.Names);
  AddNames(ARequest.CompilerCommandInputs);
  AddNames(ARequest.BuildRequest.Inputs.Sources);
  AddNames(ARequest.BuildRequest.Inputs.Resources);
  Count := 0;
  SetLength(Result, Length(AFiles));
  for Name in AFiles do
    if (ANames.IndexOf(Name) < 0) and not IsLinkerFile(Name) and not ShadowsCompiledUnit(Name)
      and not NamedByOption(Name, AOptions.PotentialOptions)
      and not NamedByOption(Name, AOptions.DefaultOptions)
      and not NamedByOption(Name, ARequest.CompilerArguments) then
    begin
      Result[Count] := Name;
      Inc(Count);
    end;
  SetLength(Result, Count);
end;

function UnreadRootFiles(const AProjectRoot: string; const ARequest: TLWPTBuildPublicationRequest;
  const AFiles: TStringArray): TStringArray;
var
  Digests: TLWPTInputDigests;
  Fields, Names: TStringList;
  Files: TLWPTOptionFiles;
  View: TLWPTUnitView;
  Units: TLWPTUnitInputs;
  Unbounded, Substitutions, Bypass: string;
begin
  Result := nil;
  if not ARequest.CheckUnitView or ARequest.ConfiguredCompiler or (Length(AFiles) = 0) then Exit;
  CompilerArgumentInputs(AProjectRoot, ARequest, Files, Unbounded);
  if Unbounded <> '' then Exit;
  View := ResolveUnitView(ARequest.BuildRequest, ARequest.UnitViewSearchesRoot,
    ARequest.CompilerArguments, Files);
  Bypass := '';
  Digests := TLWPTInputDigests.Create;
  Fields := TStringList.Create;
  Names := RootNames;
  try
    CaptureExplicitInputs(Fields, AProjectRoot, View, Files, Digests, Names, Units,
      Substitutions, Bypass);
    if Units.Traced then Result := SelectUnreadFiles(AFiles, Names, Units.UnitDirectories, ARequest, Files);
  finally
    Names.Free;
    Fields.Free;
    Digests.Free;
  end;
end;

function CaptureIdentities(
  const AProjectRoot, AManifestPath, ACfgPath, ALockPath,
  AModulesPath: string; const ARequest: TLWPTBuildPublicationRequest;
  const AOperation: string; const AForPublication: Boolean;
  const AUnits: PLWPTUnitInputs = nil): TLWPTBuildFingerprints;
var
  EmptyPaths, SearchInputs, Implicit, States, Unread, Excluded: TStringArray;
  OptionFiles: TLWPTOptionFiles;
  Units: TLWPTUnitInputs;
  Fields, Names: TStringList;
  ManifestFingerprint, SourceDirectory, Unbounded, State, Shared, Substitutions: string;
  View: TLWPTUnitView;
  NeutralRequest: TLWPTBuildRequest;
  Digests, IndirectDigests: TLWPTInputDigests;
  i: Integer;
begin
  Result := Default(TLWPTBuildFingerprints);
  ValidateBuildRequest(ARequest.BuildRequest);
  EmptyPaths := nil;
  if AUnits <> nil then AUnits^ := Default(TLWPTUnitInputs);
  if AUnits <> nil then
    Digests := TLWPTUnitInputDigests.Create
  else Digests := TLWPTInputDigests.Create;
  Units := Default(TLWPTUnitInputs);
  Unread := nil;
  Names := nil;
  IndirectDigests := nil;
  Fields := TStringList.Create;
  try
    AddField(Fields, 'compiler.build-identity',
      ARequest.BuildRequest.Compiler.BuildIdentity);
    AddField(Fields, 'compiler.executable', ARequest.CompilerExecutable);
    AddStringArray(Fields, 'compiler.arguments', ARequest.CompilerArguments);
    if ARequest.UnitViewKey <> '' then
      AddField(Fields, 'unit-view', ARequest.UnitViewKey);
    AddField(Fields, 'manifest.parsed-hash', ARequest.ManifestContentHash);
    AddPathArray(Fields, AProjectRoot, 'sources',
      ARequest.BuildRequest.Inputs.Sources, EmptyPaths, Digests);
    if ARequest.SearchesProjectRoot then
      { Re-enumerate at publication, including previously absent inputs. }
      Implicit := ProjectRootCompilerInputs(AProjectRoot, ARequest.ExcludedPaths)
    else
      { Tests use their selection-wide snapshot captured after pretest. }
      Implicit := ARequest.CompilerImplicitInputs;
    { Read them before the options, as an option file can be one of them. }
    SetLength(States, Length(Implicit));
    for i := 0 to High(Implicit) do
      States[i] := PathState(AProjectRoot, Implicit[i], ARequest.ExcludedPaths, True, Digests);
    AddPathArray(Fields, AProjectRoot, 'compiler-command-inputs',
      ARequest.CompilerCommandInputs, ARequest.ExcludedPaths, Digests);
    AddField(Fields, 'output', ARequest.PublicOutput);
    AddStringArray(Fields, 'environment', ARequest.Environment);
    SearchInputs := CompilerArgumentInputs(AProjectRoot, ARequest,
      OptionFiles, Unbounded);
    { Detect a different winner even if an edit happened before the
      initial snapshot or while the producer waited for its lease. }
    if ARequest.CheckUnitView then
    begin
      View := ResolveUnitView(ARequest.BuildRequest, ARequest.UnitViewSearchesRoot,
        ARequest.CompilerArguments, OptionFiles);
      { A relocated compile runs outside the project. Its working
        directory cannot select the project's implicit configuration. }
      if View.RelocateRoot and OptionFiles.ProjectDefault then
        AddBypass(Result.CacheBypass, 'relocated compiler configuration');
      { A nested response can change after project roots are filtered
        and before the first compiler fingerprint. Check that decision
        against the same option bytes as the live unit view. }
      if ARequest.ProjectSearch.CheckIncludes and
        (GeneratedOptions(View.Search, ACfgPath) <> ARequest.ProjectSearch.GeneratedOptions) then
        raise ELWPTError.Create('generated search paths changed during compilation. Retry the command');
      if View.Key <> ARequest.UnitViewKey then
        raise ELWPTError.Create('unit selection changed during compilation. Retry the command');
      { Directory reads below are deduplicated across -Fo, -Fl, -Fu and
        -Fi. Keep expanded option identity even when the files match. }
      AddStringArray(Fields, 'expanded-search', View.Search.ExpandedSearch);
      { A wrapper can add its own mode option. }
      if ARequest.ConfiguredCompiler then AllowAnyCommentMode(View.Search.Comments);
      Names := RootNames;
      CaptureExplicitInputs(Fields, AProjectRoot, View, OptionFiles, Digests,
        Names, Units, Substitutions, Result.CacheBypass);
    end;
    if Units.Traced and (Unbounded = '') then
      Unread := SelectUnreadFiles(Implicit, Names, Units.UnitDirectories, ARequest,
        OptionFiles);
    { A unit path or the program's directory can be the root as well. }
    Excluded := Copy(ARequest.ExcludedPaths, 0, Length(ARequest.ExcludedPaths));
    for i := 0 to High(Implicit) do
    begin
      if MatchStr(Implicit[i], Unread) then
      begin
        SetLength(Excluded, Length(Excluded) + 1);
        Excluded[High(Excluded)] := Implicit[i];
        Continue;
      end;
      AddField(Fields, 'compiler-implicit-input', Implicit[i]);
      AddField(Fields, 'compiler-implicit-input.content', States[i]);
      if UnverifiedInputFile(States[i]) or (States[i] = 'missing') then
        AddBypass(Result.CacheBypass, 'unverified compiler input ' + Implicit[i]);
    end;
    { Cache identity must survive an equivalent checkout at another absolute
      path. Content is still read relative to the concrete project root. }
    SourceDirectory := ExtractFileDir(ARequest.BuildRequest.Inputs.EntryPoint);
    { Both app.pas and ./app.pas may include nested files. The implicit
      root list is shallow, so builds also need the source-directory walk.
      Test requests retain their separate selection-wide capture. }
    if (SourceDirectory = '') and (ARequest.SearchesProjectRoot
       or (Length(Implicit) = 0)) then SourceDirectory := '.';
    AddField(Fields, 'source-directory', SourceDirectory);
    AddField(Fields, 'source-directory.content',
      PathFingerprint(AProjectRoot, SourceDirectory, Excluded, Digests));
    AddPathArray(Fields, AProjectRoot, 'unit-paths',
      ARequest.BuildRequest.Inputs.UnitPaths, Excluded, Digests);
    AddPathArray(Fields, AProjectRoot, 'include-paths',
      ARequest.BuildRequest.Inputs.IncludePaths, Excluded, Digests);
    if Unbounded <> '' then
      AddBypass(Result.CacheBypass, 'could not verify all compiler inputs: ' + Unbounded);
    AddStringArray(Fields, 'default-options', OptionFiles.DefaultOptions);
    RequireOptionFilesUnchanged(AProjectRoot, OptionFiles.Names,
      OptionFiles.States, Digests, Result.CacheBypass);
    AddPathArray(Fields, AProjectRoot, 'compiler-search-inputs',
      SearchInputs, Excluded, Digests);
    AddPathArray(Fields, AProjectRoot, 'workspace-paths',
      ARequest.WorkspacePaths, ARequest.ExcludedPaths, Digests);
    { The files in the shared table also describe the private units. FPC
      reads a prerequisite output only through an input recorded on its
      own, such as a search directory, an option file or a linked file.
      The compile trace checks every include and unit again. A configured
      command can read any output, for example to choose its flags. }
    if ARequest.ConfiguredCompiler then IndirectDigests := Digests
    else IndirectDigests := TLWPTInputDigests.Create;
    AddPathArray(Fields, AProjectRoot, 'prerequisite-outputs',
      ARequest.PrerequisiteOutputs, ARequest.ExcludedPaths, IndirectDigests);
    AddPathArray(Fields, AProjectRoot, 'resources',
      ARequest.BuildRequest.Inputs.Resources, ARequest.ExcludedPaths,
      Digests);
    AddStringArray(Fields, 'hook-definition', ARequest.HookDefinition);
    { A postbuild hook runs after the compile. }
    AddPathArray(Fields, AProjectRoot, 'hook-inputs',
      ARequest.HookInputs, ARequest.ExcludedPaths, IndirectDigests);
    ManifestFingerprint := PathFingerprint(
      AProjectRoot, AManifestPath, EmptyPaths, Digests);
    if ManifestFingerprint <> 'file:' + ARequest.ManifestContentHash then
      raise ELWPTParsedManifestChanged.Create(
        'manifest changed after it was parsed');
    AddField(Fields, 'manifest', ManifestFingerprint);
    State := PathFingerprint(AProjectRoot, ACfgPath, EmptyPaths, Digests);
    if (ARequest.ProjectSearch.FileState <> '') and (ARequest.ProjectSearch.FileState <> State) then
      raise ELWPTError.Create('unit configuration changed during compilation. Retry the command');
    AddField(Fields, 'cfg', State);
    AddField(Fields, 'lock',
      PathFingerprint(AProjectRoot, ALockPath, EmptyPaths, Digests));
    State := PathFingerprint(AProjectRoot, AModulesPath, ARequest.ExcludedPaths, Digests);
    AddField(Fields, 'modules', State);
    if Digests.Unreadable <> '' then
      AddBypass(Result.CacheBypass, 'unreadable compiler input '
        + ProjectRelativePath(AProjectRoot, Digests.Unreadable));
    if (IndirectDigests <> Digests) and (IndirectDigests.Unreadable <> '') then
      AddBypass(Result.CacheBypass, 'unreadable compiler input '
        + ProjectRelativePath(AProjectRoot, IndirectDigests.Unreadable));
    if (Digests is TLWPTUnitInputDigests) and ARequest.CheckUnitView
       and (Result.CacheBypass = '') then
    begin
      DescribeUnitInputs(AProjectRoot, AOperation, State, Substitutions, ARequest, OptionFiles,
        View, SearchInputs, TLWPTUnitInputDigests(Digests), Units);
      AUnits^ := Units;
    end;
    Fields.LineBreak := #10;
    Shared := TextHash(Fields.Text);
    if AForPublication then
    begin
      Fields.Clear;
      AddField(Fields, 'schema', IntToStr(BUILD_PUBLICATION_FINGERPRINT_SCHEMA_VERSION));
      AddField(Fields, 'inputs', Shared);
      AddField(Fields, 'build-request', SerializeBuildRequest(ARequest.BuildRequest));
      AddField(Fields, 'output.previous',
        PathFingerprint(AProjectRoot, ARequest.PublicOutput, EmptyPaths, Digests));
      AddStringArray(Fields, 'excluded-paths', ARequest.ExcludedPaths);
      Result.Publication := TextHash(Fields.Text);
    end;
    if (AOperation <> '') and (Result.CacheBypass = '') then
    begin
      Fields.Clear;
      AddField(Fields, 'schema', IntToStr(BUILD_CACHE_FINGERPRINT_SCHEMA_VERSION));
      AddField(Fields, 'inputs', Shared);
      AddField(Fields, 'operation', AOperation);
      NeutralRequest := NeutralBuildCacheRequest(ARequest.BuildRequest,
        ARequest.PublicOutput);
      AddField(Fields, 'build-request', SerializeBuildRequest(NeutralRequest));
      Result.Cache := TextHash(Fields.Text);
    end;
  finally
    Names.Free;
    Fields.Free;
    if IndirectDigests <> Digests then IndirectDigests.Free;
    Digests.Free;
  end;
end;

function CaptureBuildFingerprints(
  const AProjectRoot, AManifestPath, ACfgPath, ALockPath,
  AModulesPath: string;
  const ARequest: TLWPTBuildPublicationRequest;
  const AUnits: PLWPTUnitInputs): TLWPTBuildFingerprints;
begin
  Result := CaptureIdentities(AProjectRoot, AManifestPath, ACfgPath,
    ALockPath, AModulesPath, ARequest, BUILD_CACHE_OPERATION_BUILD_ENTRY, True, AUnits);
end;

function CaptureBuildPublicationFingerprint(
  const AProjectRoot, AManifestPath, ACfgPath, ALockPath,
  AModulesPath: string;
  const ARequest: TLWPTBuildPublicationRequest): string;
begin
  Result := CaptureIdentities(AProjectRoot, AManifestPath, ACfgPath,
    ALockPath, AModulesPath, ARequest, '', True).Publication;
end;

function CaptureBuildCacheFingerprint(
  const AProjectRoot, AManifestPath, ACfgPath, ALockPath,
  AModulesPath: string;
  const ARequest: TLWPTBuildPublicationRequest;
  const AOperation: string; const AUnits: PLWPTUnitInputs): string;
var
  Captured: TLWPTBuildFingerprints;
begin
  if AOperation = '' then
    raise ELWPTError.Create('cache operation identity must not be empty');
  Captured := CaptureIdentities(AProjectRoot, AManifestPath, ACfgPath,
    ALockPath, AModulesPath, ARequest, AOperation, False, AUnits);
  if Captured.CacheBypass <> '' then
    raise ELWPTUnboundedCompilerInputs.Create(Captured.CacheBypass);
  Result := Captured.Cache;
end;

function ProcessIsAlive(APID: LongInt): Boolean;
{$IFDEF UNIX}
begin
  if APID <= 0 then Exit(False);
  Result := (FpKill(APID, 0) = 0) or (fpgeterrno = ESysEPERM);
end;
{$ENDIF}
{$IFDEF MSWINDOWS}
var
  Handle: THandle;
  ExitCode: DWORD;
begin
  if APID <= 0 then Exit(False);
  Handle := Windows.OpenProcess(
    Windows.PROCESS_QUERY_INFORMATION, False, DWORD(APID));
  if Handle = 0 then Exit(False);
  try
    Result := Windows.GetExitCodeProcess(Handle, ExitCode)
      and (ExitCode = Windows.STILL_ACTIVE);
  finally
    Windows.CloseHandle(Handle);
  end;
end;
{$ENDIF}

function ReadPID(const APath: string): LongInt;
var
  Lines: TStringList;
begin
  Result := -1;
  if not LongPathFileExists(APath) then Exit;
  Lines := TStringList.Create;
  try
    LoadProtectedStrings(Lines, APath);
    if Lines.Count > 0 then
      Result := StrToIntDef(Trim(Lines[0]), -1);
  finally
    Lines.Free;
  end;
end;

function IncompleteStateIsAbandoned(const APath: string): Boolean;
var
  Age: LongInt;
begin
  Age := LongPathFileAge(APath);
  if Age < 0 then Exit(False);
  Result := MilliSecondsBetween(Now, FileDateToDateTime(Age))
    >= SESSION_PARTIAL_GRACE_MILLISECONDS;
end;

function EnsureDirectory(const APath: string): Boolean;
var
  Attempt: Integer;
begin
  for Attempt := 1 to 100 do
  begin
    if LongPathDirectoryExists(APath) or LongPathForceDirectories(APath) then
      Exit(True);
    Sleep(10);
  end;
  Result := LongPathDirectoryExists(APath);
end;

function ReadSessionState(const APath: string): string;
var
  Lines: TStringList;
begin
  Result := '';
  if not LongPathFileExists(APath) then Exit;
  Lines := TStringList.Create;
  try
    LoadProtectedStrings(Lines, APath);
    if Lines.Count > 1 then Result := Trim(Lines[1]);
  finally
    Lines.Free;
  end;
end;

constructor TLWPTSessionOwnerGuard.Create(const APath: string;
  const ADescription: string);
{$IFDEF UNIX}
var
  LockSpec: TLWPTFlock;
{$ENDIF}
{$IFDEF MSWINDOWS}
var
  Overlapped: TOverlapped;
{$ENDIF}
begin
  inherited Create;
  FPath := APath;
  FLocked := False;
  if not EnsureDirectory(ExtractFileDir(FPath)) then
    raise ELWPTError.CreateFmt('could not create %s directory %s',
      [ADescription, ExtractFileDir(FPath)]);
  {$IFDEF UNIX}
  FDescriptor := -1;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  FHandle := THandle(Windows.INVALID_HANDLE_VALUE);
  {$ENDIF}
  {$IFDEF UNIX}
  FDescriptor := OpenProtectedDescriptor(FPath, O_RDWR or O_CREAT);
  if FDescriptor < 0 then
    raise ELWPTError.CreateFmt('could not open %s %s',
      [ADescription, FPath]);
  FillChar(LockSpec, SizeOf(LockSpec), 0);
  LockSpec.l_type := F_WRLCK_LWPT;
  LockSpec.l_whence := SEEK_SET;
  LockSpec.l_start := 0;
  LockSpec.l_len := 1;
  if FpFcntl(FDescriptor, F_SetLk, LockSpec) <> 0 then
  begin
    FpClose(FDescriptor);
    FDescriptor := -1;
    raise ELWPTError.CreateFmt('%s is already held %s',
      [ADescription, FPath]);
  end;
  FLocked := True;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  FHandle := Windows.CreateFileW(PWideChar(WindowsExtendedPath(FPath)),
    Windows.GENERIC_READ or Windows.GENERIC_WRITE,
    Windows.FILE_SHARE_READ or Windows.FILE_SHARE_WRITE
      or Windows.FILE_SHARE_DELETE,
    nil, Windows.OPEN_ALWAYS, Windows.FILE_ATTRIBUTE_NORMAL, 0);
  if FHandle = THandle(Windows.INVALID_HANDLE_VALUE) then
    raise ELWPTError.CreateFmt('could not open %s %s',
      [ADescription, FPath]);
  FillChar(Overlapped, SizeOf(Overlapped), 0);
  if not Windows.LockFileEx(FHandle,
    LOCKFILE_EXCLUSIVE_LOCK_LWPT or LOCKFILE_FAIL_IMMEDIATELY_LWPT,
    0, 1, 0, Overlapped) then
  begin
    Windows.CloseHandle(FHandle);
    FHandle := THandle(Windows.INVALID_HANDLE_VALUE);
    raise ELWPTError.CreateFmt('%s is already held %s',
      [ADescription, FPath]);
  end;
  FLocked := True;
  {$ENDIF}
end;

destructor TLWPTSessionOwnerGuard.Destroy;
{$IFDEF UNIX}
var
  LockSpec: TLWPTFlock;
{$ENDIF}
{$IFDEF MSWINDOWS}
var
  Overlapped: TOverlapped;
{$ENDIF}
begin
  {$IFDEF UNIX}
  if FDescriptor >= 0 then
  begin
    if FLocked then
    begin
      FillChar(LockSpec, SizeOf(LockSpec), 0);
      LockSpec.l_type := F_UNLCK_LWPT;
      LockSpec.l_whence := SEEK_SET;
      LockSpec.l_start := 0;
      LockSpec.l_len := 1;
      FpFcntl(FDescriptor, F_SetLk, LockSpec);
    end;
    FpClose(FDescriptor);
    FDescriptor := -1;
  end;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  if FHandle <> THandle(Windows.INVALID_HANDLE_VALUE) then
  begin
    if FLocked then
    begin
      FillChar(Overlapped, SizeOf(Overlapped), 0);
      Windows.UnlockFileEx(FHandle, 0, 1, 0, Overlapped);
    end;
    Windows.CloseHandle(FHandle);
    FHandle := THandle(Windows.INVALID_HANDLE_VALUE);
  end;
  {$ENDIF}
  FLocked := False;
  inherited Destroy;
end;

function SessionOwnerGuardHeld(const APath: string): Boolean;
{$IFDEF UNIX}
var
  Descriptor: LongInt;
  ErrorCode: Integer;
  LockSpec: TLWPTFlock;
begin
  Descriptor := OpenProtectedDescriptor(APath, O_RDWR);
  if Descriptor < 0 then
  begin
    ErrorCode := FpGetErrNo;
    Exit(ErrorCode <> ESysENOENT);
  end;
  try
    FillChar(LockSpec, SizeOf(LockSpec), 0);
    LockSpec.l_type := F_WRLCK_LWPT;
    LockSpec.l_whence := SEEK_SET;
    LockSpec.l_start := 0;
    LockSpec.l_len := 1;
    if FpFcntl(Descriptor, F_SetLk, LockSpec) = 0 then
    begin
      LockSpec.l_type := F_UNLCK_LWPT;
      FpFcntl(Descriptor, F_SetLk, LockSpec);
      Exit(False);
    end;
    Result := True;
  finally
    FpClose(Descriptor);
  end;
end;
{$ENDIF}
{$IFDEF MSWINDOWS}
var
  Handle: THandle;
  Overlapped: TOverlapped;
  ErrorCode: DWORD;
begin
  Handle := Windows.CreateFileW(PWideChar(WindowsExtendedPath(APath)),
    Windows.GENERIC_READ or Windows.GENERIC_WRITE,
    Windows.FILE_SHARE_READ or Windows.FILE_SHARE_WRITE
      or Windows.FILE_SHARE_DELETE,
    nil, Windows.OPEN_EXISTING, Windows.FILE_ATTRIBUTE_NORMAL, 0);
  if Handle = THandle(Windows.INVALID_HANDLE_VALUE) then
  begin
    ErrorCode := Windows.GetLastError;
    Exit(not (ErrorCode in
      [Windows.ERROR_FILE_NOT_FOUND, Windows.ERROR_PATH_NOT_FOUND]));
  end;
  try
    FillChar(Overlapped, SizeOf(Overlapped), 0);
    if Windows.LockFileEx(Handle,
      LOCKFILE_EXCLUSIVE_LOCK_LWPT or LOCKFILE_FAIL_IMMEDIATELY_LWPT,
      0, 1, 0, Overlapped) then
    begin
      Windows.UnlockFileEx(Handle, 0, 1, 0, Overlapped);
      Exit(False);
    end;
    Result := True;
  finally
    Windows.CloseHandle(Handle);
  end;
end;
{$ENDIF}

constructor TLWPTPublicationLock.Create(const APath: string;
  const ARefuseLinks, ACancellable: Boolean);
var
  Started: TDateTime;
  PIDLine: AnsiString;
  Acquired: Boolean;
  i: Integer;
  {$IFDEF UNIX}
  LockSpec: TLWPTFlock;
  OpenFlags: LongInt;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Written: DWORD;
  Overlapped: TOverlapped;
  OpenAttributes: DWORD;
  Information: TByHandleFileInformation;
  {$ENDIF}
begin
  inherited Create;
  FPath := APath;
  FRefuseLinks := ARefuseLinks;
  FCriticalSectionIndex := 0;
  for i := 1 to Length(FPath) do
    FCriticalSectionIndex :=
      (FCriticalSectionIndex * 33 + Ord(FPath[i]))
      mod Length(PublicationCriticalSections);
  FCriticalSectionEntered := False;
  {$IFDEF UNIX}
  FDescriptor := -1;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  FHandle := THandle(Windows.INVALID_HANDLE_VALUE);
  {$ENDIF}
  EnterCriticalSection(
    PublicationCriticalSections[FCriticalSectionIndex]);
  FCriticalSectionEntered := True;
  try
    LongPathForceDirectories(ExtractFileDir(FPath));
    Started := Now;
    Acquired := False;
    {$IFDEF UNIX}
    OpenFlags := O_RDWR or O_CREAT;
    { A refused link fails the open (ELOOP) before anything is written. }
    if FRefuseLinks then OpenFlags := OpenFlags or NoFollowFlag;
    FDescriptor := OpenProtectedDescriptor(FPath, OpenFlags, &644);
    if FDescriptor < 0 then
      raise EConcurrencyError.CreateFmt(
        'could not open build publication lock %s', [FPath]);
    FillChar(LockSpec, SizeOf(LockSpec), 0);
    LockSpec.l_type := F_WRLCK_LWPT;
    LockSpec.l_whence := SEEK_SET;
    LockSpec.l_start := 0;
    LockSpec.l_len := 1;
    repeat
      Acquired := FpFcntl(FDescriptor, F_SetLk, LockSpec) = 0;
      if Acquired then Break;
      if ACancellable then CheckWatchCancellation;
      Sleep(10);
    until MilliSecondsBetween(Now, Started) >=
      PUBLICATION_LOCK_WAIT_MILLISECONDS;
    if not Acquired then
      raise EConcurrencyError.CreateFmt(
        'timed out waiting for build publication lock %s', [FPath]);
    FpLseek(FDescriptor, 0, SEEK_SET);
    PIDLine := AnsiString(IntToStr(GetProcessID)) + AnsiChar(#10);
    if Length(PIDLine) > 0 then
      FpWrite(FDescriptor, PIDLine[1], Length(PIDLine));
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    OpenAttributes := Windows.FILE_ATTRIBUTE_NORMAL;
    { Opening the reparse point itself, rather than what it names, lets a
      refused link be recognised before anything is written. }
    if FRefuseLinks then
      OpenAttributes := OpenAttributes
        or OpenReparsePoint;
    FHandle := Windows.CreateFileW(PWideChar(WindowsExtendedPath(FPath)),
      Windows.GENERIC_READ or Windows.GENERIC_WRITE,
      Windows.FILE_SHARE_READ or Windows.FILE_SHARE_WRITE, nil,
      Windows.OPEN_ALWAYS, OpenAttributes, 0);
    if FHandle = THandle(Windows.INVALID_HANDLE_VALUE) then
      raise EConcurrencyError.CreateFmt(
        'could not open build publication lock %s', [FPath]);
    if FRefuseLinks and (not Windows.GetFileInformationByHandle(FHandle,
      Information) or ((Information.dwFileAttributes
        and Windows.FILE_ATTRIBUTE_REPARSE_POINT) <> 0)) then
      raise EConcurrencyError.CreateFmt(
        'build publication lock must not be a link: %s', [FPath]);
    repeat
      FillChar(Overlapped, SizeOf(Overlapped), 0);
      Acquired := Windows.LockFileEx(FHandle,
        LOCKFILE_EXCLUSIVE_LOCK_LWPT or LOCKFILE_FAIL_IMMEDIATELY_LWPT,
        0, 1, 0, Overlapped);
      if Acquired then Break;
      if ACancellable then CheckWatchCancellation;
      Sleep(10);
    until MilliSecondsBetween(Now, Started) >=
      PUBLICATION_LOCK_WAIT_MILLISECONDS;
    if not Acquired then
      raise EConcurrencyError.CreateFmt(
        'timed out waiting for build publication lock %s', [FPath]);
    Windows.SetFilePointer(FHandle, 0, nil, Windows.FILE_BEGIN);
    PIDLine := AnsiString(IntToStr(GetProcessID)) + AnsiChar(#10);
    if Length(PIDLine) > 0 then
      Windows.WriteFile(FHandle, PIDLine[1], Length(PIDLine), Written, nil);
    Windows.SetEndOfFile(FHandle);
    {$ENDIF}
  except
    {$IFDEF UNIX}
    if FDescriptor >= 0 then
    begin
      FpClose(FDescriptor);
      FDescriptor := -1;
    end;
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    if FHandle <> THandle(Windows.INVALID_HANDLE_VALUE) then
    begin
      Windows.CloseHandle(FHandle);
      FHandle := THandle(Windows.INVALID_HANDLE_VALUE);
    end;
    {$ENDIF}
    LeaveCriticalSection(
      PublicationCriticalSections[FCriticalSectionIndex]);
    FCriticalSectionEntered := False;
    raise;
  end;
end;

destructor TLWPTPublicationLock.Destroy;
{$IFDEF UNIX}
var
  LockSpec: TLWPTFlock;
{$ENDIF}
{$IFDEF MSWINDOWS}
var
  Overlapped: TOverlapped;
{$ENDIF}
begin
  {$IFDEF UNIX}
  if FDescriptor >= 0 then
  begin
    FillChar(LockSpec, SizeOf(LockSpec), 0);
    LockSpec.l_type := F_UNLCK_LWPT;
    LockSpec.l_whence := SEEK_SET;
    LockSpec.l_start := 0;
    LockSpec.l_len := 1;
    FpFcntl(FDescriptor, F_SetLk, LockSpec);
    FpClose(FDescriptor);
    FDescriptor := -1;
  end;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  if FHandle <> THandle(Windows.INVALID_HANDLE_VALUE) then
  begin
    FillChar(Overlapped, SizeOf(Overlapped), 0);
    Windows.UnlockFileEx(FHandle, 0, 1, 0, Overlapped);
    Windows.CloseHandle(FHandle);
    FHandle := THandle(Windows.INVALID_HANDLE_VALUE);
  end;
  {$ENDIF}
  if FCriticalSectionEntered then
  begin
    LeaveCriticalSection(
      PublicationCriticalSections[FCriticalSectionIndex]);
    FCriticalSectionEntered := False;
  end;
  inherited Destroy;
end;

function BuildSessionProjectIdentity(const AProjectRoot: string): string;
var
  IdentityPath, PhysicalIdentity: string;
begin
  IdentityPath := ExcludeTrailingPathDelimiter(ExpandFileName(AProjectRoot));
  PhysicalIdentity := FilesystemIdentity(IdentityPath);
  if PhysicalIdentity <> '' then
    Exit(TextHash('build-session-project-physical-v1'#10
      + PhysicalIdentity));
  {$IFDEF MSWINDOWS}
  IdentityPath := LowerCase(IdentityPath);
  {$ENDIF}
  Result := TextHash('build-session-project-path-v1'#10 + IdentityPath);
end;

function BuildSessionLedgerPath(const AProjectRoot: string): string;
begin
  Result := RootedPath(AProjectRoot, BUILD_SESSION_ROOT_LEDGER);
end;

function BuildSessionLedgerLockPath(const AProjectRoot: string): string;
begin
  Result := RootedPath(AProjectRoot, BUILD_SESSIONS_DIR)
    + '/locks/session-roots.lock';
end;

function AcquireBuildCoordinationLock(const AProjectRoot: string): TObject;
begin
  Result := TLWPTPublicationLock.Create(
    BuildSessionLedgerLockPath(AProjectRoot));
end;

function AcquireOwnerGuard(const APath, ADescription: string): TObject;
begin
  Result := TLWPTSessionOwnerGuard.Create(APath, ADescription);
end;

function OwnerGuardHeld(const APath: string): Boolean;
begin
  Result := SessionOwnerGuardHeld(APath);
end;

function AcquireShortLock(const APath: string): TObject;
begin
  Result := TLWPTPublicationLock.Create(APath, True);
end;

function EnsureSharedDirectory(const APath: string): Boolean;
begin
  Result := EnsureDirectory(APath);
end;

function BuildSessionsProjectRoot(const AProjectRoot,
  AConfiguredRoot: string): string;
var
  Identity: string;
begin
  if SamePath(AConfiguredRoot,
    RootedPath(AProjectRoot, BUILD_SESSIONS_DIR)) then
    Exit(ExpandFileName(AConfiguredRoot));
  Identity := BuildSessionProjectIdentity(AProjectRoot);
  Result := IncludeTrailingPathDelimiter(ExpandFileName(AConfiguredRoot))
    + 'p-' + Copy(Identity, 8, 16);
end;

function SessionRootIdentityMatches(const ARoot,
  AProjectIdentity: string): Boolean;
var
  IdentityPath, RootIdentity: string;
  Lines: TStringList;
begin
  Result := False;
  if ExtractFileName(ExcludeTrailingPathDelimiter(ARoot))
    <> 'p-' + Copy(AProjectIdentity, 8, 16) then Exit;
  if IsDirSymlinkOrJunction(ARoot) then Exit;
  RootIdentity := FilesystemIdentity(ARoot);
  if RootIdentity = '' then Exit;
  IdentityPath := IncludeTrailingPathDelimiter(ARoot)
    + SESSION_ROOT_IDENTITY_FILE;
  if not LongPathFileExists(IdentityPath) then Exit;
  if IsDirSymlinkOrJunction(IdentityPath) then Exit;
  Lines := TStringList.Create;
  try
    LoadProtectedStrings(Lines, IdentityPath);
    Result := (Lines.Count = 3)
      and (Lines[0] = 'schema='
        + IntToStr(SESSION_ROOT_IDENTITY_SCHEMA_VERSION))
      and (Lines[1] = 'project=' + AProjectIdentity)
      and (Lines[2] = 'root=' + RootIdentity);
  finally
    Lines.Free;
  end;
end;

procedure EnsureSessionRootIdentity(const ARoot,
  AProjectIdentity: string);
var
  IdentityPath, RootIdentity: string;
  Lines: TStringList;
begin
  if (Pos(#10, ARoot) > 0) or (Pos(#13, ARoot) > 0) then
    raise ELWPTError.Create('build session root contains a line break');
  if IsDirSymlinkOrJunction(ARoot) then
    raise ELWPTError.CreateFmt(
      'build session root must not be a link: %s', [ARoot]);
  if not EnsureDirectory(ARoot) then
    raise ELWPTError.CreateFmt(
      'could not create build sessions directory %s', [ARoot]);
  IdentityPath := IncludeTrailingPathDelimiter(ARoot)
    + SESSION_ROOT_IDENTITY_FILE;
  if IsDirSymlinkOrJunction(IdentityPath) then
    raise ELWPTError.CreateFmt(
      'build session root identity must not be a link: %s',
      [IdentityPath]);
  RootIdentity := FilesystemIdentity(ARoot);
  if RootIdentity = '' then
    raise ELWPTError.CreateFmt(
      'could not identify build sessions directory %s', [ARoot]);
  if not LongPathFileExists(IdentityPath) then
  begin
    Lines := TStringList.Create;
    try
      Lines.Add('schema=' + IntToStr(SESSION_ROOT_IDENTITY_SCHEMA_VERSION));
      Lines.Add('project=' + AProjectIdentity);
      Lines.Add('root=' + RootIdentity);
      AtomicWriteText(IdentityPath, ARoot, Lines);
    finally
      Lines.Free;
    end;
  end;
  if not SessionRootIdentityMatches(ARoot, AProjectIdentity) then
    raise ELWPTError.CreateFmt(
      'build session root ownership does not match this project: %s',
      [ARoot]);
end;

procedure LoadSessionRootLedger(const AProjectRoot,
  AProjectIdentity: string; ARoots: TStrings);
var
  LedgerPath, Prefix: string;
  Lines: TStringList;
  i: Integer;
begin
  ARoots.Clear;
  LedgerPath := BuildSessionLedgerPath(AProjectRoot);
  if not LongPathFileExists(LedgerPath) then Exit;
  Lines := TStringList.Create;
  try
    LoadProtectedStrings(Lines, LedgerPath);
    if (Lines.Count < 2)
      or (Lines[0] <> 'schema='
        + IntToStr(SESSION_ROOT_LEDGER_SCHEMA_VERSION))
      or (Lines[1] <> 'project=' + AProjectIdentity) then
      raise ELWPTError.CreateFmt(
        'build session root ledger is invalid: %s', [LedgerPath]);
    Prefix := 'root=';
    for i := 2 to Lines.Count - 1 do
    begin
      if Copy(Lines[i], 1, Length(Prefix)) <> Prefix then
        raise ELWPTError.CreateFmt(
          'build session root ledger is invalid: %s', [LedgerPath]);
      if Copy(Lines[i], Length(Prefix) + 1, MaxInt) = '' then
        raise ELWPTError.CreateFmt(
          'build session root ledger is invalid: %s', [LedgerPath]);
      ARoots.Add(Copy(Lines[i], Length(Prefix) + 1, MaxInt));
    end;
  finally
    Lines.Free;
  end;
end;

procedure SaveSessionRootLedger(const AProjectRoot,
  AProjectIdentity: string; ARoots: TStrings);
var
  Lines: TStringList;
  i: Integer;
begin
  Lines := TStringList.Create;
  try
    Lines.Add('schema=' + IntToStr(SESSION_ROOT_LEDGER_SCHEMA_VERSION));
    Lines.Add('project=' + AProjectIdentity);
    for i := 0 to ARoots.Count - 1 do
      Lines.Add('root=' + ARoots[i]);
    AtomicWriteText(BuildSessionLedgerPath(AProjectRoot),
      RootedPath(AProjectRoot, TMP_DIR), Lines);
  finally
    Lines.Free;
  end;
end;

procedure RegisterSessionRoot(const AProjectRoot,
  ASessionsRoot: string);
var
  LedgerLock: TLWPTPublicationLock;
  Roots: TStringList;
  ProjectIdentity: string;
begin
  ProjectIdentity := BuildSessionProjectIdentity(AProjectRoot);
  LedgerLock := TLWPTPublicationLock.Create(
    BuildSessionLedgerLockPath(AProjectRoot));
  Roots := TStringList.Create;
  try
    EnsureSessionRootIdentity(ASessionsRoot, ProjectIdentity);
    LoadSessionRootLedger(AProjectRoot, ProjectIdentity, Roots);
    Roots.CaseSensitive := {$IFDEF MSWINDOWS}False{$ELSE}True{$ENDIF};
    if Roots.IndexOf(ASessionsRoot) < 0 then
    begin
      Roots.Add(ASessionsRoot);
      Roots.Sort;
      SaveSessionRootLedger(AProjectRoot, ProjectIdentity, Roots);
    end;
  finally
    Roots.Free;
    LedgerLock.Free;
  end;
end;

{ Publication lock files are stable names for advisory byte-range locks.
  The operating system releases ownership when the handle closes or the
  process exits; the files themselves remain and are safe to reuse. }

function EncodeBase36(AValue: QWord): string;
const
  DIGITS = '0123456789abcdefghijklmnopqrstuvwxyz';
begin
  if AValue = 0 then Exit('0');
  Result := '';
  while AValue > 0 do
  begin
    Result := DIGITS[(AValue mod 36) + 1] + Result;
    AValue := AValue div 36;
  end;
end;

function SessionTimestamp: string;
begin
  { Base36 milliseconds keep the slug short: session directory names are a
    fixed prefix of every compiler-written staging path, and each saved
    character is headroom under COMPILER_PATH_LIMIT. }
  Result := EncodeBase36(QWord(Round(Now * MSecsPerDay)));
end;

function SessionOwnerGuardPath(const ASessionsRoot,
  ASessionID: string): string;
begin
  Result := IncludeTrailingPathDelimiter(ASessionsRoot)
    + 'locks/owners/' + ASessionID + '.lock';
end;

procedure RegisterLiveSession(const ASessionID: string);
begin
  EnterCriticalSection(LiveSessionCriticalSection);
  try
    LiveSessionIDs.Add(ASessionID);
  finally
    LeaveCriticalSection(LiveSessionCriticalSection);
  end;
end;

procedure UnregisterLiveSession(const ASessionID: string);
var
  Index: Integer;
begin
  EnterCriticalSection(LiveSessionCriticalSection);
  try
    Index := LiveSessionIDs.IndexOf(ASessionID);
    if Index >= 0 then LiveSessionIDs.Delete(Index);
  finally
    LeaveCriticalSection(LiveSessionCriticalSection);
  end;
end;

{ The one inactivity predicate for a session directory under ARoot: its owner
  guard is not held, and its state is failed, or its owner is gone, or it has
  outlived the partial-state grace. lwpt repair reclaims exactly these
  sessions, and a finishing session prunes superseded job staging only from
  these sessions. ASessionName may be a hidden '.creating-' directory. }
function SessionIsInactive(const ARoot, ASessionName: string): Boolean;
var
  SessionPath, SessionID, StatePath, AgePath, State: string;
  PID: LongInt;
  GuardHeld: Boolean;
begin
  SessionPath := IncludeTrailingPathDelimiter(ARoot) + ASessionName;
  SessionID := ASessionName;
  if Copy(SessionID, 1, Length('.creating-')) = '.creating-' then
    Delete(SessionID, 1, Length('.creating-'));
  { A session registers before it takes its guard, and the lookup and probe
    share the registry's critical section, so a probe from this process
    never runs against a guard this process holds or is taking. }
  EnterCriticalSection(LiveSessionCriticalSection);
  try
    GuardHeld := (LiveSessionIDs.IndexOf(SessionID) >= 0)
      or SessionOwnerGuardHeld(SessionOwnerGuardPath(ARoot, SessionID));
  finally
    LeaveCriticalSection(LiveSessionCriticalSection);
  end;
  if GuardHeld then Exit(False);
  StatePath := SessionPath + '/session.state';
  PID := ReadPID(StatePath);
  State := ReadSessionState(StatePath);
  if LongPathFileExists(StatePath) then AgePath := StatePath
  else AgePath := SessionPath;
  Result := not ((State <> 'failed')
    and (not IncompleteStateIsAbandoned(AgePath))
    and ((State = '') or ProcessIsAlive(PID)));
end;

{ The project identity a session recorded in its state, or '' for a session
  written before sessions recorded one. }
function ReadSessionProjectIdentity(const ASessionRoot: string): string;
var
  Lines: TStringList;
  StatePath: string;
begin
  Result := '';
  StatePath := ASessionRoot + '/session.state';
  if not LongPathFileExists(StatePath) then Exit;
  Lines := TStringList.Create;
  try
    LoadProtectedStrings(Lines, StatePath);
    if Lines.Count > 3 then Result := Trim(Lines[3]);
  finally
    Lines.Free;
  end;
end;

constructor TLWPTBuildSession.Create(const AProjectRoot: string);
begin
  Create(AProjectRoot, RootedPath(AProjectRoot, BUILD_SESSIONS_DIR));
end;

constructor TLWPTBuildSession.Create(const AProjectRoot,
  ASessionsRoot: string);
var
  BaseRoot, PendingRoot: string;
  CollisionCounter: Integer;
  InvocationCounter: QWord;
begin
  inherited Create;
  FProjectRoot := ExpandFileName(AProjectRoot);
  FSessionOwnerGuardPath := '';
  FSessionOwnerGuard := nil;
  FProgramJobs := TStringList.Create;
  FCleanupWarnings := TStringList.Create;
  FProjectIdentity := BuildSessionProjectIdentity(FProjectRoot);
  BaseRoot := ExpandFileName(ASessionsRoot);
  FDefaultSessionsRoot := SamePath(BaseRoot,
    RootedPath(FProjectRoot, BUILD_SESSIONS_DIR));
  if not FDefaultSessionsRoot then
  begin
    BaseRoot := BuildSessionsProjectRoot(FProjectRoot, BaseRoot);
    RegisterSessionRoot(FProjectRoot, BaseRoot);
  end;
  FSessionsRoot := BaseRoot;
  if not EnsureDirectory(BaseRoot) then
    raise ELWPTError.CreateFmt(
      'could not create build sessions directory %s', [BaseRoot]);
  Inc(NextSessionCounter);
  InvocationCounter := NextSessionCounter;
  CollisionCounter := 0;
  repeat
    { Compact form: the session slug prefixes every compiler staging path,
      so base36 PID + timestamp keep it well inside COMPILER_PATH_LIMIT
      even for deeply nested project roots. }
    FSessionID := 's-' + EncodeBase36(QWord(GetProcessID)) + '-'
      + SessionTimestamp + '-' + UIntToStr(InvocationCounter) + '-'
      + IntToStr(CollisionCounter);
    FSessionRoot := IncludeTrailingPathDelimiter(BaseRoot) + FSessionID;
    PendingRoot := IncludeTrailingPathDelimiter(BaseRoot) + '.creating-'
      + FSessionID;
    Inc(CollisionCounter);
  until (not LongPathDirectoryExists(FSessionRoot))
    and (not LongPathDirectoryExists(PendingRoot));
  if not EnsureDirectory(PendingRoot) then
    raise ELWPTError.CreateFmt(
      'could not create build session directory %s', [PendingRoot]);
  FFinished := False;
  FSessionRoot := PendingRoot;
  FSessionOwnerGuardPath := SessionOwnerGuardPath(BaseRoot, FSessionID);
  try
    RegisterLiveSession(FSessionID);
    FSessionOwnerGuard := TLWPTSessionOwnerGuard.Create(
      FSessionOwnerGuardPath);
    WriteState('active');
    if not LongPathRenameFile(PendingRoot,
      IncludeTrailingPathDelimiter(BaseRoot) + FSessionID) then
      raise ELWPTError.CreateFmt(
        'could not publish build session directory %s', [FSessionID]);
    FSessionRoot := IncludeTrailingPathDelimiter(BaseRoot) + FSessionID;
  except
    ReleaseOwnerGuard;
    if LongPathFileExists(FSessionOwnerGuardPath) then
      LongPathDeleteFile(FSessionOwnerGuardPath);
    if LongPathDirectoryExists(PendingRoot) then WipeDir(PendingRoot);
    if LongPathDirectoryExists(IncludeTrailingPathDelimiter(BaseRoot)
      + FSessionID) then
      WipeDir(IncludeTrailingPathDelimiter(BaseRoot) + FSessionID);
    raise;
  end;
end;

destructor TLWPTBuildSession.Destroy;
begin
  if not FFinished then
    try
      Finish(False, 'process exited without completing the session');
    except
      { Destruction must not hide the command error that caused the
        session to be retained. Repair can still reclaim the directory. }
    end;
  ReleaseOwnerGuard;
  FProgramJobs.Free;
  FCleanupWarnings.Free;
  inherited Destroy;
end;

procedure TLWPTBuildSession.ReleaseOwnerGuard;
begin
  FreeAndNil(FSessionOwnerGuard);
  UnregisterLiveSession(FSessionID);
end;

procedure TLWPTBuildSession.WriteState(const AState: string);
var
  Lines: TStringList;
begin
  Lines := TStringList.Create;
  try
    Lines.Add(IntToStr(GetProcessID));
    Lines.Add(AState);
    Lines.Add(IntToStr(BUILD_SESSION_SCHEMA_VERSION));
    { Readers before this line existed read only the first three lines. }
    Lines.Add(FProjectIdentity);
    AtomicWriteText(FSessionRoot + '/session.state', FSessionRoot, Lines);
  finally
    Lines.Free;
  end;
end;

function TLWPTBuildSession.JobRoot(const AName: string): string;
begin
  Result := FSessionRoot + '/jobs/' + BuildSessionPathKey(AName);
  LongPathForceDirectories(Result);
end;

function TLWPTBuildSession.ProgramJobsRoot(const AName: string): string;
begin
  Result := JobRoot(AName);
  if FProgramJobs.IndexOf(BuildSessionPathKey(AName)) < 0 then
    FProgramJobs.Add(BuildSessionPathKey(AName));
end;

function TLWPTBuildSession.JobLogPath(const AName: string): string;
begin
  Result := FSessionRoot + ObservabilityLogsDirectory
    + BuildSessionPathKey(AName) + ObservabilityLogExtension;
end;

function TLWPTBuildSession.JobLogReference(const AName: string): string;
begin
  Result := SessionReference + ObservabilityLogsDirectory
    + BuildSessionPathKey(AName) + ObservabilityLogExtension;
end;

function TLWPTBuildSession.SessionReference: string;
begin
  if FDefaultSessionsRoot then
    Result := BUILD_SESSIONS_DIR + '/' + FSessionID
  else
    Result := FSessionRoot;
end;

procedure TLWPTBuildSession.WriteLog(const APath, AOutput: string);
var
  LogDirectory: string;
  Bytes: TBytes;
begin
  LogDirectory := ExtractFileDir(APath);
  if not LongPathForceDirectories(LogDirectory)
    and not LongPathDirectoryExists(LogDirectory) then
    raise ELWPTError.CreateFmt('could not create session log directory %s',
      [LogDirectory]);
  { Committed-path write goes through the atomic helper (staged under the
    session root, atomic rename) — never a raw TFileStream — so an
    interrupted write cannot leave a truncated log.
    Byte-exact copy: the captured output must not be re-encoded. }
  SetLength(Bytes, Length(AOutput));
  if Length(AOutput) > 0 then
    Move(AOutput[1], Bytes[0], Length(AOutput));
  AtomicWriteBytes(APath, FSessionRoot, Bytes);
end;

procedure TLWPTBuildSession.WriteJobLog(const AName, AOutput: string);
begin
  WriteLog(JobLogPath(AName), AOutput);
end;

procedure TLWPTBuildSession.WriteCompilerProbeLog(const ARecord: string);
var
  Index: LongInt;
begin
  Index := InterlockedIncrement(FCompilerProbeCount);
  try
    WriteLog(FSessionRoot + ObservabilityLogsDirectory + 'probes/'
      + IntToStr(Index) + ObservabilityLogExtension, ARecord);
  except
    { Auxiliary diagnostics must preserve the probe's result and exception. }
  end;
end;

{ A job unit is what a later session supersedes: one build job's directory
  (jobs/<entry>-<mode>-<key>/, with its bin/, units/ and cache staging) or
  one program's directory below a ProgramJobsRoot
  (jobs/tests-<key>/<program-key>/). Job and program keys are stable for the
  same project, so the same unit in an inactive session of this sessions root
  holds an older build of the same entry or program. A failed session keeps
  its staging for diagnosis, and someone running that copy by hand would get
  the superseded binary without a warning. Remove it, keeping the older
  session's logs, failure detail and state. Live sessions (owner guard held,
  or not yet inactive by repair's own predicate) are never touched. The
  caller holds the project's build-coordination lock. Pruning is best
  effort: a unit that cannot be removed is left for the next finishing
  session or lwpt repair, and never changes the result of the run that
  finished. }
procedure TLWPTBuildSession.PruneSupersededJobs;
const
  SESSION_PATTERNS: array[0..1] of string = ('s-*', 'session-*');
var
  JobsRoot, OtherRoot, OtherJobs, ProgramJob, OtherIdentity: string;
  Jobs, Programs, Sessions: TLWPTDirectoryEntries;
  Units: TStringList;
  JobIndex, ProgramIndex, SessionIndex, UnitIndex, PatternIndex: Integer;

  function IsDirectoryEntry(const AEntry: TLWPTDirectoryEntry): Boolean;
  begin
    Result := ((AEntry.Attr and faDirectory) <> 0)
      and (AEntry.Name <> '.') and (AEntry.Name <> '..');
  end;

  { Report a session whose ownership could not be verified when it holds
    staging this session supersedes, because that staging stays runnable. }
  procedure ReportUnverified(const AReason: string);
  var
    Index: Integer;
    Target: string;
  begin
    for Index := 0 to Units.Count - 1 do
    begin
      Target := OtherJobs + '/' + Units[Index];
      try
        if not (LongPathDirectoryExists(Target)
          or IsDirSymlinkOrJunction(Target)) then Continue;
      except
        on Exception do;
      end;
      FCleanupWarnings.Add(Format('superseded staging %s was not removed '
        + 'because its session could not be verified as this project''s '
        + '(%s); run %s repair', [Target, AReason, PROGRAM_NAME]));
    end;
  end;

  procedure RemoveUnit(const AUnit: string);
  var
    Target, Reason: string;
  begin
    Target := OtherJobs + '/' + AUnit;
    Reason := '';
    try
      if Pos('/', AUnit) > 0 then
      begin
        ProgramJob := OtherJobs + '/' + ExtractFileDir(AUnit);
        if (not LongPathDirectoryExists(ProgramJob))
          or IsDirSymlinkOrJunction(ProgramJob) then Exit;
      end;
      if not (LongPathDirectoryExists(Target)
        or IsDirSymlinkOrJunction(Target)) then Exit;
      { WipeDir removes a linked unit as a link. }
      WipeDir(Target);
      { RemoveDir refuses a job root that still holds programs this session
        did not stage. }
      if Pos('/', AUnit) > 0 then LongPathRemoveDir(ProgramJob);
    except
      on E: Exception do Reason := E.Message;
    end;
    if LongPathDirectoryExists(Target) or IsDirSymlinkOrJunction(Target) then
    begin
      if Reason = '' then Reason := 'it could not be removed';
      FCleanupWarnings.Add(Format('superseded staging %s was not removed '
        + '(%s); run %s repair', [Target, Reason, PROGRAM_NAME]));
    end;
  end;

begin
  JobsRoot := FSessionRoot + '/jobs';
  if not LongPathDirectoryExists(JobsRoot) then Exit;
  if (not FDefaultSessionsRoot) and (not SessionRootIdentityMatches(
    FSessionsRoot, FProjectIdentity)) then
    Exit;
  Units := TStringList.Create;
  try
    Jobs := ListDirectoryEntries(JobsRoot, '*', faDirectory);
    for JobIndex := 0 to High(Jobs) do
    begin
      if not IsDirectoryEntry(Jobs[JobIndex]) then Continue;
      if FProgramJobs.IndexOf(Jobs[JobIndex].Name) < 0 then
      begin
        Units.Add(Jobs[JobIndex].Name);
        Continue;
      end;
      Programs := ListDirectoryEntries(JobsRoot + '/' + Jobs[JobIndex].Name,
        '*', faDirectory);
      for ProgramIndex := 0 to High(Programs) do
        if IsDirectoryEntry(Programs[ProgramIndex]) then
          Units.Add(Jobs[JobIndex].Name + '/' + Programs[ProgramIndex].Name);
    end;
    if Units.Count = 0 then Exit;
    for PatternIndex := Low(SESSION_PATTERNS) to High(SESSION_PATTERNS) do
    begin
      Sessions := ListDirectoryEntries(FSessionsRoot,
        SESSION_PATTERNS[PatternIndex], faDirectory);
      for SessionIndex := 0 to High(Sessions) do
      begin
        if not IsDirectoryEntry(Sessions[SessionIndex]) then Continue;
        if Sessions[SessionIndex].Name = FSessionID then Continue;
        OtherRoot := FSessionsRoot + '/' + Sessions[SessionIndex].Name;
        OtherJobs := OtherRoot + '/jobs';
        try
          if IsDirSymlinkOrJunction(OtherRoot)
            or IsDirSymlinkOrJunction(OtherJobs)
            or (not LongPathDirectoryExists(OtherJobs)) then Continue;
          { A sessions root can be shared through a link with another
            project, whose build-entry keys can match ours: only this
            project's own sessions are superseded. A record without an
            identity (an older LWPT wrote it) cannot be attributed, so it
            is retained and reported when it holds matching staging. }
          OtherIdentity := ReadSessionProjectIdentity(OtherRoot);
          if OtherIdentity = '' then
          begin
            ReportUnverified('it records no project identity');
            Continue;
          end;
          if OtherIdentity <> FProjectIdentity then Continue;
          if not SessionIsInactive(FSessionsRoot,
            Sessions[SessionIndex].Name) then Continue;
          for UnitIndex := 0 to Units.Count - 1 do
            RemoveUnit(Units[UnitIndex]);
          LongPathRemoveDir(OtherJobs);
        except
          { An unreadable session record retains that session; the sweep
            continues with the others and reports the retained staging. }
          on E: Exception do
          begin
            ReportUnverified(E.Message);
            Continue;
          end;
        end;
      end;
    end;
  finally
    Units.Free;
  end;
end;

procedure TLWPTBuildSession.Finish(ASuccess: Boolean; const ADetail: string);
var
  HasLogs: Boolean;
  Lines: TStringList;
  CoordinationLock: TLWPTPublicationLock;
begin
  if FFinished then Exit;
  { Pruning and a failed session's terminal state and guard release share
    one critical section under the lock repair also holds. Otherwise a
    failing session could finish its sweep, a passing session could skip it
    as live, and the failing session's executable, now superseded, would
    survive both. Retention therefore follows completion order. }
  CoordinationLock := nil;
  try
    try
      CoordinationLock := TLWPTPublicationLock.Create(
        BuildSessionLedgerLockPath(FProjectRoot));
    except
      on E: Exception do
      begin
        CoordinationLock := nil;
        if LongPathDirectoryExists(FSessionRoot + '/jobs') then
          FCleanupWarnings.Add(Format('superseded staging in older sessions '
            + 'was not checked (%s); run %s repair',
            [E.Message, PROGRAM_NAME]));
      end;
    end;
    if CoordinationLock <> nil then
      try
        PruneSupersededJobs;
      except
        on E: Exception do
          FCleanupWarnings.Add(Format('superseded staging in older sessions '
            + 'was not fully checked (%s); run %s repair',
            [E.Message, PROGRAM_NAME]));
      end;
    if ASuccess then
    begin
      { A passing session keeps no executable, so its own cleanup does not
        need the coordination lock. }
      FreeAndNil(CoordinationLock);
      { The guard lives beside session directories, so it remains observable
        while private compiler staging is removed on every platform.
        Stable job logs remain until lwpt repair reclaims the completed
        session. }
      HasLogs := LongPathDirectoryExists(FSessionRoot
        + ObservabilityLogsDirectory);
      WriteState('completing');
      if HasLogs then
      begin
        if LongPathDirectoryExists(FSessionRoot + '/jobs') then
          WipeDir(FSessionRoot + '/jobs');
        WriteState('completed');
      end
      else
        WipeDir(FSessionRoot);
      ReleaseOwnerGuard;
      if LongPathFileExists(FSessionOwnerGuardPath)
        and (not LongPathDeleteFile(FSessionOwnerGuardPath)) then
        raise ELWPTError.CreateFmt(
          'could not remove build session owner guard %s',
          [FSessionOwnerGuardPath]);
      FFinished := True;
      Exit;
    end;
    if ADetail <> '' then
    begin
      Lines := TStringList.Create;
      try
        Lines.Add(ADetail);
        AtomicWriteText(FSessionRoot + '/failure.txt', FSessionRoot, Lines);
      finally
        Lines.Free;
      end;
    end;
    WriteState('failed');
    ReleaseOwnerGuard;
    FFinished := True;
    {$IFDEF OBJECTSTORE_TESTING}
    if (CoordinationLock <> nil)
      and Assigned(SessionFinishBeforeCoordinationReleaseTestHook) then
      SessionFinishBeforeCoordinationReleaseTestHook(FSessionRoot);
    {$ENDIF}
  finally
    CoordinationLock.Free;
  end;
end;

function BuildOutputIdentity(const AOutput: string): string;
var
  OutputIdentity, ParentPath, ParentIdentity, OutputName: string;
begin
  OutputIdentity := ExpandFileName(AOutput);
  ParentPath := ExtractFileDir(OutputIdentity);
  if (ParentPath <> '') and (not EnsureDirectory(ParentPath)) then
    raise ELWPTError.CreateFmt(
      'could not create build output directory %s', [ParentPath]);
  ParentIdentity := FilesystemIdentity(ParentPath);
  if ParentIdentity = '' then ParentIdentity := ExpandFileName(ParentPath);
  OutputName := ExtractFileName(OutputIdentity);
  {$IFDEF MSWINDOWS}
  OutputName := LowerCase(OutputName);
  {$ENDIF}
  {$IFDEF DARWIN}
  OutputName := LowerCase(OutputName);
  {$ENDIF}
  Result := ParentIdentity + '/' + OutputName;
end;

function BuildPublicationLockPath(const ASessionsRoot, AOutput: string): string;
begin
  Result := ExcludeTrailingPathDelimiter(ASessionsRoot)
    + '/locks/' + Copy(TextHash(BuildOutputIdentity(AOutput)), 8, 64)
    + '.lock';
end;

constructor TLWPTPublicationGuards.Create(const AProjectRoot,
  ASessionsRoot, AOutput: string);
begin
  inherited Create;
  { A relocated session still shares the project lock with writers using
    other roots. Always take the project lock before the output lock. }
  FCoordinator := TLWPTPublicationLock.Create(
    BuildSessionLedgerLockPath(AProjectRoot), False, True);
  FOutput := TLWPTPublicationLock.Create(
    BuildPublicationLockPath(ASessionsRoot, AOutput), False, True);
end;

destructor TLWPTPublicationGuards.Destroy;
begin
  FOutput.Free;
  FCoordinator.Free;
  inherited Destroy;
end;

procedure TLWPTPublishedBuild.Remember(const AProjectRoot, ASessionsRoot,
  AOutput: string);
begin
  FProjectRoot := AProjectRoot;
  FSessionsRoot := ASessionsRoot;
  FOutput := AOutput;
  FIdentity := FilesystemIdentity(FOutput);
  FDigest := InputFileContent(FOutput, False, nil);
  if (FIdentity = '') or (FDigest = '') or (Pos('special:', FDigest) = 1)
     or IsDirSymlinkOrJunction(FOutput) then
    raise ELWPTError.Create('cannot identify published executable "' + FOutput + '"');
end;

function TLWPTPublishedBuild.AcquireLaunchGuard: TObject;
begin
  if FOutput = '' then
    raise ELWPTError.Create('no executable was published for --run');
  Result := TLWPTPublicationGuards.Create(FProjectRoot, FSessionsRoot, FOutput);
  try
    if IsDirSymlinkOrJunction(FOutput)
       or (FilesystemIdentity(FOutput) <> FIdentity)
       or (InputFileContent(FOutput, False, nil) <> FDigest) then
      raise ELWPTError.Create('published executable "' + FOutput
        + '" changed before launch. Rebuild and retry.');
  except
    Result.Free;
    raise;
  end;
end;

function PublishBuildArtifact(const AProjectRoot, ACandidatePath,
  ADestinationPath, AExpectedFingerprint, AManifestPath, ACfgPath,
  ALockPath, AModulesPath: string;
  const ARequest: TLWPTBuildPublicationRequest;
  const ASessionsRoot: string;
  const AReceipt: TLWPTPublishedBuild): TLWPTBuildPublicationResult;
var
  Guards: TLWPTPublicationGuards;
  CurrentFingerprint, PublicationSessionsRoot: string;
  Destination: string;
begin
  Destination := RootedPath(AProjectRoot, ADestinationPath);
  PublicationSessionsRoot := ASessionsRoot;
  if PublicationSessionsRoot = '' then
    PublicationSessionsRoot := RootedPath(AProjectRoot, BUILD_SESSIONS_DIR);
  Guards := TLWPTPublicationGuards.Create(AProjectRoot, PublicationSessionsRoot,
    Destination);
  try
    try
      CurrentFingerprint := CaptureBuildPublicationFingerprint(
        AProjectRoot, AManifestPath, ACfgPath, ALockPath, AModulesPath,
        ARequest);
    except
      on ELWPTParsedManifestChanged do Exit(bprStale);
    end;
    if CurrentFingerprint <> AExpectedFingerprint then
      Exit(bprStale);
    { The destination may be the running LWPT (self-hosted rebuild) or
      another live executable; see AtomicReplaceExecutable. Retired
      images are swept only below the project root, never through a
      redirected output directory. }
    if not TryBeginWatchPublication then Exit(bprStale);
    try
      if not AtomicReplaceExecutable(ACandidatePath, Destination,
        AProjectRoot) then
        raise ELWPTError.CreateFmt(
          'could not atomically publish "%s" to "%s"; the completed '
          + 'candidate remains private', [ACandidatePath, Destination]);
    finally
      EndWatchPublication;
    end;
    if Assigned(AReceipt) then
      AReceipt.Remember(AProjectRoot, PublicationSessionsRoot, Destination);
    Result := bprPublished;
  finally
    Guards.Free;
  end;
end;

procedure RepairBuildSessions(const AProjectRoot, ATemporaryRoot: string;
  out ARemoved, ARetained: Integer;
  out ATemporaryRootCleaned: Boolean);
var
  Root, SessionPath, SessionID, OwnerPath: string;
  LedgerLock: TLWPTPublicationLock;
  Roots: TStringList;
  ProjectIdentity: string;
  RootRequiresIdentity: Boolean;
  i: Integer;

  procedure ReclaimSessionPattern(const APattern: string);
  var
    Entries: TLWPTDirectoryEntries;
    EntryIndex: Integer;
  begin
    if RootRequiresIdentity
      and not SessionRootIdentityMatches(Root, ProjectIdentity) then Exit;
    Entries := ListDirectoryEntries(Root, APattern, faAnyFile);
    for EntryIndex := 0 to High(Entries) do
    begin
      if (Entries[EntryIndex].Attr and faDirectory) = 0 then Continue;
      SessionPath := Root + '/' + Entries[EntryIndex].Name;
      SessionID := Entries[EntryIndex].Name;
      if Copy(SessionID, 1, Length('.creating-')) = '.creating-' then
        Delete(SessionID, 1, Length('.creating-'));
      OwnerPath := SessionOwnerGuardPath(Root, SessionID);
      if not SessionIsInactive(Root, Entries[EntryIndex].Name) then
        Inc(ARetained)
      else
      begin
        if RootRequiresIdentity
          and not SessionRootIdentityMatches(Root, ProjectIdentity) then
          Exit;
        WipeDir(SessionPath);
        if LongPathFileExists(OwnerPath) then LongPathDeleteFile(OwnerPath);
        Inc(ARemoved);
      end;
    end;
  end;

  procedure ReclaimRoot(const ARoot: string;
    ARequireIdentity: Boolean);
  begin
    Root := ARoot;
    RootRequiresIdentity := ARequireIdentity;
    if not LongPathDirectoryExists(Root) then Exit;
    if RootRequiresIdentity
      and not SessionRootIdentityMatches(Root, ProjectIdentity) then Exit;
    ReclaimSessionPattern('s-*');
    { A process can crash between creating and publishing its visible
      session directory. The hidden creating form has the same state
      record, so repair can retain its live owner or reclaim the orphan. }
    ReclaimSessionPattern('.creating-s-*');
    { Sessions left behind by binaries that used the long pre-compaction
      slug ('session-<pid>-<datetime>-...') remain reclaimable. }
    ReclaimSessionPattern('session-*');
    ReclaimSessionPattern('.creating-session-*');
  end;
begin
  ARemoved := 0;
  ARetained := 0;
  ATemporaryRootCleaned := False;
  ProjectIdentity := BuildSessionProjectIdentity(AProjectRoot);
  LedgerLock := TLWPTPublicationLock.Create(
    BuildSessionLedgerLockPath(AProjectRoot));
  Roots := TStringList.Create;
  try
    { Ledger publication stages through the project temporary root while
      holding this same lock. Serialize repair's residue sweep with that
      writer so a live atomic ledger update cannot lose its staged file. }
    if (ATemporaryRoot <> '') and LongPathDirectoryExists(ATemporaryRoot) then
    begin
      WipeDir(ATemporaryRoot);
      ATemporaryRootCleaned := True;
    end;
    ReclaimRoot(RootedPath(AProjectRoot, BUILD_SESSIONS_DIR), False);
    LoadSessionRootLedger(AProjectRoot, ProjectIdentity, Roots);
    for i := 0 to Roots.Count - 1 do
      if SessionRootIdentityMatches(Roots[i], ProjectIdentity) then
        ReclaimRoot(Roots[i], True);
  finally
    Roots.Free;
    LedgerLock.Free;
  end;
end;

procedure RepairBuildSessions(const AProjectRoot: string;
  out ARemoved, ARetained: Integer);
var
  TemporaryRootCleaned: Boolean;
begin
  RepairBuildSessions(AProjectRoot, '', ARemoved, ARetained,
    TemporaryRootCleaned);
end;

var
  CriticalSectionIndex: Integer;

initialization
  for CriticalSectionIndex := Low(PublicationCriticalSections)
    to High(PublicationCriticalSections) do
    InitCriticalSection(PublicationCriticalSections[CriticalSectionIndex]);
  InitCriticalSection(LiveSessionCriticalSection);
  LiveSessionIDs := TStringList.Create;

finalization
  for CriticalSectionIndex := Low(PublicationCriticalSections)
    to High(PublicationCriticalSections) do
    DoneCriticalSection(PublicationCriticalSections[CriticalSectionIndex]);
  FreeAndNil(LiveSessionIDs);
  DoneCriticalSection(LiveSessionCriticalSection);

end.

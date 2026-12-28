{ LWPT.Core — project identity, error hierarchy, and shared helpers. }
unit LWPT.Core;

{$I Shared.inc}
{$J-}
{$modeswitch nestedcomments+}

{$IF DEFINED(ENDIAN_LITTLE) AND
  ((DEFINED(LINUX) AND DEFINED(CPUAARCH64)) OR
   (DEFINED(UNIX) AND NOT DEFINED(DARWIN) AND DEFINED(CPUX86_64)))}
  {$DEFINE LWPT_SHA256_INSTRUCTIONS}
{$ENDIF}

interface

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  Classes,
  SysUtils,

  TOML;

const
  PROGRAM_NAME    = 'lwpt';
  PROJECT_NAME    = 'LWPT';
  {$I Version.inc}

  MANIFEST_FILE = PROGRAM_NAME + '.toml';
  LOCKFILE      = PROGRAM_NAME + '.lock';
  CFG_FILE      = PROGRAM_NAME + '.cfg';

  LWPT_DIR      = '.' + PROGRAM_NAME;
  MODULES_DIR   = LWPT_DIR + '/modules';
  ARCHIVES_DIR  = LWPT_DIR + '/archives';
  DEPENDENCY_ARCHIVE_SUFFIX = '.tar.gz';
  TMP_DIR       = LWPT_DIR + '/tmp';
  PATCH_EDITS_DIR = LWPT_DIR + '/edits';
  INSTALL_LOCK  = LWPT_DIR + '/install.lock';

  GITIGNORE_LINE = LWPT_DIR + '/tmp/';

  PROCESS_OUTPUT_BUFFER_SIZE = 4096;
  TREE_HASH_PATH_SEPARATOR = '/';
  TREE_HASH_BYTE_NUL = 0;
  TREE_HASH_BYTE_CR = 13;
  TREE_HASH_BYTE_LF = 10;

  PLACEHOLDER_USER       = '{user}';
  PLACEHOLDER_REPOSITORY = '{repository}';
  PLACEHOLDER_REF        = '{ref}';

type
  ELWPTError = class(Exception)
  public
    Operation: string;
    Recovery: string;
  end;
  EFetchError       = class(ELWPTError);
  EVerifyError      = class(ELWPTError);
  EExtractError     = class(ELWPTError);
  ELockfileError    = class(ELWPTError);
  EManifestError    = class(ELWPTError);
  EConcurrencyError = class(ELWPTError);

  TStringArray = array of string;
  TSHA256Progress = procedure of object;

{$IFDEF INSTALL_TESTING}
{ Value of the <PROJECT_NAME>_TEST_<AName> environment variable. Exists only
  in a test build (ADR-0044): every fault-injection branch that reads it is
  compiled only under INSTALL_TESTING, so a release binary contains neither
  the branch nor the variable name. }
function  TestSeamValue(const AName: string): string;
{$ENDIF}
function  FPCExecutable: string;
procedure AddEnvUnitPathParameters(AParameters: TStrings);
{ Project-relative and home-relative paths in dependency declarations
  and redirected toolkit storage share the same resolution rules. }
function  ResolveStoragePath(const AProjectRoot, APath: string): string;
function  NativePath(const APath: string): string;
function  ProjectRelativePath(const AProjectRoot, APath: string): string;
function  SanitisePathSegment(const AValue: string): string;
procedure AppendRawBytes(var ADestination: string; const ABuffer;
  const ACount: Integer);
procedure AppendStrings(var ADestination: TStringArray;
  const AValues: array of string);

function  TomlEscape(const S: string): string;
function  TomlGet(ANode: TTOMLNode; const AKey: string): TTOMLNode;
function  TomlIsString(ANode: TTOMLNode): Boolean;
function  TomlIsInt(ANode: TTOMLNode): Boolean;
function  TomlIsTable(ANode: TTOMLNode): Boolean;
function  TomlIsArray(ANode: TTOMLNode): Boolean;
function  TomlStr(ANode: TTOMLNode; const AKey, ADefault: string): string;
function  TomlInt(ANode: TTOMLNode; const AKey: string; ADefault: Int64): Int64;

function  MatchPathGlob(const APath, APattern: string): Boolean;
function  CanonicalPathGlob(const AGlob: string): string;
procedure CanonicalizePathGlobs(var AGlobs: TStringArray);

{ Long-path-safe filesystem primitives (#347). Toolkit state nests 64-hex
  names (registry proofs, rollback copies of modules and proofs), so a deep
  checkout passes the Win32 MAX_PATH ceiling of 260 characters that the
  plain-path Win32 APIs, and every FPC RTL file routine built on them,
  enforce. On Windows each primitive addresses its path by the
  extended-length spelling from WindowsExtendedPath (`\\?\C:\...`, or
  `\\?\UNC\server\share\...`), which the W APIs accept up to 32,767
  characters; relative paths are first made absolute against the current
  directory, exactly as Win32 would resolve them. On Unix each delegates to
  the SysUtils routine of the same name, except where that routine would
  split a name at a backslash. The atomic helpers below
  and the install transaction use only these for project-owned state. }
type
  TLWPTDirectoryEntry = record
    Name: string;
    { SysUtils fa* bits and size, as SysUtils.FindFirst reports them. }
    Attr: LongInt;
    Size: Int64;
  end;
  TLWPTDirectoryEntries = array of TLWPTDirectoryEntry;
  { A file's last-write time as whole seconds since the Unix epoch (negative
    before 1970) plus the nanoseconds within that second (always 0 to
    999,999,999). The two parts are compared separately, never folded into
    one count, so every time a filesystem can record stays in range. }
  TLWPTModificationStamp = record
    Seconds: Int64;
    Nanoseconds: Int64;
  end;

{ SysUtils.FileExists / DirectoryExists: links are followed, so a dangling
  link is neither. }
function  LongPathFileExists(const APath: string): Boolean;
function  LongPathDirectoryExists(const APath: string): Boolean;
function  LongPathCreateDir(const APath: string): Boolean;
{ SysUtils.ForceDirectories, including its EInOutError for an empty path.
  Only '/' separates directories on Unix. }
function  LongPathForceDirectories(const APath: string): Boolean;
function  LongPathDeleteFile(const APath: string): Boolean;
function  LongPathRemoveDir(const APath: string): Boolean;
{ SysUtils.FileAge: the DOS timestamp of a file's last write, or -1 for a
  missing path or a directory. }
function  LongPathFileAge(const APath: string): LongInt;
{ The last-write time of the file APath at the filesystem's own resolution.
  Unix: stat's st_mtime and its nanosecond field (links followed, as
  SysUtils.FileAge does). Windows: the raw UTC ftLastWriteTime of the entry
  itself (as SysUtils.FileAge reads it), 100-nanosecond ticks since 1601,
  without FileAge's local-time and 2-second DOS conversion. False, with a
  zero AStamp, for a missing path or a directory. FileAge's whole-second
  (Unix) and 2-second (Windows) ticks make two writes in one tick
  indistinguishable; this keeps their order wherever the filesystem
  records it. }
function  LongPathModificationStamp(const APath: string;
  out AStamp: TLWPTModificationStamp): Boolean;
{ Negative when A is earlier than B, zero when equal, positive when later. }
function  CompareModificationStamps(const A,
  B: TLWPTModificationStamp): Integer;
{ SysUtils.RenameFile: never replaces an existing destination on Windows. }
function  LongPathRenameFile(const AOldPath, ANewPath: string): Boolean;
{ APath ending in a separator, ready to take the name of an entry. A Unix
  name may contain or end in a backslash, which the RTL's
  IncludeTrailingPathDelimiter takes for a separator there too. }
function  DirectoryPrefix(const APath: string): string;
{ The entries of ADirectory whose names match AMask, with the attributes
  SysUtils.FindFirst(<dir>/<mask>, AAttr) reports, minus '.' and '..'.
  Names are the filesystem's own: FindFirst drops the part of a Unix name
  before its last backslash. On Unix the mask matches byte by byte and in
  exact case.
  An empty ADirectory means the current directory. Empty when the directory
  is missing or cannot be enumerated. The snapshot is taken before the
  caller acts, so deleting while iterating is safe. }
function  ListDirectoryEntries(const ADirectory, AMask: string;
  const AAttr: LongInt): TLWPTDirectoryEntries;
{$IFDEF MSWINDOWS}
{ The extended-length spelling of APath. The ordinary Win32 parse
  (GetFullPathNameW) runs first, so the result names what the ordinary path
  names: relative and root-relative paths resolve against the current
  directory (drive or UNC), '.', '..', doubled separators and trailing dots
  and spaces fold, and a trailing separator is kept. A fully qualified drive
  or UNC result gains `\\?\` or `\\?\UNC\`; a reserved device name stays
  in the device namespace (`\\.\NUL`); anything else is returned as parsed.
  An already-extended or device-namespace input is returned unchanged and
  '' stays ''. }
function  WindowsExtendedPath(const APath: string): UnicodeString;
{$ENDIF}

type
  { A False result leaves an empty file for the caller's pruning pass.
    Path checks and file opens still happen. File links always copy. }
  TLWPTCopyContents = function(const ARelative: string): Boolean of object;

function  CopyFileContent(const ASrc, ADst: string): Boolean;
function  PathContains(const AParent, AChild: string): Boolean;
{ True when both paths resolve to the same filesystem object. }
function  PathsReferToSameObject(const A, B: string): Boolean;
function  HasMultipleFileLinks(const APath: string): Boolean;
{$IF DEFINED(BSD) AND NOT DEFINED(DARWIN)}
{ A move that must not replace a file gives it both names for a moment here.
  If the process stopped then, remove the temporary name beside APath. }
procedure RemoveLeftoverName(const APath: string);
{$ENDIF}
function  ResolvedDirectory(const ADirectory: string): string;
{ Resolve the deepest existing directory without creating any missing
  output parents. Preserve the final filename, which can be replaced. }
function  ResolvedOutputPath(const APath, AContext: string): string;
function  IsDirSymlinkOrJunction(const APath: string): Boolean;
procedure CopyDirTree(const ASrc, ADst: string;
  const ACopyContents: TLWPTCopyContents = nil);
const
  TmpPathDelimiter = '.';
  TmpPathExtension = '.tmp';
  RollbackMarkerSuffix = '.rollback';
  { Prefix of old executable images retired by AtomicReplaceExecutable. }
  RetiredExecutablePrefix = '.' + PROGRAM_NAME + '-retired-';

function  MakeTmpPath(const ATmpRoot, AHint: string): string;
{ Recognize this process's staging files during observation, never for deletion. }
function  IsOwnTempName(const AName: string): Boolean;
function  MakeSiblingTmpPath(const APath, ATag: string): string;
procedure WipeDir(const APath: string);
function  AtomicMoveFile(const ASrc, ADst: string): Boolean;
{ Like AtomicMoveFile, but compare the previous file immediately before
  each replacement attempt, including the destination-side copy. }
function  AtomicMoveFileIfUnchanged(const ASrc, ADst, APreviousHash: string;
  out AChanged: Boolean; const ARequireAbsent: Boolean = False): Boolean;
{$IFDEF UNIX}
{ The error of a failed FpOpenDir, or of FindFirst, which calls it. Free
  Pascal records -1 on the BSDs when a directory cannot be opened. Opening it
  again gives the error. }
function  OpenDirectoryError(const ADirectory: string): cint;
{ Unix directory-relative operations shared by the registry and scaffold.
  Like openat, these C calls report failure through the C library's errno. }
function  MakeDirectoryAt(ADirectory: cint; APath: PChar; AMode: mode_t): cint;
  cdecl; external 'c' name 'mkdirat';
function  UnlinkAt(ADirectory: cint; APath: PChar; AFlags: cint): cint;
  cdecl; external 'c' name 'unlinkat';
function  RenameAt(AFrom: cint; AName: PChar; ATo: cint; ATarget: PChar): cint;
  cdecl; external 'c' name 'renameat';
{ Callers compare this status with FpFStat's, so both must fill the same
  record. On 32-bit Linux, glibc lays out its record differently from the
  kernel's, which Free Pascal declares. FreeBSD 12 changed its record, and
  Free Pascal 3.2.2 declares the earlier one. There this asks the kernel. }
function  StatusAt(ADirectory: cint; AName: PChar; var AInfo: BaseUnix.Stat;
  AFlags: cint): cint;
  {$IF NOT DEFINED(FREEBSD) AND (NOT DEFINED(LINUX) OR DEFINED(CPU64))}
  cdecl; external 'c' name 'fstatat';
  {$ENDIF}
{ Unlike the direct C calls, this wrapper reports errors via FpGetErrNo. }
function  RenameExclusiveAt(AFrom: LongInt; AName: PChar; ATo: LongInt; ATarget: PChar): Boolean;
{$ENDIF}
{ Same-volume file or directory creation with no overwrite window. }
function  AtomicCreatePath(const ASrc, ADst: string): Boolean;
{ Replace a patch and check the bytes actually displaced by the rename.
  Preserve a conflicting editor save even if it arrived during handoff. }
function  ReplaceAuthoredPatch(const ASrc, ADst, AExpectedHash: string;
  out AChanged: Boolean; const ARecovery: Boolean = False): Boolean;
function  AtomicMoveDir(const ASrc, ADst: string): Boolean;
{ For an authored file, journal the hash of the proposed publication.
  Both live rollback and crash recovery preserve a later editor save. }
function  AtomicRetainPath(const APath, ATmpRoot, AHint: string;
  out ABackupPath: string; const APublishedHash: string = ''): Boolean;
function  AtomicRestorePath(const ABackupPath, ADestination: string): Boolean;
function  AtomicRemovePath(const APath: string): Boolean;
{ Read the destination only after validating the marker and retained bytes.
  Authored files also carry the digest of the intended publication. }
function  AtomicRetainedDestination(const ABackupPath: string;
  out AAuthored: Boolean): string;
procedure AtomicDiscardRetainedPath(const ABackupPath: string);
function  AtomicReplaceFile(const ASrc, ADst: string): Boolean;
{ AtomicReplaceFile for a published executable image that a running process
  may still map (the self-hosted `lwpt build` replaces the binary running it).
  Windows refuses to delete a mapped image, so after a committed replacement
  an undeletable old image is renamed to a retired-image sibling and the
  replacement still succeeds; each later executable replacement in that
  directory, and `lwpt repair`, removes retired images no longer in use.
  The sweep runs only where RetiredExecutableSweepAllowed(AOwnerRoot, ...)
  holds for the destination directory. Identical to AtomicReplaceFile on
  Unix. }
function  AtomicReplaceExecutable(const ASrc, ADst,
  AOwnerRoot: string): Boolean;
{ True for names only AtomicReplaceExecutable produces for retired images. }
function  IsRetiredExecutableName(const AName: string): Boolean;
{ A retired-image sweep deletes by name alone, so it is allowed only in an
  existing directory that lies lexically inside AOwnerRoot and that LWPT
  reaches without following a link: no component from AOwnerRoot down to
  ADirectory, inclusive, may be a symlink or junction. The owner root itself
  is the caller's trust anchor. }
function  RetiredExecutableSweepAllowed(const AOwnerRoot,
  ADirectory: string): Boolean;
{ Delete every retired executable image in ADirectory that is no longer in
  use; returns the removed count and reports those still in use. Links are
  never followed or removed, and a directory refused by
  RetiredExecutableSweepAllowed is left untouched. }
function  RemoveRetiredExecutables(const AOwnerRoot, ADirectory: string;
  out ARetained: Integer): Integer;
procedure AtomicWriteText(const ADst: string; const ATmpRoot: string; const AContent: TStringList);
procedure AtomicWriteBytes(const ADst, ATmpRoot: string; const ABytes: TBytes);

{ Process-handle inheritance protection. FPC cannot restrict a spawn to an
  explicit descriptor or handle list, and on Unix its TFileStream opens take
  a flock() (shared for reads, exclusive for creates) on descriptors without
  close-on-exec. A child forked while such a descriptor is open shares its
  lock: for its whole life without close-on-exec, and until its exec even
  with it. Later non-blocking share-mode opens of that file then fail with
  EAGAIN. Toolkit state therefore opens through the helpers below: they take
  no flock (LWPT coordinates with explicit fcntl locks and atomic renames),
  and they open and mark each descriptor close-on-exec under the same guard
  every managed and unmanaged spawn holds. The guard covers only that step;
  all I/O happens after it is released. A spawn holds it until the parent's
  ends of the new child's pipes are close-on-exec too: FPC's TProcess creates
  them inheritable on Unix, and a later child holding a copy of a stdin write
  end keeps that stdin from reaching end-of-file. Begin/End calls must be
  paired. }
procedure BeginProcessHandleSetup;
procedure EndProcessHandleSetup;

type
  { Owns its handle. On Unix the descriptor is close-on-exec and carries no
    flock share-mode lock; on Windows the handle is non-inheritable and keeps
    TFileStream's share modes, except as OpenProtectedFileStream describes
    for shared reads. }
  TLWPTProtectedFileStream = class(THandleStream)
  private
    { Only regular files are eligible for payload omission. On Unix,
      remember what the existing descriptor check established. }
    {$IFDEF UNIX}
    FRegular: Boolean;
    {$ENDIF}
    function RegularFile: Boolean;
  public
    destructor Destroy; override;
  end;

const
  { Bounds how long a Windows shared read retries a sharing violation. }
  PROTECTED_READ_SHARING_RETRY_MILLISECONDS = 1000;

{ TFileStream.Create equivalent for toolkit state. AMode takes the same
  fmCreate / fmOpenRead / fmOpenWrite / fmOpenReadWrite values; Unix ignores
  share flags. Raises EFCreateError or EFOpenError.
  A shared read (fmOpenRead or fmShareDenyNone) on Windows shares read,
  write, and delete access, as a Unix descriptor does. FPC's
  fmShareDenyNone shares only read and write, so it conflicts with the
  delete access an atomic replacement holds: the write-through rename keeps
  its handle open while the new file is already visible, and ReplaceFileW
  refuses to replace a file that a reader holds without delete sharing.
  Such a read also retries ERROR_SHARING_VIOLATION and delete-pending
  ERROR_ACCESS_DENIED (STATUS_DELETE_PENDING) for up to
  PROTECTED_READ_SHARING_RETRY_MILLISECONDS before it fails. }
function  OpenProtectedFileStream(const APath: string;
  const AMode: Word): TLWPTProtectedFileStream;
{ Replaces AStrings with the file's lines through OpenProtectedFileStream. }
procedure LoadProtectedStrings(const AStrings: TStrings; const APath: string);
{$IFDEF MSWINDOWS}
const
  StatusDeletePending = LongWord($C0000056);
  StatusFileIsADirectory = LongWord($C00000BA);

function  SetWindowsFileInformation(AFile: THandle; AClass: LongWord;
  AInfo: Pointer; ASize: LongWord): LongBool; stdcall; external 'kernel32'
  name 'SetFileInformationByHandle';
function  MarkFileForRemoval(const AHandle: THandle): Boolean;
{ Returns the calling thread's latest NTSTATUS from ntdll.dll, or 0 when
  unavailable. Call immediately after a failing Windows API call. }
function  LastWindowsNtStatus: LongWord;
{ Opens AWidePath for reading with read, write, and delete sharing, retrying
  ERROR_SHARING_VIOLATION and delete-pending ERROR_ACCESS_DENIED up to
  PROTECTED_READ_SHARING_RETRY_MILLISECONDS. AExtraFlags are ORed into
  CreateFileW's dwFlagsAndAttributes (for example FILE_FLAG_OPEN_REPARSE_POINT).
  On failure returns INVALID_HANDLE_VALUE with AErrorCode, ANtStatus, and
  GetLastError set. }
function  OpenSharedReadHandleStatus(const AWidePath: UnicodeString;
  const APath: string; out AErrorCode, ANtStatus: LongWord;
  const AExtraFlags: LongWord = 0): THandle;
{$ENDIF}
{$IFDEF UNIX}
{ FpOpen equivalent for lock and marker files. Returns -1, leaving errno set,
  when the open or the close-on-exec protection fails. }
function  OpenProtectedDescriptorAt(const ADirectory: LongInt;
  const APath: string; const AFlags: LongInt;
  const APermissions: LongInt = &600): LongInt;
function  OpenProtectedDescriptor(const APath: string; const AFlags: LongInt;
  const APermissions: LongInt = &600): LongInt;
{$ENDIF}

{$IFDEF OBJECTSTORE_TESTING}
type
  TLWPTProtectedOpenTestHook = procedure(const APath: string);
  TLWPTProtectedDescriptorTestHook = procedure(const APath: string;
    const ADescriptor: LongInt);

var
  { Test-only: runs inside the inheritance guard after the open and before
    close-on-exec protection. Production code must leave it nil. }
  ProtectedOpenBeforeProtectionTestHook: TLWPTProtectedOpenTestHook;
  { Test-only: runs inside the guard once a Unix descriptor is protected, so
    a test can inspect its close-on-exec flag. Production must leave it nil. }
  ProtectedOpenAfterProtectionTestHook: TLWPTProtectedDescriptorTestHook;
  { Test-only observation: incremented, atomically, each time a Windows
    shared read retries an open that failed with a sharing violation. }
  ProtectedReadSharingRetries: LongInt = 0;
  { Test-only: when set, a Windows shared read calls it on the reading
    thread after each sharing-violation failure and before it sleeps, so a
    test can release the conflicting handle at exactly that point.
    Production code must leave it nil. }
  ProtectedReadSharingRetryTestHook: TLWPTProtectedOpenTestHook;

type
  { phfContended: the thread's non-blocking attempt failed because another
    thread held the guard, and the thread is now blocked waiting for it.
    phfHeld: the thread holds the guard now. phfEntered: the thread has held
    it at least once since the last reset. }
  TLWPTProcessHandleSetupFlag = (phfContended, phfHeld, phfEntered);
  TLWPTProcessHandleSetupFlags = set of TLWPTProcessHandleSetupFlag;

{ Test-only observation of the inheritance guard per thread. }
procedure ResetProcessHandleSetupObservation;
function  ObserveProcessHandleSetup(
  const AThreadID: TThreadID): TLWPTProcessHandleSetupFlags;
{$ENDIF}

type
  TSHA256Digest = array[0..31] of Byte;
  { Incremental SHA-256 state. On Windows the context owns a native handle,
    so do not copy it and discard any initialized context left unfinished. }
  TSHA256Context = record
    {$IF DEFINED(DARWIN)}
    { CC_SHA256_CTX from <CommonCrypto/CommonDigest.h>. }
    Count: array[0..1] of UInt32;
    Hash: array[0..7] of UInt32;
    Words: array[0..15] of UInt32;
    {$ELSEIF DEFINED(MSWINDOWS)}
    Hash: Pointer;
    {$ELSE}
    State: array[0..7] of Cardinal;
    Buffer: array[0..63] of Byte;
    BufferLength: Integer;
    TotalLength: QWord;
    {$IFDEF LWPT_SHA256_INSTRUCTIONS}
    UseInstructions: Boolean;
    {$ENDIF}
    {$ENDIF}
  end;

{$IFDEF MSWINDOWS}
{ Releases an initialized or zeroed context without producing a digest. }
procedure SHA256Discard(var AContext: TSHA256Context);
{$ENDIF}
procedure SHA256Init(var AContext: TSHA256Context);
procedure SHA256Update(var AContext: TSHA256Context; const AData;
  const ACount: SizeInt);
procedure SHA256Final(var AContext: TSHA256Context;
  out ADigest: TSHA256Digest);
function  SHA256DigestHex(const ADigest: TSHA256Digest): string;
function  SHA256BytesPrefixed(const ABytes: TBytes): string;
function  SHA256Hex(const AData: TBytes): string;
function  SHA256Stream(AStream: TStream;
  AProgress: TSHA256Progress = nil): string;
function  SHA256File(const APath: string): string;
{$IF (DEFINED(DARWIN) OR DEFINED(MSWINDOWS)) AND DEFINED(OBJECTSTORE_TESTING)}
threadvar
  { Native hashes on the calling test thread. }
  NativeSHA256Count: SizeInt;
  NativeSHA256StreamCount: SizeInt;
  {$IFDEF MSWINDOWS}
var
  { Live Windows handles across threads, including handed-off uploads. }
  NativeSHA256ActiveCount: LongInt;
  {$ENDIF}
{$ENDIF}
{$IF DEFINED(LWPT_SHA256_INSTRUCTIONS) AND DEFINED(OBJECTSTORE_TESTING)}
threadvar
  { Test-only override for newly initialized contexts on the calling thread. }
  SHA256ForcePortable: Boolean;
  SHA256InstructionBlocks: SizeInt;
{$ENDIF}
function  CanonicalTreeHashPath(const APath: string;
  const ASourceDelimiter: Char): string;
function  NormalizeTreeHashContent(const ABytes: TBytes): TBytes;

const
  { The framed tree digest (ADR-0052). The algorithm name is both the lock
    value's prefix and, with one trailing NUL, the stream's magic. It is a
    wire constant, not a program-name literal (ADR-0001). }
  TREE_DIGEST_ALGORITHM = 'sha256-tree2';
  TREE_DIGEST_PREFIX = TREE_DIGEST_ALGORITHM + ':';
  { Files are read in chunks of this size. The digest does not depend on
    it. }
  TREE_DIGEST_CHUNK_BYTES = 64 * 1024;
  TREE_DIGEST_FILE_RECORD = $01;

type
  { What a tree walk found below a module root. Directories are walked, not
    listed. }
  TTreeEntryKind = (tekFile, tekFileLink, tekDirectoryLink, tekDanglingLink);

{ Fold-order comparator for tree paths: ASCII case-insensitive,
  byte-wise, shorter first, ordinal tiebreak. }
function  TreeHashPathCompare(AList: TStringList;
  AIndex1, AIndex2: Integer): Integer;
{ SHA-256 of NormalizeTreeHashContent(the stream's remaining bytes), computed
  in one pass of TREE_DIGEST_CHUNK_BYTES reads with a raw and a normalized
  context; ASize is the normalized length. Nothing is buffered beyond one
  chunk. }
function  TreeContentDigest(AStream: TStream; out ASize: Int64): TSHA256Digest;
{ `sha256-tree2:<hex>` of the directory ADirectory (ADR-0052). Raises
  EVerifyError for a missing directory, and for a path that is not
  well-formed UTF-8 (or, on Windows, well-formed UTF-16). }
function  HashTree(const ADirectory: string): string;
{ True for `sha256-tree2:` followed by 64 lowercase hex digits. }
function  IsTreeDigest(const AValue: string): Boolean;
{ Strict UTF-8: no overlong forms, no surrogates, nothing above U+10FFFF, no
  NUL. }
function  IsWellFormedTreePath(const APath: RawByteString): Boolean;
{ Width of a non-ASCII UTF-8 sequence, or zero for an invalid lead or sequence. }
function  UTF8CharacterLength(const AValue: string; const AIndex: Integer): Integer;
{ Printable ASCII kept, every other byte as \xHH. }
function  EscapeTreePath(const APath: RawByteString): string;
{ Strict UTF-16 to UTF-8: an unpaired surrogate fails, it is never replaced
  with U+FFFD. Pure Pascal, so it is tested on every platform. }
function  StrictUTF16ToUTF8(const AName: UnicodeString;
  out AUTF8: RawByteString): Boolean;
{ Code units outside printable ASCII as \uXXXX. }
function  EscapeUTF16Name(const AName: UnicodeString): string;
{ Every entry below ADirectory as its canonical UTF-8 relative path, with
  Ord(TTreeEntryKind) in Objects. Directory links are listed, never
  followed. Raises like HashTree for a malformed name. }
procedure CollectTreeEntries(const ADirectory: string; AEntries: TStringList);
{ The escaped relative path of the first link (file link, directory link,
  junction, or dangling link) below ADirectory in digest order, '.' when
  ADirectory itself is one, or ''. }
function  FindTreeLink(const ADirectory: string): string;

const
  { The only lock schema accepted by this CLI. }
  LOCKFILE_SCHEMA_VERSION = 4;
  LOCKFILE_RECOVERY_ADVICE = 'Restore a complete lock. Moving it aside and '
    + 'running "' + PROGRAM_NAME + ' install" may select different versions.';

function  LockCommitAdvice(const ACfgFile: string): string;
{ Read one supported lock document from disk or from a planned edit.
  The caller owns the result. Missing package and registry tables are
  empty. Present tables and their entries must be tables. }
function  ReadLockfileDocument(const APath: string;
  const ASnapshot: TStream = nil): TTOMLNode;

{ Appends every entry of the process environment to ATarget, safe to call
  from concurrent threads. The RTL's GetEnvironmentVariableCount lazily
  initialises a shared global without synchronisation (FPC_EnvCount in
  rtl/objpas/sysutils/osutil.inc, FPC 3.2.2) and counts upward in that
  global; a thread sweeping while another thread runs the first-ever count
  can read a partial value and silently truncate its copy. That truncation
  is how parallel build jobs handed their first compiler children an
  environment missing the trailing entries. The sweep therefore runs once,
  under a lock, into a process-lifetime snapshot that every caller copies.
  Whoever removes a variable from the process environment also calls
  ForgetProcessEnvironment. }
procedure AppendProcessEnvironment(const ATarget: TStrings);
{ Removes AName from the snapshot that AppendProcessEnvironment copies. }
procedure ForgetProcessEnvironment(const AName: string);

{ One terminal-safe line of at most AMaximumLength characters. The value is
  read as UTF-8: C0 controls and DEL become spaces, while C1 control code
  points (U+0080..U+009F, which some terminals treat like ESC sequences) and
  bytes that are not well-formed UTF-8 become '?'. Truncation keeps whole
  characters and fits the trailing '...' inside the limit. }
function BoundedSingleLine(const AValue: string;
  const AMaximumLength: Integer): string;

{$IFDEF UNIX}
{ APath with every link along it resolved (realpath(3)), or '' when it
  cannot be resolved, for example because it does not exist. }
function ResolvedRealPath(const APath: string): string;
{$ENDIF}

implementation

uses
  {$IFDEF UNIX}
  {$IF DEFINED(LINUX) OR DEFINED(FREEBSD)}
  Syscall,
  {$ENDIF}
  InitC
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Windows
  {$ENDIF};

{$IFDEF MSWINDOWS}
const
  MOVEFILE_WRITE_THROUGH_LWPT = $00000008;
  MOVEFILE_DELAY_UNTIL_REBOOT_LWPT = $00000004;
  ERROR_UNABLE_TO_MOVE_REPLACEMENT_2_LWPT = 1177;
  FSCTL_GET_REPARSE_POINT_LWPT = $000900A8;
  FSCTL_SET_REPARSE_POINT_LWPT = $000900A4;
  FILE_FLAG_OPEN_REPARSE_POINT_LWPT = $00200000;
  FILE_FLAG_BACKUP_SEMANTICS_LWPT = $02000000;
  MAX_REPARSE_DATA_BUFFER_SIZE_LWPT = 16 * 1024;

function LWPTReplaceFileW(AReplacedFileName, AReplacementFileName,
  ABackupFileName: PWideChar; AReplaceFlags: LongWord;
  AExclude, AReserved: Pointer): LongBool; stdcall;
  external 'kernel32.dll' name 'ReplaceFileW';
{$ENDIF}

var
  TmpPathCounter: LongInt;
  TmpPathStartedAt: Int64;
  ProcessEnvironmentSnapshot: TStringList = nil;
  ProcessEnvironmentCriticalSection: TRTLCriticalSection;
  ProcessHandleSetupCriticalSection: TRTLCriticalSection;

procedure AppendProcessEnvironment(const ATarget: TStrings);
var
  Entry: string;
  EnvironmentIndex: Integer;
begin
  EnterCriticalSection(ProcessEnvironmentCriticalSection);
  try
    if not Assigned(ProcessEnvironmentSnapshot) then
    begin
      ProcessEnvironmentSnapshot := TStringList.Create;
      for EnvironmentIndex := 1 to GetEnvironmentVariableCount do
      begin
        { The RTL keeps its first count when a variable is removed later. }
        Entry := GetEnvironmentString(EnvironmentIndex);
        if Entry <> '' then ProcessEnvironmentSnapshot.Add(Entry);
      end;
    end;
    ATarget.AddStrings(ProcessEnvironmentSnapshot);
  finally
    LeaveCriticalSection(ProcessEnvironmentCriticalSection);
  end;
end;

procedure ForgetProcessEnvironment(const AName: string);
var
  EnvironmentIndex: Integer;
  Prefix: string;
begin
  EnterCriticalSection(ProcessEnvironmentCriticalSection);
  try
    if not Assigned(ProcessEnvironmentSnapshot) then Exit;
    for EnvironmentIndex := ProcessEnvironmentSnapshot.Count - 1 downto 0 do
    begin
      Prefix := Copy(ProcessEnvironmentSnapshot[EnvironmentIndex], 1,
        Length(AName) + 1);
      if {$IFDEF MSWINDOWS}SameText(Prefix, AName + '='){$ELSE}Prefix = AName + '='{$ENDIF} then
        ProcessEnvironmentSnapshot.Delete(EnvironmentIndex);
    end;
  finally
    LeaveCriticalSection(ProcessEnvironmentCriticalSection);
  end;
end;

{$IFDEF INSTALL_TESTING}
function TestSeamValue(const AName: string): string;
begin
  Result := SysUtils.GetEnvironmentVariable(PROJECT_NAME + '_TEST_' + AName);
end;
{$ENDIF}

function FPCExecutable: string;
begin
  Result := SysUtils.GetEnvironmentVariable(PROJECT_NAME + '_FPC');
  if Result = '' then
    Result := SysUtils.GetEnvironmentVariable('FPC');
  if Result <> '' then
    Exit;
  {$IFDEF MSWINDOWS}
  Result := 'fpc.exe';
  {$ELSE}
  Result := 'fpc';
  {$ENDIF}
end;

procedure AppendRawBytes(var ADestination: string; const ABuffer;
  const ACount: Integer);
var
  PreviousLength: Integer;
begin
  if ACount <= 0 then Exit;
  PreviousLength := Length(ADestination);
  SetLength(ADestination, PreviousLength + ACount);
  Move(ABuffer, ADestination[PreviousLength + 1], ACount);
end;

procedure AddEnvUnitPathParameters(AParameters: TStrings);
var
  Raw, Part : string;
  StartAt, i : Integer;
begin
  Raw := SysUtils.GetEnvironmentVariable(PROJECT_NAME + '_FPC_UNIT_PATHS');
  if Raw = '' then
    Exit;

  StartAt := 1;
  for i := 1 to Length(Raw) + 1 do
    if (i > Length(Raw)) or (Raw[i] = PathSeparator) then
    begin
      Part := Copy(Raw, StartAt, i - StartAt);
      if Part <> '' then
      begin
        AParameters.Add('-Fu' + Part);
        AParameters.Add('-Fi' + Part);
      end;
      StartAt := i + 1;
    end;
end;

function ExpandLocalPath(const APath: string): string;
begin
  if (Length(APath) >= 2) and (APath[1] = '~') and (APath[2] = '/') then
    Result := IncludeTrailingPathDelimiter(SysUtils.GetEnvironmentVariable('HOME'))
              + Copy(APath, 3, MaxInt)
  else
    Result := APath;
end;

function IsAbsoluteFilesystemPath(const APath: string): Boolean; inline;
begin
  Result := False;
  if APath = '' then Exit;
  if APath[1] in ['/', '\'] then Exit(True);
  if (Length(APath) >= 3)
     and (APath[2] = ':')
     and (APath[3] in ['/', '\']) then
    Exit(True);
end;

function ResolveStoragePath(const AProjectRoot, APath: string): string;
var
  Root : string;
begin
  if APath = '' then Exit('');
  if (Length(APath) >= 2) and (APath[1] = '~') and (APath[2] = '/') then
    Exit(ExpandFileName(ExpandLocalPath(APath)));
  if IsAbsoluteFilesystemPath(APath) then
    Exit(ExpandFileName(APath));

  Root := AProjectRoot;
  if Root = '' then Root := GetCurrentDir;
  Result := ExpandFileName(IncludeTrailingPathDelimiter(Root) + APath);
end;

function ProjectRelativePath(const AProjectRoot, APath: string): string;
var
  Prefix: string;
  {$IFDEF MSWINDOWS}
  RootBytes, NameBytes: RawByteString;
  {$ENDIF}
begin
  {$IFDEF UNIX}
  Prefix := IncludeTrailingPathDelimiter(AProjectRoot);
  { ExtractRelativePath can drop a prefix ending in a literal backslash on
    Unix and compares directory names without case. Walk back only as far
    as a sibling unit root needs and keep the actual filename bytes. }
  Result := '';
  while (Length(Prefix) > 1) and (Copy(APath, 1, Length(Prefix)) <> Prefix) do
  begin
    Delete(Prefix, Length(Prefix), 1);
    SetLength(Prefix, LastDelimiter('/', Prefix));
    Result := Result + '../';
  end;
  Result := Result + Copy(APath, Length(Prefix) + 1, MaxInt);
  {$ELSE}
  { Work on UTF-8 bytes so a trail byte in a native multi-byte name
    can never be mistaken for a path separator by the RTL. }
  RootBytes := UTF8Encode(UnicodeString(AProjectRoot));
  NameBytes := UTF8Encode(UnicodeString(APath));
  SetCodePage(RootBytes, DefaultSystemCodePage, False);
  SetCodePage(NameBytes, DefaultSystemCodePage, False);
  Prefix := IncludeTrailingPathDelimiter(RootBytes);
  Result := string(UTF8Decode(CanonicalTreeHashPath(
    ExtractRelativePath(Prefix, NameBytes), PathDelim)));
  {$ENDIF}
end;

function NativePath(const APath: string): string;
begin
  Result := APath;
  {$IFDEF MSWINDOWS}
  Result := StringReplace(Result, '/', DirectorySeparator, [rfReplaceAll]);
  {$ENDIF}
end;

{ Flatten an arbitrary string into a single path segment: separators
  and drive colons become '_'. Distinct inputs can collide ("a:b" and
  "a_b" both yield "a_b") — callers that key directories off the
  result must detect collisions themselves. }
function SanitisePathSegment(const AValue: string): string;
begin
  Result := StringReplace(AValue, ':', '_', [rfReplaceAll]);
  Result := StringReplace(Result, '/', '_', [rfReplaceAll]);
  Result := StringReplace(Result, '\', '_', [rfReplaceAll]);
end;

{ ===========================================================================
  TOML helpers — manifest + lockfile readers used to drive their
  own partial reader (TTomlReader / TTomlNode record); after the
  TOML.pas conversion (port of GocciaScript's full TOML 1.1 parser)
  the readers go through TTOMLParser + the TTOMLNode class hierarchy.

  Helpers below provide the same conveniences as the old TomlGet /
  TomlStr but operate on TTOMLNode (class) instead of PTomlNode
  (record pointer). Lookup uses TOrderedStringMap.TryGetValue which
  is O(1) average and preserves insertion order for iteration.
  =========================================================================== }
{ TOML basic-string escaping for every LWPT writer (lockfile, manifest
  edits). One implementation so escaping rules can't drift between the
  machine-written and user-edited files. }
function TomlEscape(const S: string): string;
var i: Integer;
begin
  Result := '';
  for i := 1 to Length(S) do
    case S[i] of
      '"' : Result := Result + '\"';
      '\' : Result := Result + '\\';
      #9  : Result := Result + '\t';
      #10 : Result := Result + '\n';
      #13 : Result := Result + '\r';
      { TOML forbids the other control characters as they are, so a string
        read from a manifest could otherwise make our own file unreadable. }
      #0..#8, #11, #12, #14..#31, #127:
        Result := Result + '\u' + IntToHex(Ord(S[i]), 4);
    else
      Result := Result + S[i];
    end;
end;

function TomlGet(ANode: TTOMLNode; const AKey: string): TTOMLNode;
begin
  Result := nil;
  if (ANode = nil) or (ANode.Kind <> tnkTable) then Exit;
  if not ANode.Children.TryGetValue(AKey, Result) then Result := nil;
end;

function TomlIsString(ANode: TTOMLNode): Boolean; inline;
begin
  Result := (ANode <> nil)
        and (ANode.Kind = tnkScalar)
        and (ANode.ScalarKind = tskString);
end;

function TomlIsInt(ANode: TTOMLNode): Boolean; inline;
begin
  Result := (ANode <> nil)
        and (ANode.Kind = tnkScalar)
        and (ANode.ScalarKind = tskInteger);
end;

function TomlIsTable(ANode: TTOMLNode): Boolean; inline;
begin
  Result := (ANode <> nil) and (ANode.Kind = tnkTable);
end;

function TomlIsArray(ANode: TTOMLNode): Boolean; inline;
begin
  Result := (ANode <> nil)
        and ((ANode.Kind = tnkArray) or (ANode.Kind = tnkArrayOfTables));
end;

function TomlStr(ANode: TTOMLNode;
  const AKey, ADefault: string): string;
var N: TTOMLNode;
begin
  N := TomlGet(ANode, AKey);
  if TomlIsString(N) then Result := N.ScalarText
  else Result := ADefault;
end;

function TomlInt(ANode: TTOMLNode; const AKey: string;
  ADefault: Int64): Int64;
var N: TTOMLNode;
begin
  N := TomlGet(ANode, AKey);
  if TomlIsInt(N) then Result := StrToInt64Def(N.ScalarText, ADefault)
  else Result := ADefault;
end;

function LockCommitAdvice(const ACfgFile: string): string;
begin
  Result := 'commit `' + LOCKFILE + '` and any changes to ' + ACfgFile
    + ' and the variant generation it references';
end;

procedure CheckLockfileSchema(ARoot: TTOMLNode; const APath: string);
var
  VersionNode: TTOMLNode;
  Version: Int64;
begin
  VersionNode := TomlGet(ARoot, 'version');
  if not TomlIsInt(VersionNode) then
    raise ELockfileError.CreateFmt(
      'lockfile %s has no integer schema version. %s requires v%d. '
      + LOCKFILE_RECOVERY_ADVICE,
      [APath, PROGRAM_NAME, LOCKFILE_SCHEMA_VERSION]);
  Version := StrToInt64Def(VersionNode.ScalarText, -1);
  if Version <> LOCKFILE_SCHEMA_VERSION then
    raise ELockfileError.CreateFmt(
      'lockfile %s is schema v%s. This %s requires v%d. '
      + LOCKFILE_RECOVERY_ADVICE,
      [APath, VersionNode.ScalarText, PROGRAM_NAME, LOCKFILE_SCHEMA_VERSION]);
end;

function ReadLockfileDocument(const APath: string;
  const ASnapshot: TStream): TTOMLNode;
var
  Lines: TStringList;
  Parser: TTOMLParser;

  procedure CheckTables(ARoot: TTOMLNode; const AName: string);
  var
    Tables: TTOMLNode;
    Pair: TTOMLNodeMap.TKeyValuePair;
  begin
    Tables := TomlGet(ARoot, AName);
    if Tables = nil then Exit;
    if not TomlIsTable(Tables) then
      raise ELockfileError.CreateFmt('lockfile %s expects a table for "%s". '
        + LOCKFILE_RECOVERY_ADVICE, [APath, AName]);
    for Pair in Tables.Children do
      if not TomlIsTable(Pair.Value) then
        raise ELockfileError.CreateFmt('lockfile %s expects a table for %s "%s". '
          + LOCKFILE_RECOVERY_ADVICE, [APath, AName, Pair.Key]);
  end;

begin
  Lines := TStringList.Create;
  Parser := TTOMLParser.Create;
  try
    if ASnapshot = nil then
      LoadProtectedStrings(Lines, APath)
    else
      Lines.LoadFromStream(ASnapshot);
    try
      Result := Parser.ParseDocument(Lines.Text);
    except
      on E: ETOMLParseError do
        raise ELockfileError.CreateFmt(
          'lockfile %s is corrupt: %s' + LineEnding + LOCKFILE_RECOVERY_ADVICE,
          [APath, E.Message]);
    end;
  finally
    Parser.Free;
    Lines.Free;
  end;
  try
    CheckLockfileSchema(Result, APath);
    CheckTables(Result, 'package');
    CheckTables(Result, 'registry');
  except
    Result.Free;
    raise;
  end;
end;

function MatchSegment(const APattern, AName: string): Boolean;
var
  P, N, StarP, StarN: Integer;
begin
  P := 1; N := 1;
  StarP := 0; StarN := 0;
  while N <= Length(AName) do
  begin
    if (P <= Length(APattern)) and (APattern[P] = '?') then
    begin Inc(P); Inc(N); end
    else if (P <= Length(APattern)) and (APattern[P] = '*') then
    begin StarP := P; Inc(P); StarN := N; end
    else if (P <= Length(APattern)) and (APattern[P] = AName[N]) then
    begin Inc(P); Inc(N); end
    else if StarP <> 0 then
    begin P := StarP + 1; Inc(StarN); N := StarN; end
    else
      Exit(False);
  end;
  while (P <= Length(APattern)) and (APattern[P] = '*') do Inc(P);
  Result := P > Length(APattern);
end;

procedure AppendStrings(var ADestination: TStringArray;
  const AValues: array of string);
var
  Start, i: Integer;
begin
  Start := Length(ADestination);
  SetLength(ADestination, Start + Length(AValues));
  for i := 0 to High(AValues) do ADestination[Start + i] := AValues[i];
end;

function SplitPathSegments(const APath: string): TStringArray;
var i, Start, n: Integer;
begin
  SetLength(Result, 0);
  Start := 1;
  for i := 1 to Length(APath) do
    if APath[i] = '/' then
    begin
      if i > Start then
      begin
        n := Length(Result); SetLength(Result, n + 1);
        Result[n] := Copy(APath, Start, i - Start);
      end;
      Start := i + 1;
    end;
  if Start <= Length(APath) then
  begin
    n := Length(Result); SetLength(Result, n + 1);
    Result[n] := Copy(APath, Start, MaxInt);
  end;
end;

function MatchPathGlob(const APath, APattern: string): Boolean;
var
  PathSegs, PatSegs: TStringArray;

  function DoMatch(APathIdx, APatIdx: Integer): Boolean;
  var i: Integer;
  begin
    while (APatIdx < Length(PatSegs))
          and (PathSegs <> nil) and (APathIdx <= High(PathSegs)) do
    begin
      if PatSegs[APatIdx] = '**' then
      begin
        { ** at the end of the pattern matches every remaining path
          segment unconditionally. Otherwise try matching it against
          0..N path segments and recurse on the rest. }
        if APatIdx = High(PatSegs) then Exit(True);
        for i := APathIdx to Length(PathSegs) do
          if DoMatch(i, APatIdx + 1) then Exit(True);
        Exit(False);
      end;
      if not MatchSegment(PatSegs[APatIdx], PathSegs[APathIdx]) then
        Exit(False);
      Inc(APathIdx); Inc(APatIdx);
    end;
    { Trailing ** in the pattern matches a zero-segment tail. }
    while (APatIdx < Length(PatSegs)) and (PatSegs[APatIdx] = '**') do
      Inc(APatIdx);
    Result := (APathIdx >= Length(PathSegs))
          and (APatIdx >= Length(PatSegs));
  end;

begin
  PathSegs := SplitPathSegments(APath);
  PatSegs  := SplitPathSegments(APattern);
  Result := DoMatch(0, 0);
end;

function CanonicalPathGlob(const AGlob: string): string;
begin
  { Manifest paths use '/' on every platform. Treat a backslash authored in
    a glob as the same separator before either identity or matching sees it;
    character case remains significant. }
  Result := StringReplace(AGlob, '\', '/', [rfReplaceAll]);
end;

procedure CanonicalizePathGlobs(var AGlobs: TStringArray);
var Canonical: TStringList; i: Integer;
begin
  Canonical := TStringList.Create;
  try
    Canonical.Sorted := True;
    Canonical.CaseSensitive := True;
    Canonical.Duplicates := dupIgnore;
    for i := 0 to High(AGlobs) do
      Canonical.Add(CanonicalPathGlob(AGlobs[i]));
    SetLength(AGlobs, Canonical.Count);
    for i := 0 to Canonical.Count - 1 do AGlobs[i] := Canonical[i];
  finally
    Canonical.Free;
  end;
end;

function CopyFileData(const ASrc, ADst, ARelative: string;
  const ACopyContents: TLWPTCopyContents): Boolean;
var SrcS, DstS: TLWPTProtectedFileStream;
begin
  Result := False;
  if not LongPathFileExists(ASrc) then Exit;
  try
    SrcS := OpenProtectedFileStream(ASrc, fmOpenRead or fmShareDenyNone);
    try
      DstS := OpenProtectedFileStream(ADst, fmCreate);
      try
        if (not Assigned(ACopyContents) or not SrcS.RegularFile
          or ACopyContents(ARelative)) and (SrcS.Size > 0) then
          DstS.CopyFrom(SrcS, SrcS.Size);
      finally
        DstS.Free;
      end;
    finally
      SrcS.Free;
    end;
    Result := True;
  except
    { Keep the filter's actionable diagnostic, including the escaped
      spelling of a selected name that is not valid UTF-8. }
    on E: EExtractError do raise;
    else Result := False;
  end;
end;

function CopyFileContent(const ASrc, ADst: string): Boolean;
begin
  Result := CopyFileData(ASrc, ADst, '', nil);
end;

{ True when AChild sits inside (or is) the directory AParent. Both
  sides are normalized via ExpandFileName (idempotent on already-
  absolute paths) and compared with a trailing delimiter appended, so
  'a/bc' is not inside 'a/b' and equality counts as contained.
  Case-insensitive on Windows. Purely lexical — symlinks are not
  resolved. This is the one home for the containment compare; the
  copy-cycle guards below and in the extractor's deferred-link pass
  must not grow their own variants. }
function PathContains(const AParent, AChild: string): Boolean;
var P, C: string;
begin
  P := IncludeTrailingPathDelimiter(ExpandFileName(AParent));
  C := IncludeTrailingPathDelimiter(ExpandFileName(AChild));
  {$IFDEF MSWINDOWS}
  Result := SameText(Copy(C, 1, Length(P)), P);
  {$ELSE}
  Result := Copy(C, 1, Length(P)) = P;
  {$ENDIF}
end;

{ True when A and B name the same filesystem object, with symlinks
  and junctions followed: dev+inode on Unix, volume serial + file
  index on Windows. False when either path does not resolve. This is
  the stat-level complement to the lexical PathContains. }
{$IFDEF UNIX}
function OpenDirectoryError(const ADirectory: string): cint;
{$IF NOT DEFINED(LINUX) AND NOT DEFINED(DARWIN)}
var
  Descriptor: cint;
{$ENDIF}
begin
  Result := FpGetErrNo;
  {$IF NOT DEFINED(LINUX) AND NOT DEFINED(DARWIN)}
  if Result <> -1 then Exit;
  Descriptor := FpOpen(PChar(ADirectory), O_RDONLY);
  Result := FpGetErrNo;
  if Descriptor < 0 then Exit;
  { Something else changed meanwhile. The caller still got no listing. }
  FpClose(Descriptor);
  Result := ESysEIO;
  {$ENDIF}
end;

function PathsReferToSameObject(const A, B: string): Boolean;
var SA, SB: BaseUnix.Stat;
begin
  if FpStat(A, SA) <> 0 then Exit(False);
  if FpStat(B, SB) <> 0 then Exit(False);
  Result := (SA.st_dev = SB.st_dev) and (SA.st_ino = SB.st_ino);
end;
{$ENDIF}
{$IFDEF MSWINDOWS}
function OpenPath(const APath: string): THandle;
begin
  { zero access: metadata only. FILE_FLAG_BACKUP_SEMANTICS is
    required to open a directory handle; reparse points are
    followed so the identity is the final target's. }
  Result := Windows.CreateFileW(PWideChar(WindowsExtendedPath(APath)), 0,
    FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE, nil,
    OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, 0);
end;

function PathsReferToSameObject(const A, B: string): Boolean;
var
  HA, HB: THandle;
  IA, IB: TByHandleFileInformation;
begin
  Result := False;
  HA := OpenPath(A);
  if HA = INVALID_HANDLE_VALUE then Exit;
  try
    HB := OpenPath(B);
    if HB = INVALID_HANDLE_VALUE then Exit;
    try
      if Windows.GetFileInformationByHandle(HA, IA)
         and Windows.GetFileInformationByHandle(HB, IB) then
        Result := (IA.dwVolumeSerialNumber = IB.dwVolumeSerialNumber)
              and (IA.nFileIndexHigh = IB.nFileIndexHigh)
              and (IA.nFileIndexLow = IB.nFileIndexLow);
    finally
      Windows.CloseHandle(HB);
    end;
  finally
    Windows.CloseHandle(HA);
  end;
end;
{$ENDIF}

{ A different spelling can edit the same inode without any symbolic
  link along either path. Directory link counts include subdirectories. }
function HasMultipleFileLinks(const APath: string): Boolean;
{$IFDEF UNIX}
var
  Info: BaseUnix.Stat;
begin
  Result := (FpStat(APath, Info) = 0) and fpS_ISREG(Info.st_mode)
    and (Info.st_nlink > 1);
end;
{$ELSE}
var
  Handle: THandle;
  Info: TByHandleFileInformation;
begin
  Handle := OpenPath(APath);
  if Handle = INVALID_HANDLE_VALUE then Exit(False);
  try
    Result := Windows.GetFileInformationByHandle(Handle, Info)
      and (Info.dwFileAttributes and FILE_ATTRIBUTE_DIRECTORY = 0)
      and (Info.nNumberOfLinks > 1);
  finally
    Windows.CloseHandle(Handle);
  end;
end;
{$ENDIF}

{ Recursive directory copy. Used for the local source and for resolving
  directory symlinks during extraction.

  Directory symlinks are never followed: a link cycle in the source
  tree would otherwise recurse until the OS path-length limit,
  duplicating the tree once per nesting level into the destination.
  Skipping them (the link is not reproduced either) matches
  CollectFiles/HashTree, so a staged copy hashes identically to the
  tree it was copied from. File symlinks are copied through (target
  bytes) when the target resolves and skipped when dangling — again
  mirroring CollectFiles. faSymLink must be in the FindFirst mask or
  the attribute is not reported and links look like plain
  directories (or, dangling, vanish entirely).

  A destination inside (or equal to) the source is the other
  unbounded-recursion shape — each level re-enumerates what the
  previous one wrote. That is always a caller bug, so it raises
  rather than being silently skipped. The lexical PathContains check
  catches the plain case before any filesystem work; it cannot see
  ALIASED containment (the source reached through a symlink or
  junction while the destination names the real tree, or a
  case-folding filesystem spelling the same directory two ways), so
  the destination's existing ancestors are additionally compared
  against the source by physical directory identity. Copying FROM an
  aliased root into a disjoint destination stays legal. }
procedure CopyDirTree(const ASrc, ADst: string;
  const ACopyContents: TLWPTCopyContents = nil);

  procedure CopyRec(const ASrcDir, ADstDir, ARelative: string);
  var
    Entries: TLWPTDirectoryEntries;
    i: Integer;
    S, D, Name, Relative: string;
    Copied: Boolean;
  begin
    S := DirectoryPrefix(ASrcDir);
    D := DirectoryPrefix(ADstDir);
    LongPathForceDirectories(ADstDir);
    Entries := ListDirectoryEntries(ASrcDir, '*', faAnyFile or faSymLink);
    for i := 0 to High(Entries) do
    begin
      Name := Entries[i].Name;
      if (Entries[i].Attr and faSymLink) <> 0 then
      begin
        if ((Entries[i].Attr and faDirectory) = 0)
           and LongPathFileExists(S + Name)
           and not CopyFileContent(S + Name, D + Name) then
          raise EExtractError.CreateFmt(
            'failed to copy "%s" to "%s"', [S + Name, D + Name]);
      end
      else if (Entries[i].Attr and faDirectory) <> 0 then
      begin
        if Assigned(ACopyContents) then Relative := ARelative + Name + '/'
        else Relative := '';
        CopyRec(S + Name, D + Name, Relative);
      end
      else
      begin
        if Assigned(ACopyContents) then
          Copied := CopyFileData(S + Name, D + Name, ARelative + Name, ACopyContents)
        else Copied := CopyFileContent(S + Name, D + Name);
        if not Copied then
          raise EExtractError.CreateFmt(
            'failed to copy "%s" to "%s"', [S + Name, D + Name]);
      end;
    end;
  end;

var
  Anc, Parent: string;
begin
  if PathContains(ASrc, ADst) then
    raise EExtractError.CreateFmt(
      'refusing to copy "%s" into itself ("%s")', [ASrc, ADst]);
  { Physical containment walk: if any existing ancestor of the
    destination IS the source directory (same dev+inode / volume+file
    index), the destination resolves into the source even though the
    spellings differ. Checked once up front — before ForceDirectories
    pollutes the source — and not re-checked per recursion level:
    children of a disjoint pair stay disjoint because directory
    symlinks are never followed. }
  Anc := ExcludeTrailingPathDelimiter(ExpandFileName(ADst));
  while Anc <> '' do
  begin
    if PathsReferToSameObject(ASrc, Anc) then
      raise EExtractError.CreateFmt(
        'refusing to copy "%s" into itself ("%s" resolves into it)',
        [ASrc, ADst]);
    Parent := ExtractFileDir(Anc);
    if Parent = Anc then Break;
    Anc := Parent;
  end;
  CopyRec(ASrc, ADst, '');
end;

{$IFDEF MSWINDOWS}
function DirectoryFinalPathW(AHandle: THandle; ABuffer: PWideChar;
  ALength, AFlags: LongWord): LongWord; stdcall;
  external 'kernel32' name 'GetFinalPathNameByHandleW';
{$ENDIF}

{ ADirectory with every link along it resolved, or '' when it cannot be
  resolved (it does not exist, or the platform call fails). }
function ResolvedDirectory(const ADirectory: string): string;
{$IFDEF UNIX}
begin
  Result := ResolvedRealPath(ADirectory);
end;
{$ENDIF}
{$IFDEF MSWINDOWS}
var
  Handle: THandle;
  Buffer: array[0..32767] of WideChar;
  Count: LongWord;
begin
  Result := '';
  Handle := OpenPath(ADirectory);
  if Handle = INVALID_HANDLE_VALUE then Exit;
  try
    Count := DirectoryFinalPathW(Handle, @Buffer[0],
      Length(Buffer), 0);
    if (Count > 0) and (Count < Length(Buffer)) then
      SetString(Result, PWideChar(@Buffer[0]), Count);
  finally
    FileClose(Handle);
  end;
end;
{$ENDIF}

function ResolvedOutputPath(const APath, AContext: string): string;
var
  Current, Suffix, Parent: string;
begin
  Current := APath;
  Suffix := '';
  while not LongPathDirectoryExists(Current) do
  begin
    Parent := ExtractFileDir(Current);
    if (Parent = '') or (Parent = Current) then Break;
    Suffix := PathDelim + ExtractFileName(Current) + Suffix;
    Current := Parent;
  end;
  Result := ResolvedDirectory(Current);
  if Result = '' then
    raise ELWPTError.CreateFmt('%s cannot resolve directory "%s"', [AContext, Current]);
  Result := ExcludeTrailingPathDelimiter(Result) + Suffix;
end;

function ProcessIdStr: string;
begin
  Result := IntToStr(GetProcessID);
end;

{ Base36 keeps the once-per-process stamp inside the pre-hardening
  temp-name length budget; atomic-write callers can sit close to
  filesystem path limits. }
function EncodeBase36(AValue: Int64): string;
const
  Digits = '0123456789abcdefghijklmnopqrstuvwxyz';
begin
  if AValue <= 0 then Exit('0');
  Result := '';
  while AValue > 0 do
  begin
    Result := Digits[(AValue mod 36) + 1] + Result;
    AValue := AValue div 36;
  end;
end;

{$IFDEF MSWINDOWS}
const
  EXTENDED_PATH_PREFIX = '\\?\';
  EXTENDED_UNC_PREFIX = '\\?\UNC\';
  DEVICE_PATH_PREFIX = '\\.\';

{ Win32's own parse of an ordinary path (GetFullPathNameW). Only for
  ordinary spellings: it normalises `\\?\` input too, so callers pass an
  extended or device-namespace path through untouched instead. Relative and
  root-relative paths resolve against the current directory, including a
  UNC one; separators fold; '.' and '..' fold; trailing dots and spaces of a
  component are dropped; reserved DOS device names become `\\.\<name>`; a
  trailing separator is kept. The buffer is sized by the first call, so the
  result is not limited to MAX_PATH. '' when Win32 rejects the path. }
function WindowsFullPath(const APath: string): UnicodeString;
var
  Input: UnicodeString;
  Needed, Written: DWORD;
  FilePart: PWideChar;
begin
  Result := '';
  Input := UnicodeString(StringReplace(APath, '/', '\', [rfReplaceAll]));
  if Input = '' then Exit;
  Needed := Windows.GetFullPathNameW(PWideChar(Input), 0, PWideChar(nil),
    FilePart);
  while Needed > 0 do
  begin
    SetLength(Result, Needed);
    Written := Windows.GetFullPathNameW(PWideChar(Input), Needed,
      PWideChar(Result), FilePart);
    if Written = 0 then Break;
    if Written < Needed then
    begin
      SetLength(Result, Written);
      Exit;
    end;
    { The current directory changed between the two calls. }
    Needed := Written;
  end;
  Result := '';
end;

function WindowsExtendedPath(const APath: string): UnicodeString;
var
  FullPath: UnicodeString;
begin
  if APath = '' then Exit('');
  { A caller that already holds an extended or device-namespace path
    (`\\.\pipe\...`) chose its spelling; it is not reparsed. }
  if (Copy(APath, 1, 4) = EXTENDED_PATH_PREFIX)
    or (Copy(APath, 1, 4) = DEVICE_PATH_PREFIX) then
    Exit(UnicodeString(APath));
  { The extended prefix switches Win32 normalisation off, so the ordinary
    parse runs first and the prefix only spells its result. }
  FullPath := WindowsFullPath(APath);
  if FullPath = '' then Exit(UnicodeString(APath));
  { A reserved device name parses into the device namespace; keep the
    ordinary meaning instead of naming a file literally `NUL`. }
  if (Copy(FullPath, 1, 4) = DEVICE_PATH_PREFIX)
    or (Copy(FullPath, 1, 4) = EXTENDED_PATH_PREFIX) then
    Exit(FullPath);
  if (Length(FullPath) >= 3) and (FullPath[2] = ':')
    and (FullPath[3] = '\') then
    Exit(EXTENDED_PATH_PREFIX + FullPath);
  if (Length(FullPath) > 2) and (FullPath[1] = '\') and (FullPath[2] = '\')
    then
    Exit(EXTENDED_UNC_PREFIX + Copy(FullPath, 3, MaxInt));
  { Not fully qualified: leave it to ordinary Win32 semantics. }
  Result := FullPath;
end;

{ ADirectory's extended spelling joined with one more component. }
function WindowsExtendedChild(const ADirectory: UnicodeString;
  const AName: UnicodeString): UnicodeString;
begin
  if (ADirectory <> '') and (ADirectory[Length(ADirectory)] = '\') then
    Result := ADirectory + AName
  else
    Result := ADirectory + '\' + AName;
end;

{ The attributes of the object a link resolves to; False when it dangles.
  Backup semantics opens directory targets as well as file targets. }
function WindowsTargetAttributes(const AExtendedPath: UnicodeString;
  out AAttributes: Cardinal): Boolean;
var Handle: THandle; Info: TByHandleFileInformation;
begin
  AAttributes := 0;
  Handle := Windows.CreateFileW(PWideChar(AExtendedPath), 0,
    Windows.FILE_SHARE_READ or Windows.FILE_SHARE_WRITE
      or Windows.FILE_SHARE_DELETE, nil, Windows.OPEN_EXISTING,
    FILE_FLAG_BACKUP_SEMANTICS_LWPT, 0);
  if Handle = THandle(Windows.INVALID_HANDLE_VALUE) then Exit(False);
  try
    Result := Windows.GetFileInformationByHandle(Handle, Info);
    if Result then AAttributes := Info.dwFileAttributes;
  finally
    Windows.CloseHandle(Handle);
  end;
end;

{ SysUtils' FileOrDirExists with FollowLink: the entry's own directory bit
  must match, and a reparse point must resolve to a target of that kind.
  As there, an attribute query that fails for a reason other than absence
  (a file another process holds without sharing) falls back to the parent
  directory's listing. }
function WindowsObjectExists(const APath: string;
  const ADirectory: Boolean): Boolean;
var
  ExtendedPath: UnicodeString;
  Attributes, TargetAttributes, ErrorCode: Cardinal;
  Find: THandle;
  Data: TWin32FindDataW;
begin
  ExtendedPath := WindowsExtendedPath(APath);
  if ExtendedPath = '' then Exit(False);
  Attributes := Windows.GetFileAttributesW(PWideChar(ExtendedPath));
  if Attributes = $FFFFFFFF then
  begin
    ErrorCode := Windows.GetLastError;
    if ErrorCode in [Windows.ERROR_FILE_NOT_FOUND,
      Windows.ERROR_PATH_NOT_FOUND, Windows.ERROR_INVALID_NAME,
      Windows.ERROR_INVALID_DRIVE, Windows.ERROR_NOT_READY,
      Windows.ERROR_INVALID_PARAMETER, Windows.ERROR_BAD_PATHNAME,
      Windows.ERROR_BAD_NETPATH, Windows.ERROR_BAD_NET_NAME] then
      Exit(False);
    Find := Windows.FindFirstFileW(PWideChar(ExtendedPath), Data);
    if Find = THandle(Windows.INVALID_HANDLE_VALUE) then Exit(False);
    Windows.FindClose(Find);
    Attributes := Data.dwFileAttributes;
  end;
  if ((Attributes and Windows.FILE_ATTRIBUTE_DIRECTORY) <> 0) <> ADirectory then
    Exit(False);
  if (Attributes and Windows.FILE_ATTRIBUTE_REPARSE_POINT) = 0 then
    Exit(True);
  Result := WindowsTargetAttributes(ExtendedPath, TargetAttributes)
    and (((TargetAttributes and Windows.FILE_ATTRIBUTE_DIRECTORY) <> 0)
      = ADirectory);
end;
{$ENDIF}

function LongPathFileExists(const APath: string): Boolean;
begin
  {$IFDEF MSWINDOWS}
  Result := WindowsObjectExists(APath, False);
  {$ELSE}
  Result := SysUtils.FileExists(APath);
  {$ENDIF}
end;

function LongPathDirectoryExists(const APath: string): Boolean;
begin
  {$IFDEF MSWINDOWS}
  Result := WindowsObjectExists(APath, True);
  {$ELSE}
  Result := SysUtils.DirectoryExists(APath);
  {$ENDIF}
end;

function LongPathCreateDir(const APath: string): Boolean;
begin
  {$IFDEF MSWINDOWS}
  if APath = '' then Exit(False);
  Result := Windows.CreateDirectoryW(PWideChar(WindowsExtendedPath(APath)),
    nil);
  {$ELSE}
  Result := SysUtils.CreateDir(APath);
  {$ENDIF}
end;

function LongPathForceDirectories(const APath: string): Boolean;
{$IFDEF MSWINDOWS}
var E: EInOutError; FullPath: string;

  function Force(const ADirectory: string): Boolean;
  var Parent: string;
  begin
    if LongPathDirectoryExists(ADirectory) then Exit(True);
    Parent := ExtractFileDir(ADirectory);
    { A root that does not exist (a missing drive or share) ends the walk. }
    if (Parent = '') or (Parent = ADirectory) then Exit(False);
    if not Force(Parent) then Exit(False);
    { A concurrent creator winning the race still satisfies the
      postcondition. }
    Result := LongPathCreateDir(ADirectory)
      or LongPathDirectoryExists(ADirectory);
  end;

begin
  if APath = '' then
  begin
    E := EInOutError.Create('Cannot create empty directory');
    E.ErrorCode := 3;
    raise E;
  end;
  { An extended or device-namespace spelling is the caller's literal name,
    exactly as WindowsExtendedPath keeps it: GetFullPathNameW would fold a
    trailing dot or space and create a different sibling. }
  if (Copy(APath, 1, 4) = EXTENDED_PATH_PREFIX)
    or (Copy(APath, 1, 4) = DEVICE_PATH_PREFIX) then
    FullPath := APath
  else
    FullPath := string(WindowsFullPath(APath));
  if FullPath = '' then Exit(False);
  Result := Force(ExcludeTrailingPathDelimiter(FullPath));
end;
{$ELSE}
var
  Directory: string;
  Position: Integer;
begin
  { SysUtils raises for an empty path. }
  if APath = '' then Exit(SysUtils.ForceDirectories(APath));
  Directory := APath;
  while (Length(Directory) > 1) and (Directory[Length(Directory)] = '/') do
    SetLength(Directory, Length(Directory) - 1);
  if LongPathDirectoryExists(Directory) then Exit(True);
  Position := Length(Directory);
  while (Position > 0) and (Directory[Position] <> '/') do Dec(Position);
  if (Position > 1)
    and not LongPathForceDirectories(Copy(Directory, 1, Position - 1)) then
    Exit(False);
  { A concurrent creator winning the race still satisfies the
    postcondition. }
  Result := LongPathCreateDir(Directory) or LongPathDirectoryExists(Directory);
end;
{$ENDIF}

function LongPathDeleteFile(const APath: string): Boolean;
begin
  {$IFDEF MSWINDOWS}
  if APath = '' then Exit(False);
  Result := Windows.DeleteFileW(PWideChar(WindowsExtendedPath(APath)));
  {$ELSE}
  Result := SysUtils.DeleteFile(APath);
  {$ENDIF}
end;

function LongPathRemoveDir(const APath: string): Boolean;
begin
  {$IFDEF MSWINDOWS}
  if APath = '' then Exit(False);
  Result := Windows.RemoveDirectoryW(PWideChar(WindowsExtendedPath(APath)));
  {$ELSE}
  Result := SysUtils.RemoveDir(APath);
  {$ENDIF}
end;

function LongPathFileAge(const APath: string): LongInt;
{$IFDEF MSWINDOWS}
var
  Find: THandle;
  Data: TWin32FindDataW;
  LocalTime: TFileTime;
  DosDate, DosTime: Word;
begin
  Result := -1;
  if APath = '' then Exit;
  Find := Windows.FindFirstFileW(PWideChar(WindowsExtendedPath(APath)), Data);
  if Find = THandle(Windows.INVALID_HANDLE_VALUE) then Exit;
  Windows.FindClose(Find);
  if (Data.dwFileAttributes and Windows.FILE_ATTRIBUTE_DIRECTORY) <> 0 then
    Exit;
  { The RTL's WinToDosTime: local time, DOS date in the high word. }
  if Windows.FileTimeToLocalFileTime(Data.ftLastWriteTime, LocalTime)
    and Windows.FileTimeToDosDateTime(LocalTime, DosDate, DosTime) then
    Result := LongInt((LongWord(DosDate) shl 16) or LongWord(DosTime));
end;
{$ELSE}
begin
  Result := SysUtils.FileAge(APath);
end;
{$ENDIF}

function LongPathModificationStamp(const APath: string;
  out AStamp: TLWPTModificationStamp): Boolean;
{$IFDEF MSWINDOWS}
const
  FILETIME_TICKS_PER_SECOND = 10000000;
  NANOSECONDS_PER_FILETIME_TICK = 100;
  { Seconds from the FILETIME origin (1601-01-01) to the Unix epoch. }
  UNIX_EPOCH_FILETIME_SECONDS = 11644473600;
var
  Data: TWin32FileAttributeData;
  Ticks: QWord;
begin
  AStamp := Default(TLWPTModificationStamp);
  if APath = '' then Exit(False);
  if not Windows.GetFileAttributesExW(PWideChar(WindowsExtendedPath(APath)),
    GetFileExInfoStandard, @Data) then Exit(False);
  if (Data.dwFileAttributes and Windows.FILE_ATTRIBUTE_DIRECTORY) <> 0 then
    Exit(False);
  Ticks := (QWord(Data.ftLastWriteTime.dwHighDateTime) shl 32)
    or QWord(Data.ftLastWriteTime.dwLowDateTime);
  AStamp.Seconds := Int64(Ticks div FILETIME_TICKS_PER_SECOND)
    - UNIX_EPOCH_FILETIME_SECONDS;
  AStamp.Nanoseconds := Int64(Ticks mod FILETIME_TICKS_PER_SECOND)
    * NANOSECONDS_PER_FILETIME_TICK;
  Result := True;
end;
{$ELSE}
var
  Info: BaseUnix.Stat;
begin
  AStamp := Default(TLWPTModificationStamp);
  if APath = '' then Exit(False);
  if (FpStat(APath, Info) <> 0) or fpS_ISDIR(Info.st_mode) then Exit(False);
  AStamp.Seconds := Int64(Info.st_mtime);
  { FPC 3.2.2 spells the field st_mtime_nsec on Linux and st_mtimensec on
    the BSDs, Darwin included. }
  AStamp.Nanoseconds :=
    Int64(Info.{$IFDEF LINUX}st_mtime_nsec{$ELSE}st_mtimensec{$ENDIF});
  Result := True;
end;
{$ENDIF}

function CompareModificationStamps(const A,
  B: TLWPTModificationStamp): Integer;
begin
  if A.Seconds < B.Seconds then Exit(-1);
  if A.Seconds > B.Seconds then Exit(1);
  if A.Nanoseconds < B.Nanoseconds then Exit(-1);
  if A.Nanoseconds > B.Nanoseconds then Exit(1);
  Result := 0;
end;

function LongPathRenameFile(const AOldPath, ANewPath: string): Boolean;
begin
  {$IFDEF MSWINDOWS}
  if (AOldPath = '') or (ANewPath = '') then Exit(False);
  Result := Windows.MoveFileW(PWideChar(WindowsExtendedPath(AOldPath)),
    PWideChar(WindowsExtendedPath(ANewPath)));
  {$ELSE}
  Result := SysUtils.RenameFile(AOldPath, ANewPath);
  {$ENDIF}
end;

function DirectoryPrefix(const APath: string): string;
begin
  {$IFDEF MSWINDOWS}
  Result := IncludeTrailingPathDelimiter(APath);
  {$ELSE}
  Result := APath;
  if (Result = '') or (Result[Length(Result)] <> '/') then
    Result := Result + '/';
  {$ENDIF}
end;

{$IFDEF UNIX}
{ The attributes and size FindFirst gives the entry AName at APath. False
  when the entry is gone or has an attribute outside AAttr. }
function DescribeEntry(const APath, AName: string; const AAttr: LongInt;
  out AEntry: TLWPTDirectoryEntry): Boolean;
var
  Info, Target: BaseUnix.Stat;
begin
  AEntry := Default(TLWPTDirectoryEntry);
  if (AAttr and faSymLink) <> 0 then
    Result := FpLstat(APath, Info) = 0
  else
    Result := FpStat(APath, Info) = 0;
  if not Result then Exit;
  AEntry.Name := AName;
  AEntry.Size := Info.st_size;
  AEntry.Attr := faArchive;
  if (Length(AName) >= 2) and (AName[1] = '.') and (AName[2] <> '.') then
    AEntry.Attr := AEntry.Attr or faHidden;
  if (Info.st_mode and S_IWUSR) = 0 then
    AEntry.Attr := AEntry.Attr or faReadOnly;
  if FpS_ISDIR(Info.st_mode) then
    AEntry.Attr := AEntry.Attr or faDirectory
  else if FpS_ISLNK(Info.st_mode) then
  begin
    AEntry.Attr := AEntry.Attr or faSymLink;
    if (FpStat(APath, Target) = 0) and FpS_ISDIR(Target.st_mode) then
      AEntry.Attr := AEntry.Attr or faDirectory;
  end
  else if not FpS_ISREG(Info.st_mode) then
    AEntry.Attr := AEntry.Attr or faSysFile;
  Result := (AEntry.Attr and not (AAttr or faArchive or faReadOnly)) = 0;
end;

function ListDirectoryEntries(const ADirectory, AMask: string;
  const AAttr: LongInt): TLWPTDirectoryEntries;
var
  Count: Integer;
  Directory: pDir;
  Entry: TLWPTDirectoryEntry;
  Found: pDirent;
  Name, Root: string;
begin
  Result := nil;
  Count := 0;
  Root := ADirectory;
  if Root = '' then Root := '.';
  Root := DirectoryPrefix(Root);
  { As in FindFirst, a mask without a wildcard names one entry. }
  if LastDelimiter('*?', AMask) = 0 then
  begin
    if (AMask <> '.') and (AMask <> '..')
      and DescribeEntry(Root + AMask, AMask, AAttr, Entry) then
    begin
      SetLength(Result, 1);
      Result[0] := Entry;
    end;
    Exit;
  end;
  Directory := FpOpenDir(PChar(Root));
  if Directory = nil then Exit;
  try
    repeat
      Found := FpReadDir(Directory^);
      if Found = nil then Break;
      Name := StrPas(PChar(@Found^.d_name[0]));
      if (Name = '.') or (Name = '..') or not MatchSegment(AMask, Name)
        or not DescribeEntry(Root + Name, Name, AAttr, Entry) then Continue;
      if Count = Length(Result) then
        SetLength(Result, Count * 2 + 16);
      Result[Count] := Entry;
      Inc(Count);
    until False;
  finally
    FpCloseDir(Directory^);
  end;
  SetLength(Result, Count);
end;
{$ELSE}
function ListDirectoryEntries(const ADirectory, AMask: string;
  const AAttr: LongInt): TLWPTDirectoryEntries;
var
  Count: Integer;
  Search: TUnicodeSearchRec;
  Directory: UnicodeString;
  Name, Root: string;
begin
  Result := nil;
  Count := 0;
  Root := ADirectory;
  if Root = '' then Root := '.';
  Directory := WindowsExtendedPath(Root);
  if SysUtils.FindFirst(WindowsExtendedChild(Directory, UnicodeString(AMask)),
       AAttr, Search) <> 0 then Exit;
  try
    repeat
      Name := string(Search.Name);
      if (Name = '.') or (Name = '..') then Continue;
      if Count = Length(Result) then
        SetLength(Result, Count * 2 + 16);
      Result[Count].Name := Name;
      Result[Count].Attr := Search.Attr;
      Result[Count].Size := Search.Size;
      Inc(Count);
    until SysUtils.FindNext(Search) <> 0;
  finally
    SysUtils.FindClose(Search);
  end;
  SetLength(Result, Count);
end;
{$ENDIF}

{$IFDEF MSWINDOWS}
function WindowsPathExists(const APath: string): Boolean;
var
  ExtendedPath: UnicodeString;
begin
  ExtendedPath := WindowsExtendedPath(APath);
  Result := Windows.GetFileAttributesW(PWideChar(ExtendedPath)) <> $FFFFFFFF;
end;

function WindowsFileExists(const APath: string): Boolean;
var
  Attributes: Cardinal;
  ExtendedPath: UnicodeString;
begin
  ExtendedPath := WindowsExtendedPath(APath);
  Attributes := Windows.GetFileAttributesW(PWideChar(ExtendedPath));
  Result := (Attributes <> $FFFFFFFF)
    and ((Attributes and Windows.FILE_ATTRIBUTE_DIRECTORY) = 0);
end;

function MakeWindowsReplaceBackupPath(const ADst: string): string;
var
  Dir: string;
  Sequence: Cardinal;
begin
  Dir := ExtractFileDir(ADst);
  if Dir = '' then Dir := '.';
  repeat
    Sequence := Cardinal(InterlockedIncrement(TmpPathCounter));
    { Keep the ordinary spelling compact and independent of the destination
      filename. The Win32 calls use its extended-length spelling below, so a
      deep but valid destination does not acquire a longer-path precondition. }
    Result := IncludeTrailingPathDelimiter(Dir) + '.r-'
      + ProcessIdStr + '-' + EncodeBase36(TmpPathStartedAt) + '-'
      + IntToStr(Int64(Sequence)) + TmpPathExtension;
  until not WindowsPathExists(Result);
end;

{ A retired image is the old destination after a committed replacement.
  Its compact, destination-independent name mirrors the in-flight backup's
  length budget, while the distinct prefix marks it as committed residue that
  is safe to delete whenever the operating system allows it. }
function MakeRetiredExecutablePath(const ADirectory: string): string;
var
  Dir: string;
  Sequence: Cardinal;
begin
  Dir := ADirectory;
  if Dir = '' then Dir := '.';
  repeat
    Sequence := Cardinal(InterlockedIncrement(TmpPathCounter));
    Result := IncludeTrailingPathDelimiter(Dir) + RetiredExecutablePrefix
      + ProcessIdStr + '-' + EncodeBase36(TmpPathStartedAt) + '-'
      + IntToStr(Int64(Sequence)) + TmpPathExtension;
  until not WindowsPathExists(Result);
end;
{$ENDIF}

function IsRetiredExecutableName(const AName: string): Boolean;
var
  Body: string;
  Field, i: Integer;
  FieldLength: array[0..2] of Integer;
begin
  Result := False;
  if Length(AName) <= Length(RetiredExecutablePrefix)
    + Length(TmpPathExtension) then Exit;
  if Copy(AName, 1, Length(RetiredExecutablePrefix))
    <> RetiredExecutablePrefix then Exit;
  if Copy(AName, Length(AName) - Length(TmpPathExtension) + 1,
    Length(TmpPathExtension)) <> TmpPathExtension then Exit;
  { <pid>-<base36 start>-<sequence> }
  Body := Copy(AName, Length(RetiredExecutablePrefix) + 1,
    Length(AName) - Length(RetiredExecutablePrefix)
    - Length(TmpPathExtension));
  Field := 0;
  FieldLength[0] := 0; FieldLength[1] := 0; FieldLength[2] := 0;
  for i := 1 to Length(Body) do
    if Body[i] = '-' then
    begin
      if (Field = 2) or (FieldLength[Field] = 0) then Exit;
      Inc(Field);
    end
    else if (Body[i] in ['0'..'9'])
      or ((Field = 1) and (Body[i] in ['a'..'z'])) then
      Inc(FieldLength[Field])
    else
      Exit;
  Result := (Field = 2) and (FieldLength[2] > 0);
end;

function RetiredExecutableSweepAllowed(const AOwnerRoot,
  ADirectory: string): Boolean;
var
  Root, Dir, Current, Component: string;
  i: Integer;
begin
  Result := False;
  if (AOwnerRoot = '') or (ADirectory = '') then Exit;
  Root := ExcludeTrailingPathDelimiter(ExpandFileName(AOwnerRoot));
  Dir := ExcludeTrailingPathDelimiter(ExpandFileName(ADirectory));
  if not PathContains(Root, Dir) then Exit;
  { Walk every component below the root: a link anywhere on the way
    redirects the sweep into a directory LWPT does not own. }
  Current := Root;
  Component := '';
  for i := Length(IncludeTrailingPathDelimiter(Root)) + 1 to Length(Dir) + 1 do
    if (i > Length(Dir)) or (Dir[i] = '/') or (Dir[i] = '\') then
    begin
      if Component <> '' then
      begin
        Current := IncludeTrailingPathDelimiter(Current) + Component;
        if IsDirSymlinkOrJunction(Current) then Exit;
      end;
      Component := '';
    end
    else
      Component := Component + Dir[i];
  Result := LongPathDirectoryExists(Dir) and not IsDirSymlinkOrJunction(Dir);
end;

function RemoveRetiredExecutables(const AOwnerRoot, ADirectory: string;
  out ARetained: Integer): Integer;
var
  Dir, Full: string;
  Entries: TLWPTDirectoryEntries;
  i: Integer;
begin
  Result := 0;
  ARetained := 0;
  Dir := ADirectory;
  if Dir = '' then Dir := '.';
  if not RetiredExecutableSweepAllowed(AOwnerRoot, Dir) then Exit;
  { faSymLink makes Unix FindFirst lstat entries, so a link reports itself
    instead of its target and is skipped below. }
  Entries := ListDirectoryEntries(Dir,
    RetiredExecutablePrefix + '*' + TmpPathExtension, faAnyFile or faSymLink);
  for i := 0 to High(Entries) do
  begin
    if not IsRetiredExecutableName(Entries[i].Name) then Continue;
    if (Entries[i].Attr and (faDirectory or faSymLink)) <> 0 then Continue;
    Full := IncludeTrailingPathDelimiter(Dir) + Entries[i].Name;
    if IsDirSymlinkOrJunction(Full) then Continue;
    { Revalidate the directory before each deletion so a link swapped in
      during the scan stops the sweep. }
    if not RetiredExecutableSweepAllowed(AOwnerRoot, Dir) then Break;
    if LongPathDeleteFile(Full) then
      Inc(Result)
    else
      Inc(ARetained);
  end;
end;

function MakeUniqueTmpPath(const ARoot, APrefix: string): string;
var
  Sequence: Cardinal;
begin
  repeat
    Sequence := Cardinal(InterlockedIncrement(TmpPathCounter));
    Result := IncludeTrailingPathDelimiter(ARoot)
            + APrefix + TmpPathDelimiter + ProcessIdStr + TmpPathDelimiter
            + EncodeBase36(TmpPathStartedAt) + TmpPathDelimiter
            + IntToStr(Int64(Sequence)) + TmpPathExtension;
  until (not LongPathFileExists(Result))
    and (not LongPathDirectoryExists(Result));
end;

function IsOwnTempName(const AName: string): Boolean;
var
  Stamp: string;
begin
  Result := False;
  if Copy(AName, Length(AName) - Length(TmpPathExtension) + 1, MaxInt)
    <> TmpPathExtension then Exit;
  Stamp := EncodeBase36(TmpPathStartedAt);
  Result := (Pos(TmpPathDelimiter + ProcessIdStr + TmpPathDelimiter + Stamp
    + TmpPathDelimiter, AName) > 0) or (Pos('.r-' + ProcessIdStr + '-' + Stamp
    + '-', AName) = 1);
end;

function MakeSiblingTmpPath(const APath, ATag: string): string;
var
  Dir: string;
begin
  { A bare filename has no directory component; ExtractFileDir yields ''
    and IncludeTrailingPathDelimiter('') would root the sibling at the
    filesystem root. The sibling of a bare relative path lives in the
    current directory. }
  Dir := ExtractFileDir(APath);
  if Dir = '' then Dir := '.';
  Result := MakeUniqueTmpPath(Dir,
    ExtractFileName(APath) + TmpPathDelimiter + ATag);
end;

function MakeTmpPath(const ATmpRoot, AHint: string): string;
const
  DirectoryCreateAttempts = 32;
var
  Attempt: Integer;
begin
  { ForceDirectories is process-local race-prone: when two processes recurse
    through the same missing hierarchy, one can lose an intermediate mkdir to
    EEXIST and return before the winner creates the final directory. Validate
    the postcondition and retry briefly while that competing creation lands. }
  for Attempt := 1 to DirectoryCreateAttempts do
  begin
    if LongPathDirectoryExists(ATmpRoot) then Break;
    LongPathForceDirectories(ATmpRoot);
    if LongPathDirectoryExists(ATmpRoot) then Break;
    Sleep(1);
  end;
  Result := MakeUniqueTmpPath(ATmpRoot, AHint);
end;

function IsDirSymlinkOrJunction(const APath: string): Boolean;
{$IFDEF UNIX}
var Info: BaseUnix.Stat;
begin
  if FpLstat(APath, Info) <> 0 then Exit(False);
  Result := FpS_ISLNK(Info.st_mode);
end;
{$ENDIF}
{$IFDEF MSWINDOWS}
var Attrs: Cardinal;
begin
  Attrs := Windows.GetFileAttributesW(PWideChar(WindowsExtendedPath(APath)));
  if Attrs = $FFFFFFFF then Exit(False);
  Result := (Attrs and $400) <> 0;  { FILE_ATTRIBUTE_REPARSE_POINT }
end;
{$ENDIF}

function RemoveDirLink(const APath: string): Boolean;
{$IFDEF UNIX}
begin
  Result := FpUnlink(APath) = 0;
end;
{$ENDIF}
{$IFDEF MSWINDOWS}
var Attrs: Cardinal;
begin
  Attrs := Windows.GetFileAttributesW(PWideChar(WindowsExtendedPath(APath)));
  if Attrs = $FFFFFFFF then Exit(False);
  if (Attrs and Windows.FILE_ATTRIBUTE_DIRECTORY) <> 0 then
    Result := Windows.RemoveDirectoryW(PWideChar(WindowsExtendedPath(APath)))
  else
    Result := Windows.DeleteFileW(PWideChar(WindowsExtendedPath(APath)));
end;
{$ENDIF}

function ReadLinkSnapshot(const APath: string; out AData: TBytes;
  out AIsDirectory: Boolean): Boolean;
{$IFDEF UNIX}
var
  Buffer: array[0..4095] of Char;
  Count: ssize_t;
begin
  AData := nil;
  AIsDirectory := False;
  Count := FpReadLink(PChar(APath), @Buffer[0], SizeOf(Buffer));
  if (Count < 0) or (Count = SizeOf(Buffer)) then Exit(False);
  SetLength(AData, Count);
  if Count > 0 then Move(Buffer[0], AData[0], Count);
  Result := True;
end;
{$ENDIF}
{$IFDEF MSWINDOWS}
var
  Attrs, Flags, Returned: Cardinal;
  Handle: THandle;
begin
  AData := nil;
  AIsDirectory := False;
  Attrs := Windows.GetFileAttributesW(PWideChar(WindowsExtendedPath(APath)));
  if (Attrs = $FFFFFFFF)
     or ((Attrs and Windows.FILE_ATTRIBUTE_REPARSE_POINT) = 0) then
    Exit(False);
  AIsDirectory := (Attrs and Windows.FILE_ATTRIBUTE_DIRECTORY) <> 0;
  Flags := FILE_FLAG_OPEN_REPARSE_POINT_LWPT;
  if AIsDirectory then Flags := Flags or FILE_FLAG_BACKUP_SEMANTICS_LWPT;
  Handle := Windows.CreateFileW(PWideChar(WindowsExtendedPath(APath)), 0,
    Windows.FILE_SHARE_READ or Windows.FILE_SHARE_WRITE
      or Windows.FILE_SHARE_DELETE, nil, Windows.OPEN_EXISTING, Flags, 0);
  if Handle = THandle(Windows.INVALID_HANDLE_VALUE) then Exit(False);
  try
    SetLength(AData, MAX_REPARSE_DATA_BUFFER_SIZE_LWPT);
    Result := Windows.DeviceIoControl(Handle,
      FSCTL_GET_REPARSE_POINT_LWPT, nil, 0, @AData[0], Length(AData),
      Returned, nil);
    if Result then SetLength(AData, Returned)
    else AData := nil;
  finally
    Windows.CloseHandle(Handle);
  end;
end;
{$ENDIF}

function WriteLinkSnapshot(const APath: string; const AData: TBytes;
  const AIsDirectory: Boolean): Boolean;
{$IFDEF UNIX}
var Target: string;
begin
  if Length(AData) = 0 then Target := ''
  else SetString(Target, PAnsiChar(@AData[0]), Length(AData));
  Result := FpSymlink(PChar(Target), PChar(APath)) = 0;
end;
{$ENDIF}
{$IFDEF MSWINDOWS}
var
  Flags, Returned: Cardinal;
  Handle: THandle;
begin
  Result := False;
  if Length(AData) = 0 then Exit;
  if AIsDirectory then
  begin
    if not Windows.CreateDirectoryW(PWideChar(WindowsExtendedPath(APath)),
      nil) then
      Exit;
  end
  else
  begin
    Handle := Windows.CreateFileW(PWideChar(WindowsExtendedPath(APath)),
      Windows.GENERIC_WRITE, 0, nil, Windows.CREATE_NEW,
      Windows.FILE_ATTRIBUTE_NORMAL, 0);
    if Handle = THandle(Windows.INVALID_HANDLE_VALUE) then Exit;
    Windows.CloseHandle(Handle);
  end;
  Flags := FILE_FLAG_OPEN_REPARSE_POINT_LWPT;
  if AIsDirectory then Flags := Flags or FILE_FLAG_BACKUP_SEMANTICS_LWPT;
  Handle := Windows.CreateFileW(PWideChar(WindowsExtendedPath(APath)),
    Windows.GENERIC_WRITE, 0, nil, Windows.OPEN_EXISTING, Flags, 0);
  if Handle <> THandle(Windows.INVALID_HANDLE_VALUE) then
    try
      Result := Windows.DeviceIoControl(Handle,
        FSCTL_SET_REPARSE_POINT_LWPT, @AData[0], Length(AData), nil, 0,
        Returned, nil);
    finally
      Windows.CloseHandle(Handle);
    end;
  if not Result then
    if AIsDirectory then
      Windows.RemoveDirectoryW(PWideChar(WindowsExtendedPath(APath)))
    else
      Windows.DeleteFileW(PWideChar(WindowsExtendedPath(APath)));
end;
{$ENDIF}

function CopyLinkObject(const ASrc, ADst: string): Boolean;
var Data: TBytes; IsDirectory: Boolean;
begin
  Result := ReadLinkSnapshot(ASrc, Data, IsDirectory)
    and WriteLinkSnapshot(ADst, Data, IsDirectory);
end;

function PathExists(const APath: string): Boolean; inline;
begin
  Result := LongPathFileExists(APath) or LongPathDirectoryExists(APath)
        or IsDirSymlinkOrJunction(APath);
end;

procedure RemovePath(const APath: string);
begin
  if IsDirSymlinkOrJunction(APath) then
  begin
    if not RemoveDirLink(APath) then
      raise EExtractError.CreateFmt('failed to remove link "%s"', [APath]);
    Exit;
  end;
  if LongPathDirectoryExists(APath) then
    WipeDir(APath)
  else if LongPathFileExists(APath) and not LongPathDeleteFile(APath) then
    raise EExtractError.CreateFmt('failed to delete "%s"', [APath]);
end;

{ faSymLink must be in the FindFirst mask: without it the enumeration
  stats THROUGH each link, so a dangling link (target already deleted —
  which the wipe itself produces when a link's target dir is wiped
  before the link's own entry comes up) is not returned at all,
  survives the wipe, and the final RemoveDir fails on the non-empty
  dir. Links are unlinked, never followed — wiping through one would
  destroy content outside APath. }
procedure WipeDir(const APath: string);
var Entries: TLWPTDirectoryEntries; i: Integer; Base, Full: string;
begin
  if IsDirSymlinkOrJunction(APath) then
  begin
    if not RemoveDirLink(APath) then
      raise EExtractError.CreateFmt('failed to remove link "%s"', [APath]);
    Exit;
  end;
  if not LongPathDirectoryExists(APath) then Exit;
  Base := DirectoryPrefix(APath);
  Entries := ListDirectoryEntries(APath, '*', faAnyFile or faSymLink);
  for i := 0 to High(Entries) do
  begin
    Full := Base + Entries[i].Name;
    if (Entries[i].Attr and faSymLink) <> 0 then
    begin
      if (Entries[i].Attr and faDirectory) <> 0 then
      begin
        if not RemoveDirLink(Full) then
          raise EExtractError.CreateFmt(
            'failed to remove link "%s"', [Full]);
      end
      else if not LongPathDeleteFile(Full) then
        raise EExtractError.CreateFmt('failed to delete "%s"', [Full]);
    end
    else if (Entries[i].Attr and faDirectory) <> 0 then
      WipeDir(Full)
    else if not LongPathDeleteFile(Full) then
      raise EExtractError.CreateFmt('failed to delete "%s"', [Full]);
  end;
  if not LongPathRemoveDir(APath) then
    raise EExtractError.CreateFmt('failed to remove directory "%s"', [APath]);
end;

const
  FileDigestPrefix = 'file:';
  CopyTag = 'copy';
  DisplacedTag = 'saved';
  IncomingTag = 'incoming';
  RollbackTag = 'rollback';
  DigestHexLength = 64;

function SnapshotPathHash(const APath: string): string; forward;

{$IFDEF UNIX}
const
  { AT_FDCWD }
  CurrentDirectoryFD = {$IF DEFINED(DARWIN)}-2{$ELSEIF DEFINED(DRAGONFLY)}-328243{$ELSE}-100{$ENDIF};
  {$IF DEFINED(LINUX) OR DEFINED(DARWIN)}
  ExchangeFlag = 2;  { RENAME_SWAP on macOS, RENAME_EXCHANGE on Linux }
  { The destination must be absent at the instant of the rename. }
  {$IFDEF DARWIN}
  NoReplaceFlag = $00000004;  { RENAME_EXCL }

function RenameWithFlags(AFrom: cint; AName: PChar; ATo: cint; ATarget: PChar;
  AFlags: cuint): cint; cdecl; external 'c' name 'renameatx_np';
  {$ELSE}
  NoReplaceFlag = 1;  { RENAME_NOREPLACE }

  {$IF defined(LINUX) and (defined(CPUAARCH64) or defined(CPUX86_64))}
{ The arm64 cross sysroot predates the libc wrapper for renameat2. The
  FPC 3.2.2 Linux x86-64 syscall unit also predates its syscall constant. }
function RenameWithFlags(AFrom: cint; AName: PChar; ATo: cint; ATarget: PChar;
  AFlags: cuint): cint;
const
  {$IF declared(syscall_nr_renameat2)}
  RenameNumber = syscall_nr_renameat2;
  {$ELSE}
  RenameNumber = 316;  { Linux x86-64 }
  {$ENDIF}
begin
  Result := Do_SysCall(RenameNumber, AFrom, TSysParam(AName), ATo,
    TSysParam(ATarget), AFlags);
end;
  {$ELSE}
function RenameWithFlags(AFrom: cint; AName: PChar; ATo: cint; ATarget: PChar;
  AFlags: cuint): cint; cdecl; external 'c' name 'renameat2';
  {$ENDIF}
  {$ENDIF}
  {$ENDIF}

{$IF DEFINED(FREEBSD) OR (DEFINED(LINUX) AND NOT DEFINED(CPU64))}
function StatusAt(ADirectory: cint; AName: PChar; var AInfo: BaseUnix.Stat;
  AFlags: cint): cint;
const
  { Free Pascal's name for the call differs between processors. Its 3.2.2 for
    FreeBSD has none and reads the record of FreeBSD 11, which this call
    fills. }
  {$IF DECLARED(syscall_nr_fstatat64)}
  StatusNumber = syscall_nr_fstatat64;
  {$ELSEIF DECLARED(syscall_nr_sys_fstatat64)}
  StatusNumber = syscall_nr_sys_fstatat64;
  {$ELSEIF DECLARED(syscall_nr_fstatat)}
  StatusNumber = syscall_nr_fstatat;
  {$ELSEIF DEFINED(FREEBSD)}
  StatusNumber = 493;
  {$ENDIF}
begin
  Result := Do_SysCall(StatusNumber, ADirectory, TSysParam(AName),
    TSysParam(@AInfo), AFlags);
  { Callers read the error where the other C calls leave it. }
  if Result <> 0 then InitC.cerrno := FpGetErrNo;
end;
{$ENDIF}

{$IF DEFINED(LINUX) OR DEFINED(DARWIN)}
function RenameExclusiveAt(AFrom: LongInt; AName: PChar; ATo: LongInt; ATarget: PChar): Boolean;
begin
  Result := RenameWithFlags(AFrom, AName, ATo, ATarget, NoReplaceFlag) = 0;
  {$IF NOT (defined(LINUX) and (defined(CPUAARCH64) or defined(CPUX86_64)))}
  { The Linux syscall above already sets the RTL errno. }
  if not Result then FpSetErrNo(InitC.cerrno);
  {$ENDIF}
end;
{$ELSE}
function LinkAt(AFrom: cint; AName: PChar; ATo: cint; ATarget: PChar;
  AFlags: cint): cint; cdecl; external 'c' name 'linkat';

{ FreeBSD before 15.1 and the other BSDs have no rename that refuses an
  existing destination. linkat and mkdirat do refuse one. So a file has both
  names for a moment, and a directory replaces an empty one made just before
  it. rename refuses to replace a directory that something was put into
  meanwhile. }
function RenameExclusiveAt(AFrom: LongInt; AName: PChar; ATo: LongInt; ATarget: PChar): Boolean;
const
  {$I LWPT.FileFlags.inc}
  PlaceholderMode = &700;
var
  ErrorCode: LongInt;
  Info: BaseUnix.Stat;
  RemoveFlag: cint;
begin
  Result := False;
  ErrorCode := 0;
  RemoveFlag := 0;
  if StatusAt(AFrom, AName, Info, NoFollowStatusFlag) <> 0 then
    ErrorCode := InitC.cerrno
  else if FpS_ISDIR(Info.st_mode) then
  begin
    RemoveFlag := RemoveDirectoryFlag;
    if MakeDirectoryAt(ATo, ATarget, PlaceholderMode) <> 0 then
      ErrorCode := InitC.cerrno
    else Result := RenameAt(AFrom, AName, ATo, ATarget) = 0;
  end
  else if LinkAt(AFrom, AName, ATo, ATarget, 0) <> 0 then
    ErrorCode := InitC.cerrno
  else
    { RemoveLeftoverName in another process may have removed it already. }
    Result := (UnlinkAt(AFrom, AName, 0) = 0) or (InitC.cerrno = ESysENOENT);
  if Result then Exit;
  if ErrorCode = 0 then
  begin
    ErrorCode := InitC.cerrno;
    UnlinkAt(ATo, ATarget, RemoveFlag);
  end;
  FpSetErrNo(ErrorCode);
end;
{$ENDIF}
{$ENDIF}

{$IF DEFINED(BSD) AND NOT DEFINED(DARWIN)}
procedure RemoveLeftoverName(const APath: string);
const
  Tags: array[0..3] of string = (CopyTag, IncomingTag, RollbackTag, DisplacedTag);
var
  Directory, Tag, Other: string;
  Entry: TLWPTDirectoryEntry;
  Info, OtherInfo: BaseUnix.Stat;
begin
  if (FpLStat(APath, Info) <> 0) or not FpS_ISREG(Info.st_mode)
    or (Info.st_nlink < 2) then Exit;
  Directory := ExtractFileDir(APath);
  if Directory = '' then Directory := '.';
  for Tag in Tags do
    for Entry in ListDirectoryEntries(Directory, ExtractFileName(APath)
      + TmpPathDelimiter + Tag + TmpPathDelimiter + '*' + TmpPathExtension, faAnyFile) do
    begin
      Other := DirectoryPrefix(Directory) + Entry.Name;
      if (FpLStat(Other, OtherInfo) = 0) and (OtherInfo.st_dev = Info.st_dev)
        and (OtherInfo.st_ino = Info.st_ino) then LongPathDeleteFile(Other);
    end;
end;
{$ENDIF}

function AtomicCreatePath(const ASrc, ADst: string): Boolean;
begin
  {$IFDEF UNIX}
  Result := RenameExclusiveAt(CurrentDirectoryFD, PChar(ASrc), CurrentDirectoryFD, PChar(ADst));
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Result := Windows.MoveFileExW(PWideChar(WindowsExtendedPath(ASrc)),
    PWideChar(WindowsExtendedPath(ADst)), MOVEFILE_WRITE_THROUGH_LWPT);
  {$ENDIF}
end;

function AtomicMoveFile(const ASrc, ADst: string): Boolean;
var Changed: Boolean;
begin
  Result := AtomicMoveFileIfUnchanged(ASrc, ADst, '', Changed);
end;

function AtomicMoveFileIfUnchanged(const ASrc, ADst, APreviousHash: string;
  out AChanged: Boolean; const ARequireAbsent: Boolean): Boolean;
var
  DstDir, StagedCopy: string;

  function PreviousStillCurrent: Boolean;
  begin
    if ARequireAbsent then
      AChanged := SnapshotPathHash(ADst) <> 'absent'
    else
      AChanged := (APreviousHash <> '') and
        (SnapshotPathHash(ADst) <> FileDigestPrefix + APreviousHash);
    Result := not AChanged;
  end;

  function Publish(const ASource: string): Boolean;
  begin
    if not ARequireAbsent then Exit(AtomicReplaceFile(ASource, ADst));
    {$IFDEF INSTALL_TESTING}
    if TestSeamValue('SAVE_BEFORE_PATCH_CREATE') = '1' then
      AtomicWriteBytes(ADst, DstDir, TBytes.Create(65));
    {$ENDIF}
    Result := AtomicCreatePath(ASource, ADst);
    if not Result then AChanged := PathExists(ADst);
  end;

begin
  AChanged := False;
  if not LongPathFileExists(ASrc) then Exit(False);
  DstDir := ExtractFileDir(ADst);
  if DstDir <> '' then LongPathForceDirectories(DstDir);
  { One same-filesystem replacement is the common path. Unlike renaming the
    old destination aside first, it creates no reader-visible gap on Unix; on
    Windows ReplaceFileW can leave the path briefly absent (see
    ReplaceFileInOneOperation). }
  if not PreviousStillCurrent then Exit(False);
  {$IF DEFINED(BSD) AND NOT DEFINED(DARWIN)}
  { Give a new file its second name only beside it, where RemoveLeftoverName
    looks for one. }
  if not ARequireAbsent and Publish(ASrc) then
  {$ELSE}
  if Publish(ASrc) then
  {$ENDIF}
  begin
    {$IFDEF INSTALL_TESTING}
    if (APreviousHash <> '') and (ExtractFileName(ADst) = MANIFEST_FILE)
       and not LongPathFileExists(ASrc + RollbackMarkerSuffix)
       and (TestSeamValue('FAIL_REPLACE_CLEANUP') = '1') then
      raise EExtractError.Create('injected failure cleaning up a completed replacement');
    {$ENDIF}
    Exit(True);
  end;

  if AChanged then Exit(False);
  { EXDEV (or its Windows equivalent): copy to a unique sibling on the
    destination filesystem, then perform the same one-operation replacement.
    A crash can leave the sibling or source behind. Readers never see a
    partial copy at the destination, but on Windows the path can briefly
    disappear during replacement. }
  StagedCopy := MakeSiblingTmpPath(ADst, CopyTag);
  Result := False;
  try
    if not CopyFileContent(ASrc, StagedCopy) then Exit;
    if not PreviousStillCurrent then Exit;
    if not Publish(StagedCopy) then Exit;
    { Publication is already complete. A failed source cleanup is recoverable
      residue, not a failed move that should trigger rollback of the new path. }
    LongPathDeleteFile(ASrc);
    Result := True;
  finally
    if LongPathFileExists(StagedCopy) then LongPathDeleteFile(StagedCopy);
  end;
end;

function AtomicMoveDir(const ASrc, ADst: string): Boolean;
var
  DstDir, Backup: string;
  SourceIsLink: Boolean;

  procedure RestoreBackup;
  begin
    if Backup = '' then Exit;
    if PathExists(ADst) then RemovePath(ADst);
    if PathExists(Backup) then LongPathRenameFile(Backup, ADst);
  end;

begin
  SourceIsLink := IsDirSymlinkOrJunction(ASrc);
  if (not LongPathDirectoryExists(ASrc)) and (not SourceIsLink) then
    Exit(False);
  DstDir := ExtractFileDir(ExcludeTrailingPathDelimiter(ADst));
  if DstDir <> '' then LongPathForceDirectories(DstDir);
  Backup := '';
  Result := False;

  if PathExists(ADst) then
  begin
    Backup := MakeSiblingTmpPath(ExcludeTrailingPathDelimiter(ADst), 'old');
    if not LongPathRenameFile(ADst, Backup) then Exit(False);
  end;

  try
    Result := LongPathRenameFile(ASrc, ADst);
    if (not Result) and (not SourceIsLink) then
    begin
      { EXDEV path: recursive copy + wipe-source. The old destination
        remains recoverable until the copy finishes. }
      LongPathForceDirectories(ADst);
      CopyDirTree(ASrc, ADst);
      WipeDir(ASrc);
      Result := LongPathDirectoryExists(ADst);
    end;

    if Result then
    begin
      if Backup <> '' then RemovePath(Backup);
      Exit;
    end;

    RestoreBackup;
  except
    RestoreBackup;
    raise;
  end;
end;

function SnapshotPathHash(const APath: string): string;
var LinkData: TBytes; LinkIsDirectory: Boolean;
begin
  { A link is a committed filesystem object in its own right. Hash its raw
    target/reparse data, not the tree currently reached through it, so rollback
    preserves both the original type and target even when it is dangling. }
  if IsDirSymlinkOrJunction(APath) then
  begin
    if not ReadLinkSnapshot(APath, LinkData, LinkIsDirectory) then
      raise EExtractError.CreateFmt(
        'failed to read retained link metadata for "%s"', [APath]);
    if LinkIsDirectory then Result := 'link-dir:' + SHA256Hex(LinkData)
    else Result := 'link-file:' + SHA256Hex(LinkData);
  end
  else if LongPathDirectoryExists(APath) then
    Result := 'tree:' + HashTree(APath)
  else if LongPathFileExists(APath) then
    Result := FileDigestPrefix + SHA256File(APath)
  else
    Result := 'absent';
end;

{ Copy the current transaction target below the caller-owned rollback root.
  The live destination remains readable until publication's final swap. A
  sidecar records both the destination and validated content identity, so an
  interrupted transaction can be recovered before tmp cleanup. }
function AtomicRetainPath(const APath, ATmpRoot, AHint: string;
  out ABackupPath: string; const APublishedHash: string): Boolean;
var Meta: TStringList; Expected, Actual: string;
begin
  ABackupPath := MakeTmpPath(ATmpRoot, 'rollback-' + AHint);
  Expected := SnapshotPathHash(APath);
  Result := False;
  try
    if Expected = 'absent' then
      Actual := 'absent'
    else if IsDirSymlinkOrJunction(APath) then
    begin
      if not CopyLinkObject(APath, ABackupPath) then Exit;
      Actual := SnapshotPathHash(ABackupPath);
    end
    else if LongPathFileExists(APath) and not IsDirSymlinkOrJunction(APath) then
    begin
      if not CopyFileContent(APath, ABackupPath) then Exit;
      Actual := SnapshotPathHash(ABackupPath);
    end
    else
    begin
      LongPathForceDirectories(ABackupPath);
      CopyDirTree(APath, ABackupPath);
      Actual := SnapshotPathHash(ABackupPath);
    end;
    if Actual <> Expected then Exit;
    Meta := TStringList.Create;
    try
      Meta.Add(APath);
      Meta.Add(Expected);
      if APublishedHash <> '' then Meta.Add(FileDigestPrefix + APublishedHash);
      AtomicWriteText(ABackupPath + RollbackMarkerSuffix, ATmpRoot, Meta);
    finally
      Meta.Free;
    end;
    Result := True;
  except
    AtomicRemovePath(ABackupPath);
    AtomicRemovePath(ABackupPath + RollbackMarkerSuffix);
    raise;
  end;
end;

function AtomicRemovePath(const APath: string): Boolean;
begin
  Result := True;
  if not PathExists(APath) then Exit;
  try
    RemovePath(APath);
  except
    Result := False;
  end;
end;

function IsPrefixedDigest(const AValue, APrefix: string): Boolean;
var i: Integer;
begin
  Result := (Length(AValue) = Length(APrefix) + DigestHexLength)
    and (Copy(AValue, 1, Length(APrefix)) = APrefix);
  if not Result then Exit;
  for i := Length(APrefix) + 1 to Length(AValue) do
    if not (AValue[i] in ['0'..'9', 'a'..'f']) then Exit(False);
end;

{ ATarget is a new name that nothing else uses. The BSDs' exclusive rename
  is not one step, and could remove a file saved in between. }
function MoveAside(const APath, ATarget: string): Boolean;
begin
  {$IF DEFINED(LINUX) OR DEFINED(DARWIN) OR DEFINED(MSWINDOWS)}
  Result := AtomicCreatePath(APath, ATarget);
  {$ELSE}
  Result := FpRename(APath, ATarget) = 0;
  {$ENDIF}
end;

{ Claim the candidate before checking its bytes. If an editor saved
  between the journal check and the rename, return that exact object
  without replacing anything that arrived afterwards. }
function RemovePublishedFile(const APath, APublished: string): Boolean;
var
  Held: string;
  Unchanged: Boolean;
begin
  Held := MakeSiblingTmpPath(APath, RollbackTag);
  {$IFDEF INSTALL_TESTING}
  if TestSeamValue('SAVE_BEFORE_PATCH_ROLLBACK') = '1' then
    AtomicWriteBytes(APath, ExtractFileDir(APath), TBytes.Create(66));
  {$ENDIF}
  if not MoveAside(APath, Held) then Exit(not PathExists(APath));
  Result := False;
  Unchanged := False;
  try
    Unchanged := SnapshotPathHash(Held) = APublished;
    {$IFDEF INSTALL_TESTING}
    if TestSeamValue('FAIL_PATCH_ROLLBACK_DELETE') = '1' then Exit;
    {$ENDIF}
    if Unchanged then Result := LongPathDeleteFile(Held);
  finally
    if not Result then
    begin
      if AtomicCreatePath(Held, APath) then
        { Restoring an editor save is success. Restoring a file we
          could not delete must keep the journal available for repair. }
        Result := not Unchanged
      else WriteLn(StdErr, 'warning: concurrent edit retained at ', Held);
    end;
  end;
end;

function ReplaceAuthoredPatch(const ASrc, ADst, AExpectedHash: string;
  out AChanged: Boolean; const ARecovery: Boolean): Boolean;
var
  Stage, Displaced, Expected, Published: string;
  Exchanged: Boolean;
begin
  Result := False;
  Expected := FileDigestPrefix + AExpectedHash;
  AChanged := SnapshotPathHash(ADst) <> Expected;
  if AChanged then Exit;
  Stage := MakeSiblingTmpPath(ADst, IncomingTag);
  Displaced := MakeSiblingTmpPath(ADst, DisplacedTag);
  if not CopyFileContent(ASrc, Stage) then Exit;
  Exchanged := False;
  try
    Published := SnapshotPathHash(Stage);
    if (Published <> SnapshotPathHash(ASrc)) or (Published = 'absent') then Exit;
    {$IFDEF INSTALL_TESTING}
    if (not ARecovery and (TestSeamValue('SAVE_DURING_PATCH') = 'replace'))
       or (ARecovery and (TestSeamValue('SAVE_DURING_PATCH') = 'rollback')) then
      AtomicWriteBytes(ADst, ExtractFileDir(ADst), TBytes.Create(68));
    {$ENDIF}
    {$IF DEFINED(LINUX) OR DEFINED(DARWIN)}
    { The swapped-out path now contains the exact object we displaced. }
    Displaced := Stage;
    Exchanged := RenameWithFlags(CurrentDirectoryFD, PChar(Stage),
      CurrentDirectoryFD, PChar(ADst), ExchangeFlag) = 0;
    {$ELSE}
    {$IFDEF MSWINDOWS}
    Exchanged := LWPTReplaceFileW(PWideChar(WindowsExtendedPath(ADst)),
      PWideChar(WindowsExtendedPath(Stage)), PWideChar(WindowsExtendedPath(Displaced)),
      0, nil, nil);
    {$ELSE}
    { The BSDs cannot swap two names. }
    Exchanged := MoveAside(ADst, Displaced) and AtomicCreatePath(Stage, ADst);
    {$ENDIF}
    if not Exchanged and PathExists(Displaced) then
      if not AtomicCreatePath(Displaced, ADst) then
        WriteLn(StdErr, 'warning: retained displaced file at ', Displaced);
    {$ENDIF}
    if not Exchanged then Exit;
    if SnapshotPathHash(Displaced) = Expected then
    begin
      if not LongPathDeleteFile(Displaced) then
        WriteLn(StdErr, 'warning: previous patch retained at ', Displaced);
      Exit(True);
    end;
    AChanged := True;
    { A second editor may already own the destination. Restore the
      displaced version exclusively or leave BOTH versions recoverable. }
    if not RemovePublishedFile(ADst, Published) or not AtomicCreatePath(Displaced, ADst) then
      WriteLn(StdErr, 'warning: concurrent edit retained at ', Displaced);
  finally
    if not Exchanged and LongPathFileExists(Stage) then LongPathDeleteFile(Stage);
  end;
end;

{$IF NOT DEFINED(LINUX) AND NOT DEFINED(DARWIN) AND NOT DEFINED(MSWINDOWS)}
{ The BSDs cannot swap two names, so a process that stops within
  ReplaceAuthoredPatch can leave ADestination absent and its last content
  beside it. Give that file its name back. False when a file stays there that
  only the user can place: an editor's save, or any on a file system without
  hard links. }
function RestoreDisplaced(const ADestination, AExpected, APublished: string): Boolean;
var
  Directory, Digest, Saved, Retained: string;
  Entry: TLWPTDirectoryEntry;
begin
  Result := True;
  if PathExists(ADestination) then Exit;
  Retained := '';
  Directory := ExtractFileDir(ADestination);
  if Directory = '' then Directory := '.';
  for Entry in ListDirectoryEntries(Directory, ExtractFileName(ADestination)
    + TmpPathDelimiter + DisplacedTag + TmpPathDelimiter + '*', faAnyFile) do
  begin
    Saved := DirectoryPrefix(Directory) + Entry.Name;
    Digest := SnapshotPathHash(Saved);
    if ((Digest = AExpected) or (Digest = APublished))
      and AtomicCreatePath(Saved, ADestination) then Exit;
    Retained := Saved;
  end;
  Result := Retained = '';
  if not Result then
    WriteLn(StdErr, 'warning: "', ADestination, '" is missing and "', Retained,
      '" holds its last content. Rename that file back or remove it, then try again');
end;
{$ENDIF}

function ReadRetainedPath(const ABackupPath: string;
  out ADestination, AExpected, APublished: string): Boolean;
var Meta: TStringList;
begin
  Result := False;
  if (ABackupPath = '') or not LongPathFileExists(ABackupPath + RollbackMarkerSuffix) then Exit;
  Meta := TStringList.Create;
  try
    LoadProtectedStrings(Meta, ABackupPath + RollbackMarkerSuffix);
    if (Meta.Count < 2) or (Meta.Count > 3) or (Meta[0] = '') then Exit;
    ADestination := Meta[0];
    AExpected := Meta[1];
    APublished := '';
    if Meta.Count = 3 then
    begin
      APublished := Meta[2];
      if not IsPrefixedDigest(APublished, FileDigestPrefix)
        or ((AExpected <> 'absent') and
          not IsPrefixedDigest(AExpected, FileDigestPrefix)) then Exit;
    end;
    Result := SnapshotPathHash(ABackupPath) = AExpected;
  finally
    Meta.Free;
  end;
end;

function AtomicRetainedDestination(const ABackupPath: string;
  out AAuthored: Boolean): string;
var Expected, Published: string;
begin
  if not ReadRetainedPath(ABackupPath, Result, Expected, Published) then
    Result := '';
  AAuthored := (Result <> '') and (Published <> '');
end;

{ Recheck even after transaction preflight. Live rollback also uses this
  path directly. An absent snapshot removes only the new publication. }
function AtomicRestorePath(const ABackupPath, ADestination: string): Boolean;
var
  Destination, Expected, Published: string;
  Changed: Boolean;
begin
  {$IFDEF INSTALL_TESTING}
  if SameText(TestSeamValue('THROW_RESTORE_FOR'),
       ExtractFileName(ExcludeTrailingPathDelimiter(ADestination))) then
    raise EExtractError.CreateFmt(
      'injected restore exception for "%s"', [ADestination]);
  {$ENDIF}
  Result := False;
  if not ReadRetainedPath(ABackupPath, Destination, Expected, Published)
    or (Destination <> ADestination) then Exit;
  if Published <> '' then
  begin
    {$IF NOT DEFINED(LINUX) AND NOT DEFINED(DARWIN) AND NOT DEFINED(MSWINDOWS)}
    if not RestoreDisplaced(ADestination, Expected, Published) then Exit;
    {$ENDIF}
    { A partial transaction may never have published, or another
      writer may have saved or deleted the file since publication. }
    if SnapshotPathHash(ADestination) <> Published then
    begin
      AtomicDiscardRetainedPath(ABackupPath);
      Exit(True);
    end;
    if Expected = 'absent' then
    begin
      { Only remove the file we published. Never recursively remove a
        directory if another writer changes the path during recovery. }
      Result := RemovePublishedFile(ADestination, Published);
      if Result then AtomicDiscardRetainedPath(ABackupPath);
      Exit;
    end;
    if SameText(ExtractFileName(ADestination), MANIFEST_FILE) then
    begin
      if not AtomicMoveFileIfUnchanged(ABackupPath, ADestination,
        Copy(Published, Length(FileDigestPrefix) + 1, DigestHexLength), Changed)
        and not Changed then Exit;
    end
    else if not ReplaceAuthoredPatch(ABackupPath, ADestination,
      Copy(Published, Length(FileDigestPrefix) + 1, DigestHexLength), Changed, True)
      and not Changed then Exit;
    AtomicDiscardRetainedPath(ABackupPath);
    Exit(True);
  end;
  if Expected = 'absent' then
  begin
    Result := AtomicRemovePath(ADestination);
    if Result then AtomicRemovePath(ABackupPath + RollbackMarkerSuffix);
    Exit;
  end;
  if not AtomicRemovePath(ADestination) then Exit(False);
  if LongPathFileExists(ABackupPath)
    and not IsDirSymlinkOrJunction(ABackupPath) then
    Result := AtomicMoveFile(ABackupPath, ADestination)
  else
    Result := AtomicMoveDir(ABackupPath, ADestination);
  if Result then AtomicRemovePath(ABackupPath + RollbackMarkerSuffix);
end;

procedure AtomicDiscardRetainedPath(const ABackupPath: string);
begin
  if ABackupPath = '' then Exit;
  AtomicRemovePath(ABackupPath);
  AtomicRemovePath(ABackupPath + RollbackMarkerSuffix);
end;

{$IFDEF MSWINDOWS}
{ A committed ReplaceFileW leaves the old destination at its backup name.
  Windows refuses to delete that file while a process maps it as an image
  (the running `lwpt.exe` during a self-hosted rebuild) and reports access
  denied or a sharing violation. Only those in-use failures are tolerated:
  the destination already holds the complete replacement, and renaming a
  mapped image is permitted, so the backup moves to a retired-image name
  that later executable replacements and `lwpt repair` delete once no
  process uses it. Scheduling deletion at reboot is the last resort when the
  rename is refused; any other outcome keeps the strict failure. }
function RetireInUseReplaceBackup(const ABackupPath: string;
  ADeleteError: LongWord): Boolean;
var
  BackupPathW, RetiredPathW: UnicodeString;
begin
  Result := False;
  if (ADeleteError <> Windows.ERROR_ACCESS_DENIED)
    and (ADeleteError <> Windows.ERROR_SHARING_VIOLATION) then Exit;
  BackupPathW := WindowsExtendedPath(ABackupPath);
  RetiredPathW := WindowsExtendedPath(
    MakeRetiredExecutablePath(ExtractFileDir(ABackupPath)));
  if Windows.MoveFileExW(PWideChar(BackupPathW), PWideChar(RetiredPathW),
    MOVEFILE_WRITE_THROUGH_LWPT) then Exit(True);
  Result := Windows.MoveFileExW(PWideChar(BackupPathW), nil,
    MOVEFILE_DELAY_UNTIL_REBOOT_LWPT);
end;
{$ENDIF}

{ Replace a file in one filesystem operation. Unlike AtomicMoveFile this
  helper never renames the old destination aside itself. On Unix rename(2)
  leaves no missing-path window. On Windows ReplaceFileW moves the replaced
  file to its backup name before moving the replacement in (its
  ERROR_UNABLE_TO_MOVE_REPLACEMENT_2 contract; Wine does both renames on
  every call), so a reader can briefly find the path absent. Readers that
  must not mistake that for a missing file coordinate with the writer; see
  docs/contributor/tooling.md. It is intentionally strict: callers must stage the
  source on the same filesystem as the destination. ARetireInUseBackup is
  set only by AtomicReplaceExecutable. }
function ReplaceFileInOneOperation(const ASrc, ADst: string;
  ARetireInUseBackup: Boolean): Boolean;
var
  DstDir: string;
  {$IFDEF MSWINDOWS}
  BackupPath: string;
  BackupPathW, DstPathW, SrcPathW: UnicodeString;
  DeleteError, ReplaceError: LongWord;
  {$ENDIF}
begin
  {$IFDEF UNIX}
  if not FileExists(ASrc) then Exit(False);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  if not WindowsFileExists(ASrc) then Exit(False);
  {$ENDIF}
  DstDir := ExtractFileDir(ADst);
  if DstDir <> '' then LongPathForceDirectories(DstDir);
  {$IFDEF UNIX}
  Result := FpRename(PChar(ASrc), PChar(ADst)) = 0;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  { ReplaceFileW requests delete sharing for the replaced file, so a retained
    read handle opened with FILE_SHARE_DELETE keeps serving the old bytes while
    the path changes atomically. A named sibling backup makes ReplaceFileW's
    partial-failure states recoverable: error 1177 moves the old destination to
    that backup, so restore it before reporting failure. MoveFileEx cannot
    provide the open-reader contract. If the destination merely disappeared
    before ReplaceFileW opened it, use the ordinary no-destination move only
    while the staged source is still present. }
  SrcPathW := WindowsExtendedPath(ASrc);
  DstPathW := WindowsExtendedPath(ADst);
  if WindowsPathExists(ADst) then
  begin
    BackupPath := MakeWindowsReplaceBackupPath(ADst);
    BackupPathW := WindowsExtendedPath(BackupPath);
    Result := LWPTReplaceFileW(PWideChar(DstPathW), PWideChar(SrcPathW),
      PWideChar(BackupPathW), 0, nil, nil);
    if Result then
    begin
      if WindowsPathExists(BackupPath) then
        if not Windows.DeleteFileW(PWideChar(BackupPathW)) then
        begin
          DeleteError := Windows.GetLastError;
          if not (ARetireInUseBackup
            and RetireInUseReplaceBackup(BackupPath, DeleteError)) then
            raise EExtractError.CreateFmt(
              'atomic replacement of "%s" left its retained backup', [ADst]);
        end;
      Exit;
    end;
    ReplaceError := Windows.GetLastError;
    if ReplaceError = ERROR_UNABLE_TO_MOVE_REPLACEMENT_2_LWPT then
    begin
      if (not WindowsPathExists(BackupPath))
        or not Windows.MoveFileExW(PWideChar(BackupPathW),
          PWideChar(DstPathW), MOVEFILE_WRITE_THROUGH_LWPT) then
        raise EExtractError.CreateFmt(
          'atomic replacement of "%s" could not restore its retained backup',
          [ADst]);
      Exit(False);
    end;
    if WindowsPathExists(BackupPath)
      and not Windows.DeleteFileW(PWideChar(BackupPathW)) then
      raise EExtractError.CreateFmt(
        'atomic replacement of "%s" could not remove its unused backup',
        [ADst]);
    if WindowsPathExists(ADst) or not WindowsPathExists(ASrc) then Exit(False);
  end;
  Result := Windows.MoveFileExW(PWideChar(SrcPathW), PWideChar(DstPathW),
    MOVEFILE_WRITE_THROUGH_LWPT);
  {$ENDIF}
end;

function AtomicReplaceFile(const ASrc, ADst: string): Boolean;
begin
  Result := ReplaceFileInOneOperation(ASrc, ADst, False);
end;

function AtomicReplaceExecutable(const ASrc, ADst,
  AOwnerRoot: string): Boolean;
{$IFDEF MSWINDOWS}
var
  Retained: Integer;
{$ENDIF}
begin
  Result := ReplaceFileInOneOperation(ASrc, ADst, True);
  {$IFDEF MSWINDOWS}
  { Earlier self-hosted rebuilds retire the image they ran from; once that
    process exits its retired image becomes deletable. }
  if Result then
    RemoveRetiredExecutables(AOwnerRoot, ExtractFileDir(ADst), Retained);
  {$ENDIF}
end;

procedure EnsureDstDir(const ADst: string);
var D: string;
begin
  D := ExtractFileDir(ADst);
  if D <> '' then LongPathForceDirectories(D);
end;

const
  { TFileStream.Create's default rights; the process umask still applies. }
  PROTECTED_CREATE_PERMISSIONS = &666;
{$IFDEF UNIX}
  { Darwin's BaseUnix declares FD_CLOEXEC; Linux FPC 3.2.2 does not. POSIX
    fixes the value at 1. }
  {$IFDEF LINUX}
  FD_CLOEXEC_LWPT = 1;
  {$ELSE}
  FD_CLOEXEC_LWPT = FD_CLOEXEC;
  {$ENDIF}
{$ENDIF}

{$IFDEF OBJECTSTORE_TESTING}
type
  TLWPTProcessHandleSetupObservation = record
    ThreadID: TThreadID;
    Contended: Boolean;
    Depth: Integer;
    Entered: Boolean;
  end;

var
  ProcessHandleSetupObservationCriticalSection: TRTLCriticalSection;
  ProcessHandleSetupObservations: array of TLWPTProcessHandleSetupObservation;

function ProcessHandleSetupObservationIndex(
  const AThreadID: TThreadID): Integer;
var
  Index: Integer;
begin
  for Index := 0 to High(ProcessHandleSetupObservations) do
    if ProcessHandleSetupObservations[Index].ThreadID = AThreadID then
      Exit(Index);
  Result := Length(ProcessHandleSetupObservations);
  SetLength(ProcessHandleSetupObservations, Result + 1);
  ProcessHandleSetupObservations[Result] :=
    Default(TLWPTProcessHandleSetupObservation);
  ProcessHandleSetupObservations[Result].ThreadID := AThreadID;
end;

procedure RecordProcessHandleSetupContention;
var
  Index: Integer;
begin
  EnterCriticalSection(ProcessHandleSetupObservationCriticalSection);
  try
    { Resolve the index first: it may grow and move the array. }
    Index := ProcessHandleSetupObservationIndex(GetCurrentThreadId);
    ProcessHandleSetupObservations[Index].Contended := True;
  finally
    LeaveCriticalSection(ProcessHandleSetupObservationCriticalSection);
  end;
end;

procedure RecordProcessHandleSetupDepth(const ADelta: Integer);
var
  Index: Integer;
begin
  EnterCriticalSection(ProcessHandleSetupObservationCriticalSection);
  try
    Index := ProcessHandleSetupObservationIndex(GetCurrentThreadId);
    Inc(ProcessHandleSetupObservations[Index].Depth, ADelta);
    if ADelta > 0 then
    begin
      ProcessHandleSetupObservations[Index].Entered := True;
      ProcessHandleSetupObservations[Index].Contended := False;
    end;
  finally
    LeaveCriticalSection(ProcessHandleSetupObservationCriticalSection);
  end;
end;

procedure ResetProcessHandleSetupObservation;
var
  Index, Kept: Integer;
begin
  EnterCriticalSection(ProcessHandleSetupObservationCriticalSection);
  try
    { A thread that holds the guard right now keeps its depth. }
    Kept := 0;
    for Index := 0 to High(ProcessHandleSetupObservations) do
      if ProcessHandleSetupObservations[Index].Depth > 0 then
      begin
        ProcessHandleSetupObservations[Kept] :=
          ProcessHandleSetupObservations[Index];
        ProcessHandleSetupObservations[Kept].Contended := False;
        ProcessHandleSetupObservations[Kept].Entered := False;
        Inc(Kept);
      end;
    SetLength(ProcessHandleSetupObservations, Kept);
  finally
    LeaveCriticalSection(ProcessHandleSetupObservationCriticalSection);
  end;
end;

function ObserveProcessHandleSetup(
  const AThreadID: TThreadID): TLWPTProcessHandleSetupFlags;
var
  Index: Integer;
begin
  Result := [];
  EnterCriticalSection(ProcessHandleSetupObservationCriticalSection);
  try
    for Index := 0 to High(ProcessHandleSetupObservations) do
      if ProcessHandleSetupObservations[Index].ThreadID = AThreadID then
      begin
        if ProcessHandleSetupObservations[Index].Contended then
          Include(Result, phfContended);
        if ProcessHandleSetupObservations[Index].Depth > 0 then
          Include(Result, phfHeld);
        if ProcessHandleSetupObservations[Index].Entered then
          Include(Result, phfEntered);
        Exit;
      end;
  finally
    LeaveCriticalSection(ProcessHandleSetupObservationCriticalSection);
  end;
end;
{$ENDIF}

procedure BeginProcessHandleSetup;
begin
  {$IFDEF OBJECTSTORE_TESTING}
  { Record contention only after a real failed attempt on the guard itself,
    so an observer never mistakes an uncontended thread for a blocked one. }
  if System.TryEnterCriticalSection(ProcessHandleSetupCriticalSection) = 0 then
  begin
    RecordProcessHandleSetupContention;
    EnterCriticalSection(ProcessHandleSetupCriticalSection);
  end;
  RecordProcessHandleSetupDepth(1);
  {$ELSE}
  EnterCriticalSection(ProcessHandleSetupCriticalSection);
  {$ENDIF}
end;

procedure EndProcessHandleSetup;
begin
  {$IFDEF OBJECTSTORE_TESTING}
  RecordProcessHandleSetupDepth(-1);
  {$ENDIF}
  LeaveCriticalSection(ProcessHandleSetupCriticalSection);
end;

destructor TLWPTProtectedFileStream.Destroy;
begin
  if Handle <> THandle(-1) then FileClose(Handle);
  inherited Destroy;
end;

{$IFDEF UNIX}
function ProtectedOpenFlags(const AMode: Word): LongInt;
begin
  if (AMode and fmCreate) = fmCreate then
    Exit(O_RDWR or O_CREAT or O_TRUNC);
  case AMode and (fmOpenRead or fmOpenWrite or fmOpenReadWrite) of
    fmOpenWrite: Result := O_WRONLY;
    fmOpenReadWrite: Result := O_RDWR;
  else
    Result := O_RDONLY;
  end;
end;
{$ENDIF}

{$IFDEF MSWINDOWS}
const
  PROTECTED_READ_SHARING_RETRY_SLEEP_MILLISECONDS = 10;

type
  TRtlGetLastNtStatus = function: LongWord; stdcall;

var
  RtlGetLastNtStatusProc: TRtlGetLastNtStatus = nil;

procedure InitWindowsNtStatus;
var
  Module: Windows.HMODULE;
begin
  Module := Windows.GetModuleHandle('ntdll.dll');
  if Module <> 0 then
    RtlGetLastNtStatusProc := TRtlGetLastNtStatus(
      Windows.GetProcAddress(Module, 'RtlGetLastNtStatus'));
end;

function MarkFileForRemoval(const AHandle: THandle): Boolean;
const
  FileDispositionInfoClass = 4;
var
  DeleteOnClose: Byte;
begin
  { FILE_DISPOSITION_INFO contains one BOOLEAN. }
  DeleteOnClose := 1;
  Result := SetWindowsFileInformation(AHandle, FileDispositionInfoClass,
    @DeleteOnClose, SizeOf(DeleteOnClose));
end;

function LastWindowsNtStatus: LongWord;
begin
  if Assigned(RtlGetLastNtStatusProc) then
    Result := RtlGetLastNtStatusProc
  else
    Result := 0;
end;

{ Opens AWidePath for reading with read, write, and delete sharing, so
  neither an atomic replacement's rename handle nor a later replacement
  conflicts with it. Retries ERROR_SHARING_VIOLATION (a briefly held handle
  without read sharing) and ERROR_ACCESS_DENIED caused by
  STATUS_DELETE_PENDING (a concurrent delete or replace while another
  FILE_SHARE_DELETE handle is closing) within
  PROTECTED_READ_SHARING_RETRY_MILLISECONDS. Persistent ACL denials
  (STATUS_ACCESS_DENIED) fail immediately. Returns INVALID_HANDLE_VALUE with
  AErrorCode, ANtStatus, and GetLastError set on failure. APath names the
  file for the test hook. The handle is non-inheritable. }
function OpenSharedReadHandleStatus(const AWidePath: UnicodeString;
  const APath: string; out AErrorCode, ANtStatus: LongWord;
  const AExtraFlags: LongWord): THandle;
var
  StartedAt: QWord;
  Retryable: Boolean;
begin
  AErrorCode := 0;
  ANtStatus := 0;
  StartedAt := GetTickCount64;
  repeat
    Result := Windows.CreateFileW(PWideChar(AWidePath), Windows.GENERIC_READ,
      Windows.FILE_SHARE_READ or Windows.FILE_SHARE_WRITE
        or Windows.FILE_SHARE_DELETE, nil, Windows.OPEN_EXISTING,
      Windows.FILE_ATTRIBUTE_NORMAL or AExtraFlags, 0);
    if Result <> THandle(Windows.INVALID_HANDLE_VALUE) then Exit;
    ANtStatus := LastWindowsNtStatus;
    AErrorCode := Windows.GetLastError;
    Retryable := (AErrorCode = Windows.ERROR_SHARING_VIOLATION)
      or ((AErrorCode = Windows.ERROR_ACCESS_DENIED)
        and (ANtStatus = StatusDeletePending));
    if (not Retryable)
      or (GetTickCount64 - StartedAt
        >= PROTECTED_READ_SHARING_RETRY_MILLISECONDS) then
    begin
      Windows.SetLastError(AErrorCode);
      Exit;
    end;
    {$IFDEF OBJECTSTORE_TESTING}
    InterLockedIncrement(ProtectedReadSharingRetries);
    if Assigned(ProtectedReadSharingRetryTestHook) then
      ProtectedReadSharingRetryTestHook(APath);
    {$ENDIF}
    SysUtils.Sleep(PROTECTED_READ_SHARING_RETRY_SLEEP_MILLISECONDS);
  until False;
end;

function OpenSharedReadHandle(const AWidePath: UnicodeString;
  const APath: string): THandle;
var
  ErrorCode, NtStatus: LongWord;
begin
  Result := OpenSharedReadHandleStatus(AWidePath, APath, ErrorCode, NtStatus);
end;
{$ENDIF}

function OpenProtectedFileStream(const APath: string;
  const AMode: Word): TLWPTProtectedFileStream;
var
  Handle: THandle;
  {$IFDEF UNIX}
  Descriptor, ErrorCode: LongInt;
  Info: BaseUnix.Stat;
  {$ENDIF}
begin
  {$IFDEF UNIX}
  Descriptor := OpenProtectedDescriptor(APath, ProtectedOpenFlags(AMode),
    PROTECTED_CREATE_PERMISSIONS);
  if Descriptor < 0 then
  begin
    ErrorCode := FpGetErrNo;
    if (AMode and fmCreate) = fmCreate then
      raise EFCreateError.CreateFmt('Unable to create file "%s": %s',
        [APath, SysErrorMessage(ErrorCode)]);
    raise EFOpenError.CreateFmt('Unable to open file "%s": %s',
      [APath, SysErrorMessage(ErrorCode)]);
  end;
  { TFileStream refuses directories; keep that contract. }
  if FpFStat(Descriptor, Info) <> 0 then
  begin
    ErrorCode := FpGetErrNo;
    FpClose(Descriptor);
    raise EFOpenError.CreateFmt('Unable to open file "%s": %s',
      [APath, SysErrorMessage(ErrorCode)]);
  end;
  if FpS_ISDIR(Info.st_mode) then
  begin
    FpClose(Descriptor);
    raise EFOpenError.CreateFmt('Unable to open file "%s": is a directory',
      [APath]);
  end;
  Handle := THandle(Descriptor);
  {$ELSE}
  { Windows file handles are created non-inheritable. The extended-length
    spelling keeps deep toolkit state reachable past MAX_PATH. }
  if (AMode and fmCreate) = fmCreate then
  begin
    Handle := FileCreate(WindowsExtendedPath(APath), AMode and not fmCreate,
      PROTECTED_CREATE_PERMISSIONS);
    if Handle = THandle(-1) then
      raise EFCreateError.CreateFmt('Unable to create file "%s": %s',
        [APath, SysErrorMessage(GetLastOSError)]);
  end
  else if ((AMode and 3) = fmOpenRead)
    and ((AMode and $F0) = fmShareDenyNone) then
  begin
    Handle := OpenSharedReadHandle(WindowsExtendedPath(APath), APath);
    if Handle = THandle(-1) then
      raise EFOpenError.CreateFmt('Unable to open file "%s": %s',
        [APath, SysErrorMessage(GetLastOSError)]);
  end
  else
  begin
    Handle := FileOpen(WindowsExtendedPath(APath), AMode);
    if Handle = THandle(-1) then
      raise EFOpenError.CreateFmt('Unable to open file "%s": %s',
        [APath, SysErrorMessage(GetLastOSError)]);
  end;
  {$ENDIF}
  Result := TLWPTProtectedFileStream.Create(Handle);
  {$IFDEF UNIX}
  Result.FRegular := FpS_ISREG(Info.st_mode);
  {$ENDIF}
end;

function TLWPTProtectedFileStream.RegularFile: Boolean;
begin
  {$IFDEF UNIX}
  Result := FRegular;
  {$ELSE}
  Result := Windows.GetFileType(Handle) = FILE_TYPE_DISK;
  {$ENDIF}
end;

{$IFDEF UNIX}
function OpenProtectedDescriptor(const APath: string; const AFlags: LongInt;
  const APermissions: LongInt): LongInt;
begin
  Result := OpenProtectedDescriptorAt(CurrentDirectoryFD, APath, AFlags,
    APermissions);
end;

function OpenAt(ADirectory: cint; APath: PChar; AFlags: cint): cint;
  cdecl; varargs; external 'c' name 'openat';

function OpenProtectedDescriptorAt(const ADirectory: LongInt;
  const APath: string; const AFlags, APermissions: LongInt): LongInt;
const
  { On 32-bit Linux, open fails for a file over 2 GiB without this flag.
    FpOpen adds it itself. }
  {$IF DEFINED(LINUX) AND NOT DEFINED(CPU64)}
  LargeFileFlag = O_LARGEFILE;
  {$ELSE}
  LargeFileFlag = 0;
  {$ENDIF}
var
  ErrorCode: LongInt;
begin
  BeginProcessHandleSetup;
  try
    repeat
      if ADirectory = CurrentDirectoryFD then
        Result := FpOpen(PChar(APath), AFlags, APermissions)
      else
      begin
        Result := OpenAt(ADirectory, PChar(APath), AFlags or LargeFileFlag,
          APermissions);
        { The libc call and the RTL have different errno storage on Linux. }
        if Result < 0 then FpSetErrNo(InitC.cerrno);
      end;
    until (Result >= 0) or (FpGetErrNo <> ESysEINTR);
    if Result < 0 then Exit;
    {$IFDEF OBJECTSTORE_TESTING}
    if Assigned(ProtectedOpenBeforeProtectionTestHook) then
      ProtectedOpenBeforeProtectionTestHook(APath);
    {$ENDIF}
    if FpFcntl(Result, F_SETFD, FD_CLOEXEC_LWPT) <> 0 then
    begin
      ErrorCode := FpGetErrNo;
      FpClose(Result);
      FpSetErrNo(ErrorCode);
      Result := -1;
      Exit;
    end;
    {$IFDEF OBJECTSTORE_TESTING}
    if Assigned(ProtectedOpenAfterProtectionTestHook) then
      ProtectedOpenAfterProtectionTestHook(APath, Result);
    {$ENDIF}
  finally
    EndProcessHandleSetup;
  end;
end;
{$ENDIF}

procedure LoadProtectedStrings(const AStrings: TStrings; const APath: string);
var
  Stream: TLWPTProtectedFileStream;
begin
  Stream := OpenProtectedFileStream(APath, fmOpenRead or fmShareDenyNone);
  try
    AStrings.LoadFromStream(Stream);
  finally
    Stream.Free;
  end;
end;

procedure AtomicWriteText(const ADst: string;
  const ATmpRoot: string; const AContent: TStringList);
var Tmp: string; Stream: TLWPTProtectedFileStream;
begin
  { The destination name adds no uniqueness and can push a project-local
    staging path past Windows' directory-path ceiling in a deep checkout. }
  Tmp := MakeTmpPath(ATmpRoot, 'write');
  EnsureDstDir(ADst);
  Stream := OpenProtectedFileStream(Tmp, fmCreate);
  try
    AContent.SaveToStream(Stream);
  finally
    Stream.Free;
  end;
  { The common same-filesystem path is one replacement operation and avoids
    AtomicMoveFile's recoverable sibling backup, whose longer name can exceed
    the Windows path ceiling in a deep project. Keep its EXDEV fallback. }
  if AtomicReplaceFile(Tmp, ADst) then Exit;
  if not AtomicMoveFile(Tmp, ADst) then
  begin
    LongPathDeleteFile(Tmp);
    raise EExtractError.CreateFmt(
      'atomic write of "%s" failed (could not commit tmp file)', [ADst]);
  end;
end;

procedure AtomicWriteBytes(const ADst, ATmpRoot: string; const ABytes: TBytes);
var Tmp: string; Stream: TLWPTProtectedFileStream;
begin
  Tmp := MakeTmpPath(ATmpRoot, 'write');
  EnsureDstDir(ADst);
  Stream := OpenProtectedFileStream(Tmp, fmCreate);
  try
    if Length(ABytes) > 0 then Stream.WriteBuffer(ABytes[0], Length(ABytes));
  finally
    Stream.Free;
  end;
  if AtomicReplaceFile(Tmp, ADst) then Exit;
  if not AtomicMoveFile(Tmp, ADst) then
  begin
    LongPathDeleteFile(Tmp);
    raise EExtractError.CreateFmt(
      'atomic write of "%s" failed (could not commit tmp file)', [ADst]);
  end;
end;

{ Sha256 of a TBytes for the [resolved].archiveHash field. The same hex
  shape as HashTree ('sha256:<hex>') so callers can compare directly. }
function SHA256BytesPrefixed(const ABytes: TBytes): string;
begin
  Result := 'sha256:' + SHA256Hex(ABytes);
end;

{$IF DEFINED(DARWIN)}
{ These symbols are exported by the libSystem LWPT already links. }
function CommonCryptoSHA256Init(var AContext: TSHA256Context): LongInt;
  cdecl; external 'c' name 'CC_SHA256_Init';
function CommonCryptoSHA256Update(var AContext: TSHA256Context;
  AData: Pointer; ACount: UInt32): LongInt;
  cdecl; external 'c' name 'CC_SHA256_Update';
function CommonCryptoSHA256Final(ADigest: PByte;
  var AContext: TSHA256Context): LongInt;
  cdecl; external 'c' name 'CC_SHA256_Final';

procedure SHA256Init(var AContext: TSHA256Context);
begin
  if CommonCryptoSHA256Init(AContext) <> 1 then
    raise EVerifyError.Create('CommonCrypto SHA-256 initialization failed');
end;

procedure SHA256Update(var AContext: TSHA256Context; const AData;
  const ACount: SizeInt);
var
  Cursor: PByte;
  Remaining: SizeInt;
  Count: UInt32;
begin
  Cursor := @AData;
  Remaining := ACount;
  while Remaining > 0 do
  begin
    { CommonCrypto takes a 32-bit count even on a 64-bit host. }
    if Remaining > High(UInt32) then Count := High(UInt32)
    else Count := UInt32(Remaining);
    if CommonCryptoSHA256Update(AContext, Cursor, Count) <> 1 then
      raise EVerifyError.Create('CommonCrypto SHA-256 update failed');
    Inc(Cursor, Count);
    Dec(Remaining, Count);
  end;
end;

procedure SHA256Final(var AContext: TSHA256Context;
  out ADigest: TSHA256Digest);
begin
  if CommonCryptoSHA256Final(@ADigest[0], AContext) <> 1 then
    raise EVerifyError.Create('CommonCrypto SHA-256 finalization failed');
  FillChar(AContext, SizeOf(AContext), 0);
  {$IFDEF OBJECTSTORE_TESTING}
  Inc(NativeSHA256Count);
  {$ENDIF}
end;
{$ELSEIF DEFINED(MSWINDOWS)}
type
  TBCryptOpenAlgorithmProvider = function(out AHandle: Pointer;
    AAlgorithm, AImplementation: PWideChar; AFlags: LongWord): LongInt; stdcall;
  TBCryptCreateHash = function(AProvider: Pointer; out AHash: Pointer;
    AObject: Pointer; AObjectSize: LongWord; ASecret: Pointer;
    ASecretSize, AFlags: LongWord): LongInt; stdcall;
  TBCryptHashData = function(AHash, AData: Pointer;
    ACount, AFlags: LongWord): LongInt; stdcall;
  TBCryptFinishHash = function(AHash, ADigest: Pointer;
    ADigestSize, AFlags: LongWord): LongInt; stdcall;
  TBCryptDestroyHash = function(AHash: Pointer): LongInt; stdcall;
  TBCryptCloseAlgorithmProvider = function(AProvider: Pointer;
    AFlags: LongWord): LongInt; stdcall;

var
  BCryptCreateHash: TBCryptCreateHash;
  BCryptHashData: TBCryptHashData;
  BCryptFinishHash: TBCryptFinishHash;
  BCryptDestroyHash: TBCryptDestroyHash;
  BCryptCloseAlgorithmProvider: TBCryptCloseAlgorithmProvider;
  SHA256Provider: Pointer;
  SHA256Module: THandle;

procedure InitWindowsSHA256;
var
  SystemPath: array[0..MAX_PATH] of WideChar;
  PathLength: UInt32;
  DLLPath: UnicodeString;
  Module: THandle;
  OpenProvider: TBCryptOpenAlgorithmProvider;
begin
  { Resolve the system DLL by its full path. The CLI already imports it for
    BCryptGenRandom, but programs that only use this unit may not. }
  PathLength := GetSystemDirectoryW(@SystemPath[0], Length(SystemPath));
  if (PathLength = 0) or (PathLength >= Length(SystemPath)) then Exit;
  SetString(DLLPath, PWideChar(@SystemPath[0]), PathLength);
  DLLPath := DLLPath + '\bcrypt.dll';
  Module := LoadLibraryW(PWideChar(DLLPath));
  if Module = 0 then Exit;
  OpenProvider := TBCryptOpenAlgorithmProvider(GetProcAddress(Module,
    'BCryptOpenAlgorithmProvider'));
  BCryptCreateHash := TBCryptCreateHash(GetProcAddress(Module,
    'BCryptCreateHash'));
  BCryptHashData := TBCryptHashData(GetProcAddress(Module, 'BCryptHashData'));
  BCryptFinishHash := TBCryptFinishHash(GetProcAddress(Module,
    'BCryptFinishHash'));
  BCryptDestroyHash := TBCryptDestroyHash(GetProcAddress(Module,
    'BCryptDestroyHash'));
  BCryptCloseAlgorithmProvider := TBCryptCloseAlgorithmProvider(
    GetProcAddress(Module, 'BCryptCloseAlgorithmProvider'));
  if Assigned(OpenProvider) and Assigned(BCryptCreateHash)
    and Assigned(BCryptHashData) and Assigned(BCryptFinishHash)
    and Assigned(BCryptDestroyHash) and Assigned(BCryptCloseAlgorithmProvider) then
  begin
    if OpenProvider(SHA256Provider, 'SHA256', nil, 0) >= 0 then
    begin
      SHA256Module := Module;
      Exit;
    end;
    SHA256Provider := nil;
  end;
  Windows.FreeLibrary(Module);
end;

procedure SHA256Discard(var AContext: TSHA256Context);
begin
  if AContext.Hash <> nil then
  begin
    BCryptDestroyHash(AContext.Hash);
    AContext.Hash := nil;
    {$IFDEF OBJECTSTORE_TESTING}
    System.InterlockedDecrement(NativeSHA256ActiveCount);
    {$ENDIF}
  end;
end;

procedure SHA256Init(var AContext: TSHA256Context);
begin
  AContext.Hash := nil;
  if SHA256Provider = nil then
    raise EVerifyError.Create('CNG SHA-256 provider unavailable');
  { Windows 7 and newer allocate the hash object for a nil object buffer.
    BCryptDestroyHash also frees that storage. }
  if BCryptCreateHash(SHA256Provider, AContext.Hash, nil, 0, nil, 0, 0) < 0 then
  begin
    AContext.Hash := nil;
    raise EVerifyError.Create('CNG SHA-256 hash creation failed');
  end;
  {$IFDEF OBJECTSTORE_TESTING}
  System.InterlockedIncrement(NativeSHA256ActiveCount);
  {$ENDIF}
end;

procedure SHA256Update(var AContext: TSHA256Context; const AData;
  const ACount: SizeInt);
var
  Cursor: PByte;
  Remaining: SizeInt;
  Count: LongWord;
begin
  Cursor := @AData;
  Remaining := ACount;
  while Remaining > 0 do
  begin
    {$IFDEF CPU64}
    if Remaining > High(LongWord) then Count := High(LongWord)
    else
    {$ENDIF}
      Count := LongWord(Remaining);
    if BCryptHashData(AContext.Hash, Cursor, Count, 0) < 0 then
    begin
      SHA256Discard(AContext);
      raise EVerifyError.Create('CNG SHA-256 update failed');
    end;
    Inc(Cursor, Count);
    Dec(Remaining, Count);
  end;
end;

procedure SHA256Final(var AContext: TSHA256Context;
  out ADigest: TSHA256Digest);
begin
  try
    if BCryptFinishHash(AContext.Hash, @ADigest[0], SizeOf(ADigest), 0) < 0 then
      raise EVerifyError.Create('CNG SHA-256 finalization failed');
  finally
    SHA256Discard(AContext);
  end;
  {$IFDEF OBJECTSTORE_TESTING}
  Inc(NativeSHA256Count);
  {$ENDIF}
end;
{$ELSE}
{$IFDEF LWPT_SHA256_INSTRUCTIONS}
  {$I LWPT.SHA256.Instructions.inc}
{$ENDIF}

{ SHA-256 performs intentional modular arithmetic on 32-bit values
  (Cardinals): the compression loop's `temp1 := h + s1 + ch + K[t] + W[t]`
  and `W[t] := W[t-16] + s0 + W[t-7] + s1` deliberately wrap on
  overflow — that's how the algorithm produces correct hashes. FPC's
  range check ({$R+}) detects the intermediate Int64-promoted sums
  exceeding Cardinal's range and raises EangeError. Disable range
  checking inside this function so the modular arithmetic runs as
  written. The unit tests (NIST vectors) did not catch this because
  the test compiler did not pass -Cr then; lwpt's dev build does, and
  the network-source archive-hash path was the first call site to hit
  it after the matching ADR. }
{$PUSH}{$R-}{$Q-}
procedure SHA256Transform(var AContext: TSHA256Context;
  const ABlock: array of Byte);
const
  K: array[0..63] of Cardinal = (
    $428a2f98,$71374491,$b5c0fbcf,$e9b5dba5,$3956c25b,$59f111f1,$923f82a4,$ab1c5ed5,
    $d807aa98,$12835b01,$243185be,$550c7dc3,$72be5d74,$80deb1fe,$9bdc06a7,$c19bf174,
    $e49b69c1,$efbe4786,$0fc19dc6,$240ca1cc,$2de92c6f,$4a7484aa,$5cb0a9dc,$76f988da,
    $983e5152,$a831c66d,$b00327c8,$bf597fc7,$c6e00bf3,$d5a79147,$06ca6351,$14292967,
    $27b70a85,$2e1b2138,$4d2c6dfc,$53380d13,$650a7354,$766a0abb,$81c2c92e,$92722c85,
    $a2bfe8a1,$a81a664b,$c24b8b70,$c76c51a3,$d192e819,$d6990624,$f40e3585,$106aa070,
    $19a4c116,$1e376c08,$2748774c,$34b0bcb5,$391c0cb3,$4ed8aa4a,$5b9cca4f,$682e6ff3,
    $748f82ee,$78a5636f,$84c87814,$8cc70208,$90befffa,$a4506ceb,$bef9a3f7,$c67178f2);
var
  W: array[0..63] of Cardinal;
  t: Integer;
  a,b,c,d,e,f,g,h, s0,s1, ch, maj, temp1, temp2: Cardinal;

  function RotR(x: Cardinal; n: Byte): Cardinal; inline;
  begin
    Result := (x shr n) or (x shl (32 - n));
  end;

begin
    {$IFDEF LWPT_SHA256_INSTRUCTIONS}
    if AContext.UseInstructions then
    begin
      SHA256CompressInstructions(@AContext.State, @ABlock[0], @K
        {$IFDEF CPUX86_64}, @SHA256_BYTE_SHUFFLE{$ENDIF});
      {$IFDEF OBJECTSTORE_TESTING}
      Inc(SHA256InstructionBlocks);
      {$ENDIF}
      Exit;
    end;
    {$ENDIF}
    for t := 0 to 15 do
      W[t] := (Cardinal(ABlock[t*4    ]) shl 24) or
              (Cardinal(ABlock[t*4 + 1]) shl 16) or
              (Cardinal(ABlock[t*4 + 2]) shl 8) or
              (Cardinal(ABlock[t*4 + 3]));
    for t := 16 to 63 do
    begin
      s0 := RotR(W[t-15],7) xor RotR(W[t-15],18) xor (W[t-15] shr 3);
      s1 := RotR(W[t-2],17) xor RotR(W[t-2],19) xor (W[t-2] shr 10);
      W[t] := W[t-16] + s0 + W[t-7] + s1;
    end;

    a:=AContext.State[0]; b:=AContext.State[1];
    c:=AContext.State[2]; d:=AContext.State[3];
    e:=AContext.State[4]; f:=AContext.State[5];
    g:=AContext.State[6]; h:=AContext.State[7];

    for t := 0 to 63 do
    begin
      s1   := RotR(e,6) xor RotR(e,11) xor RotR(e,25);
      ch   := (e and f) xor ((not e) and g);
      temp1:= h + s1 + ch + K[t] + W[t];
      s0   := RotR(a,2) xor RotR(a,13) xor RotR(a,22);
      maj  := (a and b) xor (a and c) xor (b and c);
      temp2:= s0 + maj;
      h:=g; g:=f; f:=e; e:=d + temp1;
      d:=c; c:=b; b:=a; a:=temp1 + temp2;
    end;

    Inc(AContext.State[0],a); Inc(AContext.State[1],b);
    Inc(AContext.State[2],c); Inc(AContext.State[3],d);
    Inc(AContext.State[4],e); Inc(AContext.State[5],f);
    Inc(AContext.State[6],g); Inc(AContext.State[7],h);
end;

procedure SHA256Init(var AContext: TSHA256Context);
begin
  FillChar(AContext, SizeOf(AContext), 0);
  {$IFDEF LWPT_SHA256_INSTRUCTIONS}
  AContext.UseInstructions := SHA256InstructionsAvailable
    {$IFDEF OBJECTSTORE_TESTING}and not SHA256ForcePortable{$ENDIF};
  {$ENDIF}
  AContext.State[0]:=$6a09e667; AContext.State[1]:=$bb67ae85;
  AContext.State[2]:=$3c6ef372; AContext.State[3]:=$a54ff53a;
  AContext.State[4]:=$510e527f; AContext.State[5]:=$9b05688c;
  AContext.State[6]:=$1f83d9ab; AContext.State[7]:=$5be0cd19;
end;

procedure SHA256Update(var AContext: TSHA256Context; const AData;
  const ACount: SizeInt);
var
  Count: SizeInt;
  Take: Integer;
  Cursor: PByte;
begin
  if ACount <= 0 then Exit;
  Cursor := @AData;
  Count := ACount;
  Inc(AContext.TotalLength, Count);
  while Count > 0 do
  begin
    Take := SizeOf(AContext.Buffer) - AContext.BufferLength;
    if Take > Count then Take := Count;
    Move(Cursor^, AContext.Buffer[AContext.BufferLength], Take);
    Inc(Cursor, Take);
    Inc(AContext.BufferLength, Take);
    Dec(Count, Take);
    if AContext.BufferLength = SizeOf(AContext.Buffer) then
    begin
      SHA256Transform(AContext, AContext.Buffer);
      AContext.BufferLength := 0;
    end;
  end;
end;

procedure SHA256Final(var AContext: TSHA256Context;
  out ADigest: TSHA256Digest);
var
  BitLength: QWord;
  Index: Integer;
begin
  BitLength := AContext.TotalLength * 8;
  AContext.Buffer[AContext.BufferLength] := $80;
  Inc(AContext.BufferLength);
  if AContext.BufferLength > 56 then
  begin
    FillChar(AContext.Buffer[AContext.BufferLength],
      SizeOf(AContext.Buffer) - AContext.BufferLength, 0);
    SHA256Transform(AContext, AContext.Buffer);
    AContext.BufferLength := 0;
  end;
  FillChar(AContext.Buffer[AContext.BufferLength],
    56 - AContext.BufferLength, 0);
  for Index := 0 to 7 do
    AContext.Buffer[63 - Index] := Byte((BitLength shr (8 * Index)) and $FF);
  SHA256Transform(AContext, AContext.Buffer);

  for Index := 0 to 7 do
  begin
    ADigest[Index*4    ] := Byte((AContext.State[Index] shr 24) and $FF);
    ADigest[Index*4 + 1] := Byte((AContext.State[Index] shr 16) and $FF);
    ADigest[Index*4 + 2] := Byte((AContext.State[Index] shr 8) and $FF);
    ADigest[Index*4 + 3] := Byte( AContext.State[Index]         and $FF);
  end;
  FillChar(AContext, SizeOf(AContext), 0);
end;
{$POP}
{$ENDIF}

function SHA256Bytes(const AData: TBytes): TSHA256Digest;
var
  Context: TSHA256Context;
begin
  SHA256Init(Context);
  if Length(AData) > 0 then SHA256Update(Context, AData[0], Length(AData));
  SHA256Final(Context, Result);
end;

function SHA256DigestHex(const ADigest: TSHA256Digest): string;
var
  Index: Integer;
begin
  Result := '';
  for Index := 0 to High(ADigest) do
    Result := Result + LowerCase(IntToHex(ADigest[Index], 2));
end;

function SHA256Hex(const AData: TBytes): string;
begin
  Result := SHA256DigestHex(SHA256Bytes(AData));
end;

function SHA256Stream(AStream: TStream;
  AProgress: TSHA256Progress): string;
var
  Buffer: array[0..65535] of Byte;
  Context: TSHA256Context;
  Digest: TSHA256Digest;
  ReadCount: Integer;
  {$IF (DEFINED(DARWIN) OR DEFINED(MSWINDOWS)) AND DEFINED(OBJECTSTORE_TESTING)}
  NativeCount: SizeInt;
  {$ENDIF}
begin
  AStream.Position := 0;
  try
    SHA256Init(Context);
    repeat
      if Assigned(AProgress) then AProgress;
      ReadCount := AStream.Read(Buffer[0], SizeOf(Buffer));
      if ReadCount > 0 then
        SHA256Update(Context, Buffer[0], ReadCount);
    until ReadCount = 0;
    if Assigned(AProgress) then AProgress;
    {$IF (DEFINED(DARWIN) OR DEFINED(MSWINDOWS)) AND DEFINED(OBJECTSTORE_TESTING)}
    NativeCount := NativeSHA256Count;
    {$ENDIF}
    SHA256Final(Context, Digest);
    {$IF (DEFINED(DARWIN) OR DEFINED(MSWINDOWS)) AND DEFINED(OBJECTSTORE_TESTING)}
    Inc(NativeSHA256StreamCount, NativeSHA256Count - NativeCount);
    {$ENDIF}
    Result := SHA256DigestHex(Digest);
  finally
    {$IFDEF MSWINDOWS}
    SHA256Discard(Context);
    {$ENDIF}
    AStream.Position := 0;
  end;
end;

function SHA256File(const APath: string): string;
var
  Stream: TLWPTProtectedFileStream;
begin
  if not LongPathFileExists(APath) then Exit('');
  Stream := OpenProtectedFileStream(APath, fmOpenRead or fmShareDenyNone);
  try
    Result := SHA256Stream(Stream);
  finally
    Stream.Free;
  end;
end;

function CanonicalTreeHashPath(const APath: string;
  const ASourceDelimiter: Char): string;
begin
  { Replace only the caller's native delimiter: backslashes are valid
    filename characters on POSIX and must remain hash input there. }
  Result := StringReplace(APath, ASourceDelimiter,
    TREE_HASH_PATH_SEPARATOR, [rfReplaceAll]);
end;

{ Normalize a hashed file's bytes so the tree digest is independent of
  checkout line endings: a CRLF Windows working tree must hash the same
  as the LF tree the lockfile was written from. The content analogue of
  CanonicalTreeHashPath / #116. Text files: every CRLF (#13#10) becomes
  LF (#10); a lone CR is left as-is (git's convention). Binary files —
  any that contain a NUL byte, the standard git heuristic — are hashed
  VERBATIM, so their exact bytes are never altered. LF-committed content
  is unchanged by this, so every existing lockfile keeps verifying.

  The collapse is intentional and does not weaken artifact integrity:
  CRLF and LF forms of the same NUL-free text hash alike ON PURPOSE, so
  a CRLF checkout of the extracted modules verifies against an LF-written
  lockfile. computedHash's job is "was the installed tree modified",
  where a checkout-introduced line-ending flip is a false positive to be
  tolerated, not detected. Byte-exact integrity of the fetched package is
  a separate anchor: archiveHash is the raw SHA-256 of the .tar.gz (never
  normalized), and `install --frozen` checks it alongside this tree hash.
  So the only computedHash pre-images that collide are line-ending
  variants of identical text; any real byte change to the source-of-truth
  archive is still caught. }
function NormalizeTreeHashContent(const ABytes: TBytes): TBytes;
var
  Read, Write, Len : Integer;
begin
  Len := Length(ABytes);
  { Binary guard: a single NUL byte means hash verbatim — bail before
    allocating a normalized copy. }
  for Read := 0 to Len - 1 do
    if ABytes[Read] = TREE_HASH_BYTE_NUL then Exit(ABytes);
  { Single pass: size the output once at the input length, drop the CR of
    every CRLF pair in place, then trim to the bytes actually written. }
  SetLength(Result, Len);
  Write := 0;
  Read := 0;
  while Read < Len do
  begin
    if (ABytes[Read] = TREE_HASH_BYTE_CR) and (Read + 1 < Len)
       and (ABytes[Read + 1] = TREE_HASH_BYTE_LF) then
      Inc(Read)
    else
    begin
      Result[Write] := ABytes[Read];
      Inc(Write);
      Inc(Read);
    end;
  end;
  SetLength(Result, Write);
end;

{ ===========================================================================
  Tree digests.

  HashTree is the framed `sha256-tree2` digest of ADR-0052, the value of
  every schema-v4 computedHash. It covers regular files and file links whose target
  resolves, read through the link. Directory links are never descended into
  (a link cycle would recurse forever, and the linked bytes are hashed where
  they really live) and dangling links are skipped, so a CopyDirTree copy
  hashes like its source. faSymLink must be in the FindFirst mask or the
  attribute is not reported and links look like plain directories (or,
  dangling, vanish entirely).
  =========================================================================== }

{ Fold-order comparator for tree paths: ASCII case-insensitive,
  byte-wise, ordinal tiebreak — a platform-independent pin of the order every
  lockfile was written with. TStringList.Sort compares with AnsiCompareText,
  which is ASCII-uppercase byte compare on POSIX but CompareStringW
  WORD-SORT on Windows, where '-' is primary-ignorable: the same tree of
  hyphenated filenames folds in a different order and the digest diverges
  with byte-identical content ("tree hash mismatch" on a Windows checkout —
  the third guise of the #78 family, after path separators (#116) and the
  fingerprint join). Verified byte-for-byte against a real divergence:
  ASCII-CI order reproduces the POSIX-written lockfile digest exactly; the
  hyphen-ignoring order reproduces the Windows disk digest exactly. Framing
  (ADR-0052) would make any deterministic order sound, but a third order
  adds risk for nothing, so `sha256-tree2` keeps this one. }
function TreeHashPathCompare(AList: TStringList;
  AIndex1, AIndex2: Integer): Integer;
var
  A, B : string;
  i, LA, LB : Integer;
  CA, CB : Char;
begin
  A := AList[AIndex1];
  B := AList[AIndex2];
  LA := Length(A);
  LB := Length(B);
  i := 1;
  while (i <= LA) and (i <= LB) do
  begin
    CA := A[i];
    CB := B[i];
    if CA in ['a'..'z'] then Dec(CA, 32);
    if CB in ['a'..'z'] then Dec(CB, 32);
    if CA <> CB then Exit(Ord(CA) - Ord(CB));
    Inc(i);
  end;
  Result := LA - LB;
  { Case-insensitively equal but distinct paths (a case collision the
    default Windows/macOS filesystems cannot even host): break the tie
    ordinally so the order is still deterministic everywhere ('A.pas'
    before 'a.pas'). }
  if Result = 0 then Result := CompareStr(A, B);
end;

function IsTreeDigest(const AValue: string): Boolean;
begin
  Result := IsPrefixedDigest(AValue, TREE_DIGEST_PREFIX);
end;

function IsWellFormedTreePath(const APath: RawByteString): Boolean;
var
  i, Len, Extra: Integer;
  B, Second: Byte;
  CodePoint: LongWord;
  k: Integer;
begin
  Len := Length(APath);
  if Len = 0 then Exit(False);
  i := 1;
  while i <= Len do
  begin
    B := Ord(APath[i]);
    if B = 0 then Exit(False);
    if B < $80 then
    begin
      Inc(i);
      Continue;
    end;
    if (B and $E0) = $C0 then
    begin
      Extra := 1;
      CodePoint := B and $1F;
    end
    else if (B and $F0) = $E0 then
    begin
      Extra := 2;
      CodePoint := B and $0F;
    end
    else if (B and $F8) = $F0 then
    begin
      Extra := 3;
      CodePoint := B and $07;
    end
    else
      Exit(False);
    if i + Extra > Len then Exit(False);
    for k := 1 to Extra do
    begin
      Second := Ord(APath[i + k]);
      if (Second and $C0) <> $80 then Exit(False);
      CodePoint := (CodePoint shl 6) or (Second and $3F);
    end;
    { Shortest form only, no surrogate code points, nothing above
      U+10FFFF. }
    case Extra of
      1: if CodePoint < $80 then Exit(False);
      2: if (CodePoint < $800)
            or ((CodePoint >= $D800) and (CodePoint <= $DFFF)) then
           Exit(False);
      3: if (CodePoint < $10000) or (CodePoint > $10FFFF) then Exit(False);
    end;
    Inc(i, Extra + 1);
  end;
  Result := True;
end;

function EscapeTreePath(const APath: RawByteString): string;
var i: Integer; B: Byte;
begin
  Result := '';
  for i := 1 to Length(APath) do
  begin
    B := Ord(APath[i]);
    if (B >= $20) and (B < $7F) and (B <> Ord('\')) then
      Result := Result + Chr(B)
    else
      Result := Result + '\x' + LowerCase(IntToHex(B, 2));
  end;
end;

function StrictUTF16ToUTF8(const AName: UnicodeString;
  out AUTF8: RawByteString): Boolean;
var
  i, Len, Written: Integer;
  Unit1, Unit2: Word;
  CodePoint: LongWord;
  Buffer: string;

  procedure Emit(AByte: LongWord);
  begin
    Inc(Written);
    Buffer[Written] := Chr(Byte(AByte));
  end;

begin
  AUTF8 := '';
  Len := Length(AName);
  { Four UTF-8 bytes at most per code unit pair; three per single unit. }
  SetLength(Buffer, 3 * Len);
  Written := 0;
  i := 1;
  while i <= Len do
  begin
    Unit1 := Ord(AName[i]);
    if (Unit1 >= $D800) and (Unit1 <= $DBFF) then
    begin
      if i = Len then Exit(False);
      Unit2 := Ord(AName[i + 1]);
      if (Unit2 < $DC00) or (Unit2 > $DFFF) then Exit(False);
      CodePoint := $10000 + ((LongWord(Unit1) - $D800) shl 10)
        + (LongWord(Unit2) - $DC00);
      Inc(i, 2);
    end
    else if (Unit1 >= $DC00) and (Unit1 <= $DFFF) then
      Exit(False)
    else
    begin
      CodePoint := Unit1;
      Inc(i);
    end;
    if CodePoint < $80 then
      Emit(CodePoint)
    else if CodePoint < $800 then
    begin
      Emit($C0 or (CodePoint shr 6));
      Emit($80 or (CodePoint and $3F));
    end
    else if CodePoint < $10000 then
    begin
      Emit($E0 or (CodePoint shr 12));
      Emit($80 or ((CodePoint shr 6) and $3F));
      Emit($80 or (CodePoint and $3F));
    end
    else
    begin
      Emit($F0 or (CodePoint shr 18));
      Emit($80 or ((CodePoint shr 12) and $3F));
      Emit($80 or ((CodePoint shr 6) and $3F));
      Emit($80 or (CodePoint and $3F));
    end;
  end;
  SetLength(Buffer, Written);
  AUTF8 := Buffer;
  Result := True;
end;

function EscapeUTF16Name(const AName: UnicodeString): string;
var i: Integer; CodeUnit: Word;
begin
  Result := '';
  for i := 1 to Length(AName) do
  begin
    CodeUnit := Ord(AName[i]);
    if (CodeUnit >= $20) and (CodeUnit < $7F) and (CodeUnit <> Ord('\')) then
      Result := Result + Chr(CodeUnit)
    else
      Result := Result + '\u' + LowerCase(IntToHex(CodeUnit, 4));
  end;
end;

procedure RaiseMalformedTreePath(const ARoot, AEscaped, AEncoding: string);
begin
  raise EVerifyError.CreateFmt(
    'cannot hash the tree at %s: the name "%s" is not well-formed %s. A '
    + 'tree digest (ADR-0052) covers only paths that hash the same on every '
    + 'platform; rename the file.', [ARoot, AEscaped, AEncoding]);
end;

{$IFDEF MSWINDOWS}
const
  WC_ERR_INVALID_CHARS_LWPT = $00000080;

{ UTF-16 names from the filesystem, converted strictly: pairing is checked
  here, and WideCharToMultiByte with WC_ERR_INVALID_CHARS must agree. It
  never goes through the ANSI code page and never substitutes U+FFFD. }
function WindowsNameToUTF8(const AName: UnicodeString;
  out AUTF8: string): Boolean;
var
  Checked: RawByteString;
  Size: LongInt;
  Converted: string;
begin
  AUTF8 := '';
  if not StrictUTF16ToUTF8(AName, Checked) then Exit(False);
  if AName = '' then Exit(False);
  Size := WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS_LWPT,
    PWideChar(AName), Length(AName), nil, 0, nil, nil);
  if Size <= 0 then Exit(False);
  SetLength(Converted, Size);
  if WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS_LWPT, PWideChar(AName),
       Length(AName), PAnsiChar(Converted), Size, nil, nil) <> Size then
    Exit(False);
  { Byte comparison of the two independent conversions. }
  if (Length(Converted) <> Length(Checked))
     or ((Length(Checked) > 0)
       and not CompareMem(@Converted[1], @Checked[1], Length(Checked))) then
    Exit(False);
  AUTF8 := Converted;
  Result := True;
end;

{ The exact inverse for a validated UTF-8 path; '/' becomes '\'. }
function TreePathToWide(const APath: string): UnicodeString;
var
  i, Len, Written: Integer;
  B: Byte;
  CodePoint: LongWord;
begin
  Len := Length(APath);
  SetLength(Result, Len);
  Written := 0;
  i := 1;
  while i <= Len do
  begin
    B := Ord(APath[i]);
    if B < $80 then
    begin
      CodePoint := B;
      Inc(i);
    end
    else if (B and $E0) = $C0 then
    begin
      CodePoint := ((B and $1F) shl 6) or (Ord(APath[i + 1]) and $3F);
      Inc(i, 2);
    end
    else if (B and $F0) = $E0 then
    begin
      CodePoint := ((B and $0F) shl 12) or ((Ord(APath[i + 1]) and $3F) shl 6)
        or (Ord(APath[i + 2]) and $3F);
      Inc(i, 3);
    end
    else
    begin
      CodePoint := ((B and $07) shl 18) or ((Ord(APath[i + 1]) and $3F) shl 12)
        or ((Ord(APath[i + 2]) and $3F) shl 6) or (Ord(APath[i + 3]) and $3F);
      Inc(i, 4);
    end;
    if CodePoint = Ord('/') then CodePoint := Ord('\');
    if CodePoint >= $10000 then
    begin
      Dec(CodePoint, $10000);
      Inc(Written);
      Result[Written] := WideChar($D800 + (CodePoint shr 10));
      Inc(Written);
      Result[Written] := WideChar($DC00 + (CodePoint and $3FF));
    end
    else
    begin
      Inc(Written);
      Result[Written] := WideChar(CodePoint);
    end;
  end;
  SetLength(Result, Written);
end;

function WideTargetIsFile(const APath: UnicodeString): Boolean;
var Handle: THandle; Info: TByHandleFileInformation;
begin
  { Opening follows the link; without backup semantics a directory target
    fails, which is exactly "not a file". }
  Handle := CreateFileW(PWideChar(APath), 0,
    FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE, nil,
    OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, 0);
  if Handle = INVALID_HANDLE_VALUE then Exit(False);
  try
    Result := GetFileInformationByHandle(Handle, Info)
      and ((Info.dwFileAttributes and FILE_ATTRIBUTE_DIRECTORY) = 0);
  finally
    CloseHandle(Handle);
  end;
end;

procedure CollectTreeEntriesRec(const ARootLabel: string;
  const AWideDir: UnicodeString; const ARel: string; AEntries: TStringList);
var
  Find: THandle;
  Data: TWin32FindDataW;
  Name: UnicodeString;
  NameUTF8, RelPath: string;
  Kind: TTreeEntryKind;
begin
  Find := FindFirstFileW(PWideChar(WindowsExtendedChild(AWideDir, '*')),
    Data);
  if Find = INVALID_HANDLE_VALUE then Exit;
  try
    repeat
      Name := PWideChar(@Data.cFileName[0]);
      if (Name = '.') or (Name = '..') then Continue;
      if not WindowsNameToUTF8(Name, NameUTF8) then
        RaiseMalformedTreePath(ARootLabel,
          EscapeTreePath(ARel) + EscapeUTF16Name(Name), 'UTF-16');
      RelPath := ARel + NameUTF8;
      if (Data.dwFileAttributes and FILE_ATTRIBUTE_REPARSE_POINT) <> 0 then
      begin
        if (Data.dwFileAttributes and FILE_ATTRIBUTE_DIRECTORY) <> 0 then
          Kind := tekDirectoryLink
        else if WideTargetIsFile(WindowsExtendedChild(AWideDir, Name)) then
          Kind := tekFileLink
        else
          Kind := tekDanglingLink;
        AEntries.AddObject(RelPath, TObject(PtrInt(Ord(Kind))));
      end
      else if (Data.dwFileAttributes and FILE_ATTRIBUTE_DIRECTORY) <> 0 then
        CollectTreeEntriesRec(ARootLabel, WindowsExtendedChild(AWideDir, Name),
          RelPath + TREE_HASH_PATH_SEPARATOR, AEntries)
      else
        AEntries.AddObject(RelPath, TObject(PtrInt(Ord(tekFile))));
    until not FindNextFileW(Find, Data);
  finally
    Windows.FindClose(Find);
  end;
end;

function OpenTreeFile(const ADirectory, ARelPath: string): TStream;
var Handle: THandle; WidePath: UnicodeString;
begin
  WidePath := WindowsExtendedChild(WindowsExtendedPath(ADirectory),
    TreePathToWide(ARelPath));
  { The shared read OpenProtectedFileStream uses for every other path. }
  Handle := OpenSharedReadHandle(WidePath, ARelPath);
  if Handle = INVALID_HANDLE_VALUE then
    raise EFOpenError.CreateFmt('Unable to open file "%s": %s',
      [EscapeTreePath(ARelPath), SysErrorMessage(GetLastOSError)]);
  Result := TLWPTProtectedFileStream.Create(Handle);
end;
{$ELSE}
procedure CollectTreeEntriesRec(const ARootLabel, ARoot, ARel: string;
  AEntries: TStringList);
var
  Entry: TLWPTDirectoryEntry;
  Kind: TTreeEntryKind;
  Path, RelPath: string;
begin
  Path := DirectoryPrefix(ARoot + ARel);
  for Entry in ListDirectoryEntries(Path, '*', faAnyFile or faSymLink) do
  begin
    RelPath := ARel + Entry.Name;
    { POSIX names are hashed as the bytes the filesystem reports. }
    if not IsWellFormedTreePath(RelPath) then
      RaiseMalformedTreePath(ARootLabel, EscapeTreePath(RelPath), 'UTF-8');
    if (Entry.Attr and faSymLink) <> 0 then
    begin
      if (Entry.Attr and faDirectory) <> 0 then
        Kind := tekDirectoryLink
      else if FileExists(Path + Entry.Name) then
        Kind := tekFileLink
      else if DirectoryExists(Path + Entry.Name) then
        Kind := tekDirectoryLink
      else
        Kind := tekDanglingLink;
      AEntries.AddObject(RelPath, TObject(PtrInt(Ord(Kind))));
    end
    else if (Entry.Attr and faDirectory) <> 0 then
      CollectTreeEntriesRec(ARootLabel, ARoot, RelPath + PathDelim, AEntries)
    else
      AEntries.AddObject(RelPath, TObject(PtrInt(Ord(tekFile))));
  end;
end;

function OpenTreeFile(const ADirectory, ARelPath: string): TStream;
begin
  Result := OpenProtectedFileStream(DirectoryPrefix(ADirectory) + ARelPath,
    fmOpenRead or fmShareDenyNone);
end;
{$ENDIF}

procedure CollectTreeEntries(const ADirectory: string; AEntries: TStringList);
begin
  if not LongPathDirectoryExists(ADirectory) then
    raise EVerifyError.CreateFmt(
      'cannot hash the tree at %s: it is not a directory', [ADirectory]);
  {$IFDEF MSWINDOWS}
  CollectTreeEntriesRec(ADirectory, WindowsExtendedPath(ADirectory), '',
    AEntries);
  {$ELSE}
  CollectTreeEntriesRec(ADirectory, DirectoryPrefix(ADirectory), '',
    AEntries);
  {$ENDIF}
end;

function TreeContentDigestWith(AStream: TStream; var ARaw, ANormalized: TBytes;
  out ASize: Int64): TSHA256Digest;
var
  RawContext, NormalizedContext: TSHA256Context;
  RawSize, NormalizedSize: Int64;
  Binary, HeldCR: Boolean;
  Count, i, Written: Integer;
  Value: Byte;
  NormalizedDigest: TSHA256Digest;
begin
  {$IFDEF MSWINDOWS}
  RawContext := Default(TSHA256Context);
  NormalizedContext := Default(TSHA256Context);
  try
  {$ENDIF}
    SHA256Init(RawContext);
    SHA256Init(NormalizedContext);
    RawSize := 0;
    NormalizedSize := 0;
    Binary := False;
    HeldCR := False;
    repeat
      Count := AStream.Read(ARaw[0], TREE_DIGEST_CHUNK_BYTES);
      if Count <= 0 then Break;
      { FS.Size is never trusted: the length is what was read. }
      SHA256Update(RawContext, ARaw[0], Count);
      Inc(RawSize, Count);
      if Binary then Continue;
      Written := 0;
      for i := 0 to Count - 1 do
      begin
        Value := ARaw[i];
        if Value = TREE_HASH_BYTE_NUL then
        begin
          { Binary: hashed verbatim; the normalized context is abandoned. }
          Binary := True;
          Break;
        end;
        if HeldCR then
        begin
          HeldCR := False;
          { CRLF drops the CR; a lone CR is kept. }
          if Value <> TREE_HASH_BYTE_LF then
          begin
            ANormalized[Written] := TREE_HASH_BYTE_CR;
            Inc(Written);
          end;
        end;
        if Value = TREE_HASH_BYTE_CR then
          { Held until the next byte, possibly in the next chunk. }
          HeldCR := True
        else
        begin
          ANormalized[Written] := Value;
          Inc(Written);
        end;
      end;
      if (not Binary) and (Written > 0) then
      begin
        SHA256Update(NormalizedContext, ANormalized[0], Written);
        Inc(NormalizedSize, Written);
      end;
    until False;
    if Binary then
    begin
      SHA256Final(RawContext, Result);
      SHA256Final(NormalizedContext, NormalizedDigest);
      ASize := RawSize;
      Exit;
    end;
    if HeldCR then
    begin
      ANormalized[0] := TREE_HASH_BYTE_CR;
      SHA256Update(NormalizedContext, ANormalized[0], 1);
      Inc(NormalizedSize);
    end;
    SHA256Final(NormalizedContext, Result);
    SHA256Final(RawContext, NormalizedDigest);
    ASize := NormalizedSize;
  {$IFDEF MSWINDOWS}
  finally
    SHA256Discard(NormalizedContext);
    SHA256Discard(RawContext);
  end;
  {$ENDIF}
end;

function TreeContentDigest(AStream: TStream; out ASize: Int64): TSHA256Digest;
var Raw, Normalized: TBytes;
begin
  SetLength(Raw, TREE_DIGEST_CHUNK_BYTES);
  { A held CR from the previous chunk can precede a whole chunk. }
  SetLength(Normalized, TREE_DIGEST_CHUNK_BYTES + 1);
  Result := TreeContentDigestWith(AStream, Raw, Normalized, ASize);
end;

procedure SHA256UpdateBigEndian(var AContext: TSHA256Context;
  const AValue: QWord; const ABytes: Integer);
var Encoded: array[0..7] of Byte; i: Integer;
begin
  for i := 0 to ABytes - 1 do
    Encoded[i] := Byte((AValue shr (8 * (ABytes - 1 - i))) and $FF);
  SHA256Update(AContext, Encoded[0], ABytes);
end;

{ `sha256-tree2` (ADR-0052): SHA-256 over magic || record*, records in
  TreeHashPathCompare order. magic is the algorithm name and one NUL; a
  record is type (1 byte, 0x01), path length (4 bytes), the UTF-8 path, the
  normalized content length (8 bytes), and the normalized content's SHA-256
  (32 bytes); integers are unsigned big-endian. Every record is
  self-delimiting, so no arrangement of contents can be read as a path or a
  file boundary. Only the sorted path list is held in memory; each file is
  read once in fixed chunks. }
function HashTree(const ADirectory: string): string;
var
  Entries, Files: TStringList;
  Outer: TSHA256Context;
  Raw, Normalized: TBytes;
  Magic: string;
  Kind: TTreeEntryKind;
  i: Integer;
  Size: Int64;
  Digest, TreeDigest: TSHA256Digest;
  RecordType: Byte;
  Stream: TStream;
begin
  Entries := TStringList.Create;
  Files := TStringList.Create;
  {$IFDEF MSWINDOWS}
  Outer := Default(TSHA256Context);
  {$ENDIF}
  try
    CollectTreeEntries(ADirectory, Entries);
    for i := 0 to Entries.Count - 1 do
    begin
      Kind := TTreeEntryKind(PtrInt(Entries.Objects[i]));
      if Kind in [tekFile, tekFileLink] then Files.Add(Entries[i]);
    end;
    Files.CustomSort(@TreeHashPathCompare);
    SetLength(Raw, TREE_DIGEST_CHUNK_BYTES);
    SetLength(Normalized, TREE_DIGEST_CHUNK_BYTES + 1);
    SHA256Init(Outer);
    Magic := TREE_DIGEST_ALGORITHM + #0;
    SHA256Update(Outer, Magic[1], Length(Magic));
    RecordType := TREE_DIGEST_FILE_RECORD;
    for i := 0 to Files.Count - 1 do
    begin
      Stream := OpenTreeFile(ADirectory, Files[i]);
      try
        Digest := TreeContentDigestWith(Stream, Raw, Normalized, Size);
      finally
        Stream.Free;
      end;
      SHA256Update(Outer, RecordType, 1);
      SHA256UpdateBigEndian(Outer, QWord(Length(Files[i])), 4);
      SHA256Update(Outer, Files[i][1], Length(Files[i]));
      SHA256UpdateBigEndian(Outer, QWord(Size), 8);
      SHA256Update(Outer, Digest[0], SizeOf(Digest));
    end;
    SHA256Final(Outer, TreeDigest);
    Result := TREE_DIGEST_PREFIX + SHA256DigestHex(TreeDigest);
  finally
    {$IFDEF MSWINDOWS}
    SHA256Discard(Outer);
    {$ENDIF}
    Files.Free;
    Entries.Free;
  end;
end;

function FindTreeLink(const ADirectory: string): string;
var Entries, Links: TStringList; i: Integer;
begin
  Result := '';
  if IsDirSymlinkOrJunction(ExcludeTrailingPathDelimiter(ADirectory)) then
    Exit('.');
  Entries := TStringList.Create;
  Links := TStringList.Create;
  try
    CollectTreeEntries(ADirectory, Entries);
    for i := 0 to Entries.Count - 1 do
      if TTreeEntryKind(PtrInt(Entries.Objects[i])) <> tekFile then
        Links.Add(Entries[i]);
    if Links.Count = 0 then Exit;
    Links.CustomSort(@TreeHashPathCompare);
    Result := EscapeTreePath(Links[0]);
  finally
    Links.Free;
    Entries.Free;
  end;
end;

{ The length in bytes of the well-formed UTF-8 character starting at
  AIndex, or 0 when the bytes there are not one (RFC 3629: no overlong
  forms, surrogates, or code points above U+10FFFF). }
function UTF8CharacterLength(const AValue: string;
  const AIndex: Integer): Integer;
var
  Lead, SecondMinimum, SecondMaximum, i: Integer;
begin
  Result := 0;
  Lead := Ord(AValue[AIndex]);
  SecondMinimum := $80;
  SecondMaximum := $BF;
  case Lead of
    $C2..$DF: Result := 2;
    $E0:
      begin
        Result := 3;
        SecondMinimum := $A0;
      end;
    $E1..$EC, $EE, $EF: Result := 3;
    $ED:
      begin
        Result := 3;
        SecondMaximum := $9F;
      end;
    $F0:
      begin
        Result := 4;
        SecondMinimum := $90;
      end;
    $F1..$F3: Result := 4;
    $F4:
      begin
        Result := 4;
        SecondMaximum := $8F;
      end;
  else
    Exit;
  end;
  if AIndex + Result - 1 > Length(AValue) then Exit(0);
  if (Ord(AValue[AIndex + 1]) < SecondMinimum)
     or (Ord(AValue[AIndex + 1]) > SecondMaximum) then
    Exit(0);
  for i := AIndex + 2 to AIndex + Result - 1 do
    if (Ord(AValue[i]) < $80) or (Ord(AValue[i]) > $BF) then Exit(0);
end;

{ One terminal-safe line of at most AMaximumLength characters. The value is
  read as UTF-8: C0 controls and DEL become spaces, while C1 control code
  points (U+0080..U+009F, which some terminals treat like ESC sequences) and
  bytes that are not well-formed UTF-8 become '?'. Truncation keeps whole
  characters and fits the trailing '...' inside the limit. }
function BoundedSingleLine(const AValue: string;
  const AMaximumLength: Integer): string;
const
  Ellipsis = '...';
var
  CharacterCount, CharacterLength, Index, KeepCharacters, KeepBytes: Integer;
  Character: string;
begin
  Result := '';
  if AMaximumLength <= Length(Ellipsis) then
    KeepCharacters := AMaximumLength
  else
    KeepCharacters := AMaximumLength - Length(Ellipsis);
  KeepBytes := 0;
  CharacterCount := 0;
  Index := 1;
  while Index <= Length(AValue) do
  begin
    if Ord(AValue[Index]) < $80 then
    begin
      CharacterLength := 1;
      if (Ord(AValue[Index]) < 32) or (Ord(AValue[Index]) = 127) then
        Character := ' '
      else
        Character := AValue[Index];
    end
    else
    begin
      CharacterLength := UTF8CharacterLength(AValue, Index);
      if CharacterLength = 0 then
      begin
        CharacterLength := 1;
        Character := '?';
      end
      else if (CharacterLength = 2) and (Ord(AValue[Index]) = $C2)
        and (Ord(AValue[Index + 1]) <= $9F) then
        Character := '?'
      else
        Character := Copy(AValue, Index, CharacterLength);
    end;
    Result := Result + Character;
    Inc(CharacterCount);
    if CharacterCount = KeepCharacters then KeepBytes := Length(Result);
    { One character past the limit decides truncation; stop there so a
      megabyte-long line costs no more than a short one. }
    if CharacterCount > AMaximumLength then Break;
    Inc(Index, CharacterLength);
  end;
  if CharacterCount > AMaximumLength then
  begin
    Result := Copy(Result, 1, KeepBytes);
    if AMaximumLength > Length(Ellipsis) then Result := Result + Ellipsis;
  end;
end;

{$IFDEF UNIX}
function CRealPath(APath, AResolved: PAnsiChar): PAnsiChar; cdecl;
  {$IFDEF LINUX}
  external 'c' name 'realpath';
  {$ELSE}
  external name 'realpath';
  {$ENDIF}

function ResolvedRealPath(const APath: string): string;
var
  Buffer: array[0..4095] of AnsiChar;
begin
  Result := '';
  if CRealPath(PAnsiChar(AnsiString(APath)), @Buffer[0]) <> nil then
    Result := string(PAnsiChar(@Buffer[0]));
end;
{$ENDIF}

initialization
  {$IFDEF LWPT_SHA256_INSTRUCTIONS}
  SHA256InstructionsAvailable := SHA256CPUAvailable;
  {$ENDIF}
  { Record a millisecond-resolution TDateTime stamp once per process.
    PID + atomic sequence provide uniqueness; the existence retry
    defends against a stale path from PID/stamp reuse. }
  TmpPathStartedAt := Round(Now * MSecsPerDay);
  InitCriticalSection(ProcessEnvironmentCriticalSection);
  InitCriticalSection(ProcessHandleSetupCriticalSection);
  {$IFDEF OBJECTSTORE_TESTING}
  InitCriticalSection(ProcessHandleSetupObservationCriticalSection);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  InitWindowsNtStatus;
  InitWindowsSHA256;

finalization
  if SHA256Module <> 0 then
  begin
    BCryptCloseAlgorithmProvider(SHA256Provider, 0);
    Windows.FreeLibrary(SHA256Module);
  end;
  {$ENDIF}

end.

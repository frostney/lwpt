{ LWPT.CacheTrust — decides whether the per-user shared cache root is one
  LWPT may read from and write to.

  The build-result cache takes the digests it verifies from the cache
  itself, so anyone who can change the cache root can make a cached
  executable consistent with its own reference and manifest. LWPT
  therefore uses a root only when no other user can change it, the way
  OpenSSH refuses loose key and home-directory permissions. On Unix:

  - the root, with every link in its path resolved, is a directory owned
    by the effective user and writable by no other user, and LWPT uses that
    resolved path from then on, so no link along the configured spelling
    can be re-pointed later;
  - every directory above the resolved root is owned by the effective user
    or root, and is writable by no other user unless it is sticky (as `/tmp`
    is), because whoever can rename an ancestor's entries can swap the whole
    root;
  - when other users can enter the root, every entry below it, at any
    depth, must be owned by the effective user and writable by no other
    user; LWPT then makes the root owner-only (0700), so nothing below it
    is reachable by anyone else again, whatever modes a permissive umask
    gives what LWPT creates there later;
  - in an owner-only root, every entry directly inside it must be owned by
    the effective user: LWPT creates everything below the root itself, so a
    foreign entry there is left from a time the root was open. Content
    deeper in a root that was ever open to others cannot be vouched for;
    such a root should be emptied.

  "Writable by another user" means the world-write bit, or the group-write
  bit for a group other than the user's private group. A user private group
  (the convention a umask of 002 relies on) is the user's primary group,
  named like the user, with no member but the user; this is the rule
  Debian's OpenSSH applies to the same question, narrowed by the name and
  primary-group conditions because group databases that do not enumerate
  every account (directory services) can hide primary members.

  A missing root is created owner-only (0700), and only after the deepest
  directory that already exists above it has passed the ancestor check, so
  nothing is created inside a directory other users control.

  A root that fails these checks behaves like an unavailable cache
  (ADR-0036): callers warn with the reason and continue uncached; repair
  and eviction never touch it.

  On Windows no check runs and nothing is created here: the default root
  lies below the user's profile, whose access list admits only the user,
  SYSTEM and Administrators, and an `LWPT_CACHE_DIR` override must point to
  a directory with the same access. }
unit LWPT.CacheTrust;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,
  SysUtils,

  LWPT.Core;

type
  ELWPTCacheTrustError = class(ELWPTError);

  { How an entry relates to the cache root it is checked for. A child of a
    root other users can enter must also be closed to them; a child of a
    root only the user can enter is out of everyone else's reach, so only
    its owner matters. }
  TLWPTCacheTrustRole = (ctrRoot, ctrAncestor, ctrChild, ctrEnclosedChild);

  { One file-system entry as lstat reports it. }
  TLWPTCacheTrustEntry = record
    Path: string;
    IsDirectory: Boolean;
    IsLink: Boolean;
    OwnerID: Cardinal;
    GroupID: Cardinal;
    Mode: Cardinal;
  end;

  { True when AGroupID is AUserID's private group. }
  TLWPTCachePrivateGroupPredicate = function(const AGroupID,
    AUserID: Cardinal): Boolean;

{ The reason AEntry makes the cache root untrusted in ARole for AUserID, or
  '' when it does not. Pure, so the rule is testable for owners and groups
  a test cannot create. }
function CacheTrustEntryProblem(const AEntry: TLWPTCacheTrustEntry;
  const ARole: TLWPTCacheTrustRole; const AUserID: Cardinal;
  const APrivateGroup: TLWPTCachePrivateGroupPredicate): string;

{ True when users other than AUserID can enter the directory AEntry, so
  its children's own modes matter. }
function CacheRootEnterableByOthers(const AEntry: TLWPTCacheTrustEntry;
  const AUserID: Cardinal;
  const APrivateGroup: TLWPTCachePrivateGroupPredicate): Boolean;

{ Resolve an existing parent for a private temporary child. Check the
  ancestor policy without changing its permissions or inspecting siblings.
  Call only before launching workers, as for TrustedCacheRoot. }
function TrustedTemporaryParent(const APath: string): string;

{ The path every reader and writer of the shared cache must use for
  ACacheRoot: on Unix the root with every link resolved, created owner-only
  when it is missing; on Windows the expanded path, unchecked and not
  created. Raises ELWPTCacheTrustError naming the root and the reason when
  the root is not one LWPT may use. The C library's group and password
  databases it consults are not thread-safe: call it from one thread at a
  time, as each command does when it opens the cache. }
function TrustedCacheRoot(const ACacheRoot: string): string;

{ TrustedCacheRoot for a caller that already holds the path it will use. }
procedure RequireTrustedCacheRoot(const ACacheRoot: string);

{ The private-group rule on records already read from the group and
  password databases: AGroupID is AUserID's primary group (AUserPrimaryGroup)
  and is named AUserName, every listed supplementary member is AUserName,
  and no other account (APrimaryMemberIDs, the users whose primary group it
  is) has it as its primary group. }
function CacheGroupRecordsArePrivate(const AGroupID, AUserID: Cardinal;
  const AUserName: string; const AUserPrimaryGroup: Cardinal;
  const AGroupName: string; const AMembers: array of string;
  const APrimaryMemberIDs: array of Cardinal): Boolean;

{$IFDEF UNIX}
{ The default predicate, from the C library's group and password
  databases: AGroupID is AUserID's primary group, its name is the user's
  login name, it lists no supplementary member but the user, and no other
  enumerable account has it as its primary group. }
function CacheGroupIsPrivate(const AGroupID, AUserID: Cardinal): Boolean;
{$ENDIF}

implementation

{$IFDEF UNIX}
uses
  BaseUnix;
{$ENDIF}

const
  MODE_GROUP_WRITE = &020;
  MODE_OTHER_WRITE = &002;
  MODE_GROUP_SEARCH = &010;
  MODE_OTHER_SEARCH = &001;
  MODE_STICKY = &1000;
  MODE_PERMISSIONS = &7777;
  { Long enough for any real path; the bound only keeps a refusal one
    terminal-safe line. }
  MAXIMUM_REASON_LENGTH = 2048;

function OctalMode(const AMode: Cardinal): string;
begin
  Result := OctStr(Int64(AMode and MODE_PERMISSIONS), 4);
end;

function GroupIsPrivate(const AEntry: TLWPTCacheTrustEntry;
  const AUserID: Cardinal;
  const APrivateGroup: TLWPTCachePrivateGroupPredicate): Boolean;
begin
  Result := Assigned(APrivateGroup)
    and APrivateGroup(AEntry.GroupID, AUserID);
end;

function WritableByAnotherUser(const AEntry: TLWPTCacheTrustEntry;
  const AUserID: Cardinal;
  const APrivateGroup: TLWPTCachePrivateGroupPredicate;
  out AReason: string): Boolean;
begin
  AReason := '';
  if (AEntry.Mode and MODE_OTHER_WRITE) <> 0 then
    AReason := 'writable by other users (mode '
      + OctalMode(AEntry.Mode) + ')'
  else if ((AEntry.Mode and MODE_GROUP_WRITE) <> 0)
     and not GroupIsPrivate(AEntry, AUserID, APrivateGroup) then
    AReason := 'writable by group ' + IntToStr(AEntry.GroupID)
      + ', which is not your private group (mode '
      + OctalMode(AEntry.Mode) + ')';
  Result := AReason <> '';
end;

function CacheRootEnterableByOthers(const AEntry: TLWPTCacheTrustEntry;
  const AUserID: Cardinal;
  const APrivateGroup: TLWPTCachePrivateGroupPredicate): Boolean;
begin
  Result := ((AEntry.Mode and MODE_OTHER_SEARCH) <> 0)
    or (((AEntry.Mode and MODE_GROUP_SEARCH) <> 0)
      and not GroupIsPrivate(AEntry, AUserID, APrivateGroup));
end;

function OwnerProblem(const AEntry: TLWPTCacheTrustEntry;
  const AUserID: Cardinal; const APrefix: string): string;
begin
  Result := '';
  if AEntry.OwnerID <> AUserID then
    Result := APrefix + ' is owned by uid ' + IntToStr(AEntry.OwnerID)
      + ', not by you (uid ' + IntToStr(AUserID) + ')';
end;

function CacheTrustEntryProblem(const AEntry: TLWPTCacheTrustEntry;
  const ARole: TLWPTCacheTrustRole; const AUserID: Cardinal;
  const APrivateGroup: TLWPTCachePrivateGroupPredicate): string;
var
  Writable: string;
begin
  Result := '';
  case ARole of
    ctrRoot:
      begin
        if not AEntry.IsDirectory or AEntry.IsLink then
          Exit('it is not a directory');
        Result := OwnerProblem(AEntry, AUserID, 'it');
        if Result <> '' then Exit;
        if WritableByAnotherUser(AEntry, AUserID, APrivateGroup,
             Writable) then
          Exit('it is ' + Writable);
      end;
    ctrAncestor:
      begin
        if (AEntry.OwnerID <> 0) and (AEntry.OwnerID <> AUserID) then
          Exit('its parent directory ' + AEntry.Path + ' is owned by uid '
            + IntToStr(AEntry.OwnerID) + ', neither you (uid '
            + IntToStr(AUserID) + ') nor root');
        if ((AEntry.Mode and MODE_STICKY) = 0)
           and WritableByAnotherUser(AEntry, AUserID, APrivateGroup,
             Writable) then
          Exit('its parent directory ' + AEntry.Path + ' is ' + Writable
            + ' and not sticky');
      end;
    ctrChild, ctrEnclosedChild:
      begin
        Result := OwnerProblem(AEntry, AUserID, 'its entry ' + AEntry.Path);
        if Result <> '' then Exit;
        { A link's own mode bits mean nothing; the cache refuses links
          below the root wherever it would follow one. }
        if (ARole = ctrChild) and not AEntry.IsLink
           and WritableByAnotherUser(AEntry, AUserID, APrivateGroup,
             Writable) then
          Exit('its entry ' + AEntry.Path + ' is ' + Writable);
      end;
  end;
end;

function CacheGroupRecordsArePrivate(const AGroupID, AUserID: Cardinal;
  const AUserName: string; const AUserPrimaryGroup: Cardinal;
  const AGroupName: string; const AMembers: array of string;
  const APrimaryMemberIDs: array of Cardinal): Boolean;
var
  Index: Integer;
begin
  Result := False;
  if (AUserName = '') or (AUserPrimaryGroup <> AGroupID)
     or (AGroupName <> AUserName) then Exit;
  for Index := 0 to High(AMembers) do
    if AMembers[Index] <> AUserName then Exit;
  for Index := 0 to High(APrimaryMemberIDs) do
    if APrimaryMemberIDs[Index] <> AUserID then Exit;
  Result := True;
end;

procedure Refuse(const ARoot, AReason: string;
  const AResource: string = 'shared cache root');
begin
  { The reason can name an entry another user chose the name of. }
  raise ELWPTCacheTrustError.Create(BoundedSingleLine(
    AResource + ' ' + ARoot + ' is not trusted: ' + AReason,
    MAXIMUM_REASON_LENGTH));
end;

{$IFDEF UNIX}
type
  PPAnsiCharArray = ^PAnsiChar;

  {$PACKRECORDS C}
  { The leading fields of struct group, identical on Linux and Darwin. }
  TCGroup = record
    gr_name: PAnsiChar;
    gr_passwd: PAnsiChar;
    gr_gid: Cardinal;
    gr_mem: PPAnsiCharArray;
  end;
  PCGroup = ^TCGroup;

  { The leading fields of struct passwd, identical on Linux and Darwin;
    only these are read, through a pointer the C library owns. }
  TCPasswdPrefix = record
    pw_name: PAnsiChar;
    pw_passwd: PAnsiChar;
    pw_uid: Cardinal;
    pw_gid: Cardinal;
  end;
  PCPasswdPrefix = ^TCPasswdPrefix;
  {$PACKRECORDS DEFAULT}

function CGetGrGid(AGroupID: Cardinal): PCGroup; cdecl;
  {$IFDEF LINUX}external 'c'{$ELSE}external{$ENDIF} name 'getgrgid';
function CGetPwUid(AUserID: Cardinal): PCPasswdPrefix; cdecl;
  {$IFDEF LINUX}external 'c'{$ELSE}external{$ENDIF} name 'getpwuid';
procedure CSetPwEnt; cdecl;
  {$IFDEF LINUX}external 'c'{$ELSE}external{$ENDIF} name 'setpwent';
function CGetPwEnt: PCPasswdPrefix; cdecl;
  {$IFDEF LINUX}external 'c'{$ELSE}external{$ENDIF} name 'getpwent';
procedure CEndPwEnt; cdecl;
  {$IFDEF LINUX}external 'c'{$ELSE}external{$ENDIF} name 'endpwent';

function CacheGroupIsPrivate(const AGroupID, AUserID: Cardinal): Boolean;
var
  Group: PCGroup;
  GroupName, UserName: string;
  Member: PPAnsiCharArray;
  Members: array of string;
  PrimaryMemberIDs: array of Cardinal;
  User: PCPasswdPrefix;
  UserPrimaryGroup: Cardinal;
begin
  Result := False;
  User := CGetPwUid(AUserID);
  if User = nil then Exit;
  UserName := string(AnsiString(User^.pw_name));
  UserPrimaryGroup := User^.pw_gid;
  Group := CGetGrGid(AGroupID);
  if Group = nil then Exit;
  GroupName := string(AnsiString(Group^.gr_name));
  SetLength(Members, 0);
  Member := Group^.gr_mem;
  if Member <> nil then
    while Member^ <> nil do
    begin
      SetLength(Members, Length(Members) + 1);
      Members[High(Members)] := string(AnsiString(Member^));
      Inc(Member);
    end;
  SetLength(PrimaryMemberIDs, 0);
  CSetPwEnt;
  try
    repeat
      User := CGetPwEnt;
      if (User <> nil) and (User^.pw_gid = AGroupID) then
      begin
        SetLength(PrimaryMemberIDs, Length(PrimaryMemberIDs) + 1);
        PrimaryMemberIDs[High(PrimaryMemberIDs)] := User^.pw_uid;
      end;
    until User = nil;
  finally
    CEndPwEnt;
  end;
  Result := CacheGroupRecordsArePrivate(AGroupID, AUserID, UserName,
    UserPrimaryGroup, GroupName, Members, PrimaryMemberIDs);
end;

var
  { Answers of CacheGroupIsPrivate for the check in progress: one walk asks
    about the same few groups again and again. }
  GroupMemoIDs: array of Cardinal;
  GroupMemoAnswers: array of Boolean;

function MemoizedGroupIsPrivate(const AGroupID, AUserID: Cardinal): Boolean;
var
  Index: Integer;
begin
  for Index := 0 to High(GroupMemoIDs) do
    if GroupMemoIDs[Index] = AGroupID then Exit(GroupMemoAnswers[Index]);
  Result := CacheGroupIsPrivate(AGroupID, AUserID);
  Index := Length(GroupMemoIDs);
  SetLength(GroupMemoIDs, Index + 1);
  SetLength(GroupMemoAnswers, Index + 1);
  GroupMemoIDs[Index] := AGroupID;
  GroupMemoAnswers[Index] := Result;
end;

function ReadEntry(const APath: string;
  out AEntry: TLWPTCacheTrustEntry): Boolean;
var
  Info: BaseUnix.Stat;
begin
  AEntry := Default(TLWPTCacheTrustEntry);
  AEntry.Path := APath;
  if FpLStat(APath, Info) <> 0 then Exit(False);
  AEntry.IsDirectory := FpS_ISDIR(Info.st_mode);
  AEntry.IsLink := FpS_ISLNK(Info.st_mode);
  AEntry.OwnerID := Cardinal(Info.st_uid);
  AEntry.GroupID := Cardinal(Info.st_gid);
  AEntry.Mode := Cardinal(Info.st_mode);
  Result := True;
end;

{ Checks AResolved, a path without links, as an ancestor when
  AIncludeSelf, and every directory above it. }
procedure CheckAncestors(const ARoot, AResolved: string;
  const AIncludeSelf: Boolean; const AUserID: Cardinal;
  const AResource: string = 'shared cache root');
var
  Current, Parent, Problem: string;
  Entry: TLWPTCacheTrustEntry;
begin
  Current := AResolved;
  if not AIncludeSelf then
  begin
    Parent := ExtractFileDir(Current);
    if (Parent = '') or (Parent = Current) then Exit;
    Current := Parent;
  end;
  repeat
    if not ReadEntry(Current, Entry) then
      Refuse(ARoot, 'its parent directory ' + Current
        + ' cannot be inspected', AResource);
    Problem := CacheTrustEntryProblem(Entry, ctrAncestor, AUserID,
      MemoizedGroupIsPrivate);
    if Problem <> '' then Refuse(ARoot, Problem, AResource);
    Parent := ExtractFileDir(Current);
    if (Parent = '') or (Parent = Current) then Break;
    Current := Parent;
  until False;
end;

{ The entries directly in an owner-only root: no other user can reach
  them, so only an owner left from a time the root was open matters. }
procedure CheckChildren(const ARoot, AResolved: string;
  const AUserID: Cardinal);
var
  Entry: TLWPTCacheTrustEntry;
  Problem: string;
  Search: TSearchRec;
begin
  {$WARN SYMBOL_PLATFORM OFF}
  if FindFirst(IncludeTrailingPathDelimiter(AResolved) + '*',
       faAnyFile or faSymLink, Search) <> 0 then Exit;
  {$WARN SYMBOL_PLATFORM ON}
  try
    repeat
      if (Search.Name = '.') or (Search.Name = '..') then Continue;
      if not ReadEntry(IncludeTrailingPathDelimiter(AResolved)
           + Search.Name, Entry) then Continue;
      Problem := CacheTrustEntryProblem(Entry, ctrEnclosedChild, AUserID,
        MemoizedGroupIsPrivate);
      if Problem <> '' then Refuse(ARoot, Problem);
    until FindNext(Search) <> 0;
  finally
    SysUtils.FindClose(Search);
  end;
end;

{ Checks every entry below AResolved, without following links, against the
  rule for a root other users can enter: each must be the user's and
  writable by no other user. }
procedure CheckTree(const ARoot, ADirectory: string;
  const AUserID: Cardinal);
var
  Entry: TLWPTCacheTrustEntry;
  Path, Problem: string;
  Search: TSearchRec;
begin
  {$WARN SYMBOL_PLATFORM OFF}
  if FindFirst(IncludeTrailingPathDelimiter(ADirectory) + '*',
       faAnyFile or faSymLink, Search) <> 0 then Exit;
  {$WARN SYMBOL_PLATFORM ON}
  try
    repeat
      if (Search.Name = '.') or (Search.Name = '..') then Continue;
      Path := IncludeTrailingPathDelimiter(ADirectory) + Search.Name;
      if not ReadEntry(Path, Entry) then Continue;
      Problem := CacheTrustEntryProblem(Entry, ctrChild, AUserID,
        MemoizedGroupIsPrivate);
      if Problem <> '' then Refuse(ARoot, Problem);
      if Entry.IsDirectory and not Entry.IsLink then
        CheckTree(ARoot, Path, AUserID);
    until FindNext(Search) <> 0;
  finally
    SysUtils.FindClose(Search);
  end;
end;

{ Creates the missing ARoot only below trusted directories: the deepest
  directory that exists above it, resolved, must pass the ancestor check
  before anything is made. }
procedure CreateMissingRoot(const ARoot: string; const AUserID: Cardinal);
var
  Entry: TLWPTCacheTrustEntry;
  Existing, Parent, Resolved: string;
  Index: Integer;
  Missing: TStringList;
begin
  Existing := ExtractFileDir(ARoot);
  while not ReadEntry(Existing, Entry) do
  begin
    Parent := ExtractFileDir(Existing);
    if (Parent = '') or (Parent = Existing) then
      Refuse(ARoot, 'no directory above it exists');
    Existing := Parent;
  end;
  Resolved := ResolvedRealPath(Existing);
  if Resolved = '' then
    Refuse(ARoot, 'its parent directory ' + Existing
      + ' cannot be resolved');
  CheckAncestors(ARoot, Resolved, True, AUserID);
  { Directories between the trusted one and the root are made 0755 (less
    under a stricter umask), never open to others whatever the umask, so
    LWPT never creates a parent the final check below would refuse. }
  Missing := TStringList.Create;
  try
    Parent := ExtractFileDir(ARoot);
    while Length(Parent) > Length(Existing) do
    begin
      Missing.Insert(0, Parent);
      Parent := ExtractFileDir(Parent);
    end;
    for Index := 0 to Missing.Count - 1 do
      if (FpMkdir(Missing[Index], &755) <> 0)
         and (fpgeterrno <> ESysEEXIST) then
        Refuse(ARoot, 'its parent directory ' + Missing[Index]
          + ' cannot be created (' + SysErrorMessage(fpgeterrno) + ')');
  finally
    Missing.Free;
  end;
  if (FpMkdir(ARoot, &700) <> 0) and (fpgeterrno <> ESysEEXIST) then
    Refuse(ARoot, 'it cannot be created ('
      + SysErrorMessage(fpgeterrno) + ')');
end;

function TrustedCacheRoot(const ACacheRoot: string): string;
var
  Entry: TLWPTCacheTrustEntry;
  Problem, Root: string;
  UserID: Cardinal;
begin
  Root := ExcludeTrailingPathDelimiter(ExpandFileName(ACacheRoot));
  if Root = '' then
    raise ELWPTCacheTrustError.Create('shared cache root cannot be empty');
  SetLength(GroupMemoIDs, 0);
  SetLength(GroupMemoAnswers, 0);
  UserID := Cardinal(FpGetEUid);
  if not ReadEntry(Root, Entry) then CreateMissingRoot(Root, UserID);
  Result := ResolvedRealPath(Root);
  if Result = '' then
    Refuse(Root, 'its path cannot be resolved');
  if not ReadEntry(Result, Entry) then
    Refuse(Root, Result + ' cannot be inspected');
  Problem := CacheTrustEntryProblem(Entry, ctrRoot, UserID,
    MemoizedGroupIsPrivate);
  if Problem <> '' then Refuse(Root, Problem);
  CheckAncestors(Root, Result, False, UserID);
  if CacheRootEnterableByOthers(Entry, UserID, MemoizedGroupIsPrivate) then
  begin
    { Others can reach the whole tree, and a directory LWPT created under a
      permissive umask may be open to them. Vouch for every entry once,
      then close the root so nothing below it is reachable again. }
    CheckTree(Root, Result, UserID);
    if FpChmod(Result, &700) <> 0 then
      Refuse(Root, 'it cannot be made private ('
        + SysErrorMessage(fpgeterrno) + ')');
  end
  else
    CheckChildren(Root, Result, UserID);
end;
{$ELSE}
function TrustedCacheRoot(const ACacheRoot: string): string;
begin
  Result := ExcludeTrailingPathDelimiter(ExpandFileName(ACacheRoot));
  if Result = '' then
    raise ELWPTCacheTrustError.Create('shared cache root cannot be empty');
  { See the unit comment: Windows relies on the profile's access list, and
    the root is created where it is first written, as before. }
end;
{$ENDIF}

function TrustedTemporaryParent(const APath: string): string;
begin
  Result := ExcludeTrailingPathDelimiter(ExpandFileName(APath));
  {$IFDEF UNIX}
  Result := ResolvedRealPath(Result);
  if Result = '' then
    Refuse(APath, 'its path cannot be resolved', 'temporary directory');
  SetLength(GroupMemoIDs, 0);
  SetLength(GroupMemoAnswers, 0);
  CheckAncestors(APath, Result, True, Cardinal(FpGetEUid),
    'temporary directory');
  {$ENDIF}
end;

procedure RequireTrustedCacheRoot(const ACacheRoot: string);
begin
  TrustedCacheRoot(ACacheRoot);
end;

end.

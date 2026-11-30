{ LWPT.CacheTrust — decides whether the per-user shared cache root is one
  LWPT may read from and write to.

  The build-result cache takes the digests it verifies from the cache
  itself, so anyone who can write the cache root can make a cached
  executable consistent with its own reference and manifest. LWPT
  therefore uses a root only when no other user can change it, the way
  OpenSSH refuses loose key and home-directory permissions. On Unix:

  - the root (with every link in its path resolved) is a directory owned
    by the effective user and writable by no other user;
  - every directory above it, along the configured path and along the
    resolved one, is owned by the effective user or root, and is writable
    by no other user unless it is sticky (as `/tmp` is), because whoever
    can rename an ancestor's entries can swap the whole root;
  - every entry directly inside the root is owned by the effective user,
    and no directory or file among them is writable by another user. LWPT
    creates everything below the root itself, so a foreign entry there can
    only be left from a time the root was writable by others.

  "Writable by another user" means the world-write bit, or the group-write
  bit for a group with any member other than the effective user. A group
  whose only member is the user (a user private group, which a umask of
  002 relies on) does not count; this is the rule Debian's OpenSSH applies
  to the same question.

  A root that fails these checks behaves like an unavailable cache
  (ADR-0036): callers warn with the reason and continue uncached; repair
  and eviction never touch it.

  On Windows no check runs: the default root lies below the user's profile,
  whose access list admits only the user, SYSTEM and Administrators, and an
  `LWPT_CACHE_DIR` override must point to a directory with the same
  access. }
unit LWPT.CacheTrust;

{$I Shared.inc}
{$J-}

interface

uses
  SysUtils,

  LWPT.Core;

type
  ELWPTCacheTrustError = class(ELWPTError);

  { How a directory relates to the cache root it is checked for. }
  TLWPTCacheTrustRole = (ctrRoot, ctrAncestor, ctrChild);

  { One file-system entry as lstat/stat reports it. }
  TLWPTCacheTrustEntry = record
    Path: string;
    IsDirectory: Boolean;
    IsLink: Boolean;
    OwnerID: Cardinal;
    GroupID: Cardinal;
    Mode: Cardinal;
  end;

  { True when AGroupID has exactly one member and that member is AUserID. }
  TLWPTCachePrivateGroupPredicate = function(const AGroupID,
    AUserID: Cardinal): Boolean;

{ The reason AEntry makes the cache root untrusted in ARole for AUserID, or
  '' when it does not. Pure, so the rule is testable for owners and groups
  a test cannot create. }
function CacheTrustEntryProblem(const AEntry: TLWPTCacheTrustEntry;
  const ARole: TLWPTCacheTrustRole; const AUserID: Cardinal;
  const APrivateGroup: TLWPTCachePrivateGroupPredicate): string;

{ Creates ACacheRoot when it is missing (owner-only, 0700, on Unix) and
  raises ELWPTCacheTrustError naming the root and the reason when the root
  is not one LWPT may use. Every reader and writer of the shared cache calls
  this before it touches anything below the root. }
procedure RequireTrustedCacheRoot(const ACacheRoot: string);

{$IFDEF UNIX}
{ The default predicate: the group database says AGroupID's only member,
  primary or supplementary, is AUserID. }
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
  MODE_STICKY = &1000;
  MODE_PERMISSIONS = &7777;

function OctalMode(const AMode: Cardinal): string;
begin
  Result := OctStr(Int64(AMode and MODE_PERMISSIONS), 4);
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
     and not (Assigned(APrivateGroup)
       and APrivateGroup(AEntry.GroupID, AUserID)) then
    AReason := 'writable by group ' + IntToStr(AEntry.GroupID)
      + ', which has members other than you (mode '
      + OctalMode(AEntry.Mode) + ')';
  Result := AReason <> '';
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
        if AEntry.OwnerID <> AUserID then
          Exit('it is owned by uid ' + IntToStr(AEntry.OwnerID)
            + ', not by you (uid ' + IntToStr(AUserID) + ')');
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
    ctrChild:
      begin
        if AEntry.OwnerID <> AUserID then
          Exit('its entry ' + AEntry.Path + ' is owned by uid '
            + IntToStr(AEntry.OwnerID) + ', not by you (uid '
            + IntToStr(AUserID) + ')');
        { A link's own mode bits mean nothing; the cache refuses links
          below the root wherever it would follow one. }
        if not AEntry.IsLink
           and WritableByAnotherUser(AEntry, AUserID, APrivateGroup,
             Writable) then
          Exit('its entry ' + AEntry.Path + ' is ' + Writable);
      end;
  end;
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
  Member: PPAnsiCharArray;
  Members: Integer;
  User: PCPasswdPrefix;
  UserName: AnsiString;
begin
  { The C library's group and password databases use static buffers;
    the shared cache is opened once per command, from its main thread. }
  Result := False;
  User := CGetPwUid(AUserID);
  if User = nil then Exit;
  UserName := AnsiString(User^.pw_name);
  Group := CGetGrGid(AGroupID);
  if Group = nil then Exit;
  Members := 0;
  { Supplementary members, listed by name. }
  Member := Group^.gr_mem;
  if Member <> nil then
    while Member^ <> nil do
    begin
      if AnsiString(Member^) <> UserName then Exit;
      Inc(Members);
      Inc(Member);
    end;
  { Primary members: every account whose login group this is. }
  CSetPwEnt;
  try
    repeat
      User := CGetPwEnt;
      if (User <> nil) and (User^.pw_gid = AGroupID) then
      begin
        if User^.pw_uid <> AUserID then Exit;
        Inc(Members);
      end;
    until User = nil;
  finally
    CEndPwEnt;
  end;
  { A group with no member at all is not the user's own. }
  Result := Members > 0;
end;

function ReadEntry(const APath: string; const AFollowLinks: Boolean;
  out AEntry: TLWPTCacheTrustEntry): Boolean;
var
  Info: BaseUnix.Stat;
  Status: cint;
begin
  AEntry := Default(TLWPTCacheTrustEntry);
  AEntry.Path := APath;
  if AFollowLinks then
    Status := FpStat(APath, Info)
  else
    Status := FpLStat(APath, Info);
  if Status <> 0 then Exit(False);
  AEntry.IsDirectory := FpS_ISDIR(Info.st_mode);
  AEntry.IsLink := FpS_ISLNK(Info.st_mode);
  AEntry.OwnerID := Cardinal(Info.st_uid);
  AEntry.GroupID := Cardinal(Info.st_gid);
  AEntry.Mode := Cardinal(Info.st_mode);
  Result := True;
end;

function CRealPath(APath, AResolved: PAnsiChar): PAnsiChar; cdecl;
  {$IFDEF LINUX}external 'c'{$ELSE}external{$ENDIF} name 'realpath';

function ResolvedPath(const APath: string): string;
var
  Buffer: array[0..4095] of AnsiChar;
begin
  Result := '';
  if CRealPath(PAnsiChar(AnsiString(APath)), @Buffer[0]) <> nil then
    Result := string(PAnsiChar(@Buffer[0]));
end;

procedure Refuse(const ARoot, AReason: string);
begin
  raise ELWPTCacheTrustError.CreateFmt(
    'shared cache root %s is not trusted: %s', [ARoot, AReason]);
end;

{ Checks every directory above APath. With AFollowLinks the configured
  spelling is walked, so the directory holding each link along it is
  checked; without, the resolved path is walked entry by entry. }
procedure CheckAncestors(const ARoot, APath: string;
  const AFollowLinks: Boolean; const AUserID: Cardinal);
var
  Current, Parent, Problem: string;
  Entry: TLWPTCacheTrustEntry;
begin
  Current := APath;
  repeat
    Parent := ExtractFileDir(Current);
    if (Parent = '') or (Parent = Current) then Break;
    Current := Parent;
    if not ReadEntry(Current, AFollowLinks, Entry) then
      Refuse(ARoot, 'its parent directory ' + Current
        + ' cannot be inspected');
    Problem := CacheTrustEntryProblem(Entry, ctrAncestor, AUserID,
      CacheGroupIsPrivate);
    if Problem <> '' then Refuse(ARoot, Problem);
  until False;
end;

procedure CheckChildren(const ARoot, AResolved: string;
  const AUserID: Cardinal);
var
  Entry: TLWPTCacheTrustEntry;
  Problem: string;
  Search: TSearchRec;
begin
  if FindFirst(IncludeTrailingPathDelimiter(AResolved) + '*',
       faAnyFile or faSymLink, Search) <> 0 then Exit;
  try
    repeat
      if (Search.Name = '.') or (Search.Name = '..') then Continue;
      if not ReadEntry(IncludeTrailingPathDelimiter(AResolved)
           + Search.Name, False, Entry) then Continue;
      Problem := CacheTrustEntryProblem(Entry, ctrChild, AUserID,
        CacheGroupIsPrivate);
      if Problem <> '' then Refuse(ARoot, Problem);
    until FindNext(Search) <> 0;
  finally
    SysUtils.FindClose(Search);
  end;
end;

procedure RequireTrustedCacheRoot(const ACacheRoot: string);
var
  Entry: TLWPTCacheTrustEntry;
  Problem, Resolved, Root: string;
  UserID: Cardinal;
begin
  Root := ExcludeTrailingPathDelimiter(ExpandFileName(ACacheRoot));
  if Root = '' then
    raise ELWPTCacheTrustError.Create('shared cache root cannot be empty');
  UserID := Cardinal(FpGetEUid);
  if not ReadEntry(Root, False, Entry) then
  begin
    { The parents are ordinary directories, made the way any tool makes
      them; the root is created only below trusted ones, and owner-only
      from the start, since it is private to this user. }
    ForceDirectories(ExtractFileDir(Root));
    CheckAncestors(Root, Root, True, UserID);
    if (FpMkdir(Root, &700) <> 0) and (fpgeterrno <> ESysEEXIST) then
      Refuse(Root, 'it cannot be created ('
        + SysErrorMessage(fpgeterrno) + ')');
  end
  else
    CheckAncestors(Root, Root, True, UserID);
  Resolved := ResolvedPath(Root);
  if Resolved = '' then
    Refuse(Root, 'its path cannot be resolved');
  if not ReadEntry(Resolved, False, Entry) then
    Refuse(Root, Resolved + ' cannot be inspected');
  Problem := CacheTrustEntryProblem(Entry, ctrRoot, UserID,
    CacheGroupIsPrivate);
  if Problem <> '' then Refuse(Root, Problem);
  CheckAncestors(Root, Resolved, False, UserID);
  CheckChildren(Root, Resolved, UserID);
end;
{$ELSE}
procedure RequireTrustedCacheRoot(const ACacheRoot: string);
begin
  if ExcludeTrailingPathDelimiter(ExpandFileName(ACacheRoot)) = '' then
    raise ELWPTCacheTrustError.Create('shared cache root cannot be empty');
  { See the unit comment: Windows relies on the profile's access list, and
    the root is created where it is first written, as before. }
end;
{$ENDIF}

end.

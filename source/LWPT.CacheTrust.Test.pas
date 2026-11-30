{ LWPT.CacheTrust.Test — when LWPT may use a shared cache root.

  The rule itself is checked through CacheTrustEntryProblem with made-up
  owners and groups, because a test cannot create a directory another user
  owns without privileges. On Unix the file-system checks then run against
  real directories in the test's own scratch root. }
program LWPT.CacheTrust.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  cthreads,
  {$ENDIF}
  SysUtils,

  LWPT.CacheTrust,
  TestingPascalLibrary,
  Tests.Scratch;

const
  USER_ID = 501;
  OTHER_USER_ID = 502;
  PRIVATE_GROUP_ID = 501;
  SHARED_GROUP_ID = 20;

type
  TCacheTrustContract = class(TTestSuite)
  private
    FScratch: string;
    {$IFDEF UNIX}
    function TrustProblem(const APath: string): string;
    {$ENDIF}
  protected
    procedure BeforeAll; override;
    procedure AfterAll; override;
  public
    procedure SetupTests; override;
    procedure TestRootMustBeOwnedByTheUser;
    procedure TestRootMustNotBeWritableByOthers;
    procedure TestRootMayBeWritableByThePrivateGroup;
    procedure TestRootMustBeADirectory;
    procedure TestAncestorMustBeOwnedByTheUserOrRoot;
    procedure TestAncestorMayBeOpenOnlyWhenSticky;
    procedure TestChildMustBeOwnedAndPrivate;
    {$IFDEF UNIX}
    procedure TestMissingRootIsCreatedOwnerOnly;
    procedure TestWorldWritableRootIsRefused;
    procedure TestGroupWritableRootOfASharedGroupIsRefused;
    procedure TestOpenParentIsRefusedAndStickyParentAccepted;
    procedure TestLinkedRootIsCheckedWhereItLeads;
    procedure TestOpenChildIsRefused;
    {$ENDIF}
  end;

function PrivateGroupForTest(const AGroupID, AUserID: Cardinal): Boolean;
begin
  Result := (AGroupID = PRIVATE_GROUP_ID) and (AUserID = USER_ID);
end;

function Entry(const AOwnerID, AGroupID, AMode: Cardinal;
  const AIsDirectory: Boolean = True;
  const AIsLink: Boolean = False): TLWPTCacheTrustEntry;
begin
  Result := Default(TLWPTCacheTrustEntry);
  Result.Path := '/cache';
  Result.IsDirectory := AIsDirectory;
  Result.IsLink := AIsLink;
  Result.OwnerID := AOwnerID;
  Result.GroupID := AGroupID;
  Result.Mode := AMode;
end;

function Problem(const AEntry: TLWPTCacheTrustEntry;
  const ARole: TLWPTCacheTrustRole): string;
begin
  Result := CacheTrustEntryProblem(AEntry, ARole, USER_ID,
    PrivateGroupForTest);
end;

procedure TCacheTrustContract.BeforeAll;
begin
  FScratch := CreateScratchRoot('cache-trust');
end;

procedure TCacheTrustContract.AfterAll;
begin
  {$IFDEF UNIX}
  { Restore modes so the scratch root can be removed. }
  FpChmod(FScratch + '/open', &700);
  FpChmod(FScratch + '/world-root', &700);
  FpChmod(FScratch + '/group-root', &700);
  {$ENDIF}
  RecursiveDelete(FScratch);
end;

procedure TCacheTrustContract.TestRootMustBeOwnedByTheUser;
begin
  Expect<string>(Problem(Entry(USER_ID, PRIVATE_GROUP_ID, &700), ctrRoot))
    .ToBe('');
  Expect<string>(Problem(Entry(OTHER_USER_ID, PRIVATE_GROUP_ID, &700),
    ctrRoot)).ToBe('it is owned by uid 502, not by you (uid 501)');
  { Root owns everything anyway, but a root-owned cache is not this
    user's: LWPT would fail to write it, or write it as root. }
  Expect<string>(Problem(Entry(0, 0, &755), ctrRoot))
    .ToBe('it is owned by uid 0, not by you (uid 501)');
end;

procedure TCacheTrustContract.TestRootMustNotBeWritableByOthers;
begin
  Expect<string>(Problem(Entry(USER_ID, SHARED_GROUP_ID, &755), ctrRoot))
    .ToBe('');
  Expect<string>(Problem(Entry(USER_ID, SHARED_GROUP_ID, &777), ctrRoot))
    .ToBe('it is writable by other users (mode 0777)');
  { The sticky bit does not protect a root: others could still create the
    namespace directories LWPT would then use. }
  Expect<string>(Problem(Entry(USER_ID, SHARED_GROUP_ID, &1777), ctrRoot))
    .ToBe('it is writable by other users (mode 1777)');
  Expect<string>(Problem(Entry(USER_ID, SHARED_GROUP_ID, &775), ctrRoot))
    .ToBe('it is writable by group 20, which has members other than you '
      + '(mode 0775)');
end;

procedure TCacheTrustContract.TestRootMayBeWritableByThePrivateGroup;
begin
  { A umask of 002 with user private groups makes every new directory
    group-writable; no other user is in that group. }
  Expect<string>(Problem(Entry(USER_ID, PRIVATE_GROUP_ID, &775), ctrRoot))
    .ToBe('');
  Expect<string>(Problem(Entry(USER_ID, PRIVATE_GROUP_ID, &777), ctrRoot))
    .ToBe('it is writable by other users (mode 0777)');
end;

procedure TCacheTrustContract.TestRootMustBeADirectory;
begin
  Expect<string>(Problem(Entry(USER_ID, PRIVATE_GROUP_ID, &600, False),
    ctrRoot)).ToBe('it is not a directory');
end;

procedure TCacheTrustContract.TestAncestorMustBeOwnedByTheUserOrRoot;
begin
  Expect<string>(Problem(Entry(0, 0, &755), ctrAncestor)).ToBe('');
  Expect<string>(Problem(Entry(USER_ID, PRIVATE_GROUP_ID, &755),
    ctrAncestor)).ToBe('');
  { Its owner can rename the cache root away and put another in place. }
  Expect<string>(Problem(Entry(OTHER_USER_ID, SHARED_GROUP_ID, &755),
    ctrAncestor)).ToBe('its parent directory /cache is owned by uid 502, '
      + 'neither you (uid 501) nor root');
end;

procedure TCacheTrustContract.TestAncestorMayBeOpenOnlyWhenSticky;
begin
  Expect<string>(Problem(Entry(0, 0, &777), ctrAncestor))
    .ToBe('its parent directory /cache is writable by other users '
      + '(mode 0777) and not sticky');
  Expect<string>(Problem(Entry(0, SHARED_GROUP_ID, &775), ctrAncestor))
    .ToBe('its parent directory /cache is writable by group 20, which has '
      + 'members other than you (mode 0775) and not sticky');
  { In a sticky directory such as /tmp only an entry's owner may rename
    or remove it. }
  Expect<string>(Problem(Entry(0, 0, &1777), ctrAncestor)).ToBe('');
  Expect<string>(Problem(Entry(USER_ID, PRIVATE_GROUP_ID, &775),
    ctrAncestor)).ToBe('');
end;

procedure TCacheTrustContract.TestChildMustBeOwnedAndPrivate;
begin
  Expect<string>(Problem(Entry(USER_ID, SHARED_GROUP_ID, &755), ctrChild))
    .ToBe('');
  Expect<string>(Problem(Entry(OTHER_USER_ID, SHARED_GROUP_ID, &755),
    ctrChild)).ToBe('its entry /cache is owned by uid 502, not by you '
      + '(uid 501)');
  Expect<string>(Problem(Entry(USER_ID, SHARED_GROUP_ID, &666, False),
    ctrChild)).ToBe('its entry /cache is writable by other users '
      + '(mode 0666)');
  { A link's mode bits are meaningless (0777 on Linux); its owner is not. }
  Expect<string>(Problem(Entry(USER_ID, SHARED_GROUP_ID, &777, False, True),
    ctrChild)).ToBe('');
  Expect<string>(Problem(Entry(OTHER_USER_ID, SHARED_GROUP_ID, &777, False,
    True), ctrChild)).ToBe('its entry /cache is owned by uid 502, not by '
      + 'you (uid 501)');
end;

{$IFDEF UNIX}
function TCacheTrustContract.TrustProblem(const APath: string): string;
begin
  Result := '';
  try
    RequireTrustedCacheRoot(APath);
  except
    on E: ELWPTCacheTrustError do Result := E.Message;
  end;
end;

function ModeOf(const APath: string): Cardinal;
var
  Info: BaseUnix.Stat;
begin
  if FpLStat(APath, Info) <> 0 then
    raise Exception.CreateFmt('fixture: cannot stat %s', [APath]);
  Result := Cardinal(Info.st_mode) and &7777;
end;

procedure MakeDirectory(const APath: string; const AMode: Cardinal);
begin
  ForceDirectories(APath);
  if FpChmod(APath, AMode) <> 0 then
    raise Exception.CreateFmt('fixture: cannot chmod %s', [APath]);
end;

procedure TCacheTrustContract.TestMissingRootIsCreatedOwnerOnly;
var
  Root: string;
begin
  Root := FScratch + '/created/cache';
  Expect<string>(TrustProblem(Root)).ToBe('');
  Expect<Boolean>(DirectoryExists(Root)).ToBe(True);
  Expect<Cardinal>(ModeOf(Root)).ToBe(&700);
  { An existing private root stays as it is. }
  Expect<string>(TrustProblem(Root)).ToBe('');
end;

procedure TCacheTrustContract.TestWorldWritableRootIsRefused;
var
  Root: string;
begin
  Root := FScratch + '/world-root';
  MakeDirectory(Root, &777);
  Expect<string>(TrustProblem(Root)).ToBe('shared cache root ' + Root
    + ' is not trusted: it is writable by other users (mode 0777)');
end;

procedure TCacheTrustContract.TestGroupWritableRootOfASharedGroupIsRefused;
var
  Info: BaseUnix.Stat;
  Root: string;
begin
  Root := FScratch + '/group-root';
  MakeDirectory(Root, &770);
  if FpLStat(Root, Info) <> 0 then
    raise Exception.Create('fixture: cannot stat the group root');
  { The verdict follows the group database: refused unless the
    directory's group has this user as its only member. }
  if CacheGroupIsPrivate(Cardinal(Info.st_gid), Cardinal(FpGetEUid)) then
    Expect<string>(TrustProblem(Root)).ToBe('')
  else
    Expect<string>(TrustProblem(Root)).ToBe('shared cache root ' + Root
      + ' is not trusted: it is writable by group '
      + IntToStr(Info.st_gid) + ', which has members other than you '
      + '(mode 0770)');
end;

procedure TCacheTrustContract.TestOpenParentIsRefusedAndStickyParentAccepted;
begin
  MakeDirectory(FScratch + '/open', &777);
  Expect<string>(TrustProblem(FScratch + '/open/cache'))
    .ToBe('shared cache root ' + FScratch + '/open/cache is not trusted: '
      + 'its parent directory ' + FScratch + '/open is writable by other '
      + 'users (mode 0777) and not sticky');
  { Nothing is created below a parent that is not trusted. }
  Expect<Boolean>(DirectoryExists(FScratch + '/open/cache')).ToBe(False);
  MakeDirectory(FScratch + '/sticky', &1777);
  Expect<string>(TrustProblem(FScratch + '/sticky/cache')).ToBe('');
  FpChmod(FScratch + '/sticky', &700);
end;

procedure TCacheTrustContract.TestLinkedRootIsCheckedWhereItLeads;
var
  Problem: string;
begin
  { The link sits in a private directory; where it leads is not. }
  MakeDirectory(FScratch + '/open', &777);
  MakeDirectory(FScratch + '/open/target', &700);
  if FpSymlink(PChar(FScratch + '/open/target'),
       PChar(FScratch + '/linked-root')) <> 0 then
    raise Exception.Create('fixture: cannot link the cache root');
  Problem := TrustProblem(FScratch + '/linked-root');
  Expect<Boolean>(Pos('its parent directory ', Problem) > 0).ToBe(True);
  Expect<Boolean>(Pos('/open is writable by other users (mode 0777) and '
    + 'not sticky', Problem) > 0).ToBe(True);
  Expect<Boolean>(Pos(FScratch + '/linked-root is not trusted', Problem) > 0)
    .ToBe(True);
  FpChmod(FScratch + '/open', &700);
  Expect<string>(TrustProblem(FScratch + '/linked-root')).ToBe('');
end;

procedure TCacheTrustContract.TestOpenChildIsRefused;
var
  Root: string;
begin
  { A root tightened after it was open can still hold what others put in
    it then. }
  Root := FScratch + '/tightened';
  MakeDirectory(Root, &700);
  MakeDirectory(Root + '/build-results', &777);
  Expect<string>(TrustProblem(Root)).ToBe('shared cache root ' + Root
    + ' is not trusted: its entry ' + Root + '/build-results is writable by '
    + 'other users (mode 0777)');
  FpChmod(Root + '/build-results', &700);
  Expect<string>(TrustProblem(Root)).ToBe('');
end;
{$ENDIF}

procedure TCacheTrustContract.SetupTests;
begin
  Test('a cache root must be owned by the user',
    TestRootMustBeOwnedByTheUser);
  Test('a cache root must not be writable by other users',
    TestRootMustNotBeWritableByOthers);
  Test('a cache root may be writable by the user''s private group',
    TestRootMayBeWritableByThePrivateGroup);
  Test('a cache root must be a directory', TestRootMustBeADirectory);
  Test('a directory above the root must be owned by the user or root',
    TestAncestorMustBeOwnedByTheUserOrRoot);
  Test('a directory above the root may be open to others only when sticky',
    TestAncestorMayBeOpenOnlyWhenSticky);
  Test('an entry in the root must be the user''s and private',
    TestChildMustBeOwnedAndPrivate);
  {$IFDEF UNIX}
  Test('a missing root is created owner-only',
    TestMissingRootIsCreatedOwnerOnly);
  Test('a world-writable root is refused with its reason',
    TestWorldWritableRootIsRefused);
  Test('a group-writable root is refused unless the group is private',
    TestGroupWritableRootOfASharedGroupIsRefused);
  Test('an open parent is refused and a sticky parent accepted',
    TestOpenParentIsRefusedAndStickyParentAccepted);
  Test('a linked root is checked where the link leads',
    TestLinkedRootIsCheckedWhereItLeads);
  Test('an entry left open to others in the root is refused',
    TestOpenChildIsRefused);
  {$ENDIF}
end;

begin
  TestRunnerProgram.AddSuite(TCacheTrustContract.Create('shared cache trust'));
  TestRunnerProgram.Run;
end.

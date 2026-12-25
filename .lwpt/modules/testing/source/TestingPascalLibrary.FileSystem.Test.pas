{ TestingPascalLibrary.FileSystem.Test - temporary names, removal of a
  test's temporary tree, and file names that the code page cannot spell.

  Every tree here comes from CreateUniqueTempDir. A tree that must survive a
  removal is removed without RemoveTempTree. }

program TestingPascalLibrary.FileSystem.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Process,
  {$ENDIF}
  SysUtils,

  TestingPascalLibrary,
  TestingPascalLibrary.FileSystem;

const
  UNIX_LINKS = 'the tests make symbolic links only on Unix';
  UNIX_PERMISSIONS = 'permission bits exist only on Unix';
  PERMISSIONS_BIND = 'permission bits exist only on Unix and do not bind '
    + 'the superuser';
  WINDOWS_ONLY = 'exists only on Windows';
  PREFIX = 'tpl-file-system-';
  KEPT_NAME = 'kept.txt';

type
  TFileSystemTests = class(TTestSuite)
  private
    FOutside, FRoot: string;
    procedure WriteBelowRoot(const AName: string);
    procedure ExpectRootRemoved;
    procedure ExpectOutsideKept;
  protected
    procedure BeforeEach; override;
    procedure AfterEach; override;
  public
    procedure SetupTests; override;
    procedure TestTempDirSkipsATakenName;
    procedure TestTempNamesSkipFilesAndLinks;
    procedure TestTempDirFailsAtOnceWithoutATempDirectory;
    procedure TestTempFileNameNamesNothing;
    procedure TestRemovesFilesAndDirectories;
    procedure TestNothingAtThePathSucceeds;
    procedure TestRefusesARelativePath;
    procedure TestRefusesDotNames;
    procedure TestRestoresCodePages;
    procedure TestRemovesDanglingAndSelfLinks;
    procedure TestKeepsLinkTargets;
    procedure TestRemovesALinkGivenAsThePath;
    procedure TestRemovesALockedDirectory;
    procedure TestReportsAnEntryItCannotRemove;
    procedure TestReportsAnEntryItCannotRead;
    procedure TestRemovesNamesTheCodePageCannotSpell;
    procedure TestRemovesANameThatIsNotUTF8;
    procedure TestKeepsAJunctionTarget;
    procedure TestRemovesReadOnlyEntries;
    procedure TestRemovesNamesOutsideTheAnsiCodePage;
  end;

procedure WriteTestFile(const APath: string);
var
  Handle: THandle;
begin
  Handle := FileCreate(APath);
  if Handle = THandle(-1) then
    raise Exception.CreateFmt('Could not create %s', [APath]);
  FileClose(Handle);
end;

{$IFDEF UNIX}
procedure MakeLink(const ATarget, ALinkPath: string);
begin
  if FpSymlink(PAnsiChar(ATarget), PAnsiChar(ALinkPath)) <> 0 then
    raise Exception.CreateFmt('Could not link %s to %s', [ALinkPath, ATarget]);
end;
{$ENDIF}

{ True when anything is at APath, a dangling link included. }
function SomethingAt(const APath: string): Boolean;
{$IFDEF UNIX}
var
  Info: Stat;
begin
  Result := FpLstat(PAnsiChar(APath), @Info) = 0;
end;
{$ELSE}
begin
  Result := FileGetAttr(APath) <> -1;
end;
{$ENDIF}

procedure TFileSystemTests.SetupTests;

  procedure TestWhen(const AApplies: Boolean; const AName: string;
    const AMethod: TTestMethod; const AReason: string);
  begin
    if AApplies then Test(AName, AMethod)
    else Skip(AName, AMethod, AReason);
  end;

const
  {$IFDEF UNIX}
  ON_UNIX = True;
  {$ELSE}
  ON_UNIX = False;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  ON_WINDOWS = True;
  {$ELSE}
  ON_WINDOWS = False;
  {$ENDIF}
  {$IF DEFINED(UNIX) AND NOT DEFINED(DARWIN)}
  ANY_BYTES_NAME_A_FILE = True;
  {$ELSE}
  ANY_BYTES_NAME_A_FILE = False;
  {$ENDIF}
var
  PermissionsBind: Boolean;
begin
  {$IFDEF UNIX}
  PermissionsBind := FpGetEUid <> 0;
  {$ELSE}
  PermissionsBind := False;
  {$ENDIF}
  Test('a temp directory skips exactly the name already taken',
    TestTempDirSkipsATakenName);
  Test('a temp directory and a temp file name skip a file or link',
    TestTempNamesSkipFilesAndLinks);
  Test('a missing temp directory fails at once and names the cause',
    TestTempDirFailsAtOnceWithoutATempDirectory);
  Test('a temp file name names nothing yet', TestTempFileNameNamesNothing);
  Test('removal takes files and nested directories',
    TestRemovesFilesAndDirectories);
  Test('removal succeeds when nothing is there', TestNothingAtThePathSucceeds);
  Test('removal refuses a relative path',
    TestRefusesARelativePath);
  Test('removal refuses a path with a . or .. name', TestRefusesDotNames);
  Test('code pages come back as they were', TestRestoresCodePages);
  TestWhen(ON_UNIX, 'removal takes a dangling link and a link to itself',
    TestRemovesDanglingAndSelfLinks, UNIX_LINKS);
  TestWhen(ON_UNIX, 'removal keeps what a link points at', TestKeepsLinkTargets,
    UNIX_LINKS);
  TestWhen(ON_UNIX, 'removal takes a link given as the path, not its target',
    TestRemovesALinkGivenAsThePath, UNIX_LINKS);
  TestWhen(ON_UNIX, 'removal takes a directory without permissions',
    TestRemovesALockedDirectory, UNIX_PERMISSIONS);
  TestWhen(PermissionsBind, 'removal reports an entry it cannot remove',
    TestReportsAnEntryItCannotRemove, PERMISSIONS_BIND);
  TestWhen(PermissionsBind, 'removal reports an entry it cannot read',
    TestReportsAnEntryItCannotRead, PERMISSIONS_BIND);
  TestWhen(ON_UNIX, 'removal takes names the code page cannot spell',
    TestRemovesNamesTheCodePageCannotSpell,
    'only Unix takes the code page of file names from the locale');
  TestWhen(ANY_BYTES_NAME_A_FILE, 'removal takes a name that is not UTF-8',
    TestRemovesANameThatIsNotUTF8, 'this system refuses such a name');
  TestWhen(ON_WINDOWS, 'removal takes a junction, not its target',
    TestKeepsAJunctionTarget, 'a junction ' + WINDOWS_ONLY);
  TestWhen(ON_WINDOWS, 'removal takes read-only entries',
    TestRemovesReadOnlyEntries, 'the read-only attribute ' + WINDOWS_ONLY);
  TestWhen(ON_WINDOWS, 'removal takes names outside the ANSI code page',
    TestRemovesNamesOutsideTheAnsiCodePage, 'that code page ' + WINDOWS_ONLY);
end;

procedure TFileSystemTests.BeforeEach;
begin
  FRoot := CreateUniqueTempDir(PREFIX);
  FOutside := '';
end;

procedure TFileSystemTests.AfterEach;
begin
  if FOutside <> '' then
  begin
    DeleteFile(FOutside + PathDelim + KEPT_NAME);
    RemoveDir(FOutside);
  end;
  Expect<Boolean>(RemoveTempTree(FRoot)).ToBe(True);
end;

procedure TFileSystemTests.WriteBelowRoot(const AName: string);
begin
  WriteTestFile(FRoot + PathDelim + AName);
end;

procedure TFileSystemTests.ExpectRootRemoved;
begin
  Expect<Boolean>(RemoveTempTree(FRoot)).ToBe(True);
  Expect<Boolean>(SomethingAt(FRoot)).ToBe(False);
end;

procedure TFileSystemTests.ExpectOutsideKept;
begin
  Expect<Boolean>(FileExists(FOutside + PathDelim + KEPT_NAME)).ToBe(True);
end;

procedure TFileSystemTests.TestTempDirSkipsATakenName;
var
  Count: Integer;
  Second, Stem, Taken: string;
begin
  Stem := GetTempDir(False);
  Stem := IncludeTrailingPathDelimiter(Stem) + PREFIX
    + IntToStr(GetProcessID) + '-';
  Expect<Integer>(Pos(Stem, FRoot)).ToBe(1);
  Expect<Boolean>(DirectoryExists(FRoot)).ToBe(True);
  { The name the next call tries first, as a dead run with the same process id
    could have left it. }
  Count := StrToInt(Copy(FRoot, Length(Stem) + 1, MaxInt));
  Taken := Stem + IntToStr(Count + 1);
  Second := '';
  Expect<Boolean>(CreateDir(Taken)).ToBe(True);
  try
    Second := CreateUniqueTempDir(PREFIX);
    Expect<string>(Second).ToBe(Stem + IntToStr(Count + 2));
    Expect<Boolean>(DirectoryExists(Second)).ToBe(True);
  finally
    RemoveDir(Taken);
    RemoveDir(Second);
  end;
end;

procedure TFileSystemTests.TestTempNamesSkipFilesAndLinks;
var
  Count: Integer;
  Next, Stem: string;
  Taken: array[1..2] of string;
begin
  Stem := IncludeTrailingPathDelimiter(GetTempDir(False)) + PREFIX
    + IntToStr(GetProcessID) + '-';
  Count := StrToInt(Copy(FRoot, Length(Stem) + 1, MaxInt));
  Taken[1] := Stem + IntToStr(Count + 1);
  Taken[2] := Stem + IntToStr(Count + 3);
  Next := '';
  {$IFDEF UNIX}
  MakeLink(Stem + 'nowhere', Taken[1]);
  MakeLink(Stem + 'nowhere', Taken[2]);
  {$ELSE}
  WriteTestFile(Taken[1]);
  WriteTestFile(Taken[2]);
  {$ENDIF}
  try
    Next := CreateUniqueTempDir(PREFIX);
    Expect<string>(Next).ToBe(Stem + IntToStr(Count + 2));
    Expect<string>(UniqueTempFileName(PREFIX)).ToBe(
      Stem + IntToStr(Count + 4));
  finally
    DeleteFile(Taken[1]);
    DeleteFile(Taken[2]);
    if Next <> '' then RemoveDir(Next);
  end;
end;

function MissingTempDir(AGlobal: Boolean): string;
begin
  Result := IncludeTrailingPathDelimiter(GetCurrentDir)
    + 'tpl-no-such-directory' + PathDelim;
end;

procedure TFileSystemTests.TestTempDirFailsAtOnceWithoutATempDirectory;
var
  Message: string;
  Saved: TGetTempDirEvent;
begin
  Message := '';
  Saved := OnGetTempDir;
  OnGetTempDir := MissingTempDir;
  try
    try
      CreateUniqueTempDir(PREFIX);
    except
      on E: Exception do Message := E.Message;
    end;
  finally
    OnGetTempDir := Saved;
  end;
  Expect<Integer>(Pos('Could not create the temp directory '
    + MissingTempDir(False), Message)).ToBe(1);
end;

procedure TFileSystemTests.TestTempFileNameNamesNothing;
var
  First, Second: string;
begin
  First := UniqueTempFileName(PREFIX);
  Second := UniqueTempFileName(PREFIX);
  Expect<Boolean>(First <> Second).ToBe(True);
  Expect<Boolean>(SomethingAt(First)).ToBe(False);
  Expect<string>(ExtractFilePath(First)).ToBe(ExtractFilePath(FRoot));
end;

procedure TFileSystemTests.TestRemovesFilesAndDirectories;
begin
  WriteBelowRoot('top.txt');
  ForceDirectories(FRoot + PathDelim + 'a' + PathDelim + 'b');
  WriteBelowRoot('a' + PathDelim + 'b' + PathDelim + 'deep.txt');
  CreateDir(FRoot + PathDelim + 'empty');
  ExpectRootRemoved;
end;

procedure TFileSystemTests.TestNothingAtThePathSucceeds;
begin
  RemoveDir(FRoot);
  Expect<Boolean>(RemoveTempTree(FRoot)).ToBe(True);
  Expect<Boolean>(RemoveTempTree('')).ToBe(True);
end;

procedure TFileSystemTests.TestRefusesARelativePath;
begin
  { Nothing has this name, so only a refusal gives False. }
  Expect<Boolean>(RemoveTempTree('tpl-no-such-name')).ToBe(False);
  Expect<Boolean>(RemoveTempTree('tpl-no-such-name' + PathDelim)).ToBe(False);
end;

{ Every path stays inside FRoot, so a refusal that failed could empty only
  this test's own directory. }
procedure TFileSystemTests.TestRefusesDotNames;
var
  Sub: string;
begin
  Sub := FRoot + PathDelim + 'sub';
  CreateDir(Sub);
  WriteBelowRoot('beside.txt');
  WriteBelowRoot('sub' + PathDelim + 'inside.txt');
  Expect<Boolean>(RemoveTempTree(Sub + PathDelim + '..')).ToBe(False);
  Expect<Boolean>(RemoveTempTree(Sub + PathDelim + '..' + PathDelim))
    .ToBe(False);
  Expect<Boolean>(RemoveTempTree(Sub + PathDelim + '.')).ToBe(False);
  Expect<Boolean>(RemoveTempTree(FRoot + PathDelim + '.' + PathDelim + 'sub'))
    .ToBe(False);
  {$IFDEF UNIX}
  MakeLink(Sub, FRoot + PathDelim + 'to-sub');
  Expect<Boolean>(RemoveTempTree(FRoot + PathDelim + 'to-sub' + PathDelim
    + '.')).ToBe(False);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  { Windows drops the dots and spaces that end a name. }
  Expect<Boolean>(RemoveTempTree(Sub + PathDelim + '.. ')).ToBe(False);
  {$ENDIF}
  Expect<Boolean>(FileExists(FRoot + PathDelim + 'beside.txt')).ToBe(True);
  Expect<Boolean>(FileExists(Sub + PathDelim + 'inside.txt')).ToBe(True);
  ExpectRootRemoved;
end;

procedure TFileSystemTests.TestRestoresCodePages;
var
  FileSystem, RTLFileSystem, System: TSystemCodePage;
  Saved: TProcessCodePages;
begin
  System := DefaultSystemCodePage;
  FileSystem := DefaultFileSystemCodePage;
  RTLFileSystem := DefaultRTLFileSystemCodePage;
  Saved := UseProcessCodePage(CP_ASCII);
  try
    Expect<Integer>(DefaultFileSystemCodePage).ToBe(CP_ASCII);
    Expect<Integer>(DefaultRTLFileSystemCodePage).ToBe(CP_ASCII);
    Expect<Integer>(DefaultSystemCodePage).ToBe(System);
    { The test may change this one itself. }
    if System = CP_UTF8 then DefaultSystemCodePage := CP_ASCII
    else DefaultSystemCodePage := CP_UTF8;
  finally
    RestoreProcessCodePages(Saved);
  end;
  Expect<Integer>(DefaultFileSystemCodePage).ToBe(FileSystem);
  Expect<Integer>(DefaultRTLFileSystemCodePage).ToBe(RTLFileSystem);
  Expect<Integer>(DefaultSystemCodePage).ToBe(System);
end;

{$IFDEF UNIX}
procedure TFileSystemTests.TestRemovesDanglingAndSelfLinks;
begin
  CreateDir(FRoot + PathDelim + 'sub');
  MakeLink(FRoot + PathDelim + 'gone', FRoot + PathDelim + 'sub' + PathDelim
    + 'dangling');
  MakeLink(FRoot + PathDelim + 'self', FRoot + PathDelim + 'self');
  ExpectRootRemoved;
end;

procedure TFileSystemTests.TestKeepsLinkTargets;
begin
  FOutside := CreateUniqueTempDir(PREFIX);
  WriteTestFile(FOutside + PathDelim + KEPT_NAME);
  MakeLink(FOutside, FRoot + PathDelim + 'to-directory');
  MakeLink(FOutside + PathDelim + KEPT_NAME, FRoot + PathDelim + 'to-file');
  ExpectRootRemoved;
  ExpectOutsideKept;
end;

procedure TFileSystemTests.TestRemovesALinkGivenAsThePath;
var
  Link: string;
begin
  FOutside := CreateUniqueTempDir(PREFIX);
  WriteTestFile(FOutside + PathDelim + KEPT_NAME);
  Link := FRoot + PathDelim + 'link';
  MakeLink(FOutside, Link);
  Expect<Boolean>(RemoveTempTree(Link)).ToBe(True);
  Expect<Boolean>(SomethingAt(Link)).ToBe(False);
  ExpectOutsideKept;
end;

procedure TFileSystemTests.TestRemovesALockedDirectory;
var
  Locked: string;
begin
  Locked := FRoot + PathDelim + 'locked';
  ForceDirectories(Locked + PathDelim + 'inner');
  WriteTestFile(Locked + PathDelim + 'inner' + PathDelim + 'file.txt');
  FpChmod(PAnsiChar(Locked + PathDelim + 'inner'), 0);
  FpChmod(PAnsiChar(Locked), 0);
  ExpectRootRemoved;
end;

{ RemoveTempTree's answer for a file whose parent directory, outside the tree
  it is asked for, has only AParentMode. }
function RemovesChildUnder(const ARoot: string;
  const AParentMode: TMode): Boolean;
var
  Child, Parent: string;
begin
  Parent := ARoot + PathDelim + 'parent';
  Child := Parent + PathDelim + 'child.txt';
  CreateDir(Parent);
  WriteTestFile(Child);
  FpChmod(PAnsiChar(Parent), AParentMode);
  try
    Result := RemoveTempTree(Child);
  finally
    FpChmod(PAnsiChar(Parent), S_IRWXU);
  end;
end;

procedure TFileSystemTests.TestReportsAnEntryItCannotRemove;
begin
  Expect<Boolean>(RemovesChildUnder(FRoot, &500)).ToBe(False);
end;

procedure TFileSystemTests.TestReportsAnEntryItCannotRead;
begin
  Expect<Boolean>(RemovesChildUnder(FRoot, 0)).ToBe(False);
end;

procedure TFileSystemTests.TestRemovesNamesTheCodePageCannotSpell;
const
  { The UTF-8 bytes of an e with an acute accent, and .txt }
  E_ACUTE_TXT: array[0..5] of Byte = ($C3, $A9, $2E, $74, $78, $74);
var
  Again, Created, Removed: Boolean;
  Handle: cint;
  Nested: RawByteString;
  Saved: TProcessCodePages;
begin
  Nested := RawByteString(FRoot) + PathDelim + 'd'#$C3#$A9;
  Expect<Integer>(FpMkdir(PAnsiChar(Nested), S_IRWXU)).ToBe(0);
  { The euro sign is no character of ISO-8859-1. }
  Nested := Nested + PathDelim + #$E2#$82#$AC'.txt';
  Handle := FpOpen(PAnsiChar(Nested), O_WRONLY or O_CREAT or O_EXCL, S_IRWXU);
  Expect<Boolean>(Handle >= 0).ToBe(True);
  FpClose(Handle);
  Created := CreateFileNamedByBytes(FRoot, E_ACUTE_TXT, 'top');
  Again := CreateFileNamedByBytes(FRoot, E_ACUTE_TXT, 'again');
  { ASCII lists each name with ? for every byte above 7F, and no file has
    that name. }
  Saved := UseProcessCodePage(CP_ASCII);
  try
    Removed := RemoveTempTree(FRoot);
  finally
    RestoreProcessCodePages(Saved);
  end;
  Expect<Boolean>(Created).ToBe(True);
  Expect<Boolean>(Again).ToBe(False);
  Expect<Boolean>(Removed).ToBe(True);
  Expect<Boolean>(SomethingAt(FRoot)).ToBe(False);
end;

procedure TFileSystemTests.TestRemovesANameThatIsNotUTF8;
const
  { E9 is an e with an acute accent in ISO-8859-1. }
  NOT_UTF8_TXT: array[0..4] of Byte = ($E9, $2E, $74, $78, $74);
begin
  Expect<Boolean>(CreateFileNamedByBytes(FRoot, NOT_UTF8_TXT, 'x'))
    .ToBe(True);
  ExpectRootRemoved;
end;
{$ELSE}
procedure TFileSystemTests.TestRemovesDanglingAndSelfLinks;
begin
end;

procedure TFileSystemTests.TestKeepsLinkTargets;
begin
end;

procedure TFileSystemTests.TestRemovesALinkGivenAsThePath;
begin
end;

procedure TFileSystemTests.TestRemovesALockedDirectory;
begin
end;

procedure TFileSystemTests.TestReportsAnEntryItCannotRemove;
begin
end;

procedure TFileSystemTests.TestReportsAnEntryItCannotRead;
begin
end;

procedure TFileSystemTests.TestRemovesNamesTheCodePageCannotSpell;
begin
end;

procedure TFileSystemTests.TestRemovesANameThatIsNotUTF8;
begin
end;
{$ENDIF}

{$IFDEF MSWINDOWS}
{ Declared here rather than through the Windows unit, which would shadow
  SysUtils routines. }
function TerminateChildHandle(AProcess: THandle;
  AExitCode: LongWord): LongBool; stdcall;
  external 'kernel32.dll' name 'TerminateProcess';

procedure MakeJunction(const ATarget, ALinkPath: string);
const
  TIMEOUT_MILLISECONDS = 60000;
var
  Command: TProcess;
  StartedAt: QWord;
begin
  Command := TProcess.Create(nil);
  try
    Command.Executable := GetEnvironmentVariable('ComSpec');
    Command.Parameters.Add('/C');
    Command.Parameters.Add('mklink /J "' + ALinkPath + '" "' + ATarget
      + '" >NUL');
    Command.Execute;
    StartedAt := GetTickCount64;
    while Command.Running
      and (GetTickCount64 - StartedAt < TIMEOUT_MILLISECONDS) do Sleep(10);
    if Command.Running then
    begin
      TerminateChildHandle(Command.ProcessHandle, 1);
      raise Exception.Create('mklink did not finish');
    end;
    if (Command.ExitCode <> 0) or not DirectoryExists(ALinkPath) then
      raise Exception.CreateFmt('Could not link %s to %s',
        [ALinkPath, ATarget]);
  finally
    Command.Free;
  end;
end;

procedure TFileSystemTests.TestKeepsAJunctionTarget;
begin
  FOutside := CreateUniqueTempDir(PREFIX);
  WriteTestFile(FOutside + PathDelim + KEPT_NAME);
  MakeJunction(FOutside, FRoot + '\junction');
  ExpectRootRemoved;
  ExpectOutsideKept;
end;

procedure TFileSystemTests.TestRemovesReadOnlyEntries;
var
  Objects: string;
begin
  Objects := FRoot + '\objects';
  CreateDir(Objects);
  WriteBelowRoot('objects\only');
  WriteBelowRoot('objects\archived');
  { As git leaves an object file, with and without another attribute. }
  Expect<Integer>(FileSetAttr(Objects + '\only', faReadOnly)).ToBe(0);
  Expect<Integer>(FileSetAttr(Objects + '\archived', faReadOnly or faArchive))
    .ToBe(0);
  Expect<Integer>(FileSetAttr(Objects, faReadOnly)).ToBe(0);
  Expect<Boolean>(DeleteFile(Objects + '\only')).ToBe(False);
  ExpectRootRemoved;
end;

procedure TFileSystemTests.TestRemovesNamesOutsideTheAnsiCodePage;
var
  Directory: UnicodeString;
  Handle: THandle;
begin
  { No ANSI code page has both a CJK and an Arabic letter. }
  Directory := UnicodeString(FRoot) + '\' + WideChar($65E5) + WideChar($0639);
  Expect<Boolean>(CreateDir(Directory)).ToBe(True);
  Handle := FileCreate(Directory + '\' + WideChar($0639) + WideChar($65E5));
  Expect<Boolean>(Handle <> THandle(-1)).ToBe(True);
  FileClose(Handle);
  ExpectRootRemoved;
end;
{$ELSE}
procedure TFileSystemTests.TestKeepsAJunctionTarget;
begin
end;

procedure TFileSystemTests.TestRemovesReadOnlyEntries;
begin
end;

procedure TFileSystemTests.TestRemovesNamesOutsideTheAnsiCodePage;
begin
end;
{$ENDIF}

begin
  TestRunnerProgram.AddSuite(TFileSystemTests.Create('test file system'));
  TestRunnerProgram.Run;
end.

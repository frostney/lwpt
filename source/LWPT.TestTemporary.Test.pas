{ LWPT.TestTemporary.Test — the private temporary directory of a running
  test program (ADR-0078). }
program LWPT.TestTemporary.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  cthreads,
  BaseUnix,
  {$ENDIF}
  SysUtils,

  LWPT.TestTemporary,
  TestingPascalLibrary,
  Tests.Scratch;

type
  TTestTemporaryTests = class(TTestSuite)
  private
    FScratch: string;
  protected
    procedure BeforeAll; override;
    procedure AfterAll; override;
  public
    procedure SetupTests; override;
    procedure TestDirectoriesAreEmptyAndDistinct;
    procedure TestLeftoversAreNamedInOrder;
    procedure TestLongLeftoverListIsBounded;
    procedure TestReadOnlyContentIsRemoved;
    {$IFDEF UNIX}
    procedure TestLinksAreNamedAndNotFollowed;
    {$ENDIF}
  end;

procedure TTestTemporaryTests.BeforeAll;
begin
  FScratch := CreateScratchRoot('test-temporary');
end;

procedure TTestTemporaryTests.AfterAll;
begin
  RecursiveDelete(FScratch);
end;

procedure TTestTemporaryTests.TestDirectoriesAreEmptyAndDistinct;
var
  First, Second: string;
  {$IFDEF UNIX}
  Info: TStat;
  {$ENDIF}
begin
  First := CreateTestTemporaryDirectory(FScratch);
  Second := CreateTestTemporaryDirectory(FScratch);
  Expect<Boolean>(First <> Second).ToBe(True);
  {$IFDEF UNIX}
  Expect<Integer>(FpStat(First, Info)).ToBe(0);
  Expect<Integer>(Info.st_mode and &777).ToBe(&700);
  {$ENDIF}
  Expect<string>(TestLeftovers(First)).ToBe('');
  Expect<string>(RemoveTestTemporaryDirectory(First)).ToBe('');
  Expect<Boolean>(DirectoryExists(First)).ToBe(False);
  Expect<Boolean>(DirectoryExists(Second)).ToBe(True);
  Expect<string>(RemoveTestTemporaryDirectory(Second)).ToBe('');
end;

procedure TTestTemporaryTests.TestLeftoversAreNamedInOrder;
var
  Path: string;
begin
  Path := CreateTestTemporaryDirectory(FScratch);
  WriteTextFile(Path + '/b.txt', 'b');
  WriteTextFile(Path + '/a/nested.txt', 'a');
  Expect<string>(TestLeftovers(Path)).ToBe('a/, b.txt');
  Expect<string>(RemoveTestTemporaryDirectory(Path)).ToBe('');
  Expect<Boolean>(DirectoryExists(Path)).ToBe(False);
end;

procedure TTestTemporaryTests.TestLongLeftoverListIsBounded;
var
  i: Integer;
  Path: string;
begin
  Path := CreateTestTemporaryDirectory(FScratch);
  for i := 10 to 22 do WriteTextFile(Path + '/' + IntToStr(i), 'x');
  Expect<string>(TestLeftovers(Path)).ToBe(
    '10, 11, 12, 13, 14, 15, 16, 17, 18, 19 and 3 more');
  Expect<string>(RemoveTestTemporaryDirectory(Path)).ToBe('');
end;

procedure TTestTemporaryTests.TestReadOnlyContentIsRemoved;
var
  Path: string;
begin
  Path := CreateTestTemporaryDirectory(FScratch);
  WriteTextFile(Path + '/locked/file.txt', 'x');
  {$IFDEF UNIX}
  { This does not stop the superuser, for whom the case proves less. }
  Expect<Integer>(FpChmod(Path + '/locked', &500)).ToBe(0);
  {$ELSE}
  Expect<Integer>(FileSetAttr(Path + '/locked/file.txt', faReadOnly))
    .ToBe(0);
  {$ENDIF}
  Expect<string>(RemoveTestTemporaryDirectory(Path)).ToBe('');
  Expect<Boolean>(DirectoryExists(Path)).ToBe(False);
end;

{$IFDEF UNIX}
procedure TTestTemporaryTests.TestLinksAreNamedAndNotFollowed;
var
  Outside, Path: string;
begin
  Outside := FScratch + '/outside';
  WriteTextFile(Outside + '/kept.txt', 'x');
  Path := CreateTestTemporaryDirectory(FScratch);
  Expect<Integer>(FpSymlink(PChar(ExpandFileName(Outside)),
    PChar(Path + '/directory'))).ToBe(0);
  Expect<Integer>(FpSymlink('missing', PChar(Path + '/dangling'))).ToBe(0);
  Expect<string>(TestLeftovers(Path)).ToBe('dangling, directory');
  Expect<string>(RemoveTestTemporaryDirectory(Path)).ToBe('');
  Expect<Boolean>(DirectoryExists(Path)).ToBe(False);
  Expect<Boolean>(FileExists(Outside + '/kept.txt')).ToBe(True);
end;
{$ENDIF}

procedure TTestTemporaryTests.SetupTests;
begin
  Test('each directory is new, empty and removed on its own',
    TestDirectoriesAreEmptyAndDistinct);
  Test('leftovers are named in order', TestLeftoversAreNamedInOrder);
  Test('a long list of leftovers is cut short', TestLongLeftoverListIsBounded);
  Test('read-only content is removed', TestReadOnlyContentIsRemoved);
  {$IFDEF UNIX}
  Test('links are named and removed but never followed',
    TestLinksAreNamedAndNotFollowed);
  {$ENDIF}
end;

begin
  TestRunnerProgram.AddSuite(TTestTemporaryTests.Create('test temporary'));
  TestRunnerProgram.Run;
end.

program LWPT.History.Test;

{$I Shared.inc}

uses
  SysUtils,

  LWPT.Core,
  LWPT.History,
  TestingPascalLibrary;

type
  TLWPTHistoryTests = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure WindowsPerFile;
    procedure Copies;
    procedure Incomplete;
    procedure Invalid;
    procedure PathBytes;
  end;

function Commit(const AID, AParent: string): string;
begin
  Result := '@' + AID + ' ' + AParent + #0;
end;

function Change(const APath, ACounts: string; const AKind: Char = 'M';
  const AWidth: Integer = 40): string;
begin
  Result := #10':100644 100644 ' + StringOfChar('a', AWidth) + ' '
    + StringOfChar('b', AWidth) + ' ' + AKind + #0 + APath
    + #0 + ACounts + #9 + APath + #0;
end;

procedure TLWPTHistoryTests.WindowsPerFile;
var
  History: TLWPTGitHistory;
  A, B, C, D: string;
  Lines: Int64;
begin
  A := StringOfChar('a', 40);
  B := StringOfChar('b', 40);
  C := StringOfChar('c', 40);
  D := StringOfChar('d', 40);
  History := TLWPTGitHistory.Create(TStringArray.Create('busy', 'old'), A, 2);
  try
    Expect<Boolean>(History.AcceptPage(Commit(A, B) + Change('busy', '3'#9'4')
      + Commit(B, C) + Change('busy', '-'#9'-'))).ToBe(True);
    Expect<string>(History.Next).ToBe(C);
    Expect<Integer>(History.Remaining).ToBe(1);
    Expect<Boolean>(History.ChangedLines(0, Lines)).ToBe(True);
    Expect<Int64>(Lines).ToBe(7);
    Expect<Boolean>(History.ChangedLines(1, Lines)).ToBe(False);
    Expect<Boolean>(History.AcceptPage(Commit(C, D) + Change('busy', '99'#9'0')
      + Commit(D, '') + Change('old', '8'#9'0', 'A'))).ToBe(True);
    Expect<Boolean>(History.ChangedLines(0, Lines)).ToBe(True);
    Expect<Int64>(Lines).ToBe(7);
    Expect<Boolean>(History.ChangedLines(1, Lines)).ToBe(True);
    Expect<Int64>(Lines).ToBe(8);
  finally
    History.Free;
  end;
end;

procedure TLWPTHistoryTests.Copies;
var
  History: TLWPTGitHistory;
  A, B, C: string;
  Lines: Int64;
begin
  A := StringOfChar('a', 64);
  B := StringOfChar('b', 64);
  C := StringOfChar('c', 64);
  History := TLWPTGitHistory.Create(
    TStringArray.Create('same', 'moved', 'other'), A, 1);
  try
    Expect<Boolean>(History.AcceptPage(Commit(A, B) + Change('same', '5'#9'0', 'A', 64)
      + Commit(B, C) + Change('moved', '6'#9'0', 'A', 64)
      + Commit(C, '') + Change('other', '9'#9'0', 'A', 64))).ToBe(True);
    Expect<Boolean>(History.ChangedLines(0, Lines)).ToBe(False);
    Expect<Boolean>(History.AcceptCopies('C100'#0'old'#0'same'#0
      + 'R087'#0'previous'#0'moved'#0)).ToBe(True);
    Expect<Boolean>(History.ChangedLines(0, Lines)).ToBe(False);
    Expect<Boolean>(History.ChangedLines(1, Lines)).ToBe(False);
    Expect<Boolean>(History.ChangedLines(2, Lines)).ToBe(True);
    Expect<Int64>(Lines).ToBe(9);
  finally
    History.Free;
  end;
end;

procedure TLWPTHistoryTests.Incomplete;
var
  History: TLWPTGitHistory;
  A, B: string;
  Lines: Int64;
begin
  A := StringOfChar('a', 40);
  B := StringOfChar('b', 40);
  History := TLWPTGitHistory.Create(TStringArray.Create('p'), A, 10);
  try
    Expect<Boolean>(History.AcceptPage(Commit(A, B) + Change('p', '1'#9'0'))).ToBe(True);
    Expect<Boolean>(History.ChangedLines(0, Lines)).ToBe(False);
    Expect<Boolean>(History.AcceptPage(Commit(B, A + ' ' + B))).ToBe(False);
    Expect<Boolean>(History.ChangedLines(0, Lines)).ToBe(False);
  finally
    History.Free;
  end;
end;

procedure TLWPTHistoryTests.Invalid;
var
  A, B: string;

  procedure Reject(const APage: string);
  var
    History: TLWPTGitHistory;
    Lines: Int64;
  begin
    History := TLWPTGitHistory.Create(TStringArray.Create('p'), A, 1);
    try
      Expect<Boolean>(History.AcceptPage(APage)).ToBe(False);
      Expect<Boolean>(History.ChangedLines(0, Lines)).ToBe(False);
    finally
      History.Free;
    end;
  end;

begin
  A := StringOfChar('a', 40);
  B := StringOfChar('b', 40);
  Reject('');
  Reject(Commit(B, ''));
  Reject(Commit(A, 'bad parent'));
  Reject(Commit(A, '') + Change('p', '1'#9'0') + 'partial');
  Reject(Commit(A, '') + Change('p', '1'#9'-'));
  Reject(Commit(A, '') + Change('p', '9223372036854775807'#9'1'));
  Reject(Commit(A, '') + ':100644 100644 aaaaaaa bbbbbbb M'#0'p'#0);
  Reject(Commit(A, '') + ': M'#0'p'#0'1'#9'0'#9'p'#0);
  Reject(Commit(A, '') + StringReplace(Change('p', '1'#9'0'), #9'p'#0, #9'q'#0, []));
end;

procedure TLWPTHistoryTests.PathBytes;
var
  History: TLWPTGitHistory;
  A, Path: string;
  Lines: Int64;
begin
  A := StringOfChar('a', 40);
  Path := 'source/a'#9'new'#10'line.pas';
  History := TLWPTGitHistory.Create(
    TStringArray.Create(Path, 'source/*', 'Source/a', ':magic', 'src/'#233'.pas',
      'src/'#195#169'.pas', 'src/e'#204#129'.pas', 'src/old.pas'), A, 100);
  try
    Expect<Boolean>(History.AcceptPage(Commit(A, StringOfChar('b', 40))
      + Change(Path, '5'#9'3') + Commit(StringOfChar('b', 40), '')
      + Change('src/old.pas/child', '1'#9'0'))).ToBe(True);
    Expect<Boolean>(History.ChangedLines(0, Lines)).ToBe(True);
    Expect<Int64>(Lines).ToBe(8);
    Expect<Boolean>(History.ChangedLines(1, Lines)).ToBe(False);
    Expect<Boolean>(History.ChangedLines(2, Lines)).ToBe(True);
    Expect<Int64>(Lines).ToBe(0);
    Expect<Boolean>(History.ChangedLines(3, Lines)).ToBe(False);
    Expect<Boolean>(History.ChangedLines(4, Lines)).ToBe(False);
    Expect<Boolean>(History.ChangedLines(5, Lines)).ToBe(False);
    Expect<Boolean>(History.ChangedLines(6, Lines)).ToBe(False);
    Expect<Boolean>(History.ChangedLines(7, Lines)).ToBe(False);
  finally
    History.Free;
  end;
end;

procedure TLWPTHistoryTests.SetupTests;
begin
  Test('counts binary touches and independent per-file windows across pages', WindowsPerFile);
  Test('defers copies and renames even at the end of the window', Copies);
  Test('falls back on a partial window or merge', Incomplete);
  Test('rejects malformed records and gaps without returning partial counts', Invalid);
  Test('retains tabs and newlines and defers pathspec patterns', PathBytes);
end;

begin
  TestRunnerProgram.AddSuite(TLWPTHistoryTests.Create(PROJECT_NAME + '.History'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

program LWPT.UnifiedDiff.Test;

{$I Shared.inc}

uses
  Classes,
  StrUtils,
  SysUtils,

  LWPT.Core,
  LWPT.UnifiedDiff,
  TestingPascalLibrary;

type
  TDiffSuite = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestStableRoundTrip;
    procedure TestAddsAndDeletes;
    procedure TestOffsetsAndConflicts;
    procedure TestMalformed;
    procedure TestInputs;
  end;

const
  FileName = 'units/A File.pas';
  Header = '--- a/units/A File.pas'#10'+++ b/units/A File.pas'#10;

function Diff(const AOld, ANew: string; ABefore: Boolean = True;
  AAfter: Boolean = True): string;
var
  Lines: TStringList;
begin
  Lines := TStringList.Create;
  try
    Lines.LineBreak := #10;
    AppendUnifiedDiff(Lines, FileName, AOld, ANew, ABefore, AAfter);
    Result := Lines.Text;
  finally
    Lines.Free;
  end;
end;

function Apply(const AText, APatch: string): string;
var
  Reader: TLWPTPatchReader;
begin
  Reader := TLWPTPatchReader.Create(APatch);
  try
    Expect<Boolean>(Reader.NextFile).ToBe(True);
    Expect<string>(Reader.Name).ToBe(FileName);
    Result := Reader.Apply(AText);
    Expect<Boolean>(Reader.NextFile).ToBe(False);
  finally
    Reader.Free;
  end;
end;

procedure Reject(const AText, APatch: string);
begin
  try
    Apply(AText, APatch);
    raise Exception.Create('accepted an invalid patch');
  except
    on E: EManifestError do
    begin
      if Pos('hunk', E.Message) = 0 then raise;
    end;
  end;
end;

procedure TDiffSuite.TestStableRoundTrip;
const
  Gap = 'a'#10'b'#10'c'#10'd'#10'e'#10'f'#10'g'#10'h'#10'i'#10'j'#10;
  Before = 'top'#10 + Gap + 'bottom';
  After = 'top'#10'added'#10 + Gap + 'last'#10;
var
  Patch: string;
begin
  Patch := Diff(Before, After);
  Expect<string>(Patch).ToBe(Header
    + '@@ -1,4 +1,5 @@'#10' top'#10'+added'#10' a'#10' b'#10' c'#10
    + '@@ -9,4 +10,4 @@'#10' h'#10' i'#10' j'#10'-bottom'#10
    + '\ No newline at end of file'#10'+last'#10);
  Expect<string>(Diff(After, After)).ToBe('');
  Expect<string>(Apply(Before, Patch)).ToBe(After);
end;

procedure TDiffSuite.TestAddsAndDeletes;
const
  Body = 'added'#10'lines';
var
  Patch: string;
begin
  Patch := Diff('', Body, False);
  Expect<Boolean>(Pos('--- /dev/null'#10, Patch) = 1).ToBe(True);
  Expect<string>(Apply('', Patch)).ToBe(Body);
  Patch := Diff(Body, '', True, False);
  Expect<string>(Apply(Body, Patch)).ToBe('');
  Reject('extra'#10 + Body, Patch);
end;

procedure TDiffSuite.TestOffsetsAndConflicts;
const
  Source = 'one'#10'two'#10'three'#10;
  Changed = 'one'#10'Two'#10'three'#10;
var
  Patch, Body: string;
  Reader: TLWPTPatchReader;
begin
  Patch := Diff(Source, Changed);
  Expect<string>(Apply('header'#10 + Source, Patch)).ToBe('header'#10 + Changed);
  Reject('header'#10 + Source + Source, Patch);
  Reject('one'#10'new'#10'three'#10, Patch);
  Reject('two'#10'three'#10, Patch);
  { About 2.56 million comparisons per target. Searching one file
    must not consume another file's allowance. }
  Patch := Header + '@@ -1,1601 +1,1601 @@'#10 + DupeString(' a'#10, 1600)
    + '-last'#10'+changed'#10;
  Body := DupeString('a'#10, 3200) + 'last'#10;
  Reader := TLWPTPatchReader.Create(Patch +
    StringReplace(Patch, FileName, 'other.pas', [rfReplaceAll]));
  try
    Expect<Boolean>(Reader.NextFile).ToBe(True);
    Expect<Boolean>(EndsStr('changed'#10, Reader.Apply(Body))).ToBe(True);
    Expect<Boolean>(Reader.NextFile).ToBe(True);
    Expect<Boolean>(EndsStr('changed'#10, Reader.Apply(Body))).ToBe(True);
  finally
    Reader.Free;
  end;
  Reject(DupeString('a'#10, 2000) + Body, Patch);
end;

procedure TDiffSuite.TestMalformed;
begin
  Reject('', '');
  Reject('', '--- a/mismatch'#10'+++ b/path'#10);
  Reject('', Header);
  Reject('', Header + '@@ -1,0 +1,1 @@'#10'+bad'#10);
  Reject('', Header + '@@ -0,0 +1,2 @@'#10'+short'#10);
  Reject('', Header + '@@ -0,0 +1,1 @@'#10'+unterminated');
  Reject('', Header + '@@ -0,0 +1,999999999999 @@'#10);
  Reject('a'#10, Header + '@@ -1 +1 @@'#10' a'#10);
  Reject('a'#10, Header + '@@ -1 +1 @@'#10'-a'#10'+z'#10
    + '@@ -1 +1 @@'#10'-a'#10'+z'#10);
end;

procedure TDiffSuite.TestInputs;
const
  Cases: array[0..8] of string = ('', #10, #10#10, 'a', 'a'#10,
    'b'#10'a'#10, 'a'#10'a'#10'b', '  '#10#9#10' ', '---'#10'+++'#10'@@'#10);
var
  I, J: Integer;
  Patch: string;
begin
  for I := Low(Cases) to High(Cases) do
    for J := Low(Cases) to High(Cases) do
      if I <> J then
      begin
        Patch := Diff(Cases[I], Cases[J]);
        Expect<string>(Apply(Cases[I], Patch)).ToBe(Cases[J]);
      end;
  try
    Diff('old', 'x'#0'y');
    Fail('accepted a binary edit');
  except
    on E: EManifestError do
    begin
      if Pos('text', E.Message) = 0 then raise;
    end;
  end;
end;

procedure TDiffSuite.SetupTests;
begin
  Test('stable context and multiple hunks, including missing final LF', TestStableRoundTrip);
  Test('whole-file additions and deletions round trip', TestAddsAndDeletes);
  Test('offsets require a unique exact match', TestOffsetsAndConflicts);
  Test('malformed hunks fail closed', TestMalformed);
  Test('round trips preserve byte content and reject binary edits', TestInputs);
end;

begin
  TestRunnerProgram.AddSuite(TDiffSuite.Create(PROJECT_NAME + '.UnifiedDiff'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

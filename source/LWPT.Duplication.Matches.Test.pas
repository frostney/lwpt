{ LWPT.Duplication.Matches.Test — group selection against a plain reference. }
program LWPT.Duplication.Matches.Test;

{$I Shared.inc}

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  {$IFDEF WINDOWS}
  Windows,
  {$ENDIF}
  SysUtils,

  LWPT.Core,
  LWPT.Duplication.Matches,
  TestingPascalLibrary;

type
  TMatchTests = class(TTestSuite)
  private
    FTokens: TLWPTMatchTokenArray;
    FRegions: TLWPTMatchRegionArray;
    procedure AddRegion(const AStart, AEnd, AMinimum, AFamily: Integer);
    procedure AddToken(const AName: Integer; const ARenameable: Boolean);
    procedure LosingFirstStream(const ASize: Integer);
    procedure MixedMinimumStream(const ASize: Integer);
    procedure RandomStream;
    function ReferenceGroups: TLWPTMatchGroupArray;
    procedure Reset;
    function Selected: string;
    function SelectionTime: QWord;
  public
    procedure SetupTests; override;
    procedure TestNoRegions;
    procedure TestRenamedWindowsMatch;
    procedure TestRandomStreamsMatchReference;
    procedure TestLongRunIsOnePair;
    procedure TestLongTableOfRuns;
    procedure TestGroupThatKeepsLosingItsFirst;
    procedure TestTimeFollowsTheTokenCount;
  end;

function Describe(const AGroups: TLWPTMatchGroupArray): string;
var
  GroupIndex, StartIndex: Integer;
begin
  Result := '';
  for GroupIndex := 0 to High(AGroups) do
  begin
    Result := Result + IntToStr(AGroups[GroupIndex].TokenCount) + ':';
    for StartIndex := 0 to High(AGroups[GroupIndex].Starts) do
      Result := Result + ' ' + IntToStr(
        AGroups[GroupIndex].Starts[StartIndex]);
    Result := Result + ';';
  end;
end;

procedure TMatchTests.Reset;
begin
  FTokens := nil;
  FRegions := nil;
end;

procedure TMatchTests.AddRegion(const AStart, AEnd, AMinimum,
  AFamily: Integer);
var
  Count: Integer;
begin
  if AEnd <= AStart then Exit;
  Count := Length(FRegions);
  SetLength(FRegions, Count + 1);
  FRegions[Count].StartToken := AStart;
  FRegions[Count].EndToken := AEnd;
  FRegions[Count].MinimumTokens := AMinimum;
  FRegions[Count].Family := AFamily;
end;

{ Names from 1 upwards are renameable tokens, told apart by Code only while
  the stream is under construction. }
procedure TMatchTests.AddToken(const AName: Integer;
  const ARenameable: Boolean);
var
  Count: Integer;
begin
  Count := Length(FTokens);
  SetLength(FTokens, Count + 1);
  FTokens[Count].Previous := -1;
  FTokens[Count].Code := QWord(AName);
  if ARenameable then
    Inc(FTokens[Count].Code, 1000);
end;

procedure TMatchTests.RandomStream;
var
  DocumentStart, Earlier, Family, Minimum, Names, Offset, Period, RegionStart,
    Size, TokenIndex: Integer;
begin
  Reset;
  Names := 1 + Random(4);
  Size := 20 + Random(60);
  while Length(FTokens) < Size do
    if (Length(FTokens) > 4) and (Random(5) = 0) then
    begin
      { Repeat an earlier stretch, which may run into its own copy. }
      Period := 1 + Random(Length(FTokens));
      for Offset := 1 to 1 + Random(25) do
      begin
        SetLength(FTokens, Length(FTokens) + 1);
        FTokens[High(FTokens)] := FTokens[High(FTokens) - Period];
      end;
    end
    else
      AddToken(Random(Names), Random(3) > 0);
  RegionStart := 0;
  DocumentStart := 0;
  Minimum := 2 + Random(5);
  while RegionStart < Length(FTokens) do
  begin
    Size := 5 + Random(60);
    if RegionStart + Size > Length(FTokens) then
      Size := Length(FTokens) - RegionStart;
    Family := Ord(Random(4) = 0);
    if Random(2) = 0 then
    begin
      DocumentStart := RegionStart;
      if Random(3) = 0 then Minimum := 2 + Random(8);
    end;
    if Size >= Minimum then
      AddRegion(RegionStart, RegionStart + Size, Minimum, Family);
    for TokenIndex := RegionStart to RegionStart + Size - 1 do
      if FTokens[TokenIndex].Code >= 1000 then
        for Earlier := TokenIndex - 1 downto DocumentStart do
          if FTokens[Earlier].Code = FTokens[TokenIndex].Code then
          begin
            FTokens[TokenIndex].Previous := Earlier;
            Break;
          end;
    Inc(RegionStart, Size + Random(2));
  end;
  for TokenIndex := 0 to High(FTokens) do
    if FTokens[TokenIndex].Code >= 1000 then FTokens[TokenIndex].Code := 999;
end;

{ The definition, spelled out: at every length from the longest down, take
  the class of windows with the earliest first two free occurrences. }
function TMatchTests.ReferenceGroups: TLWPTMatchGroupArray;
var
  Occupied: array of Boolean;
  RegionOf: array of Integer;
  Best, Starts: TLWPTMatchStartArray;
  Count, Index, Other, Size, Start: Integer;

  function Distance(const APosition, AWindow: Integer): Integer;
  begin
    Result := 0;
    if FTokens[APosition].Previous >= AWindow then
      Result := APosition - FTokens[APosition].Previous;
  end;

  function Eligible(const APosition: Integer): Boolean;
  var
    Offset: Integer;
  begin
    if RegionOf[APosition] < 0 then Exit(False);
    if FRegions[RegionOf[APosition]].MinimumTokens > Size then Exit(False);
    if APosition + Size > FRegions[RegionOf[APosition]].EndToken then
      Exit(False);
    for Offset := 0 to Size - 1 do
      if Occupied[APosition + Offset] then Exit(False);
    Result := True;
  end;

  function Same(const ALeft, ARight: Integer): Boolean;
  var
    Offset: Integer;
  begin
    if FRegions[RegionOf[ALeft]].Family
      <> FRegions[RegionOf[ARight]].Family then Exit(False);
    for Offset := 0 to Size - 1 do
      if (FTokens[ALeft + Offset].Code <> FTokens[ARight + Offset].Code)
        or (Distance(ALeft + Offset, ALeft)
        <> Distance(ARight + Offset, ARight)) then Exit(False);
    Result := True;
  end;

begin
  Result := nil;
  SetLength(Occupied, Length(FTokens));
  SetLength(RegionOf, Length(FTokens));
  for Index := 0 to High(RegionOf) do
  begin
    Occupied[Index] := False;
    RegionOf[Index] := -1;
    for Other := 0 to High(FRegions) do
      if (Index >= FRegions[Other].StartToken)
        and (Index < FRegions[Other].EndToken) then RegionOf[Index] := Other;
  end;
  for Size := Length(FTokens) downto 1 do
    repeat
      Best := nil;
      for Start := 0 to High(FTokens) do
      begin
        if not Eligible(Start) then Continue;
        Starts := nil;
        for Other := 0 to High(FTokens) do
        begin
          Count := Length(Starts);
          if (Count > 0) and (Other < Starts[Count - 1] + Size) then Continue;
          if not Eligible(Other) or not Same(Start, Other) then Continue;
          SetLength(Starts, Count + 1);
          Starts[Count] := Other;
        end;
        if (Length(Starts) >= 2) and ((Best = nil) or (Starts[0] < Best[0])
          or ((Starts[0] = Best[0]) and (Starts[1] < Best[1]))) then
          Best := Copy(Starts);
      end;
      if Best = nil then Break;
      for Index := 0 to High(Best) do
        for Other := Best[Index] to Best[Index] + Size - 1 do
          Occupied[Other] := True;
      Count := Length(Result);
      SetLength(Result, Count + 1);
      Result[Count].TokenCount := Size;
      Result[Count].Starts := Best;
    until False;
end;

function TMatchTests.Selected: string;
begin
  Result := Describe(SelectMatchGroups(FTokens, FRegions));
end;

procedure TMatchTests.TestNoRegions;
begin
  Reset;
  Expect<string>(Selected).ToBe('');
  AddToken(1, False);
  Expect<string>(Selected).ToBe('');
end;

procedure TMatchTests.TestRenamedWindowsMatch;
begin
  Reset;
  { a + b a | c + d c | e + f f: the third repeats another name. }
  AddToken(0, True);
  AddToken(1, False);
  AddToken(0, True);
  AddToken(0, True);
  FTokens[3].Previous := 0;
  AddToken(0, True);
  AddToken(1, False);
  AddToken(0, True);
  AddToken(0, True);
  FTokens[7].Previous := 4;
  AddToken(0, True);
  AddToken(1, False);
  AddToken(0, True);
  AddToken(0, True);
  FTokens[11].Previous := 10;
  AddRegion(0, 4, 3, 0);
  AddRegion(4, 8, 3, 0);
  AddRegion(8, 12, 3, 0);
  Expect<string>(Selected).ToBe('4: 0 4;');
  FRegions[1].Family := 1;
  Expect<string>(Selected).ToBe('3: 0 8;');
end;

procedure TMatchTests.TestRandomStreamsMatchReference;
var
  Actual, Expected: string;
  GroupTotal, Round: Integer;
  Reference: TLWPTMatchGroupArray;
begin
  RandSeed := 605;
  GroupTotal := 0;
  for Round := 1 to 1000 do
  begin
    RandomStream;
    Reference := ReferenceGroups;
    Inc(GroupTotal, Length(Reference));
    Expected := IntToStr(Round) + ' ' + Describe(Reference);
    Actual := IntToStr(Round) + ' ' + Selected;
    if Actual <> Expected then Break;
  end;
  Expect<string>(Actual).ToBe(Expected);
  Expect<Boolean>(GroupTotal > 1000).ToBe(True);
end;

{ The long streams took hours with a cost that grows with the repetition,
  so finishing at all is the check. }
procedure TMatchTests.TestLongRunIsOnePair;
var
  TokenIndex: Integer;
begin
  Reset;
  SetLength(FTokens, 100000);
  for TokenIndex := 0 to High(FTokens) do
  begin
    FTokens[TokenIndex].Code := 1 + TokenIndex mod 2;
    FTokens[TokenIndex].Previous := -1;
    if (TokenIndex >= 2) and not Odd(TokenIndex) then
      FTokens[TokenIndex].Previous := TokenIndex - 2;
  end;
  AddRegion(0, Length(FTokens), 100, 0);
  Expect<string>(Selected).ToBe('50000: 0 50000;');
end;

procedure TMatchTests.TestLongTableOfRuns;
var
  Covered, GroupIndex, TokenIndex: Integer;
  Groups: TLWPTMatchGroupArray;
begin
  Reset;
  RandSeed := 605;
  SetLength(FTokens, 100000);
  for TokenIndex := 0 to High(FTokens) do
  begin
    FTokens[TokenIndex].Code := 1;
    if Random(400) = 0 then FTokens[TokenIndex].Code := 2 + Random(3);
    FTokens[TokenIndex].Previous := -1;
  end;
  AddRegion(0, Length(FTokens), 100, 0);
  Groups := SelectMatchGroups(FTokens, FRegions);
  Covered := 0;
  for GroupIndex := 0 to High(Groups) do
    Inc(Covered, Groups[GroupIndex].TokenCount
      * Length(Groups[GroupIndex].Starts));
  Expect<Boolean>(Length(Groups) > 30).ToBe(True);
  Expect<Boolean>(Covered > 75000).ToBe(True);
end;

{ In every unit the repeated 8 tokens are taken first, which leaves each
  "1 2 3 4" in a stretch of its own. The pair "a b 1 2" of each unit is then
  taken just before the group of "1 2 3 4", whose first occurrence it covers.
  Searching that group from the start each time costs the square of the unit
  count. }
procedure TMatchTests.LosingFirstStream(const ASize: Integer);
const
  { Tokens from 10 on are added to the unit's own names. }
  UNIT_TOKENS: array[0..27] of Integer = (10, 11, 12, 13, 14, 15, 16, 17,
    10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 1, 2, 20, 18, 19, 1, 2, 3, 4, 21);
var
  Token, UnitIndex, Value: Integer;
begin
  Reset;
  SetLength(FTokens, ASize * Length(UNIT_TOKENS));
  Token := 0;
  for UnitIndex := 0 to ASize - 1 do
    for Value in UNIT_TOKENS do
    begin
      FTokens[Token].Code := Value;
      if Value >= 10 then Inc(FTokens[Token].Code, UnitIndex * 20);
      FTokens[Token].Previous := -1;
      Inc(Token);
    end;
  AddRegion(0, Length(FTokens), 4, 0);
end;

{ Regions of two alternating minimums start with ever longer parts of one
  sequence, all shorter than either minimum. The last region's lower minimum
  makes the search look at those parts all the same. Keeping the windows
  that no length can serve costs every part a look at every region. }
procedure TMatchTests.MixedMinimumStream(const ASize: Integer);
var
  Offset, RegionIndex, Start: Integer;
begin
  Reset;
  SetLength(FTokens, ASize * 2 * ASize + 60);
  for Offset := 0 to High(FTokens) do
  begin
    FTokens[Offset].Code := 1000000 + Offset;
    FTokens[Offset].Previous := -1;
  end;
  for RegionIndex := 0 to ASize - 1 do
  begin
    Start := RegionIndex * 2 * ASize;
    for Offset := 0 to 24 + RegionIndex do
      FTokens[Start + Offset].Code := 1 + Offset;
    AddRegion(Start, Start + 2 * ASize, ASize + 30 + RegionIndex mod 2, 0);
  end;
  AddRegion(ASize * 2 * ASize, Length(FTokens), 25, 0);
end;

{ Milliseconds this process has run on a processor. Elapsed time also counts
  the wait for other programs, which a long run meets more than a short one. }
function ProcessorTime: QWord;
{$IFDEF UNIX}
const
  TICK_MS = 10; { Linux and macOS count hundredths of a second }
var
  Used: tms;
begin
  FpTimes(Used);
  Result := QWord(Used.tms_utime + Used.tms_stime) * TICK_MS;
end;
{$ENDIF}
{$IFDEF WINDOWS}
const
  FILETIME_UNITS_PER_MS = 10000;
var
  Created, Exited, KernelTime, UserTime: TFileTime;
begin
  if not GetProcessTimes(GetCurrentProcess, Created, Exited, KernelTime,
    UserTime) then
    RaiseLastOSError;
  Result := (QWord(KernelTime) + QWord(UserTime)) div FILETIME_UNITS_PER_MS;
end;
{$ENDIF}

{ The shorter of two runs, so that one stall does not count. }
function TMatchTests.SelectionTime: QWord;
var
  Started, Used: QWord;
  Round: Integer;
begin
  Result := High(QWord);
  for Round := 1 to 2 do
  begin
    Started := ProcessorTime;
    SelectMatchGroups(FTokens, FRegions);
    Used := ProcessorTime - Started;
    if Used < Result then Result := Used;
  end;
end;

{ Sixteen times the tokens may take forty times as long. A cost of n * sqrt n
  takes 64 times and one of n * n takes 256 times. }
procedure TMatchTests.TestTimeFollowsTheTokenCount;
const
  GROWTH_LIMIT = 40;
  CLOCK_STEP_MS = 16; { the clock ticks this coarsely on Windows }
var
  Small: QWord;
begin
  LosingFirstStream(1250);
  Small := SelectionTime;
  LosingFirstStream(20000);
  Expect<Boolean>(SelectionTime
    < GROWTH_LIMIT * (Small + CLOCK_STEP_MS)).ToBe(True);
  MixedMinimumStream(200);
  Small := SelectionTime;
  MixedMinimumStream(800);
  Expect<Boolean>(SelectionTime
    < GROWTH_LIMIT * (Small + CLOCK_STEP_MS)).ToBe(True);
end;

procedure TMatchTests.TestGroupThatKeepsLosingItsFirst;
const
  UNIT_COUNT = 1000;
var
  Groups: TLWPTMatchGroupArray;
begin
  LosingFirstStream(UNIT_COUNT);
  Groups := SelectMatchGroups(FTokens, FRegions);
  Expect<Integer>(Length(Groups)).ToBe(UNIT_COUNT * 2);
  Expect<Integer>(Groups[UNIT_COUNT - 1].TokenCount).ToBe(8);
  Expect<Integer>(Groups[UNIT_COUNT].TokenCount).ToBe(4);
end;

procedure TMatchTests.SetupTests;
begin
  Test('selects nothing without regions', TestNoRegions);
  Test('matches renamed windows of one family only', TestRenamedWindowsMatch);
  Test('selects the same groups as the written-out definition',
    TestRandomStreamsMatchReference);
  Test('a table of one repeated value finishes as one pair',
    TestLongRunIsOnePair);
  Test('a table of many runs finishes', TestLongTableOfRuns);
  Test('a group can keep losing its first occurrence',
    TestGroupThatKeepsLosingItsFirst);
  Test('the time follows the token count', TestTimeFollowsTheTokenCount);
end;

begin
  TestRunnerProgram.AddSuite(TMatchTests.Create(
    PROJECT_NAME + '.Duplication.Matches'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

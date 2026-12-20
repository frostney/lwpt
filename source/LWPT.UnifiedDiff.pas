{ Text-only unified diffs. This unit has no filesystem access. A hunk uses
  its complete context, with no fuzzy matches or dropped lines. }
unit LWPT.UnifiedDiff;

{$I Shared.inc}
{$J-}
{$modeswitch nestedcomments+}

interface

uses
  Classes,

  LWPT.Core;

const
  PATCH_MAX_BYTES = 16 * 1024 * 1024;
  PATCH_MAX_LINES = 250000;

type
  TLWPTPatchReader = class
  private
    FLines: TStringList;
    FIndex, FHunk, FComparisons: Integer;
    FName: string;
    FReverse, FAddition, FDeletion: Boolean;
    procedure InvalidPatch(const AReason: string);
    function ReadPath(const APrefix: string): string;
    procedure ReadRange(const ALine: string; var APos: Integer;
      out AStart, ACount: Integer);
    procedure ReadHunk(AOld, ANew: TStrings; out AOldStart, ANewStart: Integer);
    function FindHunk(AInput, AOld: TStrings; AOffset, AFirst: Integer): Integer;
  public
    constructor Create(const AText: string; AReverse: Boolean = False);
    destructor Destroy; override;
    function NextFile: Boolean;
    function Apply(const AText: string): string;
    property Name: string read FName;
    property Addition: Boolean read FAddition;
    property Deletion: Boolean read FDeletion;
  end;

procedure AppendUnifiedDiff(AOutput: TStringList; const APath, AOld, ANew: string;
  AWasPresent, AIsPresent: Boolean);

implementation

uses
  Math,
  SysUtils;

const
  NoNewline = '\ No newline at end of file';
  ContextLines = 3;
  { Bound the search for the next unchanged run. A longer replacement
    stays a single deletion and insertion, even for unrelated inputs. }
  ResyncDistance = 128;

procedure SplitText(const AText: string; ALines: TStrings);
var
  I, First: Integer;
begin
  if (Length(AText) > PATCH_MAX_BYTES) or (Pos(#0, AText) > 0)
     or (Pos(#13, AText) > 0) then
    raise EManifestError.Create('patch requires text with LF or CRLF lines up to 16 MiB');
  First := 1;
  for I := 1 to Length(AText) do
    if AText[I] = #10 then
    begin
      if ALines.Count >= PATCH_MAX_LINES then
        raise EManifestError.Create('patch text exceeds 250000 lines');
      ALines.Add(Copy(AText, First, I - First + 1));
      First := I + 1;
    end;
  if First <= Length(AText) then
  begin
    if ALines.Count >= PATCH_MAX_LINES then
      raise EManifestError.Create('patch text exceeds 250000 lines');
    ALines.Add(Copy(AText, First, MaxInt));
  end;
end;

{ Locate an unchanged pair in bounded edit-distance order. }
procedure NextAnchor(AOld, ANew: TStrings; var ALeft, ARight: Integer;
  ALeftEnd, ARightEnd: Integer);
var
  Distance, Delta, L, R: Integer;
begin
  for Distance := 1 to ResyncDistance do
    for Delta := Max(0, Distance - (ARightEnd - ARight)) to
      Min(Distance, ALeftEnd - ALeft) do
    begin
      L := ALeft + Delta;
      R := ARight + Distance - Delta;
      if (L + 1 >= ALeftEnd) or (R + 1 >= ARightEnd) then Continue;
      if (AOld[L] = ANew[R]) and (AOld[L + 1] = ANew[R + 1]) then
      begin
        ALeft := L;
        ARight := R;
        Exit;
      end;
    end;
  ALeft := ALeftEnd;
  ARight := ARightEnd;
end;

procedure EditLines(AOld, ANew, AEdits: TStrings);
var
  L, R, NextL, NextR, LeftEnd, RightEnd: Integer;
begin
  L := 0;
  R := 0;
  LeftEnd := AOld.Count;
  RightEnd := ANew.Count;
  while (LeftEnd > 0) and (RightEnd > 0)
      and (AOld[LeftEnd - 1] = ANew[RightEnd - 1]) do
  begin
    Dec(LeftEnd);
    Dec(RightEnd);
  end;
  while (L < LeftEnd) or (R < RightEnd) do
  begin
    if (L < LeftEnd) and (R < RightEnd) and (AOld[L] = ANew[R]) then
    begin
      AEdits.Add(' ' + AOld[L]);
      Inc(L);
      Inc(R);
      Continue;
    end;
    NextL := L;
    NextR := R;
    NextAnchor(AOld, ANew, NextL, NextR, LeftEnd, RightEnd);
    while L < NextL do
    begin
      AEdits.Add('-' + AOld[L]);
      Inc(L);
    end;
    while R < NextR do
    begin
      AEdits.Add('+' + ANew[R]);
      Inc(R);
    end;
  end;
  while L < AOld.Count do
  begin
    AEdits.Add(' ' + AOld[L]);
    Inc(L);
  end;
end;

function RangeText(AIndex, ACount: Integer): string;
begin
  if ACount <> 0 then Inc(AIndex);
  Result := IntToStr(AIndex) + ',' + IntToStr(ACount);
end;

procedure EmitHunks(AEdits, AOutput: TStrings);
var
  I, J, First, Stop, Changed, L, R, LeftCount, RightCount: Integer;
  Line: string;
begin
  I := 0;
  L := 0;
  R := 0;
  while I < AEdits.Count do
  begin
    First := I;
    while (I < AEdits.Count) and (AEdits[I][1] = ' ') do Inc(I);
    if I = AEdits.Count then Break;
    J := Max(First, I - ContextLines);
    Inc(L, J - First);
    Inc(R, J - First);
    First := J;
    Changed := I;
    while (I < AEdits.Count) and (I <= Changed + 2 * ContextLines + 1) do
    begin
      if AEdits[I][1] <> ' ' then Changed := I;
      Inc(I);
    end;
    Stop := Min(AEdits.Count, Changed + ContextLines + 1);
    LeftCount := 0;
    RightCount := 0;
    for I := First to Stop - 1 do
    begin
      if AEdits[I][1] <> '+' then Inc(LeftCount);
      if AEdits[I][1] <> '-' then Inc(RightCount);
    end;
    AOutput.Add('@@ -' + RangeText(L, LeftCount) + ' +'
      + RangeText(R, RightCount) + ' @@');
    for I := First to Stop - 1 do
    begin
      Line := AEdits[I];
      if Line[Length(Line)] = #10 then
        AOutput.Add(Copy(Line, 1, Length(Line) - 1))
      else
      begin
        AOutput.Add(Line);
        AOutput.Add(NoNewline);
      end;
    end;
    Inc(L, LeftCount);
    Inc(R, RightCount);
    I := Stop;
  end;
end;

procedure AppendUnifiedDiff(AOutput: TStringList; const APath, AOld, ANew: string;
  AWasPresent, AIsPresent: Boolean);
var
  OldLines, NewLines, Edits: TStringList;
begin
  if AOld = ANew then
  begin
    if AWasPresent <> AIsPresent then
      raise EManifestError.Create('cannot add or delete an empty file in a text patch: ' + APath);
    Exit;
  end;
  OldLines := TStringList.Create;
  NewLines := TStringList.Create;
  Edits := TStringList.Create;
  try
    SplitText(AOld, OldLines);
    SplitText(ANew, NewLines);
    EditLines(OldLines, NewLines, Edits);
    if AWasPresent then AOutput.Add('--- a/' + APath)
    else AOutput.Add('--- /dev/null');
    if AIsPresent then AOutput.Add('+++ b/' + APath)
    else AOutput.Add('+++ /dev/null');
    EmitHunks(Edits, AOutput);
  finally
    Edits.Free;
    NewLines.Free;
    OldLines.Free;
  end;
end;

constructor TLWPTPatchReader.Create(const AText: string; AReverse: Boolean);
var
  I: Integer;
begin
  inherited Create;
  FReverse := AReverse;
  FLines := TStringList.Create;
  SplitText(AText, FLines);
  if FLines.Count = 0 then InvalidPatch('empty patch');
  for I := 0 to FLines.Count - 1 do
    if FLines[I][Length(FLines[I])] = #10 then
      FLines[I] := Copy(FLines[I], 1, Length(FLines[I]) - 1)
    else InvalidPatch('unterminated patch line');
end;

destructor TLWPTPatchReader.Destroy;
begin
  FLines.Free;
  inherited Destroy;
end;

procedure TLWPTPatchReader.InvalidPatch(const AReason: string);
begin
  raise EManifestError.CreateFmt('patch "%s" hunk %d near line %d: %s',
    [FName, Max(1, FHunk), FIndex + 1, AReason]);
end;

function TLWPTPatchReader.ReadPath(const APrefix: string): string;
begin
  if FIndex >= FLines.Count then InvalidPatch('missing file header');
  Result := FLines[FIndex];
  Inc(FIndex);
  if Result = Copy(APrefix, 1, 4) + '/dev/null' then Exit('');
  if (Copy(Result, 1, Length(APrefix)) <> APrefix)
     or (Length(Result) <= Length(APrefix)) then InvalidPatch('invalid file header');
  Delete(Result, 1, Length(APrefix));
end;

function TLWPTPatchReader.NextFile: Boolean;
var
  Left, Right: string;
begin
  Result := FIndex < FLines.Count;
  if not Result then Exit;
  FName := '';
  FHunk := 0;
  Left := ReadPath('--- a/');
  Right := ReadPath('+++ b/');
  if ((Left = '') and (Right = ''))
     or ((Left <> '') and (Right <> '') and (Left <> Right)) then
    InvalidPatch('expected one file path, without renaming');
  if Left = '' then FName := Right else FName := Left;
  FAddition := Left = '';
  FDeletion := Right = '';
  if FReverse then
  begin
    FAddition := Right = '';
    FDeletion := Left = '';
  end;
end;

procedure TLWPTPatchReader.ReadRange(const ALine: string; var APos: Integer;
  out AStart, ACount: Integer);

  function Number: Integer;
  var
    First: Integer;
  begin
    First := APos;
    while (APos <= Length(ALine)) and (ALine[APos] in ['0'..'9']) do Inc(APos);
    if not TryStrToInt(Copy(ALine, First, APos - First), Result)
       or (Result < 0) or (Result > PATCH_MAX_LINES) then
      InvalidPatch('invalid line number or count');
  end;

begin
  AStart := Number;
  ACount := 1;
  if (APos <= Length(ALine)) and (ALine[APos] = ',') then
  begin
    Inc(APos);
    ACount := Number;
  end;
  if ACount > 0 then
  begin
    if AStart = 0 then InvalidPatch('nonempty range starts at zero');
    Dec(AStart);
  end;
end;

procedure TLWPTPatchReader.ReadHunk(AOld, ANew: TStrings;
  out AOldStart, ANewStart: Integer);
var
  Header, Line: string;
  Kind: Char;
  P, OldCount, NewCount: Integer;
  Changed: Boolean;
begin
  Inc(FHunk);
  AOld.Clear;
  ANew.Clear;
  Header := FLines[FIndex];
  if Copy(Header, 1, 4) <> '@@ -' then InvalidPatch('expected a hunk header');
  P := 5;
  ReadRange(Header, P, AOldStart, OldCount);
  if Copy(Header, P, 2) <> ' +' then InvalidPatch('expected a new line range');
  Inc(P, 2);
  ReadRange(Header, P, ANewStart, NewCount);
  if Copy(Header, P, MaxInt) <> ' @@' then InvalidPatch('invalid hunk header');
  Inc(FIndex);
  Changed := False;
  while (AOld.Count < OldCount) or (ANew.Count < NewCount) do
  begin
    if (FIndex >= FLines.Count) or (FLines[FIndex] = '') then
      InvalidPatch('incomplete hunk');
    Line := FLines[FIndex];
    Kind := Line[1];
    if not (Kind in [' ', '+', '-']) then InvalidPatch('invalid hunk line');
    if Kind <> ' ' then Changed := True;
    Delete(Line, 1, 1);
    Inc(FIndex);
    if (FIndex < FLines.Count) and (FLines[FIndex] = NoNewline) then
    begin
      if Line = '' then InvalidPatch('missing line before newline marker');
      Inc(FIndex);
    end
    else Line := Line + #10;
    if Kind <> '+' then AOld.Add(Line);
    if Kind <> '-' then ANew.Add(Line);
  end;
  if not Changed or (AOld.Count <> OldCount) or (ANew.Count <> NewCount) then
    InvalidPatch('inconsistent hunk counts');
end;

function TLWPTPatchReader.FindHunk(AInput, AOld: TStrings;
  AOffset, AFirst: Integer): Integer;
var
  I: Integer;

  function Matches(ACandidate: Integer): Boolean;
  var
    K: Integer;
  begin
    if (ACandidate < AFirst) or (ACandidate > AInput.Count - AOld.Count) then Exit(False);
    for K := 0 to AOld.Count - 1 do
    begin
      Inc(FComparisons);
      if FComparisons > 4000000 then InvalidPatch('too many possible hunk locations');
      if AOld[K] <> AInput[ACandidate + K] then Exit(False);
    end;
    Result := True;
  end;

begin
  if AOld.Count = 0 then
  begin
    if (AInput.Count <> 0) or (AOffset <> 0) then
      InvalidPatch('insertion needs context in a nonempty file');
    Exit(0);
  end;
  if Matches(AOffset) then Exit(AOffset);
  Result := -1;
  for I := AFirst to AInput.Count - AOld.Count do
    if Matches(I) then
    begin
      if Result >= 0 then InvalidPatch('ambiguous context after the source changed');
      Result := I;
    end;
  if Result < 0 then InvalidPatch('context does not match the installed source');
end;

function TLWPTPatchReader.Apply(const AText: string): string;
var
  Input, Output, OldLines, NewLines, Temp: TStringList;
  OldStart, NewStart, At, Cursor, Shift, Delta, EndOfLast, I, Size: Integer;

  procedure Transfer(ALines: TStrings; AFirst, ALimit: Integer);
  var
    J: Integer;
  begin
    for J := AFirst to ALimit - 1 do
    begin
      if (Output.Count > 0) and (Output[Output.Count - 1][Length(Output[Output.Count - 1])] <> #10) then
        InvalidPatch('newline marker before the last line');
      Inc(Size, Length(ALines[J]));
      if (Size > PATCH_MAX_BYTES) or (Output.Count >= PATCH_MAX_LINES) then
        InvalidPatch('patched file too large');
      Output.Add(ALines[J]);
    end;
  end;

begin
  Input := TStringList.Create;
  Output := TStringList.Create;
  OldLines := TStringList.Create;
  NewLines := TStringList.Create;
  try
    SplitText(AText, Input);
    Cursor := 0;
    EndOfLast := 0;
    Shift := 0;
    Delta := 0;
    Size := 0;
    while (FIndex < FLines.Count) and (Copy(FLines[FIndex], 1, 2) = '@@') do
    begin
      ReadHunk(OldLines, NewLines, OldStart, NewStart);
      if FReverse then
      begin
        Temp := OldLines;
        OldLines := NewLines;
        NewLines := Temp;
        I := OldStart;
        OldStart := NewStart;
        NewStart := I;
      end;
      if (OldStart < EndOfLast) or (NewStart <> OldStart + Delta) then
        InvalidPatch('overlapping or inconsistent hunk ranges');
      At := FindHunk(Input, OldLines, OldStart + Shift, Cursor);
      Shift := At - OldStart;
      EndOfLast := OldStart + OldLines.Count;
      Inc(Delta, NewLines.Count - OldLines.Count);
      Transfer(Input, Cursor, At);
      Transfer(NewLines, 0, NewLines.Count);
      Cursor := At + OldLines.Count;
    end;
    if FHunk = 0 then InvalidPatch('missing hunk');
    Transfer(Input, Cursor, Input.Count);
    if FDeletion and (Size <> 0) then InvalidPatch('deletion leaves unmatched lines');
    SetLength(Result, Size);
    Cursor := 1;
    for I := 0 to Output.Count - 1 do
    begin
      Move(Output[I][1], Result[Cursor], Length(Output[I]));
      Inc(Cursor, Length(Output[I]));
    end;
  finally
    NewLines.Free;
    OldLines.Free;
    Output.Free;
    Input.Free;
  end;
end;

end.

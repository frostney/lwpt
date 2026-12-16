{ LWPT.History — the last N touches of each file, newest first. Git still
  decides which path to follow through a rename, copy or merge. }
unit LWPT.History;

{$I Shared.inc}
{$J-}

interface

uses
  Generics.Collections,

  LWPT.Core;

type
  TLWPTGitHistory = class
  private type
    TLWPTFileHistory = record
      Touches: Integer;
      Changed: Int64;
      Follow: Boolean;
    end;
  private
    FFiles: array of TLWPTFileHistory;
    FIndex: TDictionary<string, Integer>;
    FRemaining, FWindow: Integer;
    FCurrent, FNext: string;
    FAdditions: LWPT.Core.TStringArray;
    FFailed: Boolean;
    procedure Follow(const APath: string);
    function Header(const AValue: string): Boolean;
    function Addition(const AStatus, APath: string): Boolean;
    function Row(const AValue, AExpected: string): Boolean;
    function CheckCopies(const ARoot: string; const ADeadline: QWord): Boolean;
  public
    constructor Create(const APaths: LWPT.Core.TStringArray; const AHead: string;
      const AWindow: Integer);
    destructor Destroy; override;
    function AcceptPage(const AData: string): Boolean;
    function AcceptCopies(const AData: string): Boolean;
    function ChangedLines(const AIndex: Integer; out ALines: Int64): Boolean;
    property Next: string read FNext;
    property Remaining: Integer read FRemaining;
  end;

{ A nil return leaves every path to git log --follow. Caller owns the result. }
function ReadGitHistory(const ARoot: string; const APaths: LWPT.Core.TStringArray;
  const AWindow: Integer; out AHead: string): TLWPTGitHistory;

implementation

uses
  StrUtils,
  SysUtils,

  LWPT.LocalGit;

function LiteralPath(const APath: string): Boolean;
var
  C: Char;
begin
  Result := False;
  if (APath = '') or (APath[1] = ':') then Exit;
  for C in APath do
    { Native filenames and raw Git path bytes can differ by code page
      or Unicode normalization. Leave those names to Git. }
    if (Ord(C) > 127) or (C in ['*', '?', '[', '\']) then Exit;
  Result := True;
end;

constructor TLWPTGitHistory.Create(const APaths: LWPT.Core.TStringArray;
  const AHead: string; const AWindow: Integer);
var
  Index: Integer;
begin
  inherited Create;
  FNext := AHead;
  FWindow := AWindow;
  FIndex := TDictionary<string, Integer>.Create;
  SetLength(FFiles, Length(APaths));
  for Index := 0 to High(APaths) do
    if not LiteralPath(APaths[Index]) or FIndex.ContainsKey(APaths[Index]) then
      FFiles[Index].Follow := True
    else
    begin
      FIndex.Add(APaths[Index], Index);
      Inc(FRemaining);
    end;
end;

destructor TLWPTGitHistory.Destroy;
begin
  FIndex.Free;
  inherited Destroy;
end;

procedure TLWPTGitHistory.Follow(const APath: string);
var
  Index: Integer;
begin
  if not FIndex.TryGetValue(APath, Index) then Exit;
  if FFiles[Index].Follow then Exit;
  FFiles[Index].Follow := True;
  if FFiles[Index].Touches < FWindow then Dec(FRemaining);
end;

function TLWPTGitHistory.Header(const AValue: string): Boolean;
var
  Separator: Integer;
  Parent: string;
begin
  Result := False;
  Separator := Pos(' ', AValue);
  if (Separator = 0) or (FNext = '')
    or (Copy(AValue, 2, Separator - 2) <> FNext) then Exit;
  Parent := Copy(AValue, Separator + 1, MaxInt);
  { %P contains more than one ID at a merge. Per-path simplification
    there depends on which parent has the same tree as the result. }
  if (Parent <> '') and (not GitObjectID(Parent) or (Length(Parent) <> Length(FNext))) then Exit;
  FCurrent := FNext;
  FNext := Parent;
  Result := True;
end;

{ Without rename detection, every possible copy or rename destination
  first appears as an addition. Only ask Git to find copies in those
  commits, and only for files whose window includes the addition. }
function TLWPTGitHistory.Addition(const AStatus, APath: string): Boolean;
const
  { :oldmode newmode oldid newid status }
  ModeWidth = 6;
  OldMode = 2;
  NewMode = OldMode + ModeWidth + 1;
  OldID = NewMode + ModeWidth + 1;
var
  Index, Count, Width, NewID, Status: Integer;
begin
  Result := False;
  Width := Length(FCurrent);
  NewID := OldID + Width + 1;
  Status := NewID + Width + 1;
  if (Length(AStatus) <> Status)
    or (AStatus[NewMode - 1] <> ' ') or (AStatus[OldID - 1] <> ' ')
    or (AStatus[NewID - 1] <> ' ') or (AStatus[Status - 1] <> ' ')
    or not GitObjectID(Copy(AStatus, OldID, Width))
    or not GitObjectID(Copy(AStatus, NewID, Width)) then Exit;
  for Index := OldMode to OldID - 2 do
    if (Index <> NewMode - 1) and not (AStatus[Index] in ['0'..'7']) then Exit;
  case AStatus[Status] of
    'A':
      if (FNext <> '') and FIndex.TryGetValue(APath, Index)
        and not FFiles[Index].Follow and (FFiles[Index].Touches < FWindow) then
      begin
        Count := Length(FAdditions);
        if (Count = 0) or (FAdditions[Count - 1] <> FCurrent) then
        begin
          SetLength(FAdditions, Count + 1);
          FAdditions[Count] := FCurrent;
        end;
      end;
    'D', 'T': Follow(APath);
    'M':;
    else Exit;
  end;
  Result := True;
end;

function ParseCount(const AValue: string; out ACount: Int64): Boolean;
var
  C: Char;
begin
  Result := False;
  if AValue = '' then Exit;
  for C in AValue do if not (C in ['0'..'9']) then Exit;
  Result := TryStrToInt64(AValue, ACount) and (ACount >= 0);
end;

function TLWPTGitHistory.Row(const AValue, AExpected: string): Boolean;
var
  First, Second, Index, Separator: Integer;
  Added, Deleted, Changed: Int64;
  Left, Right, Path: string;
begin
  Result := False;
  First := Pos(#9, AValue);
  if First = 0 then Exit;
  Second := PosEx(#9, AValue, First + 1);
  if Second = 0 then Exit;
  Left := Copy(AValue, 1, First - 1);
  Right := Copy(AValue, First + 1, Second - First - 1);
  Changed := 0;
  if (Left <> '-') or (Right <> '-') then
  begin
    if not ParseCount(Left, Added) or not ParseCount(Right, Deleted)
      or (Added > High(Int64) - Deleted) then Exit;
    Changed := Added + Deleted;
  end;
  Path := Copy(AValue, Second + 1, MaxInt);
  if Path <> AExpected then Exit;
  { A present file may once have been a directory. A pathspec for it
    can select the old descendants too. Let --follow decide the window. }
  for Separator := 1 to Length(Path) do
    if Path[Separator] = '/' then Follow(Copy(Path, 1, Separator - 1));
  if not FIndex.TryGetValue(Path, Index) then Exit(True);
  if FFiles[Index].Follow or (FFiles[Index].Touches >= FWindow) then Exit(True);
  if FFiles[Index].Changed > High(Int64) - Changed then Exit;
  Inc(FFiles[Index].Changed, Changed);
  { Binary and mode-only changes use one of this path's slots too. }
  Inc(FFiles[Index].Touches);
  if FFiles[Index].Touches = FWindow then Dec(FRemaining);
  Result := True;
end;

function TakeField(const AData: string; var AOffset: Integer; out AValue: string): Boolean;
var
  Last: Integer;
begin
  Last := PosEx(#0, AData, AOffset);
  Result := Last > AOffset;
  if not Result then Exit;
  AValue := Copy(AData, AOffset, Last - AOffset);
  AOffset := Last + 1;
end;

function TLWPTGitHistory.AcceptPage(const AData: string): Boolean;
var
  Offset, Count, ReadCount: Integer;
  Paths: LWPT.Core.TStringArray;
  Value, Path: string;
  SawHeader: Boolean;
begin
  Result := False;
  if FFailed or (Length(FAdditions) > 0) then Exit;
  FFailed := True;
  Offset := 1;
  SawHeader := False;
  Count := 0;
  ReadCount := 0;
  Paths := nil;
  while Offset <= Length(AData) do
  begin
    if not TakeField(AData, Offset, Value) then Exit;
    if Value[1] = '@' then
    begin
      if (ReadCount <> Count) or not Header(Value) then Exit;
      Count := 0;
      ReadCount := 0;
      SawHeader := True;
      Continue;
    end;
    if not SawHeader then Exit;
    if Value[1] = #10 then Delete(Value, 1, 1);
    if Value = '' then Exit;
    if Value[1] = ':' then
    begin
      if (ReadCount <> 0) or not TakeField(AData, Offset, Path)
        or not Addition(Value, Path) then Exit;
      if Count = Length(Paths) then SetLength(Paths, Count * 2 + 16);
      Paths[Count] := Path;
      Inc(Count);
    end
    else
    begin
      if (ReadCount >= Count) or not Row(Value, Paths[ReadCount]) then Exit;
      Inc(ReadCount);
    end;
  end;
  FFailed := not SawHeader or (ReadCount <> Count);
  Result := not FFailed;
end;

function TLWPTGitHistory.AcceptCopies(const AData: string): Boolean;
const
  ScoreDigits = 3;
  FullSimilarity = 100;
var
  Offset: Integer;
  Status, Previous, Current: string;
  Score: Int64;
begin
  Result := False;
  if FFailed then Exit;
  FFailed := True;
  Offset := 1;
  while Offset <= Length(AData) do
  begin
    if not TakeField(AData, Offset, Status) or (Length(Status) <> 1 + ScoreDigits)
      or not (Status[1] in ['C', 'R']) or not ParseCount(Copy(Status, 2, ScoreDigits), Score)
      or (Score > FullSimilarity)
      or not TakeField(AData, Offset, Previous) or not TakeField(AData, Offset, Current) then Exit;
    Follow(Current);
  end;
  FAdditions := nil;
  FFailed := False;
  Result := True;
end;

function TLWPTGitHistory.CheckCopies(const ARoot: string; const ADeadline: QWord): Boolean;
var
  Arguments: LWPT.Core.TStringArray;
  Output: string;
  Count, Index: Integer;
begin
  if Length(FAdditions) = 0 then Exit(True);
  { --follow can choose a source that did not itself change. }
  Arguments := LWPT.Core.TStringArray.Create('-C', ARoot,
    'log', '--no-color', '--no-show-signature', '--no-notes', '--format=',
    '--name-status', '-z', '--no-walk=unsorted', '--find-copies-harder',
    '--find-copies', '--diff-filter=CR');
  Count := Length(Arguments);
  SetLength(Arguments, Count + Length(FAdditions) + 1);
  for Index := 0 to High(FAdditions) do Arguments[Count + Index] := FAdditions[Index];
  Arguments[High(Arguments)] := '--';
  Result := LocalGit(Arguments, Output, ADeadline) and AcceptCopies(Output);
end;

function TLWPTGitHistory.ChangedLines(const AIndex: Integer; out ALines: Int64): Boolean;
begin
  Result := not FFailed and (Length(FAdditions) = 0) and not FFiles[AIndex].Follow
    and ((FNext = '') or (FFiles[AIndex].Touches = FWindow));
  if Result then ALines := FFiles[AIndex].Changed;
end;

function ReadGitHistory(const ARoot: string; const APaths: LWPT.Core.TStringArray;
  const AWindow: Integer; out AHead: string): TLWPTGitHistory;
const
  PageSize = 64;
  MaximumPages = 32;
  MinimumFiles = 12;
  MaximumMilliseconds = 4000;
  MaximumPathBytes = 12000;
  PathOverhead = 4;
var
  Page, Index, ArgumentBytes, RevisionIndex, Count: Integer;
  Arguments: LWPT.Core.TStringArray;
  Output: string;
  Deadline: QWord;
  History: TLWPTGitHistory;
begin
  Result := nil;
  AHead := 'HEAD';
  { Git rejects glob and icase pathspec magic for --follow. A paged
    query can still succeed, changing both the JSON mode and gate. }
  if (Length(APaths) < MinimumFiles)
    or (GetEnvironmentVariable('GIT_GLOB_PATHSPECS') <> '')
    or (GetEnvironmentVariable('GIT_ICASE_PATHSPECS') <> '') then Exit;
  if not GitRevision(ARoot, 'HEAD', AHead) then
  begin
    AHead := 'HEAD';
    Exit;
  end;
  { Restrict expensive numstat work to files in scope. Keep every
    parent in the walk, including commits with no relevant changes.
    For a large path list avoid platform command-line limits by
    reading the unfiltered page instead. }
  Arguments := LWPT.Core.TStringArray.Create('-C', ARoot, 'log', '--no-color',
    '--no-show-signature', '--no-notes', '--format=@%H %P', '--raw',
    '--no-abbrev', '--numstat', '-z', '--no-renames', '--full-history',
    '--sparse', '-n', IntToStr(PageSize), AHead, '--');
  RevisionIndex := High(Arguments) - 1;
  History := TLWPTGitHistory.Create(APaths, AHead, AWindow);
  try
    if History.Remaining = 0 then Exit;
    ArgumentBytes := Length(ARoot);
    Count := Length(Arguments);
    SetLength(Arguments, Count + History.Remaining);
    for Index := 0 to High(APaths) do
    begin
      if History.FFiles[Index].Follow then Continue;
      Inc(ArgumentBytes, Length(APaths[Index]) + PathOverhead);
      if ArgumentBytes > MaximumPathBytes then
      begin
        Count := RevisionIndex + 2;
        Break;
      end;
      Arguments[Count] := APaths[Index];
      Inc(Count);
    end;
    SetLength(Arguments, Count);
    Deadline := GetTickCount64 + MaximumMilliseconds;
    for Page := 1 to MaximumPages do
    begin
      if (History.Next = '') or (History.Remaining = 0)
        or (GetTickCount64 >= Deadline) then Break;
      Arguments[RevisionIndex] := History.Next;
      if not LocalGit(Arguments, Output, Deadline)
        or not History.AcceptPage(Output) or not History.CheckCopies(ARoot, Deadline) then Exit;
    end;
    Result := History;
    History := nil;
  finally
    History.Free;
  end;
end;

end.

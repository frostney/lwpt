{ LWPT.Duplication.Matches — repeated token windows and their group selection.

  Two windows match when their tokens have the same kinds, their fixed tokens
  are equal, and their renameable tokens repeat at the same distances. The
  selection is greedy: the longest group comes first, ties go to the earliest
  first two occurrences, and a token belongs to at most one occurrence.

  Generated data tables are one long repetition, so the search neither compares
  two windows token by token nor visits every occurrence of every length:

  1. Window hashes put all windows into a tree. Every node holds the windows
     that share exactly its first Depth tokens. A doubling and then halving
     search over the window length finds the depths.
  2. Nodes are visited by falling length. Their windows are sets ordered by
     position that merge into the parent's set, and a node only looks at the
     first window of each free stretch and at the stretch's middle.
  3. The selected groups are compared token by token. Two different windows
     with one hash in a group restart the search with another hash base. }
unit LWPT.Duplication.Matches;

{$I Shared.inc}
{$J-}

interface

type
  TLWPTMatchToken = record
    Code: QWord;       { equal for tokens that match; below 2^40 }
    Previous: Integer; { previous token of the same name, or -1 }
  end;
  TLWPTMatchTokenArray = array of TLWPTMatchToken;

  { Regions are ordered by StartToken and do not overlap, and MinimumTokens
    is at least 1. A match stays inside its region, and only regions of one
    Family match each other. }
  TLWPTMatchRegion = record
    StartToken: Integer;
    EndToken: Integer; { exclusive }
    MinimumTokens: Integer;
    Family: Integer;
  end;
  TLWPTMatchRegionArray = array of TLWPTMatchRegion;

  TLWPTMatchStartArray = array of Integer;
  TLWPTMatchGroup = record
    TokenCount: Integer;
    Starts: TLWPTMatchStartArray;
  end;
  TLWPTMatchGroupArray = array of TLWPTMatchGroup;

function SelectMatchGroups(const ATokens: TLWPTMatchTokenArray;
  const ARegions: TLWPTMatchRegionArray): TLWPTMatchGroupArray;

implementation

const
  HASH_MODULUS = (QWord(1) shl 61) - 1;
  FIRST_HASH_BASE = QWord(1099511628211);
  HASH_BASE_STEP = 2;
  EMPTY_SET = Low(Integer);
  NO_POSITION = -1;

type
  TIntegerArray = array of Integer;
  TQWordArray = array of QWord;

  { Windows that agree on Low tokens. High is the shortest length on which
    any two of them are known to differ, or 0 while that is unknown. }
  TWindowGroup = record
    FirstEntry: Integer;
    EntryCount: Integer;
    Low: Integer;
    High: Integer;
    Node: Integer;
  end;
  TWindowGroupArray = array of TWindowGroup;

  { A set of positions: EMPTY_SET, a single position P as -P - 1, or the
    index of a branch that splits positions by one bit. }
  TPositionBranch = record
    Prefix: Integer;
    Half: Integer;
    Left: Integer;
    Right: Integer;
  end;

  TPositionSets = class
  private
    FBranches: array of TPositionBranch;
    FCount: Integer;
    FFree: Integer;
    function Join(const ALeft, ARight: Integer): Integer;
    function Lowest(const ASet: Integer): Integer; inline;
  public
    constructor Create(const ACapacity: Integer);
    function AtOrAfter(ASet: Integer; const APosition: Integer): Integer;
    function AtOrBefore(ASet: Integer;
  const APosition: Integer): Integer;
    { Consumes both arguments. }
    function Merge(ALeft, ARight: Integer): Integer;
    { Consumes the set and returns it without positions from AFirst to ALast. }
    function Without(const ASet, AFirst, ALast: Integer): Integer;
  end;

  { An item is a tree node, or the window at position P as -P - 1. }
  TWindowNode = record
    Depth: Integer;
    ParentDepth: Integer;
    FirstChild: Integer;
    NextSibling: Integer;
    Start: Integer;
    Positions: Integer;
    { The next group this node can offer, and its first two occurrences. }
    Length: Integer;
    First: Integer;
    Second: Integer;
  end;

  TMatchSelector = class
  private
    FTokens: TLWPTMatchTokenArray;
    FRegions: TLWPTMatchRegionArray;
    FHashBase: QWord;
    FMinimumTokens: Integer;
    FNext: TIntegerArray;
    FRegionOf: TIntegerArray;
    FPrefixHash: TQWordArray;
    FPowers: TQWordArray;
    FNodes: array of TWindowNode;
    FNodeCount: Integer;
    FLeafSibling: TIntegerArray;
    FItems: TIntegerArray;
    FHashes: TQWordArray;
    FNextItems: TIntegerArray;
    FNextItemCount: Integer;
    FNextGroups: TWindowGroupArray;
    FNextGroupCount: Integer;
    FMinima: TIntegerArray;
    FMinimumLevel: TIntegerArray;
    FMinimumEnd: TIntegerArray;
    FBestFree: TIntegerArray;
    FSecondFree: TIntegerArray;
    FSets: TPositionSets;
    FOccupied: Integer;
    FBlockEnd: TIntegerArray;
    FHeap: TIntegerArray;
    FHeapCount: Integer;
    FGroups: TLWPTMatchGroupArray;
    FGroupCount: Integer;
    procedure PrepareTokens;
    procedure PrepareMinima;
    function ItemStart(const AItem: Integer): Integer; inline;
    function AddNode(const AStart: Integer): Integer;
    procedure HashWindows(const AGroups: TWindowGroupArray;
      const AGroupCount, AItemCount: Integer);
    procedure EmitGroup(const AGroup: TWindowGroup;
      const AItems: TIntegerArray; const AFirst: Integer);
    procedure SplitGroup(const AGroup: TWindowGroup);
    procedure BuildTree;
    procedure OpenNode(const ANode: Integer);
    function FreeEnd(const APosition: Integer): Integer;
    function OfferedLength(const ANode: Integer): Integer;
    function NextOccurrence(const ANode, APosition, AStop: Integer): Integer;
    function FindPair(const ANode: Integer): Boolean;
    function Occurrences(const ANode: Integer): TLWPTMatchStartArray;
    function ComesBefore(const ALeft, ARight: Integer): Boolean;
    procedure Sift(AIndex: Integer);
    procedure Occupy(const AStarts: TLWPTMatchStartArray;
      const ALength: Integer);
    procedure SelectGroups;
  public
    constructor Create(const ATokens: TLWPTMatchTokenArray;
      const ARegions: TLWPTMatchRegionArray; const AHashBase: QWord);
    destructor Destroy; override;
    procedure Run;
    { Compare the selected windows token by token. False means a group holds
      two different windows with one hash, and another base has to be tried. }
    function GroupsMatch: Boolean;
    property Groups: TLWPTMatchGroupArray read FGroups;
  end;

function WindowLength(const AGroup: TWindowGroup;
  const AMinimumTokens: Integer): Integer; inline;
begin
  if AGroup.Low = 0 then Exit(AMinimumTokens);
  if AGroup.High = 0 then Exit(AGroup.Low * 2);
  Result := AGroup.Low + (AGroup.High - AGroup.Low) div 2;
end;

{ TPositionSets }

constructor TPositionSets.Create(const ACapacity: Integer);
begin
  inherited Create;
  SetLength(FBranches, ACapacity);
  FFree := NO_POSITION;
end;

function TPositionSets.Lowest(const ASet: Integer): Integer;
begin
  if ASet < 0 then Result := -(ASet + 1)
  else Result := FBranches[ASet].Prefix;
end;

function TPositionSets.Join(const ALeft, ARight: Integer): Integer;
var
  Half, LeftKey, RightKey: Integer;
begin
  LeftKey := Lowest(ALeft);
  RightKey := Lowest(ARight);
  Half := Integer(1) shl BsrDWord(DWord(LeftKey xor RightKey));
  if FFree >= 0 then
  begin
    Result := FFree;
    FFree := FBranches[Result].Left;
  end
  else
  begin
    Result := FCount;
    Inc(FCount);
  end;
  FBranches[Result].Half := Half;
  FBranches[Result].Prefix := LeftKey and not (Half or (Half - 1));
  if LeftKey < RightKey then
  begin
    FBranches[Result].Left := ALeft;
    FBranches[Result].Right := ARight;
  end
  else
  begin
    FBranches[Result].Left := ARight;
    FBranches[Result].Right := ALeft;
  end;
end;

function TPositionSets.Merge(ALeft, ARight: Integer): Integer;
var
  Key, Swap: Integer;
begin
  if ALeft = EMPTY_SET then Exit(ARight);
  if ARight = EMPTY_SET then Exit(ALeft);
  if (ALeft < 0) or ((ARight >= 0)
    and (FBranches[ALeft].Half < FBranches[ARight].Half)) then
  begin
    Swap := ALeft;
    ALeft := ARight;
    ARight := Swap;
  end;
  if ALeft < 0 then
  begin
    if ALeft = ARight then Exit(ALeft);
    Exit(Join(ALeft, ARight));
  end;
  Key := Lowest(ARight);
  if (Key < FBranches[ALeft].Prefix) or (Key - FBranches[ALeft].Prefix
    - FBranches[ALeft].Half >= FBranches[ALeft].Half) then
    Exit(Join(ALeft, ARight));
  Result := ALeft;
  if (ARight >= 0)
    and (FBranches[ALeft].Half = FBranches[ARight].Half) then
  begin
    FBranches[ALeft].Left := Merge(FBranches[ALeft].Left,
      FBranches[ARight].Left);
    FBranches[ALeft].Right := Merge(FBranches[ALeft].Right,
      FBranches[ARight].Right);
    FBranches[ARight].Left := FFree;
    FFree := ARight;
  end
  else if Key - FBranches[ALeft].Prefix < FBranches[ALeft].Half then
    FBranches[ALeft].Left := Merge(FBranches[ALeft].Left, ARight)
  else
    FBranches[ALeft].Right := Merge(FBranches[ALeft].Right, ARight);
end;

function TPositionSets.Without(const ASet, AFirst, ALast: Integer): Integer;
var
  Left, Right: Integer;
begin
  Result := ASet;
  if ASet = EMPTY_SET then Exit;
  if ASet < 0 then
  begin
    if (Lowest(ASet) >= AFirst) and (Lowest(ASet) <= ALast) then
      Result := EMPTY_SET;
    Exit;
  end;
  if (Lowest(ASet) > ALast) or (AFirst - FBranches[ASet].Prefix
    - FBranches[ASet].Half >= FBranches[ASet].Half) then Exit;
  Left := Without(FBranches[ASet].Left, AFirst, ALast);
  Right := Without(FBranches[ASet].Right, AFirst, ALast);
  if Left = EMPTY_SET then Exit(Right);
  if Right = EMPTY_SET then Exit(Left);
  FBranches[ASet].Left := Left;
  FBranches[ASet].Right := Right;
end;

function TPositionSets.AtOrAfter(ASet: Integer; const APosition: Integer): Integer;
var
  Later: Integer;
begin
  Later := EMPTY_SET;
  while ASet >= 0 do
    with FBranches[ASet] do
    begin
      if APosition <= Prefix then Break;
      if APosition - Prefix < Half then
      begin
        Later := Right;
        ASet := Left;
      end
      else
        ASet := Right;
    end;
  if (ASet < 0) and ((ASet = EMPTY_SET)
    or (-(ASet + 1) < APosition)) then ASet := Later;
  if ASet = EMPTY_SET then Exit(NO_POSITION);
  while ASet >= 0 do ASet := FBranches[ASet].Left;
  Result := -(ASet + 1);
end;

function TPositionSets.AtOrBefore(ASet: Integer;
  const APosition: Integer): Integer;
var
  Earlier: Integer;
begin
  Earlier := EMPTY_SET;
  while ASet >= 0 do
    with FBranches[ASet] do
    begin
      if (APosition < Prefix)
        or (APosition - Prefix - Half >= Half - 1) then Break;
      if APosition - Prefix >= Half then
      begin
        Earlier := Left;
        ASet := Right;
      end
      else
        ASet := Left;
    end;
  if ASet = EMPTY_SET then Exit(NO_POSITION);
  if ASet >= 0 then
  begin
    if APosition < FBranches[ASet].Prefix then ASet := Earlier;
  end
  else if -(ASet + 1) > APosition then ASet := Earlier;
  if ASet = EMPTY_SET then Exit(NO_POSITION);
  while ASet >= 0 do ASet := FBranches[ASet].Right;
  Result := -(ASet + 1);
end;

{ Arithmetic modulo the Mersenne prime 2^61 - 1 }

function AddModulo(const ALeft, ARight: QWord): QWord; inline;
begin
  Result := ALeft + ARight;
  if Result >= HASH_MODULUS then Result := Result - HASH_MODULUS;
end;

function MultiplyModulo(const ALeft, ARight: QWord): QWord;
const
  LOW_MASK = (QWord(1) shl 31) - 1;
  MIDDLE_MASK = (QWord(1) shl 30) - 1;
var
  LeftHigh, LeftLow, Middle, RightHigh, RightLow: QWord;
begin
  LeftHigh := ALeft shr 31;
  LeftLow := ALeft and LOW_MASK;
  RightHigh := ARight shr 31;
  RightLow := ARight and LOW_MASK;
  Middle := LeftHigh * RightLow + LeftLow * RightHigh;
  Result := LeftHigh * RightHigh * 2 + (Middle shr 30)
    + ((Middle and MIDDLE_MASK) shl 31) + LeftLow * RightLow;
  Result := (Result and HASH_MODULUS) + (Result shr 61);
  if Result >= HASH_MODULUS then Result := Result - HASH_MODULUS;
end;

{ TMatchSelector }

constructor TMatchSelector.Create(const ATokens: TLWPTMatchTokenArray;
  const ARegions: TLWPTMatchRegionArray; const AHashBase: QWord);
begin
  inherited Create;
  FTokens := ATokens;
  FRegions := ARegions;
  FHashBase := AHashBase;
  FOccupied := EMPTY_SET;
end;

destructor TMatchSelector.Destroy;
begin
  FSets.Free;
  inherited Destroy;
end;

procedure TMatchSelector.PrepareTokens;
var
  RegionIndex, TokenIndex: Integer;
begin
  SetLength(FNext, Length(FTokens));
  SetLength(FRegionOf, Length(FTokens));
  SetLength(FPowers, Length(FTokens) + 1);
  SetLength(FPrefixHash, Length(FTokens) + 1);
  FPowers[0] := 1;
  for TokenIndex := 1 to High(FPowers) do
    FPowers[TokenIndex] := MultiplyModulo(FPowers[TokenIndex - 1], FHashBase);
  { The token at P weighs Base^(Count - P); a window hash is multiplied by
    Base^Start, so equal windows hash alike wherever they start. }
  for TokenIndex := 0 to High(FTokens) do
  begin
    FRegionOf[TokenIndex] := -1;
    FNext[TokenIndex] := -1;
    if FTokens[TokenIndex].Previous >= 0 then
      FNext[FTokens[TokenIndex].Previous] := TokenIndex;
    FPrefixHash[TokenIndex + 1] := AddModulo(FPrefixHash[TokenIndex],
      MultiplyModulo(FTokens[TokenIndex].Code,
        FPowers[Length(FTokens) - TokenIndex]));
  end;
  for RegionIndex := 0 to High(FRegions) do
    for TokenIndex := FRegions[RegionIndex].StartToken to
      FRegions[RegionIndex].EndToken - 1 do
      FRegionOf[TokenIndex] := RegionIndex;
end;

procedure TMatchSelector.PrepareMinima;
var
  Level, RegionIndex: Integer;
begin
  { Projects use few distinct minima. Neighbouring regions with the same
    minimum act as one stretch, so they cost one step together. }
  SetLength(FMinimumLevel, Length(FRegions));
  SetLength(FMinimumEnd, Length(FRegions));
  FMinimumTokens := High(Integer);
  for RegionIndex := 0 to High(FRegions) do
  begin
    Level := 0;
    while (Level < Length(FMinima))
      and (FMinima[Level] <> FRegions[RegionIndex].MinimumTokens) do
      Inc(Level);
    if Level = Length(FMinima) then
    begin
      SetLength(FMinima, Level + 1);
      FMinima[Level] := FRegions[RegionIndex].MinimumTokens;
      if FMinima[Level] < FMinimumTokens then
        FMinimumTokens := FMinima[Level];
    end;
    FMinimumLevel[RegionIndex] := Level;
  end;
  for RegionIndex := High(FRegions) downto 0 do
    if (RegionIndex < High(FRegions)) and (FMinimumLevel[RegionIndex]
      = FMinimumLevel[RegionIndex + 1]) then
      FMinimumEnd[RegionIndex] := FMinimumEnd[RegionIndex + 1]
    else
      FMinimumEnd[RegionIndex] := FRegions[RegionIndex].EndToken;
  SetLength(FBestFree, Length(FMinima));
  SetLength(FSecondFree, Length(FMinima));
end;

function TMatchSelector.ItemStart(const AItem: Integer): Integer;
begin
  if AItem < 0 then Result := -(AItem + 1)
  else Result := FNodes[AItem].Start;
end;

function TMatchSelector.AddNode(const AStart: Integer): Integer;
begin
  Result := FNodeCount;
  Inc(FNodeCount);
  if Result = Length(FNodes) then SetLength(FNodes, Result * 2 + 64);
  FNodes[Result] := Default(TWindowNode);
  FNodes[Result].Start := AStart;
  FNodes[Result].FirstChild := EMPTY_SET;
  FNodes[Result].NextSibling := EMPTY_SET;
  FNodes[Result].Positions := EMPTY_SET;
  FNodes[Result].ParentDepth := FMinimumTokens - 1;
end;

{ Hash every item's window at its group's current length. A renameable token
  counts its distance to the previous token of that name only when that token
  lies in the window. Walking the starts downwards adds each such link as its
  first end enters, so a prefix sum over link ends sees exactly those. }
procedure TMatchSelector.HashWindows(const AGroups: TWindowGroupArray;
  const AGroupCount, AItemCount: Integer);
var
  Covered: array of Boolean;
  GroupIndex, ItemIndex, LinkEnd, Reach, RegionCount, RegionEnd, RegionIndex,
    RegionStart, Slot, TokenIndex, WindowTokens: Integer;
  First, Following, WindowEnd: TIntegerArray;
  LinkHashes: TQWordArray;
  Hash: QWord;
  Used: array of Boolean;
begin
  Covered := nil;
  LinkHashes := nil;
  SetLength(First, Length(FTokens));
  if Length(First) > 0 then
    FillChar(First[0], Length(First) * SizeOf(First[0]), $FF);
  SetLength(Following, AItemCount);
  SetLength(WindowEnd, AItemCount);
  SetLength(Used, Length(FRegions));
  for GroupIndex := 0 to AGroupCount - 1 do
  begin
    WindowTokens := WindowLength(AGroups[GroupIndex], FMinimumTokens);
    for ItemIndex := AGroups[GroupIndex].FirstEntry to
      AGroups[GroupIndex].FirstEntry + AGroups[GroupIndex].EntryCount - 1 do
    begin
      TokenIndex := ItemStart(FItems[ItemIndex]);
      RegionIndex := FRegionOf[TokenIndex];
      if FRegions[RegionIndex].EndToken - TokenIndex < WindowTokens then
      begin
        { The region ends first, so this window matches no other. }
        FHashes[ItemIndex] := High(QWord);
        Continue;
      end;
      WindowEnd[ItemIndex] := TokenIndex + WindowTokens;
      Following[ItemIndex] := First[TokenIndex];
      First[TokenIndex] := ItemIndex;
      Used[RegionIndex] := True;
    end;
  end;

  for RegionIndex := 0 to High(FRegions) do
  begin
    if not Used[RegionIndex] then Continue;
    RegionStart := FRegions[RegionIndex].StartToken;
    RegionEnd := FRegions[RegionIndex].EndToken;
    RegionCount := RegionEnd - RegionStart;
    if Length(LinkHashes) <= RegionCount then
    begin
      SetLength(LinkHashes, RegionCount + 1);
      SetLength(Covered, RegionCount + 1);
    end;
    FillChar(LinkHashes[0], (RegionCount + 1) * SizeOf(LinkHashes[0]), 0);
    Reach := RegionStart;
    for TokenIndex := RegionStart to RegionEnd - 1 do
    begin
      ItemIndex := First[TokenIndex];
      while ItemIndex >= 0 do
      begin
        if WindowEnd[ItemIndex] > Reach then Reach := WindowEnd[ItemIndex];
        ItemIndex := Following[ItemIndex];
      end;
      Covered[TokenIndex - RegionStart] := TokenIndex < Reach;
    end;
    for TokenIndex := RegionEnd - 1 downto RegionStart do
    begin
      if not Covered[TokenIndex - RegionStart] then Continue;
      LinkEnd := FNext[TokenIndex];
      if (LinkEnd >= 0) and (LinkEnd < RegionEnd) then
      begin
        Hash := MultiplyModulo(QWord(LinkEnd - TokenIndex),
          FPowers[Length(FTokens) - LinkEnd]);
        Slot := LinkEnd - RegionStart + 1;
        while Slot <= RegionCount do
        begin
          LinkHashes[Slot] := AddModulo(LinkHashes[Slot], Hash);
          Inc(Slot, Slot and -Slot);
        end;
      end;
      ItemIndex := First[TokenIndex];
      while ItemIndex >= 0 do
      begin
        Hash := AddModulo(FPrefixHash[WindowEnd[ItemIndex]],
          HASH_MODULUS - FPrefixHash[TokenIndex]);
        Slot := WindowEnd[ItemIndex] - RegionStart;
        while Slot > 0 do
        begin
          Hash := AddModulo(Hash, LinkHashes[Slot]);
          Slot := Slot and (Slot - 1);
        end;
        FHashes[ItemIndex] := MultiplyModulo(Hash, FPowers[TokenIndex]);
        ItemIndex := Following[ItemIndex];
      end;
    end;
  end;
end;

{ Queue a group for the next length, or close its node when the depth is
  known. The items stay where they are in the next round's item array. }
procedure TMatchSelector.EmitGroup(const AGroup: TWindowGroup;
  const AItems: TIntegerArray; const AFirst: Integer);
var
  Item, ItemIndex: Integer;
begin
  if AGroup.High = AGroup.Low + 1 then
  begin
    FNodes[AGroup.Node].Depth := AGroup.Low;
    for ItemIndex := AFirst to AFirst + AGroup.EntryCount - 1 do
    begin
      Item := AItems[ItemIndex];
      if Item < 0 then
        FLeafSibling[-(Item + 1)] := FNodes[AGroup.Node].FirstChild
      else
      begin
        FNodes[Item].NextSibling := FNodes[AGroup.Node].FirstChild;
        FNodes[Item].ParentDepth := AGroup.Low;
      end;
      FNodes[AGroup.Node].FirstChild := Item;
    end;
    Exit;
  end;
  if FNextGroupCount = Length(FNextGroups) then
    SetLength(FNextGroups, FNextGroupCount * 2 + 64);
  FNextGroups[FNextGroupCount] := AGroup;
  FNextGroups[FNextGroupCount].FirstEntry := FNextItemCount;
  Inc(FNextGroupCount);
  if FNextItemCount + AGroup.EntryCount > Length(FNextItems) then
    SetLength(FNextItems, (FNextItemCount + AGroup.EntryCount) * 2);
  Move(AItems[AFirst], FNextItems[FNextItemCount],
    AGroup.EntryCount * SizeOf(Integer));
  Inc(FNextItemCount, AGroup.EntryCount);
end;

{ Items with equal hashes agree on the whole tested length and go on as a
  group of their own. One representative of each such class stays behind to
  find where the classes part. }
procedure TMatchSelector.SplitGroup(const AGroup: TWindowGroup);
var
  ClassCount, ClassIndex, ItemIndex, Mask, Slot, WindowTokens: Integer;
  ClassFirst, ClassNext, ClassOf, ClassSize, Slots, Sorted,
    Representatives: TIntegerArray;
  Hash: QWord;
  Part: TWindowGroup;
begin
  WindowTokens := WindowLength(AGroup, FMinimumTokens);
  Mask := 4;
  while Mask < AGroup.EntryCount * 2 do Mask := Mask * 2;
  SetLength(Slots, Mask);
  Dec(Mask);
  SetLength(ClassOf, AGroup.EntryCount);
  SetLength(ClassFirst, AGroup.EntryCount);
  SetLength(ClassSize, AGroup.EntryCount);
  ClassCount := 0;
  for ItemIndex := 0 to AGroup.EntryCount - 1 do
  begin
    Hash := FHashes[AGroup.FirstEntry + ItemIndex];
    ClassIndex := ClassCount;
    if Hash <> High(QWord) then
    begin
      Slot := Integer((Hash xor (Hash shr 32)) and QWord(Mask));
      while (Slots[Slot] > 0) and (FHashes[AGroup.FirstEntry
        + ClassFirst[Slots[Slot] - 1]] <> Hash) do
        Slot := (Slot + 1) and Mask;
      if Slots[Slot] = 0 then Slots[Slot] := ClassCount + 1;
      ClassIndex := Slots[Slot] - 1;
    end;
    if ClassIndex = ClassCount then
    begin
      ClassFirst[ClassCount] := ItemIndex;
      Inc(ClassCount);
    end;
    ClassOf[ItemIndex] := ClassIndex;
    Inc(ClassSize[ClassIndex]);
  end;

  Part := AGroup;
  if ClassCount = 1 then
  begin
    Part.Low := WindowTokens;
    if Part.Node < 0 then
      Part.Node := AddNode(ItemStart(FItems[AGroup.FirstEntry]));
    EmitGroup(Part, FItems, AGroup.FirstEntry);
    Exit;
  end;

  SetLength(ClassNext, ClassCount);
  for ClassIndex := 1 to ClassCount - 1 do
    ClassNext[ClassIndex] := ClassNext[ClassIndex - 1]
      + ClassSize[ClassIndex - 1];
  SetLength(Sorted, AGroup.EntryCount);
  for ItemIndex := 0 to AGroup.EntryCount - 1 do
  begin
    Sorted[ClassNext[ClassOf[ItemIndex]]] :=
      FItems[AGroup.FirstEntry + ItemIndex];
    Inc(ClassNext[ClassOf[ItemIndex]]);
  end;
  SetLength(Representatives, ClassCount);
  for ClassIndex := 0 to ClassCount - 1 do
  begin
    ItemIndex := ClassNext[ClassIndex] - ClassSize[ClassIndex];
    Representatives[ClassIndex] := Sorted[ItemIndex];
    if ClassSize[ClassIndex] = 1 then Continue;
    Part.Low := WindowTokens;
    Part.High := AGroup.High;
    Part.EntryCount := ClassSize[ClassIndex];
    Part.Node := AddNode(ItemStart(Sorted[ItemIndex]));
    Representatives[ClassIndex] := Part.Node;
    EmitGroup(Part, Sorted, ItemIndex);
  end;
  { Windows that differ within the minimum have no use for a node. }
  if AGroup.Node < 0 then Exit;
  Part := AGroup;
  Part.High := WindowTokens;
  Part.EntryCount := ClassCount;
  EmitGroup(Part, Representatives, 0);
end;

procedure TMatchSelector.BuildTree;
var
  Family, GroupCount, GroupIndex, ItemCount, LastFamily, RegionIndex,
    TokenIndex: Integer;
  Groups: TWindowGroupArray;
  Swap: TIntegerArray;
  SwapGroups: TWindowGroupArray;
begin
  SetLength(FLeafSibling, Length(FTokens));
  SetLength(FItems, Length(FTokens));
  LastFamily := 0;
  for RegionIndex := 0 to High(FRegions) do
    if FRegions[RegionIndex].Family > LastFamily then
      LastFamily := FRegions[RegionIndex].Family;
  SetLength(Groups, LastFamily + 1);
  ItemCount := 0;
  for Family := 0 to LastFamily do
  begin
    Groups[Family].Node := -1;
    Groups[Family].FirstEntry := ItemCount;
    for RegionIndex := 0 to High(FRegions) do
      if FRegions[RegionIndex].Family = Family then
        for TokenIndex := FRegions[RegionIndex].StartToken to
          FRegions[RegionIndex].EndToken
          - FRegions[RegionIndex].MinimumTokens do
        begin
          FItems[ItemCount] := -TokenIndex - 1;
          Inc(ItemCount);
        end;
    Groups[Family].EntryCount := ItemCount - Groups[Family].FirstEntry;
  end;
  GroupCount := Length(Groups);
  while GroupCount > 0 do
  begin
    if Length(FHashes) < ItemCount then SetLength(FHashes, ItemCount);
    HashWindows(Groups, GroupCount, ItemCount);
    FNextItemCount := 0;
    FNextGroupCount := 0;
    for GroupIndex := 0 to GroupCount - 1 do
      if Groups[GroupIndex].EntryCount > 1 then
        SplitGroup(Groups[GroupIndex]);
    Swap := FItems;
    FItems := FNextItems;
    FNextItems := Swap;
    SwapGroups := Groups;
    Groups := FNextGroups;
    FNextGroups := SwapGroups;
    ItemCount := FNextItemCount;
    GroupCount := FNextGroupCount;
  end;
end;

{ A node's children have offered all their groups before it is reached,
  because those are longer than its depth. }
procedure TMatchSelector.OpenNode(const ANode: Integer);
var
  Child, Following: Integer;
begin
  Child := FNodes[ANode].FirstChild;
  FNodes[ANode].FirstChild := EMPTY_SET;
  while Child <> EMPTY_SET do
  begin
    if Child < 0 then
    begin
      Following := FLeafSibling[-(Child + 1)];
      FNodes[ANode].Positions := FSets.Merge(FNodes[ANode].Positions, Child);
    end
    else
    begin
      Following := FNodes[Child].NextSibling;
      FNodes[ANode].Positions := FSets.Merge(FNodes[ANode].Positions,
        FNodes[Child].Positions);
    end;
    Child := Following;
  end;
end;

{ Where the free stretch around a free position ends. }
function TMatchSelector.FreeEnd(const APosition: Integer): Integer;
var
  Occupied: Integer;
begin
  Result := FMinimumEnd[FRegionOf[APosition]];
  Occupied := FSets.AtOrAfter(FOccupied, APosition);
  if (Occupied >= 0) and (Occupied < Result) then Result := Occupied;
end;

{ The longest length, up to the previous offer, at which this node still has
  two occurrences that overlap neither each other nor a selected group.
  Offers only shrink, because tokens are never released. }
function TMatchSelector.OfferedLength(const ANode: Integer): Integer;
var
  FreeTokens, Level, Limit, Middle, Minimum, Partner, Position, Positions,
    StretchEnd: Integer;

  procedure OfferPair(const ALength: Integer);
  begin
    if (ALength >= Minimum) and (ALength > Result) then Result := ALength;
  end;

  function Least(const ALeft, ARight: Integer): Integer;
  begin
    if ALeft < ARight then Result := ALeft
    else Result := ARight;
    if Result > Limit then Result := Limit;
  end;

begin
  Result := 0;
  Limit := FNodes[ANode].Length;
  Positions := FNodes[ANode].Positions;
  for Level := 0 to High(FMinima) do
  begin
    FBestFree[Level] := 0;
    FSecondFree[Level] := 0;
  end;
  Position := FSets.AtOrAfter(Positions, 0);
  while (Position >= 0) and (Result < Limit) do
  begin
    if FBlockEnd[Position] > 0 then
    begin
      { Drop the windows that start inside a selected group for good, so
        each of them is met once over all nodes. }
      StretchEnd := FBlockEnd[Position];
      Positions := FSets.Without(Positions, Position, StretchEnd - 1);
      FNodes[ANode].Positions := Positions;
      Position := FSets.AtOrAfter(Positions, StretchEnd);
      Continue;
    end;
    StretchEnd := FreeEnd(Position);
    Minimum := FRegions[FRegionOf[Position]].MinimumTokens;
    if Minimum > Limit then
    begin
      { This node and its ancestors only offer lengths below that minimum. }
      Positions := FSets.Without(Positions, Position, StretchEnd - 1);
      FNodes[ANode].Positions := Positions;
      Position := FSets.AtOrAfter(Positions, StretchEnd);
      Continue;
    end;
    FreeTokens := Least(StretchEnd - Position, Limit);
    if FreeTokens >= Minimum then
    begin
      { Two occurrences in one stretch fit best around its middle. }
      Middle := Position + (StretchEnd - Position) div 2;
      if (Middle - Position >= Minimum) and (Middle - Position > Result) then
      begin
        Partner := FSets.AtOrAfter(Positions, Middle);
        if (Partner >= 0) and (Partner < StretchEnd) then
          OfferPair(Least(Partner - Position, StretchEnd - Partner));
        Partner := FSets.AtOrBefore(Positions, Middle);
        OfferPair(Least(Partner - Position, StretchEnd - Partner));
      end;
      { Occurrences in two stretches need the second longest of them, taken
        over the stretches whose own minimum allows that length. }
      for Level := 0 to High(FMinima) do
        if FMinima[Level] >= Minimum then
          if FreeTokens > FBestFree[Level] then
          begin
            FSecondFree[Level] := FBestFree[Level];
            FBestFree[Level] := FreeTokens;
          end
          else if FreeTokens > FSecondFree[Level] then
            FSecondFree[Level] := FreeTokens;
    end;
    Position := FSets.AtOrAfter(Positions, StretchEnd);
  end;
  for Level := 0 to High(FMinima) do
  begin
    Minimum := FMinima[Level];
    OfferPair(FSecondFree[Level]);
  end;
end;

{ The node's first window of its offered length that starts from APosition up
  to AStop, exclusive, and is free. }
function TMatchSelector.NextOccurrence(const ANode, APosition,
  AStop: Integer): Integer;
var
  StretchEnd: Integer;
begin
  Result := FSets.AtOrAfter(FNodes[ANode].Positions, APosition);
  while (Result >= 0) and (Result < AStop) do
  begin
    StretchEnd := FBlockEnd[Result];
    if StretchEnd = 0 then
    begin
      StretchEnd := FreeEnd(Result);
      if (StretchEnd - Result >= FNodes[ANode].Length)
        and (FRegions[FRegionOf[Result]].MinimumTokens
        <= FNodes[ANode].Length) then Exit;
    end;
    Result := FSets.AtOrAfter(FNodes[ANode].Positions, StretchEnd);
  end;
  Result := NO_POSITION;
end;

{ Move the node to the first two occurrences of its offered length. Windows
  before First, and between the end of First and Second, were not free at
  this length before and never will be. The search goes on behind them, or a
  node whose first occurrence is taken again and again would be scanned from
  the start each time. }
function TMatchSelector.FindPair(const ANode: Integer): Boolean;
var
  First, Second: Integer;
begin
  First := NextOccurrence(ANode, FNodes[ANode].First,
    FNodes[ANode].First + FNodes[ANode].Length);
  if First < 0 then
    First := NextOccurrence(ANode, FNodes[ANode].Second, High(Integer));
  if First < 0 then Exit(False);
  Second := First + FNodes[ANode].Length;
  if Second < FNodes[ANode].Second then Second := FNodes[ANode].Second;
  Second := NextOccurrence(ANode, Second, High(Integer));
  if Second < 0 then Exit(False);
  FNodes[ANode].First := First;
  FNodes[ANode].Second := Second;
  Result := True;
end;

{ All occurrences of the offered length, from the first two on. }
function TMatchSelector.Occurrences(const ANode: Integer): TLWPTMatchStartArray;
var
  Count, Position: Integer;
begin
  Result := nil;
  SetLength(Result, 2);
  Result[0] := FNodes[ANode].First;
  Position := FNodes[ANode].Second;
  Count := 1;
  repeat
    if Count = Length(Result) then SetLength(Result, Count * 2);
    Result[Count] := Position;
    Inc(Count);
    Position := NextOccurrence(ANode, Position + FNodes[ANode].Length,
      High(Integer));
  until Position < 0;
  SetLength(Result, Count);
end;

function TMatchSelector.ComesBefore(const ALeft, ARight: Integer): Boolean;
begin
  if FNodes[ALeft].Length <> FNodes[ARight].Length then
    Exit(FNodes[ALeft].Length > FNodes[ARight].Length);
  if FNodes[ALeft].First <> FNodes[ARight].First then
    Exit(FNodes[ALeft].First < FNodes[ARight].First);
  Result := FNodes[ALeft].Second < FNodes[ARight].Second;
end;

procedure TMatchSelector.Sift(AIndex: Integer);
var
  Child, Node: Integer;
begin
  while AIndex < FHeapCount div 2 do
  begin
    Child := AIndex * 2 + 1;
    if (Child + 1 < FHeapCount)
      and ComesBefore(FHeap[Child + 1], FHeap[Child]) then Inc(Child);
    if not ComesBefore(FHeap[Child], FHeap[AIndex]) then Break;
    Node := FHeap[AIndex];
    FHeap[AIndex] := FHeap[Child];
    FHeap[Child] := Node;
    AIndex := Child;
  end;
end;

procedure TMatchSelector.Occupy(const AStarts: TLWPTMatchStartArray;
  const ALength: Integer);
var
  StartIndex, TokenIndex: Integer;
begin
  for StartIndex := 0 to High(AStarts) do
  begin
    for TokenIndex := AStarts[StartIndex] to
      AStarts[StartIndex] + ALength - 1 do
      FBlockEnd[TokenIndex] := AStarts[StartIndex] + ALength;
    FOccupied := FSets.Merge(FOccupied, -AStarts[StartIndex] - 1);
  end;
end;

procedure TMatchSelector.SelectGroups;
var
  First, NodeIndex, Offer, Second: Integer;
begin
  { Every set holds distinct windows, and selected blocks are disjoint, so
    each position accounts for at most one branch in either kind of set. }
  FSets := TPositionSets.Create(Length(FTokens)
    + Length(FTokens) div FMinimumTokens + 1);
  SetLength(FBlockEnd, Length(FTokens));
  SetLength(FHeap, FNodeCount);
  FHeapCount := FNodeCount;
  { A node not looked at yet comes first among equal lengths, because its
    first two occurrences decide the tie. }
  for NodeIndex := 0 to FNodeCount - 1 do
  begin
    FHeap[NodeIndex] := NodeIndex;
    FNodes[NodeIndex].Length := FNodes[NodeIndex].Depth;
    FNodes[NodeIndex].First := NO_POSITION;
  end;
  for NodeIndex := FHeapCount div 2 - 1 downto 0 do Sift(NodeIndex);
  while FHeapCount > 0 do
  begin
    NodeIndex := FHeap[0];
    OpenNode(NodeIndex);
    First := FNodes[NodeIndex].First;
    Second := FNodes[NodeIndex].Second;
    if (First = NO_POSITION) or not FindPair(NodeIndex) then
    begin
      Offer := OfferedLength(NodeIndex);
      if Offer <= FNodes[NodeIndex].ParentDepth then
      begin
        { The parent has the same windows and more at every shorter length. }
        Dec(FHeapCount);
        FHeap[0] := FHeap[FHeapCount];
        Sift(0);
        Continue;
      end;
      FNodes[NodeIndex].Length := Offer;
      FNodes[NodeIndex].First := 0;
      FNodes[NodeIndex].Second := 0;
      FindPair(NodeIndex);
    end
    else if (First = FNodes[NodeIndex].First)
      and (Second = FNodes[NodeIndex].Second) then
    begin
      if FGroupCount = Length(FGroups) then
        SetLength(FGroups, FGroupCount * 2 + 16);
      FGroups[FGroupCount].TokenCount := FNodes[NodeIndex].Length;
      FGroups[FGroupCount].Starts := Occurrences(NodeIndex);
      Occupy(FGroups[FGroupCount].Starts, FNodes[NodeIndex].Length);
      Inc(FGroupCount);
      FNodes[NodeIndex].First := NO_POSITION;
    end;
    Sift(0);
  end;
  SetLength(FGroups, FGroupCount);
end;

procedure TMatchSelector.Run;
begin
  PrepareTokens;
  PrepareMinima;
  BuildTree;
  SelectGroups;
end;

function TMatchSelector.GroupsMatch: Boolean;
var
  GroupIndex, Left, Right, StartIndex, TokenIndex: Integer;

  function DistanceInWindow(const APosition: Integer): Integer;
  begin
    Result := APosition - FTokens[APosition].Previous;
    if (FTokens[APosition].Previous < 0) or (Result > TokenIndex) then
      Result := 0;
  end;

begin
  for GroupIndex := 0 to High(FGroups) do
    for StartIndex := 1 to High(FGroups[GroupIndex].Starts) do
      for TokenIndex := 0 to FGroups[GroupIndex].TokenCount - 1 do
      begin
        Left := FGroups[GroupIndex].Starts[0] + TokenIndex;
        Right := FGroups[GroupIndex].Starts[StartIndex] + TokenIndex;
        if (FTokens[Left].Code <> FTokens[Right].Code)
          or (DistanceInWindow(Left) <> DistanceInWindow(Right)) then
          Exit(False);
      end;
  Result := True;
end;

function SelectMatchGroups(const ATokens: TLWPTMatchTokenArray;
  const ARegions: TLWPTMatchRegionArray): TLWPTMatchGroupArray;
var
  HashBase: QWord;
  Matches: Boolean;
  Selector: TMatchSelector;
begin
  if Length(ARegions) = 0 then Exit(nil);
  HashBase := FIRST_HASH_BASE;
  repeat
    Selector := TMatchSelector.Create(ATokens, ARegions, HashBase);
    try
      Selector.Run;
      Matches := Selector.GroupsMatch;
      Result := Selector.Groups;
    finally
      Selector.Free;
    end;
    Inc(HashBase, HASH_BASE_STEP);
  until Matches;
end;

end.

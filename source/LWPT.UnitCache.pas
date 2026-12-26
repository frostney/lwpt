{ FPC incremental builds. Shared storage only ever sees a sealed bundle.
  A compiler owns its private -FU tree, including every restored byte. }
unit LWPT.UnitCache;

{$I Shared.inc}
{$J-}
{$modeswitch nestedcomments+}

interface

uses
  Classes,
  SysUtils,

  LWPT.BuildCache,
  LWPT.BuildRequest,
  LWPT.BuildSession,
  LWPT.Core;

const
  UnitTraceOption = '-vt';

type
  TLWPTUnitTurn = (utWait, utProduce, utPrivate);
  TLWPTUnitTurns = array of TLWPTUnitTurn;

  TLWPTUnitCandidate = record
    { Skipped says why there is nothing to store. }
    Fingerprint, Bundle, Skipped: string;
    CheckedExisting: Boolean;
  end;

  TLWPTUnitGroup = class
  private
    FLock: TRTLCriticalSection;
    FPending: TList;
    FAvailable: TStringList;
    FBusy, FPrivateOnly: Boolean; { Access only under FLock. }
    function Covers(const ARequired: TStringArray): Boolean;
  public
    constructor Create;
    destructor Destroy; override;
    function Acquire(const ARequired: TStringArray): Boolean;
    procedure Release(const AStopSharing: Boolean = False);
    {$IFDEF INSTALL_TESTING}
    function WaitingForTesting: Integer;
    procedure AddReadyForTesting(const AName: string);
    {$ENDIF}
  end;

  { A test program may need new units even when it restored a set from
    another program. Coordinate producers within this invocation only.
    Ready programs can link and run concurrently. }
  TLWPTUnitPool = class
  private
    FLock: TRTLCriticalSection;
    FGroups: TStringList;
    function Group(const AKey: string): TLWPTUnitGroup;
  public
    constructor Create;
    destructor Destroy; override;
  end;

  TLWPTUnitRun = class
  private
    FInputs: TLWPTUnitInputs;
    FDirectory, FProgram, FContext, FDiagnostic, FDetails, FExecutable: string;
    FRunConfiguration, FConfiguration: string;
    { FRead lists what each restored unit read beside its own source.
      FIncluded holds the state of every include that this program can
      read. FModules finds each of its units in FInputs.Links. }
    FNames, FExternal, FCompiled, FPaths, FLoaded, FRead, FIncluded, FModules: TStringList;
    FGroup: TLWPTUnitGroup;
    FGroupWaitMilliseconds: QWord;
    FTrace, FObservedCompiler, FObservedSystem, FChanged: Boolean;
    FRestored: Integer;
    function RememberSource(const AFile: string): string;
    function Source(const AUnit: string): string;
    procedure ReleaseGroup(const AStopSharing: Boolean = False);
    function Current(const AFile: string): string;
    procedure ObserveFile(const AFile: string; const AMayBeMissing: Boolean = False);
    function TraceLine(const ALine: string): Boolean;
    function Load(const ACache: TLWPTBuildCache): Integer;
    procedure Report(const AMessage: string);
    procedure Explain(const AMessage: string);
    procedure Clear;
    procedure ClearAttempt;
    function RequiredSources: TStringArray;
    function FindLinks(const APath: string; out ALinks: TLWPTUnitLinks): Boolean;
    function Shadowed(const APath: string): Boolean;
    function SameReads(const APath: string; const AStored: TStrings): Boolean;
    procedure ObserveInclude(const AFile: string);
    function LeavesResource(const APath: string): Boolean;
    procedure Ready;
  public
    constructor Create(const ACache: TLWPTBuildCache; const AInputs: TLWPTUnitInputs;
      const ARequest: TLWPTBuildPublicationRequest; const AUnitDirectory: string;
      const AExecutable: string; const APool: TLWPTUnitPool = nil;
      const ARunConfiguration: string = ''; const AConfiguration: string = '');
    destructor Destroy; override;
    procedure Observe(var AOutput: string);
    procedure TraceOverflow;
    function Retry(const AResult: TLWPTBuildResult): Boolean;
    function Candidate: TLWPTUnitCandidate;
    { ADetails receives the reason why a set was not stored. }
    procedure PublishUnits(const ACache: TLWPTBuildCache; var AOutput, ADetails: string);
    property GroupWaitMilliseconds: QWord read FGroupWaitMilliseconds;
    property Trace: Boolean read FTrace;
    property Diagnostic: string read FDiagnostic;
    { Only for verbose output: why units were not restored or stored. }
    property Details: string read FDetails;
  end;

{ Plan the next compiles in one compatible group. A private compiler
  reads the verified set but never replaces it. }
function PlanUnitCompiles(const AAvailable: TStrings;
  const ARequired: array of TStringArray): TLWPTUnitTurns;
{ ADetails receives the reason why there is no set to store. }
function StoreUnitCandidate(const ACache: TLWPTBuildCache;
  const ACandidate: TLWPTUnitCandidate; var AOutput, ADetails: string): Boolean;

implementation

uses
  Process,
  StrUtils,

  LWPT.CompilerDriver.FPC,
  LWPT.CompilerExecutable,
  LWPT.DependencyGraph,
  LWPT.Manifest.Schema,
  LWPT.TestArtifactSet,
  LWPT.Timing;

const
  UnitSetKind = 'fpc-unit-set-v1';
  IndexFile = 'unit-index';
  MaxIndexBytes = 2 * 1024 * 1024;
  MaxUnits = 500;
  { The kinds of line in the unit list that describe what a unit read and
    the files beside it. }
  IncludeKind = 'i';
  ResourceKind = 'r';
  SideFileKind = 's';
  Bypassed = 'unit cache bypass: ';
  NothingRestored = 'unit cache: nothing restored: ';

type
  TLWPTUnitWaiter = class
  public
    Required: TStringArray;
    Wake: PRTLEvent;
    Turn: TLWPTUnitTurn;
  end;

constructor TLWPTUnitGroup.Create;
begin
  inherited Create;
  InitCriticalSection(FLock);
  FPending := TList.Create;
  FAvailable := TStringList.Create;
  FAvailable.CaseSensitive := True;
  FAvailable.Sorted := True;
  FAvailable.Duplicates := dupIgnore;
end;

destructor TLWPTUnitGroup.Destroy;
begin
  FAvailable.Free;
  FPending.Free;
  DoneCriticalSection(FLock);
  inherited Destroy;
end;

{$IFDEF INSTALL_TESTING}
procedure TLWPTUnitGroup.AddReadyForTesting(const AName: string);
begin
  FAvailable.Add(AName);
end;

function TLWPTUnitGroup.WaitingForTesting: Integer;
begin
  EnterCriticalSection(FLock);
  try
    Result := FPending.Count;
  finally
    LeaveCriticalSection(FLock);
  end;
end;
{$ENDIF}

function TLWPTUnitGroup.Covers(const ARequired: TStringArray): Boolean;
var
  Entry: string;
begin
  if (Length(ARequired) = 0) or (FAvailable.Count = 0) then Exit(False);
  for Entry in ARequired do
    if FAvailable.IndexOf(Entry) < 0 then Exit(False);
  Result := True;
end;

{ The first producer starts immediately. Only that worker updates
  FAvailable until it hands the group back. The lock protects the queue
  without spanning a compiler process. }
function TLWPTUnitGroup.Acquire(const ARequired: TStringArray): Boolean;
var
  Waiter: TLWPTUnitWaiter;
begin
  Waiter := nil;
  try
    EnterCriticalSection(FLock);
    try
      if FPrivateOnly then Exit(False);
      if not FBusy then
      begin
        FBusy := not Covers(ARequired);
        Exit(FBusy);
      end;
      Waiter := TLWPTUnitWaiter.Create;
      Waiter.Required := ARequired;
      Waiter.Wake := RTLEventCreate;
      FPending.Add(Waiter);
    finally
      LeaveCriticalSection(FLock);
    end;
    RTLEventWaitFor(Waiter.Wake);
    Result := Waiter.Turn = utProduce;
  finally
    if (Waiter <> nil) and (Waiter.Wake <> nil) then RTLEventDestroy(Waiter.Wake);
    Waiter.Free;
  end;
end;

function PlanUnitCompiles(const AAvailable: TStrings;
  const ARequired: array of TStringArray): TLWPTUnitTurns;
var
  Seen: TStringList;
  I, J, Producer, Missing, Widest: Integer;
  Entry: string;
begin
  Result := nil;
  SetLength(Result, Length(ARequired));
  Producer := -1;
  Widest := -1;
  Seen := TStringList.Create;
  try
    Seen.CaseSensitive := True;
    Seen.Sorted := True;
    for I := 0 to High(ARequired) do
    begin
      Missing := 0;
      if (Length(ARequired[I]) > 0) and (AAvailable.Count > 0) then Result[I] := utPrivate;
      for Entry in ARequired[I] do
      begin
        if AAvailable.IndexOf(Entry) >= 0 then Continue;
        Inc(Missing);
        { If two programs need the same missing unit, neither can run
          privately yet. One producer should compile it for both. }
        if Seen.Find(Entry, J) then
        begin
          Result[I] := utWait;
          Result[PtrInt(Seen.Objects[J])] := utWait;
        end
        else Seen.AddObject(Entry, TObject(PtrInt(I)));
      end;
      { Grow the common set with the widest outstanding program first.
        Ties keep arrival order. Unknown needs still get a turn. }
      if ((Result[I] = utWait) or (Missing > 0)) and (Missing > Widest) then
      begin
        Producer := I;
        Widest := Missing;
      end;
    end;
    if Producer >= 0 then Result[Producer] := utProduce;
  finally
    Seen.Free;
  end;
end;

procedure TLWPTUnitGroup.Release(const AStopSharing: Boolean);
var
  Required: array of TStringArray;
  Turns: TLWPTUnitTurns;
  Waiter: TLWPTUnitWaiter;
  I: Integer;
begin
  EnterCriticalSection(FLock);
  try
    FBusy := False;
    if AStopSharing then
    begin
      { The store refused the set. Queuing other producers would only
        serialize their compiles behind a publication they cannot use. }
      FPrivateOnly := True;
      FAvailable.Clear;
    end;
    if FPending.Count = 0 then Exit;
    if FPrivateOnly then
    begin
      SetLength(Turns, FPending.Count);
      for I := 0 to High(Turns) do Turns[I] := utPrivate;
    end
    else
    begin
      SetLength(Required, FPending.Count);
      for I := 0 to FPending.Count - 1 do Required[I] := TLWPTUnitWaiter(FPending[I]).Required;
      Turns := PlanUnitCompiles(FAvailable, Required);
    end;
    for I := FPending.Count - 1 downto 0 do
    begin
      if Turns[I] = utWait then Continue;
      Waiter := TLWPTUnitWaiter(FPending[I]);
      FPending.Delete(I);
      Waiter.Turn := Turns[I];
      if Waiter.Turn = utProduce then FBusy := True;
      { The worker owns its event and can free it as soon as it wakes. }
      RTLEventSetEvent(Waiter.Wake);
    end;
  finally
    LeaveCriticalSection(FLock);
  end;
end;

constructor TLWPTUnitPool.Create;
begin
  inherited Create;
  InitCriticalSection(FLock);
  FGroups := TStringList.Create;
  FGroups.OwnsObjects := True;
end;

destructor TLWPTUnitPool.Destroy;
begin
  FGroups.Free;
  DoneCriticalSection(FLock);
  inherited Destroy;
end;

function TLWPTUnitPool.Group(const AKey: string): TLWPTUnitGroup;
var
  I: Integer;
begin
  EnterCriticalSection(FLock);
  try
    I := FGroups.IndexOf(AKey);
    if I < 0 then I := FGroups.AddObject(AKey, TLWPTUnitGroup.Create);
    Result := TLWPTUnitGroup(FGroups.Objects[I]);
  finally
    LeaveCriticalSection(FLock);
  end;
end;

procedure TLWPTUnitRun.ReleaseGroup(const AStopSharing: Boolean);
begin
  if FGroup = nil then Exit;
  FGroup.Release(AStopSharing);
  FGroup := nil;
end;

destructor TLWPTUnitRun.Destroy;
begin
  ReleaseGroup;
  FModules.Free;
  FIncluded.Free;
  FRead.Free;
  FCompiled.Free;
  FLoaded.Free;
  FExternal.Free;
  FNames.Free;
  FPaths.Free;
  inherited Destroy;
end;

function Stem(const AFile: string): string;
begin
  Result := LowerCase(ChangeFileExt(ExtractFileName(AFile), ''));
end;

{ A workspace may contain a checkout and its installed copy. Use the
  source FPC actually selected. Never guess based on a basename alone. }
function TLWPTUnitRun.RememberSource(const AFile: string): string;
var
  I, J: Integer;
  Name: string;
begin
  Result := '';
  I := FPaths.IndexOf(AFile);
  if I < 0 then Exit;
  Name := Stem(AFile);
  J := FNames.IndexOf(Name);
  if J < 0 then FNames.AddObject(Name, FPaths.Objects[I])
  else if FNames.Objects[J] <> FPaths.Objects[I] then Exit;
  Result := FInputs.Sources[PtrInt(FPaths.Objects[I])];
end;

function TLWPTUnitRun.Source(const AUnit: string): string;
var
  I: Integer;
begin
  Result := '';
  I := FNames.IndexOf(Stem(AUnit));
  if I < 0 then Exit;
  I := PtrInt(FNames.Objects[I]);
  if I >= 0 then Result := FInputs.Sources[I];
end;

function TLWPTUnitRun.Current(const AFile: string): string;
begin
  Result := SnapshotFileState(AFile);
  if Length(Result) <> UnitSourceDigestLength then
    raise ELWPTError.Create('unverified compiler input '
      + ProjectRelativePath(GetCurrentDir, AFile));
end;

procedure TLWPTUnitRun.ObserveFile(const AFile: string; const AMayBeMissing: Boolean);
var
  Path, State: string;
  I: Integer;
begin
  Path := ExpandFileName(AFile);
  if (FRunConfiguration <> '') and SameFileName(Path, FRunConfiguration) then
  begin
    { A test reads the immutable session copy. The run snapshot checks the
      original. Admit the logical path only if it still has those bytes. }
    if Current(Path) <> Current(FConfiguration) then
      raise ELWPTError.Create('compiler configuration changed');
    Path := FConfiguration;
  end;
  if (Length(Path) > 4096) or (Pos(#1, Path) > 0) or (Pos(#10, Path) > 0)
     or (Pos(#13, Path) > 0) then
    raise ELWPTError.Create('unsupported compiler input name');
  if AMayBeMissing and not FileExists(Path) then State := '-'
  else State := Current(Path);
  I := FExternal.IndexOfName(Path);
  if (I >= 0) and (FExternal.ValueFromIndex[I] <> State) then
    raise ELWPTError.Create('compiler input changed: ' + ProjectRelativePath(GetCurrentDir, Path));
  if I < 0 then FExternal.Add(Path + #1 + State);
end;

{ A change to any other file that the compiler reads makes the whole set
  unusable. The units record their own includes. }
procedure TLWPTUnitRun.ObserveInclude(const AFile: string);
var
  Path: string;
  I: Integer;
begin
  Path := ExpandFileName(AFile);
  I := FIncluded.IndexOfName(Path);
  if I < 0 then ObserveFile(Path)
  else if Current(Path) <> FIncluded.ValueFromIndex[I] then
    raise ELWPTError.Create('compiler input changed: ' + ProjectRelativePath(GetCurrentDir, Path));
end;

procedure TLWPTUnitRun.Report(const AMessage: string);
begin
  FDiagnostic := FDiagnostic + AMessage + LineEnding;
end;

procedure TLWPTUnitRun.Explain(const AMessage: string);
begin
  FDetails := FDetails + AMessage + LineEnding;
end;

procedure TLWPTUnitRun.Clear;
begin
  if LongPathDirectoryExists(FDirectory) then WipeDir(FDirectory);
  if not LongPathForceDirectories(FDirectory) then
    raise ELWPTError.Create('cannot recreate private compiler directory');
  FRestored := 0;
end;

procedure TLWPTUnitRun.ClearAttempt;
begin
  { The linker can emit a complete executable before we see a failure.
    A retry must produce its own executable even if it returns success. }
  if LongPathFileExists(FExecutable) and not LongPathDeleteFile(FExecutable) then
    raise ELWPTError.Create('cannot discard the previous compiler output');
  Clear;
end;

{ These lines hold UNIT, KIND with STATE, and PATH. KIND is that of an
  include or a resource. FPC gives every copy of a resource its
  bare name. }
procedure SplitRead(const ALine: string; out AResource: Boolean; out AState, APath: string);
var
  I: Integer;
begin
  I := Pos(#1, ALine);
  AResource := Copy(ALine, I + 1, 1) = ResourceKind;
  APath := Copy(ALine, I + 2, MaxInt);
  I := Pos(#1, APath);
  AState := Copy(APath, 1, I - 1);
  Delete(APath, 1, I);
end;

procedure AddReads(const ALinks: TLWPTUnitLinks; const AUnit: string; const ALines: TStrings);

  procedure Add(const AKind: string; const AInput: TLWPTLinkedInput);
  begin
    if (Pos(#1, AInput.Path) > 0) or (Pos(#10, AInput.Path) > 0)
       or (Pos(#13, AInput.Path) > 0) then
      raise ELWPTError.Create('unsupported include or resource name');
    ALines.Add(AUnit + #1 + AKind + AInput.State + #1 + AInput.Path);
  end;

var
  Input: TLWPTLinkedInput;
begin
  for Input in ALinks.Includes do Add(IncludeKind, Input);
  for Input in ALinks.Resources do Add(ResourceKind, Input);
end;

function CopiesResource(const AName: string; const ALines: TStrings): Boolean;
var
  Line, State, Path: string;
  Resource: Boolean;
begin
  for Line in ALines do
  begin
    SplitRead(Line, Resource, State, Path);
    if Resource and (State <> '') and SameText(ExtractFileName(Path), AName) then Exit(True);
  end;
  Result := False;
end;

{ The copies of two resources with one name replace each other. }
procedure RequireDistinctCopies(const ALines: TStrings);
var
  Copies: TStringList;
  Line, State, Path, Name: string;
  Resource: Boolean;
begin
  Copies := TStringList.Create;
  try
    Copies.NameValueSeparator := #1;
    for Line in ALines do
    begin
      SplitRead(Line, Resource, State, Path);
      if not Resource or (State = '') then Continue;
      Name := ExtractFileName(Path);
      if Copies.IndexOfName(Name) < 0 then Copies.Add(Name + #1 + Path)
      else if Copies.Values[Name] <> Path then
        raise ELWPTError.Create('two resources have the name ' + Name);
    end;
  finally
    Copies.Free;
  end;
end;

function IsStringTable(const AName: string; const AUnits: TStrings): Boolean;
begin
  Result := EndsText('.rsj', AName)
    and (AUnits.IndexOf(ChangeFileExt(AName, CompiledUnitExtension)) >= 0);
end;

function TLWPTUnitRun.Shadowed(const APath: string): Boolean;
var
  I: Integer;
begin
  Result := FModules.Find(Stem(APath), I)
    and not SameFileName(FInputs.Links[PtrInt(FModules.Objects[I])].Source, APath);
end;

{ This program can find another file for the same include, so compare the
  names as well. A unit that this program does not use only has to match
  the files on disk. }
function TLWPTUnitRun.SameReads(const APath: string; const AStored: TStrings): Boolean;
var
  Linked: TLWPTUnitLinks;
  Now: TStringList;
  Line, State, Path: string;
  Resource: Boolean;
begin
  Now := TStringList.Create;
  try
    if FindLinks(APath, Linked) then AddReads(Linked, '', Now)
    else
      for Line in AStored do
      begin
        SplitRead(Line, Resource, State, Path);
        State := '';
        if FileExists(Path) then State := Current(Path);
        Now.Add(#1 + IfThen(Resource, ResourceKind, IncludeKind) + State + #1 + Path);
      end;
    Result := Now.Text = AStored.Text;
  finally
    Now.Free;
  end;
end;

{ The bundle is materialized outside the compiler directory. Check the
  index, every external input and the complete pair inventory before
  moving even one file. FPC checks the interface CRCs of retained units.
  A source digest mismatch removes its PPU even when timestamps agree. }
function TLWPTUnitRun.Load(const ACache: TLWPTBuildCache): Integer;
var
  Scratch, Bundle, Unpacked, Reason, Name, State, Item, Entry, FileName, Path: string;
  Stored: TLWPTCachedBuildResult;
  Artifacts: TLWPTArtifactArray;
  Index, Files, Reads: TStringList;
  Stream: TLWPTProtectedFileStream;
  I, Expected, Separator: Integer;
  Withheld: Boolean;
begin
  Result := 0;
  Reason := '';
  Scratch := MakeSiblingTmpPath(FDirectory, 'units');
  Unpacked := Scratch + '/set';
  Bundle := Scratch + '/bundle';
  ForceDirectories(Unpacked);
  Index := TStringList.Create;
  Files := TStringList.Create;
  Reads := TStringList.Create;
  try
    if not ACache.Materialize(FContext, Bundle, Scratch, Stored, Reason) then Exit;
    Reason := '';
    if Stored.ArtifactKind <> UnitSetKind then Exit;
    if not MaterializeTestArtifactSet(Bundle, Unpacked, Artifacts, Reason) then Exit;
    Reason := '';
    Stream := OpenProtectedFileStream(Unpacked + '/' + IndexFile, fmOpenRead or fmShareDenyNone);
    try
      if (Stream.Size <= 0) or (Stream.Size > MaxIndexBytes) then Exit;
      Index.LoadFromStream(Stream);
    finally
      Stream.Free;
    end;
    if (Index.Count < 3) or (Index[0] <> FContext) then Exit;
    Files.Sorted := True;
    Files.Duplicates := dupError;
    Expected := 1;
    for I := 1 to Index.Count - 1 do
    begin
      Item := Index[I];
      if Item = '' then Exit;
      if Item[1] = 'x' then
      begin
        Separator := Pos(#1, Item);
        if Separator < 3 then Exit;
        Name := Copy(Item, 2, Separator - 2);
        State := Copy(Item, Separator + 1, MaxInt);
        Reason := 'changed compiler input ' + ProjectRelativePath(GetCurrentDir, Name);
        if State = '-' then
        begin
          if FileExists(Name) then Exit;
        end
        else if Current(Name) <> State then Exit;
        Reason := '';
        FExternal.Add(Copy(Item, 2, MaxInt));
        Continue;
      end;
      { What a unit read precedes it. The files beside the units come
        last. }
      if Item[1] in [IncludeKind, ResourceKind] then
      begin
        if Pos(#1, Item) = 0 then Exit;
        Reads.Add(#1 + Item);
        Continue;
      end;
      if Item[1] = SideFileKind then
      begin
        Name := Copy(Item, 2, MaxInt);
        if (Name = '') or (ExtractFileName(Name) <> Name) or (Pos('\', Name) <> 0)
           or (Pos(':', Name) <> 0) or not LongPathFileExists(Unpacked + '/' + Name) then Exit;
        Inc(Expected);
        if IsStringTable(Name, Files) or CopiesResource(Name, FRead) then Files.Add(Name);
        Continue;
      end;
      if not (Item[1] in ['p', 'n']) or (Length(Item) <= UnitSourceDigestLength + 1) then Exit;
      Separator := Pos(#1, Item);
      if Separator <= UnitSourceDigestLength + 2 then Exit;
      Name := Copy(Item, UnitSourceDigestLength + 2, Separator - UnitSourceDigestLength - 2);
      Path := Copy(Item, Separator + 1, MaxInt);
      Entry := RememberSource(Path);
      if Stem(Name) <> Stem(Path) then Exit;
      if (ExtractFileName(Name) <> Name) or (Pos('\', Name) <> 0)
         or (Pos(':', Name) <> 0) or not EndsText(CompiledUnitExtension, Name) then Exit;
      FileName := Unpacked + '/' + Name;
      if not LongPathFileExists(FileName) then Exit;
      Inc(Expected);
      if Item[1] = 'p' then
      begin
        if not LongPathFileExists(ChangeFileExt(FileName, '.o')) then Exit;
        Inc(Expected);
      end;
      { A traced set can hold a unit whose source is gone or no longer
        wins the search. }
      Withheld := (Entry = '') or (Copy(Entry, 1, UnitSourceDigestLength) <> Copy(Item, 2, UnitSourceDigestLength))
        or Shadowed(Path) or not SameReads(Path, Reads);
      if not Withheld then
        for State in Reads do FRead.Add(Name + State);
      Reads.Clear;
      if Withheld then
      begin
        FChanged := True;
        if Entry <> '' then FNames.Delete(FNames.IndexOf(Stem(Name)));
        Continue;
      end;
      Files.Add(Name);
      if Item[1] = 'p' then Files.Add(ChangeFileExt(Name, '.o'));
    end;
    if (Expected <> Length(Artifacts)) or (FExternal.Count = 0) then Exit;
    for Name in Files do
    begin
      if not LongPathRenameFile(Unpacked + '/' + Name, FDirectory + '/' + Name) then
        raise ELWPTError.Create('incomplete unit restore');
      if EndsText(CompiledUnitExtension, Name) then Inc(Result);
    end;
    if Result = 0 then Reason := 'no unchanged unit';
  finally
    { The caller explains an exception. }
    if (Result = 0) and (ExceptObject = nil) then
      Explain(NothingRestored + IfThen(Reason = '', 'invalid unit set', Reason));
    Index.Free;
    Files.Free;
    Reads.Free;
    if LongPathDirectoryExists(Scratch) then WipeDir(Scratch);
  end;
end;

{ Coverage only determines whether another job may start compiling now.
  It never decides which bytes the compiler can trust or invalidate. }
procedure TLWPTUnitRun.Ready;
var
  I: Integer;
begin
  if FGroup = nil then Exit;
  { A retained PPU may be stale after an interface change. Only its
    first actual consumer can promote it to a checked unit. }
  if FChanged then FGroup.FAvailable.Clear;
  for I := 0 to FNames.Count - 1 do
    if FLoaded.IndexOf(FNames[I]) >= 0 then
      FGroup.FAvailable.Add(FInputs.Sources[PtrInt(FNames.Objects[I])]);
end;

function TLWPTUnitRun.RequiredSources: TStringArray;
var
  Path: string;
  I, N: Integer;
begin
  Result := nil;
  SetLength(Result, Length(FInputs.RequiredPaths));
  N := 0;
  for Path in FInputs.RequiredPaths do
  begin
    if SameFileName(ExpandFileName(Path), FProgram) then Continue;
    I := FPaths.IndexOf(ExpandFileName(Path));
    if I < 0 then Continue;
    Result[N] := FInputs.Sources[PtrInt(FPaths.Objects[I])];
    Inc(N);
  end;
  SetLength(Result, N);
end;

function TLWPTUnitRun.FindLinks(const APath: string; out ALinks: TLWPTUnitLinks): Boolean;
begin
  for ALinks in FInputs.Links do
    if SameFileName(ALinks.Source, APath) then Exit(True);
  ALinks := Default(TLWPTUnitLinks);
  Result := False;
end;

{ FPC copies the resources of a unit only when it also writes an object
  file, which constants alone do not need. The compiled unit then finds its
  resource only beside its source. }
function TLWPTUnitRun.LeavesResource(const APath: string): Boolean;
var
  Linked: TLWPTUnitLinks;
begin
  Result := FindLinks(APath, Linked) and (Length(Linked.Resources) > 0)
    and not LongPathFileExists(FDirectory + '/' + ChangeFileExt(ExtractFileName(APath), '.o'));
end;

constructor TLWPTUnitRun.Create(const ACache: TLWPTBuildCache; const AInputs: TLWPTUnitInputs;
  const ARequest: TLWPTBuildPublicationRequest; const AUnitDirectory: string;
  const AExecutable: string; const APool: TLWPTUnitPool;
  const ARunConfiguration, AConfiguration: string);
const
  EnvironmentNames: array[0..10] of string =
    ('PATH', 'PPC_CONFIG_PATH', 'PPC_EXEC_PATH', 'FPCDIR', 'HOME', 'USERPROFILE',
     'ALLUSERSPROFILE', 'APPDATA', 'LANG', 'LC_ALL', 'FPCTARGET');
var
  Name, Compiler, Identity, Value: string;
  I: Integer;
  Required: TStringArray;
  Group: TLWPTUnitGroup;
  StartedAt: QWord;
  ClearFailed: Boolean;
  Links: TLWPTUnitLinks;
  Included: TLWPTLinkedInput;
begin
  inherited Create;
  if (ACache = nil) or (AUnitDirectory = '') then Exit;
  if AInputs.Context = '' then
  begin
    if AInputs.Bypass <> '' then Explain(Bypassed + AInputs.Bypass);
    Exit;
  end;
  ClearFailed := False;
  try
    Compiler := ARequest.CompilerExecutable;
    Name := Stem(Compiler);
    if (Name <> 'fpc') and not StartsStr('ppc', Name) and not ARequest.ProgramIndependent
      and (CompilerExecutableKind(Compiler) = cxOther) then
    begin
      Explain(Bypassed + 'compiler command ' + Compiler + ' is not an FPC executable. Set '
        + PROGRAM_INDEPENDENT_KEY + ' in its profile if its options do not depend on the program');
      Exit;
    end;
    if Length(ListDirectoryEntries(AUnitDirectory, '*', faAnyFile or faSymLink)) <> 0 then
    begin
      Explain(Bypassed + 'the private unit directory is not empty');
      Exit;
    end;
    Compiler := ResolveCompilerExecutable(Compiler);
    if Compiler = '' then
    begin
      Explain(Bypassed + 'cannot find compiler ' + ARequest.CompilerExecutable);
      Exit;
    end;
    Identity := AInputs.Context + #0 + Compiler + #0 + Current(Compiler);
    for Name in EnvironmentNames do
    begin
      Value := GetEnvironmentVariable(Name);
      Identity := Identity + #0 + Name + '=' + Value;
    end;
    FContext := SHA256BytesPrefixed(BytesOf(Identity));
    FProgram := ExpandFileName(ARequest.BuildRequest.Inputs.EntryPoint);
    FDirectory := ExpandFileName(AUnitDirectory);
    FExecutable := ExpandFileName(AExecutable);
    if ARunConfiguration <> '' then
    begin
      FRunConfiguration := ExpandFileName(ARunConfiguration);
      FConfiguration := ExpandFileName(AConfiguration);
    end;
    FInputs := AInputs;
    FExternal := TStringList.Create;
    FExternal.NameValueSeparator := #1;
    FExternal.CaseSensitive := True;
    FCompiled := TStringList.Create;
    FLoaded := TStringList.Create;
    FLoaded.Sorted := True;
    FLoaded.Duplicates := dupIgnore;
    FRead := TStringList.Create;
    FIncluded := TStringList.Create;
    FIncluded.NameValueSeparator := #1;
    FIncluded.CaseSensitive := True;
    FModules := TStringList.Create;
    FModules.Sorted := True;
    FModules.Duplicates := dupIgnore;
    FCompiled.CaseSensitive := True;
    FNames := TStringList.Create;
    FNames.Sorted := True;
    FPaths := TStringList.Create;
    {$IFNDEF MSWINDOWS}
    FPaths.CaseSensitive := True;
    {$ENDIF}
    FPaths.Sorted := True;
    for I := 0 to High(FInputs.Sources) do
    begin
      Name := Copy(FInputs.Sources[I], UnitSourceDigestLength + 1, MaxInt);
      if (Pos(#1, Name) > 0) or (Pos(#10, Name) > 0) or (Pos(#13, Name) > 0) then
      begin
        Explain(Bypassed + 'unsupported source file name');
        Exit;
      end;
      FPaths.AddObject(Name, TObject(PtrInt(I)));
    end;
    if AInputs.ExplicitInput <> '' then raise ELWPTError.Create(AInputs.ExplicitInput);
    for I := 0 to High(FInputs.Links) do
    begin
      Links := FInputs.Links[I];
      if not SameFileName(Links.Source, FProgram) then
      begin
        if FPaths.IndexOf(Links.Source) < 0 then
          raise ELWPTError.Create('source outside the unit inventory: ' + Links.Source);
        if FInputs.Traced then FModules.AddObject(Stem(Links.Source), TObject(PtrInt(I)));
      end;
      AddReads(Links, '', FRead);
      for Included in Links.Includes do
        if FIncluded.IndexOfName(Included.Path) < 0 then
          FIncluded.Add(Included.Path + #1 + Included.State);
    end;
    RequireDistinctCopies(FRead);
    FRead.Clear;
    Required := RequiredSources;
    if APool <> nil then
    begin
      Group := APool.Group(FContext);
      StartedAt := TimingMilliseconds;
      try
        if Group.Acquire(Required) then FGroup := Group;
      finally
        FGroupWaitMilliseconds := TimingMilliseconds - StartedAt;
      end;
    end;
    try
      FRestored := Load(ACache);
    except
      { A bad, evicted or only partially copied set is a cold start. }
      on E: Exception do
      begin
        Explain(NothingRestored + E.Message);
        ClearFailed := True;
        Clear;
        ClearFailed := False;
      end;
    end;
    if FRestored = 0 then
    begin
      FExternal.Clear;
      FNames.Clear;
      FRead.Clear;
    end;
    { A private follower can compile any additional units but must
      never replace the producer's set. }
    FTrace := (APool = nil) or (FGroup <> nil);
    if FRestored > 0 then
      Report('unit cache: restored ' + IntToStr(FRestored)
        + IfThen(FRestored = 1, ' private unit', ' private units'));
    if not FTrace then
      Explain('unit cache: not stored: another test program stores these units');
  except
    on E: Exception do
    begin
      ReleaseGroup;
      if ClearFailed then raise;
      FTrace := False;
      Report(Bypassed + E.Message);
    end;
  end;
end;

{ -vt reports the backend, actual option files, negative configuration
  probes and external PPUs. The ordinary executable fingerprint already
  covers the project. Remember the extra inputs the compiler observed.
  Unrecognized reads cannot authorize a seed. }
function TLWPTUnitRun.TraceLine(const ALine: string): Boolean;
const
  Compiler = 'Compiler: ';
  ReadOptions = 'Reading options from file ';
  SearchConfig = 'Configfile search: ';
  ReadUnit = 'PPU Loading ';
  Compiling = 'Compiling ';
  { Followed by a resource script or by the program's own .or file. }
  CompilingResource = Compiling + 'resource ';
var
  Path, Entry: string;
  Linked: TLWPTUnitLinks;
begin
  Result := True;
  if StartsStr(Compiler, ALine) then
  begin
    ObserveFile(Copy(ALine, Length(Compiler) + 1, MaxInt));
    FObservedCompiler := True;
  end
  else if StartsStr(ReadOptions, ALine) then
    ObserveFile(Copy(ALine, Length(ReadOptions) + 1, MaxInt))
  else if StartsStr(SearchConfig, ALine) then
    ObserveFile(Copy(ALine, Length(SearchConfig) + 1, MaxInt), True)
  else if StartsStr(ReadUnit, ALine) then
  begin
    Path := ExpandFileName(Copy(ALine, Length(ReadUnit) + 1, MaxInt));
    if PathContains(FDirectory, Path) then
    begin
      FLoaded.Add(Stem(Path));
      Exit;
    end;
    ObserveFile(Path);
    if SameText(ExtractFileName(Path), 'system' + CompiledUnitExtension) then FObservedSystem := True;
  end
  else if StartsStr(Compiling, ALine) then
  begin
    Result := False;
    if StartsStr(CompilingResource, ALine)
       and not MatchText(ExtractFileExt(ALine), UnitSourceExtensions) then Exit;
    Path := ExpandFileName(Copy(ALine, Length(Compiling) + 1, MaxInt));
    if SameFileName(Path, FProgram) then Exit;
    Entry := RememberSource(Path);
    if Entry = '' then
      raise ELWPTError.Create('source outside the unit inventory: ' + Path);
    if not FindLinks(Path, Linked) and FInputs.Traced then
      raise ELWPTError.Create('source outside the dependency graph: ' + Path);
    if not Linked.Objects then FCompiled.Add(Path);
    FLoaded.Add(Stem(Path));
  end
  else if IsFPCIncludeRead(ALine, Path) then ObserveInclude(Path)
  else Result := StartsStr('Using ', ALine) or StartsStr('Searching file ', ALine)
    or StartsStr('Unitsearch: ', ALine) or StartsStr('Path "', ALine)
    or IsFPCIncludeReturn(ALine);
end;

procedure TLWPTUnitRun.Observe(var AOutput: string);
var
  Lines, Kept: TStringList;
  Line: string;
begin
  {$IFDEF INSTALL_TESTING}
  { Exercise the real diagnostic, retry and publication path without
    depending on an FPC bug being present on the test runner. }
  if ((FRestored > 0) and (TestSeamValue('UNIT_INTERNAL_ERROR') = 'warm'))
     or (TestSeamValue('UNIT_INTERNAL_ERROR') = 'always') then
  begin
    AOutput := 'Fatal: Internal error 200611031' + LineEnding;
    Exit;
  end;
  {$ENDIF}
  if not FTrace then Exit;
  Lines := TStringList.Create;
  Kept := TStringList.Create;
  try
    Lines.Text := AOutput;
    for Line in Lines do
      try
        { A diagnostic can begin with a filename such as 'Using Demo'.
          Give the driver's own diagnostic grammar priority. }
        if IsFPCDiagnostic(Line) or not TraceLine(Line) then Kept.Add(Line);
      except
        on E: Exception do
        begin
          if FTrace then Report('unit cache store skipped: ' + E.Message);
          FTrace := False;
          Kept.Add(Line);
        end;
      end;
    AOutput := Kept.Text;
  finally
    Kept.Free;
    Lines.Free;
  end;
end;

procedure TLWPTUnitRun.TraceOverflow;
begin
  { A trace can be much larger than the actual diagnostics. Retry once
    without tracing, keeping the ordinary per-stream limits unchanged. }
  ClearAttempt;
  FTrace := False;
  Report('unit cache: trace exceeded the output limit, retrying without tracing');
end;

function TLWPTUnitRun.Retry(const AResult: TLWPTBuildResult): Boolean;
var
  Diagnostic: TLWPTDiagnostic;
begin
  Result := False;
  if (FRestored = 0) or AResult.Success then Exit;
  for Diagnostic in AResult.Diagnostics do
    if (Diagnostic.Severity = DIAGNOSTIC_ERROR)
       and (SameText(Diagnostic.MessageText, 'Internal error')
       or StartsText('Internal error ', Diagnostic.MessageText)
       or StartsText('Compilation raised exception internally', Diagnostic.MessageText)) then
    begin
      ClearAttempt;
      FCompiled.Clear;
      FLoaded.Clear;
      FNames.Clear;
      FExternal.Clear;
      FRead.Clear;
      FObservedCompiler := False;
      FObservedSystem := False;
      Report('unit cache: compiler internal error, retrying from empty units');
      Exit(True);
    end;
end;

function TLWPTUnitRun.Candidate: TLWPTUnitCandidate;
var
  Files: TLWPTArtifactArray;
  { The units in the directory, and of those the ones to store. }
  Index, Units, Kept: TStringList;
  { Everything this compile can read, and what the stored units read. }
  Copies, Reads: TStringList;
  Side: array of string;
  Entry: TLWPTDirectoryEntry;
  Name, Path, SourceInfo, Tag, Line: string;
  Linked: TLWPTUnitLinks;
  I, First: Integer;

  procedure IncludeFile(const AName: string);
  var
    I: Integer;
  begin
    I := Length(Files);
    SetLength(Files, I + 1);
    Files[I].Kind := UnitSetKind;
    Files[I].Path := FDirectory + '/' + AName;
  end;

  { FPC writes these again for the program each time it links. }
  function BelongsToProgram(const AName: string): Boolean;
  begin
    Result := MatchText(AName, [Stem(FProgram) + '.or', Stem(FProgram) + '.obj', Stem(FProgram) + '.rsj']);
  end;

begin
  Result := Default(TLWPTUnitCandidate);
  { An earlier message already explains a compile without a trace. }
  if not FTrace then Exit;
  if not FObservedCompiler or not FObservedSystem then
  begin
    Result.Skipped := 'the compiler did not report its executable and system unit';
    Exit;
  end;
  { These compile again each time, so they are no reason to store. }
  for I := FCompiled.Count - 1 downto 0 do
    if LeavesResource(FCompiled[I]) then FCompiled.Delete(I);
  if (FCompiled.Count = 0) and not FChanged then
  begin
    { No additions to publish. FPC checked the existing stored set. }
    Result.CheckedExisting := True;
    Exit;
  end;
  Index := TStringList.Create;
  Units := TStringList.Create;
  Kept := TStringList.Create;
  Copies := TStringList.Create;
  Reads := TStringList.Create;
  try
    try
      Index.LineBreak := #10;
      Index.Add(FContext);
      for Name in FExternal do Index.Add('x' + Name);
      Side := nil;
      Copies.AddStrings(FRead);
      for Linked in FInputs.Links do AddReads(Linked, '', Copies);
      RequireDistinctCopies(Copies);
      for Entry in ListDirectoryEntries(FDirectory, '*', faAnyFile or faSymLink) do
      begin
        Name := Entry.Name;
        if EndsText('.o', Name) then Continue;
        if not EndsText(CompiledUnitExtension, Name) then
        begin
          SetLength(Side, Length(Side) + 1);
          Side[High(Side)] := Name;
          Continue;
        end;
        Units.Add(Name);
        SourceInfo := Source(Name);
        if SourceInfo = '' then raise ELWPTError.Create('no source known for unit ' + Name);
        Path := Copy(SourceInfo, UnitSourceDigestLength + 1, MaxInt);
        FindLinks(Path, Linked);
        if Linked.Objects or LeavesResource(Path) then Continue;
        if Kept.Count >= MaxUnits then
          raise ELWPTError.Create('more than ' + IntToStr(MaxUnits) + ' units');
        Kept.Add(Name);
        if (FRestored = 0) and (FCompiled.IndexOf(Path) < 0) then
          raise ELWPTError.Create('the compiler did not report compiling ' + Path);
        First := Reads.Count;
        if FCompiled.IndexOf(Path) >= 0 then AddReads(Linked, Name, Reads)
        else
          for Line in FRead do
            if StartsStr(Name + #1, Line) then Reads.Add(Line);
        for I := First to Reads.Count - 1 do Index.Add(Copy(Reads[I], Length(Name) + 2, MaxInt));
        IncludeFile(Name);
        { Constant-only units can legitimately have no object file. }
        if LongPathFileExists(FDirectory + '/' + ChangeFileExt(Name, '.o')) then
        begin
          Tag := 'p';
          IncludeFile(ChangeFileExt(Name, '.o'));
        end
        else Tag := 'n';
        Index.Add(Tag + Copy(SourceInfo, 1, UnitSourceDigestLength) + Name + #1 + Path);
      end;
      if Kept.Count = 0 then raise ELWPTError.Create('no units');
      { Smart linking or a compiler extension can write more files. Only a
        file that a known unit accounts for is safe to leave out. }
      for Name in Side do
        if IsStringTable(Name, Kept) or CopiesResource(Name, Reads) then
        begin
          IncludeFile(Name);
          Index.Add(SideFileKind + Name);
        end
        else if not BelongsToProgram(Name) and not IsStringTable(Name, Units)
          and not CopiesResource(Name, Copies) then
          raise ELWPTError.Create('unsupported file beside the units: ' + Name);
      if Length(Index.Text) > MaxIndexBytes then
        raise ELWPTError.Create('the unit list is too large');
      AtomicWriteText(FDirectory + '/' + IndexFile, FDirectory, Index);
      IncludeFile(IndexFile);
      Result.Bundle := MakeSiblingTmpPath(FDirectory, 'compiled');
      WriteTestArtifactSet(FDirectory, Result.Bundle, Files);
      Result.Fingerprint := FContext;
    except
      on E: Exception do
      begin
        Result := Default(TLWPTUnitCandidate);
        Result.Skipped := E.Message;
      end;
    end;
  finally
    Reads.Free;
    Copies.Free;
    Kept.Free;
    Units.Free;
    Index.Free;
  end;
end;

{ A plan can give a worker a private compile, never permission to
  replace the producer's set. Tell the group about new units only
  after the shared store has accepted them. }
procedure TLWPTUnitRun.PublishUnits(const ACache: TLWPTBuildCache; var AOutput, ADetails: string);
var
  Units: TLWPTUnitCandidate;
begin
  if FGroup = nil then Exit;
  Units := Candidate;
  if Units.CheckedExisting then
  begin
    Ready;
    Exit;
  end;
  if StoreUnitCandidate(ACache, Units, AOutput, ADetails) then Ready
  else if Units.Fingerprint <> '' then ReleaseGroup(True);
end;

function StoreUnitCandidate(const ACache: TLWPTBuildCache;
  const ACandidate: TLWPTUnitCandidate; var AOutput, ADetails: string): Boolean;
var
  Reason: string;
begin
  Result := False;
  if ACandidate.Skipped <> '' then
    ADetails := ADetails + 'unit cache: not stored: ' + ACandidate.Skipped + LineEnding;
  if (ACache = nil) or (ACandidate.Fingerprint = '') then Exit;
  Reason := 'the shared cache did not admit the unit set';
  try
    Result := ACache.Store(ACandidate.Fingerprint, ACandidate.Bundle, UnitSetKind);
  except
    { Successful compilation and publication never depend on this cache. }
    on E: Exception do Reason := E.Message;
  end;
  if not Result then
    AOutput := AOutput + 'unit cache: store skipped: ' + Reason + LineEnding;
end;

end.

{ LWPT.DependencyGraph — advisory local source reads in compiler search
  order. A query owns its directory and token caches. An entry owns its
  resolution, because the same name can mean two files in one invocation. }
unit LWPT.DependencyGraph;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,

  LWPT.Analysis.Pascal,
  LWPT.Analysis.References,
  LWPT.Core,
  LWPT.UnitView;

const
  UnitSourceExtensions: array[0..2] of string = ('.pp', '.pas', '.p');
  IncludeExtensions: array[0..2] of string = (INCLUDE_EXTENSION, '.pp', '.pas');
  CompiledUnitExtension = '.ppu';

type
  TLWPTDependencyInputs = record
    Kind, Name, Entry, EntryPath, Profile, Uncertain: string;
    Configurations, CompilerInputs, Prerequisites, Generated: TStringArray;
    ForwardingPaths, CompilerDirectories: TStringArray;
    { Only the cache supplies paths from the implicit FPC configuration.
      They may include several mutually exclusive branches. }
    DefaultUnits, DefaultIncludes: TStringArray;
    UnitScopes, AutoUnits: TStringArray;
    View: TLWPTUnitView;
    UnitMacros: TLWPTUnitMacros;
    { A fingerprint can delegate uncertain inputs to FPC. Other callers
      still report an unreadable source as an error. }
    ForFingerprint, AssumedTarget: Boolean;
  end;

  TLWPTDependencyEdge = record
    Source, Resolved: string;
    Reference: TLWPTReference;
    { Directories checked, through the first match, in priority order. }
    Searched: TStringArray;
    { Watch explicit paths and missing adjacent includes, even outside the
      search roots. A later save can repair a previously failed lookup. }
    Candidates: TStringArray;
    ExplicitPath: Boolean;
    { An ordinary .p lookup depends on the compiler mode. A selected
      platform variant has an explicit forwarding file instead. }
    ModeSpecificUnit: Boolean;
  end;
  { A unit or program with everything FPC compiles into it, or copies
    beside it, from its own source and all the includes it reads. }
  TLWPTDependencyModule = record
    Path: string;
    Includes, LinkedObjects, LinkedResources: TStringArray;
  end;
  TLWPTDependencyGraph = record
    {$IFDEF INSTALL_TESTING}
    UnitLookupsForTesting: Integer;
    {$ENDIF}
    Inputs: TLWPTDependencyInputs;
    Files, Uncertainties, LinkedObjects, LinkedResources, LinkedLibraries,
      Substitutions, UnitScopes: TStringArray;
    { Why a result of this entry cannot be reused, with its location. }
    Problems: TStringArray;
    UnitMacros: TLWPTUnitMacros;
    TraceFailed, Aliases, ChangesSearchPath, UnverifiedLink, UsesDefaultSource: Boolean;
    Edges: array of TLWPTDependencyEdge;
    { Only a fingerprint asks for these. }
    Modules: array of TLWPTDependencyModule;
  end;
  TLWPTDependencyGraphs = array of TLWPTDependencyGraph;

  TLWPTDependencyIndex = class
  private
    FDirectories, FSources, FContents, FSearches: TStringList;
    FRoot: string;
    FDefines: TStringArray;
    function Display(const AFull: string): string;
    function FileName(const APath: string; const ACaseFallback: Boolean = True): string;
    function Content(const APath: string): string;
    function SearchIdentity(const AIncludes: TStringArray): Integer;
  public
    constructor Create(const ADefines: TStringArray);
    destructor Destroy; override;
    function Trace(const AInputs: TLWPTDependencyInputs): TLWPTDependencyGraph;
  end;

function DependencyPath(const APath: string): string;
{ PATH:LINE, or only the path when no line is known. }
function SourceLocation(const APath: string; const ALine: Integer): string;
function EffectiveIncludeName(const ASource, AName: string): string;
{ The names that FPC tries for one operand along the entire path, in turn. }
function IncludeNames(const AName: string): LWPT.Core.TStringArray;
function IncludeSpellings(const AName: string): LWPT.Core.TStringArray;
function HasPathAlias(const APath: string): Boolean;

implementation

uses
  SysUtils,

  LWPT.BuildSession,
  LWPT.UnitVariants;

const
  { Includes read just to follow the mode of one source. }
  MaxModeIncludes = 1000;

type
  TLWPTCachedReferences = class
  public
    Value: TLWPTSourceReferences;
  end;
  TLWPTCachedContent = class
  public
    Value: string;
  end;

  TLWPTDependencyVisit = record
    Path: string;
    Fragment, IsInclude: Boolean;
    Comments: TLWPTPascalCommentMode;
    Parent: Integer;
  end;

  TLWPTDependencyTrace = class
  private
    FIndex: TLWPTDependencyIndex;
    FFiles, FVisited, FWarnings, FUnitEdges, FIncludeEdges, FModules: TStringList;
    { What each file itself links, as in TLWPTDependencyModule. }
    FLinks: array of TLWPTDependencyModule;
    FUnits, FIncludes: LWPT.Core.TStringArray;
    FQueue: array of TLWPTDependencyVisit;
    FCount, FEdges, FCurrent, FSearch, FModeIncludes: Integer;
    FModePaths: array[0..MaxModeIncludeDepth] of string;
    { Looking up an include for its mode does not make it an input. }
    FReadingMode, FDefaultFound: Boolean;
    FGraph: TLWPTDependencyGraph;
    function ReadInclude(const AFrom, AName: string; const ADepth: Integer;
      const AConditional: Boolean; out APath, AContents: string): TLWPTPascalIncludeResult;
    function References(const AVisit: TLWPTDependencyVisit): TLWPTSourceReferences;
    function Comments(const ARef: TLWPTReference): TLWPTPascalCommentMode;
    procedure InspectAlias(const APath: string);
    procedure Warn(const AMessage: string);
    procedure Problem(const AFrom: string; const ALine: Integer; const AReason: string);
    function RepeatsAncestor(const AVisit: TLWPTDependencyVisit): Boolean;
    procedure Enqueue(const APath: string; const AFragment, AInclude: Boolean;
      const AComments: TLWPTPascalCommentMode);
    function Find(var AEdge: TLWPTDependencyEdge; const ADir, AName: string): string;
    procedure TraceDefault(var AEdge: TLWPTDependencyEdge; const ADir, AName: string;
      var AFirst: string);
    function FindUnit(var AEdge: TLWPTDependencyEdge): string;
    function FindInclude(var AEdge: TLWPTDependencyEdge; const AFrom: string): string;
    function Follow(const AFrom: string; const ARef: TLWPTReference): Boolean;
    function FollowUnit(const AFrom: string; const ARef: TLWPTReference): Boolean;
    procedure FollowMacros(const AFrom: string; const ARef: TLWPTReference);
    procedure Visit(const AVisit: TLWPTDependencyVisit);
    procedure RememberLinks(const APath: string; const ARefs: TLWPTSourceReferences);
    procedure DescribeModules;
  public
    constructor Create(const AIndex: TLWPTDependencyIndex);
    destructor Destroy; override;
    function Run(const AInputs: TLWPTDependencyInputs): TLWPTDependencyGraph;
  end;

function RelativeTo(const ARoot, AFull: string): string;
begin
  {$IFNDEF MSWINDOWS}
  if not IsWellFormedTreePath(AFull) then
    raise ELWPTError.Create('dependency path is not valid UTF-8: ' + EscapeTreePath(AFull));
  {$ENDIF}
  if IncludeTrailingPathDelimiter(AFull) = ARoot then Exit('.');
  Result := ProjectRelativePath(ARoot, AFull);
  if Result = '' then Result := '.';
end;

function DependencyPath(const APath: string): string;
begin
  if APath = '' then Exit('');
  Result := RelativeTo(IncludeTrailingPathDelimiter(GetCurrentDir), ExpandFileName(APath));
end;

function SourceLocation(const APath: string; const ALine: Integer): string;
begin
  Result := APath;
  if ALine > 0 then Result := Result + ':' + IntToStr(ALine);
end;

function TLWPTDependencyIndex.Display(const AFull: string): string;
begin
  Result := RelativeTo(FRoot, AFull);
end;

function HasPathAlias(const APath: string): Boolean;
var
  Path, Parent, Root: string;
begin
  Root := ExcludeTrailingPathDelimiter(GetCurrentDir);
  Path := ExcludeTrailingPathDelimiter(ExpandFileName(APath));
  if HasMultipleFileLinks(Path) then Exit(True);
  while (Path <> '') and (Path <> Root) do
  begin
    if IsDirSymlinkOrJunction(Path) then Exit(True);
    Parent := ExtractFileDir(Path);
    if Parent = Path then Break;
    Path := Parent;
  end;
  Result := False;
end;

function SortedNames: TStringList;
begin
  Result := TStringList.Create;
  Result.CaseSensitive := True;
  Result.Duplicates := dupIgnore;
  Result.Sorted := True;
end;

procedure AppendUnique(var AValues: LWPT.Core.TStringArray; const AValue: string);
var
  I: Integer;
begin
  if AValue = '' then Exit;
  for I := 0 to High(AValues) do
    if AValues[I] = AValue then Exit;
  I := Length(AValues);
  SetLength(AValues, I + 1);
  AValues[I] := AValue;
end;

function Strings(const AList: TStrings): LWPT.Core.TStringArray;
var
  I: Integer;
begin
  Result := nil;
  SetLength(Result, AList.Count);
  for I := 0 to AList.Count - 1 do Result[I] := AList[I];
end;

constructor TLWPTDependencyIndex.Create(const ADefines: LWPT.Core.TStringArray);
begin
  inherited Create;
  FRoot := IncludeTrailingPathDelimiter(GetCurrentDir);
  FDefines := ADefines;
  FDirectories := SortedNames;
  FDirectories.OwnsObjects := True;
  FSources := SortedNames;
  FSources.OwnsObjects := True;
  FContents := SortedNames;
  FContents.OwnsObjects := True;
  FSearches := SortedNames;
end;

destructor TLWPTDependencyIndex.Destroy;
begin
  FDirectories.Free;
  FSources.Free;
  FContents.Free;
  FSearches.Free;
  inherited Destroy;
end;

function TLWPTDependencyIndex.FileName(const APath: string; const ACaseFallback: Boolean): string;
var
  Directory, Name: string;
  Entries: TLWPTDirectoryEntries;
  Names: TStringList;
  I: Integer;
begin
  Result := '';
  Directory := ExtractFileDir(APath);
  Name := ExtractFileName(APath);
  if Name = '' then Exit;
  if FDirectories.Find(Directory, I) then
    Names := TStringList(FDirectories.Objects[I])
  else
  begin
    Names := SortedNames;
    FDirectories.AddObject(Directory, Names);
    {$IFDEF MSWINDOWS}
    Names.CaseSensitive := False;
    {$ENDIF}
    if LongPathDirectoryExists(Directory) then
    begin
      Entries := ListDirectoryEntries(Directory, '*', faAnyFile or faSymLink);
      for I := 0 to High(Entries) do
        if (Entries[I].Attr and faDirectory) = 0 then Names.Add(Entries[I].Name);
    end;
  end;
  if Names.Find(Name, I) or (ACaseFallback and
    (Names.Find(LowerCase(Name), I) or Names.Find(UpperCase(Name), I))) then
    Exit(IncludeTrailingPathDelimiter(Directory) + Names[I]);
  {$IFDEF DARWIN}
  if LongPathFileExists(APath) then
    for I := 0 to Names.Count - 1 do
      if SameText(Name, Names[I]) then
        Exit(IncludeTrailingPathDelimiter(Directory) + Names[I]);
  {$ENDIF}
end;

{ The same file can be read in more than one comment mode. }
function ParseKey(const AVisit: TLWPTDependencyVisit): string;
begin
  Result := Char(1 + Ord(AVisit.Fragment) + Ord(AVisit.IsInclude) * 2
    + Ord(AVisit.Comments.Flat) * 4 + Ord(AVisit.Comments.Uncertain) * 8
    + Ord(AVisit.Comments.FPCUnknown) * 16 + Ord(AVisit.Comments.MixedEnds) * 32
    + Ord(AVisit.Comments.MultilineStrings) * 64)
    + Char(1 + Ord(AVisit.Comments.Header)) + AVisit.Path;
end;

function TLWPTDependencyIndex.SearchIdentity(const AIncludes: LWPT.Core.TStringArray): Integer;
var
  Directory, Key: string;
begin
  Key := '';
  for Directory in AIncludes do Key := Key + Directory + #0;
  if not FSearches.Find(Key, Result) then
    Result := FSearches.AddObject(Key, TObject(PtrInt(FSearches.Count)));
  Result := PtrInt(FSearches.Objects[Result]);
end;

function TLWPTDependencyIndex.Content(const APath: string): string;
var
  Index: Integer;
  Cache: TLWPTCachedContent;
begin
  if FContents.Find(APath, Index) then
    Exit(TLWPTCachedContent(FContents.Objects[Index]).Value);
  if CaptureInputFile(FRoot, APath, Result) = 'missing' then
    raise ELWPTError.CreateFmt('source file "%s" is missing', [DependencyPath(APath)]);
  Cache := TLWPTCachedContent.Create;
  Cache.Value := Result;
  FContents.AddObject(APath, Cache);
end;

{ An include can set the mode for the text after it. Follow the file FPC
  would read. If the search does not settle on one, the mode is unknown. }
function TLWPTDependencyTrace.ReadInclude(const AFrom, AName: string; const ADepth: Integer;
  const AConditional: Boolean; out APath, AContents: string): TLWPTPascalIncludeResult;
var
  Edge: TLWPTDependencyEdge;
  Full: string;
  I: Integer;
begin
  Result := irUnknown;
  Inc(FModeIncludes);
  if (ADepth = MaxModeIncludeDepth) or (FModeIncludes > MaxModeIncludes)
    or not IsWellFormedTreePath(AName) then Exit;
  Edge := Default(TLWPTDependencyEdge);
  Edge.Source := AFrom;
  Edge.Reference.Kind := rkInclude;
  Edge.Reference.Name := AName;
  FDefaultFound := False;
  FReadingMode := True;
  try
    Full := FindInclude(Edge, FModePaths[ADepth]);
  finally
    FReadingMode := False;
  end;
  if (Full = '') or FDefaultFound then Exit;
  for I := 0 to ADepth do
    if SameFileName(FModePaths[I], Full) then Exit;
  try
    AContents := FIndex.Content(Full);
  except
    on ELWPTError do Exit;
  end;
  if ADepth < MaxModeIncludeDepth then FModePaths[ADepth + 1] := Full;
  APath := FIndex.Display(Full);
  Result := irRead;
end;

function TLWPTDependencyTrace.References(const AVisit: TLWPTDependencyVisit): TLWPTSourceReferences;
var
  Key: string;
  Index: Integer;
  Cache: TLWPTCachedReferences;
  Defines: LWPT.Core.TStringArray;
begin
  { Another entry can find a different include for the same directive. }
  Key := IntToStr(FSearch) + ParseKey(AVisit);
  if FIndex.FSources.Find(Key, Index) then
    Exit(TLWPTCachedReferences(FIndex.FSources.Objects[Index]).Value);
  if AVisit.IsInclude then Defines := nil else Defines := FIndex.FDefines;
  FModePaths[0] := AVisit.Path;
  FModeIncludes := 0;
  Result := SourceReferences(FIndex.Content(AVisit.Path), FIndex.Display(AVisit.Path), Defines,
    AVisit.Fragment, AVisit.Comments, ReadInclude);
  Cache := TLWPTCachedReferences.Create;
  Cache.Value := Result;
  FIndex.FSources.AddObject(Key, Cache);
end;

constructor TLWPTDependencyTrace.Create(const AIndex: TLWPTDependencyIndex);
begin
  inherited Create;
  FIndex := AIndex;
  FFiles := SortedNames;
  FVisited := SortedNames;
  FWarnings := SortedNames;
  FUnitEdges := SortedNames;
  FIncludeEdges := SortedNames;
  FModules := SortedNames;
end;

destructor TLWPTDependencyTrace.Destroy;
begin
  FModules.Free;
  FIncludeEdges.Free;
  FUnitEdges.Free;
  FWarnings.Free;
  FVisited.Free;
  FFiles.Free;
  inherited Destroy;
end;

procedure TLWPTDependencyTrace.Warn(const AMessage: string);
begin
  if IsWellFormedTreePath(AMessage) then FWarnings.Add(AMessage)
  else FWarnings.Add(EscapeTreePath(AMessage));
end;

procedure TLWPTDependencyTrace.Problem(const AFrom: string; const ALine: Integer;
  const AReason: string);
begin
  AppendUnique(FGraph.Problems, SourceLocation(FIndex.Display(AFrom), ALine) + ': ' + AReason);
end;

function TLWPTDependencyTrace.RepeatsAncestor(const AVisit: TLWPTDependencyVisit): Boolean;
var
  Ancestor: Integer;
  Visit: TLWPTDependencyVisit;
begin
  Ancestor := FCurrent;
  while Ancestor >= 0 do
  begin
    Visit := FQueue[Ancestor];
    if (AVisit.Fragment = Visit.Fragment) and (AVisit.IsInclude = Visit.IsInclude)
      { The same path with another mode is an ordinary guarded cycle. }
      and (AVisit.Path <> Visit.Path)
      and PathsReferToSameObject(AVisit.Path, Visit.Path)
      and PathsReferToSameObject(ExtractFileDir(AVisit.Path), ExtractFileDir(Visit.Path)) then
      Exit(True);
    Ancestor := Visit.Parent;
  end;
  Result := False;
end;

{ Every unit starts over in the mode that the options set. }
function TLWPTDependencyTrace.Comments(const ARef: TLWPTReference): TLWPTPascalCommentMode;
begin
  if ARef.Kind = rkInclude then Result := ARef.Comments
  else Result := FGraph.Inputs.View.Search.Comments;
end;

procedure TLWPTDependencyTrace.InspectAlias(const APath: string);
begin
  if FReadingMode or FGraph.Aliases or (APath = '') or not HasPathAlias(APath) then Exit;
  FGraph.Aliases := True;
  Warn(FIndex.Display(ExpandFileName(APath)) + ': filesystem alias');
end;

procedure TLWPTDependencyTrace.Enqueue(const APath: string; const AFragment, AInclude: Boolean;
  const AComments: TLWPTPascalCommentMode);
var
  Key: string;
  Visit: TLWPTDependencyVisit;
begin
  Visit.Path := APath;
  Visit.Fragment := AFragment;
  Visit.IsInclude := AInclude;
  Visit.Comments := AComments;
  Visit.Parent := FCurrent;
  Key := ParseKey(Visit);
  if FVisited.IndexOf(Key) >= 0 then Exit;
  { Keep distinct spellings for relative includes and flag filesystem aliases. }
  InspectAlias(APath);
  FVisited.Add(Key);
  if not AInclude then FModules.Add(FIndex.Display(APath));
  FFiles.Add(FIndex.Display(APath));
  { Two names for a file can have different relative includes. Stop
    only if both the source and its directory recur on this branch. }
  if RepeatsAncestor(Visit) then
  begin
    Warn(FIndex.Display(APath) + ': filesystem alias cycle');
    Exit;
  end;
  if FCount = Length(FQueue) then SetLength(FQueue, FCount * 2 + 16);
  FQueue[FCount] := Visit;
  Inc(FCount);
end;

function TLWPTDependencyTrace.Find(var AEdge: TLWPTDependencyEdge; const ADir, AName: string): string;
var
  Path: string;
begin
  if (Pos('/', AName) = 0) and (Pos('\', AName) = 0) and (Pos(':', AName) = 0) then
    Path := IncludeTrailingPathDelimiter(ADir) + AName
  else
  begin
    Path := ResolveStoragePath(ADir, NativePath(AName));
    AEdge.ExplicitPath := True;
    AppendUnique(AEdge.Candidates, FIndex.Display(Path));
    InspectAlias(ExtractFileDir(Path));
  end;
  AppendUnique(AEdge.Searched, FIndex.Display(ExtractFileDir(Path)));
  { Include spellings already cover the entire operand, so a second
    fallback here could select a file FPC would not find. }
  Result := FIndex.FileName(Path, AEdge.Reference.Kind <> rkInclude);
end;

{ FPC evaluates its configuration using compiler-defined symbols. A
  match in an inactive branch must not hide an input in the active one.
  Follow every matching source when only the defaults can supply it. }
procedure TLWPTDependencyTrace.TraceDefault(var AEdge: TLWPTDependencyEdge;
  const ADir, AName: string; var AFirst: string);
var
  Path: string;
begin
  Path := Find(AEdge, ADir, AName);
  if Path = '' then Exit;
  if AFirst = '' then AFirst := Path;
  if FReadingMode then
  begin
    FDefaultFound := True;
    Exit;
  end;
  FGraph.UsesDefaultSource := True;
  Enqueue(Path, AEdge.Reference.InUses, AEdge.Reference.Kind = rkInclude, Comments(AEdge.Reference));
end;

function TLWPTDependencyTrace.FindUnit(var AEdge: TLWPTDependencyEdge): string;
var
  I: Integer;
  Directory, Ext, Name: string;
  View: ^TLWPTUnitView;
  Paths: LWPT.Core.TStringArray;
begin
  {$IFDEF INSTALL_TESTING}
  Inc(FGraph.UnitLookupsForTesting);
  {$ENDIF}
  Name := AEdge.Reference.Name;
  for Directory in FUnits do
  begin
    Result := FIndex.FileName(IncludeTrailingPathDelimiter(Directory) + Name + CompiledUnitExtension);
    if Result <> '' then
    begin
      AppendUnique(FGraph.Inputs.CompilerInputs, FIndex.Display(Result));
      Warn('precompiled unit in search path: ' + FIndex.Display(Result));
      Break;
    end;
  end;
  { FPC still tries .pp before .pas for the explicit file in a uses
    clause. Its location is relative to the compiler working directory. }
  if AEdge.Reference.ExplicitPath <> '' then
  begin
    for Ext in UnitSourceExtensions do
    begin
      Result := Find(AEdge, GetCurrentDir,
        ChangeFileExt(AEdge.Reference.ExplicitPath, Ext));
      if Result <> '' then Exit;
    end;
    Warn(AEdge.Source + ': explicit unit path not found: '
      + AEdge.Reference.ExplicitPath);
  end;
  View := @FGraph.Inputs.View;
  for I := 0 to High(View^.Families) do
    if SameText(Name, View^.Families[I].Name) then
    begin
      { The staged forwarding file precedes ordinary response options.
        Record the directories that decided the family winner. }
      Paths := FGraph.Inputs.ForwardingPaths;
      if Length(Paths) = 0 then Paths := View^.Paths;
      for Directory in Paths do
      begin
        if ExpandFileName(Directory) = View^.Families[I].Directory then Break;
        AppendUnique(AEdge.Searched, DependencyPath(Directory));
      end;
      Exit(Find(AEdge, View^.Families[I].Directory, View^.Selection[I]));
    end;
  for Directory in FUnits do
  begin
    for Ext in UnitSourceExtensions do
    begin
      Result := Find(AEdge, Directory, Name + Ext);
      if Result <> '' then
      begin
        AEdge.ModeSpecificUnit := Ext = '.p';
        Exit;
      end;
    end;
  end;
  Result := '';
  for Directory in FGraph.Inputs.DefaultUnits do
    for Ext in UnitSourceExtensions do TraceDefault(AEdge, Directory, Name + Ext, Result);
end;

function EffectiveIncludeName(const ASource, AName: string): string;
begin
  Result := NativePath(StringReplace(AName, '\', '/', [rfReplaceAll]));
  if Copy(ExtractFileName(Result), 1, 1) = '*' then
    Result := ExtractFilePath(Result) + ChangeFileExt(ExtractFileName(ASource),
      ExtractFileExt(Result));
end;

function IncludeNames(const AName: string): LWPT.Core.TStringArray;
var
  Ext: string;
begin
  { FPC tries the literal name before inferring an extension. A final dot
    also requests the extensionless file. }
  Result := nil;
  AppendUnique(Result, AName);
  if ExtractFileExt(AName) = '' then
    for Ext in IncludeExtensions do AppendUnique(Result, AName + Ext)
  else if (ExtractFileExt(AName) = '.') and (Length(ExtractFileName(AName)) > 1) then
    AppendUnique(Result, Copy(AName, 1, Length(AName) - 1));
end;

function IncludeSpellings(const AName: string): LWPT.Core.TStringArray;
var
  Prefix, Name: string;
begin
  { For an absolute path FPC varies just the file name. For a relative
    path it tries the entire operand, leaving the source directory alone. }
  Result := nil;
  if AName = '' then Exit;
  Prefix := '';
  Name := AName;
  if (Name[1] = PathDelim) or (ExtractFileDrive(Name) <> '') then
  begin
    Prefix := ExtractFilePath(Name);
    Name := ExtractFileName(Name);
  end;
  AppendUnique(Result, AName);
  AppendUnique(Result, Prefix + LowerCase(Name));
  AppendUnique(Result, Prefix + UpperCase(Name));
end;

function TLWPTDependencyTrace.FindInclude(var AEdge: TLWPTDependencyEdge; const AFrom: string): string;
var
  Name, Local, Fallback: string;

  function Lookup(const AName: string): string;
  var
    Directory, Spelling: string;
    Spellings: LWPT.Core.TStringArray;
  begin
    Result := '';
    Spellings := IncludeSpellings(AName);
    for Spelling in Spellings do
    begin
      Result := Find(AEdge, Local, Spelling);
      if Result <> '' then Exit;
    end;
    if not AEdge.ExplicitPath then
      AppendUnique(AEdge.Candidates, FIndex.Display(IncludeTrailingPathDelimiter(Local) + AName));
    for Directory in FIncludes do
      for Spelling in Spellings do
      begin
        Result := Find(AEdge, Directory, Spelling);
        if Result <> '' then Exit;
      end;
    for Directory in FGraph.Inputs.DefaultIncludes do
      for Spelling in Spellings do TraceDefault(AEdge, Directory, Spelling, Fallback);
  end;

begin
  Result := '';
  Name := EffectiveIncludeName(AEdge.Source, AEdge.Reference.Name);
  if Name = '' then Exit;
  Local := ExtractFileDir(AFrom);
  Fallback := '';
  for Name in IncludeNames(Name) do
  begin
    Result := Lookup(Name);
    if Result <> '' then Exit;
  end;
  Result := Fallback;
end;

function TLWPTDependencyTrace.Follow(const AFrom: string; const ARef: TLWPTReference): Boolean;
var
  Edge: TLWPTDependencyEdge;
  Full, Key: string;
  I: Integer;
begin
  if not IsWellFormedTreePath(ARef.Name) or ((ARef.ExplicitPath <> '')
    and not IsWellFormedTreePath(ARef.ExplicitPath)) then
  begin
    FGraph.TraceFailed := True;
    Warn(FIndex.Display(AFrom) + ': invalid reference spelling');
    Problem(AFrom, ARef.Line, 'invalid reference spelling');
    Exit(False);
  end;
  { A bare unit name has the same search order throughout this entry.
    Keep every importing edge, including its own spelling and line. An
    include starts beside its caller and an explicit path can differ. }
  if (ARef.Kind = rkUnit) and (ARef.ExplicitPath = '') and FUnitEdges.Find(ARef.Name, I) then
  begin
    Edge := FGraph.Edges[PtrInt(FUnitEdges.Objects[I])];
    Edge.Source := FIndex.Display(AFrom);
    Edge.Reference := ARef;
  end
  else
  begin
    Edge := Default(TLWPTDependencyEdge);
    Edge.Source := FIndex.Display(AFrom);
    Edge.Reference := ARef;
    if ARef.Kind = rkUnit then
    begin
      Full := FindUnit(Edge);
      if ARef.ExplicitPath = '' then FUnitEdges.AddObject(ARef.Name, TObject(PtrInt(FEdges)));
    end
    else Full := FindInclude(Edge, AFrom);
    if Full <> '' then
    begin
      Edge.Resolved := FIndex.Display(Full);
      Enqueue(Full, ARef.InUses, ARef.Kind = rkInclude, Comments(ARef));
    end
    else if ARef.Kind = rkInclude then
      Warn(Edge.Source + ': unresolved include "' + ARef.Name + '"');
  end;
  if Edge.ModeSpecificUnit then
    Warn(Edge.Source + ': mode-specific .p unit');
  Result := Edge.Resolved <> '';
  { An include read again in another mode mostly names the same files. }
  if (FCurrent >= 0) and FQueue[FCurrent].IsInclude then
  begin
    Key := Format('%d:%d:%d:%d:%s'#0'%s'#0'%s', [Ord(ARef.Kind), Ord(ARef.InUses), ARef.Line,
      Length(ARef.Name), ARef.Name, ARef.ExplicitPath, AFrom]);
    if FIncludeEdges.IndexOf(Key) >= 0 then Exit;
    FIncludeEdges.Add(Key);
  end;
  if FEdges = Length(FGraph.Edges) then SetLength(FGraph.Edges, 16 + FEdges * 2);
  FGraph.Edges[FEdges] := Edge;
  Inc(FEdges);
end;

{ -FN or a NAMESPACES directive can supply a missing prefix. Check all spellings, as a scope
  can come from a branch whose condition only FPC can evaluate. }
function TLWPTDependencyTrace.FollowUnit(const AFrom: string; const ARef: TLWPTReference): Boolean;
var
  Scope: string;
  Scoped: TLWPTReference;
begin
  Result := Follow(AFrom, ARef);
  if ARef.ExplicitPath <> '' then Exit;
  for Scope in FGraph.Inputs.UnitScopes do
  begin
    Scoped := ARef;
    Scoped.Name := Scope + '.' + ARef.Name;
    if Follow(AFrom, Scoped) then Result := True;
  end;
end;

{ The definition can come from an option or another file. Follow both
  spellings of a whole unit name. A macro chain or a replacement inside
  a dotted name needs a real preprocessor. }
procedure TLWPTDependencyTrace.FollowMacros(const AFrom: string; const ARef: TLWPTReference);
var
  Possible: TLWPTReference;
  Macro, Other: TLWPTUnitMacro;

  procedure Untraceable;
  begin
    FGraph.TraceFailed := True;
    Problem(AFrom, ARef.Line, 'cannot follow macro "' + Macro.Name + '" in unit name "'
      + ARef.Name + '"');
  end;

begin
  for Macro in FGraph.Inputs.UnitMacros do
    if SameText(ARef.Name, Macro.Name) and (ARef.ExplicitPath = '') then
    begin
      for Other in FGraph.Inputs.UnitMacros do
        if SameText(Macro.Replacement, Other.Name) then Untraceable;
      Possible := ARef;
      Possible.Name := Macro.Replacement;
      if not FollowUnit(AFrom, Possible) then Untraceable;
    end
    else if Pos('.' + UpperCase(Macro.Name) + '.', '.' + UpperCase(ARef.Name) + '.') > 0 then
      Untraceable;
end;

procedure TLWPTDependencyTrace.RememberLinks(const APath: string;
  const ARefs: TLWPTSourceReferences);
var
  Name: string;
  I: Integer;
begin
  if (Length(ARefs.LinkedObjects) = 0) and (Length(ARefs.LinkedResources) = 0) then Exit;
  I := 0;
  while (I < Length(FLinks)) and (FLinks[I].Path <> APath) do Inc(I);
  if I = Length(FLinks) then
  begin
    SetLength(FLinks, I + 1);
    FLinks[I].Path := APath;
  end;
  for Name in ARefs.LinkedObjects do AppendUnique(FLinks[I].LinkedObjects, Name);
  for Name in ARefs.LinkedResources do AppendUnique(FLinks[I].LinkedResources, Name);
end;

{ An include belongs to every module that reaches it. Its directives act
  on that module, not on the include. }
procedure TLWPTDependencyTrace.DescribeModules;
var
  Includes: TStringList;
  Edge: TLWPTDependencyEdge;
  Link: TLWPTDependencyModule;
  Module: ^TLWPTDependencyModule;
  Name: string;
  I, Next: Integer;

  procedure Add(const ASource: string);
  var
    At: Integer;
    Prefix: string;
  begin
    Prefix := ASource + #0;
    Includes.Find(Prefix, At);
    while (At < Includes.Count) and (Copy(Includes[At], 1, Length(Prefix)) = Prefix) do
    begin
      AppendUnique(Module^.Includes, Copy(Includes[At], Length(Prefix) + 1, MaxInt));
      Inc(At);
    end;
    for Link in FLinks do
      if Link.Path = ASource then
      begin
        for Name in Link.LinkedObjects do AppendUnique(Module^.LinkedObjects, Name);
        for Name in Link.LinkedResources do AppendUnique(Module^.LinkedResources, Name);
      end;
  end;

begin
  SetLength(FGraph.Modules, FModules.Count);
  Includes := SortedNames;
  try
    for Edge in FGraph.Edges do
      if (Edge.Reference.Kind = rkInclude) and (Edge.Resolved <> '') then
        Includes.Add(Edge.Source + #0 + Edge.Resolved);
    for I := 0 to FModules.Count - 1 do
    begin
      Module := @FGraph.Modules[I];
      Module^.Path := FModules[I];
      Add(Module^.Path);
      Next := 0;
      while Next < Length(Module^.Includes) do
      begin
        Add(Module^.Includes[Next]);
        Inc(Next);
      end;
    end;
  finally
    Includes.Free;
  end;
end;

procedure TLWPTDependencyTrace.Visit(const AVisit: TLWPTDependencyVisit);
var
  Refs: TLWPTSourceReferences;
  Ref: TLWPTReference;
  Macro: TLWPTUnitMacro;
  Trouble: TLWPTReferenceProblem;
  Name: string;
begin
  try
    Refs := References(AVisit);
  except
    on E: ELWPTError do
    begin
      { A configuration or the source can name files in inactive branches.
        An unreadable candidate prevents reuse. FPC decides if it is needed. }
      if not FGraph.Inputs.ForFingerprint and not (E is ELWPTPascalAnalysisError) then raise;
      FGraph.TraceFailed := True;
      Warn(E.Message);
      { The message already names the file and position. }
      AppendUnique(FGraph.Problems, E.Message);
      Exit;
    end;
  end;
  if Refs.ChangesSearchPath then FGraph.ChangesSearchPath := True;
  if Refs.Incomplete then FGraph.TraceFailed := True;
  if Refs.UnverifiedLink then FGraph.UnverifiedLink := True;
  for Trouble in Refs.Problems do Problem(AVisit.Path, Trouble.Line, Trouble.Reason);
  RememberLinks(FIndex.Display(AVisit.Path), Refs);
  for Name in Refs.LinkedObjects do AppendUnique(FGraph.LinkedObjects, Name);
  for Name in Refs.LinkedResources do AppendUnique(FGraph.LinkedResources, Name);
  for Name in Refs.LinkedLibraries do AppendUnique(FGraph.LinkedLibraries, Name);
  for Name in Refs.Substitutions do AppendUnique(FGraph.Substitutions, Name);
  for Name in Refs.UnitScopes do AppendUnique(FGraph.UnitScopes, Name);
  if Refs.Uncertain <> '' then
    Warn(DependencyPath(AVisit.Path) + ': ' + Refs.Uncertain);
  for Macro in Refs.UnitMacros do
  begin
    SetLength(FGraph.UnitMacros, Length(FGraph.UnitMacros) + 1);
    FGraph.UnitMacros[High(FGraph.UnitMacros)] := Macro;
  end;
  for Ref in Refs.Items do
    if Ref.Kind = rkUnit then
    begin
      FollowUnit(AVisit.Path, Ref);
      if Length(FGraph.Inputs.UnitMacros) > 0 then FollowMacros(AVisit.Path, Ref);
    end
    else Follow(AVisit.Path, Ref);
end;

function TLWPTDependencyTrace.Run(const AInputs: TLWPTDependencyInputs): TLWPTDependencyGraph;
var
  Path: string;
  Current: TLWPTDependencyVisit;
  AutoUnit: TLWPTReference;
  Next: Integer;
begin
  FGraph.Inputs := AInputs;
  if AInputs.View.Search.DynamicLink then
    Warn('dynamic link search path');
  if AInputs.View.Search.DynamicInclude <> '' then
    Warn('dynamic include search path');
  if AInputs.View.Search.DynamicUnit <> '' then
    Warn('dynamic unit search path');
  if AInputs.Uncertain <> '' then Warn(AInputs.Uncertain);
  if AInputs.View.Search.Uncertain <> '' then
    Warn(AInputs.View.Search.Uncertain);
  for Path in AInputs.View.Paths do
    if Path <> '' then AppendUnique(FUnits, ExpandFileName(Path));
  AppendUnique(FIncludes, GetCurrentDir);
  for Path in AInputs.View.Search.IncludePaths do
    if Path <> '' then AppendUnique(FIncludes, ExpandFileName(Path));
  for Path in AInputs.View.Request.Inputs.IncludePaths do
    if Path <> '' then AppendUnique(FIncludes, ExpandFileName(Path));
  for Path in AInputs.Configurations do InspectAlias(Path);
  for Path in AInputs.CompilerInputs do InspectAlias(Path);
  for Path in AInputs.Generated do InspectAlias(Path);
  for Path in FUnits do InspectAlias(Path);
  for Path in FIncludes do InspectAlias(Path);
  for Path in AInputs.ForwardingPaths do InspectAlias(Path);
  for Path in AInputs.View.Search.WildcardRoots do InspectAlias(Path);
  FSearch := FIndex.SearchIdentity(FIncludes);
  FCurrent := -1;
  Enqueue(AInputs.EntryPath, False, False, AInputs.View.Search.Comments);
  for Path in AInputs.AutoUnits do
  begin
    AutoUnit := Default(TLWPTReference);
    AutoUnit.Kind := rkUnit;
    AutoUnit.Name := Path;
    FollowUnit(AInputs.EntryPath, AutoUnit);
  end;
  Next := 0;
  while Next < FCount do
  begin
    { The queue can grow as this source is read. Never retain a pointer
      into it or recurse on the program's dependency depth. }
    FCurrent := Next;
    Current := FQueue[Next];
    Visit(Current);
    Inc(Next);
  end;
  SetLength(FGraph.Edges, FEdges);
  if AInputs.ForFingerprint then DescribeModules;
  FGraph.Files := Strings(FFiles);
  FGraph.Uncertainties := Strings(FWarnings);
  Result := FGraph;
end;

function TLWPTDependencyIndex.Trace(
  const AInputs: TLWPTDependencyInputs): TLWPTDependencyGraph;
var
  Reader: TLWPTDependencyTrace;
begin
  Reader := TLWPTDependencyTrace.Create(Self);
  try
    Result := Reader.Run(AInputs);
  finally
    Reader.Free;
  end;
end;

end.

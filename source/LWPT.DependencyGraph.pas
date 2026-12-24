{ LWPT.DependencyGraph — advisory local source reads in compiler search
  order. A query owns its directory and token caches. An entry owns its
  resolution, because the same name can mean two files in one invocation. }
unit LWPT.DependencyGraph;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,

  LWPT.Analysis.References,
  LWPT.Core,
  LWPT.UnitView;

const
  UnitSourceExtensions: array[0..2] of string = ('.pp', '.pas', '.p');
  IncludeExtensions: array[0..3] of string = ('', '.inc', '.pp', '.pas');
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
    AssumedTarget: Boolean;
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
  TLWPTDependencyGraph = record
    {$IFDEF INSTALL_TESTING}
    UnitLookupsForTesting: Integer;
    {$ENDIF}
    Inputs: TLWPTDependencyInputs;
    Files, Uncertainties, LinkedObjects, LinkedResources, Substitutions: TStringArray;
    UnitMacros: TLWPTUnitMacros;
    TraceFailed, Aliases, ChangesSearchPath, UnverifiedLink, UsesDefaultSource: Boolean;
    Edges: array of TLWPTDependencyEdge;
  end;
  TLWPTDependencyGraphs = array of TLWPTDependencyGraph;

  TLWPTDependencyIndex = class
  private
    FDirectories, FSources: TStringList;
    FRoot: string;
    FDefines: TStringArray;
    function Display(const AFull: string): string;
    function FileName(const APath: string; const ACaseFallback: Boolean = True): string;
    function References(const APath: string;
      const AFragment, AInclude: Boolean): TLWPTSourceReferences;
  public
    constructor Create(const ADefines: TStringArray);
    destructor Destroy; override;
    function Trace(const AInputs: TLWPTDependencyInputs): TLWPTDependencyGraph;
  end;

function DependencyPath(const APath: string): string;
function EffectiveIncludeName(const ASource, AName: string): string;
function IncludeSpellings(const AName: string): LWPT.Core.TStringArray;
function HasPathAlias(const APath: string): Boolean;

implementation

uses
  SysUtils,

  LWPT.Analysis.Pascal,
  LWPT.BuildSession,
  LWPT.UnitVariants;

type
  TLWPTCachedReferences = class
  public
    Value: TLWPTSourceReferences;
  end;

  TLWPTDependencyVisit = record
    Path: string;
    Fragment, IsInclude, FromDefault: Boolean;
    Parent: Integer;
  end;

  TLWPTDependencyTrace = class
  private
    FIndex: TLWPTDependencyIndex;
    FFiles, FVisited, FWarnings, FUnitEdges: TStringList;
    FUnits, FIncludes: LWPT.Core.TStringArray;
    FQueue: array of TLWPTDependencyVisit;
    FCount, FEdges, FCurrent: Integer;
    FGraph: TLWPTDependencyGraph;
    procedure InspectAlias(const APath: string);
    procedure Warn(const AMessage: string);
    function RepeatsAncestor(const APath: string;
      const AFragment, AInclude: Boolean): Boolean;
    procedure Enqueue(const APath: string; const AFragment, AInclude: Boolean;
      const AFromDefault: Boolean = False);
    function Find(var AEdge: TLWPTDependencyEdge; const ADir, AName: string): string;
    procedure TraceDefault(var AEdge: TLWPTDependencyEdge; const ADir, AName: string;
      var AFirst: string);
    function FindUnit(var AEdge: TLWPTDependencyEdge): string;
    function FindInclude(var AEdge: TLWPTDependencyEdge; const AFrom: string): string;
    function Follow(const AFrom: string; const ARef: TLWPTReference): Boolean;
    function FollowUnit(const AFrom: string; const ARef: TLWPTReference): Boolean;
    procedure FollowMacros(const AFrom: string; const ARef: TLWPTReference);
    procedure Visit(const AVisit: TLWPTDependencyVisit);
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
end;

destructor TLWPTDependencyIndex.Destroy;
begin
  FDirectories.Free;
  FSources.Free;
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

function ParseKey(const APath: string; const AFragment, AInclude: Boolean): string;
begin
  Result := Char(Ord(AFragment) + Ord(AInclude) * 2 + 1) + APath;
end;

function TLWPTDependencyIndex.References(const APath: string;
  const AFragment, AInclude: Boolean): TLWPTSourceReferences;
var
  Content, Key: string;
  Index: Integer;
  Cache: TLWPTCachedReferences;
  Defines: LWPT.Core.TStringArray;
begin
  Key := ParseKey(APath, AFragment, AInclude);
  if FSources.Find(Key, Index) then
    Exit(TLWPTCachedReferences(FSources.Objects[Index]).Value);
  if CaptureInputFile(FRoot, APath, Content) = 'missing' then
    raise ELWPTError.CreateFmt('source file "%s" is missing', [DependencyPath(APath)]);
  if AInclude then Defines := nil else Defines := FDefines;
  Result := SourceReferences(Content, Display(APath), Defines, AFragment);
  Cache := TLWPTCachedReferences.Create;
  Cache.Value := Result;
  FSources.AddObject(Key, Cache);
end;

constructor TLWPTDependencyTrace.Create(const AIndex: TLWPTDependencyIndex);
begin
  inherited Create;
  FIndex := AIndex;
  FFiles := SortedNames;
  FVisited := SortedNames;
  FWarnings := SortedNames;
  FUnitEdges := SortedNames;
end;

destructor TLWPTDependencyTrace.Destroy;
begin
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

function TLWPTDependencyTrace.RepeatsAncestor(const APath: string;
  const AFragment, AInclude: Boolean): Boolean;
var
  Ancestor: Integer;
  Visit: TLWPTDependencyVisit;
begin
  Ancestor := FCurrent;
  while Ancestor >= 0 do
  begin
    Visit := FQueue[Ancestor];
    if (AFragment = Visit.Fragment) and (AInclude = Visit.IsInclude)
      and PathsReferToSameObject(APath, Visit.Path)
      and PathsReferToSameObject(ExtractFileDir(APath), ExtractFileDir(Visit.Path)) then
      Exit(True);
    Ancestor := Visit.Parent;
  end;
  Result := False;
end;

procedure TLWPTDependencyTrace.InspectAlias(const APath: string);
begin
  if FGraph.Aliases or (APath = '') or not HasPathAlias(APath) then Exit;
  FGraph.Aliases := True;
  Warn(FIndex.Display(ExpandFileName(APath)) + ': filesystem alias');
end;

procedure TLWPTDependencyTrace.Enqueue(const APath: string; const AFragment, AInclude: Boolean;
  const AFromDefault: Boolean);
var
  Key: string;
begin
  Key := ParseKey(APath, AFragment, AInclude);
  if FVisited.IndexOf(Key) >= 0 then Exit;
  { Keep distinct spellings for relative includes and flag filesystem aliases. }
  InspectAlias(APath);
  FVisited.Add(Key);
  FFiles.Add(FIndex.Display(APath));
  { Two names for a file can have different relative includes. Stop
    only if both the source and its directory recur on this branch. }
  if RepeatsAncestor(APath, AFragment, AInclude) then
  begin
    Warn(FIndex.Display(APath) + ': filesystem alias cycle');
    Exit;
  end;
  if FCount = Length(FQueue) then SetLength(FQueue, FCount * 2 + 16);
  FQueue[FCount].Parent := FCurrent;
  FQueue[FCount].Path := APath;
  FQueue[FCount].FromDefault := AFromDefault or ((FCurrent >= 0) and FQueue[FCurrent].FromDefault);
  FQueue[FCount].Fragment := AFragment;
  FQueue[FCount].IsInclude := AInclude;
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
  FGraph.UsesDefaultSource := True;
  if AFirst = '' then AFirst := Path;
  Enqueue(Path, AEdge.Reference.InUses, AEdge.Reference.Kind = rkInclude, True);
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
  Ext, Name, Local, Fallback: string;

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
  { FPC tries the literal name along the entire path before inferring
    an extension. A final dot also requests the extensionless file. }
  for Ext in IncludeExtensions do
  begin
    if (Ext <> '') and (ExtractFileExt(Name) <> '') then Break;
    Result := Lookup(Name + Ext);
    if Result <> '' then Exit;
  end;
  if (ExtractFileExt(Name) = '.') and (Length(ExtractFileName(Name)) > 1) then
  begin
    Result := Lookup(Copy(Name, 1, Length(Name) - 1));
    if Result <> '' then Exit;
  end;
  Result := Fallback;
end;

function TLWPTDependencyTrace.Follow(const AFrom: string; const ARef: TLWPTReference): Boolean;
var
  Edge: TLWPTDependencyEdge;
  Full: string;
  I: Integer;
begin
  if not IsWellFormedTreePath(ARef.Name) or ((ARef.ExplicitPath <> '')
    and not IsWellFormedTreePath(ARef.ExplicitPath)) then
  begin
    FGraph.TraceFailed := True;
    Warn(FIndex.Display(AFrom) + ': invalid reference spelling');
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
      Enqueue(Full, ARef.InUses, ARef.Kind = rkInclude);
    end
    else if ARef.Kind = rkInclude then
      Warn(Edge.Source + ': unresolved include "' + ARef.Name + '"');
  end;
  if Edge.ModeSpecificUnit then
    Warn(Edge.Source + ': mode-specific .p unit');
  if FEdges = Length(FGraph.Edges) then SetLength(FGraph.Edges, 16 + FEdges * 2);
  FGraph.Edges[FEdges] := Edge;
  Inc(FEdges);
  Result := Edge.Resolved <> '';
end;

{ -FN can supply a missing prefix. Check all spellings, as a scope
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
begin
  for Macro in FGraph.Inputs.UnitMacros do
    if SameText(ARef.Name, Macro.Name) and (ARef.ExplicitPath = '') then
    begin
      for Other in FGraph.Inputs.UnitMacros do
        if SameText(Macro.Replacement, Other.Name) then FGraph.TraceFailed := True;
      Possible := ARef;
      Possible.Name := Macro.Replacement;
      if not FollowUnit(AFrom, Possible) then FGraph.TraceFailed := True;
    end
    else if Pos('.' + UpperCase(Macro.Name) + '.', '.' + UpperCase(ARef.Name) + '.') > 0 then
      FGraph.TraceFailed := True;
end;

procedure TLWPTDependencyTrace.Visit(const AVisit: TLWPTDependencyVisit);
var
  Refs: TLWPTSourceReferences;
  Ref: TLWPTReference;
  Macro: TLWPTUnitMacro;
  Name: string;
begin
  try
    Refs := FIndex.References(AVisit.Path, AVisit.Fragment, AVisit.IsInclude);
  except
    on E: ELWPTError do
    begin
      { The default configuration can name sources in inactive branches.
        An unreadable candidate prevents reuse. FPC decides if it is needed. }
      if not AVisit.FromDefault and not (E is ELWPTPascalAnalysisError) then raise;
      FGraph.TraceFailed := True;
      Warn(E.Message);
      Exit;
    end;
  end;
  if Refs.ChangesSearchPath then FGraph.ChangesSearchPath := True;
  if Refs.Incomplete then FGraph.TraceFailed := True;
  if Refs.UnverifiedLink then FGraph.UnverifiedLink := True;
  for Name in Refs.LinkedObjects do AppendUnique(FGraph.LinkedObjects, Name);
  for Name in Refs.LinkedResources do AppendUnique(FGraph.LinkedResources, Name);
  for Name in Refs.Substitutions do AppendUnique(FGraph.Substitutions, Name);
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
  FCurrent := -1;
  Enqueue(AInputs.EntryPath, False, False);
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

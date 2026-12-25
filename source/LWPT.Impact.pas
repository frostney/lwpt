{ LWPT.Impact — explain the compiler readers separately from the scope
  to run. A program's runtime data reads are not described by Pascal uses. }
unit LWPT.Impact;

{$I Shared.inc}
{$J-}

interface

uses
  LWPT.Changes,
  LWPT.Core,
  LWPT.DependencyGraph,
  LWPT.Manifest;

type
  TLWPTImpactReason = record
    Reason, Path: string;
    Via: TStringArray;
  end;
  TLWPTImpactItem = record
    Reader, Run: TLWPTImpactReason;
  end;
  TLWPTImpact = record
    Items: array of TLWPTImpactItem;
    Fallback, Trigger: string;
  end;

{ A watch command can run its global hooks even with zero discovered tests. }
function SelectedHooks(const AManifest: TManifest; const AGraphs: TLWPTDependencyGraphs;
  const ACommand: string = ''): THookArray;
function AnalyzeImpact(const AManifest: TManifest; const AGraphs: TLWPTDependencyGraphs;
  const AChanges: TLWPTChanges; const AExtra: TStringArray): TLWPTImpact;

implementation

uses
  StrUtils,
  SysUtils,

  LWPT.Analysis.References,
  LWPT.Command.Common,
  LWPT.UnitVariants;

function Listed(const APath: string; const AFiles: array of string): Boolean;
var
  Name: string;
begin
  for Name in AFiles do
    if SameText(Name, APath) then Exit(True);
  Result := False;
end;

{ A case-insensitive possibility is enough for a recommendation.
  Only name a reader that has that spelling or the same file identity. }
function ReaderFile(const APath: string; const AFiles: array of string;
  const ACheckAliases: Boolean): string;
var
  Name: string;
begin
  for Name in AFiles do
    if APath = Name then Exit(Name);
  for Name in AFiles do
    if (ACheckAliases or SameText(APath, Name))
      and PathsReferToSameObject(APath, Name) then Exit(Name);
  Result := '';
end;

function Within(const APath, ADirectory: string): Boolean;
var
  Root: string;
begin
  Root := ExcludeTrailingPathDelimiter(ADirectory);
  Result := (Root <> '') and ((Root = '.') or SameText(APath, Root)
    or StartsText(Root + '/', APath));
end;

function Outside(const APath: string): Boolean;
begin
  Result := (APath = '..') or (Copy(APath, 1, 3) = '../')
    or (Copy(APath, 1, 1) = '/') or (Copy(APath, 2, 2) = ':/');
end;

function Matches(const APath, APattern: string): Boolean;
var
  Pattern: string;
begin
  if APattern = '' then Exit(False);
  Pattern := CanonicalPathGlob(APattern);
  while Copy(Pattern, 1, 2) = './' do Delete(Pattern, 1, 2);
  if not PatternHasGlob(Pattern) then
    Exit(Within(APath, DependencyPath(Pattern)));
  Result := Within(APath, Pattern) or MatchPathGlob(APath, Pattern)
    or MatchPathGlob(LowerCase(APath), LowerCase(Pattern));
end;

function SelectedHooks(const AManifest: TManifest; const AGraphs: TLWPTDependencyGraphs;
  const ACommand: string): THookArray;
var
  HasBuild, HasTest: Boolean;
  Graph: TLWPTDependencyGraph;
  Entry: TLWPTBuildEntry;

  procedure Both(const APre, APost: THookArray);
  var
    Hook: THook;
    I: Integer;
  begin
    I := Length(Result);
    SetLength(Result, I + Length(APre) + Length(APost));
    for Hook in APre do
    begin
      Result[I] := Hook;
      Inc(I);
    end;
    for Hook in APost do
    begin
      Result[I] := Hook;
      Inc(I);
    end;
  end;

begin
  Result := nil;
  HasBuild := ACommand = 'build';
  HasTest := ACommand = 'test';
  for Graph in AGraphs do
    if Graph.Inputs.Kind = 'test' then HasTest := True
    else if Graph.Inputs.Kind = 'build' then
    begin
      HasBuild := True;
      for Entry in AManifest.BuildEntries do
        if SameText(Entry.Name, Graph.Inputs.Name) then
        begin
          Both(Entry.PreBuild, Entry.PostBuild);
          Break;
        end;
    end;
  if HasBuild then Both(AManifest.PreBuild, AManifest.PostBuild);
  if HasTest then
  begin
    Both(AManifest.PreTest, AManifest.PostTest);
    Both(AManifest.TestPostBuild, nil);
  end;
end;

function HookScope(const AHooks: THookArray; const AFromGit: Boolean): string;
var
  Hook: THook;
  Pattern: string;

  function OutsideScope(const APath: string): string;
  begin
    Result := '';
    if APath = '' then Exit;
    if HasPathAlias(APath) then Exit('filesystem alias in hook');
    if AFromGit and Outside(DependencyPath(APath)) then
      Exit('hook outside the Git diff');
  end;

begin
  Result := '';
  for Hook in AHooks do
  begin
    Result := OutsideScope(Hook.Runnable.Command);
    if Result <> '' then Exit;
    Result := OutsideScope(Hook.Output);
    if Result <> '' then Exit;
    for Pattern in Hook.Inputs do
    begin
      Result := OutsideScope(StaticGlobPrefix(CanonicalPathGlob(Pattern)));
      if Result <> '' then Exit;
    end;
  end;
end;

function AffectsHook(const AHooks: THookArray; const APath: string): string;
var
  Hook: THook;
  Pattern: string;
begin
  for Hook in AHooks do
  begin
    if (Length(Hook.Inputs) = 0) or (Hook.Output = '') then
      Exit('hook inputs are unbounded');
    if SameText(DependencyPath(Hook.Output), APath) then Exit('generated output');
    if SameText(APath, DependencyPath(Hook.Runnable.Command)) then Exit('hook command');
    for Pattern in Hook.Inputs do
    begin
      if PatternHasGlob(Pattern) and (Pos('/../', '/' + CanonicalPathGlob(Pattern)
        + '/') > 0) then Exit('hook inputs are unbounded');
      if Matches(APath, Pattern) then Exit('hook input');
    end;
  end;
  Result := '';
end;

function SharedInput(const AManifest: TManifest; const AExtra: LWPT.Core.TStringArray;
  const APath: string): string;
var
  Pattern, Name: string;
  Dependency: TDependency;
  Member: TWorkspace;
begin
  if SameText(APath, MANIFEST_FILE) or SameText(APath, LOCKFILE)
    or SameText(APath, CFG_FILE) or SameText(APath, DependencyPath(
      ResolveCfgFile(AManifest))) then Exit('project configuration');
  if Within(APath, DependencyPath(ResolveModulesDir(AManifest))) then
    Exit('installed dependency');
  for Name in AExtra do
    if Matches(APath, Name) then Exit('extra input');
  for Dependency in AManifest.Deps do
    if Dependency.SrcKind = skLocal then
    begin
      Name := DependencyPath(Dependency.SrcLocator);
      if Within(APath, Name) then Exit('local dependency');
    end;
  for Member in AManifest.Workspaces do
  begin
    if Within(APath, DependencyPath(Member.Path)) then Exit('workspace input');
    for Dependency in Member.Deps do
      if (Dependency.SrcKind = skLocal)
        and Within(APath, DependencyPath(Dependency.SrcLocator)) then
        Exit('workspace dependency');
  end;
  for Pattern in AManifest.WorkspaceIncludes do
    if Matches(APath, Pattern + '/**') or Matches(APath, Pattern) then
      Exit('workspace discovery');
  Result := '';
end;

function GraphInput(const AGraph: TLWPTDependencyGraph; const APath: string): string;
var
  Name: string;
begin
  if Listed(APath, AGraph.Inputs.Configurations) then Exit('compiler configuration');
  if Listed(APath, AGraph.Inputs.Generated) then Exit('generated output');
  for Name in AGraph.Inputs.CompilerInputs do
    if Within(APath, Name) then Exit('compiler profile input');
  Result := '';
end;

function CanShadow(const AGraph: TLWPTDependencyGraph; const APath: string;
  const AStructural: Boolean): Boolean;
var
  Directory, Name, Ext, Stem, Base, Wanted, Search: string;
  Edge: TLWPTDependencyEdge;
  IsUnit, IsInclude, Qualified: Boolean;
begin
  { The previous expansion can include directories that no longer
    exist. The current graph cannot rule out a lost search candidate. }
  if AStructural and (Length(AGraph.Inputs.View.Search.WildcardRoots) > 0) then Exit(True);
  Directory := ExtractFileDir(APath);
  if Directory = '' then Directory := '.';
  Name := ExtractFileName(APath);
  Ext := LowerCase(ExtractFileExt(Name));
  Stem := ChangeFileExt(Name, '');
  IsUnit := Listed(Ext, UnitSourceExtensions) or (Ext = CompiledUnitExtension);
  IsInclude := (Ext <> '') and Listed(Ext, IncludeExtensions);
  Qualified := SplitQualifier(Stem, Base) <> uqGeneric;
  for Edge in AGraph.Edges do
  begin
    if not AStructural and SameText(Edge.Resolved, APath) then Continue;
    Wanted := ExtractFileName(NativePath(Edge.Reference.Name));
    if Edge.Reference.Kind = rkUnit then
    begin
      if not IsUnit then Continue;
      if not SameText(Wanted, Stem) and not SameText(Wanted, Base)
        and ((Edge.Reference.ExplicitPath = '') or not SameText(Stem,
          ChangeFileExt(ExtractFileName(NativePath(Edge.Reference.ExplicitPath)), '')))
        then Continue;
      { A .ppu is searched before the source, even beyond the first
        matching Pascal file. }
      { Adding or removing a sibling anywhere can activate or retire
        the forwarding order, even beyond the ordinary lookup winner. }
      if AStructural or Qualified or (Ext = CompiledUnitExtension) then
      begin
        for Search in AGraph.Inputs.View.Paths do
          if SameText(DependencyPath(Search), Directory) then Exit(True);
        for Search in AGraph.Inputs.ForwardingPaths do
          if SameText(DependencyPath(Search), Directory) then Exit(True);
      end;
    end
    else
    begin
      Wanted := ExtractFileName(NativePath(EffectiveIncludeName(Edge.Source, Edge.Reference.Name)));
      if not SameText(Wanted, Name) and not (IsInclude
        and (ExtractFileExt(Wanted) = '') and SameText(Wanted, Stem)) then Continue;
    end;
    if Listed(Directory, Edge.Searched) then Exit(True);
  end;
  Result := False;
end;

function UnobservedInputs(const AManifest: TManifest;
  const AExtra: LWPT.Core.TStringArray): string;
var
  Dependency: TDependency;
  Member: TWorkspace;
  Pattern: string;
begin
  if Outside(DependencyPath(ResolveModulesDir(AManifest)))
    or Outside(DependencyPath(ResolveCfgFile(AManifest))) then
    Exit('project state outside the Git diff');
  for Member in AManifest.Workspaces do
    for Dependency in Member.Deps do
      if (Dependency.SrcKind = skLocal) and Outside(DependencyPath(Dependency.SrcLocator))
        then Exit('workspace dependency outside the Git diff');
  for Pattern in AExtra do
    if Outside(DependencyPath(Pattern)) then Exit('extra input outside the Git diff');
  for Dependency in AManifest.Deps do
    if (Dependency.SrcKind = skLocal) and Outside(DependencyPath(Dependency.SrcLocator)) then
      Exit('local dependency outside the Git diff');
  Result := '';
end;

function WiderScope(const AGraph: TLWPTDependencyGraph): Boolean;
var
  Name: string;
  Edge: TLWPTDependencyEdge;
begin
  if Outside(AGraph.Inputs.Entry) or AGraph.Inputs.View.Search.DynamicLink then Exit(True);
  for Name in AGraph.Inputs.View.Search.WildcardRoots do
    if Outside(DependencyPath(Name)) then Exit(True);
  for Name in AGraph.Inputs.View.Paths do
    if Outside(DependencyPath(Name)) then Exit(True);
  for Name in AGraph.Inputs.View.Search.IncludePaths do
    if Outside(DependencyPath(Name)) then Exit(True);
  for Name in AGraph.Files do
    if Outside(Name) then Exit(True);
  for Name in AGraph.Inputs.Configurations do
    if Outside(Name) then Exit(True);
  for Name in AGraph.Inputs.CompilerInputs do
    if Outside(Name) then Exit(True);
  for Name in AGraph.Inputs.Generated do
    if Outside(Name) then Exit(True);
  for Edge in AGraph.Edges do
    for Name in Edge.Searched do
      if Outside(Name) then Exit(True);
  Result := False;
end;

{ Trace stores the discovery edge before it visits a file's children.
  Walk strictly earlier edges, including when two units form a cycle. }
function ReasonChain(const AGraph: TLWPTDependencyGraph;
  const APath: string): LWPT.Core.TStringArray;
var
  I, J, Last: Integer;
  Next, Temp: string;
begin
  Result := nil;
  Next := APath;
  Last := High(AGraph.Edges);
  SetLength(Result, 1);
  Result[0] := Next;
  while Next <> AGraph.Inputs.Entry do
  begin
    J := 0;
    while (J <= Last) and (AGraph.Edges[J].Resolved <> Next) do Inc(J);
    if J > Last then Break;
    Next := AGraph.Edges[J].Source;
    Last := J - 1;
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)] := Next;
  end;
  for I := 0 to (Length(Result) div 2) - 1 do
  begin
    J := High(Result) - I;
    Temp := Result[J];
    Result[J] := Result[I];
    Result[I] := Temp;
  end;
end;

procedure Propagate(const AGraphs: TLWPTDependencyGraphs; var AImpact: TLWPTImpact);
var
  I, J: Integer;
  Changed: Boolean;
begin
  repeat
    Changed := False;
    for I := 0 to High(AGraphs) do
    begin
      if (AGraphs[I].Inputs.Kind <> 'build')
        or (AImpact.Items[I].Run.Reason <> '') then Continue;
      for J := 0 to High(AGraphs) do
        if (AGraphs[J].Inputs.Kind = 'build')
          and (AImpact.Items[J].Run.Reason <> '')
          and Listed(AGraphs[J].Inputs.Name, AGraphs[I].Inputs.Prerequisites) then
        begin
          AImpact.Items[I].Run := AImpact.Items[J].Run;
          AImpact.Items[I].Run.Reason := 'prerequisite ' + AGraphs[J].Inputs.Name;
          AImpact.Items[I].Run.Via := [AGraphs[I].Inputs.Entry]
            + AImpact.Items[J].Run.Via;
          Changed := True;
          Break;
        end;
    end;
  until not Changed;
end;


function AnalyzeImpact(const AManifest: TManifest; const AGraphs: TLWPTDependencyGraphs;
  const AChanges: TLWPTChanges; const AExtra: LWPT.Core.TStringArray): TLWPTImpact;
var
  I: Integer;
  Change: TLWPTChange;
  Hooks: THookArray;

  procedure FallBack(const AReason, APath: string);
  begin
    if Result.Fallback <> '' then Exit;
    Result.Fallback := AReason;
    Result.Trigger := APath;
  end;

  procedure Inspect(const APath: string; const AStructural: Boolean);
  var
    J: Integer;
    Reason: string;
    Alias: Boolean;
  begin
    if APath = '' then Exit;
    Alias := HasPathAlias(APath);
    if Alias then FallBack('filesystem alias', APath);
    if Result.Fallback = '' then
    begin
      Reason := SharedInput(AManifest, AExtra, APath);
      if Reason = '' then Reason := AffectsHook(Hooks, APath);
      if Reason <> '' then FallBack(Reason, APath);
    end;
    for J := 0 to High(AGraphs) do
    begin
      if Result.Items[J].Reader.Reason = '' then
      begin
        Reason := ReaderFile(APath, AGraphs[J].Files,
          Alias or AGraphs[J].Aliases);
        if Reason <> '' then
        begin
          Result.Items[J].Reader.Reason := 'source dependency';
          Result.Items[J].Reader.Path := APath;
          Result.Items[J].Reader.Via := ReasonChain(AGraphs[J], Reason);
        end
        else if Listed(APath, AGraphs[J].Files) then
          FallBack('possible file alias', APath);
      end;
      if Result.Fallback <> '' then Continue;
      Reason := GraphInput(AGraphs[J], APath);
      if Reason <> '' then FallBack(Reason, APath)
      else if CanShadow(AGraphs[J], APath, AStructural) then
        FallBack('possible change in search order', APath);
    end;
  end;

begin
  Result := Default(TLWPTImpact);
  SetLength(Result.Items, Length(AGraphs));
  Result.Fallback := AChanges.Fallback;
  if AChanges.FromGit and (Result.Fallback = '') then
    Result.Fallback := UnobservedInputs(AManifest, AExtra);
  if (Length(AChanges.Items) = 0) and (Result.Fallback = '') and not AChanges.FromGit then Exit;
  Hooks := SelectedHooks(AManifest, AGraphs);
  if Result.Fallback = '' then Result.Fallback := HookScope(Hooks, AChanges.FromGit);
  for Change in AChanges.Items do
  begin
    Inspect(Change.Previous, True);
    Inspect(Change.Path, (Change.Kind <> ckModified)
      or not LongPathFileExists(Change.Path));
  end;
  for I := 0 to High(AGraphs) do
  begin
    if Result.Fallback <> '' then Break;
    if AChanges.FromGit and AGraphs[I].TraceFailed then
      FallBack('unable to bound compiler inputs', AGraphs[I].Inputs.Entry)
    else if AChanges.FromGit and AGraphs[I].Aliases then
      FallBack('filesystem alias', AGraphs[I].Inputs.Entry)
    else if AChanges.FromGit and WiderScope(AGraphs[I]) then
      FallBack('search outside the Git diff', AGraphs[I].Inputs.Entry)
    else if (Length(AChanges.Items) > 0) and (Length(AGraphs[I].Uncertainties) <> 0) then
      FallBack(AGraphs[I].Uncertainties[0], AGraphs[I].Inputs.Entry);
  end;
  if (Length(AChanges.Items) = 0) and (Result.Fallback = '') then Exit;
  for I := 0 to High(AGraphs) do
  begin
    Result.Items[I].Run := Result.Items[I].Reader;
    if Result.Items[I].Run.Reason <> '' then Continue;
    if Result.Fallback <> '' then
    begin
      Result.Items[I].Run.Reason := Result.Fallback;
      Result.Items[I].Run.Path := Result.Trigger;
    end
    else if AGraphs[I].Inputs.Kind = 'test' then
    begin
      Result.Items[I].Run.Reason := 'runtime coverage unknown';
      Result.Items[I].Run.Path := AChanges.Items[0].Path;
    end;
  end;
  if Result.Fallback = '' then Propagate(AGraphs, Result);
end;

end.

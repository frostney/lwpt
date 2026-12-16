{ LWPT.Command.Deps — explain local Pascal source reads. }
unit LWPT.Command.Deps;

{$I Shared.inc}
{$J-}

interface

uses
  Classes;

function CmdDeps(const ASelectors, ADefines: TStrings; const AJSON: Boolean): Integer;

implementation

uses
  SysUtils,

  LWPT.Analysis.JSON,
  LWPT.Analysis.References,
  LWPT.Command.Dependencies,
  LWPT.Command.Selection,
  LWPT.Core,
  LWPT.DependencyGraph,
  LWPT.Manifest;

function KindName(const AKind: TLWPTReferenceKind): string;
begin
  if AKind = rkUnit then Result := 'unit' else Result := 'include';
end;

function Symbols(const ADefines: TStrings): TStringArray;
var
  I: Integer;
begin
  Result := nil;
  if ADefines = nil then Exit;
  SetLength(Result, ADefines.Count);
  for I := 0 to ADefines.Count - 1 do
  begin
    if not IsValidIdent(ADefines[I]) then
      raise ELWPTError.Create('expected a Pascal symbol after --define');
    Result[I] := UpperCase(ADefines[I]);
  end;
end;

procedure WriteEdge(const AEdge: TLWPTDependencyEdge);
begin
  Write('{"kind":', JSONString(KindName(AEdge.Reference.Kind)),
    ',"from":', JSONString(AEdge.Source),
    ',"line":', AEdge.Reference.Line,
    ',"name":', JSONString(AEdge.Reference.Name));
  if AEdge.Reference.ExplicitPath <> '' then
    Write(',"explicitPath":', JSONString(AEdge.Reference.ExplicitPath));
  Write(',"path":');
  if AEdge.Resolved = '' then Write('null') else Write(JSONString(AEdge.Resolved));
  Write(',"searched":', SerializeStringArray(AEdge.Searched), '}');
end;

procedure WriteGraph(const AGraph: TLWPTDependencyGraph);
var
  I: Integer;
  Inputs: TLWPTDependencyInputs;
begin
  Inputs := AGraph.Inputs;
  Write('{"kind":', JSONString(Inputs.Kind), ',"name":', JSONString(Inputs.Name),
    ',"source":', JSONString(Inputs.Entry), ',"profile":', JSONString(Inputs.Profile),
    ',"target":{"os":', JSONString(Inputs.View.Request.Target.OS),
    ',"architecture":', JSONString(Inputs.View.Request.Target.Architecture),
    ',"abi":', JSONString(Inputs.View.Request.Target.ABI),
    ',"environment":', JSONString(Inputs.View.Request.Target.Environment),
    ',"assumed":', LowerCase(BoolToStr(Inputs.AssumedTarget, True)), '}',
    ',"depends":', SerializeStringArray(Inputs.Prerequisites),
    ',"configurations":', SerializeStringArray(Inputs.Configurations),
    ',"compilerInputs":', SerializeStringArray(Inputs.CompilerInputs),
    ',"generated":', SerializeStringArray(Inputs.Generated),
    ',"files":', SerializeStringArray(AGraph.Files),
    ',"uncertainties":', SerializeStringArray(AGraph.Uncertainties),
    ',"references":[');
  for I := 0 to High(AGraph.Edges) do
  begin
    if I > 0 then Write(',');
    WriteEdge(AGraph.Edges[I]);
  end;
  Write(']}');
end;

procedure PrintGraph(const AGraph: TLWPTDependencyGraph);
var
  Path: string;
  Edge: TLWPTDependencyEdge;
begin
  WriteLn(AGraph.Inputs.Kind, ' ', ListingText(AGraph.Inputs.Name), ' [',
    ListingText(AGraph.Inputs.Profile), ' ', ListingText(AGraph.Inputs.View.Request.Target.OS),
    '/', ListingText(AGraph.Inputs.View.Request.Target.Architecture), ']');
  if AGraph.Inputs.AssumedTarget then WriteLn('  ! assumed host target');
  for Path in AGraph.Files do WriteLn('  ', ListingText(Path));
  for Edge in AGraph.Edges do
    if Edge.Resolved = '' then
      WriteLn('  ? ', KindName(Edge.Reference.Kind), ' ', ListingText(Edge.Reference.Name),
        ' from ', ListingText(Edge.Source), ':', Edge.Reference.Line);
  for Path in AGraph.Uncertainties do WriteLn('  ! ', ListingText(Path));
end;

function WriteDependencies(const ASelectors, ADefines: TStrings; const AJSON: Boolean): Integer;
var
  Manifest: TManifest;
  Graphs: TLWPTDependencyGraphs;
  Defines: TStringArray;
  I: Integer;
begin
  Defines := Symbols(ADefines);
  Manifest := Default(TManifest);
  if LongPathFileExists(MANIFEST_FILE) then Manifest := LoadManifest(MANIFEST_FILE);
  Graphs := DependencyGraphs(Manifest, ASelectors, Defines);
  if AJSON then
    Write('{"schema":', JSONString(PROGRAM_NAME + '.deps'),
      ',"version":1,"defines":', SerializeStringArray(Defines), ',"targets":[');
  for I := 0 to High(Graphs) do
    if AJSON then
    begin
      if I > 0 then Write(',');
      WriteGraph(Graphs[I]);
    end
    else PrintGraph(Graphs[I]);
  if AJSON then WriteLn(']}');
  Result := 0;
end;

function CmdDeps(const ASelectors, ADefines: TStrings; const AJSON: Boolean): Integer;
var
  Query: TLWPTQueryEncoding;
  Selectors, Defines: TStrings;
begin
  Query := TLWPTQueryEncoding.Create;
  try
    Selectors := Query.Arguments(ASelectors);
    Defines := Query.Arguments(ADefines);
    Query.Enter(True);
    Result := WriteDependencies(Selectors, Defines, AJSON);
  finally
    Query.Free;
  end;
end;

end.

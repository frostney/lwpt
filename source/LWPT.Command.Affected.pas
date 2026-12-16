{ LWPT.Command.Affected — advisory impact of explicit paths or a local diff. }
unit LWPT.Command.Affected;

{$I Shared.inc}
{$J-}

interface

uses
  Classes;

type
  TLWPTAffectedOptions = record
    Modified, Added, Deleted, Renamed, ExtraInputs: TStrings;
    Base, Head: string;
    HasBase, HasHead, FromStdin, JSON: Boolean;
  end;

function CmdAffected(const ASelectors: TStrings;
  const AOptions: TLWPTAffectedOptions): Integer;

implementation

uses
  SysUtils,

  LWPT.Analysis.JSON,
  LWPT.Changes,
  LWPT.Command.Dependencies,
  LWPT.Command.Selection,
  LWPT.Core,
  LWPT.DependencyGraph,
  LWPT.Impact,
  LWPT.Manifest;

function ReadChanges(const AOptions: TLWPTAffectedOptions): TLWPTChanges;
var
  Line: string;
  P: Integer;
begin
  Result := Default(TLWPTChanges);
  if AOptions.HasHead and not AOptions.HasBase then
    raise ELWPTError.Create('--head requires --base');
  if (AOptions.HasHead and (AOptions.Head = ''))
    or (AOptions.HasBase and (AOptions.Base = '')) then
    raise ELWPTError.Create('expected a nonempty Git revision');
  for Line in AOptions.Modified do AddChange(Result, ckModified, Line);
  for Line in AOptions.Added do AddChange(Result, ckAdded, Line);
  for Line in AOptions.Deleted do AddChange(Result, ckDeleted, Line);
  for Line in AOptions.Renamed do
  begin
    P := Pos('=', Line);
    if P = 0 then raise ELWPTError.Create('expected --renamed OLD=NEW');
    AddChange(Result, ckRenamed, Copy(Line, P + 1, MaxInt), Copy(Line, 1, P - 1));
  end;
  if AOptions.HasBase then
  begin
    if AOptions.FromStdin or (Length(Result.Items) > 0) then
      raise ELWPTError.Create('--base cannot be combined with explicit paths or --stdin');
    Exit(RevisionChanges(AOptions.Base, AOptions.Head));
  end;
  if AOptions.FromStdin then
  begin
    while not Eof(Input) do
    begin
      ReadLn(Input, Line);
      ParseChangeLine(Result, Line);
    end;
  end
  else if Length(Result.Items) = 0 then
    raise ELWPTError.Create('expected changed paths, --stdin or --base');
end;

function ExtraInputs(const AValues: TStrings): TStringArray;
var
  I: Integer;
begin
  Result := nil;
  SetLength(Result, AValues.Count);
  for I := 0 to AValues.Count - 1 do
  begin
    if Trim(AValues[I]) = '' then raise ELWPTError.Create('empty --extra-inputs pattern');
    Result[I] := CanonicalPathGlob(AValues[I]);
  end;
end;

procedure WriteItems(const AGraphs: TLWPTDependencyGraphs;
  const AImpact: TLWPTImpact; const AReaders, AJSON: Boolean);
var
  I: Integer;
  First: Boolean;
  Item: TLWPTImpactReason;
begin
  First := True;
  if AJSON then Write('[');
  for I := 0 to High(AGraphs) do
  begin
    if AReaders then Item := AImpact.Items[I].Reader
    else Item := AImpact.Items[I].Run;
    if Item.Reason = '' then Continue;
    if AJSON then
    begin
      if not First then Write(',');
      Write('{"kind":', JSONString(AGraphs[I].Inputs.Kind),
        ',"name":', JSONString(AGraphs[I].Inputs.Name),
        ',"source":', JSONString(AGraphs[I].Inputs.Entry),
        ',"reason":', JSONString(Item.Reason), ',"path":', JSONString(Item.Path),
        ',"via":', SerializeStringArray(Item.Via), '}');
    end
    else
    begin
      Write('  ', AGraphs[I].Inputs.Kind, ' ', ListingText(AGraphs[I].Inputs.Name),
        ' — ', ListingText(Item.Reason));
      if Item.Path <> '' then Write(' (', ListingText(Item.Path), ')');
      WriteLn;
    end;
    First := False;
  end;
  if AJSON then Write(']')
  else if First then WriteLn('  (none)');
end;

procedure WriteReport(const AGraphs: TLWPTDependencyGraphs; const AChanges: TLWPTChanges;
  const AImpact: TLWPTImpact; const AJSON: Boolean);
var
  I: Integer;
begin
  if AJSON then
  begin
    Write('{"schema":', JSONString(PROGRAM_NAME + '.affected'),
      ',"version":1,"advisory":true,"runtimeCoverage":"unknown","fallback":');
    if AImpact.Fallback = '' then Write('null')
    else Write('{"reason":', JSONString(AImpact.Fallback),
      ',"path":', JSONString(AImpact.Trigger), '}');
    Write(',"changes":[');
    for I := 0 to High(AChanges.Items) do
    begin
      if I > 0 then Write(',');
      Write('{"kind":', JSONString(ChangeName(AChanges.Items[I].Kind)),
        ',"path":', JSONString(AChanges.Items[I].Path));
      if AChanges.Items[I].Kind = ckRenamed then
        Write(',"previous":', JSONString(AChanges.Items[I].Previous));
      Write('}');
    end;
    Write('],"readers":');
  end
  else
  begin
    if AImpact.Fallback <> '' then
      WriteLn('Full scope — ', ListingText(AImpact.Fallback));
    WriteLn('Compiler readers');
  end;
  WriteItems(AGraphs, AImpact, True, AJSON);
  if AJSON then Write(',"targets":')
  else WriteLn('Suggested targets (runtime coverage unknown)');
  WriteItems(AGraphs, AImpact, False, AJSON);
  if AJSON then WriteLn('}');
end;

function ReportAffected(const ASelectors: TStrings;
  const AOptions: TLWPTAffectedOptions): Integer;
var
  Manifest: TManifest;
  Graphs: TLWPTDependencyGraphs;
  Changes: TLWPTChanges;
  Impact: TLWPTImpact;
  Extra: TStringArray;
begin
  Extra := ExtraInputs(AOptions.ExtraInputs);
  Changes := ReadChanges(AOptions);
  Manifest := Default(TManifest);
  if LongPathFileExists(MANIFEST_FILE) then Manifest := LoadManifest(MANIFEST_FILE)
  else if ASelectors.Count = 0 then
    raise ELWPTError.Create('expected a project or explicit entry files');
  Graphs := DependencyGraphs(Manifest, ASelectors, nil, True);
  Impact := AnalyzeImpact(Manifest, Graphs, Changes, Extra);
  WriteReport(Graphs, Changes, Impact, AOptions.JSON);
  Result := 0;
end;

function CmdAffected(const ASelectors: TStrings;
  const AOptions: TLWPTAffectedOptions): Integer;
var
  Query: TLWPTQueryEncoding;
  Selectors: TStrings;
  Options: TLWPTAffectedOptions;
  {$IFDEF MSWINDOWS}
  PreviousInput: TSystemCodePage;
  {$ENDIF}
begin
  Query := TLWPTQueryEncoding.Create;
  {$IFDEF MSWINDOWS}
  PreviousInput := GetTextCodePage(Input);
  {$ENDIF}
  try
    Selectors := Query.Arguments(ASelectors);
    Options := AOptions;
    Options.Modified := Query.Arguments(AOptions.Modified);
    Options.Added := Query.Arguments(AOptions.Added);
    Options.Deleted := Query.Arguments(AOptions.Deleted);
    Options.Renamed := Query.Arguments(AOptions.Renamed);
    Options.ExtraInputs := Query.Arguments(AOptions.ExtraInputs);
    {$IFDEF MSWINDOWS}
    Options.Base := AnsiToUtf8(AOptions.Base);
    Options.Head := AnsiToUtf8(AOptions.Head);
    {$ENDIF}
    Query.Enter(True);
    {$IFDEF MSWINDOWS}
    if Options.FromStdin then SetTextCodePage(Input, CP_UTF8);
    {$ENDIF}
    Result := ReportAffected(Selectors, Options);
  finally
    {$IFDEF MSWINDOWS}
    if AOptions.FromStdin then SetTextCodePage(Input, PreviousInput);
    {$ENDIF}
    Query.Free;
  end;
end;

end.

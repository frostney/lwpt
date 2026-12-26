{ A rule executes once over the union. The location of each report selects
  the project's effective policy, including opt-out and local overrides. }
unit LWPT.Lint;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,

  LWPT.Analysis.JSON,
  LWPT.Analysis.Scope,
  LWPT.Lint.Model;

{ Only tests pass another AMaxItems. }
function AnalyzeLint(const AScope: TLWPTAnalysisScope; const ASelectors: TStrings;
  out AMetadata: TLWPTAnalysisMetadata;
  const AMaxItems: Integer = LintMaxItems): TLWPTLintReport;

implementation

uses
  Contnrs,
  SysUtils,

  LWPT.Core,
  LWPT.Lint.AST,
  LWPT.Lint.Language,
  LWPT.Lint.Runtime,
  LWPT.Manifest,
  LWPT.SourceSelection;

const
  BuiltinName = 'builtin:recommended';
  Recommended =
    'ruleset Recommended version 1 ast 1;'#10
    + 'rule QualifyDeleteFile warning;'#10
    + 'begin'#10
    + '  for f in files do'#10
    + '    for n in f.nodes do'#10
    + '      if (n.kind = ''call'') and sameText(n.name, ''DeleteFile'') then'#10
    + '        report(n, ''Qualify DeleteFile to avoid uses-order shadowing.'');'#10
    + 'end;'#10
    + 'end.';

type
  TLWPTLintRulePolicy = class
  private
    FSets: TObjectList;
    FRules: array of TLWPTLintRule;
    FScope: TLWPTAnalysisScope;
    FActive: array of Boolean;
    procedure Add(const AProject: Integer; const AReference: string);
    procedure Apply(const AProject: Integer);
    function Enabled(const ARule: TLWPTLintRule): Boolean;
  public
    constructor Create(const AScope: TLWPTAnalysisScope;
      const ASelected: TLWPTAnalysisFileArray);
    destructor Destroy; override;
    function Run(const ASelected: TLWPTAnalysisFileArray; const AMaxItems: Integer;
      var AMetadata: TLWPTAnalysisMetadata): TLWPTLintReport;
  end;

function SelectFiles(const AScope: TLWPTAnalysisScope;
  const ASelectors: TStrings): TLWPTAnalysisFileArray;
var
  Files: TStringList;
  I, J: Integer;
begin
  if (ASelectors = nil) or (ASelectors.Count = 0) then Exit(AScope.Files);
  Files := TStringList.Create;
  try
    for I := 0 to High(AScope.Files) do Files.Add(AScope.Files[I].AbsolutePath);
    NarrowSourceFiles('lint', AScope.Root, ASelectors, Files);
    Result := nil;
    SetLength(Result, Files.Count);
    J := 0;
    for I := 0 to High(AScope.Files) do
    begin
      if J >= Files.Count then Break;
      if AScope.Files[I].AbsolutePath = Files[J] then
      begin
        Result[J] := AScope.Files[I];
        Inc(J);
      end;
    end;
  finally
    Files.Free;
  end;
end;

constructor TLWPTLintRulePolicy.Create(const AScope: TLWPTAnalysisScope;
  const ASelected: TLWPTAnalysisFileArray);
var
  Entry: TLWPTAnalysisFile;
  I: Integer;
begin
  inherited Create;
  FScope := AScope;
  FSets := TObjectList.Create(True);
  SetLength(FActive, Length(FScope.Projects));
  for Entry in ASelected do FActive[Entry.ProjectIndex] := True;
  for I := 0 to High(FScope.Projects) do Apply(I);
end;

destructor TLWPTLintRulePolicy.Destroy;
begin
  FSets.Free;
  inherited Destroy;
end;

procedure TLWPTLintRulePolicy.Add(const AProject: Integer; const AReference: string);
var
  Project: TLWPTAnalysisProject;
  RuleSet: TLWPTLintRuleSet;
  Rule: TLWPTLintRule;
  Full, LabelText, Text: string;
  I: Integer;
begin
  Project := FScope.Projects[AProject];
  if AReference = BuiltinName then
  begin
    LabelText := BuiltinName;
    Text := Recommended;
  end
  else
  begin
    if (AReference = '') or (AReference[1] in ['/', '\', '~'])
      or (Pos(':', AReference) <> 0)
      or (Pos('/../', '/' + StringReplace(AReference, '\', '/', [rfReplaceAll]) + '/') <> 0) then
      raise ELWPTLintError.CreateFmt('[lint] expected a local ruleset path or %s, got "%s"',
        [BuiltinName, AReference]);
    Full := ResolveStoragePath(Project.Root, NativePath(AReference));
    LabelText := ProjectRelativePath(FScope.Root, Full);
    Text := ReadLintInput(FScope.Root, Full, LabelText, LintMaxRuleBytes);
  end;
  RuleSet := ParseLintRules(Text, LabelText);
  FSets.Add(RuleSet);
  for I := 0 to High(FRules) do
    if (FRules[I].Severity[AProject] <> '') and SameText(FRules[I].RuleSet, RuleSet.Name) then
      raise ELWPTLintError.CreateFmt('%s: duplicate ruleset "%s" for %s',
        [LabelText, RuleSet.Name, Project.RelativeRoot]);
  if Length(FRules) + Length(RuleSet.Rules) > LintMaxRules then
    raise ELWPTLintError.Create('lint rule count budget exceeded');
  for Rule in RuleSet.Rules do
  begin
    SetLength(Rule.Severity, Length(FScope.Projects));
    Rule.Severity[AProject] := Rule.DefaultSeverity;
    SetLength(FRules, Length(FRules) + 1);
    FRules[High(FRules)] := Rule;
  end;
end;

procedure TLWPTLintRulePolicy.Apply(const AProject: Integer);
var
  Config: TLWPTLintPolicy;
  Rule: TLWPTLintRule;
  Reference: string;
  Override: TLWPTLintOverride;
  Found: Boolean;
begin
  Config := FScope.Projects[AProject].Lint;
  if (AProject <> 0) and Config.Inherit then
    for Rule in FRules do Rule.Severity[AProject] := Rule.Severity[0];
  for Reference in Config.RuleSets do Add(AProject, Reference);
  for Override in Config.Overrides do
  begin
    Found := False;
    for Rule in FRules do
      if (Rule.Severity[AProject] <> '') and
        (Rule.RuleSet + '.' + Rule.Name = Override.RuleID) then
      begin
        Rule.Severity[AProject] := Override.Severity;
        Found := True;
        Break;
      end;
    if not Found then
      raise ELWPTLintError.CreateFmt('%s: [lint.severity] unknown rule "%s"',
        [FScope.Projects[AProject].RelativeRoot, Override.RuleID]);
  end;
end;

function TLWPTLintRulePolicy.Enabled(const ARule: TLWPTLintRule): Boolean;
var
  I: Integer;
begin
  for I := 0 to High(FActive) do
    if FActive[I] and (ARule.Severity[I] <> '') then Exit(True);
  Result := False;
end;

function TLWPTLintRulePolicy.Run(const ASelected: TLWPTAnalysisFileArray; const AMaxItems: Integer;
  var AMetadata: TLWPTAnalysisMetadata): TLWPTLintReport;
var
  Rule: TLWPTLintRule;
  Active: array of TLWPTLintRule;
  I: Integer;
  Snapshot: TLWPTLintSnapshot;
  Engine: TLWPTLintInterpreter;
begin
  Result := Default(TLWPTLintReport);
  Active := nil;
  Snapshot := nil;
  Engine := nil;
  try
    for Rule in FRules do
    begin
      for I := 0 to High(Rule.Severity) do
        if Rule.Severity[I] <> '' then
        begin
          AddAnalysisConfigurationValue(AMetadata, FScope.Projects[I].Name,
            'lint.severity.' + Rule.RuleSet + '.' + Rule.Name,
            Rule.Severity[I], FScope.Projects[I].RelativeRoot);
          if Rule.Severity[I] = 'off' then Rule.Severity[I] := '';
        end;
      if not Enabled(Rule) then Continue;
      SetLength(Active, Length(Active) + 1);
      Active[High(Active)] := Rule;
    end;
    if Active = nil then Exit;
    Snapshot := TLWPTLintSnapshot.Create(FScope, ASelected, AMaxItems);
    Engine := TLWPTLintInterpreter.Create(Snapshot.Files);
    Engine.Run(Active);
    Result := Engine.Report;
  finally
    Engine.Free;
    Snapshot.Free;
  end;
end;

function CompareFindings(const A, B: TLWPTLintFinding): Integer;
begin
  Result := CompareStr(A.Path, B.Path);
  if Result = 0 then Result := A.Line - B.Line;
  if Result = 0 then Result := A.Column - B.Column;
  if Result = 0 then Result := CompareStr(A.RuleSet, B.RuleSet);
  if Result = 0 then Result := CompareStr(A.Rule, B.Rule);
  if Result = 0 then Result := CompareStr(A.Message, B.Message);
end;

procedure SortFindings(var AFindings: TLWPTLintFindings; const AFirst, ALast: Integer);
var
  I, J: Integer;
  Pivot, Temporary: TLWPTLintFinding;
begin
  if AFirst >= ALast then Exit;
  I := AFirst;
  J := ALast;
  Pivot := AFindings[I + (J - I) div 2];
  repeat
    while CompareFindings(AFindings[I], Pivot) < 0 do Inc(I);
    while CompareFindings(AFindings[J], Pivot) > 0 do Dec(J);
    if I <= J then
    begin
      Temporary := AFindings[I];
      AFindings[I] := AFindings[J];
      AFindings[J] := Temporary;
      Inc(I);
      Dec(J);
    end;
  until I > J;
  SortFindings(AFindings, AFirst, J);
  SortFindings(AFindings, I, ALast);
end;

function AnalyzeLint(const AScope: TLWPTAnalysisScope; const ASelectors: TStrings;
  out AMetadata: TLWPTAnalysisMetadata; const AMaxItems: Integer): TLWPTLintReport;
var
  Policy: TLWPTLintRulePolicy;
  Selected: TLWPTAnalysisScope;
  Entry: TLWPTAnalysisFile;
  Selector: string;

  procedure CheckPath(const APath: string);
  begin
    if (APath <> '') and not IsWellFormedTreePath(APath) then
      raise ELWPTLintError.Create('lint requires a UTF-8 path (escaped bytes): '
        + EscapeTreePath(APath));
  end;

begin
  if ASelectors <> nil then
    for Selector in ASelectors do CheckPath(Selector);
  Selected := AScope;
  Selected.Files := SelectFiles(AScope, ASelectors);
  for Entry in Selected.Files do CheckPath(Entry.RootRelativePath);
  AMetadata := AnalysisMetadataFromScope('lint', LintReportVersion, Selected);
  Policy := TLWPTLintRulePolicy.Create(AScope, Selected.Files);
  try
    Result := Policy.Run(Selected.Files, AMaxItems, AMetadata);
  finally
    Policy.Free;
  end;
  SortFindings(Result.Findings, 0, High(Result.Findings));
  if Result.RulesRun = 0 then AMetadata.ThresholdOutcome := atoNotConfigured
  else if Result.Failed then AMetadata.ThresholdOutcome := atoFailed
  else AMetadata.ThresholdOutcome := atoPassed;
end;

end.

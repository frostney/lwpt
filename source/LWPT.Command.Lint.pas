{ Lint output is committed only after evaluation finishes. A rule or
  analysis error never appears as a partial set of successful findings. }
unit LWPT.Command.Lint;

{$I Shared.inc}
{$J-}

interface

uses
  Classes;

function CmdLint(const AManifestPath: string; const ASelectors: TStrings;
  const AJSON: Boolean): Integer;

implementation

uses
  SysUtils,

  LWPT.Analysis.JSON,
  LWPT.Analysis.Scope,
  LWPT.Command.Selection,
  LWPT.Lint,
  LWPT.Lint.Model,
  LWPT.OutputRenderer,
  LWPT.SourceSelection;

function LintJSON(const AReport: TLWPTLintReport): string;
var
  Finding: TLWPTLintFinding;
  Buffer: TStringStream;
  First: Boolean;
begin
  Buffer := TStringStream.Create('');
  try
    Buffer.WriteString('{"rulesRun":' + IntToStr(AReport.RulesRun) + ',"findings":[');
    First := True;
    for Finding in AReport.Findings do
    begin
      if not First then Buffer.WriteString(',');
      First := False;
      Buffer.WriteString('{"ruleset":' + JSONString(Finding.RuleSet)
        + ',"rule":' + JSONString(Finding.Rule)
        + ',"project":' + JSONString(Finding.ProjectName)
        + ',"path":' + JSONString(Finding.Path)
        + ',"line":' + IntToStr(Finding.Line)
        + ',"column":' + IntToStr(Finding.Column)
        + ',"severity":' + JSONString(Finding.Severity)
        + ',"message":' + JSONString(Finding.Message) + '}');
    end;
    Buffer.WriteString(']}');
    Result := Buffer.DataString;
  finally
    Buffer.Free;
  end;
end;

function CountLabel(const ACount: Integer; const ANoun: string): string;
begin
  Result := IntToStr(ACount) + ' ' + ANoun;
  if ACount <> 1 then Result := Result + 's';
end;

procedure PrintFindings(const AReport: TLWPTLintReport; const AFileCount: Integer);
var
  Finding: TLWPTLintFinding;
begin
  for Finding in AReport.Findings do
    WriteCommandResultLine(Format('%s:%d:%d: %s [%s.%s] %s (%s)',
      [ListingText(Finding.Path), Finding.Line, Finding.Column, Finding.Severity,
       Finding.RuleSet, Finding.Rule, ListingText(Finding.Message), ListingText(Finding.ProjectName)]));
  WriteCommandResultLine('lint: ' + CountLabel(AReport.RulesRun, 'rule') + ' run, '
    + CountLabel(AFileCount, 'file') + ', ' + CountLabel(Length(AReport.Findings), 'finding'));
end;

function LintProject(const AManifestPath: string; const ASelectors: TStrings;
  const AJSON: Boolean): Integer;
var
  Scope: TLWPTAnalysisScope;
  Metadata: TLWPTAnalysisMetadata;
  Report: TLWPTLintReport;
begin
  Scope := ResolveAnalysisScope(AManifestPath);
  try
    Report := AnalyzeLint(Scope, ASelectors, Metadata);
  except
    on E: Exception do
    begin
      if not AJSON then raise;
      if Metadata.CommandName = '' then
      begin
        Scope.Files := nil;
        Metadata := AnalysisMetadataFromScope('lint', LintReportVersion, Scope);
      end;
      Metadata.ThresholdOutcome := atoFailed;
      AddAnalysisDiagnostic(Metadata, E.Message);
      WriteCommandResult(SerializeAnalysisEnvelope(Metadata, LintJSON(Default(TLWPTLintReport))));
      Exit(1);
    end;
  end;
  if AJSON then WriteCommandResult(SerializeAnalysisEnvelope(Metadata, LintJSON(Report)))
  else PrintFindings(Report, Length(Metadata.Files));
  if Report.Failed then Result := 1 else Result := 0;
end;

function CmdLint(const AManifestPath: string; const ASelectors: TStrings;
  const AJSON: Boolean): Integer;
{$IFDEF UNIX}
var
  Encoding: TLWPTQueryEncoding;
begin
  { Keep Pascal's filename routines on native separators for discovery,
    ownership, selectors and includes throughout this foreground command. }
  Encoding := TLWPTQueryEncoding.Create;
  try
    Encoding.Enter(True);
    Result := LintProject(AManifestPath, ASelectors, AJSON);
  finally
    Encoding.Free;
  end;
end;
{$ELSE}
begin
  Result := RunWithSourceSelectors('lint', AManifestPath, ASelectors, AJSON, @LintProject);
end;
{$ENDIF}

end.

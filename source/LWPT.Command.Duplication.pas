{ LWPT.Command.Duplication — manifest-scoped clone-report entrypoint. }
unit LWPT.Command.Duplication;

{$I Shared.inc}
{$J-}

interface

function CmdDuplication(const AManifestPath: string;
  const AJSON: Boolean): Integer;

implementation

uses
  SysUtils,

  LWPT.Analysis.JSON,
  LWPT.Analysis.Scope,
  LWPT.Duplication,
  LWPT.Manifest,
  LWPT.OutputRenderer;

function CmdDuplication(const AManifestPath: string;
  const AJSON: Boolean): Integer;
var
  ConfigurationIndex, DiagnosticIndex: Integer;
  Metadata: TLWPTAnalysisMetadata;
  Report: TLWPTDuplicationReport;
  Scope: TLWPTAnalysisScope;
begin
  Scope := ResolveAnalysisScope(AManifestPath);
  Report := AnalyzeDuplication(Scope);
  Scope.Files := Report.Files;
  if AJSON then
  begin
    Metadata := AnalysisMetadataFromScope('duplication',
      DUPLICATION_REPORT_SCHEMA_VERSION, Scope);
    AddPathConfiguration(Metadata, Scope, acDuplication);
    for ConfigurationIndex := 0 to High(Report.Configurations) do
    begin
      AddAnalysisConfigurationValue(Metadata,
        Report.Configurations[ConfigurationIndex].ProjectName,
        'duplication.minimum-tokens', IntToStr(
          Report.Configurations[ConfigurationIndex].MinimumTokens),
        Scope.Projects[ConfigurationIndex].RelativeRoot);
      if Report.Configurations[ConfigurationIndex].
        MaximumPercentConfigured then
        AddAnalysisConfigurationValue(Metadata,
          Report.Configurations[ConfigurationIndex].ProjectName,
          'duplication.maximum-percent', IntToStr(
            Report.Configurations[ConfigurationIndex].MaximumPercent),
          Scope.Projects[ConfigurationIndex].RelativeRoot);
    end;
    if Report.ThresholdConfigured then
      if Report.ThresholdFailed then
        Metadata.ThresholdOutcome := atoFailed
      else
        Metadata.ThresholdOutcome := atoPassed
    else
      Metadata.ThresholdOutcome := atoNotConfigured;
    for DiagnosticIndex := 0 to High(Report.Diagnostics) do
      AddAnalysisDiagnostic(Metadata, Report.Diagnostics[DiagnosticIndex]);
    WriteCommandResult(SerializeAnalysisEnvelope(Metadata,
      DuplicationReportJSON(Report)))
  end
  else
    WriteCommandResult(DuplicationReportHuman(Report));
  if Report.ThresholdFailed then Result := 1 else Result := 0;
end;

end.

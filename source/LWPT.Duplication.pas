{ LWPT.Duplication — deterministic Type-2 Pascal clone analysis. }
unit LWPT.Duplication;

{$I Shared.inc}
{$J-}

interface

uses
  LWPT.Analysis.Scope,
  LWPT.Core,
  LWPT.Manifest;

const
  DUPLICATION_MINIMUM_TOKEN_FLOOR =
    MANIFEST_DUPLICATION_MINIMUM_TOKEN_FLOOR;
  DUPLICATION_REPORT_SCHEMA_VERSION = 1;

type
  TLWPTDuplicationConfiguration = record
    ProjectName: string;
    MinimumTokens: Integer;
    MaximumPercentConfigured: Boolean;
    MaximumPercent: Integer;
  end;
  TLWPTDuplicationConfigurationArray =
    array of TLWPTDuplicationConfiguration;

  TLWPTCloneOccurrence = record
    DocumentIndex: Integer; { internal owner; intentionally not serialized }
    FileName: string;
    RegionKind: string;
    StartLine: Integer;
    StartColumn: Integer;
    EndLine: Integer;
    EndColumn: Integer;
  end;
  TLWPTCloneOccurrenceArray = array of TLWPTCloneOccurrence;

  TLWPTCloneGroup = record
    TokenCount: Integer;
    Occurrences: TLWPTCloneOccurrenceArray;
  end;
  TLWPTCloneGroupArray = array of TLWPTCloneGroup;

  TLWPTDuplicationProjectSummary = record
    ProjectName, Owner: string;
    TotalTokens: Int64;
    DuplicateTokens: Int64;
  end;
  TLWPTDuplicationProjectSummaryArray =
    array of TLWPTDuplicationProjectSummary;

  TLWPTDuplicationReport = record
    Files: TLWPTAnalysisFileArray;
    Configurations: TLWPTDuplicationConfigurationArray;
    Groups: TLWPTCloneGroupArray;
    Projects: TLWPTDuplicationProjectSummaryArray;
    TotalTokens: Int64;
    DuplicateTokens: Int64;
    ThresholdConfigured: Boolean;
    ThresholdFailed: Boolean;
    Diagnostics: TStringArray;
  end;

function AnalyzeDuplication(const AScope: TLWPTAnalysisScope):
  TLWPTDuplicationReport;
function DuplicationReportHuman(const AReport: TLWPTDuplicationReport):
  string;
function DuplicationReportJSON(const AReport: TLWPTDuplicationReport):
  string;

implementation

uses
  Classes,
  SysUtils,

  LWPT.Analysis.JSON,
  LWPT.Analysis.Pascal,
  LWPT.Duplication.Matches;

type
  TIntegerArray = array of Integer;

  TAnalyzedDocument = record
    MinimumTokens: Integer;
    ProjectIndex: Integer;
    RootRelativePath: string;
    Document: TLWPTPascalDocument;
    FirstToken: Integer; { position in the token stream of all documents }
  end;
  TAnalyzedDocumentArray = array of TAnalyzedDocument;

  TRegionReference = record
    DocumentIndex: Integer;
    RegionIndex: Integer;
  end;
  TRegionReferenceArray = array of TRegionReference;

  { Numbers distinct token identities in order of first use. }
  TTokenIdentities = record
    Count: Integer;
    Keys: TStringArray;
    Slots: TIntegerArray;
  end;

function ReadSourceText(const APath: string): string;
var
  Stream: TFileStream;
begin
  try
    Stream := TFileStream.Create(APath, fmOpenRead or fmShareDenyWrite);
    try
      SetLength(Result, Stream.Size);
      if Stream.Size > 0 then Stream.ReadBuffer(Result[1], Stream.Size);
    finally
      Stream.Free;
    end;
  except
    on E: Exception do
      raise ELWPTError.CreateFmt('failed to read analysis source "%s": %s',
        [APath, E.Message]);
  end;
end;

function LoadConfigurations(const AScope: TLWPTAnalysisScope):
  TLWPTDuplicationConfigurationArray;
var
  Values: TLWPTAnalysisValues;
  ProjectIndex: Integer;
begin
  Result := nil;
  SetLength(Result, Length(AScope.Projects));
  for ProjectIndex := 0 to High(AScope.Projects) do
  begin
    Values := AScope.Projects[ProjectIndex].Configuration.Policies[acDuplication].Defaults;
    Result[ProjectIndex].MinimumTokens := Values[alsMinimumTokens];
    Result[ProjectIndex].MaximumPercentConfigured := Values[alsMaximumPercent] >= 0;
    if Result[ProjectIndex].MaximumPercentConfigured then
      Result[ProjectIndex].MaximumPercent := Values[alsMaximumPercent];
    Result[ProjectIndex].ProjectName := AScope.Projects[ProjectIndex].Name;
  end;
end;

function ParameterizedToken(const AKind: TLWPTPascalTokenKind): Boolean;
begin
  Result := AKind in [ptIdentifier, ptNumber, ptString];
end;

function TokenIdentityKey(const AToken: TLWPTPascalToken): string;
begin
  Result := Chr(Ord(AToken.Kind) + 1) + ':' + AToken.Text;
end;

{$PUSH}{$Q-}{$R-}
function IdentityHash(const AKey: string): DWord;
var
  CharacterIndex: Integer;
begin
  Result := 2166136261;
  for CharacterIndex := 1 to Length(AKey) do
    Result := (Result xor Ord(AKey[CharacterIndex])) * 16777619;
  Result := Result xor (Result shr 15);
end;
{$POP}

function IdentitySlot(const AIdentities: TTokenIdentities;
  const AKey: string): Integer;
begin
  Result := Integer(IdentityHash(AKey) and DWord(High(AIdentities.Slots)));
  while (AIdentities.Slots[Result] > 0)
    and (AIdentities.Keys[AIdentities.Slots[Result] - 1] <> AKey) do
    Result := (Result + 1) and High(AIdentities.Slots);
end;

function TokenIdentity(var AIdentities: TTokenIdentities;
  const AKey: string): Integer;
var
  KeyIndex, Slot: Integer;
begin
  if AIdentities.Count * 2 >= Length(AIdentities.Slots) then
  begin
    Slot := Length(AIdentities.Slots) * 2;
    if Slot = 0 then Slot := 1024;
    AIdentities.Slots := nil;
    SetLength(AIdentities.Slots, Slot);
    SetLength(AIdentities.Keys, Slot);
    for KeyIndex := 0 to AIdentities.Count - 1 do
      AIdentities.Slots[IdentitySlot(AIdentities,
        AIdentities.Keys[KeyIndex])] := KeyIndex + 1;
  end;
  Slot := IdentitySlot(AIdentities, AKey);
  if AIdentities.Slots[Slot] = 0 then
  begin
    AIdentities.Keys[AIdentities.Count] := AKey;
    Inc(AIdentities.Count);
    AIdentities.Slots[Slot] := AIdentities.Count;
  end;
  Result := AIdentities.Slots[Slot] - 1;
end;

{ Lay all documents out as one token stream. Renameable tokens match by kind
  and by the distance to their previous use in the same document. }
function BuildMatchTokens(var ADocuments: TAnalyzedDocumentArray):
  TLWPTMatchTokenArray;
var
  DocumentIndex, Identity, Position, TokenIndex: Integer;
  Identities: TTokenIdentities;
  LastUse: TIntegerArray;
  Token: TLWPTPascalToken;
begin
  Position := 0;
  for DocumentIndex := 0 to High(ADocuments) do
  begin
    ADocuments[DocumentIndex].FirstToken := Position;
    Inc(Position, Length(ADocuments[DocumentIndex].Document.Tokens));
  end;
  Result := nil;
  SetLength(Result, Position);
  Identities := Default(TTokenIdentities);
  LastUse := nil;
  for DocumentIndex := 0 to High(ADocuments) do
    for TokenIndex := 0 to High(ADocuments[DocumentIndex].Document.Tokens) do
    begin
      Token := ADocuments[DocumentIndex].Document.Tokens[TokenIndex];
      Position := ADocuments[DocumentIndex].FirstToken + TokenIndex;
      Identity := TokenIdentity(Identities, TokenIdentityKey(Token));
      Result[Position].Code := QWord(Ord(Token.Kind) + 1) shl 32;
      Result[Position].Previous := -1;
      if not ParameterizedToken(Token.Kind) then
      begin
        Inc(Result[Position].Code, QWord(Identity));
        Continue;
      end;
      if Identity >= Length(LastUse) then
        SetLength(LastUse, Identity * 2 + 1024);
      { LastUse counts from one, so an unused name reads as zero. }
      if LastUse[Identity] > ADocuments[DocumentIndex].FirstToken then
        Result[Position].Previous := LastUse[Identity] - 1;
      LastUse[Identity] := Position + 1;
    end;
end;

procedure BuildMatchRegions(const ADocuments: TAnalyzedDocumentArray;
  out ARegions: TLWPTMatchRegionArray;
  out AReferences: TRegionReferenceArray);
var
  Count, DocumentIndex, RegionIndex: Integer;
  Region: TLWPTPascalRegion;
begin
  Count := 0;
  for DocumentIndex := 0 to High(ADocuments) do
    Inc(Count, Length(ADocuments[DocumentIndex].Document.Regions));
  SetLength(ARegions, Count);
  SetLength(AReferences, Count);
  Count := 0;
  for DocumentIndex := 0 to High(ADocuments) do
    for RegionIndex := 0 to High(ADocuments[DocumentIndex].Document.Regions) do
    begin
      Region := ADocuments[DocumentIndex].Document.Regions[RegionIndex];
      if Region.Tokens.EndToken - Region.Tokens.StartToken
        < ADocuments[DocumentIndex].MinimumTokens then Continue;
      ARegions[Count].StartToken := ADocuments[DocumentIndex].FirstToken
        + Region.Tokens.StartToken;
      ARegions[Count].EndToken := ADocuments[DocumentIndex].FirstToken
        + Region.Tokens.EndToken;
      ARegions[Count].MinimumTokens := ADocuments[DocumentIndex].MinimumTokens;
      ARegions[Count].Family := Ord(PascalRegionIsExecutable(Region.Kind));
      AReferences[Count].DocumentIndex := DocumentIndex;
      AReferences[Count].RegionIndex := RegionIndex;
      Inc(Count);
    end;
  SetLength(ARegions, Count);
  SetLength(AReferences, Count);
end;

function RegionKindName(const AKind: TLWPTPascalRegionKind): string;
begin
  case AKind of
    pgUnitDeclarations: Result := 'unit-declarations';
    pgRoutineDeclarations: Result := 'routine-declarations';
    pgRoutineBody: Result := 'routine-body';
    pgProgramBody: Result := 'program-body';
    pgInitialization: Result := 'initialization';
    pgFinalization: Result := 'finalization';
  end;
end;

function RegionContaining(const ARegions: TLWPTMatchRegionArray;
  const APosition: Integer): Integer;
var
  HighIndex, MiddleIndex: Integer;
begin
  Result := 0;
  HighIndex := High(ARegions);
  while Result < HighIndex do
  begin
    MiddleIndex := Result + (HighIndex - Result) div 2;
    if ARegions[MiddleIndex].EndToken <= APosition then
      Result := MiddleIndex + 1
    else HighIndex := MiddleIndex;
  end;
end;

procedure ReportGroups(var AReport: TLWPTDuplicationReport;
  var ADocuments: TAnalyzedDocumentArray);
var
  EndLocation, StartLocation: TLWPTPascalToken;
  GroupIndex, OccurrenceIndex, StartToken: Integer;
  Groups: TLWPTMatchGroupArray;
  Reference: TRegionReference;
  References: TRegionReferenceArray;
  Regions: TLWPTMatchRegionArray;
  Tokens: TLWPTMatchTokenArray;
begin
  Tokens := BuildMatchTokens(ADocuments);
  BuildMatchRegions(ADocuments, Regions, References);
  Groups := SelectMatchGroups(Tokens, Regions);
  SetLength(AReport.Groups, Length(Groups));
  for GroupIndex := 0 to High(Groups) do
  begin
    AReport.Groups[GroupIndex].TokenCount := Groups[GroupIndex].TokenCount;
    SetLength(AReport.Groups[GroupIndex].Occurrences,
      Length(Groups[GroupIndex].Starts));
    for OccurrenceIndex := 0 to High(Groups[GroupIndex].Starts) do
    begin
      Reference := References[RegionContaining(Regions,
        Groups[GroupIndex].Starts[OccurrenceIndex])];
      StartToken := Groups[GroupIndex].Starts[OccurrenceIndex]
        - ADocuments[Reference.DocumentIndex].FirstToken;
      StartLocation := ADocuments[Reference.DocumentIndex].Document.Tokens[
        StartToken];
      EndLocation := ADocuments[Reference.DocumentIndex].Document.Tokens[
        StartToken + Groups[GroupIndex].TokenCount - 1];
      with AReport.Groups[GroupIndex].Occurrences[OccurrenceIndex] do
      begin
        DocumentIndex := Reference.DocumentIndex;
        FileName := ADocuments[Reference.DocumentIndex].RootRelativePath;
        RegionKind := RegionKindName(ADocuments[Reference.DocumentIndex].
          Document.Regions[Reference.RegionIndex].Kind);
        StartLine := StartLocation.Line;
        StartColumn := StartLocation.Column;
        EndLine := EndLocation.Line;
        EndColumn := EndLocation.Column;
      end;
    end;
    Inc(AReport.DuplicateTokens, Int64(Groups[GroupIndex].TokenCount)
      * (Length(Groups[GroupIndex].Starts) - 1));
  end;
end;

procedure AddDiagnostic(var AValues: TStringArray; const AValue: string);
var
  Count: Integer;
begin
  Count := Length(AValues);
  SetLength(AValues, Count + 1);
  AValues[Count] := AValue;
end;

function PercentHundredths(const ADuplicateTokens,
  ATotalTokens: Int64): Int64;
begin
  if ATotalTokens = 0 then Exit(0);
  Result := (ADuplicateTokens * 10000) div ATotalTokens;
end;

function FormatPercent(const ADuplicateTokens, ATotalTokens: Int64): string;
var
  Hundredths: Int64;
  Fraction: string;
begin
  Hundredths := PercentHundredths(ADuplicateTokens, ATotalTokens);
  Fraction := IntToStr(Hundredths mod 100);
  if Length(Fraction) = 1 then Fraction := '0' + Fraction;
  Result := IntToStr(Hundredths div 100) + '.' + Fraction;
end;

procedure ComputeProjectSummaries(const AScope: TLWPTAnalysisScope;
  const ADocuments: TAnalyzedDocumentArray;
  var AReport: TLWPTDuplicationReport);
var
  DocumentIndex, GroupIndex, OccurrenceIndex, ProjectIndex: Integer;
  ProjectOccurrenceCounts: TIntegerArray;
begin
  SetLength(AReport.Projects, Length(AScope.Projects));
  SetLength(ProjectOccurrenceCounts, Length(AScope.Projects));
  for ProjectIndex := 0 to High(AScope.Projects) do
  begin
    AReport.Projects[ProjectIndex].ProjectName :=
      AScope.Projects[ProjectIndex].Name;
    AReport.Projects[ProjectIndex].Owner :=
      AScope.Projects[ProjectIndex].RelativeRoot;
  end;
  for DocumentIndex := 0 to High(ADocuments) do
    for GroupIndex := 0 to High(ADocuments[DocumentIndex].Document.Regions) do
      Inc(AReport.Projects[ADocuments[DocumentIndex].ProjectIndex].TotalTokens,
        ADocuments[DocumentIndex].Document.Regions[GroupIndex].Tokens.EndToken
        - ADocuments[DocumentIndex].Document.Regions[GroupIndex].Tokens.StartToken);
  for GroupIndex := 0 to High(AReport.Groups) do
  begin
    FillChar(ProjectOccurrenceCounts[0], Length(ProjectOccurrenceCounts)
      * SizeOf(ProjectOccurrenceCounts[0]), 0);
    for OccurrenceIndex := 0 to High(AReport.Groups[GroupIndex].Occurrences) do
    begin
      DocumentIndex := AReport.Groups[GroupIndex].Occurrences[
        OccurrenceIndex].DocumentIndex;
      Inc(ProjectOccurrenceCounts[ADocuments[DocumentIndex].ProjectIndex]);
    end;
    for ProjectIndex := 0 to High(AReport.Projects) do
      if ProjectOccurrenceCounts[ProjectIndex] > 1 then
        Inc(AReport.Projects[ProjectIndex].DuplicateTokens,
          Int64(AReport.Groups[GroupIndex].TokenCount)
          * (ProjectOccurrenceCounts[ProjectIndex] - 1));
  end;
end;

function GateScope(const AIndex: Integer): string;
begin
  if AIndex = 0 then Result := 'aggregate'
  else Result := 'workspace';
end;

function GateLabel(const AReport: TLWPTDuplicationReport;
  const AIndex: Integer): string;
begin
  Result := Format('%s "%s" (%s)', [GateScope(AIndex),
    AReport.Projects[AIndex].ProjectName, AReport.Projects[AIndex].Owner]);
end;

procedure EvaluateThresholds(var AReport: TLWPTDuplicationReport);
var
  ConfigurationIndex: Integer;
  DuplicateTokens, TotalTokens: Int64;
begin
  for ConfigurationIndex := 0 to High(AReport.Configurations) do
  begin
    if not AReport.Configurations[ConfigurationIndex].
      MaximumPercentConfigured then Continue;
    AReport.ThresholdConfigured := True;
    if ConfigurationIndex = 0 then
    begin
      DuplicateTokens := AReport.DuplicateTokens;
      TotalTokens := AReport.TotalTokens;
    end
    else
    begin
      DuplicateTokens := AReport.Projects[
        ConfigurationIndex].DuplicateTokens;
      TotalTokens := AReport.Projects[ConfigurationIndex].TotalTokens;
    end;
    if (TotalTokens > 0) and (DuplicateTokens * 100 >
      Int64(AReport.Configurations[ConfigurationIndex].MaximumPercent)
      * TotalTokens) then
    begin
      AReport.ThresholdFailed := True;
      AddDiagnostic(AReport.Diagnostics, Format('%s duplication '
        + '%s%% exceeds configured maximum %d%% (%d of %d tokens)',
        [GateLabel(AReport, ConfigurationIndex), FormatPercent(DuplicateTokens,
          TotalTokens), AReport.Configurations[
          ConfigurationIndex].MaximumPercent, DuplicateTokens, TotalTokens]));
    end;
  end;
end;

function AnalyzeDuplication(const AScope: TLWPTAnalysisScope):
  TLWPTDuplicationReport;
var
  Documents: TAnalyzedDocumentArray;
  FileIndex, RegionIndex: Integer;
begin
  Result := Default(TLWPTDuplicationReport);
  Result.Configurations := LoadConfigurations(AScope);
  Result.Files := CommandFiles(AScope, acDuplication);
  SetLength(Documents, Length(Result.Files));
  for FileIndex := 0 to High(Result.Files) do
  begin
    Documents[FileIndex].ProjectIndex := Result.Files[FileIndex].ProjectIndex;
    Documents[FileIndex].MinimumTokens := Result.Files[FileIndex].Values[alsMinimumTokens];
    Documents[FileIndex].RootRelativePath := Result.Files[FileIndex].RootRelativePath;
    Documents[FileIndex].Document := AnalyzePascal(ReadSourceText(
      Result.Files[FileIndex].AbsolutePath), Result.Files[FileIndex].RootRelativePath);
    for RegionIndex := 0 to High(Documents[FileIndex].Document.Regions) do
      Inc(Result.TotalTokens, Documents[FileIndex].Document.Regions[
        RegionIndex].Tokens.EndToken - Documents[FileIndex].Document.Regions[
          RegionIndex].Tokens.StartToken);
  end;
  ReportGroups(Result, Documents);
  ComputeProjectSummaries(AScope, Documents, Result);
  EvaluateThresholds(Result);
end;

function DuplicationReportHuman(const AReport: TLWPTDuplicationReport):
  string;
var
  ConfigurationIndex, GroupIndex, OccurrenceIndex: Integer;
  Occurrence: TLWPTCloneOccurrence;
begin
  Result := Format('Duplication: %d duplicate tokens of %d (%s%%) in %d '
    + 'clone groups'#10, [AReport.DuplicateTokens, AReport.TotalTokens,
    FormatPercent(AReport.DuplicateTokens, AReport.TotalTokens),
    Length(AReport.Groups)]);
  for ConfigurationIndex := 0 to High(AReport.Configurations) do
  begin
    Result := Result + Format('Policy %s: minimum %d tokens',
      [GateLabel(AReport, ConfigurationIndex),
       AReport.Configurations[ConfigurationIndex].MinimumTokens]);
    if AReport.Configurations[ConfigurationIndex].
      MaximumPercentConfigured then
      Result := Result + Format(', maximum %d%%', [AReport.Configurations[
        ConfigurationIndex].MaximumPercent]);
    Result := Result + #10;
  end;
  for GroupIndex := 0 to High(AReport.Groups) do
  begin
    Result := Result + Format('Clone %d: %d tokens, %d occurrences'#10,
      [GroupIndex + 1, AReport.Groups[GroupIndex].TokenCount,
      Length(AReport.Groups[GroupIndex].Occurrences)]);
    for OccurrenceIndex := 0 to
      High(AReport.Groups[GroupIndex].Occurrences) do
    begin
      Occurrence := AReport.Groups[GroupIndex].Occurrences[OccurrenceIndex];
      Result := Result + Format('  %s:%d:%d-%d:%d [%s]',
        [Occurrence.FileName, Occurrence.StartLine,
        Occurrence.StartColumn, Occurrence.EndLine, Occurrence.EndColumn,
        Occurrence.RegionKind]);
      with AReport.Files[Occurrence.DocumentIndex] do
        if Patterns[alsMinimumTokens] <> '' then
          Result := Result + ' [rule ' + JSONString(Patterns[alsMinimumTokens])
            + ', minimum-tokens ' + IntToStr(Values[alsMinimumTokens]) + ']';
      Result := Result + #10;
    end;
  end;
  for GroupIndex := 0 to High(AReport.Diagnostics) do
    Result := Result + 'Threshold: ' + AReport.Diagnostics[GroupIndex] + #10;
end;

function DuplicationReportJSON(const AReport: TLWPTDuplicationReport):
  string;
var
  GroupIndex, OccurrenceIndex, ProjectIndex: Integer;
  Occurrence: TLWPTCloneOccurrence;
begin
  Result := '{"minimumTokenFloor":'
    + IntToStr(DUPLICATION_MINIMUM_TOKEN_FLOOR)
    + ',"totalTokens":' + IntToStr(AReport.TotalTokens)
    + ',"duplicateTokens":' + IntToStr(AReport.DuplicateTokens)
    + ',"duplicationPercent":'
    + FormatPercent(AReport.DuplicateTokens, AReport.TotalTokens)
    + ',"projects":[';
  for ProjectIndex := 0 to High(AReport.Projects) do
  begin
    if ProjectIndex > 0 then Result := Result + ',';
    Result := Result + '{"name":'
      + JSONString(AReport.Projects[ProjectIndex].ProjectName)
      + ',"owner":' + JSONString(AReport.Projects[ProjectIndex].Owner)
      + ',"gateScope":' + JSONString(GateScope(ProjectIndex))
      + ',"minimumTokens":'
      + IntToStr(AReport.Configurations[ProjectIndex].MinimumTokens)
      + ',"maximumPercent":';
    if AReport.Configurations[ProjectIndex].MaximumPercentConfigured then
      Result := Result + IntToStr(AReport.Configurations[
        ProjectIndex].MaximumPercent)
    else
      Result := Result + 'null';
    Result := Result + ',"totalTokens":'
      + IntToStr(AReport.Projects[ProjectIndex].TotalTokens)
      + ',"duplicateTokens":'
      + IntToStr(AReport.Projects[ProjectIndex].DuplicateTokens) + '}';
  end;
  Result := Result + '],"groups":[';
  for GroupIndex := 0 to High(AReport.Groups) do
  begin
    if GroupIndex > 0 then Result := Result + ',';
    Result := Result + '{"tokens":'
      + IntToStr(AReport.Groups[GroupIndex].TokenCount)
      + ',"occurrences":[';
    for OccurrenceIndex := 0 to
      High(AReport.Groups[GroupIndex].Occurrences) do
    begin
      if OccurrenceIndex > 0 then Result := Result + ',';
      Occurrence := AReport.Groups[GroupIndex].Occurrences[OccurrenceIndex];
      Result := Result + '{"file":' + JSONString(Occurrence.FileName)
        + ',"region":' + JSONString(Occurrence.RegionKind)
        + ',"minimumTokens":' + IntToStr(AReport.Files[
          Occurrence.DocumentIndex].Values[alsMinimumTokens])
        + ',"rule":' + JSONString(AReport.Files[
          Occurrence.DocumentIndex].Patterns[alsMinimumTokens])
        + ',"start":{"line":' + IntToStr(Occurrence.StartLine)
        + ',"column":' + IntToStr(Occurrence.StartColumn)
        + '},"end":{"line":' + IntToStr(Occurrence.EndLine)
        + ',"column":' + IntToStr(Occurrence.EndColumn) + '}}';
    end;
    Result := Result + ']}';
  end;
  Result := Result + ']}';
end;

end.

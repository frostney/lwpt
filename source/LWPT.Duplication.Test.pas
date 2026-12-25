{ LWPT.Duplication.Test — Type-2 clone detector and policy coverage. }
program LWPT.Duplication.Test;

{$I Shared.inc}

uses
  Classes,
  SysUtils,

  LWPT.Analysis.JSON,
  LWPT.Analysis.Scope,
  LWPT.Core,
  LWPT.Duplication,
  LWPT.Manifest,
  TestingPascalLibrary,
  Tests.Scratch;

type
  TDuplicationTests = class(TTestSuite)
  private
    FRoot: string;
    procedure CreateProject(const AName, AConfiguration: string;
      const ASources: array of string);
    function ProjectPath(const AName: string): string;
    function RunProject(const AName: string): TLWPTDuplicationReport;
    procedure WriteText(const APath, AText: string);
  protected
    procedure BeforeAll; override;
    procedure AfterAll; override;
  public
    procedure SetupTests; override;
    procedure TestType2ClonesIgnorePresentationAndRenameConsistently;
    procedure TestInconsistentRenamingDoesNotMatch;
    procedure TestGroupRejectsInconsistentThirdOccurrence;
    procedure TestSameFileOccurrencesDoNotOverlap;
    procedure TestDeclarationAndExecutableRegionsDoNotMix;
    procedure TestNestedRoutineBoundariesAreNotCrossed;
    procedure TestRepetitiveSourceCompletesWithinPracticalBound;
    procedure TestFinalizationBeforeInitialization;
    procedure TestGeneratedTableCompletes;
    procedure TestGroupsMaximalNonOverlappingOccurrences;
    procedure TestConfiguredMinimumIncludesExactBoundary;
    procedure TestPerPathMinimumAndRatio;
    procedure TestMixedMinima;
    procedure TestOccupiedPair;
    procedure TestOverlappingPrefix;
    procedure TestEligibleTieBreak;
    procedure TestThresholdIsOptionalAndStrictlyExceeded;
    procedure TestManifestRejectsMinimumBelowFloor;
    procedure TestManifestRejectsNonIntegerMinimum;
    procedure TestManifestRejectsNegativeMaximum;
    procedure TestManifestRejectsNonTableDuplication;
    procedure TestManifestRejectsInvalidMaximumPercent;
    procedure TestReadFailureNamesAbsolutePath;
    procedure TestWorkspaceOverridesRootMinimumAndAnalysisExclusion;
    procedure TestWorkspaceInheritsOrReplacesRootDuplicationPolicy;
  end;

const
  BODY_ONE =
    'program One;'#10'var A, B, C: Integer;'#10'begin'#10
    + '  A := 1; B := A + 2; C := B * 3;'#10
    + '  if C > A then B := C - A;'#10
    + '  WriteLn(B);'#10'end.'#10;
  BODY_TWO =
    'PROGRAM Two;'#10'var Left, Right, Total: Integer;'#10'begin'#10
    + '  Left:=11; { ignored } Right := Left + 12;'#10
    + '  Total := Right * 13;'#10
    + '  IF Total > Left THEN Right := Total - Left;'#10
    + '  writeln(Right);'#10'end.'#10;
  BODY_THREE =
    'program Three;'#10'var X, Y, Z: Integer;'#10'begin'#10
    + '  X := 21; Y := X + 22; Z := Y * 23;'#10
    + '  if Z > X then Y := Z - X;'#10
    + '  WriteLn(Y);'#10'end.'#10;

procedure TDuplicationTests.WriteText(const APath, AText: string);
var
  Stream: TFileStream;
begin
  ForceDirectories(ExtractFileDir(APath));
  Stream := TFileStream.Create(APath, fmCreate);
  try
    if AText <> '' then Stream.WriteBuffer(AText[1], Length(AText));
  finally
    Stream.Free;
  end;
end;

function TDuplicationTests.ProjectPath(const AName: string): string;
begin
  Result := FRoot + '/' + AName;
end;

procedure TDuplicationTests.CreateProject(const AName,
  AConfiguration: string; const ASources: array of string);
var
  SourceIndex: Integer;
begin
  ForceDirectories(ProjectPath(AName) + '/source');
  WriteText(ProjectPath(AName) + '/' + MANIFEST_FILE,
    '[package]'#10'name = "' + AName + '"'#10'version = "1.0.0"'#10
    + 'units = ["source"]'#10 + AConfiguration);
  for SourceIndex := 0 to High(ASources) do
    WriteText(ProjectPath(AName) + '/source/program'
      + IntToStr(SourceIndex + 1) + '.lpr', ASources[SourceIndex]);
end;

function TDuplicationTests.RunProject(const AName: string):
  TLWPTDuplicationReport;
begin
  Result := AnalyzeDuplication(ResolveAnalysisScope(
    ProjectPath(AName) + '/' + MANIFEST_FILE));
end;

procedure TDuplicationTests.BeforeAll;
begin
  FRoot := CreateScratchRoot('duplication');
end;

procedure TDuplicationTests.AfterAll;
begin
  RecursiveDelete(FRoot);
end;

procedure TDuplicationTests.
  TestType2ClonesIgnorePresentationAndRenameConsistently;
var
  Report: TLWPTDuplicationReport;
begin
  CreateProject('type2', '[duplication]'#10'minimum-tokens = 25'#10,
    [BODY_ONE, BODY_TWO]);
  Report := RunProject('type2');
  Expect<Integer>(Length(Report.Groups)).ToBe(1);
  Expect<Integer>(Length(Report.Groups[0].Occurrences)).ToBe(2);
  Expect<Boolean>(Report.Groups[0].TokenCount >= 25).ToBe(True);
  Expect<string>(Report.Groups[0].Occurrences[0].FileName).ToBe(
    'source/program1.lpr');
  Expect<string>(Report.Groups[0].Occurrences[1].FileName).ToBe(
    'source/program2.lpr');
end;

procedure TDuplicationTests.TestInconsistentRenamingDoesNotMatch;
const
  INCONSISTENT =
    'program Broken;'#10'var Left, Right, Total: Integer;'#10'begin'#10
    + '  Left:=11; Right := Left + 12; Total := Right * 13;'#10
    + '  if Total > Right then Right := Total - Left;'#10
    + '  WriteLn(Right);'#10'end.'#10;
var
  Report: TLWPTDuplicationReport;
begin
  CreateProject('inconsistent',
    '[duplication]'#10'minimum-tokens = 25'#10,
    [BODY_ONE, INCONSISTENT]);
  Report := RunProject('inconsistent');
  Expect<Integer>(Length(Report.Groups)).ToBe(0);
  Expect<Int64>(Report.DuplicateTokens).ToBe(0);
end;

procedure TDuplicationTests.TestGroupRejectsInconsistentThirdOccurrence;
const
  INCOMPATIBLE =
    'program Third;'#10'var X, Y, Z: Integer;'#10'begin'#10
    + '  X := 21; Y := X + 22; Z := Y * 23;'#10
    + '  if Z > Y then Y := Z - X;'#10
    + '  WriteLn(Y);'#10'end.'#10;
var
  Report: TLWPTDuplicationReport;
begin
  CreateProject('pairwise', '[duplication]'#10'minimum-tokens = 25'#10,
    [BODY_ONE, BODY_TWO, INCOMPATIBLE]);
  Report := RunProject('pairwise');
  Expect<Integer>(Length(Report.Groups)).ToBe(1);
  Expect<Integer>(Length(Report.Groups[0].Occurrences)).ToBe(2);
  Expect<string>(Report.Groups[0].Occurrences[0].FileName).ToBe(
    'source/program1.lpr');
  Expect<string>(Report.Groups[0].Occurrences[1].FileName).ToBe(
    'source/program2.lpr');
end;

procedure TDuplicationTests.TestSameFileOccurrencesDoNotOverlap;
const
  SAME_FILE =
    'program SameFile;'#10
    + 'procedure First; var A, B, C: Integer; begin'#10
    + 'A:=1; B:=A+2; C:=B*3; if C>A then B:=C-A; WriteLn(B); end;'#10
    + 'procedure Second; var X, Y, Z: Integer; begin'#10
    + 'X:=4; Y:=X+5; Z:=Y*6; if Z>X then Y:=Z-X; WriteLn(Y); end;'#10
    + 'begin First; Second end.'#10;
var
  Report: TLWPTDuplicationReport;
begin
  CreateProject('same-file',
    '[duplication]'#10'minimum-tokens = 25'#10, [SAME_FILE]);
  Report := RunProject('same-file');
  Expect<Integer>(Length(Report.Groups)).ToBe(1);
  Expect<Integer>(Length(Report.Groups[0].Occurrences)).ToBe(2);
  Expect<string>(Report.Groups[0].Occurrences[0].FileName).ToBe(
    'source/program1.lpr');
  Expect<string>(Report.Groups[0].Occurrences[1].FileName).ToBe(
    'source/program1.lpr');
  Expect<Boolean>(Report.Groups[0].Occurrences[0].StartLine <
    Report.Groups[0].Occurrences[1].StartLine).ToBe(True);
end;

procedure TDuplicationTests.TestDeclarationAndExecutableRegionsDoNotMix;
var
  DirectiveIndex: Integer;
  DirectiveRun, ExecutableSource, DeclarationSource: string;
  Report: TLWPTDuplicationReport;
begin
  DirectiveRun := '';
  for DirectiveIndex := 1 to 30 do
    DirectiveRun := DirectiveRun + '{$define boundary'
      + IntToStr(DirectiveIndex) + '}'#10;
  DeclarationSource := 'unit DeclarationBoundary;'#10'interface'#10
    + DirectiveRun + 'implementation'#10'end.'#10;
  ExecutableSource := 'program ExecutableBoundary;'#10'begin'#10
    + DirectiveRun + 'end.'#10;
  CreateProject('typed-boundary',
    '[duplication]'#10'minimum-tokens = 25'#10,
    [DeclarationSource, ExecutableSource]);
  Report := RunProject('typed-boundary');
  Expect<Integer>(Length(Report.Groups)).ToBe(0);
end;

procedure TDuplicationTests.TestNestedRoutineBoundariesAreNotCrossed;
var
  DirectiveIndex: Integer;
  FirstHalf, FlatSource, SecondHalf, SplitSource: string;
  Report: TLWPTDuplicationReport;
begin
  FirstHalf := '';
  SecondHalf := '';
  for DirectiveIndex := 1 to 30 do
    if DirectiveIndex <= 15 then
      FirstHalf := FirstHalf + '{$define nested'
        + IntToStr(DirectiveIndex) + '}'#10
    else
      SecondHalf := SecondHalf + '{$define nested'
        + IntToStr(DirectiveIndex) + '}'#10;
  SplitSource := 'program SplitNested;'#10'procedure Outer;'#10
    + 'procedure Inner; begin'#10 + FirstHalf + 'end;'#10
    + 'begin'#10 + SecondHalf + 'end;'#10'begin Outer end.'#10;
  FlatSource := 'program FlatNested;'#10'begin'#10 + FirstHalf
    + SecondHalf + 'end.'#10;
  CreateProject('nested-boundary',
    '[duplication]'#10'minimum-tokens = 25'#10,
    [SplitSource, FlatSource]);
  Report := RunProject('nested-boundary');
  Expect<Integer>(Length(Report.Groups)).ToBe(0);
end;

procedure TDuplicationTests.
  TestRepetitiveSourceCompletesWithinPracticalBound;
var
  RepetitionIndex: Integer;
  Report: TLWPTDuplicationReport;
  Source: string;
begin
  Source := 'program Repetitive; var A: Integer; begin'#10;
  for RepetitionIndex := 1 to 400 do
    Source := Source + 'A := A + 1;'#10;
  Source := Source + 'end.'#10;
  CreateProject('repetitive',
    '[duplication]'#10'minimum-tokens = 25'#10, [Source]);
  Report := RunProject('repetitive');
  Expect<Integer>(Length(Report.Groups)).ToBe(1);
  Expect<Integer>(Report.Groups[0].TokenCount).ToBe(1200);
  Expect<Integer>(Length(Report.Groups[0].Occurrences)).ToBe(2);
end;

procedure TDuplicationTests.TestGeneratedTableCompletes;
const
  VALUE_COUNT = 100000;
var
  Report: TLWPTDuplicationReport;
  Source: TStringList;
  ValueIndex: Integer;
begin
  { 100000 distinct values in about 790 KB. All literals of one kind match,
    so the table is one long repetition: a single pair that shares nothing
    with its own middle. }
  Source := TStringList.Create;
  try
    Source.Add('unit Table; interface');
    Source.Add(Format('const Values: array[0..%d] of LongWord = (',
      [VALUE_COUNT - 1]));
    for ValueIndex := 1 to VALUE_COUNT - 1 do
      Source.Add(IntToStr(ValueIndex) + ',');
    Source.Add(IntToStr(VALUE_COUNT) + ');');
    Source.Add('implementation end.');
    CreateProject('table', '', [Source.Text]);
  finally
    Source.Free;
  end;
  Report := RunProject('table');
  Expect<Integer>(Length(Report.Groups)).ToBe(1);
  Expect<Integer>(Report.Groups[0].TokenCount).ToBe(VALUE_COUNT - 1);
  Expect<Integer>(Length(Report.Groups[0].Occurrences)).ToBe(2);
end;

procedure TDuplicationTests.TestFinalizationBeforeInitialization;
const
  STATEMENTS = ' A := 1; B := 2; C := 3; D := 4; E := 5; F := 6; G := 7; ';
var
  Report: TLWPTDuplicationReport;
begin
  CreateProject('sections', '[duplication]'#10'minimum-tokens = 25'#10,
    ['unit Sections; interface implementation {$IFDEF FINAL} finalization'
    + STATEMENTS + '{$ELSE} initialization' + STATEMENTS + '{$ENDIF} end.']);
  Report := RunProject('sections');
  Expect<Integer>(Length(Report.Groups)).ToBe(1);
  Expect<Integer>(Length(Report.Groups[0].Occurrences)).ToBe(2);
end;

procedure TDuplicationTests.TestGroupsMaximalNonOverlappingOccurrences;
var
  Report: TLWPTDuplicationReport;
begin
  CreateProject('grouped', '[duplication]'#10'minimum-tokens = 25'#10,
    [BODY_ONE, BODY_TWO, BODY_THREE]);
  Report := RunProject('grouped');
  Expect<Integer>(Length(Report.Groups)).ToBe(1);
  Expect<Integer>(Length(Report.Groups[0].Occurrences)).ToBe(3);
  Expect<Int64>(Report.DuplicateTokens).ToBe(
    Int64(Report.Groups[0].TokenCount) * 2);
end;

procedure TDuplicationTests.TestConfiguredMinimumIncludesExactBoundary;
const
  EXACT_ONE =
    'program ExactOne; begin A:=1; B:=2; C:=3; D:=4; E:=5; F:=6 end.';
  EXACT_TWO =
    'program ExactTwo; begin G:=7; H:=8; I:=9; J:=10; K:=11; L:=12 end.';
var
  Report: TLWPTDuplicationReport;
begin
  CreateProject('boundary', '[duplication]'#10'minimum-tokens = 25'#10,
    [EXACT_ONE, EXACT_TWO]);
  Report := RunProject('boundary');
  Expect<Integer>(Length(Report.Groups)).ToBe(1);
  Expect<Integer>(Report.Groups[0].TokenCount).ToBe(25);
end;

procedure TDuplicationTests.TestThresholdIsOptionalAndStrictlyExceeded;
var
  Report: TLWPTDuplicationReport;
begin
  CreateProject('report-only', '[duplication]'#10'minimum-tokens = 25'#10,
    [BODY_ONE, BODY_TWO]);
  Report := RunProject('report-only');
  Expect<Boolean>(Report.ThresholdConfigured).ToBe(False);
  Expect<Boolean>(Report.ThresholdFailed).ToBe(False);

  CreateProject('threshold', '[duplication]'#10'minimum-tokens = 25'#10
    + 'maximum-percent = 0'#10, [BODY_ONE, BODY_TWO]);
  Report := RunProject('threshold');
  Expect<Boolean>(Report.ThresholdConfigured).ToBe(True);
  Expect<Boolean>(Report.ThresholdFailed).ToBe(True);
  Expect<Integer>(Length(Report.Diagnostics)).ToBe(1);

  CreateProject('threshold-pass',
    '[duplication]'#10'minimum-tokens = 25'#10
    + 'maximum-percent = 100'#10, [BODY_ONE, BODY_TWO]);
  Report := RunProject('threshold-pass');
  Expect<Boolean>(Report.ThresholdConfigured).ToBe(True);
  Expect<Boolean>(Report.ThresholdFailed).ToBe(False);
end;

procedure TDuplicationTests.TestPerPathMinimumAndRatio;
var
  Baseline, Report: TLWPTDuplicationReport;
begin
  CreateProject('base', '[duplication]'#10'minimum-tokens = 25'#10,
    [BODY_ONE, BODY_TWO, BODY_ONE]);
  Baseline := RunProject('base');
  CreateProject('limited',
    '[duplication]'#10'minimum-tokens = 200'#10'maximum-percent = 0'#10
    + '[duplication.paths."source/program1.lpr"]'#10'minimum-tokens = 1000'#10
    + '[duplication.paths."source"]'#10'minimum-tokens = 25'#10
    + '[duplication.paths."source/program4.lpr"]'#10'exclude = true'#10,
    [BODY_ONE, BODY_TWO, BODY_ONE, BODY_TWO]);
  Report := RunProject('limited');
  Expect<Integer>(Length(Report.Files)).ToBe(3);
  Expect<Integer>(Length(Report.Groups)).ToBe(1);
  Expect<Integer>(Length(Report.Groups[0].Occurrences)).ToBe(2);
  Expect<string>(Report.Groups[0].Occurrences[0].FileName).ToBe(
    'source/program2.lpr');
  Expect<Int64>(Report.TotalTokens).ToBe(Baseline.TotalTokens);
  Expect<Int64>(Report.DuplicateTokens).ToBe(Report.Groups[0].TokenCount);
  Expect<Boolean>(Report.ThresholdFailed).ToBe(True);
  Expect<Boolean>(Pos(' of ' + IntToStr(Report.TotalTokens) + ' tokens',
    Report.Diagnostics[0]) > 0).ToBe(True);
  Expect<Boolean>(Pos('minimum-tokens 25', DuplicationReportHuman(Report)) > 0)
    .ToBe(True);
  Expect<Boolean>(Pos('"rule":"source"', DuplicationReportJSON(Report)) > 0)
    .ToBe(True);

  CreateProject('cross', '[duplication.paths."source/program1.lpr"]'#10
    + 'minimum-tokens = 25'#10'[duplication.paths."source/nested"]'#10
    + 'minimum-tokens = 25'#10, [BODY_ONE]);
  ForceDirectories(ProjectPath('cross') + '/source/nested');
  WriteText(ProjectPath('cross') + '/source/nested/other.lpr', BODY_TWO);
  Report := RunProject('cross');
  Expect<Integer>(Length(Report.Groups)).ToBe(1);
  Expect<Integer>(Length(Report.Groups[0].Occurrences)).ToBe(2);
  CreateProject('huge', '[duplication.paths."source"]'#10
    + 'minimum-tokens = 2147483647'#10, [BODY_ONE, BODY_TWO]);
  Report := RunProject('huge');
  Expect<Integer>(Length(Report.Groups)).ToBe(0);
end;

function RepeatedPrefix: string;
var
  Index: Integer;
begin
  Result := 'program P; begin ';
  for Index := 1 to 12 do Result := Result + 'WriteLn; ';
end;

procedure TDuplicationTests.TestMixedMinima;
var
  Report: TLWPTDuplicationReport;
  Strict: Integer;
  Project, Prefix: string;
begin
  Prefix := RepeatedPrefix;
  for Strict in [1, 3] do
  begin
    Project := 'mixed' + IntToStr(Strict);
    CreateProject(Project, '[duplication]'#10'minimum-tokens = 25'#10
      + '[duplication.paths."source/program' + IntToStr(Strict) + '.lpr"]'#10
      + 'minimum-tokens = 26'#10,
      [Prefix + 'if true then Exit; end.', Prefix + 'repeat until true; end.',
      Prefix + 'while false do Exit; end.']);
    Report := RunProject(Project);
    Expect<Integer>(Length(Report.Groups)).ToBe(1);
    Expect<Integer>(Report.Groups[0].TokenCount).ToBe(25);
    Expect<Integer>(Length(Report.Groups[0].Occurrences)).ToBe(2);
    Expect<string>(Report.Groups[0].Occurrences[0].FileName).ToBe(
      'source/program' + IntToStr(1 + Ord(Strict = 1)) + '.lpr');
    Expect<string>(Report.Groups[0].Occurrences[1].FileName).ToBe(
      'source/program' + IntToStr(2 + Ord(Strict = 1)) + '.lpr');
  end;
  CreateProject('equal', '[duplication]'#10'minimum-tokens = 25'#10
    + '[duplication.paths."source/program1.lpr"]'#10'minimum-tokens = 26'#10,
    [Prefix + 'if true then Exit; end.', Prefix + 'if (1 = 1) then Exit; end.']);
  Report := RunProject('equal');
  Expect<Integer>(Length(Report.Groups)).ToBe(1);
  Expect<Integer>(Report.Groups[0].TokenCount).ToBe(26);
end;

procedure TDuplicationTests.TestOccupiedPair;
var
  Prefix: string;
  Report: TLWPTDuplicationReport;
begin
  Prefix := RepeatedPrefix;
  CreateProject('occupied', '[duplication]'#10'minimum-tokens = 25'#10
    + 'maximum-percent = 30'#10
    + '[duplication.paths."source/program3.lpr"]'#10'minimum-tokens = 26'#10,
    [Prefix + 'WriteLn(1); end.', Prefix + 'end.',
    Prefix + 'WriteLn(1); end.', Prefix + 'if true then Exit; end.']);
  Report := RunProject('occupied');
  Expect<Integer>(Length(Report.Groups)).ToBe(2);
  Expect<Integer>(Report.Groups[1].TokenCount).ToBe(25);
  Expect<string>(Report.Groups[1].Occurrences[0].FileName).ToBe('source/program2.lpr');
  Expect<string>(Report.Groups[1].Occurrences[1].FileName).ToBe('source/program4.lpr');
  Expect<Int64>(Report.TotalTokens).ToBe(119);
  Expect<Int64>(Report.DuplicateTokens).ToBe(56);
  Expect<Boolean>(Report.ThresholdFailed).ToBe(True);
end;

procedure TDuplicationTests.TestEligibleTieBreak;
var
  Index, Minimum: Integer;
  Project, Block, ShortBlock, Tail: string;
  Report: TLWPTDuplicationReport;

  function Declaration(const ABody: string): string;
  begin
    Result := 'unit Example; interface ' + ABody + ' implementation end.';
  end;

begin
  ShortBlock := '';
  for Index := 1 to 24 do
    ShortBlock := ShortBlock + '{$define B' + IntToStr(Index) + '}';
  Block := ShortBlock + '{$define B25}';
  Tail := '';
  for Index := 1 to 30 do
    Tail := Tail + '{$define Z' + IntToStr(Index) + '}';
  for Minimum := 26 to 27 do
  begin
    Project := 'witness' + IntToStr(Minimum);
    CreateProject(Project, '[duplication]'#10'minimum-tokens = 25'#10
      + 'maximum-percent = 40'#10'[duplication.paths."source/program1.lpr"]'#10
      + 'minimum-tokens = ' + IntToStr(Minimum) + #10,
      [Declaration(Block + '{$define Z1}{$define V}'),
       Declaration('{$define X}' + ShortBlock),
       Declaration('{$define W}' + ShortBlock),
       Declaration('{$define X}' + Block + Tail),
       Declaration('{$define W}' + Block), Declaration(Tail)]);
    Report := RunProject(Project);
    Expect<Int64>(Report.TotalTokens).ToBe(189);
    Expect<Int64>(Report.DuplicateTokens).ToBe(80);
    Expect<Integer>(Length(Report.Groups)).ToBe(3);
    Expect<Boolean>(Report.ThresholdFailed).ToBe(True);
  end;
end;

procedure TDuplicationTests.TestOverlappingPrefix;
const
  Suffix = 'if (1 = 1) then begin WriteLn(1); WriteLn(1); '
    + 'WriteLn(1); WriteLn(1); end; end.';
var
  Minimum: Integer;
  Project, Prefix: string;
  Report: TLWPTDuplicationReport;
begin
  Prefix := RepeatedPrefix;
  for Minimum := 26 to 27 do
  begin
    Project := 'overlap' + IntToStr(Minimum);
    CreateProject(Project, '[duplication]'#10'minimum-tokens = 25'#10
      + 'maximum-percent = 30'#10'[duplication.paths."source/program4.lpr"]'#10
      + 'minimum-tokens = ' + IntToStr(Minimum) + #10,
      [Prefix + 'if true then Exit; end.', Prefix + Suffix,
      'program C; begin ' + Suffix, Prefix + 'end.']);
    Report := RunProject(Project);
    Expect<Int64>(Report.TotalTokens).ToBe(145);
    Expect<Int64>(Report.DuplicateTokens).ToBe(56);
    Expect<Integer>(Length(Report.Groups)).ToBe(2);
    Expect<Integer>(Report.Groups[0].TokenCount).ToBe(31);
    Expect<Integer>(Report.Groups[1].TokenCount).ToBe(25);
    Expect<Integer>(Length(Report.Groups[1].Occurrences)).ToBe(2);
    Expect<Boolean>(Report.ThresholdFailed).ToBe(True);
  end;
end;

procedure TDuplicationTests.TestManifestRejectsMinimumBelowFloor;
var
  Raised: Boolean;
begin
  CreateProject('invalid', '[duplication]'#10'minimum-tokens = 24'#10,
    [BODY_ONE]);
  Raised := False;
  try
    LoadManifest(ProjectPath('invalid') + '/' + MANIFEST_FILE);
  except
    on EManifestError do Raised := True;
  end;
  Expect<Boolean>(Raised).ToBe(True);
end;

procedure TDuplicationTests.TestManifestRejectsInvalidMaximumPercent;
var
  Raised: Boolean;
begin
  CreateProject('invalid-maximum',
    '[duplication]'#10'maximum-percent = 101'#10, [BODY_ONE]);
  Raised := False;
  try
    LoadManifest(ProjectPath('invalid-maximum') + '/' + MANIFEST_FILE);
  except
    on EManifestError do Raised := True;
  end;
  Expect<Boolean>(Raised).ToBe(True);

  CreateProject('invalid-maximum-type',
    '[duplication]'#10'maximum-percent = "ten"'#10, [BODY_ONE]);
  Raised := False;
  try
    LoadManifest(ProjectPath('invalid-maximum-type') + '/' + MANIFEST_FILE);
  except
    on EManifestError do Raised := True;
  end;
  Expect<Boolean>(Raised).ToBe(True);
end;

procedure TDuplicationTests.TestManifestRejectsNonIntegerMinimum;
var
  Raised: Boolean;
begin
  CreateProject('invalid-minimum-type',
    '[duplication]'#10'minimum-tokens = "many"'#10, [BODY_ONE]);
  Raised := False;
  try
    LoadManifest(ProjectPath('invalid-minimum-type') + '/' + MANIFEST_FILE);
  except
    on EManifestError do Raised := True;
  end;
  Expect<Boolean>(Raised).ToBe(True);
end;

procedure TDuplicationTests.TestManifestRejectsNegativeMaximum;
var
  Raised: Boolean;
begin
  CreateProject('invalid-negative-maximum',
    '[duplication]'#10'maximum-percent = -1'#10, [BODY_ONE]);
  Raised := False;
  try
    LoadManifest(ProjectPath('invalid-negative-maximum') + '/' + MANIFEST_FILE);
  except
    on EManifestError do Raised := True;
  end;
  Expect<Boolean>(Raised).ToBe(True);
end;

procedure TDuplicationTests.TestManifestRejectsNonTableDuplication;
var
  Raised: Boolean;
begin
  ForceDirectories(ProjectPath('invalid-duplication-table') + '/source');
  WriteText(ProjectPath('invalid-duplication-table') + '/' + MANIFEST_FILE,
    'duplication = "disabled"'#10'[package]'#10
    + 'name = "invalid-duplication-table"'#10'version = "1.0.0"'#10
    + 'units = ["source"]'#10);
  WriteText(ProjectPath('invalid-duplication-table') + '/source/main.pas',
    BODY_ONE);
  Raised := False;
  try
    LoadManifest(ProjectPath('invalid-duplication-table') + '/' + MANIFEST_FILE);
  except
    on EManifestError do Raised := True;
  end;
  Expect<Boolean>(Raised).ToBe(True);
end;

procedure TDuplicationTests.TestReadFailureNamesAbsolutePath;
var
  AbsolutePath, MessageText: string;
  Raised: Boolean;
  Scope: TLWPTAnalysisScope;
begin
  CreateProject('missing-source', '', [BODY_ONE]);
  Scope := ResolveAnalysisScope(ProjectPath('missing-source') + '/' + MANIFEST_FILE);
  AbsolutePath := Scope.Files[0].AbsolutePath;
  DeleteFile(AbsolutePath);
  Raised := False;
  MessageText := '';
  try
    AnalyzeDuplication(Scope);
  except
    on E: ELWPTError do
    begin
      Raised := True;
      MessageText := E.Message;
    end;
  end;
  Expect<Boolean>(Raised).ToBe(True);
  Expect<Boolean>(Pos(AbsolutePath, MessageText) > 0).ToBe(True);
end;

procedure TDuplicationTests.
  TestWorkspaceOverridesRootMinimumAndAnalysisExclusion;
var
  Report: TLWPTDuplicationReport;
  RootPath: string;
begin
  RootPath := ProjectPath('workspace');
  ForceDirectories(RootPath + '/source');
  ForceDirectories(RootPath + '/packages/child/source');
  WriteText(RootPath + '/' + MANIFEST_FILE,
    '[package]'#10'name = "workspace-root"'#10'version = "1.0.0"'#10
    + 'units = ["source"]'#10'[workspaces]'#10
    + 'include = ["packages/*"]'#10'[duplication]'#10
    + 'minimum-tokens = 100'#10);
  WriteText(RootPath + '/packages/child/lwpt.toml',
    '[package]'#10'name = "child"'#10'version = "1.0.0"'#10
    + 'units = ["source"]'#10'[analysis]'#10
    + 'exclude = ["source/excluded.lpr"]'#10'[duplication]'#10
    + 'minimum-tokens = 25'#10);
  WriteText(RootPath + '/packages/child/source/one.lpr', BODY_ONE);
  WriteText(RootPath + '/packages/child/source/two.lpr', BODY_TWO);
  WriteText(RootPath + '/packages/child/source/excluded.lpr', BODY_THREE);

  Report := AnalyzeDuplication(ResolveAnalysisScope(
    RootPath + '/' + MANIFEST_FILE));
  Expect<Integer>(Length(Report.Configurations)).ToBe(2);
  Expect<Integer>(Report.Configurations[0].MinimumTokens).ToBe(100);
  Expect<Integer>(Report.Configurations[1].MinimumTokens).ToBe(25);
  Expect<Integer>(Length(Report.Groups)).ToBe(1);
  Expect<Integer>(Length(Report.Groups[0].Occurrences)).ToBe(2);
end;

procedure TDuplicationTests.
  TestWorkspaceInheritsOrReplacesRootDuplicationPolicy;
const
  Rule = '[duplication.paths."source"]'#10'minimum-tokens = 30'#10;
var
  Metadata: TLWPTAnalysisMetadata;
  Value: TLWPTAnalysisConfigurationValue;
  InheritedBase, LocalBase: string;
  Report: TLWPTDuplicationReport;
  RootPath: string;
begin
  RootPath := ProjectPath('workspace-policy');
  ForceDirectories(RootPath + '/source');
  ForceDirectories(RootPath + '/packages/inherited/source');
  ForceDirectories(RootPath + '/packages/replaced/source');
  WriteText(RootPath + '/' + MANIFEST_FILE,
    '[package]'#10'name = "policy-root"'#10'version = "1.0.0"'#10
    + 'units = ["source"]'#10'[workspaces]'#10
    + 'include = ["packages/*"]'#10'[duplication]'#10
    + 'minimum-tokens = 75'#10'maximum-percent = 0'#10 + Rule);
  WriteText(RootPath + '/source/root.lpr', BODY_ONE);
  WriteText(RootPath + '/packages/inherited/lwpt.toml',
    '[package]'#10'name = "inherited"'#10'version = "1.0.0"'#10
    + 'units = ["source"]'#10);
  WriteText(RootPath + '/packages/inherited/source/inherited.lpr', BODY_ONE);
  WriteText(RootPath + '/packages/replaced/lwpt.toml',
    '[package]'#10'name = "replaced"'#10'version = "1.0.0"'#10
    + 'units = ["source"]'#10'[duplication]'#10
    + 'minimum-tokens = 25'#10 + Rule);
  WriteText(RootPath + '/packages/replaced/source/replaced.lpr', BODY_TWO);

  Report := AnalyzeDuplication(ResolveAnalysisScope(
    RootPath + '/' + MANIFEST_FILE));
  Expect<Integer>(Length(Report.Configurations)).ToBe(3);
  Expect<string>(Report.Configurations[0].ProjectName).ToBe('policy-root');
  Expect<Integer>(Report.Configurations[0].MinimumTokens).ToBe(75);
  Expect<Boolean>(Report.Configurations[0].MaximumPercentConfigured).
    ToBe(True);
  Expect<string>(Report.Configurations[1].ProjectName).ToBe('inherited');
  Expect<Integer>(Report.Configurations[1].MinimumTokens).ToBe(75);
  Expect<Boolean>(Report.Configurations[1].MaximumPercentConfigured).
    ToBe(True);
  Expect<string>(Report.Configurations[2].ProjectName).ToBe('replaced');
  Expect<Integer>(Report.Configurations[2].MinimumTokens).ToBe(25);
  Expect<Boolean>(Report.Configurations[2].MaximumPercentConfigured).
    ToBe(False);
  Metadata := Default(TLWPTAnalysisMetadata);
  Metadata.CommandName := 'duplication';
  AddPathConfiguration(Metadata, ResolveAnalysisScope(RootPath + '/' + MANIFEST_FILE),
    acDuplication);
  InheritedBase := '';
  LocalBase := '';
  for Value in Metadata.Configuration do
    if Value.Name = 'duplication.paths.base' then
    begin
      if Value.ProjectName = 'inherited' then InheritedBase := Value.Value;
      if Value.ProjectName = 'replaced' then LocalBase := Value.Value;
    end;
  Expect<string>(InheritedBase).ToBe('.');
  Expect<string>(LocalBase).ToBe('packages/replaced');
end;

procedure TDuplicationTests.SetupTests;
begin
  Test('detects Type-2 clones across comments case and consistent renaming',
    TestType2ClonesIgnorePresentationAndRenameConsistently);
  Test('rejects inconsistent identifier equality mappings',
    TestInconsistentRenamingDoesNotMatch);
  Test('rejects an inconsistent third group occurrence',
    TestGroupRejectsInconsistentThirdOccurrence);
  Test('keeps same-file clone occurrences non-overlapping',
    TestSameFileOccurrencesDoNotOverlap);
  Test('does not mix declaration and executable regions',
    TestDeclarationAndExecutableRegionsDoNotMix);
  Test('does not cross nested routine boundaries',
    TestNestedRoutineBoundariesAreNotCrossed);
  Test('bounds repetitive-source candidate generation',
    TestRepetitiveSourceCompletesWithinPracticalBound);
  Test('a large generated table finishes', TestGeneratedTableCompletes);
  Test('a finalization section can come first',
    TestFinalizationBeforeInitialization);
  Test('groups maximal non-overlapping occurrences deterministically',
    TestGroupsMaximalNonOverlappingOccurrences);
  Test('applies each occurrence minimum and counts only included files',
    TestPerPathMinimumAndRatio);
  Test('checks the token minimum on each candidate occurrence', TestMixedMinima);
  Test('keeps a free prefix regardless of an ineligible shorter file',
    TestOverlappingPrefix);
  Test('orders equal-length groups by their first eligible pair',
    TestEligibleTieBreak);
  Test('keeps other pairs when the first match is occupied', TestOccupiedPair);
  Test('includes matches exactly at the configured minimum',
    TestConfiguredMinimumIncludesExactBoundary);
  Test('is report-only unless a strict maximum is configured',
    TestThresholdIsOptionalAndStrictlyExceeded);
  Test('rejects a pathological clone floor below 25',
    TestManifestRejectsMinimumBelowFloor);
  Test('rejects a non-integer clone minimum',
    TestManifestRejectsNonIntegerMinimum);
  Test('rejects a negative duplication maximum',
    TestManifestRejectsNegativeMaximum);
  Test('rejects duplication configuration that is not a table',
    TestManifestRejectsNonTableDuplication);
  Test('rejects invalid maximum-percent values and types',
    TestManifestRejectsInvalidMaximumPercent);
  Test('names the absolute source path when reading fails',
    TestReadFailureNamesAbsolutePath);
  Test('workspace policy overrides root while analysis exclusion remains final',
    TestWorkspaceOverridesRootMinimumAndAnalysisExclusion);
  Test('workspace policy is inherited or replaced as a complete section',
    TestWorkspaceInheritsOrReplacesRootDuplicationPolicy);
end;

begin
  TestRunnerProgram.AddSuite(TDuplicationTests.Create(
    PROJECT_NAME + '.Duplication'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

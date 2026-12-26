{ Closed interpreter for a type-checked lint ruleset. Slots and the limits on
  work and generated strings belong to one rule. A larger limit covers all
  rules of an invocation. }
unit LWPT.Lint.Runtime;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,

  LWPT.Lint.Language,
  LWPT.Lint.Model;

type
  TLWPTLintInterpreter = class
  private type
    TLWPTLintValue = record
      Text: string;
      { The value, or the length of a collection. }
      Number: Integer;
      Item: TLWPTLintItem;
    end;
    TLWPTLintSlots = array of TLWPTLintValue;
    TLWPTLintProgress = record
      Rule: TLWPTLintRule;
      Slots: TLWPTLintSlots;
      { The statement of the rule's body that runs next. }
      Statement: TLWPTLintTerm;
      { The work units it has left, and the string bytes it has made. }
      Steps, Allocated: Integer;
    end;
  private
    FFiles: TFPList;
    { The rule that runs now, its variables and budgets. }
    FRule: TLWPTLintRule;
    FSlots: TLWPTLintSlots;
    FSteps, FAllocated, FDepth: Integer;
    { What all rules have used. }
    FRunSteps, FRunAllocated: Int64;
    { String bytes in the variables of all rules. }
    FHeld: Int64;
    FReport: TLWPTLintReport;
    procedure Fail(const ATerm: TLWPTLintTerm; const AMessage: string);
    procedure Visit(const ATerm: TLWPTLintTerm);
    procedure Allocate(const ATerm: TLWPTLintTerm; const ALength: Integer);
    function Severity(const AFile: TLWPTLintFile): string;
    function Evaluate(const ATerm: TLWPTLintTerm): TLWPTLintValue;
    function PropertyValue(const AOp: TLWPTLintOp; const AItem: TLWPTLintItem): TLWPTLintValue;
    procedure Emit(const ATerm: TLWPTLintTerm; const AItem: TLWPTLintItem;
      const AMessage: string);
    procedure Repeated(const ATerm: TLWPTLintTerm; const AItems: TFPList);
    procedure Loop(const ATerm: TLWPTLintTerm);
    procedure Assign(const ATerm: TLWPTLintTerm);
    procedure Execute(const ATerm: TLWPTLintTerm);
    procedure Resume(var AProgress: TLWPTLintProgress; const ATerm: TLWPTLintTerm);
  public
    constructor Create(const AFiles: TFPList);
    { Runs each rule once, from the first statement to the last. }
    procedure Run(const ARules: array of TLWPTLintRule);
    property Report: TLWPTLintReport read FReport;
  end;

implementation

uses
  StrUtils,
  SysUtils;

constructor TLWPTLintInterpreter.Create(const AFiles: TFPList);
begin
  inherited Create;
  FFiles := AFiles;
end;

procedure TLWPTLintInterpreter.Fail(const ATerm: TLWPTLintTerm; const AMessage: string);
begin
  raise ELWPTLintError.CreateFmt('%s:%d:%d: %s.%s: %s', [FRule.SourceName,
    ATerm.Line, ATerm.Column, FRule.RuleSet, FRule.Name, AMessage]);
end;

procedure TLWPTLintInterpreter.Visit(const ATerm: TLWPTLintTerm);
begin
  Dec(FSteps);
  if FSteps < 0 then Fail(ATerm, 'instruction budget exceeded');
  Inc(FDepth);
  if FDepth > LintMaxDepth then Fail(ATerm, 'execution depth budget exceeded');
end;

procedure TLWPTLintInterpreter.Allocate(const ATerm: TLWPTLintTerm; const ALength: Integer);
begin
  if ALength > LintMaxStringBytes then Fail(ATerm, 'string size budget exceeded');
  Inc(FAllocated, ALength);
  if FAllocated > LintMaxAllocation then Fail(ATerm, 'allocation budget exceeded');
end;

function TLWPTLintInterpreter.Severity(const AFile: TLWPTLintFile): string;
begin
  if AFile = nil then Exit('');
  Result := FRule.Severity[AFile.Source.ProjectIndex];
end;

function TLWPTLintInterpreter.PropertyValue(const AOp: TLWPTLintOp;
  const AItem: TLWPTLintItem): TLWPTLintValue;
begin
  Result := Default(TLWPTLintValue);
  if AItem = nil then Exit;
  case AOp of
    loExists: Result.Number := 1;
    loPath: Result.Text := AItem.Owner.Source.RootRelativePath;
    loLocalPath: Result.Text := AItem.Owner.Source.ProjectRelativePath;
    loProject: Result.Text := AItem.Owner.Source.ProjectName;
    loWorkspace: Result.Number := Ord(AItem.Owner.Source.ProjectIndex <> 0);
    loNodes:
    begin
      Result.Item := AItem.Owner;
      Result.Number := AItem.Owner.NodeCount;
    end;
    loTokens:
    begin
      Result.Item := AItem.Owner;
      Result.Number := AItem.Owner.TokenCount;
    end;
    loDirectives:
    begin
      Result.Item := AItem.Owner;
      Result.Number := AItem.Owner.DirectiveCount;
    end;
    loOwner: Result.Item := AItem.Owner;
    loLine: Result.Number := AItem.Line;
    loColumn: Result.Number := AItem.Column;
    loKind: Result.Text := AItem.Kind;
    loCategory: Result.Text := AItem.Category;
    loName: Result.Text := AItem.Name;
    loText: Result.Text := AItem.Text;
    loTypeName: Result.Text := AItem.TypeName;
    loParent: Result.Item := AItem.Parent;
    loChildren:
      if AItem.Children <> nil then
      begin
        Result.Item := AItem;
        Result.Number := AItem.Children.Count;
      end;
    loPrevious: Result.Item := AItem.Previous;
    loNext: Result.Item := AItem.Following;
  end;
end;

function TLWPTLintInterpreter.Evaluate(const ATerm: TLWPTLintTerm): TLWPTLintValue;
var
  Left, Right: TLWPTLintValue;
  Number, Work: Int64;
  Equal: Boolean;
begin
  Visit(ATerm);
  Result := Default(TLWPTLintValue);
  case ATerm.Op of
    loLiteral:
    begin
      Result.Number := ATerm.Number;
      Result.Text := ATerm.Text;
    end;
    loRead: Result := FSlots[ATerm.Number];
    loFiles: Result.Number := FFiles.Count;
  else
    Left := Evaluate(ATerm.A);
    if (ATerm.B <> nil) and not (((ATerm.Op = loAnd) and (Left.Number = 0))
       or ((ATerm.Op = loOr) and (Left.Number <> 0))) then
    begin
      Right := Evaluate(ATerm.B);
      { Bound repeated work on the same strings. A substring search may
        compare the entire needle at each possible starting position. }
      Work := Length(Left.Text) + Length(Right.Text);
      if (ATerm.Op = loContains) and (Length(Right.Text) <= Length(Left.Text)) then
        Inc(Work, Int64(Length(Left.Text) - Length(Right.Text) + 1) * Length(Right.Text));
      Work := Work div 64;
      if Work > FSteps then Fail(ATerm, 'instruction budget exceeded');
      Dec(FSteps, Integer(Work));
    end
    else Right := Default(TLWPTLintValue);
    case ATerm.Op of
      loPath..loExists: Result := PropertyValue(ATerm.Op, Left.Item);
      loApplies: Result.Number := Ord(Severity(TLWPTLintFile(Left.Item)) <> '');
      loNot: Result.Number := Ord(Left.Number = 0);
      loAnd: Result.Number := Ord((Left.Number <> 0) and (Right.Number <> 0));
      loOr: Result.Number := Ord((Left.Number <> 0) or (Right.Number <> 0));
      loEqual, loDifferent:
      begin
        if ATerm.A.ValueType = ltString then Equal := Left.Text = Right.Text
        else Equal := Left.Number = Right.Number;
        Result.Number := Ord(Equal xor (ATerm.Op = loDifferent));
      end;
      loLess: Result.Number := Ord(Left.Number < Right.Number);
      loGreater: Result.Number := Ord(Left.Number > Right.Number);
      loAtMost: Result.Number := Ord(Left.Number <= Right.Number);
      loAtLeast: Result.Number := Ord(Left.Number >= Right.Number);
      loPlus, loMinus:
        if ATerm.ValueType = ltString then
        begin
          Allocate(ATerm, Length(Left.Text) + Length(Right.Text));
          Result.Text := Left.Text + Right.Text;
        end
        else
        begin
          Number := Left.Number;
          if ATerm.Op = loPlus then Inc(Number, Right.Number)
          else Dec(Number, Right.Number);
          if (Number < Low(Integer)) or (Number > High(Integer)) then
            Fail(ATerm, 'integer overflow');
          Result.Number := Integer(Number);
        end;
      loLength:
        if ATerm.A.ValueType = ltString then Result.Number := Length(Left.Text)
        else Result.Number := Left.Number;
      loLower:
      begin
        Allocate(ATerm, Length(Left.Text));
        Result.Text := LowerCase(Left.Text);
      end;
      loIntToStr:
      begin
        Result.Text := IntToStr(Left.Number);
        Allocate(ATerm, Length(Result.Text));
      end;
      loContains: Result.Number := Ord(Pos(Right.Text, Left.Text) > 0);
      loStartsWith: Result.Number := Ord(StartsStr(Right.Text, Left.Text));
      loEndsWith: Result.Number := Ord(EndsStr(Right.Text, Left.Text));
      loSameText: Result.Number := Ord(SameText(Left.Text, Right.Text));
    else
      Fail(ATerm, 'invalid expression');
    end;
  end;
  Dec(FDepth);
end;

procedure TLWPTLintInterpreter.Emit(const ATerm: TLWPTLintTerm;
  const AItem: TLWPTLintItem; const AMessage: string);
var
  Level: string;
  N, I: Integer;
begin
  if AItem = nil then Fail(ATerm, 'cannot report a missing location');
  Level := Severity(AItem.Owner);
  if Level = '' then Exit;
  N := Length(FReport.Findings);
  if N >= LintMaxFindings then Fail(ATerm, 'diagnostic count budget exceeded');
  if (Length(AMessage) > 4096) or (Trim(AMessage) = '') then
    Fail(ATerm, 'report requires a nonempty message of at most 4096 bytes');
  for I := 1 to Length(AMessage) do
    if AMessage[I] < #32 then Fail(ATerm, 'report requires a single line of text');
  SetLength(FReport.Findings, N + 1);
  FReport.Findings[N].RuleSet := FRule.RuleSet;
  FReport.Findings[N].Rule := FRule.Name;
  FReport.Findings[N].Severity := Level;
  FReport.Findings[N].ProjectName := AItem.Owner.Source.ProjectName;
  FReport.Findings[N].Path := AItem.Owner.Source.RootRelativePath;
  FReport.Findings[N].Line := AItem.Line;
  FReport.Findings[N].Column := AItem.Column;
  FReport.Findings[N].Message := AMessage;
  if Level = 'error' then FReport.Failed := True;
end;

procedure TLWPTLintInterpreter.Repeated(const ATerm: TLWPTLintTerm; const AItems: TFPList);
var
  I: Integer;
begin
  for I := 0 to AItems.Count - 1 do
  begin
    FSlots[ATerm.Number].Item := TLWPTLintItem(AItems[I]);
    Execute(ATerm.B);
  end;
end;

{ A rule can keep no item: only a loop variable holds one, up to the end of
  its loop. So nothing outside this loop needs the part that it reads. }
procedure TLWPTLintInterpreter.Loop(const ATerm: TLWPTLintTerm);
var
  Items: TLWPTLintValue;
  Source: TLWPTLintFile;
  Part: TLWPTLintPart;
  I: Integer;
begin
  Items := Evaluate(ATerm.A);
  if Items.Number = 0 then Exit;
  case ATerm.A.Op of
    loFiles: Repeated(ATerm, FFiles);
    loChildren: Repeated(ATerm, Items.Item.Children);
    loNodes:
    begin
      Source := TLWPTLintFile(Items.Item);
      for I := 0 to Source.NodeParts.Count - 1 do
      begin
        Part := TLWPTLintPart(Source.NodeParts[I]);
        Part.Open;
        try
          Repeated(ATerm, Part.Nodes(Source));
        finally
          Part.Close;
        end;
      end;
    end;
    loTokens, loDirectives:
    begin
      Source := TLWPTLintFile(Items.Item);
      Source.TokenPart.Open;
      try
        if ATerm.A.Op = loTokens then Repeated(ATerm, Source.Tokens)
        else Repeated(ATerm, Source.Directives);
      finally
        Source.TokenPart.Close;
      end;
    end;
  else
    Fail(ATerm, 'invalid collection');
  end;
end;

{ The variables of every rule stay in memory until the run ends. }
procedure TLWPTLintInterpreter.Assign(const ATerm: TLWPTLintTerm);
var
  Value: TLWPTLintValue;
begin
  Value := Evaluate(ATerm.A);
  Inc(FHeld, Length(Value.Text) - Length(FSlots[ATerm.Number].Text));
  if FHeld > LintMaxAllocation then
    Fail(ATerm, 'variable budget of all rules exceeded, keep less text in variables');
  FSlots[ATerm.Number] := Value;
end;

procedure TLWPTLintInterpreter.Execute(const ATerm: TLWPTLintTerm);
var
  Item: TLWPTLintTerm;
  Value: TLWPTLintValue;
begin
  Visit(ATerm);
  case ATerm.Op of
    loBlock:
    begin
      Item := ATerm.A;
      while Item <> nil do
      begin
        Execute(Item);
        Item := Item.Next;
      end;
    end;
    loIf:
      if Evaluate(ATerm.A).Number <> 0 then Execute(ATerm.B)
      else if ATerm.C <> nil then Execute(ATerm.C);
    loFor: Loop(ATerm);
    loAssign: Assign(ATerm);
    loReport:
    begin
      Value := Evaluate(ATerm.A);
      Emit(ATerm, Value.Item, Evaluate(ATerm.B).Text);
    end;
  else
    Fail(ATerm, 'invalid statement');
  end;
  Dec(FDepth);
end;

{ Executes one more statement of the rule. The whole run is checked in between,
  so it can go over its limits by the share of one rule. Those errors name no
  rule, because the one that crosses the limit need not be an expensive one. }
procedure TLWPTLintInterpreter.Resume(var AProgress: TLWPTLintProgress;
  const ATerm: TLWPTLintTerm);
begin
  FRule := AProgress.Rule;
  FSlots := AProgress.Slots;
  FSteps := AProgress.Steps;
  FAllocated := AProgress.Allocated;
  Execute(ATerm);
  Inc(FRunSteps, AProgress.Steps - FSteps);
  Inc(FRunAllocated, FAllocated - AProgress.Allocated);
  AProgress.Steps := FSteps;
  AProgress.Allocated := FAllocated;
  if FRunSteps > Int64(LintMaxSteps) * LintMaxRuleShares then
    raise ELWPTLintError.Create(
      'instruction budget of all rules exceeded, enable fewer rules or select fewer files');
  if FRunAllocated > Int64(LintMaxAllocation) * LintMaxRuleShares then
    raise ELWPTLintError.Create(
      'allocation budget of all rules exceeded, enable fewer rules or select fewer files');
end;

{ Most rules loop over all files. A file that is not in memory has to be built
  for each of these loops, so the rules go through the files together: every
  rule runs up to its next such loop, then each file is given to all of them.
  No rule sees another one's variables, and the report sorts the findings. }
procedure TLWPTLintInterpreter.Run(const ARules: array of TLWPTLintRule);
var
  Rules: array of TLWPTLintProgress;
  I, J: Integer;
  Waiting: Boolean;

  function AtFiles(const ATerm: TLWPTLintTerm): Boolean;
  begin
    Result := (ATerm <> nil) and (ATerm.Op = loFor) and (ATerm.A.Op = loFiles);
  end;

begin
  Rules := nil;
  SetLength(Rules, Length(ARules));
  for I := 0 to High(Rules) do
  begin
    Rules[I].Rule := ARules[I];
    SetLength(Rules[I].Slots, ARules[I].SlotCount);
    Rules[I].Statement := ARules[I].Body.A;
    Rules[I].Steps := LintMaxSteps;
  end;
  Inc(FReport.RulesRun, Length(Rules));
  repeat
    Waiting := False;
    for I := 0 to High(Rules) do
    begin
      while (Rules[I].Statement <> nil) and not AtFiles(Rules[I].Statement) do
      begin
        Resume(Rules[I], Rules[I].Statement);
        Rules[I].Statement := Rules[I].Statement.Next;
      end;
      if Rules[I].Statement <> nil then Waiting := True;
    end;
    if not Waiting then Break;
    for J := 0 to FFiles.Count - 1 do
      for I := 0 to High(Rules) do
        if Rules[I].Statement <> nil then
        begin
          Rules[I].Slots[Rules[I].Statement.Number].Item := TLWPTLintItem(FFiles[J]);
          Resume(Rules[I], Rules[I].Statement.B);
        end;
    for I := 0 to High(Rules) do
      if Rules[I].Statement <> nil then Rules[I].Statement := Rules[I].Statement.Next;
  until False;
end;

end.

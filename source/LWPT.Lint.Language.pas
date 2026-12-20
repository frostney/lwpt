{ Version 1 lint grammar. Parsing resolves every name and type, including
  those in branches that do not execute. Only the operations below exist. }
unit LWPT.Lint.Language;

{$I Shared.inc}
{$J-}

interface

uses
  Contnrs,

  LWPT.Core,
  LWPT.Lint.Model;

type
  TLWPTLintType = (ltVoid, ltInteger, ltString, ltBoolean, ltFile, ltNode,
    ltToken, ltFiles, ltNodes, ltTokens);

  TLWPTLintOp = (loBlock, loIf, loFor, loAssign, loReport,
    loLiteral, loRead, loFiles, loNot, loAnd, loOr, loEqual, loDifferent,
    loLess, loGreater, loAtMost, loAtLeast, loPlus, loMinus,
    loLength, loLower, loIntToStr, loContains, loStartsWith, loEndsWith,
    loSameText, loApplies, loPath, loLocalPath, loProject, loWorkspace,
    loNodes, loTokens, loDirectives, loOwner, loLine, loColumn, loKind,
    loCategory, loName, loText, loTypeName, loParent, loChildren,
    loPrevious, loNext, loExists);

  TLWPTLintTerm = class
  public
    Op: TLWPTLintOp;
    ValueType: TLWPTLintType;
    A, B, C, Next: TLWPTLintTerm;
    Text: string;
    Number: Integer;
    Line, Column, Depth: Integer;
  end;

  TLWPTLintRule = class
  public
    RuleSet, Name, DefaultSeverity, SourceName: string;
    Severity: TStringArray; { indexed by owning project, empty when disabled }
    SlotCount: Integer;
    Body: TLWPTLintTerm;
  end;

  TLWPTLintRuleSet = class
  private
    FObjects: TObjectList;
  public
    Name: string;
    Rules: array of TLWPTLintRule;
    constructor Create;
    destructor Destroy; override;
  end;

function ParseLintRules(const ASource, AName: string): TLWPTLintRuleSet;

implementation

uses
  SysUtils,

  LWPT.Analysis.Pascal;

const
  MaxSlots = 128;
  MaxTerms = 16384;
  Scalars = [ltInteger, ltString, ltBoolean];
  Items = [ltFile, ltNode, ltToken];
  Lists = [ltFiles, ltNodes, ltTokens];
  TypeNames: array[TLWPTLintType] of string =
    ('statement', 'integer', 'string', 'boolean', 'file', 'node', 'token',
     'files', 'nodes', 'tokens');

type
  TLWPTLintSlot = record
    Name: string;
    ValueType: TLWPTLintType;
    ReadOnly: Boolean;
  end;

  TLWPTLintParser = class
  private
    FName, FSource: string;
    FTokens: TLWPTPascalTokenArray;
    FIndex, FDepth, FCount: Integer;
    FSlots: array[0..MaxSlots - 1] of TLWPTLintSlot;
    FRule: TLWPTLintRule;
    FSet: TLWPTLintRuleSet;
    procedure Fail(const AMessage: string);
    procedure Enter;
    function Current: string;
    function Take(const AText: string): Boolean;
    procedure Require(const AText: string);
    function Identifier: string;
    function NewTerm(const AOp: TLWPTLintOp; const AType: TLWPTLintType): TLWPTLintTerm;
    procedure CheckType(const AValue: TLWPTLintTerm; const AType: TLWPTLintType);
    function FindSlot(const AName: string): Integer;
    function DeclareSlot(const AName: string; const AType: TLWPTLintType;
      const AReadOnly: Boolean): Integer;
    function ReadProperty(const AValue: TLWPTLintTerm): TLWPTLintTerm;
    function ReadFunction(const AName: string): TLWPTLintTerm;
    function Primary: TLWPTLintTerm;
    function Expression(const APrecedence: Integer = 1): TLWPTLintTerm;
    function Statement: TLWPTLintTerm;
    function Block: TLWPTLintTerm;
    procedure ReadRule;
    procedure Parse;
  end;

constructor TLWPTLintRuleSet.Create;
begin
  inherited Create;
  FObjects := TObjectList.Create(True);
end;

destructor TLWPTLintRuleSet.Destroy;
begin
  FObjects.Free;
  inherited Destroy;
end;

procedure TLWPTLintParser.Fail(const AMessage: string);
var
  I, Line, Column: Integer;
begin
  Line := 1;
  Column := 1;
  I := FIndex;
  if I > High(FTokens) then I := High(FTokens);
  if I >= 0 then
  begin
    Line := FTokens[I].Line;
    Column := FTokens[I].Column;
    if FIndex <> I then Inc(Column, FTokens[I].Length);
  end;
  raise ELWPTLintError.CreateFmt('%s:%d:%d: %s', [FName, Line, Column, AMessage]);
end;

procedure TLWPTLintParser.Enter;
begin
  Inc(FDepth);
  if FDepth > LintMaxDepth then Fail('rule nesting budget exceeded');
end;

function TLWPTLintParser.Current: string;
begin
  if FIndex >= Length(FTokens) then Exit('');
  Result := FTokens[FIndex].Text;
end;

function TLWPTLintParser.Take(const AText: string): Boolean;
begin
  Result := Current = AText;
  if Result then Inc(FIndex);
end;

procedure TLWPTLintParser.Require(const AText: string);
begin
  if not Take(AText) then Fail('expected "' + AText + '"');
end;

function TLWPTLintParser.Identifier: string;
var
  I: Integer;
begin
  if (FIndex >= Length(FTokens)) or not (FTokens[FIndex].Kind in [ptIdentifier, ptKeyword]) then
    Fail('expected an identifier');
  Result := Copy(FSource, FTokens[FIndex].Offset + 1, FTokens[FIndex].Length);
  if Length(Result) > 64 then Fail('identifier exceeds 64 bytes');
  for I := 1 to Length(Result) do
    if not (Result[I] in ['A'..'Z', 'a'..'z', '0'..'9', '_']) then
      Fail('expected an ASCII identifier');
  Inc(FIndex);
end;

function TLWPTLintParser.NewTerm(const AOp: TLWPTLintOp; const AType: TLWPTLintType): TLWPTLintTerm;
var
  I: Integer;
begin
  if FSet.FObjects.Count >= MaxTerms then Fail('ruleset size budget exceeded');
  Result := TLWPTLintTerm.Create;
  FSet.FObjects.Add(Result);
  Result.Op := AOp;
  Result.ValueType := AType;
  Result.Depth := 1;
  I := FIndex;
  if I > High(FTokens) then I := High(FTokens);
  if I >= 0 then
  begin
    Result.Line := FTokens[I].Line;
    Result.Column := FTokens[I].Column;
  end;
end;

procedure TLWPTLintParser.CheckType(const AValue: TLWPTLintTerm; const AType: TLWPTLintType);
begin
  if AValue.ValueType <> AType then
    Fail('expected ' + TypeNames[AType] + ', got ' + TypeNames[AValue.ValueType]);
end;

function TLWPTLintParser.FindSlot(const AName: string): Integer;
var
  I: Integer;
begin
  for I := FCount - 1 downto 0 do
    if FSlots[I].Name = AName then Exit(I);
  Result := -1;
end;

function TLWPTLintParser.DeclareSlot(const AName: string; const AType: TLWPTLintType;
  const AReadOnly: Boolean): Integer;
begin
  if FCount >= MaxSlots then Fail('variable budget exceeded');
  if (AName = 'files') or (AName = 'true') or (AName = 'false')
     or (AName = 'report') or (AName = 'not') or (AName = 'begin')
     or (AName = 'end') or (AName = 'for') or (AName = 'if') then
    Fail('reserved name "' + AName + '"');
  if FindSlot(AName) >= 0 then Fail('duplicate variable "' + AName + '"');
  Result := FCount;
  FSlots[Result].Name := AName;
  FSlots[Result].ValueType := AType;
  FSlots[Result].ReadOnly := AReadOnly;
  Inc(FCount);
  if FCount > FRule.SlotCount then FRule.SlotCount := FCount;
end;

function TLWPTLintParser.ReadProperty(const AValue: TLWPTLintTerm): TLWPTLintTerm;
var
  Name: string;
  Value: TLWPTLintTerm;

  procedure Select(const AOp: TLWPTLintOp; const AType: TLWPTLintType);
  begin
    Value.Op := AOp;
    Value.ValueType := AType;
  end;

begin
  Value := NewTerm(loRead, ltVoid);
  Value.A := AValue;
  Name := LowerCase(Identifier);
  if AValue.ValueType in Items then
  begin
    if Name = 'name' then Select(loName, ltString)
    else if Name = 'kind' then Select(loKind, ltString)
    else if Name = 'category' then Select(loCategory, ltString)
    else if Name = 'line' then Select(loLine, ltInteger)
    else if Name = 'column' then Select(loColumn, ltInteger)
    else if Name = 'file' then Select(loOwner, ltFile)
    else if Name = 'exists' then Select(loExists, ltBoolean);
  end;
  if (AValue.ValueType in [ltNode, ltToken]) and (Name = 'text') then Select(loText, ltString);
  case AValue.ValueType of
    ltFile:
    begin
      if Name = 'path' then Select(loPath, ltString)
      else if Name = 'localpath' then Select(loLocalPath, ltString)
      else if Name = 'project' then Select(loProject, ltString)
      else if Name = 'workspace' then Select(loWorkspace, ltBoolean)
      else if Name = 'nodes' then Select(loNodes, ltNodes)
      else if Name = 'tokens' then Select(loTokens, ltTokens)
      else if Name = 'directives' then Select(loDirectives, ltTokens);
    end;
    ltNode:
    begin
      if Name = 'parent' then Select(loParent, ltNode)
      else if Name = 'children' then Select(loChildren, ltNodes)
      else if Name = 'typename' then Select(loTypeName, ltString);
    end;
    ltToken:
    begin
      if Name = 'previous' then Select(loPrevious, ltToken)
      else if Name = 'next' then Select(loNext, ltToken);
    end;
  end;
  if Value.ValueType = ltVoid then
    Fail('unknown ' + TypeNames[AValue.ValueType] + ' property "' + Name + '"');
  Value.Depth := AValue.Depth + 1;
  if Value.Depth > LintMaxDepth then Fail('rule expression depth exceeded');
  Result := Value;
end;

function TLWPTLintParser.ReadFunction(const AName: string): TLWPTLintTerm;
begin
  if AName = 'length' then Result := NewTerm(loLength, ltInteger)
  else if AName = 'lowercase' then Result := NewTerm(loLower, ltString)
  else if AName = 'inttostr' then Result := NewTerm(loIntToStr, ltString)
  else if AName = 'contains' then Result := NewTerm(loContains, ltBoolean)
  else if AName = 'startswith' then Result := NewTerm(loStartsWith, ltBoolean)
  else if AName = 'endswith' then Result := NewTerm(loEndsWith, ltBoolean)
  else if AName = 'sametext' then Result := NewTerm(loSameText, ltBoolean)
  else if AName = 'applies' then Result := NewTerm(loApplies, ltBoolean)
  else
  begin
    Fail('unknown rule function "' + AName + '"');
    Exit(nil);
  end;
  Result.A := Expression;
  case Result.Op of
    loLength:
      if not (Result.A.ValueType in Lists + [ltString]) then
        Fail('length expects text or a collection');
    loIntToStr: CheckType(Result.A, ltInteger);
    loApplies: CheckType(Result.A, ltFile);
    loLower: CheckType(Result.A, ltString);
  else
    CheckType(Result.A, ltString);
    Require(',');
    Result.B := Expression;
    CheckType(Result.B, ltString);
  end;
  Require(')');
end;

function TLWPTLintParser.Primary: TLWPTLintTerm;
var
  Name, Value: string;
  Slot, I: Integer;
begin
  if FIndex >= Length(FTokens) then Fail('expected an expression');
  if Take('(') then
  begin
    Result := Expression;
    Require(')');
  end
  else if Take('not') then
  begin
    Result := NewTerm(loNot, ltBoolean);
    Result.A := Expression(5);
    CheckType(Result.A, ltBoolean);
  end
  else if Current = 'files' then
  begin
    Result := NewTerm(loFiles, ltFiles);
    Inc(FIndex);
  end
  else if (Current = 'true') or (Current = 'false') then
  begin
    Result := NewTerm(loLiteral, ltBoolean);
    Result.Number := Ord(Current = 'true');
    Inc(FIndex);
  end
  else if FTokens[FIndex].Kind = ptString then
  begin
    Result := NewTerm(loLiteral, ltString);
    Value := Current;
    if Value[1] <> '''' then Fail('expected a single-quoted string');
    Result.Text := AnsiDequotedStr(Value, '''');
    if Length(Result.Text) > LintMaxStringBytes then Fail('rule string budget exceeded');
    Inc(FIndex);
  end
  else if FTokens[FIndex].Kind = ptNumber then
  begin
    Result := NewTerm(loLiteral, ltInteger);
    Value := Current;
    for I := 1 to Length(Value) do
      if not (Value[I] in ['0'..'9']) then Fail('expected a decimal integer');
    if not TryStrToInt(Value, Result.Number) then Fail('integer outside the supported range');
    Inc(FIndex);
  end
  else
  begin
    Name := LowerCase(Identifier);
    if Take('(') then Result := ReadFunction(Name)
    else
    begin
      Slot := FindSlot(Name);
      if Slot < 0 then Fail('unknown variable "' + Name + '"');
      Result := NewTerm(loRead, FSlots[Slot].ValueType);
      Result.Number := Slot;
    end;
  end;
  while Take('.') do Result := ReadProperty(Result);
end;

function BinaryOp(const ASymbol: string; out AOp: TLWPTLintOp): Integer;
begin
  if ASymbol = 'or' then AOp := loOr
  else if ASymbol = 'and' then AOp := loAnd
  else if ASymbol = '=' then AOp := loEqual
  else if ASymbol = '<>' then AOp := loDifferent
  else if ASymbol = '<' then AOp := loLess
  else if ASymbol = '>' then AOp := loGreater
  else if ASymbol = '<=' then AOp := loAtMost
  else if ASymbol = '>=' then AOp := loAtLeast
  else if ASymbol = '+' then AOp := loPlus
  else if ASymbol = '-' then AOp := loMinus
  else Exit(0);
  case AOp of
    loOr: Result := 1;
    loAnd: Result := 2;
    loPlus, loMinus: Result := 4;
  else
    Result := 3;
  end;
end;

function TLWPTLintParser.Expression(const APrecedence: Integer): TLWPTLintTerm;
var
  Op: TLWPTLintOp;
  Level: Integer;
  Term: TLWPTLintTerm;
begin
  Enter;
  Result := Primary;
  repeat
    Level := BinaryOp(Current, Op);
    if Level < APrecedence then Break;
    Term := NewTerm(Op, ltBoolean);
    Inc(FIndex);
    Term.A := Result;
    Term.B := Expression(Level + 1);
    CheckType(Term.B, Term.A.ValueType);
    case Op of
      loOr, loAnd: CheckType(Term.A, ltBoolean);
      loPlus, loMinus:
      begin
        if (Op = loMinus) or (Term.A.ValueType <> ltString) then CheckType(Term.A, ltInteger);
        Term.ValueType := Term.A.ValueType;
      end;
      loEqual, loDifferent:
        if not (Term.A.ValueType in Scalars) then Fail('compare scalar values only');
    else
      CheckType(Term.A, ltInteger);
    end;
    Term.Depth := Term.A.Depth + 1;
    if Term.Depth > LintMaxDepth then Fail('rule expression depth exceeded');
    Result := Term;
  until False;
  Dec(FDepth);
end;

function TLWPTLintParser.Block: TLWPTLintTerm;
var
  Last, Item: TLWPTLintTerm;
begin
  Result := NewTerm(loBlock, ltVoid);
  Require('begin');
  Last := nil;
  while not Take('end') do
  begin
    Item := Statement;
    if Last = nil then Result.A := Item
    else Last.Next := Item;
    Last := Item;
    if not Take(';') then
    begin
      Require('end');
      Break;
    end;
  end;
end;

function TLWPTLintParser.Statement: TLWPTLintTerm;
var
  Name: string;
  ItemType: TLWPTLintType;
  Slot: Integer;
begin
  Enter;
  if Current = 'begin' then Result := Block
  else if Take('if') then
  begin
    Result := NewTerm(loIf, ltVoid);
    Result.A := Expression;
    CheckType(Result.A, ltBoolean);
    Require('then');
    Result.B := Statement;
    if Take('else') then Result.C := Statement;
  end
  else if Take('for') then
  begin
    Result := NewTerm(loFor, ltVoid);
    Name := LowerCase(Identifier);
    Require('in');
    Result.A := Expression;
    case Result.A.ValueType of
      ltFiles: ItemType := ltFile;
      ltNodes: ItemType := ltNode;
      ltTokens: ItemType := ltToken;
    else
      Fail('for/in expects a collection');
      Exit(nil);
    end;
    Require('do');
    Result.Number := DeclareSlot(Name, ItemType, True);
    Result.B := Statement;
    Dec(FCount);
  end
  else if Current = 'report' then
  begin
    Result := NewTerm(loReport, ltVoid);
    Inc(FIndex);
    Require('(');
    Result.A := Expression;
    if not (Result.A.ValueType in Items) then Fail('report expects a file, node or token');
    Require(',');
    Result.B := Expression;
    CheckType(Result.B, ltString);
    Require(')');
  end
  else
  begin
    Result := NewTerm(loAssign, ltVoid);
    Name := LowerCase(Identifier);
    Slot := FindSlot(Name);
    if Slot < 0 then Fail('unknown statement or variable "' + Name + '"');
    if FSlots[Slot].ReadOnly then Fail('loop variables are read-only');
    Result.Number := Slot;
    Require(':=');
    Result.A := Expression;
    CheckType(Result.A, FSlots[Slot].ValueType);
  end;
  Dec(FDepth);
end;

procedure TLWPTLintParser.ReadRule;
var
  Name: string;
  Rule: TLWPTLintRule;
  ValueType: TLWPTLintType;
begin
  if Length(FSet.Rules) >= LintMaxRules then Fail('rule count budget exceeded');
  FCount := 0;
  FRule := TLWPTLintRule.Create;
  FSet.FObjects.Add(FRule);
  FRule.RuleSet := FSet.Name;
  FRule.SourceName := FName;
  FRule.Name := Identifier;
  for Rule in FSet.Rules do
    if SameText(FRule.Name, Rule.Name) then Fail('duplicate rule "' + FRule.Name + '"');
  SetLength(FSet.Rules, Length(FSet.Rules) + 1);
  FSet.Rules[High(FSet.Rules)] := FRule;
  FRule.DefaultSeverity := Current;
  if not (Take('info') or Take('warning') or Take('error')) then
    Fail('expected info, warning or error');
  Require(';');
  if Take('var') then
  repeat
    Name := LowerCase(Identifier);
    Require(':');
    if Take('integer') then ValueType := ltInteger
    else if Take('boolean') then ValueType := ltBoolean
    else if Take('string') then ValueType := ltString
    else
    begin
      Fail('expected integer, boolean or string');
      Exit;
    end;
    DeclareSlot(Name, ValueType, False);
    Require(';');
  until Current = 'begin';
  FRule.Body := Block;
  Require(';');
end;

procedure TLWPTLintParser.Parse;
begin
  Require('ruleset');
  FSet.Name := Identifier;
  Require('version');
  if not Take(IntToStr(LintLanguageVersion)) then Fail('unsupported lint language version');
  Require('ast');
  if not Take(IntToStr(LintASTVersion)) then Fail('unsupported lint AST version');
  Require(';');
  while Take('rule') do ReadRule;
  if Length(FSet.Rules) = 0 then Fail('expected at least one rule');
  Require('end');
  Require('.');
  if FIndex <> Length(FTokens) then Fail('unexpected text after ruleset');
end;

function ParseLintRules(const ASource, AName: string): TLWPTLintRuleSet;
var
  Parser: TLWPTLintParser;
begin
  if Length(ASource) > LintMaxRuleBytes then
    raise ELWPTLintError.Create(AName + ': ruleset byte budget exceeded');
  Parser := TLWPTLintParser.Create;
  try
    Parser.FName := AName;
    Parser.FSource := ASource;
    Parser.FTokens := TokenizePascal(ASource, AName, True);
    Result := TLWPTLintRuleSet.Create;
    try
      Parser.FSet := Result;
      Parser.Parse;
    except
      Result.Free;
      raise;
    end;
  finally
    Parser.Free;
  end;
end;

end.

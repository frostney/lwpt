{ LWPT.Analysis.References — source locations and spellings, without
  making a filesystem or compiler choice. }
unit LWPT.Analysis.References;

{$I Shared.inc}
{$J-}

interface

uses
  LWPT.Analysis.Pascal,
  LWPT.Core;

type
  TLWPTReferenceKind = (rkUnit, rkInclude);
  TLWPTReference = record
    Kind: TLWPTReferenceKind;
    Name, ExplicitPath: string;
    Line: Integer;
    InUses: Boolean;
    { An include continues in the mode of the source that reads it. }
    Comments: TLWPTPascalCommentMode;
  end;
  TLWPTUnitMacro = record
    Name, Replacement: string;
  end;
  TLWPTUnitMacros = array of TLWPTUnitMacro;
  { Why a caller cannot trust this source's list of inputs. }
  TLWPTReferenceProblem = record
    Line: Integer;
    Reason: string;
  end;
  TLWPTSourceReferences = record
    Items: array of TLWPTReference;
    Problems: array of TLWPTReferenceProblem;
    UnitMacros: TLWPTUnitMacros;
    LinkedObjects, LinkedResources, LinkedLibraries, Substitutions, UnitScopes: LWPT.Core.TStringArray;
    Uncertain: string;
    ChangesSearchPath, UnverifiedLink, Incomplete: Boolean;
  end;

const
  UnverifiedLinkReason = 'unverified linker input';

{ AComments is the mode in effect before the source's first token. }
function SourceReferences(const AText, ASource: string;
  const ADefines: LWPT.Core.TStringArray; const AInUses: Boolean;
  const AComments: TLWPTPascalCommentMode;
  const AReadInclude: TLWPTPascalIncludeReader): TLWPTSourceReferences;
{ Source defines and -d options share the same replacement grammar.
  False means expansion could hide additional compiler inputs. }
function RecordUnitMacro(const ADefinition: string; var AMacros: TLWPTUnitMacros): Boolean;
{ A clock has no stable value to compare before and after compilation. }
function ClockSubstitution(const AName: string): Boolean;

implementation

uses
  Classes,
  StrUtils,
  SysUtils;

type
  { Each arm of a conditional starts with exactly the grammar that
    preceded the directive. The scope after it is the union of possible
    continuations, including no arm at all when there is no else. }
  TLWPTPendingUnit = record
    Token: Integer;
    Name: string;
    AfterIn, AfterDot: Boolean;
  end;
  TLWPTPendingUnits = array of TLWPTPendingUnit;
  TLWPTReferenceBranch = record
    Initial, Alternatives: TLWPTPendingUnits;
    InitialUses, AnyUses, ParentActive, Remaining: Boolean;
  end;
  TLWPTReferenceReader = class
  private
    FText: string;
    FTokens: TLWPTPascalTokenArray;
    FDefines: LWPT.Core.TStringArray;
    FIndex, FCount, FDepth: Integer;
    FActive, FInUses: Boolean;
    FStack: array of TLWPTReferenceBranch;
    FPending: TLWPTPendingUnits;
    FEmitted: TStringList;
    FResult: TLWPTSourceReferences;
    procedure StartUnit;
    procedure UnionPending(var ATo: TLWPTPendingUnits; const AFrom: TLWPTPendingUnits);
    procedure FinishUnits;
    procedure Filename;
    procedure Problem(const AReason: string);
    procedure Unknown(const AReason: string; const AIncomplete: Boolean = True);
    function Known(const ASymbol: string): Boolean;
    procedure Add(const AKind: TLWPTReferenceKind; const AName, APath: string;
      const ALine: Integer);
    procedure Enter(const AWord, AArgument: string);
    procedure ContinueBranch(const AWord: string);
    procedure LinkedFile(const AOperand: string; const AResource: Boolean);
    procedure LinkedLibrary(const AOperand: string);
    procedure Scopes(const AOperand: string);
    procedure Directive;
    function Spelling: string;
    procedure ReadUnit;
  public
    destructor Destroy; override;
    function Read(const AText, ASource: string;
      const ADefines: LWPT.Core.TStringArray; const AInUses: Boolean;
      const AComments: TLWPTPascalCommentMode;
      const AReadInclude: TLWPTPascalIncludeReader): TLWPTSourceReferences;
  end;

function RecordUnitMacro(const ADefinition: string; var AMacros: TLWPTUnitMacros): Boolean;
var
  Name, Value: string;
  I: Integer;
begin
  I := Pos(':=', ADefinition);
  if I = 0 then Exit(True);
  Name := Trim(Copy(ADefinition, 1, I - 1));
  Value := Trim(Copy(ADefinition, I + 2, MaxInt));
  if not IsValidIdent(Name) or (Value = '') then Exit(False);
  { One decimal number or one string cannot introduce an import. A
    computed filename after "in" already makes the trace incomplete. }
  if Value[1] in ['0'..'9'] then
  begin
    for I := 2 to Length(Value) do
      if not (Value[I] in ['0'..'9']) then Exit(False);
    Exit(True);
  end;
  if Value[1] = '''' then
  begin
    I := 2;
    while I < Length(Value) do
    begin
      if Value[I] = '''' then
      begin
        Inc(I);
        if Value[I] <> '''' then Exit(False);
      end;
      Inc(I);
    end;
    Exit((I = Length(Value)) and (Value[Length(Value)] = ''''));
  end;
  if not IsValidIdent(Value) or PascalReservedWord(LowerCase(Value)) then Exit(False);
  SetLength(AMacros, Length(AMacros) + 1);
  AMacros[High(AMacros)].Name := Name;
  AMacros[High(AMacros)].Replacement := Value;
  Result := True;
end;

function ClockSubstitution(const AName: string): Boolean;
begin
  Result := MatchStr(AName, ['DATE', 'DATEYEAR', 'DATEMONTH', 'DATEDAY', 'TIME',
    'TIMEHOUR', 'TIMEMINUTE', 'TIMESECOND']);
end;

destructor TLWPTReferenceReader.Destroy;
begin
  FEmitted.Free;
  inherited Destroy;
end;

procedure TLWPTReferenceReader.Problem(const AReason: string);
var
  I: Integer;
begin
  I := Length(FResult.Problems);
  SetLength(FResult.Problems, I + 1);
  if FIndex < Length(FTokens) then FResult.Problems[I].Line := FTokens[FIndex].Line;
  FResult.Problems[I].Reason := AReason;
end;

procedure TLWPTReferenceReader.Unknown(const AReason: string; const AIncomplete: Boolean);
begin
  { An advisory warning can precede a later macro that hides an import. }
  if AIncomplete then
  begin
    FResult.Incomplete := True;
    Problem(AReason);
  end;
  if FResult.Uncertain = '' then FResult.Uncertain := AReason;
end;

function TLWPTReferenceReader.Known(const ASymbol: string): Boolean;
var
  Symbol: string;
begin
  for Symbol in FDefines do
    if (Symbol <> '') and SameText(ASymbol, Symbol) then Exit(True);
  Result := False;
end;

procedure TLWPTReferenceReader.Add(const AKind: TLWPTReferenceKind; const AName,
  APath: string; const ALine: Integer);
begin
  if FCount = Length(FResult.Items) then
    SetLength(FResult.Items, 8 + FCount * 2);
  FResult.Items[FCount].Kind := AKind;
  FResult.Items[FCount].Name := AName;
  FResult.Items[FCount].ExplicitPath := APath;
  FResult.Items[FCount].Line := ALine;
  FResult.Items[FCount].InUses := (AKind = rkInclude) and FInUses;
  Inc(FCount);
end;

procedure TLWPTReferenceReader.Enter(const AWord, AArgument: string);
var
  KnownTrue, KnownFalse: Boolean;
begin
  if FDepth = Length(FStack) then SetLength(FStack, FDepth * 2 + 8);
  KnownTrue := (AWord = 'ifdef') and Known(AArgument);
  KnownFalse := (AWord = 'ifndef') and Known(AArgument);
  FStack[FDepth].Initial := Copy(FPending);
  FStack[FDepth].Alternatives := nil;
  FStack[FDepth].ParentActive := FActive;
  FStack[FDepth].InitialUses := FInUses;
  FStack[FDepth].AnyUses := False;
  FStack[FDepth].Remaining := FActive and not KnownTrue;
  FActive := FActive and not KnownFalse;
  Inc(FDepth);
end;

{ Two arms can carry the very same name through the same directive.
  Preserve distinct dotted spellings. Independent optional name parts
  can have exponentially many expansions. Report a partial graph in
  that case so callers cannot narrow their selection on it. }
procedure TLWPTReferenceReader.UnionPending(var ATo: TLWPTPendingUnits;
  const AFrom: TLWPTPendingUnits);
const
  MAX_ALTERNATIVES = 256;
var
  State: TLWPTPendingUnit;
  I: Integer;
begin
  for State in AFrom do
  begin
    I := 0;
    while (I < Length(ATo)) and ((ATo[I].Token <> State.Token)
      or (ATo[I].AfterIn <> State.AfterIn) or (ATo[I].AfterDot <> State.AfterDot)
      or (ATo[I].Name <> State.Name)) do Inc(I);
    if I < Length(ATo) then Continue;
    if I >= MAX_ALTERNATIVES then
    begin
      Unknown('too many conditional spellings for one unit');
      Exit;
    end;
    SetLength(ATo, I + 1);
    ATo[I] := State;
  end;
end;

procedure TLWPTReferenceReader.ContinueBranch(const AWord: string);
var
  Branch: ^TLWPTReferenceBranch;
begin
  if FDepth = 0 then
  begin
    Unknown('conditional crosses a file boundary');
    Exit;
  end;
  Branch := @FStack[FDepth - 1];
  Branch^.AnyUses := Branch^.AnyUses or (FInUses and FActive);
  if FActive then UnionPending(Branch^.Alternatives, FPending);
  FPending := Copy(Branch^.Initial);
  FInUses := Branch^.InitialUses;
  if (AWord = 'else') or (AWord = 'elseif') then
  begin
    FActive := Branch^.Remaining;
    if AWord = 'else' then Branch^.Remaining := False;
  end
  else
  begin
    if Branch^.Remaining then UnionPending(Branch^.Alternatives, FPending);
    FPending := Branch^.Alternatives;
    FInUses := Branch^.AnyUses or (FInUses and Branch^.Remaining);
    FActive := Branch^.ParentActive;
    Dec(FDepth);
  end;
end;

procedure TLWPTReferenceReader.LinkedFile(const AOperand: string; const AResource: Boolean);
var
  Name: string;

  procedure Remember(var AFiles: LWPT.Core.TStringArray);
  begin
    SetLength(AFiles, Length(AFiles) + 1);
    AFiles[High(AFiles)] := Name;
  end;

begin
  { FPC takes a quoted filename or the rest of the directive. A resource
    script can in turn read other files. Only compiled resources and
    literal object names have a closed set of inputs here. }
  Name := UnquotePascalPath(AOperand);
  if (Name = '') or ((Pos('*', Name) <> 0) and not (AResource and SameText(Name, '*.res')))
    or (Pos('%', Name) <> 0)
    or (Pos('$', Name) <> 0) or (Pos('''', Name) <> 0) or (Pos('"', Name) <> 0)
    or (Name[1] = '~') or not IsWellFormedTreePath(Name) then
  begin
    FResult.UnverifiedLink := True;
    Problem(UnverifiedLinkReason + ' ' + AOperand);
    Exit;
  end;
  if ExtractFileExt(Name) = '' then
  begin
    if AResource then Name := Name + '.res' else Name := Name + '.o';
  end;
  if AResource then
  begin
    if not SameText(ExtractFileExt(Name), '.res') then
    begin
      FResult.UnverifiedLink := True;
      Problem(UnverifiedLinkReason + ' ' + AOperand);
    end;
    Remember(FResult.LinkedResources);
  end
  else Remember(FResult.LinkedObjects);
end;

{ FPC takes a name, a filename or a path, then an optional ',static' or
  ',shared'. The name alone does not say whether a file supplies it. }
procedure TLWPTReferenceReader.LinkedLibrary(const AOperand: string);
var
  Name: string;
  Quote: Char;
  I: Integer;
begin
  Name := Trim(AOperand);
  if (Name <> '') and (Name[1] in ['''', '"']) then
  begin
    Quote := Name[1];
    Delete(Name, 1, 1);
    I := Pos(Quote, Name);
  end
  else I := Pos(',', Name);
  if I > 0 then SetLength(Name, I - 1);
  Name := Trim(Name);
  if Name = '' then Exit;
  if (Name[1] in [':', '-', '~']) or (Pos('*', Name) <> 0) or (Pos('?', Name) <> 0)
    or (Pos('$', Name) <> 0) or not IsWellFormedTreePath(Name) then
  begin
    FResult.UnverifiedLink := True;
    Problem('unverified linker input ' + AOperand);
    Exit;
  end;
  I := Length(FResult.LinkedLibraries);
  SetLength(FResult.LinkedLibraries, I + 1);
  FResult.LinkedLibraries[I] := Name;
end;

{ FPC reads one identifier of each entry, and tries each of them as a
  prefix of every unit that it does not find. }
procedure TLWPTReferenceReader.Scopes(const AOperand: string);
var
  Entry, Scope: string;
  I: Integer;
begin
  for Entry in SplitString(AOperand, ',') do
  begin
    Scope := Trim(Entry);
    I := 1;
    while (I <= Length(Scope)) and (Scope[I] in ['A'..'Z', 'a'..'z', '0'..'9', '_']) do Inc(I);
    SetLength(Scope, I - 1);
    if Scope = '' then Continue;
    I := Length(FResult.UnitScopes);
    SetLength(FResult.UnitScopes, I + 1);
    FResult.UnitScopes[I] := Scope;
  end;
end;

procedure TLWPTReferenceReader.Directive;
var
  Word, Argument: string;
  I: Integer;
  Info: TLWPTPascalDirective;
begin
  Info := ParsePascalDirective(FTokens[FIndex]);
  Word := Info.Name;
  Argument := Info.Operand;
  { FPC searches for the file and records nothing about it. }
  if ContainsText(Argument, 'FILEEXISTS')
    and ((FActive and ((Info.ConditionalDelta > 0) or (Word = 'setc')))
    or ((FDepth > 0) and FStack[FDepth - 1].ParentActive and MatchStr(Word, ['elseif', 'elifc']))) then
  begin
    Problem('condition on the existence of a file');
    Unknown('condition on the existence of a file', False);
  end;
  if Info.ConditionalDelta > 0 then
    Enter(Word, Argument)
  else if (Word = 'else') or (Word = 'elseif')
    or (Info.ConditionalDelta < 0) then
    ContinueBranch(Word)
  else if FActive then
  begin
    if Info.IsInclude then
    begin
      Argument := PascalIncludeOperand(Argument);
      if Argument = '' then Exit;
      if Argument[1] = '%' then
      begin
        { FPC uppercases the name and accepts a missing closing percent. }
        Delete(Argument, 1, 1);
        if (Argument <> '') and (Argument[Length(Argument)] = '%') then
          SetLength(Argument, Length(Argument) - 1);
        I := Length(FResult.Substitutions);
        SetLength(FResult.Substitutions, I + 1);
        FResult.Substitutions[I] := UpperCase(Argument);
        if ClockSubstitution(FResult.Substitutions[I]) then
          Problem('time-dependent source substitution %' + Argument + '%')
        else if not IsValidIdent(Argument) then
          Problem('unverified source substitution %' + Argument + '%');
        Exit;
      end;
      { A real include can change symbols. }
      FDefines := nil;
      if FInUses then Unknown('include fragments in a uses clause', False);
      Add(rkInclude, Argument, '', FTokens[FIndex].Line);
      FResult.Items[FCount - 1].Comments := FTokens[FIndex].Comments;
    end
    else if (Word = 'define') or (Word = 'undef') then
    begin
      if Word = 'undef' then
        for I := 0 to High(FDefines) do
          if SameText(FDefines[I], Argument) then FDefines[I] := '';
      if Pos(':=', Argument) <> 0 then
      begin
        Unknown('source macros', False);
        if not RecordUnitMacro(Argument, FResult.UnitMacros) then
        begin
          FResult.Incomplete := True;
          Problem('macro definition ' + Argument);
        end;
      end;
    end
    else if (Word = 'unitpath') or (Word = 'includepath') or (Word = 'objectpath')
      or (Word = 'librarypath') or (Word = 'linklibpath') then
    begin
      FResult.ChangesSearchPath := True;
      Problem('source changes the compiler search path');
      Unknown('source search, link or resource directive', False);
    end
    else if Word = 'namespaces' then
    begin
      Scopes(Argument);
      Unknown('source namespaces', False);
    end
    else if (Word = 'link') or (Word = 'resource') or (Word = 'linkres')
      or (((Word = 'r') or (Word = 'l')) and not (Info.Following in ['+', '-'])) then
    begin
      LinkedFile(Argument, (Word <> 'l') and (Word <> 'link'));
      Unknown('source search, link or resource directive', False);
    end
    else if (Word = 'linklib') or (Word = 'linkframework') then
    begin
      { Named SDK frameworks belong to the platform toolchain. A path
        needs linker-specific resolution. }
      if Word = 'linklib' then LinkedLibrary(Argument)
      else if (Pos('/', Argument) <> 0) or (Pos('\', Argument) <> 0) then
      begin
        FResult.UnverifiedLink := True;
        Problem(UnverifiedLinkReason + ' ' + Argument);
      end;
      Unknown('source search, link or resource directive', False);
    end;
  end;
end;

function TLWPTReferenceReader.Spelling: string;
begin
  Result := Copy(FText, FTokens[FIndex].Offset + 1, FTokens[FIndex].Length);
  if (Result <> '') and (Result[1] = '&') then Delete(Result, 1, 1);
end;

procedure TLWPTReferenceReader.FinishUnits;
var
  Pending: TLWPTPendingUnit;
  Key: string;
begin
  for Pending in FPending do
  begin
    if Pending.Token < 0 then Continue;
    if Pending.AfterIn then Unknown('dynamic unit filename');
    if Pending.AfterDot then Unknown('incomplete unit name');
    Key := IntToStr(Pending.Token) + ':' + Pending.Name;
    if FEmitted.IndexOf(Key) >= 0 then Continue;
    FEmitted.Add(Key);
    Add(rkUnit, Pending.Name, '', FTokens[Pending.Token].Line);
  end;
  FPending := nil;
end;

{ Represent an empty slot explicitly. In a conditional prefix like
  an optional Vendor. before Clock, the other arm starts a new name. }
procedure TLWPTReferenceReader.StartUnit;
begin
  FinishUnits;
  SetLength(FPending, 1);
  FPending[0].Token := -1;
end;

procedure TLWPTReferenceReader.Filename;
var
  Pending: TLWPTPendingUnit;
  I: Integer;
begin
  { FPC joins the lines of such a string and strips their indentation. }
  if FTokens[FIndex].Multiline then Unknown('multi-line string as a unit filename');
  I := 0;
  for Pending in FPending do
    if Pending.AfterIn and (Pending.Token >= 0) then
      Add(rkUnit, Pending.Name, UnquotePascalPath(FTokens[FIndex].Text), FTokens[Pending.Token].Line)
    else
    begin
      FPending[I] := Pending;
      Inc(I);
    end;
  if I = Length(FPending) then Unknown('unexpected uses filename');
  SetLength(FPending, I);
end;

procedure TLWPTReferenceReader.ReadUnit;
var
  I: Integer;
  Part: string;

  { Independent platform guards can share a final semicolon. Their
    union admits an impossible pair of adjacent names. Keep the first
    name as well as the second if an empty arm can accept the latter.
    A pending filename or dotted suffix still needs its own parser. }
  function HasEmptyArm: Boolean;
  var
    Pending: TLWPTPendingUnit;
  begin
    Result := False;
    if (FDepth = 0) or (Length(FPending) < 2) then Exit;
    for Pending in FPending do
    begin
      if Pending.AfterIn or Pending.AfterDot then Exit(False);
      if Pending.Token < 0 then Result := True;
    end;
  end;

begin
  if HasEmptyArm then
  begin
    Unknown('fragmented uses clause', False);
    StartUnit;
  end;
  if Length(FPending) = 0 then StartUnit;
  Part := Spelling;
  for I := 0 to High(FPending) do
  begin
    if FPending[I].AfterDot then
      FPending[I].Name := FPending[I].Name + '.' + Part
    else
    begin
      if FPending[I].Token >= 0 then Unknown('fragmented uses clause');
      FPending[I].Token := FIndex;
      FPending[I].Name := Part;
    end;
    FPending[I].AfterDot := False;
  end;
end;

function TLWPTReferenceReader.Read(const AText, ASource: string;
  const ADefines: LWPT.Core.TStringArray; const AInUses: Boolean;
  const AComments: TLWPTPascalCommentMode;
  const AReadInclude: TLWPTPascalIncludeReader): TLWPTSourceReferences;
var
  I: Integer;
begin
  FText := AText;
  if Copy(FText, 1, 3) = #$EF#$BB#$BF then Delete(FText, 1, 3);
  FTokens := TokenizeReferences(FText, ASource, AInUses, AComments, AReadInclude);
  FEmitted := TStringList.Create;
  FEmitted.CaseSensitive := True;
  FEmitted.Sorted := True;
  FDefines := Copy(ADefines);
  FInUses := AInUses;
  if AInUses then StartUnit;
  FActive := True;
  while FIndex < Length(FTokens) do
  begin
    if FTokens[FIndex].Kind = ptDirective then Directive
    { FPC ends such a string at the line break where it skips the text, so
      this token can hide directives in an inactive branch as well. }
    else if (FTokens[FIndex].Kind = ptString) and not FTokens[FIndex].Multiline
      and ((Pos(#10, FTokens[FIndex].Text) > 0)
        or (Pos(#13, FTokens[FIndex].Text) > 0)) then
      Unknown('line break inside a quoted string')
    else if FActive then
    begin
      if (FTokens[FIndex].Text = 'uses')
        and (FText[FTokens[FIndex].Offset + 1] <> '&') then
      begin
        FInUses := True;
        StartUnit;
      end
      else if FInUses then
      begin
        { Two independent guards may each contain a terminator
          (Unix and Windows are a common pair). Their union also
          admits neither. A declaration closes that impossible arm. }
        if (FTokens[FIndex].Text = 'in') and (FText[FTokens[FIndex].Offset + 1] <> '&') then
        begin
          if Length(FPending) = 0 then Unknown('unit name missing before in');
          for I := 0 to High(FPending) do FPending[I].AfterIn := True;
        end
        else if FTokens[FIndex].Kind = ptString then Filename
        else if FTokens[FIndex].Text = ',' then StartUnit
        else if FTokens[FIndex].Text = '.' then
        begin
          for I := 0 to High(FPending) do
            if FPending[I].Token < 0 then Unknown('fragmented uses clause')
            else FPending[I].AfterDot := True;
        end
        else if (FTokens[FIndex].Text = ';') or ((FTokens[FIndex].Kind = ptKeyword)
          and PascalReservedWord(FTokens[FIndex].Text)) then
        begin
          FinishUnits;
          FInUses := False;
        end
        else if FTokens[FIndex].Kind in [ptIdentifier, ptKeyword] then ReadUnit
        else Unknown('fragmented uses clause');
      end
    end;
    Inc(FIndex);
  end;
  FinishUnits;
  if FInUses and not AInUses then Unknown('uses clause crosses a file boundary');
  if FDepth <> 0 then Unknown('conditional crosses a file boundary');
  SetLength(FResult.Items, FCount);
  Result := FResult;
end;

function SourceReferences(const AText, ASource: string;
  const ADefines: LWPT.Core.TStringArray; const AInUses: Boolean;
  const AComments: TLWPTPascalCommentMode;
  const AReadInclude: TLWPTPascalIncludeReader): TLWPTSourceReferences;
var
  Reader: TLWPTReferenceReader;
begin
  Reader := TLWPTReferenceReader.Create;
  try
    Result := Reader.Read(AText, ASource, ADefines, AInUses, AComments, AReadInclude);
  finally
    Reader.Free;
  end;
end;

end.

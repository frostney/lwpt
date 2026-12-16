{ LWPT.Analysis.References — source locations and spellings, without
  making a filesystem or compiler choice. }
unit LWPT.Analysis.References;

{$I Shared.inc}
{$J-}

interface

uses
  LWPT.Core;

type
  TLWPTReferenceKind = (rkUnit, rkInclude);
  TLWPTReference = record
    Kind: TLWPTReferenceKind;
    Name, ExplicitPath: string;
    Line: Integer;
    InUses: Boolean;
  end;
  TLWPTSourceReferences = record
    Items: array of TLWPTReference;
    Uncertain: string;
  end;

function SourceReferences(const AText, ASource: string;
  const ADefines: LWPT.Core.TStringArray; const AInUses: Boolean): TLWPTSourceReferences;

implementation

uses
  SysUtils,

  LWPT.Analysis.Pascal;

type
  { Each arm of a conditional starts with exactly the grammar that
    preceded the directive. The scope after it is the union of possible
    continuations, including no arm at all when there is no else. }
  TBranch = record
    InitialUses, AnyUses, ParentActive, Remaining: Boolean;
  end;
  TReader = class
  private
    FText: string;
    FTokens: TLWPTPascalTokenArray;
    FDefines: LWPT.Core.TStringArray;
    FIndex, FCount, FDepth: Integer;
    FActive, FInUses: Boolean;
    FStack: array of TBranch;
    FResult: TLWPTSourceReferences;
    procedure Unknown(const AReason: string);
    function Known(const ASymbol: string): Boolean;
    procedure Add(const AKind: TLWPTReferenceKind; const AName, APath: string;
      const ALine: Integer);
    procedure Enter(const AWord, AArgument: string);
    procedure ContinueBranch(const AWord: string);
    procedure Directive;
    function Spelling: string;
    procedure ReadUnit;
  public
    function Read(const AText, ASource: string;
      const ADefines: LWPT.Core.TStringArray; const AInUses: Boolean): TLWPTSourceReferences;
  end;

function Unquote(const AText: string): string;
begin
  if (Length(AText) >= 2) and (AText[1] in ['''', '"'])
    and (AText[Length(AText)] = AText[1]) then
    Result := AnsiDequotedStr(AText, AText[1])
  else Result := AText;
end;

procedure TReader.Unknown(const AReason: string);
begin
  if FResult.Uncertain = '' then FResult.Uncertain := AReason;
end;

function TReader.Known(const ASymbol: string): Boolean;
var
  Symbol: string;
begin
  for Symbol in FDefines do
    if SameText(ASymbol, Symbol) then Exit(True);
  Result := False;
end;

procedure TReader.Add(const AKind: TLWPTReferenceKind; const AName,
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

procedure TReader.Enter(const AWord, AArgument: string);
var
  KnownTrue, KnownFalse: Boolean;
begin
  if FDepth = Length(FStack) then SetLength(FStack, FDepth * 2 + 8);
  KnownTrue := (AWord = 'ifdef') and Known(AArgument);
  KnownFalse := (AWord = 'ifndef') and Known(AArgument);
  FStack[FDepth].ParentActive := FActive;
  FStack[FDepth].InitialUses := FInUses;
  FStack[FDepth].AnyUses := False;
  FStack[FDepth].Remaining := FActive and not KnownTrue;
  FActive := FActive and not KnownFalse;
  Inc(FDepth);
end;

procedure TReader.ContinueBranch(const AWord: string);
var
  Branch: ^TBranch;
begin
  if FDepth = 0 then
  begin
    Unknown('conditional crosses a file boundary');
    Exit;
  end;
  Branch := @FStack[FDepth - 1];
  Branch^.AnyUses := Branch^.AnyUses or (FInUses and FActive);
  FInUses := Branch^.InitialUses;
  if (AWord = 'else') or (AWord = 'elseif') then
  begin
    FActive := Branch^.Remaining;
    if AWord = 'else' then Branch^.Remaining := False;
  end
  else
  begin
    FInUses := Branch^.AnyUses or (FInUses and Branch^.Remaining);
    FActive := Branch^.ParentActive;
    Dec(FDepth);
  end;
end;

procedure TReader.Directive;
var
  Word, Argument: string;
  Following: Char;
begin
  Word := PascalDirectiveWord(FTokens[FIndex], Following);
  Argument := PascalDirectiveOperand(FTokens[FIndex]);
  if PascalConditionalDirectiveDelta(FTokens[FIndex]) > 0 then
    Enter(Word, Argument)
  else if (Word = 'else') or (Word = 'elseif')
    or (PascalConditionalDirectiveDelta(FTokens[FIndex]) < 0) then
    ContinueBranch(Word)
  else if FActive then
  begin
    if PascalIncludeDirective(FTokens[FIndex]) then
    begin
      { An included source can define or undefine symbols. }
      FDefines := nil;
      Argument := Unquote(Argument);
      if (Length(Argument) >= 2) and (Argument[1] = '%')
        and (Argument[Length(Argument)] = '%') then Exit;
      if FInUses then Unknown('include fragments in a uses clause');
      Add(rkInclude, Argument, '', FTokens[FIndex].Line);
    end
    else if (Word = 'define') or (Word = 'undef') then
    begin
      if Known(Argument) or (Word = 'undef') then FDefines := nil;
      if Pos(':=', Argument) <> 0 then Unknown('source macros');
    end
    else if (Word = 'unitpath') or (Word = 'includepath') or (Word = 'link')
      or (Word = 'linkframework') or (Word = 'linklibpath')
      or (Word = 'linklib') or (Word = 'resource') or (Word = 'linkres')
      or (Word = 'l') or ((Word = 'r') and not (Following in ['+', '-'])) then
      Unknown('source search, link or resource directive');
  end;
end;

function TReader.Spelling: string;
begin
  Result := Copy(FText, FTokens[FIndex].Offset + 1, FTokens[FIndex].Length);
  if (Result <> '') and (Result[1] = '&') then Delete(Result, 1, 1);
end;

procedure TReader.ReadUnit;
var
  Name, Path: string;
  Line: Integer;
begin
  Name := Spelling;
  Line := FTokens[FIndex].Line;
  while (FIndex + 2 < Length(FTokens)) and (FTokens[FIndex + 1].Text = '.')
    and (FTokens[FIndex + 2].Kind in [ptIdentifier, ptKeyword]) do
  begin
    Inc(FIndex, 2);
    Name := Name + '.' + Spelling;
  end;
  Path := '';
  if (FIndex < High(FTokens)) and (FTokens[FIndex + 1].Text = 'in') then
  begin
    Inc(FIndex);
    if (FIndex < High(FTokens)) and (FTokens[FIndex + 1].Kind = ptString) then
    begin
      Inc(FIndex);
      Path := Unquote(FTokens[FIndex].Text);
    end
    else Unknown('dynamic unit filename');
  end;
  Add(rkUnit, Name, Path, Line);
end;

function TReader.Read(const AText, ASource: string;
  const ADefines: LWPT.Core.TStringArray; const AInUses: Boolean): TLWPTSourceReferences;
begin
  FText := AText;
  FTokens := TokenizePascal(AText, ASource);
  FDefines := ADefines;
  FInUses := AInUses;
  FActive := True;
  while FIndex < Length(FTokens) do
  begin
    if FTokens[FIndex].Kind = ptDirective then Directive
    else if FActive then
    begin
      if (FTokens[FIndex].Text = 'uses')
        and (FText[FTokens[FIndex].Offset + 1] <> '&') then FInUses := True
      else if FInUses then
      begin
        { Two independent guards may each contain a terminator
          (Unix and Windows are a common pair). Their union also
          admits neither. A declaration closes that impossible arm. }
        if (FTokens[FIndex].Text = ';') or ((FTokens[FIndex].Kind = ptKeyword)
          and PascalReservedWord(FTokens[FIndex].Text)) then FInUses := False
        else if FTokens[FIndex].Kind in [ptIdentifier, ptKeyword] then ReadUnit
        else if FTokens[FIndex].Text <> ',' then Unknown('fragmented uses clause');
      end
      else if (FTokens[FIndex].Kind = ptString)
        and ((Pos(#10, FTokens[FIndex].Text) > 0)
          or (Pos(#13, FTokens[FIndex].Text) > 0)) then
        Unknown('line break inside a quoted string');
    end;
    Inc(FIndex);
  end;
  if FDepth <> 0 then Unknown('conditional crosses a file boundary');
  SetLength(FResult.Items, FCount);
  Result := FResult;
end;

function SourceReferences(const AText, ASource: string;
  const ADefines: LWPT.Core.TStringArray; const AInUses: Boolean): TLWPTSourceReferences;
var
  Reader: TReader;
begin
  Reader := TReader.Create;
  try
    Result := Reader.Read(AText, ASource, ADefines, AInUses);
  finally
    Reader.Free;
  end;
end;

end.

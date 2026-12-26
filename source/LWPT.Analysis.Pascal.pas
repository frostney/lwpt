{ LWPT.Analysis.Pascal — token and typed-region analysis for Object Pascal. }
unit LWPT.Analysis.Pascal;

{$I Shared.inc}
{$J-}

interface

uses
  SysUtils,

  LWPT.Core;

type
  ELWPTPascalAnalysisError = class(ELWPTError);

  TLWPTPascalTokenKind = (ptIdentifier, ptKeyword, ptNumber, ptString,
    ptSymbol, ptDirective);

  TLWPTPascalToken = record
    Kind: TLWPTPascalTokenKind;
    Text: string;
    Offset: Integer; { zero-based byte offset }
    Length: Integer;
    Line: Integer;   { one-based source line }
    Column: Integer; { one-based byte column }
  end;
  TLWPTPascalTokenArray = array of TLWPTPascalToken;
  TLWPTPascalDirective = record
    Name, Operand: string;
    Following: Char;
    ConditionalDelta: Integer;
    IsInclude: Boolean;
  end;

  { What the start of a source says about its header. Only the compiler can
    tell when the header is conditional. After an include, a word that
    declares a module is still its header; any other word may follow a header
    that the include holds. }
  TLWPTPascalHeader = (phMissing, phConditional, phAfterInclude, phPlain);

  { The formatter uses the nesting depth and the conditional context of
    the directive to bound local reads. Other callers scan only their text. }
  TLWPTPascalIncludeReader = function(const AFrom, AName: string;
    const ADepth: Integer; const AConditional: Boolean;
    out APath, AContents: string): Boolean of object;

  TLWPTPascalTokenRange = record
    StartToken: Integer;
    EndToken: Integer; { exclusive }
  end;

  TLWPTPascalRoutineKind = (prProcedure, prFunction, prConstructor,
    prDestructor, prOperator);

  TLWPTPascalRegionKind = (pgUnitDeclarations, pgRoutineDeclarations,
    pgRoutineBody, pgProgramBody, pgInitialization, pgFinalization);

  TLWPTPascalRoutine = record
    Kind: TLWPTPascalRoutineKind;
    Name: string;
    ParentRoutine: Integer; { -1 for a top-level routine }
    Header: TLWPTPascalTokenRange;
    BodyRegion: Integer; { -1 for forward/external declarations }
  end;
  TLWPTPascalRoutineArray = array of TLWPTPascalRoutine;

  TLWPTPascalRegion = record
    Kind: TLWPTPascalRegionKind;
    OwnerRoutine: Integer; { -1 for unit/program regions }
    Tokens: TLWPTPascalTokenRange;
  end;
  TLWPTPascalRegionArray = array of TLWPTPascalRegion;

  TLWPTPascalDocument = record
    SourceName: string;
    Tokens: TLWPTPascalTokenArray;
    Routines: TLWPTPascalRoutineArray;
    Regions: TLWPTPascalRegionArray;
  end;

{ True only for words reserved across the supported escaped-identifier
  modes. A token marked ptKeyword may still name a program or parameter. }
function PascalReservedWord(const AName: string): Boolean;
{ AStrictStrings rejects a quoted string that reaches the end of its line,
  as FPC does for code it compiles. The analyses keep the default: they
  also read inactive conditional branches, where FPC tolerates such
  text, so a string there runs on to its closing quote. A caller that
  rewrites the source (the formatter) asks for the strict reading. }
function TokenizePascal(const ASource: string;
  const ASourceName: string = '';
  const AStrictStrings: Boolean = False;
  const AStopAtSemicolon: Boolean = False;
  const AReadInclude: TLWPTPascalIncludeReader = nil;
  const AIncludeHasCode: PBoolean = nil): TLWPTPascalTokenArray;
function UnquotePascalPath(const AText: string): string;
function PascalIncludeOperand(const AOperand: string): string;
function PascalIncludeName(const AOperand: string): string;
{ Read the same source and report the same lexical errors, retaining
  only the tokens the reference reader can observe. }
function TokenizeReferences(const ASource, ASourceName: string;
  const AInUses: Boolean): TLWPTPascalTokenArray;
function AnalyzePascal(const ASource: string;
  const ASourceName: string = ''): TLWPTPascalDocument;
function PascalRegionIsExecutable(const AKind: TLWPTPascalRegionKind):
  Boolean;
function PascalDirectiveWord(const AToken: TLWPTPascalToken;
  out AFollowing: Char): string;
function ParsePascalDirective(const AToken: TLWPTPascalToken): TLWPTPascalDirective;
function PascalIncludeDirective(const AToken: TLWPTPascalToken): Boolean;
{ +1 for a directive token that opens a conditional block ($IF, $IFDEF,
  $IFNDEF, $IFOPT), -1 for one that closes it ($ENDIF, $IFEND), and 0 for
  every other token. }
function PascalConditionalDirectiveDelta(const AToken: TLWPTPascalToken):
  Integer;
{ AWord is the first word outside directives, lowercase. It is the program's
  first statement or declaration when a program has no header. }
function ReadPascalHeader(const ASource, ASourceName: string;
  out AWord: string): TLWPTPascalHeader;

implementation

const
  AmbiguousCommentMode = 'conditional mode makes comment nesting ambiguous';
  Utf8ByteOrderMark = #$EF#$BB#$BF;
  PascalKeywords: array[0..111] of string = (
    'absolute', 'abstract', 'and', 'array', 'as', 'asm', 'assembler',
    'automated', 'begin', 'case', 'cdecl', 'class', 'const',
    'constructor', 'contains', 'default', 'deprecated', 'destructor',
    'dispid', 'dispinterface', 'div', 'do', 'downto', 'dynamic', 'else',
    'end', 'except', 'experimental', 'export', 'exports', 'external',
    'far', 'file', 'finalization', 'finally', 'for', 'forward', 'function',
    'generic', 'goto', 'helper', 'if', 'implementation', 'implements',
    'in', 'index', 'inherited', 'initialization', 'inline', 'interface',
    'is', 'label', 'library', 'local', 'message', 'mod', 'name', 'near',
    'nil', 'nodefault', 'not', 'object', 'of', 'on', 'operator', 'or',
    'out', 'overload', 'override', 'package', 'packed', 'pascal',
    'platform', 'private', 'procedure', 'program', 'property', 'protected',
    'public', 'published', 'raise', 'read', 'record', 'register', 'reintroduce',
    'repeat', 'requires', 'resourcestring', 'safecall', 'sealed', 'self', 'set',
    'shl', 'shr', 'specialize', 'static', 'strict', 'string', 'then',
    'threadvar', 'to', 'try', 'type', 'unit', 'until', 'uses', 'var', 'virtual',
    'while', 'with', 'write', 'xor');

function IsIdentifierStart(const ACharacter: Char): Boolean; inline;
begin
  Result := (ACharacter in ['A'..'Z', 'a'..'z', '_'])
    or (Ord(ACharacter) >= 128);
end;

function IsIdentifierPart(const ACharacter: Char): Boolean; inline;
begin
  Result := IsIdentifierStart(ACharacter) or (ACharacter in ['0'..'9']);
end;

function PascalReservedWord(const AName: string): Boolean;
const
  { The words FPC 3.2.2 reserves in every mode that accepts `&` escapes:
    the keyword:alllanguagemodes entries of compiler/tokens.pas, including
    those excluded only from the ISO and Extended Pascal modes, which have
    no `&` escapes. They can only be used escaped, so every unescaped
    occurrence is syntax, not a use. Mode-dependent (class, try, property,
    ...) and context-sensitive (inline, on, out, operator) words are
    deliberately absent. }
  ReservedWords: array[0..53] of string = (
    'do', 'if', 'in', 'of', 'or', 'to', 'and', 'asm', 'div', 'end', 'for',
    'mod', 'nil', 'not', 'set', 'shl', 'shr', 'var', 'xor', 'case', 'else',
    'file', 'goto', 'then', 'type', 'unit', 'uses', 'with', 'array', 'begin',
    'const', 'label', 'until', 'while', 'downto', 'object', 'packed',
    'record', 'repeat', 'string', 'exports', 'library', 'program',
    'function', 'bitpacked', 'inherited', 'interface', 'otherwise',
    'procedure', 'threadvar', 'destructor', 'constructor', 'implementation',
    'resourcestring');
var
  WordIndex: Integer;
begin
  for WordIndex := Low(ReservedWords) to High(ReservedWords) do
    if SameText(AName, ReservedWords[WordIndex]) then Exit(True);
  Result := False;
end;

function IsKeyword(const AValue: string): Boolean;
var
  CompareResult, HighIndex, KeywordIndex, LowIndex: Integer;
begin
  LowIndex := Low(PascalKeywords);
  HighIndex := High(PascalKeywords);
  while LowIndex <= HighIndex do
  begin
    KeywordIndex := LowIndex + ((HighIndex - LowIndex) div 2);
    CompareResult := CompareStr(AValue, PascalKeywords[KeywordIndex]);
    if CompareResult = 0 then Exit(True);
    if CompareResult < 0 then
      HighIndex := KeywordIndex - 1
    else
      LowIndex := KeywordIndex + 1;
  end;
  Result := False;
end;

{ LowerCase always allocates; most tokens are already lower case. }
function HasUpperCase(const AValue: string): Boolean;
var
  Position: Integer;
begin
  for Position := 1 to Length(AValue) do
    if AValue[Position] in ['A'..'Z'] then
      Exit(True);
  Result := False;
end;

procedure RaiseLexicalError(const ASourceName, AMessage: string;
  const ALine, AColumn: Integer);
var
  Prefix: string;
begin
  Prefix := ASourceName;
  if Prefix = '' then Prefix := '<source>';
  raise ELWPTPascalAnalysisError.CreateFmt('%s(%d,%d): %s',
    [Prefix, ALine, AColumn, AMessage]);
end;

function UnquotePascalPath(const AText: string): string;
begin
  if (Length(AText) >= 2) and (AText[1] in ['''', '"'])
    and (AText[Length(AText)] = AText[1]) then
    Result := AnsiDequotedStr(AText, AText[1])
  else Result := AText;
end;

function PascalIncludeOperand(const AOperand: string): string;
var
  I: Integer;
begin
  { FPC takes one token, removing quotes and doubled quote escapes
    before testing for a substitution. The trailing percent is optional. }
  Result := AOperand;
  if Result = '' then Exit;
  if Result[1] in ['''', '"'] then
  begin
    I := 2;
    while I <= Length(AOperand) do
    begin
      if AOperand[I] = AOperand[1] then
      begin
        if (I = Length(AOperand)) or (AOperand[I + 1] <> AOperand[1]) then
        begin
          Result := UnquotePascalPath(Copy(AOperand, 1, I));
          Break;
        end;
        Inc(I);
      end;
      Inc(I);
    end;
  end
  else
  begin
    I := Pos(' ', Result);
    if I <> 0 then SetLength(Result, I - 1);
  end;
end;

function PascalIncludeName(const AOperand: string): string;
begin
  Result := PascalIncludeOperand(AOperand);
  if (Result <> '') and (Result[1] = '%') then Result := '';
end;

type
  TLWPTTokenSelection = (tsAllTokens, tsReferences, tsUsesFragment, tsCommentMode);
  TCommentMode = record
    Nested, Uncertain, IncludeHasCode: Boolean;
    ReadInclude: TLWPTPascalIncludeReader;
  end;

function ScanPascal(const ASource, ASourceName: string;
  const AStrictStrings, AStopAtSemicolon: Boolean;
  const ASelection: TLWPTTokenSelection; var AMode: TCommentMode;
  const ADepth: Integer = 0; const AConditional: Boolean = False): TLWPTPascalTokenArray;
var
  Column, Index, Line, StartColumn, StartIndex, StartLine, TokenCapacity,
    TokenCount: Integer;
  InUses: Boolean;
  ConditionalDepth: Integer;

  procedure Advance;
  begin
    if Index > Length(ASource) then Exit;
    if ASource[Index] = #13 then
    begin
      Inc(Index);
      if (Index <= Length(ASource)) and (ASource[Index] = #10) then
        Inc(Index);
      Inc(Line);
      Column := 1;
    end
    else if ASource[Index] = #10 then
    begin
      Inc(Index);
      Inc(Line);
      Column := 1;
    end
    else
    begin
      Inc(Index);
      Inc(Column);
    end;
  end;

  procedure AddToken(const AKind: TLWPTPascalTokenKind;
    const ANormalize: Boolean = True; const AStripEscape: Boolean = False);
  begin
    if ASelection = tsCommentMode then Exit;
    if (ASelection <> tsAllTokens) and not InUses and (AKind <> ptDirective)
      and not ((AKind = ptString) and (StartLine <> Line)) then Exit;
    if TokenCount = TokenCapacity then
    begin
      if TokenCapacity = 0 then TokenCapacity := 64
      else TokenCapacity := TokenCapacity * 2;
      SetLength(Result, TokenCapacity);
    end;
    Result[TokenCount].Kind := AKind;
    Result[TokenCount].Text := Copy(ASource, StartIndex, Index - StartIndex);
    if AStripEscape and (Result[TokenCount].Text <> '')
      and (Result[TokenCount].Text[1] = '&') then
      Delete(Result[TokenCount].Text, 1, 1);
    if ANormalize and HasUpperCase(Result[TokenCount].Text) then
      Result[TokenCount].Text := LowerCase(Result[TokenCount].Text);
    Result[TokenCount].Offset := StartIndex - 1;
    Result[TokenCount].Length := Index - StartIndex;
    Result[TokenCount].Line := StartLine;
    Result[TokenCount].Column := StartColumn;
    { Only an unconditional semicolon closes every possible uses arm.
      Keep the whole conditional for the reader to interpret. }
    if (ASelection <> tsAllTokens) and (ConditionalDepth = 0) and (AKind = ptSymbol)
      and (ASource[StartIndex] = ';') then InUses := False;
    Inc(TokenCount);
  end;

  procedure SkipLineComment;
  begin
    while (Index <= Length(ASource))
      and not (ASource[Index] in [#10, #13]) do Advance;
  end;

  procedure ApplyCommentDirective;
  var
    Token: TLWPTPascalToken;
    Info: TLWPTPascalDirective;
    Argument, Path, Contents: string;

    procedure SetNesting(const ANested: Boolean);
    begin
      { A rewrite cannot assume that a conditional directive executed.
        A later unconditional choice makes the mode definite again. }
      AMode.Uncertain := AStrictStrings and (AConditional or (ConditionalDepth > 0))
        and (AMode.Uncertain or (AMode.Nested <> ANested));
      AMode.Nested := ANested;
    end;

  begin
    Token.Kind := ptDirective;
    Token.Text := Copy(ASource, StartIndex, Index - StartIndex);
    Info := ParsePascalDirective(Token);
    Inc(ConditionalDepth, Info.ConditionalDelta);
    if ConditionalDepth < 0 then ConditionalDepth := 0;
    if Info.IsInclude and Assigned(AMode.ReadInclude) then
    begin
      Argument := PascalIncludeName(Info.Operand);
      if Argument = '' then Exit;
      try
        if not AMode.ReadInclude(ASourceName, Argument, ADepth, ConditionalDepth > 0,
          Path, Contents) then
        begin
          AMode.IncludeHasCode := True;
          Exit;
        end;
      except
        on E: ELWPTPascalAnalysisError do
          RaiseLexicalError(ASourceName, E.Message, StartLine, StartColumn);
      end;
      try
        { Only lexical state crosses the include boundary. No token from a
          different file can become a rewrite location in the caller. }
        ScanPascal(Contents, Path, AStrictStrings, False, tsCommentMode, AMode, ADepth + 1,
          AConditional or (ConditionalDepth > 0));
      except
        on E: ELWPTPascalAnalysisError do
        begin
          { Report the skipped source and the failing include once each,
            even for recursion or a long chain of nested includes. }
          if ADepth = 0 then
            RaiseLexicalError(ASourceName, E.Message, StartLine, StartColumn);
          raise;
        end;
      end;
      Exit;
    end;
    Argument := LowerCase(Info.Operand);
    if Info.Name = 'mode' then
    begin
      if (Argument = 'delphi') or (Argument = 'delphiunicode')
        or (Argument = 'tp') then
        SetNesting(False)
      else if (Argument = 'fpc') or (Argument = 'objfpc')
        or (Argument = 'macpas') or (Argument = 'iso')
        or (Argument = 'extendedpascal') then
        SetNesting(True);
      Exit;
    end;
    if Info.Name <> 'modeswitch' then Exit;
    Argument := StringReplace(Argument, #9, ' ', [rfReplaceAll]);
    while Pos('  ', Argument) > 0 do
      Argument := StringReplace(Argument, '  ', ' ', [rfReplaceAll]);
    if (Argument = 'nestedcomments') or (Argument = 'nestedcomments+')
      or (Argument = 'nestedcomments on') then
      SetNesting(True)
    else if (Argument = 'nestedcomments-')
      or (Argument = 'nestedcomments off') then
      SetNesting(False);
  end;

  procedure ScanComment(const ABraceComment: Boolean;
    const ADirective: Boolean);
  var
    Depth: Integer;
    Nested: Boolean;

  begin
    Depth := 1;
    Nested := AMode.Nested or AMode.Uncertain;
    if ABraceComment then Advance
    else
    begin
      Advance;
      Advance;
    end;
    while (Index <= Length(ASource)) and (Depth > 0) do
    begin
      if Nested and ABraceComment and (ASource[Index] = '{') then
      begin
        Inc(Depth);
        Advance
      end
      else if Nested and (not ABraceComment)
        and (ASource[Index] = '(')
        and (Index < Length(ASource))
        and (ASource[Index + 1] = '*') then
      begin
        Inc(Depth);
        Advance;
        Advance;
      end
      else if (ABraceComment and (ASource[Index] = '}'))
        or ((not ABraceComment) and (ASource[Index] = '*')
        and (Index < Length(ASource))
        and (ASource[Index + 1] = ')')) then
      begin
        Dec(Depth);
        Advance;
        if not ABraceComment then Advance;
        { The flat reading ends here. The nested reading still covers
          the next token, even if it never finds its closing delimiter. }
        if AMode.Uncertain and (Depth > 0) then
          RaiseLexicalError(ASourceName, AmbiguousCommentMode, StartLine, StartColumn);
      end
      else
        Advance;
    end;
    if Depth > 0 then
      RaiseLexicalError(ASourceName, 'unterminated comment', StartLine,
        StartColumn);
    if ADirective then
    begin
      ApplyCommentDirective;
      AddToken(ptDirective, False);
    end;
  end;

  procedure ScanString;
  begin
    Advance;
    while Index <= Length(ASource) do
    begin
      { FPC ends a quoted string at the end of its line ("String exceeds
        line"); in strict mode, reading on would take code for string
        text. }
      if AStrictStrings and (ASource[Index] in [#10, #13]) then
        Break;
      if ASource[Index] <> '''' then
      begin
        Advance;
        Continue;
      end;
      Advance;
      if (Index <= Length(ASource)) and (ASource[Index] = '''') then
      begin
        Advance;
        Continue;
      end;
      AddToken(ptString, False);
      Exit;
    end;
    RaiseLexicalError(ASourceName, 'unterminated string literal', StartLine,
      StartColumn);
  end;

  procedure ScanCharacterCode;
  var
    DigitStart: Integer;
  begin
    Advance;
    if (Index <= Length(ASource)) and (ASource[Index] = '$') then Advance;
    DigitStart := Index;
    while (Index <= Length(ASource))
      and (ASource[Index] in ['0'..'9', 'A'..'F', 'a'..'f']) do Advance;
    if Index = DigitStart then
      RaiseLexicalError(ASourceName, 'character code requires digits',
        StartLine, StartColumn);
    AddToken(ptString);
  end;

  procedure ScanNumber;
  begin
    if ASource[Index] in ['$', '%', '&'] then
    begin
      Advance;
      while (Index <= Length(ASource))
        and (ASource[Index] in ['0'..'9', 'A'..'F', 'a'..'f']) do Advance;
      AddToken(ptNumber);
      Exit;
    end;
    while (Index <= Length(ASource)) and (ASource[Index] in ['0'..'9']) do
      Advance;
    if (Index <= Length(ASource)) and (ASource[Index] = '.')
      and ((Index = Length(ASource)) or (ASource[Index + 1] <> '.')) then
    begin
      Advance;
      while (Index <= Length(ASource)) and (ASource[Index] in ['0'..'9']) do
        Advance;
    end;
    if (Index <= Length(ASource)) and (ASource[Index] in ['E', 'e']) then
    begin
      Advance;
      if (Index <= Length(ASource)) and (ASource[Index] in ['+', '-']) then
        Advance;
      while (Index <= Length(ASource)) and (ASource[Index] in ['0'..'9']) do
        Advance;
    end;
    AddToken(ptNumber);
  end;

  { The two-character symbols: `:=` `<=` `>=` `<>` `..` `**` `<<` `>>`
    `><` `(.` `.)` `+=` `-=` `*=` `/=`. Compared character by character,
    since this runs for every symbol in every file. }
  function AtPairSymbol: Boolean;
  var
    First, Second: Char;
  begin
    if Index >= Length(ASource) then Exit(False);
    First := ASource[Index];
    Second := ASource[Index + 1];
    case First of
      ':', '+', '-', '/': Result := Second = '=';
      '<': Result := Second in ['=', '>', '<'];
      '>': Result := Second in ['=', '>', '<'];
      '.': Result := Second in ['.', ')'];
      '*': Result := Second in ['*', '='];
      '(': Result := Second = '.';
    else
      Result := False;
    end;
  end;

  procedure ScanSymbol;
  begin
    if AtPairSymbol then
    begin
      Advance;
      Advance;
    end
    else
      Advance;
    AddToken(ptSymbol, False);
  end;

var
  Directive: Boolean;
  Value: string;
begin
  SetLength(Result, 0);
  TokenCapacity := 0;
  TokenCount := 0;
  ConditionalDepth := 0;
  InUses := ASelection = tsUsesFragment;
  Index := 1;
  Line := 1;
  Column := 1;
  { A byte order mark is neither code in a mode-only include nor a
    module's first token. Preserve byte offsets for subsequent edits. }
  if Copy(ASource, 1, Length(Utf8ByteOrderMark)) = Utf8ByteOrderMark then
  begin
    Inc(Index, Length(Utf8ByteOrderMark));
    Inc(Column, Length(Utf8ByteOrderMark));
  end;
  while Index <= Length(ASource) do
  begin
    if ASource[Index] in [' ', #9, #10, #13, #12] then
    begin
      Advance;
      Continue;
    end;
    StartIndex := Index;
    StartLine := Line;
    StartColumn := Column;
    if (ASource[Index] = '/') and (Index < Length(ASource))
      and (ASource[Index + 1] = '/') then
    begin
      SkipLineComment;
      Continue;
    end;
    if ASource[Index] = '{' then
    begin
      Directive := (Index < Length(ASource)) and (ASource[Index + 1] = '$');
      ScanComment(True, Directive);
      Continue;
    end;
    if (ASource[Index] = '(') and (Index < Length(ASource))
      and (ASource[Index + 1] = '*') then
    begin
      Directive := (Index + 2 <= Length(ASource))
        and (ASource[Index + 2] = '$');
      ScanComment(False, Directive);
      Continue;
    end;
    if ASelection = tsCommentMode then AMode.IncludeHasCode := True;
    if ASource[Index] = '''' then
    begin
      ScanString;
      Continue;
    end;
    if ASource[Index] = '#' then
    begin
      ScanCharacterCode;
      Continue;
    end;
    if (ASource[Index] in ['0'..'9', '$', '%'])
      or ((ASource[Index] = '&') and (Index < Length(ASource))
        and (ASource[Index + 1] in ['0'..'9'])) then
    begin
      ScanNumber;
      Continue;
    end;
    if IsIdentifierStart(ASource[Index])
      or ((ASource[Index] = '&') and (Index < Length(ASource))
        and IsIdentifierStart(ASource[Index + 1])) then
    begin
      if ASource[Index] = '&' then Advance;
      while (Index <= Length(ASource))
        and IsIdentifierPart(ASource[Index]) do Advance;
      if ASelection = tsCommentMode then Continue;
      { Avoid allocating and classifying identifiers in routine bodies. }
      if (ASelection <> tsAllTokens) and not InUses then
      begin
        if (Index - StartIndex <> 4) or not (ASource[StartIndex] in ['u', 'U'])
           or not (ASource[StartIndex + 1] in ['s', 'S'])
           or not (ASource[StartIndex + 2] in ['e', 'E'])
           or not (ASource[StartIndex + 3] in ['s', 'S']) then Continue;
        InUses := True;
      end;
      Value := LowerCase(Copy(ASource, StartIndex, Index - StartIndex));
      if Value[1] = '&' then
        AddToken(ptIdentifier, True, True)
      else if IsKeyword(Value) then
        AddToken(ptKeyword)
      else
        AddToken(ptIdentifier);
      Continue;
    end;
    ScanSymbol;
    if AStopAtSemicolon and (Result[TokenCount - 1].Text = ';') then Break;
  end;
  SetLength(Result, TokenCount);
end;

function TokenizePascal(const ASource, ASourceName: string;
  const AStrictStrings, AStopAtSemicolon: Boolean;
  const AReadInclude: TLWPTPascalIncludeReader;
  const AIncludeHasCode: PBoolean): TLWPTPascalTokenArray;
var
  Mode: TCommentMode;
begin
  Mode := Default(TCommentMode);
  Mode.Nested := True;
  Mode.ReadInclude := AReadInclude;
  Result := ScanPascal(ASource, ASourceName, AStrictStrings, AStopAtSemicolon, tsAllTokens, Mode);
  if Assigned(AIncludeHasCode) then AIncludeHasCode^ := Mode.IncludeHasCode;
end;

function TokenizeReferences(const ASource, ASourceName: string;
  const AInUses: Boolean): TLWPTPascalTokenArray;
const
  Selection: array[Boolean] of TLWPTTokenSelection = (tsReferences, tsUsesFragment);
var
  Mode: TCommentMode;
begin
  Mode := Default(TCommentMode);
  Mode.Nested := True;
  Mode.ReadInclude := nil;
  Result := ScanPascal(ASource, ASourceName, False, False, Selection[AInUses], Mode);
end;

type
  TLWPTPascalStructureParser = class
  private
    FDocument: TLWPTPascalDocument;
    function AddRegion(const AKind: TLWPTPascalRegionKind;
      const AOwnerRoutine, AStartToken, AEndToken: Integer): Integer;
    function AddRoutine(const AKind: TLWPTPascalRoutineKind;
      const AName: string; const AParentRoutine, AHeaderStart,
      AHeaderEnd: Integer): Integer;
    function CompositeOpening(const AIndex: Integer): Boolean;
    function ConditionalDirectiveDelta(const AIndex: Integer): Integer;
    function ExtendConditionalBody(const AHeaderEnd, ABodyEnd,
      ALimit: Integer): Integer;
    function FindBodyEnd(const AStartToken, ALimit: Integer): Integer;
    function FindHeaderEnd(const AStartToken, ALimit: Integer): Integer;
    function ParseRoutine(const AStartToken, ALimit,
      AParentRoutine: Integer): Integer;
    procedure ParseTopDeclarations(const AStartToken, ALimit: Integer;
      const AProgram: Boolean);
    procedure Parse;
    function RoutineDeclarationAt(const AIndex, ADeclarationStart: Integer;
      out AKind: TLWPTPascalRoutineKind): Boolean;
    function RoutineKindAt(const AIndex: Integer;
      out AKind: TLWPTPascalRoutineKind): Boolean;
    function RoutineName(const AStartToken, AHeaderEnd: Integer): string;
    function TokenIs(const AIndex: Integer; const AText: string): Boolean;
  public
    constructor Create(const ASource, ASourceName: string);
    function Build: TLWPTPascalDocument;
  end;

constructor TLWPTPascalStructureParser.Create(const ASource,
  ASourceName: string);
begin
  inherited Create;
  FDocument := Default(TLWPTPascalDocument);
  FDocument.SourceName := ASourceName;
  FDocument.Tokens := TokenizePascal(ASource, ASourceName);
end;

function TLWPTPascalStructureParser.TokenIs(const AIndex: Integer;
  const AText: string): Boolean;
begin
  Result := (AIndex >= 0) and (AIndex < Length(FDocument.Tokens))
    and (FDocument.Tokens[AIndex].Text = AText);
  if Result and (AText <> '') and IsIdentifierStart(AText[1]) then
    Result := FDocument.Tokens[AIndex].Kind = ptKeyword;
end;

function TLWPTPascalStructureParser.AddRegion(
  const AKind: TLWPTPascalRegionKind; const AOwnerRoutine, AStartToken,
  AEndToken: Integer): Integer;
begin
  if AEndToken <= AStartToken then Exit(-1);
  Result := Length(FDocument.Regions);
  SetLength(FDocument.Regions, Result + 1);
  FDocument.Regions[Result].Kind := AKind;
  FDocument.Regions[Result].OwnerRoutine := AOwnerRoutine;
  FDocument.Regions[Result].Tokens.StartToken := AStartToken;
  FDocument.Regions[Result].Tokens.EndToken := AEndToken;
end;

function TLWPTPascalStructureParser.AddRoutine(
  const AKind: TLWPTPascalRoutineKind; const AName: string;
  const AParentRoutine, AHeaderStart, AHeaderEnd: Integer): Integer;
begin
  Result := Length(FDocument.Routines);
  SetLength(FDocument.Routines, Result + 1);
  FDocument.Routines[Result] := Default(TLWPTPascalRoutine);
  FDocument.Routines[Result].Kind := AKind;
  FDocument.Routines[Result].Name := AName;
  FDocument.Routines[Result].ParentRoutine := AParentRoutine;
  FDocument.Routines[Result].Header.StartToken := AHeaderStart;
  FDocument.Routines[Result].Header.EndToken := AHeaderEnd;
  FDocument.Routines[Result].BodyRegion := -1;
end;

function TLWPTPascalStructureParser.RoutineKindAt(const AIndex: Integer;
  out AKind: TLWPTPascalRoutineKind): Boolean;
begin
  Result := True;
  if TokenIs(AIndex, 'procedure') then AKind := prProcedure
  else if TokenIs(AIndex, 'function') then AKind := prFunction
  else if TokenIs(AIndex, 'constructor') then AKind := prConstructor
  else if TokenIs(AIndex, 'destructor') then AKind := prDestructor
  else if TokenIs(AIndex, 'operator') then AKind := prOperator
  else Result := False;
end;

function TLWPTPascalStructureParser.RoutineDeclarationAt(const AIndex,
  ADeclarationStart: Integer; out AKind: TLWPTPascalRoutineKind): Boolean;
var
  TokenIndex: Integer;
begin
  Result := RoutineKindAt(AIndex, AKind);
  if not Result then Exit;
  { Procedural types reuse the routine keywords. Look only within the current
    declaration so an earlier typed constant cannot hide a later routine. }
  TokenIndex := AIndex - 1;
  while (TokenIndex >= ADeclarationStart)
    and not TokenIs(TokenIndex, ';') do
  begin
    if TokenIs(TokenIndex, '=') or TokenIs(TokenIndex, ':') then
      Exit(False);
    Dec(TokenIndex);
  end;
end;

function TLWPTPascalStructureParser.FindHeaderEnd(const AStartToken,
  ALimit: Integer): Integer;
var
  Depth, TokenIndex: Integer;
begin
  Depth := 0;
  for TokenIndex := AStartToken to ALimit - 1 do
  begin
    if TokenIs(TokenIndex, '(') or TokenIs(TokenIndex, '[') then Inc(Depth)
    else if TokenIs(TokenIndex, ')') or TokenIs(TokenIndex, ']') then
    begin
      if Depth > 0 then Dec(Depth);
    end
    else if (Depth = 0) and TokenIs(TokenIndex, ';') then
      Exit(TokenIndex + 1);
  end;
  Result := ALimit;
end;

function TLWPTPascalStructureParser.RoutineName(const AStartToken,
  AHeaderEnd: Integer): string;
var
  TokenIndex: Integer;
begin
  Result := '';
  TokenIndex := AStartToken + 1;
  while TokenIndex < AHeaderEnd do
  begin
    if TokenIs(TokenIndex, '(') or TokenIs(TokenIndex, ':')
      or TokenIs(TokenIndex, ';') then Break;
    if TokenIs(TokenIndex, '.') then Result := Result + '.'
    else if (FDocument.Tokens[TokenIndex].Kind in
      [ptIdentifier, ptKeyword, ptSymbol]) then
    begin
      if (Result <> '') and (Result[Length(Result)] <> '.') then
        Result := Result + ' ';
      Result := Result + FDocument.Tokens[TokenIndex].Text;
    end;
    Inc(TokenIndex);
  end;
end;

function TLWPTPascalStructureParser.CompositeOpening(
  const AIndex: Integer): Boolean;
begin
  if TokenIs(AIndex + 1, ';') then Exit(False);
  Result := TokenIs(AIndex, 'record') or TokenIs(AIndex, 'object')
    or TokenIs(AIndex, 'interface') or TokenIs(AIndex, 'dispinterface');
  if TokenIs(AIndex, 'class') then
    Result := not TokenIs(AIndex + 1, 'of')
      and not TokenIs(AIndex + 1, 'function')
      and not TokenIs(AIndex + 1, 'procedure')
      and not TokenIs(AIndex + 1, 'constructor')
      and not TokenIs(AIndex + 1, 'destructor')
      and not TokenIs(AIndex + 1, 'operator');
end;

function TLWPTPascalStructureParser.ConditionalDirectiveDelta(
  const AIndex: Integer): Integer;
begin
  Result := 0;
  if (AIndex >= 0) and (AIndex < Length(FDocument.Tokens)) then
    Result := PascalConditionalDirectiveDelta(FDocument.Tokens[AIndex]);
end;

function ReadDirective(const AToken: TLWPTPascalToken;
  out AFollowing: Char; out APosition: Integer): string;
var
  Directive: string;
begin
  Result := '';
  AFollowing := #0;
  if AToken.Kind <> ptDirective then Exit;
  Directive := LowerCase(AToken.Text);
  if Copy(Directive, 1, 2) = '{$' then APosition := 3
  else if Copy(Directive, 1, 3) = '(*$' then APosition := 4
  else Exit;
  while (APosition <= Length(Directive)) and (Directive[APosition] <= ' ') do
    Inc(APosition);
  while (APosition <= Length(Directive)) and (Directive[APosition] in ['a'..'z']) do
  begin
    Result := Result + Directive[APosition];
    Inc(APosition);
  end;
  if APosition <= Length(Directive) then AFollowing := Directive[APosition];
end;

function PascalDirectiveWord(const AToken: TLWPTPascalToken;
  out AFollowing: Char): string;
var
  Position: Integer;
begin
  Result := ReadDirective(AToken, AFollowing, Position);
end;

function IsInclude(const AName: string; const AFollowing: Char): Boolean;
begin
  Result := (AName = 'include') or ((AName = 'i') and not (AFollowing in ['+', '-']));
end;

function ConditionalDelta(const AName: string): Integer;
begin
  if (AName = 'if') or (AName = 'ifdef')
    or (AName = 'ifndef') or (AName = 'ifopt') then Exit(1);
  if (AName = 'endif') or (AName = 'ifend') then Exit(-1);
  Result := 0;
end;

function ParsePascalDirective(const AToken: TLWPTPascalToken): TLWPTPascalDirective;
var
  Position, Last: Integer;
begin
  Result := Default(TLWPTPascalDirective);
  Result.Name := ReadDirective(AToken, Result.Following, Position);
  if Result.Name = '' then Exit;
  Last := Length(AToken.Text) - 1;
  if AToken.Text[1] = '(' then Dec(Last);
  Result.Operand := Trim(Copy(AToken.Text, Position, Last - Position + 1));
  Result.IsInclude := IsInclude(Result.Name, Result.Following);
  Result.ConditionalDelta := ConditionalDelta(Result.Name);
end;

function PascalIncludeDirective(const AToken: TLWPTPascalToken): Boolean;
var
  Word: string;
  Following: Char;
begin
  Word := PascalDirectiveWord(AToken, Following);
  Result := IsInclude(Word, Following);
end;

function PascalConditionalDirectiveDelta(const AToken: TLWPTPascalToken):
  Integer;
var
  Following: Char;
begin
  Result := ConditionalDelta(PascalDirectiveWord(AToken, Following));
end;

function ReadPascalHeader(const ASource, ASourceName: string;
  out AWord: string): TLWPTPascalHeader;
var
  Depth: Integer;
  Token: TLWPTPascalToken;
begin
  AWord := '';
  Result := phPlain;
  Depth := 0;
  for Token in TokenizePascal(ASource, ASourceName, False, True) do
    if Token.Kind = ptDirective then
    begin
      if PascalIncludeDirective(Token) then Result := phAfterInclude;
      Inc(Depth, PascalConditionalDirectiveDelta(Token));
    end
    else
    begin
      AWord := LowerCase(Token.Text);
      { Tokenization retains inactive branches, so the first branch does not
        stand for the others. }
      if Depth <> 0 then Result := phConditional;
      Exit;
    end;
  if Result = phPlain then Result := phMissing;
end;

function TLWPTPascalStructureParser.ExtendConditionalBody(
  const AHeaderEnd, ABodyEnd, ALimit: Integer): Integer;
var
  BlockDepth, Candidate, Delta, Depth, TokenIndex: Integer;
  HasBody, HasRoutine: Boolean;
  NestedKind: TLWPTPascalRoutineKind;
begin
  Result := ABodyEnd;
  Depth := 0;
  for TokenIndex := AHeaderEnd to ABodyEnd - 1 do
    Inc(Depth, ConditionalDirectiveDelta(TokenIndex));
  if Depth <= 0 then Exit;

  TokenIndex := ABodyEnd;
  while (TokenIndex < ALimit) and (Depth > 0) do
  begin
    Inc(Depth, ConditionalDirectiveDelta(TokenIndex));
    Inc(TokenIndex);
  end;
  Result := TokenIndex;

  while Result < ALimit do
  begin
    Candidate := Result;
    while (Candidate < ALimit) and (TokenIs(Candidate, ';')
      or ((FDocument.Tokens[Candidate].Kind = ptDirective)
        and (ConditionalDirectiveDelta(Candidate) = 0))) do
      Inc(Candidate);
    if ConditionalDirectiveDelta(Candidate) <> 1 then Exit;

    BlockDepth := 0;
    HasBody := False;
    HasRoutine := False;
    TokenIndex := Candidate;
    while TokenIndex < ALimit do
    begin
      Delta := ConditionalDirectiveDelta(TokenIndex);
      if Delta <> 0 then
        Inc(BlockDepth, Delta)
      else if BlockDepth > 0 then
      begin
        if RoutineDeclarationAt(TokenIndex, Candidate, NestedKind) then
          HasRoutine := True;
        if TokenIs(TokenIndex, 'begin') or TokenIs(TokenIndex, 'asm') then
          HasBody := True;
      end;
      Inc(TokenIndex);
      if BlockDepth = 0 then Break;
    end;
    if (BlockDepth <> 0) or not HasBody or HasRoutine then Exit;
    Result := TokenIndex;
  end;
end;

function TLWPTPascalStructureParser.FindBodyEnd(const AStartToken,
  ALimit: Integer): Integer;
var
  Depth, RepeatDepth, TokenIndex: Integer;
begin
  Depth := 0;
  RepeatDepth := 0;
  for TokenIndex := AStartToken to ALimit - 1 do
  begin
    if TokenIs(TokenIndex, 'begin') or TokenIs(TokenIndex, 'case')
      or TokenIs(TokenIndex, 'try') or TokenIs(TokenIndex, 'asm') then
      Inc(Depth)
    else if TokenIs(TokenIndex, 'repeat') then
      Inc(RepeatDepth)
    else if TokenIs(TokenIndex, 'until') and (RepeatDepth > 0) then
      Dec(RepeatDepth)
    else if TokenIs(TokenIndex, 'end') then
    begin
      if Depth > 0 then Dec(Depth);
      if (Depth = 0) and (RepeatDepth = 0) then Exit(TokenIndex + 1);
    end;
  end;
  Result := ALimit;
end;

function TLWPTPascalStructureParser.ParseRoutine(const AStartToken,
  ALimit, AParentRoutine: Integer): Integer;
var
  BodyEnd, BodyStart, CompositeDepth, DeclarationStart, HeaderEnd,
    RoutineIndex, TokenIndex: Integer;
  Kind, NestedKind: TLWPTPascalRoutineKind;
begin
  Result := AStartToken + 1;
  if not RoutineKindAt(AStartToken, Kind) then Exit;
  HeaderEnd := FindHeaderEnd(AStartToken, ALimit);
  RoutineIndex := AddRoutine(Kind, RoutineName(AStartToken, HeaderEnd),
    AParentRoutine, AStartToken, HeaderEnd);
  TokenIndex := HeaderEnd;
  DeclarationStart := TokenIndex;
  CompositeDepth := 0;
  BodyStart := -1;
  while TokenIndex < ALimit do
  begin
    if (CompositeDepth = 0) and (TokenIs(TokenIndex, 'forward')
      or TokenIs(TokenIndex, 'external') or TokenIs(TokenIndex, 'abstract')) then
    begin
      while (TokenIndex < ALimit) and not TokenIs(TokenIndex, ';') do
        Inc(TokenIndex);
      if TokenIndex < ALimit then Inc(TokenIndex);
      Exit(TokenIndex);
    end;
    if CompositeOpening(TokenIndex) then Inc(CompositeDepth)
    else if TokenIs(TokenIndex, 'end') and (CompositeDepth > 0) then
      Dec(CompositeDepth)
    else if (CompositeDepth = 0) and RoutineDeclarationAt(TokenIndex,
      DeclarationStart, NestedKind) then
    begin
      AddRegion(pgRoutineDeclarations, RoutineIndex, DeclarationStart,
        TokenIndex);
      TokenIndex := ParseRoutine(TokenIndex, ALimit, RoutineIndex);
      DeclarationStart := TokenIndex;
      Continue;
    end
    else if (CompositeDepth = 0) and (TokenIs(TokenIndex, 'begin')
      or TokenIs(TokenIndex, 'asm')) then
    begin
      BodyStart := TokenIndex;
      Break;
    end;
    Inc(TokenIndex);
  end;
  if BodyStart < 0 then Exit(TokenIndex);
  AddRegion(pgRoutineDeclarations, RoutineIndex, DeclarationStart, BodyStart);
  BodyEnd := FindBodyEnd(BodyStart, ALimit);
  BodyEnd := ExtendConditionalBody(HeaderEnd, BodyEnd, ALimit);
  FDocument.Routines[RoutineIndex].BodyRegion := AddRegion(pgRoutineBody,
    RoutineIndex, BodyStart, BodyEnd);
  Result := BodyEnd;
  if TokenIs(Result, ';') then Inc(Result);
end;

procedure TLWPTPascalStructureParser.ParseTopDeclarations(
  const AStartToken, ALimit: Integer; const AProgram: Boolean);
var
  CompositeDepth, DeclarationStart, MainEnd, TokenIndex: Integer;
  Kind: TLWPTPascalRoutineKind;
begin
  CompositeDepth := 0;
  DeclarationStart := AStartToken;
  TokenIndex := AStartToken;
  while TokenIndex < ALimit do
  begin
    if CompositeOpening(TokenIndex) then Inc(CompositeDepth)
    else if TokenIs(TokenIndex, 'end') and (CompositeDepth > 0) then
      Dec(CompositeDepth)
    else if (CompositeDepth = 0) and RoutineDeclarationAt(TokenIndex,
      DeclarationStart, Kind) then
    begin
      AddRegion(pgUnitDeclarations, -1, DeclarationStart, TokenIndex);
      TokenIndex := ParseRoutine(TokenIndex, ALimit, -1);
      DeclarationStart := TokenIndex;
      Continue;
    end
    else if (CompositeDepth = 0) and TokenIs(TokenIndex, 'begin') then
    begin
      AddRegion(pgUnitDeclarations, -1, DeclarationStart, TokenIndex);
      MainEnd := FindBodyEnd(TokenIndex, ALimit);
      if AProgram then
        AddRegion(pgProgramBody, -1, TokenIndex, MainEnd)
      else
        AddRegion(pgInitialization, -1, TokenIndex, MainEnd);
      Exit;
    end;
    Inc(TokenIndex);
  end;
  AddRegion(pgUnitDeclarations, -1, DeclarationStart, ALimit);
end;

procedure TLWPTPascalStructureParser.Parse;
var
  FinalEnd, FinalizationIndex, HeaderEnd, ImplementationIndex,
    InitializationIndex, InterfaceIndex, TokenIndex: Integer;
  IsUnit: Boolean;
begin
  if Length(FDocument.Tokens) = 0 then Exit;
  IsUnit := TokenIs(0, 'unit');
  HeaderEnd := FindHeaderEnd(0, Length(FDocument.Tokens));
  if not IsUnit then
  begin
    ParseTopDeclarations(HeaderEnd, Length(FDocument.Tokens), True);
    Exit;
  end;
  InterfaceIndex := -1;
  ImplementationIndex := -1;
  InitializationIndex := -1;
  FinalizationIndex := -1;
  FinalEnd := Length(FDocument.Tokens);
  for TokenIndex := HeaderEnd to High(FDocument.Tokens) do
  begin
    if (InterfaceIndex < 0) and TokenIs(TokenIndex, 'interface') then
      InterfaceIndex := TokenIndex
    else if TokenIs(TokenIndex, 'implementation') then
    begin
      { Every token below belongs to the last implementation section, or
        regions would overlap when conditional arms repeat the sections. }
      ImplementationIndex := TokenIndex;
      InitializationIndex := -1;
      FinalizationIndex := -1;
    end
    else if TokenIs(TokenIndex, 'initialization') then
      InitializationIndex := TokenIndex
    else if TokenIs(TokenIndex, 'finalization') then
      FinalizationIndex := TokenIndex;
  end;
  for TokenIndex := High(FDocument.Tokens) downto HeaderEnd do
    if TokenIs(TokenIndex, 'end') then
    begin
      FinalEnd := TokenIndex;
      Break;
    end;
  if (InterfaceIndex >= 0) and (ImplementationIndex > InterfaceIndex) then
    AddRegion(pgUnitDeclarations, -1, InterfaceIndex + 1,
      ImplementationIndex);
  if ImplementationIndex < 0 then Exit;
  TokenIndex := FinalEnd;
  if (InitializationIndex >= 0) and (InitializationIndex < TokenIndex) then
    TokenIndex := InitializationIndex;
  if (FinalizationIndex >= 0) and (FinalizationIndex < TokenIndex) then
    TokenIndex := FinalizationIndex;
  ParseTopDeclarations(ImplementationIndex + 1, TokenIndex, False);
  { Conditional arms can put finalization first. Each section ends where the
    other starts, and the regions stay in source order. }
  if (FinalizationIndex >= 0) and (FinalizationIndex < InitializationIndex) then
  begin
    AddRegion(pgFinalization, -1, FinalizationIndex + 1, InitializationIndex);
    FinalizationIndex := -1;
  end;
  if InitializationIndex >= 0 then
  begin
    if FinalizationIndex >= 0 then
      AddRegion(pgInitialization, -1, InitializationIndex + 1,
        FinalizationIndex)
    else
      AddRegion(pgInitialization, -1, InitializationIndex + 1, FinalEnd);
  end;
  if FinalizationIndex >= 0 then
    AddRegion(pgFinalization, -1, FinalizationIndex + 1, FinalEnd);
end;

function TLWPTPascalStructureParser.Build: TLWPTPascalDocument;
begin
  Parse;
  Result := FDocument;
end;

function AnalyzePascal(const ASource, ASourceName: string):
  TLWPTPascalDocument;
var
  Parser: TLWPTPascalStructureParser;
begin
  Parser := TLWPTPascalStructureParser.Create(ASource, ASourceName);
  try
    Result := Parser.Build;
  finally
    Parser.Free;
  end;
end;

function PascalRegionIsExecutable(const AKind: TLWPTPascalRegionKind):
  Boolean;
begin
  Result := AKind in [pgRoutineBody, pgProgramBody, pgInitialization,
    pgFinalization];
end;

end.

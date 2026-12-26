{ LWPT.Analysis.Pascal — token and typed-region analysis for Object Pascal. }
unit LWPT.Analysis.Pascal;

{$I Shared.inc}
{$J-}

interface

uses
  SysUtils,

  LWPT.Core;

const
  INCLUDE_EXTENSION = '.inc';
  UNDEFINE_FPC_OPTION = '-uFPC';
  { How deep a reader follows includes for the comment mode. }
  MaxModeIncludeDepth = 32;

type
  ELWPTPascalAnalysisError = class(ELWPTError);

  TLWPTPascalTokenKind = (ptIdentifier, ptKeyword, ptNumber, ptString,
    ptSymbol, ptDirective);

  { FPC accepts a mode directive only until the module header ends: up to
    the token after `interface` in a unit, the token after the first
    semicolon of a program, or the first token without any header. A
    fragment has no header of its own. }
  TLWPTPascalHeader = (phStart, phUnit, phProgram, phLastToken, phClosed, phFragment);

  { How comments end at one point of a source: by default they nest, as
    they do in a module that FPC starts without any option. A choice only
    the compiler can make leaves the other reading possible as well. }
  TLWPTPascalCommentMode = record
    { Flat: a second opening brace does not nest. MixedEnds: either kind of
      comment also ends at the other kind's delimiter, as in ISO mode. }
    Flat, MixedEnds, Uncertain, FPCUnknown: Boolean;
    { FPC may read strings that span lines, between backticks or between
      three or more quotes. Where it does not, a backtick only occurs in
      code that it skips. }
    MultilineStrings: Boolean;
    Header: TLWPTPascalHeader;
  end;

  PLWPTPascalCommentMode = ^TLWPTPascalCommentMode;

  TLWPTPascalToken = record
    Kind: TLWPTPascalTokenKind;
    { For a directive, the mode in effect before it applies. }
    Comments: TLWPTPascalCommentMode;
    Text: string;
    Offset: Integer; { zero-based byte offset }
    Length: Integer;
    Line: Integer;   { one-based source line }
    Column: Integer; { one-based byte column }
    { A string of a kind that can span lines, even if this one does not. }
    Multiline: Boolean;
  end;
  TLWPTPascalTokenArray = array of TLWPTPascalToken;
  TLWPTPascalDirective = record
    Name, Operand: string;
    Following: Char;
    ConditionalDelta: Integer;
    { One of the names for a condition that only macpas mode knows. FPC
      ignores the directive in every other mode. }
    IsInclude, MacPasOnly: Boolean;
  end;

  { What the start of a source says about its header. Only the compiler can
    tell when the header is conditional. After an include, a word that
    declares a module is still its header; any other word may follow a header
    that the include holds. }
  TLWPTPascalStart = (psMissing, psConditional, psAfterInclude, psPlain);

  { A missing include leaves the mode alone. One that exists but cannot
    be followed may have changed it. }
  TLWPTPascalIncludeResult = (irMissing, irUnknown, irRead);
  { Supply an include whose directives set the mode for the text after it.
    The nesting depth and the conditional context bound recursive reads. }
  TLWPTPascalIncludeReader = function(const AFrom, AName: string;
    const ADepth: Integer; const AConditional: Boolean;
    out APath, AContents: string): TLWPTPascalIncludeResult of object;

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
  rewrites the source (the formatter) asks for the strict reading.
  AInitialMode is the comment mode that the compiler options set.
  AStopAtSemicolon reads only a module header, whose reader knows no
  options: a comment that ends only without nesting then ends there. }
function TokenizePascal(const ASource: string;
  const ASourceName: string = '';
  const AStrictStrings: Boolean = False;
  const AStopAtSemicolon: Boolean = False;
  const AReadInclude: TLWPTPascalIncludeReader = nil;
  const AIncludeHasCode: PBoolean = nil;
  const AInitialMode: PLWPTPascalCommentMode = nil): TLWPTPascalTokenArray;
function UnquotePascalPath(const AText: string): string;
function PascalIncludeOperand(const AOperand: string): string;
function PascalIncludeName(const AOperand: string): string;
{ True when a compiler option such as -Mdelphi or -S2 decides where
  comments end. AMode then has the new mode. -Mnestedcomments sets the
  nesting and leaves the rest of the mode as it is. }
function PascalCommentOption(const AOption: string; var AMode: TLWPTPascalCommentMode;
  const AWholeMode: PBoolean = nil): Boolean;
{ Either mode can apply from here on. AMode keeps its likelier nesting. }
procedure AllowCommentMode(var AMode: TLWPTPascalCommentMode;
  const AOther: TLWPTPascalCommentMode);
{ Any mode can apply from here on, ISO included. }
procedure AllowAnyCommentMode(var AMode: TLWPTPascalCommentMode);
{ Read the same source and report the same lexical errors, retaining
  only the tokens the reference reader can observe. A comment that ends
  in two places, depending on the mode, is an error. }
function TokenizeReferences(const ASource, ASourceName: string;
  const AInUses: Boolean; const AMode: TLWPTPascalCommentMode;
  const AReadInclude: TLWPTPascalIncludeReader = nil): TLWPTPascalTokenArray;
function AnalyzePascal(const ASource: string;
  const ASourceName: string = '';
  const AReadInclude: TLWPTPascalIncludeReader = nil;
  const AInitialMode: PLWPTPascalCommentMode = nil): TLWPTPascalDocument;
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
  out AWord: string): TLWPTPascalStart;

implementation

const
  AmbiguousCommentMode = 'a conditional mode, an unread include or a compiler option '
    + 'leaves open where this comment ends';
  InterfaceWord = 'interface';
  LongestHeaderWord = Length(InterfaceWord);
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
  TPascalScan = record
    Mode: TLWPTPascalCommentMode;
    { Refuse a comment whose end depends on the mode. Without it the
      scan takes the likelier reading. }
    RejectAmbiguous, IncludeHasCode: Boolean;
    ReadInclude: TLWPTPascalIncludeReader;
  end;
  { Only FPC itself is certainly defined. Every other symbol can come
    from an option, a configuration file or an earlier source. }
  TConditionalState = (csUnknown, csMacPas, csActive, csInactive, csDone);

procedure AllowCommentMode(var AMode: TLWPTPascalCommentMode;
  const AOther: TLWPTPascalCommentMode);
begin
  AMode.Uncertain := AMode.Uncertain or AOther.Uncertain or (AMode.Flat <> AOther.Flat)
    or (AMode.MixedEnds <> AOther.MixedEnds);
  AMode.MixedEnds := AMode.MixedEnds or AOther.MixedEnds;
  AMode.MultilineStrings := AMode.MultilineStrings or AOther.MultilineStrings;
end;

procedure AllowAnyCommentMode(var AMode: TLWPTPascalCommentMode);
begin
  AMode.Uncertain := True;
  AMode.MixedEnds := True;
  AMode.MultilineStrings := True;
end;

{ Only the FPC and ObjFPC mode sets contain m_nested_comment
  (compiler/globals.pas), and only m_iso mixes the ends of comments
  (skipcomment in compiler/scanner.pas). The Delphi and ObjFPC sets of
  FPC 3.3.1 contain m_multiline_strings, and `default` returns to the
  mode of the options. FPC ignores any other name. }
function CommentModeName(const AName: string; var AMode: TLWPTPascalCommentMode): Boolean;
var
  Flat: Boolean;
begin
  Flat := (AName = 'delphi') or (AName = 'delphiunicode') or (AName = 'tp')
    or (AName = 'macpas') or (AName = 'iso') or (AName = 'extendedpascal');
  Result := Flat or (AName = 'fpc') or (AName = 'objfpc') or (AName = 'default');
  if not Result then Exit;
  AMode.Flat := Flat;
  AMode.MixedEnds := AName = 'iso';
  AMode.MultilineStrings := (AName = 'objfpc') or (AName = 'delphi') or (AName = 'delphiunicode')
    or (AName = 'default');
end;

function FirstWord(const AText: string): string;
var
  I: Integer;
begin
  I := 1;
  while (I <= Length(AText)) and (AText[I] in ['A'..'Z', 'a'..'z', '0'..'9', '_']) do Inc(I);
  Result := LowerCase(Copy(AText, 1, I - 1));
end;

{ FPC reports a state other than these as an error. }
function CommentModeSwitch(const AArgument: string; var AMode: TLWPTPascalCommentMode): Boolean;
const
  SwitchName = 'nestedcomments';
var
  State: string;
begin
  if FirstWord(AArgument) <> SwitchName then Exit(False);
  State := Trim(StringReplace(Copy(AArgument, Length(SwitchName) + 1, MaxInt), #9, ' ',
    [rfReplaceAll]));
  AMode.Flat := (Copy(State, 1, 1) = '-') or (FirstWord(State) = 'off');
  Result := True;
end;

function IsBacktickSwitch(const AArgument: string): Boolean;
begin
  Result := (FirstWord(AArgument) = 'multilinestrings') and (Pos('-', AArgument) = 0);
end;

function PascalCommentOption(const AOption: string; var AMode: TLWPTPascalCommentMode;
  const AWholeMode: PBoolean): Boolean;
var
  Value: string;
  I: Integer;
begin
  Result := False;
  Value := LowerCase(Trim(Copy(AOption, 3, MaxInt)));
  if Copy(AOption, 1, 2) = '-M' then
  begin
    if CommentModeSwitch(Value, AMode) then Exit(True);
    if IsBacktickSwitch(Value) then AMode.MultilineStrings := True;
    Result := CommentModeName(Value, AMode);
    if Result and Assigned(AWholeMode) then AWholeMode^ := True;
    Exit;
  end;
  if Copy(AOption, 1, 2) <> '-S' then Exit;
  { Letters combine, but an interface style, an error limit or a feature
    takes the rest of the option. }
  for I := 3 to Length(AOption) do
    case AOption[I] of
      '2', 'd', 'o':
      begin
        AMode.Flat := AOption[I] <> '2';
        AMode.MixedEnds := False;
        AMode.MultilineStrings := AOption[I] <> 'o';
        Result := True;
      end;
      'I', 'e', 'f': Break;
    end;
  if Result and Assigned(AWholeMode) then AWholeMode^ := True;
end;

{ An odd run of three or more quotes before a line end opens a string
  that ends at a run of the same length (FPC's readstringconstant).
  Returns that length, or zero. }
function OpeningQuotes(const AText: string; const AStart: Integer): Integer;
begin
  Result := 0;
  while (AStart + Result <= Length(AText)) and (AText[AStart + Result] = '''') do Inc(Result);
  if (Result < 3) or not Odd(Result) or (AStart + Result > Length(AText))
    or not (AText[AStart + Result] in [#10, #13]) then Result := 0;
end;

function ScanPascal(const ASource, ASourceName: string;
  const AStrictStrings, AStopAtSemicolon: Boolean;
  const ASelection: TLWPTTokenSelection; var AScan: TPascalScan;
  const ADepth: Integer = 0; const AConditional: Boolean = False): TLWPTPascalTokenArray;
var
  Column, Index, Line, StartColumn, StartIndex, StartLine, TokenCapacity,
    TokenCount: Integer;
  InUses: Boolean;
  ConditionalDepth: Integer;
  Conditions: array of TConditionalState;
  DirectiveMode: TLWPTPascalCommentMode;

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
    const ANormalize: Boolean = True; const AStripEscape: Boolean = False;
    const AMultiline: Boolean = False);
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
    Result[TokenCount].Multiline := AMultiline;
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
    if AKind = ptDirective then Result[TokenCount].Comments := DirectiveMode;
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

  { Follow the module header with every code token, so that a directive
    FPC ignores is not mistaken for a mode change. }
  procedure HeaderToken;
  var
    Header: ^TLWPTPascalHeader;
    Value: string;
    I: Integer;
  begin
    Header := @AScan.Mode.Header;
    for I := 0 to ConditionalDepth - 1 do
      case Conditions[I] of
        csInactive, csDone: Exit;
        { FPC may not see this token, so the header can end elsewhere. }
        csUnknown, csMacPas: Header^ := phClosed;
      end;
    Value := '';
    if Index - StartIndex <= LongestHeaderWord then
      Value := LowerCase(Copy(ASource, StartIndex, Index - StartIndex));
    case Header^ of
      phStart:
        if Value = 'unit' then Header^ := phUnit
        else if (Value = 'program') or (Value = 'library') or (Value = 'package') then
          Header^ := phProgram
        else Header^ := phClosed;
      phUnit: if Value = InterfaceWord then Header^ := phLastToken;
      phProgram: if Value = ';' then Header^ := phLastToken;
      phLastToken: Header^ := phClosed;
    end;
  end;

  procedure ApplyCondition(const AInfo: TLWPTPascalDirective);
  var
    Condition: string;
    Current: ^TConditionalState;
    I: Integer;

    procedure Push(const AActive: Boolean);
    begin
      if AInfo.MacPasOnly then Conditions[ConditionalDepth] := csMacPas
      else if AScan.Mode.FPCUnknown then Conditions[ConditionalDepth] := csUnknown
      else if AActive then Conditions[ConditionalDepth] := csActive
      else Conditions[ConditionalDepth] := csInactive;
    end;

  begin
    if AInfo.MacPasOnly then
    begin
      { Outside macpas mode FPC ignores it, and the next else or endif
        belongs to another condition. No branch is certain after that. }
      AScan.Mode.FPCUnknown := True;
      for I := 0 to ConditionalDepth - 1 do
        if Conditions[I] <> csMacPas then Conditions[I] := csUnknown;
    end;
    if AInfo.ConditionalDelta > 0 then
    begin
      if ConditionalDepth = Length(Conditions) then
        SetLength(Conditions, ConditionalDepth * 2 + 8);
      if AInfo.MacPasOnly then Conditions[ConditionalDepth] := csMacPas
      else Conditions[ConditionalDepth] := csUnknown;
      Condition := LowerCase(StringReplace(AInfo.Operand, ' ', '', [rfReplaceAll]));
      if (AInfo.Name = 'ifdef') and (FirstWord(AInfo.Operand) = 'fpc') then Push(True)
      else if (AInfo.Name = 'ifndef') and (FirstWord(AInfo.Operand) = 'fpc') then Push(False)
      else if (AInfo.Name = 'if') and (Condition = 'defined(fpc)') then Push(True)
      else if (AInfo.Name = 'if') and (Condition = 'notdefined(fpc)') then Push(False);
      Inc(ConditionalDepth);
      Exit;
    end;
    if ConditionalDepth = 0 then Exit;
    Current := @Conditions[ConditionalDepth - 1];
    if AInfo.MacPasOnly and (Current^ <> csMacPas) then Exit;
    if AInfo.ConditionalDelta < 0 then Dec(ConditionalDepth)
    else if Current^ = csActive then Current^ := csDone
    else if Current^ = csInactive then
    begin
      if AInfo.Name = 'else' then Current^ := csActive else Current^ := csUnknown;
    end;
  end;

  function DirectiveInfo(const AEnd: Integer): TLWPTPascalDirective;
  var
    Token: TLWPTPascalToken;
  begin
    Token.Kind := ptDirective;
    Token.Text := Copy(ASource, StartIndex, AEnd - StartIndex);
    Result := ParsePascalDirective(Token);
  end;

  procedure ApplyCommentDirective(const AInfo: TLWPTPascalDirective);
  var
    Argument, Path, Contents: string;
    Conditional: Boolean;
    Before, Chosen: TLWPTPascalCommentMode;
    I: Integer;

    procedure SetComments(const AWholeMode: Boolean);
    begin
      { A directive behind the header has no effect in FPC. Conditional
        code can move the header, so keep both readings possible. }
      if Conditional or (AScan.Mode.Header = phClosed) then
      begin
        AllowCommentMode(AScan.Mode, Chosen);
        if AScan.Mode.Header <> phClosed then AScan.Mode.Flat := Chosen.Flat;
        Exit;
      end;
      { A switch for nesting leaves it open whether the ends mix. }
      Chosen.Uncertain := not AWholeMode and Chosen.Uncertain and Chosen.MixedEnds;
      AScan.Mode := Chosen;
    end;

    { FPC may read an include that this scan cannot. It can choose any mode
      and can end the header. }
    procedure SkippedInclude;
    begin
      AllowAnyCommentMode(AScan.Mode);
      AScan.Mode.Header := phClosed;
    end;

  begin
    if (AInfo.ConditionalDelta <> 0) or (AInfo.Name = 'else') or (AInfo.Name = 'elseif') then
    begin
      ApplyCondition(AInfo);
      Exit;
    end;
    { A later unconditional choice makes the mode definite again. }
    Conditional := False;
    for I := 0 to ConditionalDepth - 1 do
      case Conditions[I] of
        csInactive, csDone: Exit;
        csUnknown, csMacPas: Conditional := True;
      end;
    if (AInfo.Name = 'define') or (AInfo.Name = 'undef') then
    begin
      if FirstWord(AInfo.Operand) = 'fpc' then AScan.Mode.FPCUnknown := True;
      Exit;
    end;
    if AInfo.IsInclude and Assigned(AScan.ReadInclude) then
    begin
      Argument := PascalIncludeName(AInfo.Operand);
      if Argument = '' then Exit;
      try
        case AScan.ReadInclude(ASourceName, Argument, ADepth, AConditional or Conditional,
          Path, Contents) of
          irMissing:
          begin
            AScan.IncludeHasCode := True;
            Exit;
          end;
          irUnknown:
          begin
            AScan.IncludeHasCode := True;
            SkippedInclude;
            Exit;
          end;
        end;
      except
        on E: ELWPTPascalAnalysisError do
        begin
          if AScan.RejectAmbiguous then
            RaiseLexicalError(ASourceName, E.Message, StartLine, StartColumn);
          AScan.IncludeHasCode := True;
          SkippedInclude;
          Exit;
        end;
      end;
      Before := AScan.Mode;
      try
        { Only lexical state crosses the include boundary. No token from a
          different file can become a rewrite location in the caller. }
        ScanPascal(Contents, Path, AStrictStrings, False, tsCommentMode, AScan, ADepth + 1,
          AConditional or Conditional);
      except
        on E: ELWPTPascalAnalysisError do
        begin
          if not AScan.RejectAmbiguous then
          begin
            AScan.Mode := Before;
            SkippedInclude;
            Exit;
          end;
          { Report the skipped source and the failing include once each,
            even for recursion or a long chain of nested includes. }
          if ADepth = 0 then
            RaiseLexicalError(ASourceName, E.Message, StartLine, StartColumn);
          raise;
        end;
      end;
      if not Conditional then Exit;
      { FPC may never have read it. Either state can follow. }
      AllowCommentMode(AScan.Mode, Before);
      AScan.Mode.FPCUnknown := AScan.Mode.FPCUnknown or Before.FPCUnknown;
      if AScan.Mode.Header <> Before.Header then AScan.Mode.Header := phClosed;
      Exit;
    end;
    Argument := LowerCase(AInfo.Operand);
    if (AInfo.Name = 'modeswitch') and IsBacktickSwitch(Argument) then AScan.Mode.MultilineStrings := True;
    Chosen := AScan.Mode;
    if ((AInfo.Name = 'mode') and CommentModeName(FirstWord(Argument), Chosen))
      or ((AInfo.Name = 'modeswitch') and CommentModeSwitch(Argument, Chosen)) then
      SetComments(AInfo.Name = 'mode');
  end;

  procedure ScanComment(const ABraceComment: Boolean;
    const ADirective: Boolean);
  var
    Depth, Closing: Integer;
    Named, Nested, Mixed: Boolean;
    Early: TLWPTPascalDirective;

    function AtEnd(const ABrace: Boolean): Boolean;
    begin
      if ABrace then Exit(ASource[Index] = '}');
      Result := (ASource[Index] = '*') and (Index < Length(ASource))
        and (ASource[Index + 1] = ')');
    end;

    procedure ReadToEnd;
    begin
      Depth := 1;
      Nested := not AScan.Mode.Flat or (AScan.RejectAmbiguous and AScan.Mode.Uncertain);
      { FPC reads on from a directive's name with rules of its own: the
        ends never mix, and a parenthesis comment never nests. }
      if Named and not ABraceComment then Nested := False;
      Mixed := AScan.Mode.MixedEnds and not Named
        and (AScan.RejectAmbiguous or not AScan.Mode.Uncertain);
      Advance;
      if not ABraceComment then Advance;
      while (Index <= Length(ASource)) and (Depth > 0) do
      begin
        if Nested and ABraceComment and (ASource[Index] = '{') then
        begin
          Inc(Depth);
          Advance;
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
        else if Mixed and AtEnd(not ABraceComment) then
        begin
          { FPC does not mix the ends either where a condition makes it
            skip the text. }
          if AScan.RejectAmbiguous
            and (AScan.Mode.Uncertain or AConditional or (ConditionalDepth > 0)) then
            RaiseLexicalError(ASourceName, AmbiguousCommentMode, StartLine, StartColumn);
          Dec(Depth);
          Advance;
          if ABraceComment then Advance;
        end
        else if AtEnd(ABraceComment) then
        begin
          Dec(Depth);
          Advance;
          if not ABraceComment then Advance;
          { The flat reading ends here. The nested reading still covers
            the next token, even if it never finds its closing delimiter. }
          if AScan.RejectAmbiguous and AScan.Mode.Uncertain and (Depth > 0) then
            RaiseLexicalError(ASourceName, AmbiguousCommentMode, StartLine, StartColumn);
        end
        else
          Advance;
      end;
    end;

  begin
    DirectiveMode := AScan.Mode;
    Named := ADirective and (StartIndex + 3 - Ord(ABraceComment) <= Length(ASource))
      and IsIdentifierPart(ASource[StartIndex + 3 - Ord(ABraceComment)]);
    Early := Default(TLWPTPascalDirective);
    if Named and ABraceComment then
    begin
      { FPC applies a mode before it reads the rest of the comment. The
        mode's name ends before the first closing brace. }
      Closing := StartIndex;
      while (Closing <= Length(ASource)) and (ASource[Closing] <> '}') do Inc(Closing);
      Early := DirectiveInfo(Closing + 1);
      if (Early.Name = 'mode') or (Early.Name = 'modeswitch') then ApplyCommentDirective(Early)
      else Early.Name := '';
    end;
    ReadToEnd;
    if (Depth > 0) and Nested and AScan.Mode.Uncertain and not AScan.RejectAmbiguous then
    begin
      { Only the flat reading of this comment ends. The source could not
        compile any other way, so the rest is flat as well. }
      AScan.Mode.Flat := True;
      AScan.Mode.Uncertain := False;
      Index := StartIndex;
      Line := StartLine;
      Column := StartColumn;
      ReadToEnd;
    end;
    if Depth > 0 then
      RaiseLexicalError(ASourceName, 'unterminated comment', StartLine,
        StartColumn);
    if not ADirective then Exit;
    if Named and (Early.Name = '') then ApplyCommentDirective(DirectiveInfo(Index));
    AddToken(ptDirective, False);
  end;

  { FPC 3.3.1 has two kinds of strings that span lines. Older versions
    reject them in code. In text that a condition skips they read past a
    backtick, and every version reads each line between quotes on its own
    there. A directive in such a string can then take effect, and a quote or
    a comment can hide the directive after it. }
  procedure AddMultilineString;
  var
    Text: string;
  begin
    if AScan.RejectAmbiguous and (AConditional or (ConditionalDepth > 0)) then
    begin
      Text := Copy(ASource, StartIndex, Index - StartIndex);
      if (Pos('''', Text) > 0) or (Pos('{', Text) > 0) or (Pos('(*', Text) > 0)
        or (Pos('//', Text) > 0) then
        RaiseLexicalError(ASourceName, 'FPC can read this string differently where it skips it',
          StartLine, StartColumn);
    end;
    AddToken(ptString, False, False, True);
  end;

  procedure ScanQuotedLines(const AQuotes: Integer);
  var
    Count: Integer;
  begin
    for Count := 1 to AQuotes do Advance;
    Count := 0;
    while Index <= Length(ASource) do
    begin
      if ASource[Index] = '''' then Inc(Count) else Count := 0;
      Advance;
      if Count < AQuotes then Continue;
      AddMultilineString;
      Exit;
    end;
    RaiseLexicalError(ASourceName, 'unterminated string literal', StartLine, StartColumn);
  end;

  procedure ScanString;
  var
    Quote: AnsiChar;
    Quotes: Integer;
  begin
    if AScan.Mode.MultilineStrings and (ASource[Index] = '''') then
    begin
      Quotes := OpeningQuotes(ASource, Index);
      if Quotes > 0 then
      begin
        ScanQuotedLines(Quotes);
        Exit;
      end;
    end;
    Quote := ASource[Index];
    Advance;
    while Index <= Length(ASource) do
    begin
      { FPC ends a quoted string at the end of its line ("String exceeds
        line"); in strict mode, reading on would take code for string
        text. }
      if AStrictStrings and (Quote = '''') and (ASource[Index] in [#10, #13]) then
        Break;
      if ASource[Index] <> Quote then
      begin
        Advance;
        Continue;
      end;
      Advance;
      if (Index <= Length(ASource)) and (ASource[Index] = Quote) then
      begin
        Advance;
        Continue;
      end;
      if Quote = '`' then AddMultilineString else AddToken(ptString, False);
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
    if ASelection = tsCommentMode then AScan.IncludeHasCode := True;
    if (ASource[Index] = '''') or ((ASource[Index] = '`') and AScan.Mode.MultilineStrings) then
    begin
      ScanString;
      if AScan.Mode.Header < phClosed then HeaderToken;
      Continue;
    end;
    if ASource[Index] = '#' then
    begin
      ScanCharacterCode;
      if AScan.Mode.Header < phClosed then HeaderToken;
      Continue;
    end;
    if (ASource[Index] in ['0'..'9', '$', '%'])
      or ((ASource[Index] = '&') and (Index < Length(ASource))
        and (ASource[Index + 1] in ['0'..'9'])) then
    begin
      ScanNumber;
      if AScan.Mode.Header < phClosed then HeaderToken;
      Continue;
    end;
    if IsIdentifierStart(ASource[Index])
      or ((ASource[Index] = '&') and (Index < Length(ASource))
        and IsIdentifierStart(ASource[Index + 1])) then
    begin
      if ASource[Index] = '&' then Advance;
      while (Index <= Length(ASource))
        and IsIdentifierPart(ASource[Index]) do Advance;
      if AScan.Mode.Header < phClosed then HeaderToken;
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
    if AScan.Mode.Header < phClosed then HeaderToken;
    if AStopAtSemicolon and (Result[TokenCount - 1].Text = ';') then Break;
  end;
  SetLength(Result, TokenCount);
end;

function TokenizePascal(const ASource, ASourceName: string;
  const AStrictStrings, AStopAtSemicolon: Boolean;
  const AReadInclude: TLWPTPascalIncludeReader;
  const AIncludeHasCode: PBoolean;
  const AInitialMode: PLWPTPascalCommentMode): TLWPTPascalTokenArray;
var
  Scan: TPascalScan;
begin
  Scan := Default(TPascalScan);
  if Assigned(AInitialMode) then Scan.Mode := AInitialMode^;
  Scan.Mode.Uncertain := Scan.Mode.Uncertain or AStopAtSemicolon;
  { A rewrite must not guess. An analysis still reads a fragment, whose
    mode belongs to the sources that include it. }
  Scan.RejectAmbiguous := AStrictStrings;
  if SameText(ExtractFileExt(ASourceName), INCLUDE_EXTENSION) then
  begin
    Scan.Mode.Header := phFragment;
    Scan.Mode.Uncertain := Scan.Mode.Uncertain or not AStrictStrings;
  end;
  Scan.ReadInclude := AReadInclude;
  Result := ScanPascal(ASource, ASourceName, AStrictStrings, AStopAtSemicolon, tsAllTokens, Scan);
  if Assigned(AIncludeHasCode) then AIncludeHasCode^ := Scan.IncludeHasCode;
end;

function TokenizeReferences(const ASource, ASourceName: string;
  const AInUses: Boolean; const AMode: TLWPTPascalCommentMode;
  const AReadInclude: TLWPTPascalIncludeReader): TLWPTPascalTokenArray;
const
  Selection: array[Boolean] of TLWPTTokenSelection = (tsReferences, tsUsesFragment);
var
  Scan: TPascalScan;
begin
  Scan := Default(TPascalScan);
  Scan.Mode := AMode;
  Scan.RejectAmbiguous := True;
  Scan.ReadInclude := AReadInclude;
  Result := ScanPascal(ASource, ASourceName, False, False, Selection[AInUses], Scan);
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
    constructor Create(const ASource, ASourceName: string;
      const AReadInclude: TLWPTPascalIncludeReader; const AInitialMode: PLWPTPascalCommentMode);
    function Build: TLWPTPascalDocument;
  end;

constructor TLWPTPascalStructureParser.Create(const ASource,
  ASourceName: string; const AReadInclude: TLWPTPascalIncludeReader;
  const AInitialMode: PLWPTPascalCommentMode);
begin
  inherited Create;
  FDocument := Default(TLWPTPascalDocument);
  FDocument.SourceName := ASourceName;
  FDocument.Tokens := TokenizePascal(ASource, ASourceName, False, False, AReadInclude, nil,
    AInitialMode);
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
  out AFollowing: Char; out APosition: Integer; out AMacPasOnly: Boolean): string;
var
  Directive: string;
begin
  Result := '';
  AMacPasOnly := False;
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
  { The names that macpas mode adds for the same conditions. }
  AMacPasOnly := True;
  if Result = 'ifc' then Result := 'if'
  else if Result = 'elifc' then Result := 'elseif'
  else if Result = 'elsec' then Result := 'else'
  else if Result = 'endc' then Result := 'endif'
  else AMacPasOnly := False;
end;

function PascalDirectiveWord(const AToken: TLWPTPascalToken;
  out AFollowing: Char): string;
var
  Position: Integer;
  MacPasOnly: Boolean;
begin
  Result := ReadDirective(AToken, AFollowing, Position, MacPasOnly);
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
  Result.Name := ReadDirective(AToken, Result.Following, Position, Result.MacPasOnly);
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
  out AWord: string): TLWPTPascalStart;
var
  Depth: Integer;
  Token: TLWPTPascalToken;
begin
  AWord := '';
  Result := psPlain;
  Depth := 0;
  for Token in TokenizePascal(ASource, ASourceName, False, True) do
    if Token.Kind = ptDirective then
    begin
      if PascalIncludeDirective(Token) then Result := psAfterInclude;
      Inc(Depth, PascalConditionalDirectiveDelta(Token));
    end
    else
    begin
      AWord := LowerCase(Token.Text);
      { Tokenization retains inactive branches, so the first branch does not
        stand for the others. }
      if Depth <> 0 then Result := psConditional;
      Exit;
    end;
  if Result = psPlain then Result := psMissing;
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

function AnalyzePascal(const ASource, ASourceName: string;
  const AReadInclude: TLWPTPascalIncludeReader;
  const AInitialMode: PLWPTPascalCommentMode): TLWPTPascalDocument;
var
  Parser: TLWPTPascalStructureParser;
begin
  Parser := TLWPTPascalStructureParser.Create(ASource, ASourceName, AReadInclude, AInitialMode);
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

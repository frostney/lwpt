{ LWPT.Analysis.Pascal.Test — tokenizer and typed-region foundation. }
program LWPT.Analysis.Pascal.Test;

{$I Shared.inc}

uses
  SysUtils,

  LWPT.Analysis.Pascal,
  LWPT.Core,
  TestingPascalLibrary;

type
  TPascalTokenizerTests = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestNormalizationAndLocations;
    procedure TestCommentsDisappearAndDirectivesRemain;
    procedure TestBraceCommentsIgnoreOtherDelimiters;
    procedure TestParenCommentsIgnoreOtherDelimiters;
    procedure TestReservedWordsAndEscapedIdentifiers;
    procedure TestCommentNestingFollowsSourceMode;
    procedure TestModesOfOtherDialects;
    procedure TestConditionalModes;
    procedure TestModeAfterHeader;
    procedure TestDirectiveComments;
    procedure TestUnknownModes;
    procedure TestUnreadIncludes;
    function ReadInclude(const AFrom, AName: string; const ADepth: Integer;
      const AConditional: Boolean; out APath, AContents: string): TLWPTPascalIncludeResult;
    procedure TestOptions;
    procedure TestLexicalErrorsCarrySourceLocations;
    procedure TestBacktickStrings;
    procedure TestQuotedLines;
    procedure TestDefaultReadingToleratesLineBrokenStrings;
  end;

  TPascalRegionTests = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestNestedRoutinesAndUnitSectionsAreSeparate;
    procedure TestExplicitExecutableSectionsDoNotOverlapDeclarations;
    procedure TestProceduralTypesRemainDeclarations;
    procedure TestForwardCompositeKeepsLaterRoutine;
    procedure TestConditionalAlternateRoutineBodiesRemainOneRoutine;
    procedure TestConditionalRoutineDeclarationStartsNewRegion;
    procedure TestProgramBodyIsExecutable;
    procedure TestImplicitUnitInitializationIsExecutable;
    procedure TestRepeatedSectionsStayInSourceOrder;
    procedure TestAssemblerRoutineBodyIsExecutable;
    procedure TestRoutineDeclarationKindsAndNoBody;
    procedure TestEmptyAndInterfaceOnlySources;
    procedure TestSourceHeaders;
  end;

function RegionCount(const ADocument: TLWPTPascalDocument;
  const AKind: TLWPTPascalRegionKind): Integer;
var
  RegionIndex: Integer;
begin
  Result := 0;
  for RegionIndex := 0 to High(ADocument.Regions) do
    if ADocument.Regions[RegionIndex].Kind = AKind then Inc(Result);
end;

procedure TPascalTokenizerTests.TestNormalizationAndLocations;
var
  Tokens: TLWPTPascalTokenArray;
begin
  Tokens := TokenizePascal('Foo := &BEGIN + #$41;'#13#10'Bar', 'sample.pas');
  Expect<Integer>(Length(Tokens)).ToBe(7);
  Expect<string>(Tokens[0].Text).ToBe('foo');
  Expect<Integer>(Ord(Tokens[0].Kind)).ToBe(Ord(ptIdentifier));
  Expect<string>(Tokens[2].Text).ToBe('begin');
  Expect<Integer>(Ord(Tokens[2].Kind)).ToBe(Ord(ptIdentifier));
  Expect<string>(Tokens[4].Text).ToBe('#$41');
  Expect<Integer>(Ord(Tokens[4].Kind)).ToBe(Ord(ptString));
  Expect<Integer>(Tokens[6].Line).ToBe(2);
  Expect<Integer>(Tokens[6].Column).ToBe(1);
  Expect<Integer>(Tokens[6].Offset).ToBe(23);
end;

procedure TPascalTokenizerTests.TestCommentsDisappearAndDirectivesRemain;
var
  Tokens: TLWPTPascalTokenArray;
begin
  Tokens := TokenizePascal(
    '{ comment (* nested *) } Alpha // tail'#10'{$IFDEF X} Beta');
  Expect<Integer>(Length(Tokens)).ToBe(3);
  Expect<string>(Tokens[0].Text).ToBe('alpha');
  Expect<Integer>(Ord(Tokens[1].Kind)).ToBe(Ord(ptDirective));
  Expect<string>(Tokens[1].Text).ToBe('{$IFDEF X}');
  Expect<string>(Tokens[2].Text).ToBe('beta');
end;

procedure TPascalTokenizerTests.TestBraceCommentsIgnoreOtherDelimiters;
var
  Tokens: TLWPTPascalTokenArray;
begin
  Tokens := TokenizePascal('{ comment (* remains text } Alpha');
  Expect<Integer>(Length(Tokens)).ToBe(1);
  Expect<string>(Tokens[0].Text).ToBe('alpha');
  Tokens := TokenizePascal('{ comment // remains text } Gamma');
  Expect<Integer>(Length(Tokens)).ToBe(1);
  Expect<string>(Tokens[0].Text).ToBe('gamma');
end;

procedure TPascalTokenizerTests.TestParenCommentsIgnoreOtherDelimiters;
var
  Tokens: TLWPTPascalTokenArray;
begin
  Tokens := TokenizePascal('(* comment { remains text *) Beta');
  Expect<Integer>(Length(Tokens)).ToBe(1);
  Expect<string>(Tokens[0].Text).ToBe('beta');
  Tokens := TokenizePascal('(* comment // remains text *) Delta');
  Expect<Integer>(Length(Tokens)).ToBe(1);
  Expect<string>(Tokens[0].Text).ToBe('delta');
end;

procedure TPascalTokenizerTests.TestReservedWordsAndEscapedIdentifiers;
var
  Tokens: TLWPTPascalTokenArray;
begin
  Tokens := TokenizePascal('self string &self &string');
  Expect<Integer>(Length(Tokens)).ToBe(4);
  Expect<Integer>(Ord(Tokens[0].Kind)).ToBe(Ord(ptKeyword));
  Expect<Integer>(Ord(Tokens[1].Kind)).ToBe(Ord(ptKeyword));
  Expect<Integer>(Ord(Tokens[2].Kind)).ToBe(Ord(ptIdentifier));
  Expect<Integer>(Ord(Tokens[3].Kind)).ToBe(Ord(ptIdentifier));
  Expect<string>(Tokens[2].Text).ToBe('self');
  Expect<string>(Tokens[3].Text).ToBe('string');
end;

procedure TPascalTokenizerTests.TestCommentNestingFollowsSourceMode;
var
  Tokens: TLWPTPascalTokenArray;
begin
  Tokens := TokenizePascal(
    '{$mode delphi}{ pass { to open a block } Alpha');
  Expect<Integer>(Length(Tokens)).ToBe(2);
  Expect<string>(Tokens[1].Text).ToBe('alpha');

  Tokens := TokenizePascal('{$mode delphi}{$modeswitch nestedcomments+}'
    + '{ outer { nested } still comment } Beta');
  Expect<Integer>(Length(Tokens)).ToBe(3);
  Expect<string>(Tokens[2].Text).ToBe('beta');
end;

const
  { Ends after "two" only if comments do not nest. }
  FlatComment = '{ one { two }'#10;
  AmbiguousText = 'leaves open where this comment ends';

function LexicalError(const ASource: string): string;
begin
  Result := '';
  try
    TokenizePascal(ASource, 'mode.pas', True);
  except
    on E: ELWPTPascalAnalysisError do Result := E.Message;
  end;
end;

function Ambiguous(const ASource: string): Boolean;
begin
  Result := Pos(AmbiguousText, LexicalError(ASource)) > 0;
end;

procedure TPascalTokenizerTests.TestModesOfOtherDialects;
var
  Name: string;
begin
  for Name in TStringArray.Create('delphi', 'DelphiUnicode', 'tp', 'macpas', 'iso', 'extendedpascal') do
    Expect<string>(LexicalError('{$mode ' + Name + '}' + FlatComment)).ToBe('');
  for Name in TStringArray.Create('fpc', 'objfpc', 'default') do
    Expect<string>(LexicalError('{$mode ' + Name + '}' + FlatComment))
      .ToBe('mode.pas(1,' + IntToStr(Length('{$mode ' + Name + '}') + 1)
        + '): unterminated comment');
  Expect<string>(LexicalError('{$modeswitch nestedcomments off}' + FlatComment)).ToBe('');
  { FPC warns about an unknown switch and ignores it. }
  Expect<string>(LexicalError('{$mode delphi}{$modeswitch nestedcommentsx}' + FlatComment)).ToBe('');
  Expect<string>(LexicalError('{$mode delphi}{$modeswitch nestedcomments_old}' + FlatComment)).ToBe('');
  { In ISO mode either delimiter ends a comment. }
  Expect<Integer>(Length(TokenizePascal('{$mode iso}{ one *) two (* three } four'))).ToBe(3);
  Expect<Integer>(Length(TokenizePascal('{$mode delphi}{ one *) two (* three } four'))).ToBe(2);
  Expect<Boolean>(Pos(AmbiguousText, LexicalError('{$ifdef OTHER}{$mode iso}{$endif}{ one *) two }'))
    > 0).ToBe(True);
end;

{ FPC defines its own name in every compile. Any other symbol can come
  from an option, so both arms remain possible. }
procedure TPascalTokenizerTests.TestConditionalModes;
begin
  Expect<string>(LexicalError('{$ifdef FPC}{$mode delphi}{$endif}' + FlatComment)).ToBe('');
  Expect<string>(LexicalError('{$if defined(FPC)}{$mode delphi}{$endif}' + FlatComment)).ToBe('');
  Expect<string>(LexicalError('{$ifndef FPC}{$mode objfpc}{$else}{$mode delphi}{$endif}'
    + FlatComment)).ToBe('');
  Expect<Boolean>(Pos(AmbiguousText, LexicalError('{$ifdef OTHER}{$mode delphi}{$endif}'
    + FlatComment)) > 0).ToBe(True);
  Expect<Boolean>(Pos(AmbiguousText, LexicalError('{$undef FPC}{$ifdef FPC}{$mode delphi}{$endif}'
    + FlatComment)) > 0).ToBe(True);
  Expect<Boolean>(Pos(AmbiguousText, LexicalError('{$ifc defined OTHER}{$mode delphi}{$endc}'
    + FlatComment)) > 0).ToBe(True);
  Expect<string>(LexicalError('{$ifdef OTHER}{$mode objfpc}{$endif}{$mode delphi}'
    + FlatComment)).ToBe('');
  { Outside macpas mode FPC ignores these names, whatever they test. }
  Expect<Boolean>(Ambiguous('{$ifc not defined(FPC)}{$mode delphi}{$endc}' + FlatComment)).ToBe(True);
  Expect<Boolean>(Ambiguous('{$ifdef FPC}{$ifc defined(FPC)}{$else}{$endc}{$mode delphi}{$endif}'
    + FlatComment)).ToBe(True);
  Expect<string>(LexicalError('{$ifc defined(FPC)}{$mode objfpc}{$endc}{$mode delphi}'
    + FlatComment)).ToBe('');
end;

{ FPC applies a mode and then reads the rest of its comment. A parenthesis
  comment that holds a directive never nests, and no directive mixes the
  ends as other comments do in ISO mode. }
procedure TPascalTokenizerTests.TestDirectiveComments;

  procedure Check(const ASource, ALast: string; const ACount: Integer);
  var
    Tokens: TLWPTPascalTokenArray;
  begin
    Tokens := TokenizePascal(ASource, 'mode.pas', True);
    Expect<Integer>(Length(Tokens)).ToBe(ACount);
    Expect<string>(Tokens[High(Tokens)].Text).ToBe(ALast);
  end;

begin
  Check('{$mode delphi { see Shared.inc }Alpha // }', 'alpha', 2);
  Check('{$mode delphi}{$mode objfpc { nested } still }Alpha', 'alpha', 3);
  Check('{$modeswitch nestedcomments- { flat }Alpha // }', 'alpha', 2);
  Check('(*$WARNINGS OFF (* old *) Alpha // *)', 'alpha', 2);
  Check('{$mode iso}{$WARNINGS OFF *) still }Alpha', 'alpha', 3);
  { Without a name right after it, the dollar sign is ordinary text. }
  Check('{$mode iso}{$ mode delphi *)Alpha // }', 'alpha', 3);
  { FPC skips inactive text without applying the mode. }
  Check('{$ifndef FPC}{$mode delphi { nested } still }{$endif}Alpha', 'alpha', 4);
end;

{ Whatever sets the mode out of sight can also select ISO. }
procedure TPascalTokenizerTests.TestUnknownModes;
var
  Mode: TLWPTPascalCommentMode;

  function OptionsAmbiguous(const ASource: string): Boolean;
  begin
    try
      TokenizePascal(ASource, 'mode.pas', True, False, nil, nil, @Mode);
      Result := False;
    except
      on E: ELWPTPascalAnalysisError do Result := Pos(AmbiguousText, E.Message) > 0;
    end;
  end;

begin
  Mode := Default(TLWPTPascalCommentMode);
  AllowAnyCommentMode(Mode);
  Expect<Boolean>(OptionsAmbiguous('{ one { two } three }')).ToBe(True);
  Expect<Boolean>(OptionsAmbiguous('{ one *) two }')).ToBe(True);
  Expect<Boolean>(OptionsAmbiguous('{$modeswitch nestedcomments}{ one *) two }')).ToBe(True);
  Expect<Boolean>(OptionsAmbiguous('{$mode delphi}{ one *) { two }')).ToBe(False);
  Expect<Boolean>(Ambiguous('{$mode iso}{$ifdef OTHER}{ one *) two }{$endif}')).ToBe(True);
end;

function TPascalTokenizerTests.ReadInclude(const AFrom, AName: string;
  const ADepth: Integer; const AConditional: Boolean;
  out APath, AContents: string): TLWPTPascalIncludeResult;
begin
  APath := AName;
  AContents := '';
  if AName = 'Broken.inc' then raise ELWPTPascalAnalysisError.Create('include is unreadable');
  { The scan of this one fails. }
  AContents := '{ never closed';
  if AName = 'Unclosed.inc' then Result := irRead else Result := irUnknown;
end;

{ An include out of sight can hold the header, so FPC might ignore a mode
  behind it. }
procedure TPascalTokenizerTests.TestUnreadIncludes;
var
  Mode: TLWPTPascalCommentMode;
  Name, Problem: string;
begin
  Mode := Default(TLWPTPascalCommentMode);
  for Name in TStringArray.Create('Unknown.inc', 'Broken.inc', 'Unclosed.inc') do
  begin
    Problem := '';
    try
      TokenizePascal('{$I ' + Name + '} {$mode objfpc} { one { two } three', 'unit.pas',
        False, False, ReadInclude, nil, @Mode);
    except
      on E: ELWPTPascalAnalysisError do Problem := E.Message;
    end;
    { Only the flat reading ends the comment. }
    Expect<string>(Problem).ToBe('');
  end;
end;

{ FPC reads a mode up to the token after "interface", then ignores it. }
procedure TPascalTokenizerTests.TestModeAfterHeader;
var
  Problem: string;
begin
  Expect<string>(LexicalError('unit A; {$mode delphi} interface'#10 + FlatComment)).ToBe('');
  Expect<string>(LexicalError('unit A; interface {$mode delphi} '#10 + FlatComment)).ToBe('');
  Expect<string>(LexicalError('program A; {$mode delphi} begin'#10 + FlatComment)).ToBe('');
  Expect<Boolean>(Pos(AmbiguousText, LexicalError('unit A; interface uses B; {$mode delphi}'#10
    + FlatComment)) > 0).ToBe(True);
  { The header can end elsewhere when a condition hides one of its words. }
  Expect<Boolean>(Ambiguous('{$ifdef OTHER}unit A;{$else}program A;{$endif} uses B; {$mode delphi}'#10
    + FlatComment)).ToBe(True);
  Expect<string>(LexicalError('{$ifndef FPC}program A;{$endif} unit A; {$mode delphi} interface'#10
    + FlatComment)).ToBe('');
  { Reports finish on the likelier reading. }
  Expect<Integer>(Length(TokenizePascal('{$ifdef OTHER}{$mode objfpc}{$endif}'#10
    + FlatComment + 'Alpha', 'shared.inc'))).ToBe(4);
  Problem := '';
  try
    TokenizePascal('{$ifdef OTHER}{$mode objfpc}{$endif}'#10'{ one { two', 'shared.inc');
  except
    on E: ELWPTPascalAnalysisError do Problem := E.Message;
  end;
  Expect<string>(Problem).ToBe('shared.inc(2,1): unterminated comment');
  { A reader of the header alone knows no options. }
  Expect<Integer>(Length(TokenizePascal('{ one { two } unit Alpha;', 'alpha.pas', False, True))).ToBe(3);
end;

procedure TPascalTokenizerTests.TestOptions;
var
  Mode: TLWPTPascalCommentMode;
  WholeMode: Boolean;

  procedure Check(const AOption: string; const AFlat: Boolean);
  begin
    Mode.Flat := not AFlat;
    Expect<Boolean>(PascalCommentOption(AOption, Mode)).ToBe(True);
    Expect<Boolean>(Mode.Flat).ToBe(AFlat);
  end;

begin
  Mode := Default(TLWPTPascalCommentMode);
  Check('-Mdelphi', True);
  Check('-MObjFPC', False);
  Check('-Mnestedcomments', False);
  Check('-Mnestedcomments-', True);
  Check('-Shd', True);
  Check('-S2', False);
  Check('-Miso', True);
  Expect<Boolean>(Mode.MixedEnds).ToBe(True);
  WholeMode := False;
  Expect<Boolean>(PascalCommentOption('-Mnestedcomments', Mode, @WholeMode)).ToBe(True);
  Expect<Boolean>(WholeMode).ToBe(False);
  Expect<Boolean>(Mode.MixedEnds).ToBe(True);
  PascalCommentOption('-Mdelphi', Mode, @WholeMode);
  Expect<Boolean>(WholeMode).ToBe(True);
  Expect<Boolean>(PascalCommentOption('-Sew2d', Mode)).ToBe(False);
  Expect<Boolean>(PascalCommentOption('-SIcorba', Mode)).ToBe(False);
  Expect<Boolean>(PascalCommentOption('-Madvancedrecords', Mode)).ToBe(False);
end;

procedure TPascalTokenizerTests.TestBacktickStrings;
const
  Switch = '{$modeswitch multilinestrings}';
var
  Mode: TLWPTPascalCommentMode;
  Tokens: TLWPTPascalTokenArray;
  Problem, Name: string;
begin
  { FPC 3.3.1 sets the switch in these modes. }
  for Name in TStringArray.Create('objfpc', 'Delphi', 'delphiunicode') do
  begin
    Tokens := TokenizePascal('{$mode ' + Name + '}`{ ''`', 'text.pas', True);
    Expect<Integer>(Length(Tokens)).ToBe(2);
    Mode := Default(TLWPTPascalCommentMode);
    PascalCommentOption('-M' + Name, Mode);
    Expect<Boolean>(Mode.MultilineStrings).ToBe(True);
    PascalCommentOption('-So', Mode);
    Expect<Boolean>(Mode.MultilineStrings).ToBe(False);
    PascalCommentOption('-S2', Mode);
    Expect<Boolean>(Mode.MultilineStrings).ToBe(True);
    PascalCommentOption('-Mtp', Mode);
    Expect<Boolean>(Mode.MultilineStrings).ToBe(False);
  end;
  { FPC 3.2 reads the text of such a string as code where it skips it. }
  for Name in TStringArray.Create('{$else}', 'it''s', '{', '(*', '//') do
  begin
    Problem := '';
    try
      TokenizePascal('{$mode objfpc}{$if X}`' + Name + '`{$endif}', 'text.pas', True);
    except
      on E: ELWPTPascalAnalysisError do Problem := E.Message;
    end;
    Expect<string>(Problem).ToBe('text.pas(1,22): FPC can read this string differently where it skips it');
  end;
  Expect<Integer>(Length(TokenizePascal('{$mode objfpc}{$if X}`one`{$endif}', 'text.pas', True))).ToBe(4);
  Tokens := TokenizePascal('{$mode objfpc}{$if X}`{$else}`{$endif}', 'text.pas');
  Expect<Integer>(Length(Tokens)).ToBe(4);
  Tokens := TokenizePascal(Switch + 'X := `one '' {'#10'``two`` (*'#10'{$I no.inc}`; ''`''', 'text.pas', True);
  Expect<Integer>(Length(Tokens)).ToBe(6);
  Expect<Integer>(Ord(Tokens[3].Kind)).ToBe(Ord(ptString));
  Expect<string>(Tokens[4].Text).ToBe(';');
  Expect<Integer>(Tokens[4].Line).ToBe(3);
  Expect<string>(Tokens[5].Text).ToBe('''`''');
  { FPC skips such a branch without the switch, also in 3.2. }
  Tokens := TokenizePascal('{$IFDEF NEVER} Don`t {$ENDIF} begin', 'text.pas', True);
  Expect<Integer>(Length(Tokens)).ToBe(6);
  Expect<string>(Tokens[4].Text).ToBe('{$ENDIF}');
  Mode := Default(TLWPTPascalCommentMode);
  Expect<Boolean>(PascalCommentOption('-MMultiLineStrings', Mode)).ToBe(False);
  Expect<Boolean>(Mode.MultilineStrings).ToBe(True);
  Tokens := TokenizePascal('`{ ''`', 'text.pas', True, False, nil, nil, @Mode);
  Expect<Integer>(Length(Tokens)).ToBe(1);
  Problem := '';
  try
    TokenizePascal(Switch + 'X :='#10'  `one'#10'two', 'text.pas');
  except
    on E: ELWPTPascalAnalysisError do Problem := E.Message;
  end;
  Expect<string>(Problem).ToBe('text.pas(2,3): unterminated string literal');
end;

procedure TPascalTokenizerTests.TestQuotedLines;
const
  Lines = ''''''''#10'  it''s {'#10'  ''''two'''' {$I no.inc}'#10'  ''''''';
var
  Tokens: TLWPTPascalTokenArray;
  Strict: Boolean;

  procedure ExpectProblem(const ASource, AProblem: string);
  var
    Problem: string;
  begin
    Problem := '';
    try
      TokenizePascal(ASource, 'text.pas', True);
    except
      on E: ELWPTPascalAnalysisError do Problem := E.Message;
    end;
    Expect<string>(Problem).ToBe(AProblem);
  end;

begin
  for Strict in Boolean do
  begin
    Tokens := TokenizePascal('{$mode delphi}X := ' + Lines + '; Y', 'text.pas', Strict);
    Expect<Integer>(Length(Tokens)).ToBe(6);
    Expect<string>(Tokens[3].Text).ToBe(Lines);
    Expect<Boolean>(Tokens[3].Multiline).ToBe(True);
    Expect<Integer>(Tokens[4].Line).ToBe(4);
    { A longer run holds a shorter one. An even run is an ordinary string. }
    Tokens := TokenizePascal('{$mode delphi}''''''''''' + #10 + Lines + #10'''''''''''; ''''''''', 'text.pas', Strict);
    Expect<Integer>(Length(Tokens)).ToBe(4);
    Expect<string>(Tokens[3].Text).ToBe('''''''''');
    Expect<Boolean>(Tokens[3].Multiline).ToBe(False);
  end;
  ExpectProblem('{$mode delphi}'#10' '''''''#10'one'#10'''''', 'text.pas(2,2): unterminated string literal');
  ExpectProblem('{$mode tp}'#10' ' + Lines, 'text.pas(2,2): unterminated string literal');
  { The closing quotes hide the rest of their line from FPC there. }
  ExpectProblem('{$mode delphi}{$if X}'''''''#10'one'#10'''''''; {$endif}',
    'text.pas(1,22): FPC can read this string differently where it skips it');
end;

procedure TPascalTokenizerTests.TestLexicalErrorsCarrySourceLocations;
var
  MessageText: string;
begin
  MessageText := '';
  try
    TokenizePascal('ok'#10'(* never closes', 'broken.pas');
  except
    on Error: ELWPTPascalAnalysisError do MessageText := Error.Message;
  end;
  Expect<Boolean>(Pos('broken.pas(2,1)', MessageText) > 0).ToBe(True);
  Expect<Boolean>(Pos('unterminated comment', MessageText) > 0).ToBe(True);

  { Strict reading, as the formatter asks for it: FPC ends a string at its
    line ("String exceeds line"), so a quote on a later line does not
    close it. }
  MessageText := '';
  try
    TokenizePascal('x := ''open'#10'still'';', 'broken.pas', True);
  except
    on Error: ELWPTPascalAnalysisError do MessageText := Error.Message;
  end;
  Expect<Boolean>(Pos('broken.pas(1,6)', MessageText) > 0).ToBe(True);
  Expect<Boolean>(Pos('unterminated string literal', MessageText) > 0).ToBe(True);
end;

procedure TPascalTokenizerTests.TestDefaultReadingToleratesLineBrokenStrings;
var
  Tokens: TLWPTPascalTokenArray;
begin
  { The analyses read inactive conditional branches too, where FPC
    tolerates such text: the default reading runs the string on to its
    closing quote, as `lwpt health` and `lwpt duplication` always have. }
  Tokens := TokenizePascal('{$ifdef NEVER} x := ''open'#10'still''; {$endif} y',
    'inactive.pas');
  Expect<Integer>(Length(Tokens)).ToBe(7);
  Expect<Boolean>(Tokens[3].Kind = ptString).ToBe(True);
  Expect<string>(Tokens[5].Text).ToBe('{$endif}');
end;

procedure TPascalTokenizerTests.SetupTests;
begin
  Test('normalizes tokens and records byte locations',
    TestNormalizationAndLocations);
  Test('drops comments but retains compiler directives',
    TestCommentsDisappearAndDirectivesRemain);
  Test('brace comments ignore other comment delimiters',
    TestBraceCommentsIgnoreOtherDelimiters);
  Test('parenthesis-star comments ignore other comment delimiters',
    TestParenCommentsIgnoreOtherDelimiters);
  Test('classifies reserved words and escaped identifiers',
    TestReservedWordsAndEscapedIdentifiers);
  Test('follows source mode when nesting active-style comments',
    TestCommentNestingFollowsSourceMode);
  Test('nests comments only in the modes where FPC does', TestModesOfOtherDialects);
  Test('decides a condition only when FPC itself settles it', TestConditionalModes);
  Test('follows the module header that ends mode directives', TestModeAfterHeader);
  Test('reads the rest of a directive comment as FPC does', TestDirectiveComments);
  Test('an unknown mode can be any mode', TestUnknownModes);
  Test('an include that cannot be read leaves the mode open', TestUnreadIncludes);
  Test('reads the comment mode of compiler options', TestOptions);
  Test('reports lexical errors with source locations',
    TestLexicalErrorsCarrySourceLocations);
  Test('a string between backticks can span lines', TestBacktickStrings);
  Test('a string between three quotes can span lines', TestQuotedLines);
  Test('default reading tolerates line-broken strings in inactive code',
    TestDefaultReadingToleratesLineBrokenStrings);
end;

procedure TPascalRegionTests.TestNestedRoutinesAndUnitSectionsAreSeparate;
const
  SOURCE =
    'unit Demo;'#10'interface'#10'procedure PublicOnly;'#10
    + 'implementation'#10'procedure Outer;'#10'var X: Integer;'#10
    + 'type TCallback = procedure(Value: Integer);'#10
    + '  procedure Inner;'#10'  begin X := 1; end;'#10
    + 'begin Inner; end;'#10'initialization'#10'Outer;'#10
    + 'finalization'#10'Outer;'#10'end.';
var
  Document: TLWPTPascalDocument;
  InnerBody, OuterBody: TLWPTPascalRegion;
begin
  Document := AnalyzePascal(SOURCE, 'demo.pas');
  Expect<Integer>(Length(Document.Routines)).ToBe(2);
  Expect<string>(Document.Routines[0].Name).ToBe('outer');
  Expect<Integer>(Document.Routines[0].ParentRoutine).ToBe(-1);
  Expect<string>(Document.Routines[1].Name).ToBe('inner');
  Expect<Integer>(Document.Routines[1].ParentRoutine).ToBe(0);
  Expect<Integer>(RegionCount(Document, pgRoutineBody)).ToBe(2);
  Expect<Integer>(RegionCount(Document, pgRoutineDeclarations)).ToBe(1);
  Expect<Integer>(RegionCount(Document, pgInitialization)).ToBe(1);
  Expect<Integer>(RegionCount(Document, pgFinalization)).ToBe(1);
  OuterBody := Document.Regions[Document.Routines[0].BodyRegion];
  InnerBody := Document.Regions[Document.Routines[1].BodyRegion];
  Expect<Boolean>(InnerBody.Tokens.EndToken <= OuterBody.Tokens.StartToken)
    .ToBe(True);
  Expect<Boolean>(PascalRegionIsExecutable(pgRoutineDeclarations)).ToBe(False);
  Expect<Boolean>(PascalRegionIsExecutable(pgRoutineBody)).ToBe(True);
end;

procedure TPascalRegionTests.TestProceduralTypesRemainDeclarations;
const
  SOURCE =
    'unit Backend;'#10'interface'#10'implementation'#10'type'#10
    + '  TReadCallback = function(Buffer: Pointer): Integer; cdecl;'#10
    + '  TWriteCallback = procedure(Buffer: Pointer); cdecl;'#10
    + '  ICallback = interface'#10'    procedure Invoke;'#10'  end;'#10
    + 'procedure Run;'#10'type TLocalCallback = procedure(Value: Integer);'#10
    + 'begin end;'#10'end.';
var
  Document: TLWPTPascalDocument;
begin
  Document := AnalyzePascal(SOURCE, 'backend.pas');
  Expect<Integer>(Length(Document.Routines)).ToBe(1);
  Expect<string>(Document.Routines[0].Name).ToBe('run');
  Expect<Integer>(Document.Routines[0].ParentRoutine).ToBe(-1);
  Expect<Boolean>(Document.Routines[0].BodyRegion >= 0).ToBe(True);
end;

procedure TPascalRegionTests.TestForwardCompositeKeepsLaterRoutine;
const
  SOURCE =
    'unit ForwardComposite;'#10'interface'#10'implementation'#10'type'#10
    + '  TThing = class;'#10'procedure Later;'#10'begin'#10'end;'#10'end.';
var
  Document: TLWPTPascalDocument;
begin
  Document := AnalyzePascal(SOURCE, 'forward-composite.pas');
  Expect<Integer>(Length(Document.Routines)).ToBe(1);
  Expect<string>(Document.Routines[0].Name).ToBe('later');
  Expect<Boolean>(Document.Routines[0].BodyRegion >= 0).ToBe(True);
  Expect<Integer>(RegionCount(Document, pgRoutineBody)).ToBe(1);
end;

procedure TPascalRegionTests.
  TestConditionalAlternateRoutineBodiesRemainOneRoutine;
const
  SOURCE =
    'unit ConditionalBodies;'#10'interface'#10'implementation'#10
    + 'function OwnerGuardHeld: Boolean;'#10
    + '{$IFDEF UNIX}'#10'var UnixValue: Boolean;'#10
    + 'begin Result := UnixValue; end;'#10'{$ENDIF}'#10
    + '{$IFDEF MSWINDOWS}'#10'var WindowsValue: Boolean;'#10
    + 'begin Result := WindowsValue; end;'#10'{$ENDIF}'#10
    + 'function Next: Boolean;'#10'begin Result := True; end;'#10'end.';
var
  Document: TLWPTPascalDocument;
  FirstBody: TLWPTPascalRegion;
begin
  Document := AnalyzePascal(SOURCE, 'conditional-bodies.pas');
  Expect<Integer>(Length(Document.Routines)).ToBe(2);
  Expect<string>(Document.Routines[0].Name).ToBe('ownerguardheld');
  Expect<string>(Document.Routines[1].Name).ToBe('next');
  Expect<Integer>(RegionCount(Document, pgRoutineBody)).ToBe(2);
  Expect<Integer>(RegionCount(Document, pgInitialization)).ToBe(0);
  FirstBody := Document.Regions[Document.Routines[0].BodyRegion];
  Expect<Integer>(FirstBody.Tokens.EndToken).ToBe(
    Document.Routines[1].Header.StartToken);
end;

procedure TPascalRegionTests.TestConditionalRoutineDeclarationStartsNewRegion;
const
  SOURCE =
    'unit ConditionalRoutine;'#10'interface'#10'implementation'#10
    + 'procedure Outer;'#10'begin end;'#10
    + '{$IFDEF X}'#10'procedure Helper;'#10'begin end;'#10'{$ENDIF}'#10
    + 'end.';
var
  Document: TLWPTPascalDocument;
  OuterBody: TLWPTPascalRegion;
begin
  Document := AnalyzePascal(SOURCE, 'conditional-routine.pas');
  Expect<Integer>(Length(Document.Routines)).ToBe(2);
  Expect<string>(Document.Routines[0].Name).ToBe('outer');
  Expect<string>(Document.Routines[1].Name).ToBe('helper');
  Expect<Integer>(RegionCount(Document, pgRoutineBody)).ToBe(2);
  OuterBody := Document.Regions[Document.Routines[0].BodyRegion];
  Expect<Boolean>(OuterBody.Tokens.EndToken <=
    Document.Routines[1].Header.StartToken).ToBe(True);
end;

procedure TPascalRegionTests.
  TestExplicitExecutableSectionsDoNotOverlapDeclarations;
const
  SOURCE =
    'unit Sections;'#10'interface'#10'const PublicValue = 1;'#10
    + 'implementation'#10'var Initialized: Boolean;'#10
    + 'initialization'#10'Initialized := True;'#10
    + 'finalization'#10'Initialized := False;'#10'end.';
var
  DeclarationRegion, FinalizationRegion, InitializationRegion:
    TLWPTPascalRegion;
  DeclarationCount, DeclarationIndex, FinalizationIndex,
    InitializationIndex: Integer;
  Document: TLWPTPascalDocument;
begin
  Document := AnalyzePascal(SOURCE, 'sections.pas');
  InitializationIndex := -1;
  FinalizationIndex := -1;
  for DeclarationIndex := 0 to High(Document.Regions) do
    case Document.Regions[DeclarationIndex].Kind of
      pgInitialization: InitializationIndex := DeclarationIndex;
      pgFinalization: FinalizationIndex := DeclarationIndex;
    end;
  Expect<Boolean>((InitializationIndex >= 0) and
    (FinalizationIndex >= 0)).ToBe(True);
  if (InitializationIndex < 0) or (FinalizationIndex < 0) then Exit;
  InitializationRegion := Document.Regions[InitializationIndex];
  FinalizationRegion := Document.Regions[FinalizationIndex];
  Expect<string>(Document.Tokens[
    InitializationRegion.Tokens.StartToken - 1].Text).ToBe('initialization');
  Expect<string>(Document.Tokens[
    FinalizationRegion.Tokens.StartToken - 1].Text).ToBe('finalization');
  Expect<Boolean>(InitializationRegion.Tokens.EndToken <=
    FinalizationRegion.Tokens.StartToken).ToBe(True);
  DeclarationCount := 0;
  for DeclarationIndex := 0 to High(Document.Regions) do
    if Document.Regions[DeclarationIndex].Kind = pgUnitDeclarations then
    begin
      Inc(DeclarationCount);
      DeclarationRegion := Document.Regions[DeclarationIndex];
      Expect<Boolean>(DeclarationRegion.Tokens.EndToken <=
        InitializationRegion.Tokens.StartToken - 1).ToBe(True);
      Expect<Boolean>((DeclarationRegion.Tokens.EndToken <=
        InitializationRegion.Tokens.StartToken) or
        (DeclarationRegion.Tokens.StartToken >=
          InitializationRegion.Tokens.EndToken)).ToBe(True);
      Expect<Boolean>((DeclarationRegion.Tokens.EndToken <=
        FinalizationRegion.Tokens.StartToken) or
        (DeclarationRegion.Tokens.StartToken >=
          FinalizationRegion.Tokens.EndToken)).ToBe(True);
    end;
  Expect<Boolean>(DeclarationCount > 0).ToBe(True);
  Expect<Boolean>(PascalRegionIsExecutable(pgUnitDeclarations)).ToBe(False);
  Expect<Boolean>(PascalRegionIsExecutable(pgInitialization)).ToBe(True);
  Expect<Boolean>(PascalRegionIsExecutable(pgFinalization)).ToBe(True);
end;

procedure TPascalRegionTests.TestProgramBodyIsExecutable;
var
  Document: TLWPTPascalDocument;
begin
  Document := AnalyzePascal(
    'program Demo; var X: Integer; begin X := 1; end.', 'demo.lpr');
  Expect<Integer>(RegionCount(Document, pgUnitDeclarations)).ToBe(1);
  Expect<Integer>(RegionCount(Document, pgProgramBody)).ToBe(1);
  Expect<Boolean>(PascalRegionIsExecutable(pgProgramBody)).ToBe(True);
end;

procedure TPascalRegionTests.TestRepeatedSectionsStayInSourceOrder;
const
  SOURCES: array[0..1] of string = (
    'unit A; interface implementation {$IFDEF X} initialization One; '
      + 'finalization Two; {$ELSE} initialization Three; {$ENDIF} end.',
    'unit B; interface {$IFDEF X} implementation initialization One; '
      + 'finalization Two; {$ELSE} implementation {$ENDIF} '
      + 'procedure P; begin end; finalization Three; end.');
var
  Document: TLWPTPascalDocument;
  RegionIndex: Integer;
  Source: string;
begin
  for Source in SOURCES do
  begin
    Document := AnalyzePascal(Source, 'repeated.pas');
    Expect<Integer>(RegionCount(Document, pgFinalization)).ToBe(1);
    for RegionIndex := 1 to High(Document.Regions) do
      Expect<Boolean>(Document.Regions[RegionIndex].Tokens.StartToken
        >= Document.Regions[RegionIndex - 1].Tokens.EndToken).ToBe(True);
  end;
end;

procedure TPascalRegionTests.TestImplicitUnitInitializationIsExecutable;
var
  Document: TLWPTPascalDocument;
begin
  Document := AnalyzePascal(
    'unit Demo; interface implementation begin WriteLn; end.', 'demo.pas');
  Expect<Integer>(RegionCount(Document, pgInitialization)).ToBe(1);
  Expect<Boolean>(PascalRegionIsExecutable(pgInitialization)).ToBe(True);
end;

procedure TPascalRegionTests.TestAssemblerRoutineBodyIsExecutable;
var
  Document: TLWPTPascalDocument;
begin
  Document := AnalyzePascal(
    'program Demo; procedure MachineCode; assembler; asm nop end; '
    + 'begin MachineCode; end.', 'demo.lpr');
  Expect<Integer>(Length(Document.Routines)).ToBe(1);
  Expect<Boolean>(Document.Routines[0].BodyRegion >= 0).ToBe(True);
  Expect<Integer>(Ord(Document.Regions[
    Document.Routines[0].BodyRegion].Kind)).ToBe(Ord(pgRoutineBody));
  Expect<Integer>(RegionCount(Document, pgProgramBody)).ToBe(1);
end;

procedure TPascalRegionTests.TestRoutineDeclarationKindsAndNoBody;
const
  SOURCE =
    'unit Kinds;'#10'interface'#10'implementation'#10
    + 'procedure Deferred; forward;'#10
    + 'procedure Imported; external;'#10
    + 'constructor TObject.Create; begin end;'#10
    + 'destructor TObject.Destroy; begin end;'#10
    + 'operator +(Left, Right: Integer): Integer; begin Result := Left; end;'#10
    + 'end.';
var
  Document: TLWPTPascalDocument;
begin
  Document := AnalyzePascal(SOURCE, 'kinds.pas');
  Expect<Integer>(Length(Document.Routines)).ToBe(5);
  Expect<Integer>(Document.Routines[0].BodyRegion).ToBe(-1);
  Expect<Integer>(Document.Routines[1].BodyRegion).ToBe(-1);
  Expect<Integer>(Ord(Document.Routines[2].Kind)).ToBe(Ord(prConstructor));
  Expect<Integer>(Ord(Document.Routines[3].Kind)).ToBe(Ord(prDestructor));
  Expect<Integer>(Ord(Document.Routines[4].Kind)).ToBe(Ord(prOperator));
end;

procedure TPascalRegionTests.TestEmptyAndInterfaceOnlySources;
var
  Document: TLWPTPascalDocument;
begin
  Document := AnalyzePascal('', 'empty.pas');
  Expect<Integer>(Length(Document.Tokens)).ToBe(0);
  Expect<Integer>(Length(Document.Regions)).ToBe(0);
  Document := AnalyzePascal(
    'unit API; interface procedure PublicOnly; end.', 'api.pas');
  Expect<Integer>(Length(Document.Routines)).ToBe(0);
  Expect<Integer>(Length(Document.Regions)).ToBe(0);
end;

procedure TPascalRegionTests.TestSourceHeaders;

  procedure Check(const ASource, AWord: string;
    const AHeader: TLWPTPascalStart);
  var
    Word: string;
  begin
    Expect<Integer>(Ord(ReadPascalHeader(ASource, 'header.pas', Word)))
      .ToBe(Ord(AHeader));
    Expect<string>(Word).ToBe(AWord);
  end;

begin
  Check('LIBRARY Engine;', 'library', psPlain);
  Check(#$EF#$BB#$BF'library Engine;', 'library', psPlain);
  Check('{ note } {$mode delphi} program App;', 'program', psPlain);
  Check('{$IFDEF FPC}{$MODE DELPHI}{$ENDIF} library Engine;', 'library',
    psPlain);
  Check('begin end.', 'begin', psPlain);
  Check('{$IFDEF X}library{$ELSE}program{$ENDIF} Engine;', 'library',
    psConditional);
  Check('{$I shared.inc} library Engine;', 'library', psAfterInclude);
  Check('{$mode delphi}', '', psMissing);
end;

procedure TPascalRegionTests.SetupTests;
begin
  Test('separates nested routine bodies, declarations, and unit sections',
    TestNestedRoutinesAndUnitSectionsAreSeparate);
  Test('keeps explicit initialization and finalization out of declarations',
    TestExplicitExecutableSectionsDoNotOverlapDeclarations);
  Test('keeps implementation and local procedural types in declarations',
    TestProceduralTypesRemainDeclarations);
  Test('keeps routines after forward composite declarations',
    TestForwardCompositeKeepsLaterRoutine);
  Test('keeps conditional alternate bodies in one routine region',
    TestConditionalAlternateRoutineBodiesRemainOneRoutine);
  Test('keeps conditional routine declarations in separate regions',
    TestConditionalRoutineDeclarationStartsNewRegion);
  Test('types a program main block as executable', TestProgramBodyIsExecutable);
  Test('types an implicit unit initialization block as executable',
    TestImplicitUnitInitializationIsExecutable);
  Test('keeps repeated unit sections apart and in source order',
    TestRepeatedSectionsStayInSourceOrder);
  Test('types assembler routine bodies as executable',
    TestAssemblerRoutineBodyIsExecutable);
  Test('classifies routine kinds and bodyless declarations',
    TestRoutineDeclarationKindsAndNoBody);
  Test('handles empty and interface-only source documents',
    TestEmptyAndInterfaceOnlySources);
  Test('reads what the start of a source declares', TestSourceHeaders);
end;

begin
  TestRunnerProgram.AddSuite(TPascalTokenizerTests.Create(
    PROJECT_NAME + '.Analysis.Pascal: tokenizer'));
  TestRunnerProgram.AddSuite(TPascalRegionTests.Create(
    PROJECT_NAME + '.Analysis.Pascal: typed regions'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

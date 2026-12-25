{ Syntax only. The FCL parser reads a closed, manifest-scoped set of
  in-memory sources. Rules receive independent, read-only projections. }
unit LWPT.Lint.AST;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,

  LWPT.Analysis.Scope;

{ The caller frees the returned list and the files it contains. }
function BuildLintFiles(const AScope: TLWPTAnalysisScope;
  const ASelected: TLWPTAnalysisFileArray): TFPList;
procedure FreeLintFiles(const AFiles: TFPList);

implementation

uses
  Contnrs,
  PasTree,
  PParser,
  PScanner,
  SysUtils,

  LWPT.Analysis.Pascal,
  LWPT.Core,
  LWPT.Lint.Model;

const
  MaxIncludes = 8192;
  MaxIncludeDepth = 16;
  MaxSyntaxDepth = 192;
  TokenNames: array[TLWPTPascalTokenKind] of string =
    ('identifier', 'keyword', 'number', 'string', 'symbol', 'directive');

type
  {$IF FPC_FULLVERSION >= 30301}
  TLWPTLintSourceString = TPasScannerString;
  {$ELSE}
  TLWPTLintSourceString = string;
  {$ENDIF}

  TLWPTLintSource = class
  public
    Info: TLWPTAnalysisFile;
    Selected: TLWPTLintFile;
    Bytes, ParserBytes: string;
    Tokens: TLWPTPascalTokenArray;
    { Tokens the parser reads under a stand-in name; see AdaptSyntax. }
    Renamed: array of Boolean;
    Loaded, Included, HasRenamed, QualifiedGenerics: Boolean;
    function NextTo(AIndex: Integer; const AStep: Integer): Integer;
    function WordAt(const AIndex: Integer): string;
    function NameAt(const AIndex: Integer): Boolean;
    function OriginalName(const AIndex: Integer): string;
    function ParserName(const AIndex: Integer): string;
    function OperatorDeclaration(const AIndex: Integer): Boolean;
    function RoutineDirective(AIndex: Integer): Boolean;
    function UsedAsName(const AIndex: Integer): Boolean;
    function FirstToken(const ALine, AColumn: Integer): Integer;
    function SyntaxType(const AName: string; const ALine, AColumn: Integer): string;
    procedure AdaptSyntax;
    function TokenIndex(const AName: string; const ALine, AColumn: Integer): Integer;
    function DottedName(const AName: string; const ALine, AColumn: Integer): string;
  end;

  TLWPTLintInputs = class(TStreamResolver)
  private
    FRoot: string;
    FProjects: TLWPTAnalysisProjectArray;
    FSources: TStringList;
    FBytes, FExpanded, FIncludes, FItems: Integer;
    procedure Load(const ASource: TLWPTLintSource);
    procedure AddTokens(const ASource: TLWPTLintSource);
    function Reader(const AName: string; const AInclude: Boolean): TLineReader;
  public
    constructor Create(const AScope: TLWPTAnalysisScope); reintroduce;
    destructor Destroy; override;
    procedure ChargeItem;
    function Find(const APath: string): TLWPTLintSource;
    function IncludePath(const ACurrent, APath: string): string;
    function FindSourceFile(const AName: string): TLineReader; override;
    function FindIncludeFile(const AName: string): TLineReader; override;
  end;

  TLWPTLintScanner = class(TPascalScanner)
  protected
    procedure HandleIncludeFile(AParam: TLWPTLintSourceString); override;
    procedure HandleResource(AParam: TLWPTLintSourceString); override;
    function HandleMacro(AIndex: Integer): TToken; override;
  end;

  TLWPTLintPosition = class
  public
    Column: Integer;
    OriginalType: string;
    Item: TLWPTLintItem;
    Parent: TPasElement;
    Visited: Boolean;
  end;

  TLWPTLintTree = class(TPasTreeContainer)
  private
    FInputs: TLWPTLintInputs;
    FSource: TLWPTLintSource;
    FPositions: TObjectList;
    FTypePositions: TStringList;
    function TypePosition(const AFilename: string; const ALine, AColumn: Integer;
      const ARegister: Boolean): TLWPTLintPosition;
    function Position(const AElement: TPasElement): TLWPTLintPosition;
    procedure Visit(AElement: TPasElement; AArgument: Pointer);
    procedure Connect;
    function NewScanner: TLWPTLintScanner;
    procedure CheckNesting;
    function OriginalMessage(const AMessage, AFilename: string; const ALine: Integer): string;
  public
    constructor Create(const AInputs: TLWPTLintInputs; const ASource: TLWPTLintSource);
    destructor Destroy; override;
    function CreateElement(AClass: TPTreeElement; const AName: string;
      AParent: TPasElement; AVisibility: TPasMemberVisibility;
      const ASourceFilename: string; ASourceLinenumber: Integer): TPasElement; overload; override;
    function CreateElement(AClass: TPTreeElement; const AName: string;
      AParent: TPasElement; AVisibility: TPasMemberVisibility;
      const ASrcPos: TPasSourcePos; ATypeParams: TFPList = nil): TPasElement; overload; override;
    function FindElement(const AName: string): TPasElement; override;
    procedure Parse;
  end;

constructor TLWPTLintInputs.Create(const AScope: TLWPTAnalysisScope);
var
  Entry: TLWPTAnalysisFile;
  Input: TLWPTLintSource;
begin
  inherited Create;
  FRoot := AScope.Root;
  FProjects := AScope.Projects;
  FSources := TStringList.Create;
  FSources.OwnsObjects := True;
  FSources.UseLocale := False;
  {$IFDEF UNIX}
  FSources.CaseSensitive := True;
  {$ENDIF}
  FSources.Sorted := True;
  for Entry in AScope.Files do
  begin
    Input := TLWPTLintSource.Create;
    Input.Info := Entry;
    FSources.AddObject(Entry.RootRelativePath, Input);
  end;
end;

destructor TLWPTLintInputs.Destroy;
begin
  FSources.Free;
  inherited Destroy;
end;

procedure TLWPTLintInputs.ChargeItem;
begin
  Inc(FItems);
  if FItems > LintMaxItems then
    raise ELWPTLintError.Create('lint syntax item budget exceeded');
end;

function TLWPTLintInputs.Find(const APath: string): TLWPTLintSource;
var
  I: Integer;
begin
  I := FSources.IndexOf(APath);
  if I < 0 then Exit(nil);
  Result := TLWPTLintSource(FSources.Objects[I]);
end;

procedure TLWPTLintInputs.Load(const ASource: TLWPTLintSource);
var
  I: Integer;
begin
  if ASource.Loaded then Exit;
  ASource.Loaded := True;
  ASource.Bytes := ReadLintInput(FRoot, ASource.Info.AbsolutePath,
    ASource.Info.RootRelativePath, LintMaxFileBytes);
  Inc(FBytes, Length(ASource.Bytes));
  if FBytes > LintMaxSourceBytes then
    raise ELWPTLintError.Create('lint source byte budget exceeded');
  ASource.Tokens := TokenizePascal(ASource.Bytes, ASource.Info.RootRelativePath);
  for I := 0 to High(ASource.Tokens) do ChargeItem;
  ASource.AdaptSyntax;
  if ASource.Selected <> nil then AddTokens(ASource);
end;

procedure TLWPTLintInputs.AddTokens(const ASource: TLWPTLintSource);
var
  Token: TLWPTPascalToken;
  Item, Previous: TLWPTLintItem;
  Target: TLWPTLintFile;
begin
  Target := ASource.Selected;
  Previous := nil;
  for Token in ASource.Tokens do
  begin
    Item := TLWPTLintItem.Create;
    Target.Tokens.Add(Item);
    Item.Owner := Target;
    Item.Kind := TokenNames[Token.Kind];
    Item.Category := 'token';
    Item.Name := Token.Text;
    Item.Text := Copy(ASource.Bytes, Token.Offset + 1, Token.Length);
    Item.Line := Token.Line;
    Item.Column := Token.Column;
    if Token.Kind = ptDirective then
    begin
      Item.Name := LowerCase(ParsePascalDirective(Token).Name);
      Target.Directives.Add(Item);
    end;
    Item.Previous := Previous;
    if Previous <> nil then Previous.Following := Item;
    Previous := Item;
  end;
end;

function TLWPTLintInputs.Reader(const AName: string; const AInclude: Boolean): TLineReader;
var
  Input: TLWPTLintSource;
begin
  Input := Find(AName);
  if Input = nil then Exit(nil);
  Load(Input);
  if AInclude then
  begin
    Inc(FIncludes);
    Inc(FExpanded, Length(Input.Bytes));
    if (FIncludes > MaxIncludes) or (FExpanded > LintMaxSourceBytes) then
      raise ELWPTLintError.Create(AName + ': include expansion budget exceeded');
    Input.Included := True;
  end;
  Result := TStringStreamLineReader.Create(AName, Input.ParserBytes);
end;

function TLWPTLintInputs.FindSourceFile(const AName: string): TLineReader;
begin
  Result := Reader(AName, False);
end;

function TLWPTLintInputs.FindIncludeFile(const AName: string): TLineReader;
begin
  Result := Reader(AName, True);
end;

function TLWPTLintInputs.IncludePath(const ACurrent, APath: string): string;
var
  Origin, Candidate: TLWPTLintSource;
  Project: TLWPTAnalysisProject;
  Path, Dir: string;

  function InDirectory(const ADirectory: string): TLWPTLintSource;
  var
    Full: string;
    {$IFDEF UNIX}
    Separators: set of Char;
    {$ENDIF}
  begin
    { The origin came from the filesystem. Expand just the include
      relative to it using native separators. Manifest paths outside this
      call must use the same normalisation as install and health. }
    {$IFDEF UNIX}
    Separators := AllowDirectorySeparators;
    AllowDirectorySeparators := ['/'];
    try
      Full := ResolveStoragePath(ADirectory, Path);
    finally
      AllowDirectorySeparators := Separators;
    end;
    {$ELSE}
    Full := ResolveStoragePath(ADirectory, Path);
    {$ENDIF}
    Result := Find(ProjectRelativePath(FRoot, Full));
  end;

begin
  Origin := Find(ACurrent);
  Path := NativePath(Trim(APath));
  if (Length(Path) > 1) and (Path[1] = '''') and (Path[Length(Path)] = '''') then
    Path := AnsiDequotedStr(Path, '''');
  Candidate := nil;
  if (Origin <> nil) and SameText(ExtractFileExt(Path), '.inc')
    and not (Path[1] in ['/', '\', '~']) and (Pos(':', Path) = 0) then
  begin
    Project := FProjects[Origin.Info.ProjectIndex];
    Candidate := InDirectory(Copy(Origin.Info.AbsolutePath, 1,
      LastDelimiter(PathDelim, Origin.Info.AbsolutePath)));
    if Candidate = nil then
      for Dir in Project.UnitDirs do
      begin
        Candidate := InDirectory(ResolveStoragePath(Project.Root, Dir));
        if Candidate <> nil then Break;
      end;
  end;
  if Candidate = nil then
    raise ELWPTLintError.CreateFmt('%s: include "%s" is not an in-scope .inc file',
      [ACurrent, APath]);
  Result := Candidate.Info.RootRelativePath;
end;

procedure TLWPTLintScanner.HandleIncludeFile(AParam: TLWPTLintSourceString);
begin
  inherited HandleIncludeFile(TLWPTLintInputs(FileResolver).IncludePath(CurFilename, AParam));
end;

procedure TLWPTLintScanner.HandleResource(AParam: TLWPTLintSourceString);
begin
  { A resource directive is visible as a token. No resource is read. }
end;

function TLWPTLintScanner.HandleMacro(AIndex: Integer): TToken;
begin
  Result := tkEOF;
  raise ELWPTLintError.Create(CurFilename + ': macro expansion is unsupported by lint AST v1');
end;

{ The nearest token in one direction that is not a directive, or -1. The
  walk stays in its own arm of a conditional: it steps over the others. }
function TLWPTLintSource.NextTo(AIndex: Integer; const AStep: Integer): Integer;
var
  Depth: Integer;
  Name: string;
begin
  Depth := 0;
  repeat
    Inc(AIndex, AStep);
    if (AIndex < 0) or (AIndex > High(Tokens)) then Exit(-1);
    if Tokens[AIndex].Kind = ptDirective then
    begin
      Name := LowerCase(ParsePascalDirective(Tokens[AIndex]).Name);
      if (Depth = 0) and ((Name = 'else') or (Name = 'elseif')) then
        Depth := 1
      else if Depth > 0 then
        Inc(Depth, PascalConditionalDirectiveDelta(Tokens[AIndex]) * AStep);
    end
    else if Depth = 0 then Exit(AIndex);
  until False;
end;

function TLWPTLintSource.WordAt(const AIndex: Integer): string;
begin
  if (AIndex < 0) or not (Tokens[AIndex].Kind in [ptIdentifier, ptKeyword, ptSymbol]) then
    Exit('');
  Result := LowerCase(Tokens[AIndex].Text);
end;

{ An identifier, or a word that FPC reserves in no mode this parser reads. }
function TLWPTLintSource.NameAt(const AIndex: Integer): Boolean;
const
  ModeWords: array[0..9] of string = ('as', 'class', 'except', 'finalization',
    'finally', 'initialization', 'is', 'property', 'raise', 'try');
var
  Reserved: string;
begin
  if AIndex < 0 then Exit(False);
  if Tokens[AIndex].Kind = ptIdentifier then Exit(True);
  if (Tokens[AIndex].Kind <> ptKeyword)
    or PascalReservedWord(Tokens[AIndex].Text) then Exit(False);
  for Reserved in ModeWords do
    if WordAt(AIndex) = Reserved then Exit(False);
  Result := True;
end;

function UnescapedName(const ABytes: string; const AToken: TLWPTPascalToken): string;
begin
  Result := Copy(ABytes, AToken.Offset + 1, AToken.Length);
  if Copy(Result, 1, 1) = '&' then Delete(Result, 1, 1);
end;

function TLWPTLintSource.OriginalName(const AIndex: Integer): string;
begin
  Result := UnescapedName(Bytes, Tokens[AIndex]);
end;

function TLWPTLintSource.ParserName(const AIndex: Integer): string;
begin
  Result := UnescapedName(ParserBytes, Tokens[AIndex]);
end;

{ Tell "operator := (A: T) R: T" from an expression that starts with a
  variable of that name. Only a declaration names or types a result after
  the parentheses. }
function TLWPTLintSource.OperatorDeclaration(const AIndex: Integer): Boolean;
var
  Depth, I: Integer;
begin
  I := NextTo(AIndex, 1);
  if (WordAt(NextTo(AIndex, -1)) = 'class') or NameAt(I) then Exit(True);
  I := NextTo(I, 1);
  if WordAt(I) <> '(' then Exit(False);
  Depth := 0;
  repeat
    if WordAt(I) = '(' then Inc(Depth)
    else if WordAt(I) = ')' then Dec(Depth);
    I := NextTo(I, 1);
  until (I < 0) or (Depth = 0);
  Result := NameAt(I) or (WordAt(I) = ':');
end;

{ "inline;" ends a routine heading or one of its directives, and is a call
  inside a body. }
function TLWPTLintSource.RoutineDirective(AIndex: Integer): Boolean;
begin
  AIndex := NextTo(AIndex, -1);
  if (WordAt(AIndex) <> ';') and (WordAt(AIndex) <> ')') and not NameAt(AIndex) then
    Exit(False);
  repeat
    AIndex := NextTo(AIndex, -1);
    if (WordAt(AIndex) = 'procedure') or (WordAt(AIndex) = 'function')
      or (WordAt(AIndex) = 'constructor') or (WordAt(AIndex) = 'destructor')
      or (WordAt(AIndex) = 'operator') then Exit(True);
  until (AIndex < 0) or (WordAt(AIndex) = 'begin') or (WordAt(AIndex) = 'end');
  Result := False;
end;

{ FPC reserves none of these words. It reads each as syntax in one place
  and as a name everywhere else, where the FCL parser rejects some of them. }
function TLWPTLintSource.UsedAsName(const AIndex: Integer): Boolean;
var
  Next, Previous: Integer;
  Text: string;

  { "read absolute write absolute" and "A: T absolute inline": the word
    before asks for a name, unless it is itself the type after a colon. }
  function NameExpected: Boolean;
  begin
    Result := ((WordAt(Previous) = 'read') or (WordAt(Previous) = 'write')
      or (WordAt(Previous) = 'stored') or (WordAt(Previous) = 'default')
      or (WordAt(Previous) = 'implements') or (WordAt(Previous) = 'absolute'))
      and (WordAt(NextTo(Previous, -1)) <> ':');
  end;

  function EndsType: Boolean;
  begin
    Result := NameAt(Previous)
      or ((Previous >= 0) and (Tokens[Previous].Kind = ptNumber))
      or (WordAt(Previous) = 'string') or (WordAt(Previous) = 'file')
      or (WordAt(Previous) = 'procedure') or (WordAt(Previous) = 'object')
      or (WordAt(Previous) = 'end') or (WordAt(Previous) = '>')
      or (WordAt(Previous) = ']') or (WordAt(Previous) = ')');
  end;

begin
  Text := WordAt(AIndex);
  if (Text = '') or (Tokens[AIndex].Kind = ptSymbol) then Exit(False);
  Previous := NextTo(AIndex, -1);
  Next := NextTo(AIndex, 1);
  Result := False;
  if (Text = 'constref') or (Text = 'specialize') or (Text = 'on') then
    { constref A: T, specialize T<U>, on E: T do }
    Result := NameExpected or not NameAt(Next)
  else if Text = 'generic' then
    Result := NameExpected or not NameAt(Next) and (WordAt(Next) <> 'procedure')
      and (WordAt(Next) <> 'function') and (WordAt(Next) <> 'class')
  else if Text = 'absolute' then
    { var A: T absolute B, or a number or string as the address }
    Result := NameExpected or not EndsType or not (NameAt(Next)
      or ((Next >= 0) and (Tokens[Next].Kind in [ptNumber, ptString])))
  else if Text = 'inline' then
    Result := NameExpected or (WordAt(Next) <> ';')
      or not RoutineDirective(AIndex)
  else if Text = 'operator' then
    Result := not OperatorDeclaration(AIndex)
  else if (Text = 'cvar') or (Text = 'export') or (Text = 'external') or (Text = 'far')
    or (Text = 'public') or (Text = 'weakexternal') then
    { The parser reads these as modifiers of the variable before them. }
    Result := (WordAt(Next) = ':') or (WordAt(Next) = ',');
end;

procedure TLWPTLintSource.AdaptSyntax;
var
  I, J, K, Start: Integer;
begin
  ParserBytes := Bytes;
  SetLength(Renamed, Length(Tokens));
  { The parser reads a word FPC allows as a name under a stand-in of the
    same length, so every position stays valid. The escape is no way out:
    FCL also compares the text of some words, escaped or not. }
  for I := 0 to High(Tokens) do
    if UsedAsName(I) then
    begin
      Renamed[I] := True;
      HasRenamed := True;
      Start := Tokens[I].Offset + 1;
      if Bytes[Start] = '&' then Inc(Start);
      ParserBytes[Start] := '_';
    end;
  { FCL 3.2.2 expects a string or identifier after external. Its lexer
    categorises a single quoted byte as a character. An empty string is
    the same syntactic slot. Positions and rule values use the original. }
  for I := 1 to High(Tokens) do
  begin
    Start := Tokens[I].Offset + 1;
    if (Tokens[I - 1].Kind = ptKeyword) and (Tokens[I - 1].Text = 'external')
      and (Tokens[I].Kind = ptString)
      and (Tokens[I].Length = 3) and (Bytes[Start] = '''') then
    begin
      ParserBytes[Start + 1] := '''';
      ParserBytes[Start + 2] := ' ';
    end;
    { nostackframe only affects assembly generation, which is outside
      this syntax tree. Keep the modifier in the raw token stream. }
    if (I > 1) and (I + 2 <= High(Tokens)) and (Tokens[I].Text = 'nostackframe')
      and (Tokens[I].Length = Length('nostackframe')) and (Tokens[I - 2].Kind = ptKeyword)
      and (Tokens[I - 2].Text = 'assembler') and (Tokens[I - 1].Text = ';')
      and (Tokens[I + 1].Text = ';') and (Tokens[I + 2].Text = 'asm') then
    begin
      for K := Start to Start + Tokens[I].Length - 1 do ParserBytes[K] := ' ';
      ParserBytes[Tokens[I + 1].Offset + 1] := ' ';
    end;
    { The parser accepts qualified references and generic references
      separately. Recognise a complete simple generic argument list in
      the qualifier. Leave every byte offset and the original tokens intact. }
    if (Tokens[I].Text <> '<') or (Tokens[I - 1].Kind <> ptIdentifier) then Continue;
    J := I + 1;
    while (J <= High(Tokens)) and ((Tokens[J].Kind = ptIdentifier)
      or (Tokens[J].Text = 'string')) do
    begin
      Inc(J);
      if (J > High(Tokens)) or (Tokens[J].Text <> ',') then Break;
      Inc(J);
    end;
    if (J <= I + 1) or (J + 2 > High(Tokens)) or (Tokens[J].Text <> '>')
      or (Tokens[J - 1].Text = ',') or (Tokens[J + 1].Text <> '.')
      or (Tokens[J + 2].Kind <> ptIdentifier) then Continue;
    QualifiedGenerics := True;
    for K := Start to Tokens[J].Offset + 1 do
      if not (ParserBytes[K] in [#10, #13]) then ParserBytes[K] := ' ';
  end;
end;

function TLWPTLintSource.FirstToken(const ALine, AColumn: Integer): Integer;
var
  L, H, M: Integer;
begin
  L := 0;
  H := Length(Tokens);
  while L < H do
  begin
    M := L + (H - L) div 2;
    if (Tokens[M].Line < ALine)
       or ((Tokens[M].Line = ALine) and (Tokens[M].Column < AColumn)) then L := M + 1
    else H := M;
  end;
  Result := L;
end;

{ An unresolved type is created with the cursor on the following token.
  Match its complete dotted name backwards, stepping over argument lists
  blanked in AdaptSyntax. A shared type in "a, b: TMap<K>.TKey" needs just
  one original spelling, irrespective of the positions of a and b. }
function TLWPTLintSource.SyntaxType(const AName: string; const ALine, AColumn: Integer): string;
var
  I, Stop, Remaining, Size, Start: Integer;
  Name: string;
  Adapted: Boolean;
begin
  Result := '';
  if not (QualifiedGenerics and (Pos('.', AName) <> 0))
    and not (HasRenamed and (Pos('_', AName) <> 0)) then Exit;
  I := FirstToken(ALine, AColumn) - 1;
  if I < 0 then Exit;
  Stop := Tokens[I].Offset + Tokens[I].Length;
  Remaining := Length(AName);
  Adapted := False;
  while (Remaining > 0) and (I >= 0) do
  begin
    if (Tokens[I].Text = '>') and (ParserBytes[Tokens[I].Offset + 1] = ' ') then
    begin
      Adapted := True;
      repeat Dec(I) until (I < 0) or (Tokens[I].Text = '<');
      Dec(I);
      Continue;
    end;
    Start := Tokens[I].Offset + 1;
    Size := Tokens[I].Length;
    if Bytes[Start] = '&' then
    begin
      Inc(Start);
      Dec(Size);
    end;
    Name := Copy(ParserBytes, Start, Size);
    if Renamed[I] then Adapted := True;
    Dec(Remaining, Size);
    if (Remaining < 0) or not SameText(Copy(AName, Remaining + 1, Size), Name) then Exit;
    if (Remaining = 0) and Adapted then Result := Copy(Bytes, Start, Stop - Start + 1);
    Dec(I);
  end;
end;

{ The parser sometimes locates a declaration immediately after the name.
  Match that name to the adjacent original token to report its first byte. }
function TLWPTLintSource.TokenIndex(const AName: string; const ALine, AColumn: Integer): Integer;
var
  L, I: Integer;
begin
  L := FirstToken(ALine, AColumn);
  if AName <> '' then
    for I := L - 1 to L + 1 do
      if (I >= 0) and (I < Length(Tokens)) and (Tokens[I].Line = ALine)
         and (SameText(Tokens[I].Text, AName)
          or (Renamed[I] and SameText(AName, ParserName(I)))) then Exit(I);
  if (L < Length(Tokens)) and (Tokens[L].Line = ALine) and
    ((Tokens[L].Column = AColumn) or (L = 0) or (Tokens[L - 1].Line <> ALine)) then Exit(L);
  if (L > 0) and (Tokens[L - 1].Line = ALine) then Exit(L - 1);
  Result := -1;
end;

{ A method or unit name can hold stand-ins in any part, and the parser
  locates it at one of the dots or just after it. Find the tokens that
  spell it there and return the original spelling. }
function TLWPTLintSource.DottedName(const AName: string; const ALine, AColumn: Integer): string;
var
  First, I, Last: Integer;
  Rest: string;

  function SkipBlanked(AIndex: Integer): Integer;
  begin
    while (AIndex < Length(Tokens)) and (ParserBytes[Tokens[AIndex].Offset + 1] = ' ') do
      Inc(AIndex);
    Result := AIndex;
  end;

begin
  Last := FirstToken(ALine, AColumn);
  for First := Last downto 0 do
  begin
    I := First;
    Rest := AName;
    Result := '';
    while (I < Length(Tokens)) and SameText(ParserName(I), Copy(Rest, 1, Length(ParserName(I)))) do
    begin
      Result := Result + OriginalName(I);
      Delete(Rest, 1, Length(ParserName(I)));
      if Rest = '' then Exit;
      I := SkipBlanked(I + 1);
    end;
    if (First < Last) and (Tokens[First].Text = ';') then Break;
  end;
  Result := AName;
end;

constructor TLWPTLintTree.Create(const AInputs: TLWPTLintInputs; const ASource: TLWPTLintSource);
begin
  inherited Create;
  FInputs := AInputs;
  FSource := ASource;
  FPositions := TObjectList.Create(True);
  FTypePositions := TStringList.Create;
  FTypePositions.OwnsObjects := True;
  FTypePositions.UseLocale := False;
  FTypePositions.CaseSensitive := True;
  FTypePositions.Sorted := True;
end;

destructor TLWPTLintTree.Destroy;
begin
  FTypePositions.Free;
  FPositions.Free;
  inherited Destroy;
end;

{ FCL records a type reference at the next active token. Save that
  position during the scanner pass. Its lexical predecessor could be a
  directive or even a name in an inactive branch. }
function TLWPTLintTree.TypePosition(const AFilename: string; const ALine, AColumn: Integer;
  const ARegister: Boolean): TLWPTLintPosition;
var
  Key: string;
  I: Integer;
begin
  Key := IntToStr(ALine) + ':' + IntToStr(AColumn) + ':' + AFilename;
  if FTypePositions.Find(Key, I) then Exit(TLWPTLintPosition(FTypePositions.Objects[I]));
  if not ARegister then Exit(nil);
  Result := TLWPTLintPosition.Create;
  FTypePositions.AddObject(Key, Result);
end;

function TLWPTLintTree.Position(const AElement: TPasElement): TLWPTLintPosition;
begin
  if AElement.CustomData = nil then
  begin
    FInputs.ChargeItem;
    AElement.CustomData := TLWPTLintPosition.Create;
    FPositions.Add(AElement.CustomData);
  end;
  Result := TLWPTLintPosition(AElement.CustomData);
end;

function TLWPTLintTree.CreateElement(AClass: TPTreeElement; const AName: string;
  AParent: TPasElement; AVisibility: TPasMemberVisibility;
  const ASourceFilename: string; ASourceLinenumber: Integer): TPasElement;
var
  Depth: Integer;
  Ancestor: TPasElement;
begin
  Ancestor := AParent;
  Depth := 0;
  while Ancestor <> nil do
  begin
    Inc(Depth);
    if Depth > MaxSyntaxDepth then
      raise ELWPTLintError.Create(ASourceFilename + ': syntax depth budget exceeded');
    Ancestor := Ancestor.Parent;
  end;
  Result := AClass.Create(AName, AParent);
  Result.Visibility := AVisibility;
  Result.SourceLinenumber := ASourceLinenumber;
  Result.SourceFilename := ASourceFilename;
end;

function TLWPTLintTree.CreateElement(AClass: TPTreeElement; const AName: string;
  AParent: TPasElement; AVisibility: TPasMemberVisibility;
  const ASrcPos: TPasSourcePos; ATypeParams: TFPList): TPasElement;
var
  Source: TLWPTLintSource;
  Info, Active: TLWPTLintPosition;
begin
  Result := inherited CreateElement(AClass, AName, AParent, AVisibility, ASrcPos, ATypeParams);
  Info := Position(Result);
  Info.Column := ASrcPos.Column;
  if Result is TPasUnresolvedTypeRef then
  begin
    if Copy(AName, 1, 1) = '_' then
    begin
      Active := TypePosition(Result.SourceFilename, Result.SourceLinenumber, ASrcPos.Column, False);
      if (Active <> nil) and (Active.OriginalType <> '') then
      begin
        Info.OriginalType := Active.OriginalType;
        Exit;
      end;
    end;
    Source := FInputs.Find(Result.SourceFilename);
    if Source <> nil then
      Info.OriginalType := Source.SyntaxType(AName, Result.SourceLinenumber, ASrcPos.Column);
  end;
end;

function TLWPTLintTree.FindElement(const AName: string): TPasElement;
begin
  Result := nil; { No symbol or type resolution. }
end;

function DeclaredType(const AElement: TPasElement): string;
var
  Decl: TPasType;
begin
  Decl := nil;
  if AElement is TPasVariable then Decl := TPasVariable(AElement).VarType
  else if AElement is TPasArgument then Decl := TPasArgument(AElement).ArgType
  else if AElement is TPasResultElement then Decl := TPasResultElement(AElement).ResultType
  else if AElement is TPasAliasType then Decl := TPasAliasType(AElement).DestType
  else if (AElement is TPasFunction) and (TPasFunction(AElement).FuncType <> nil)
    and (TPasFunction(AElement).FuncType.ResultEl <> nil) then
    Decl := TPasFunction(AElement).FuncType.ResultEl.ResultType;
  if Decl = nil then Exit('');
  if (Decl.CustomData <> nil) and (TLWPTLintPosition(Decl.CustomData).OriginalType <> '') then
    Exit(TLWPTLintPosition(Decl.CustomData).OriginalType);
  Result := Decl.Name;
end;

function ExpressionKind(const AExpr: TPasExpr): string;
begin
  case AExpr.Kind of
    pekIdent: Result := 'identifier';
    pekNumber: Result := 'number';
    pekString: Result := 'string';
    pekSet: Result := 'set';
    pekNil: Result := 'nil';
    pekBoolConst: Result := 'boolean';
    pekRange: Result := 'range';
    pekUnary: Result := 'unary';
    pekBinary:
      if AExpr.OpCode = eopSubIdent then Result := 'member'
      else Result := 'binary';
    pekFuncParams: Result := 'call';
    pekArrayParams: Result := 'index';
    pekInherited: Result := 'inherited';
    pekSelf: Result := 'self';
  else
    Result := 'expression';
  end;
end;

type
  TLWPTLintElementKind = record
    Element: TClass;
    Kind: string[16];
  end;

const
  { Specific subclasses precede their bases, e.g. property before variable. }
  StatementKinds: array[0..9] of TLWPTLintElementKind = (
    (Element: TPasImplIfElse; Kind: 'if'),
    (Element: TPasImplAssign; Kind: 'assign'),
    (Element: TPasImplForLoop; Kind: 'for'),
    (Element: TPasImplWhileDo; Kind: 'while'),
    (Element: TPasImplRepeatUntil; Kind: 'repeat'),
    (Element: TPasImplTry; Kind: 'try'),
    (Element: TPasImplRaise; Kind: 'raise'),
    (Element: TPasImplCaseOf; Kind: 'case'),
    (Element: TPasImplWithDo; Kind: 'with'),
    (Element: TPasImplBeginBlock; Kind: 'block')
  );
  DeclarationKinds: array[0..10] of TLWPTLintElementKind = (
    (Element: TPasOperator; Kind: 'operator'),
    (Element: TPasFunction; Kind: 'function'),
    (Element: TPasConstructor; Kind: 'constructor'),
    (Element: TPasDestructor; Kind: 'destructor'),
    (Element: TPasProcedure; Kind: 'procedure'),
    (Element: TPasConst; Kind: 'constant'),
    (Element: TPasProperty; Kind: 'property'),
    (Element: TPasVariable; Kind: 'variable'),
    (Element: TPasArgument; Kind: 'parameter'),
    (Element: TPasUsesUnit; Kind: 'uses'),
    (Element: TPasResultElement; Kind: 'result')
  );

function ElementKind(const AElement: TPasElement; const AKinds: array of TLWPTLintElementKind;
  const AFallback: string): string;
var
  I: Integer;
begin
  for I := Low(AKinds) to High(AKinds) do
    if AElement.InheritsFrom(AKinds[I].Element) then Exit(AKinds[I].Kind);
  Result := AFallback;
end;

procedure Classify(const AElement: TPasElement; const AItem: TLWPTLintItem);
begin
  AItem.Name := AElement.Name;
  AItem.TypeName := DeclaredType(AElement);
  if AElement is TPasExpr then
  begin
    AItem.Category := 'expression';
    AItem.Kind := ExpressionKind(TPasExpr(AElement));
    if AElement is TPrimitiveExpr then AItem.Name := TPrimitiveExpr(AElement).Value;
    if (AElement is TParamsExpr) and (TParamsExpr(AElement).Value is TPrimitiveExpr) then
      AItem.Name := TPrimitiveExpr(TParamsExpr(AElement).Value).Value;
  end
  else if AElement is TPasModule then
  begin
    AItem.Category := 'module';
    if AElement is TPasProgram then AItem.Kind := 'program'
    else if AElement is TPasLibrary then AItem.Kind := 'library'
    else AItem.Kind := 'unit';
  end
  else if (AElement is TPasSection) or (AElement is TInitializationSection)
     or (AElement is TFinalizationSection) or (AElement is TProcedureBody) then
  begin
    AItem.Category := 'section';
    if AElement is TInterfaceSection then AItem.Kind := 'interface'
    else if AElement is TImplementationSection then AItem.Kind := 'implementation'
    else if AElement is TInitializationSection then AItem.Kind := 'initialization'
    else if AElement is TFinalizationSection then AItem.Kind := 'finalization'
    else AItem.Kind := 'body';
  end
  else if AElement is TPasType then
  begin
    AItem.Category := 'type';
    if AElement is TPasClassType then
      AItem.Kind := LowerCase(ObjKindNames[TPasClassType(AElement).ObjKind])
    else if AElement is TPasRecordType then AItem.Kind := 'record'
    else if AElement is TPasArrayType then AItem.Kind := 'array'
    else if AElement is TPasEnumType then AItem.Kind := 'enum'
    else if AElement is TPasProcedureType then AItem.Kind := 'signature'
    else if AElement is TPasAliasType then AItem.Kind := 'alias'
    else AItem.Kind := 'type';
  end
  else if AElement is TPasImplElement then
  begin
    AItem.Category := 'statement';
    AItem.Kind := ElementKind(AElement, StatementKinds, AItem.Category);
  end
  else
  begin
    AItem.Category := 'declaration';
    AItem.Kind := ElementKind(AElement, DeclarationKinds, AItem.Category);
  end;
end;

procedure TLWPTLintTree.Visit(AElement: TPasElement; AArgument: Pointer);
var
  PosInfo: TLWPTLintPosition;
  Source: TLWPTLintSource;
  Item: TLWPTLintItem;
  Index: Integer;
begin
  PosInfo := Position(AElement);
  if PosInfo.Visited then Exit;
  PosInfo.Visited := True;
  Source := FInputs.Find(AElement.SourceFilename);
  if Source = nil then Source := FSource;
  if Source.Selected = nil then Exit;
  Item := TLWPTLintItem.Create;
  Source.Selected.Nodes.Add(Item);
  Item.Owner := Source.Selected;
  PosInfo.Item := Item;
  PosInfo.Parent := AElement.Parent;
  Classify(AElement, Item);
  Item.Line := AElement.SourceLinenumber;
  if Item.Line < 1 then Item.Line := 1;
  Item.Column := PosInfo.Column;
  if Item.Column < 1 then Item.Column := 1;
  Index := Source.TokenIndex(Item.Name, Item.Line, Item.Column);
  if Index >= 0 then
  begin
    Item.Column := Source.Tokens[Index].Column;
    Item.Text := TLWPTLintItem(Source.Selected.Tokens[Index]).Text;
    if (AElement is TPrimitiveExpr) and (Source.Tokens[Index].Kind = ptString) then
      Item.Name := Item.Text;
    if Source.Renamed[Index] and SameText(Item.Name, Source.ParserName(Index)) then
      Item.Name := Source.OriginalName(Index)
    else if Source.HasRenamed and (Pos('.', Item.Name) <> 0) and (Pos('_', Item.Name) <> 0)
      and (Item.Category = 'declaration') then
      Item.Name := Source.DottedName(Item.Name, Item.Line, PosInfo.Column);
  end;
end;

procedure TLWPTLintTree.Connect;
var
  I: Integer;
  Child: TLWPTLintPosition;
begin
  { The FCL visitor can emit the condition before its if statement. }
  for I := 0 to FPositions.Count - 1 do
  begin
    Child := TLWPTLintPosition(FPositions[I]);
    if (Child.Item <> nil) and (Child.Parent <> nil)
      and (Child.Parent.CustomData <> nil) then
      Child.Item.Attach(TLWPTLintPosition(Child.Parent.CustomData).Item);
  end;
end;

function TLWPTLintTree.NewScanner: TLWPTLintScanner;
begin
  Result := TLWPTLintScanner.Create(FInputs);
  try
    { One documented syntax profile on every host. All conditional arms
      remain visible in the original tokens and directives. }
    Result.SetCompilerMode('OBJFPC');
    Result.AddDefine('FPC', True);
    Result.AddDefine('UNIX', True);
    Result.AddDefine('LINUX', True);
    Result.AddDefine('CPUX86_64', True);
    Result.AddDefine('CPU64', True);
    Result.AddDefine('ENDIAN_LITTLE', True);
    Result.AddMacro('FPC_FULLVERSION', '30202', True);
    Result.MaxIncludeStackDepth := MaxIncludeDepth;
  except
    Result.Free;
    raise;
  end;
end;

{ Guard recursive parser calls using the active token stream. Lexical
  tokens contain every conditional arm, including inactive openings.
  Use the same resolver, expansion limits and defines on both passes. }
procedure TLWPTLintTree.CheckNesting;
var
  Scanner: TLWPTLintScanner;
  Token: TToken;
  Depth, Prefixes, Includes, Expanded, Index: Integer;
  Previous: string;
  Active: TLWPTLintPosition;
  Source: TLWPTLintSource;
begin
  Previous := '';
  Depth := 0;
  Prefixes := 0;
  Includes := FInputs.FIncludes;
  Expanded := FInputs.FExpanded;
  Scanner := NewScanner;
  try
    Scanner.OpenFile(FSource.Info.RootRelativePath);
    repeat
      Token := Scanner.FetchToken;
      case Token of
        tkComment, tkWhitespace, tkLineEnding: Continue;
        tkAsm:
          begin
            repeat
              Token := Scanner.ReadNonPascalTillEndToken(False);
            until Token in [tkEnd, tkEOF];
          end;
        tkBraceOpen, tkSquaredBraceOpen, tkBegin, tkTry, tkCase, tkRepeat: Inc(Depth);
        tkBraceClose, tkSquaredBraceClose, tkEnd, tkUntil:
          if Depth > 0 then Dec(Depth);
      end;
      if Previous <> '' then
      begin
        Active := TypePosition(Scanner.CurFilename, Scanner.CurTokenPos.Row,
          Scanner.CurTokenPos.Column, True);
        if (Active.OriginalType <> '') and (Active.OriginalType <> Previous) then
          raise ELWPTLintError.Create(Scanner.CurFilename + ': ambiguous conditional type spelling');
        Active.OriginalType := Previous;
        Previous := '';
      end;
      if (Token = tkIdentifier) and (Copy(Scanner.CurTokenString, 1, 1) = '_') then
      begin
        Source := FInputs.Find(Scanner.CurFilename);
        if Source = nil then raise ELWPTLintError.Create('missing identifier source');
        Index := Source.TokenIndex(Scanner.CurTokenString, Scanner.CurTokenPos.Row,
          Scanner.CurTokenPos.Column);
        if Index < 0 then raise ELWPTLintError.Create(Scanner.CurFilename + ': missing identifier spelling');
        Previous := Source.OriginalName(Index);
      end;
      if Token in [tkNot, tkMinus, tkPlus, tkAt, tkCaret] then Inc(Prefixes)
      else Prefixes := 0;
      if (Depth > MaxSyntaxDepth) or (Prefixes > MaxSyntaxDepth) then
        raise ELWPTLintError.CreateFmt('%s:%d:%d: syntax depth budget exceeded',
          [Scanner.CurFilename, Scanner.CurTokenPos.Row, Scanner.CurTokenPos.Column]);
    until Token = tkEOF;
  finally
    Scanner.Free;
    FInputs.FIncludes := Includes;
    FInputs.FExpanded := Expanded;
  end;
end;

{ A parser error names the token it stopped at. }
function TLWPTLintTree.OriginalMessage(const AMessage, AFilename: string;
  const ALine: Integer): string;
var
  Index: Integer;
  Source: TLWPTLintSource;
begin
  Result := AMessage;
  Source := FInputs.Find(AFilename);
  if Source = nil then Exit;
  Index := Source.FirstToken(ALine, 1);
  while (Index < Length(Source.Tokens)) and (Source.Tokens[Index].Line = ALine) do
  begin
    if Source.Renamed[Index] then
      Result := StringReplace(Result, '"Identifier ' + Source.ParserName(Index) + '"',
        '"Identifier ' + Source.OriginalName(Index) + '"', []);
    Inc(Index);
  end;
end;

procedure TLWPTLintTree.Parse;
var
  Scanner: TLWPTLintScanner;
  Parser: TPasParser;
  Module: TPasModule;
  Path: string;
  Tail: TToken;
begin
  Path := FSource.Info.RootRelativePath;
  CheckNesting;
  Scanner := NewScanner;
  Parser := nil;
  Module := nil;
  try
    Parser := TPasParser.Create(Scanner, FInputs, Self);
    Parser.ImplicitUses.Clear;
    try
      Scanner.OpenFile(Path);
      Parser.ParseMain(Module);
      if (Module = nil) or (Parser.CurToken <> tkDot) then
        raise ELWPTLintError.Create(Path + ': incomplete Pascal module');
      repeat
        Tail := Scanner.FetchToken;
      until not (Tail in [tkComment, tkWhitespace, tkLineEnding]);
      if Tail <> tkEOF then
        raise ELWPTLintError.CreateFmt('%s:%d:%d: unexpected input after module',
          [Path, Scanner.CurTokenPos.Row, Scanner.CurTokenPos.Column]);
      Module.ForEachCall(Visit, nil);
      Connect;
    except
      on E: ELWPTLintError do raise;
      on E: Exception do raise ELWPTLintError.CreateFmt('%s:%d:%d: cannot construct Pascal AST: %s',
        [Path, Scanner.CurTokenPos.Row, Scanner.CurTokenPos.Column,
         OriginalMessage(E.Message, Scanner.CurFilename, Scanner.CurTokenPos.Row)]);
    end;
  finally
    {$IF FPC_FULLVERSION >= 30301}
    Module.Free;
    {$ELSE}
    if Module <> nil then Module.Release;
    {$ENDIF}
    Parser.Free;
    Scanner.Free;
  end;
end;

procedure CheckFragment(const ASource: TLWPTLintSource);
var
  Token: TLWPTPascalToken;
begin
  if ASource.Included then Exit;
  for Token in ASource.Tokens do
    if Token.Kind <> ptDirective then
      raise ELWPTLintError.Create(ASource.Info.RootRelativePath
        + ': cannot parse an include fragment alone, select its including Pascal module too');
end;

function BuildLintFiles(const AScope: TLWPTAnalysisScope;
  const ASelected: TLWPTAnalysisFileArray): TFPList;
var
  Inputs: TLWPTLintInputs;
  Source: TLWPTLintSource;
  Entry: TLWPTAnalysisFile;
  Tree: TLWPTLintTree;
begin
  if Length(ASelected) > LintMaxFiles then
    raise ELWPTLintError.Create('lint file count budget exceeded');
  Inputs := TLWPTLintInputs.Create(AScope);
  try
    Result := TFPList.Create;
    try
      { Choose every owner before opening the first module. }
      for Entry in ASelected do
      begin
        Source := Inputs.Find(Entry.RootRelativePath);
        if (Source = nil) or (Source.Selected <> nil) then
          raise ELWPTLintError.Create(Entry.RootRelativePath + ': inconsistent analysis scope');
        Source.Selected := TLWPTLintFile.Create(Entry);
        Result.Add(Source.Selected);
        Inputs.Load(Source);
      end;
      for Entry in ASelected do
        if not SameText(ExtractFileExt(Entry.RootRelativePath), '.inc') then
        begin
          Tree := TLWPTLintTree.Create(Inputs, Inputs.Find(Entry.RootRelativePath));
          try
            Tree.Parse;
          finally
            Tree.Free;
          end;
        end;
      for Entry in ASelected do
        if SameText(ExtractFileExt(Entry.RootRelativePath), '.inc') then
          CheckFragment(Inputs.Find(Entry.RootRelativePath));
    except
      FreeLintFiles(Result);
      raise;
    end;
  finally
    Inputs.Free;
  end;
end;

procedure FreeLintFiles(const AFiles: TFPList);
var
  I: Integer;
begin
  if AFiles = nil then Exit;
  for I := 0 to AFiles.Count - 1 do TObject(AFiles[I]).Free;
  AFiles.Free;
end;

end.

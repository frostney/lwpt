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

  LWPT.Analysis.Includes,
  LWPT.Analysis.Pascal,
  LWPT.Core,
  LWPT.Lint.Model;

const
  StringKind = 'string';
  MaxIncludes = 8192;
  LintMaxIncludeDepth = 16;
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
    Loaded, Included, OperatorIdentifier, QualifiedGenerics: Boolean;
    function FirstToken(const ALine, AColumn: Integer): Integer;
    function SyntaxType(const AName: string; const ALine, AColumn: Integer): string;
    procedure AdaptSyntax;
    function TokenIndex(const AName: string; const ALine, AColumn: Integer): Integer;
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
  Search: PLWPTProjectSearch;
  Includes: TLWPTProjectIncludes;
  I: Integer;
begin
  if ASource.Loaded then Exit;
  ASource.Loaded := True;
  ASource.Bytes := ReadLintInput(FRoot, ASource.Info.AbsolutePath,
    ASource.Info.RootRelativePath, LintMaxFileBytes);
  Inc(FBytes, Length(ASource.Bytes));
  if FBytes > LintMaxSourceBytes then
    raise ELWPTLintError.Create('lint source byte budget exceeded');
  Search := @FProjects[ASource.Info.ProjectIndex].Search;
  Includes := TLWPTProjectIncludes.Create(FRoot, Search^.IncludeDirectories);
  try
    ASource.Tokens := TokenizePascal(ASource.Bytes, ASource.Info.RootRelativePath,
      False, False, Includes.Read, nil, @Search^.Comments);
  finally
    Includes.Free;
  end;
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
  if (Origin <> nil) and SameText(ExtractFileExt(Path), INCLUDE_EXTENSION)
    and not (Path[1] in ['/', '\', '~']) and (Pos(':', Path) = 0) then
  begin
    Project := FProjects[Origin.Info.ProjectIndex];
    Candidate := InDirectory(Copy(Origin.Info.AbsolutePath, 1,
      LastDelimiter(PathDelim, Origin.Info.AbsolutePath)));
    if Candidate = nil then
      for Dir in Project.Search.IncludeDirectories do
      begin
        Candidate := InDirectory(Dir);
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

procedure TLWPTLintSource.AdaptSyntax;
var
  I, J, K, Start: Integer;

  { The parts of one string constant that touch, such as `a`#10. }
  function Touches(const AToken: Integer): Boolean;
  begin
    Result := (AToken > 0) and (AToken <= High(Tokens)) and (Tokens[AToken - 1].Kind = ptString)
      and (Tokens[AToken].Kind = ptString)
      and (Tokens[AToken - 1].Offset + Tokens[AToken - 1].Length = Tokens[AToken].Offset);
  end;

begin
  ParserBytes := Bytes;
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
    { FCL does not know strings that span lines. An empty string has the
      same place in the syntax as the constant that contains one. Line
      ends stay for the positions. }
    if (Tokens[I].Kind = ptString) and IsMultilineString(Tokens[I].Text) then
    begin
      J := I;
      while Touches(J) do Dec(J);
      Start := Tokens[J].Offset + 1;
      J := I;
      while Touches(J + 1) do Inc(J);
      for K := Start to Tokens[J].Offset + Tokens[J].Length do
        if not (Bytes[K] in [#10, #13]) then ParserBytes[K] := ' ';
      { Two quotes do not fit before a line end, but a digit does. }
      if Bytes[Start + 1] in [#10, #13] then ParserBytes[Start] := '0'
      else
      begin
        ParserBytes[Start] := '''';
        ParserBytes[Start + 1] := '''';
      end;
      Continue;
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
    { FCL reinterprets even &Operator at the start of a statement.
      Keep the escape and avoid changing the scanner's keyword table. }
    if (Tokens[I].Kind = ptIdentifier) and (Tokens[I].Text = 'operator')
      and (Bytes[Start] = '&') then ParserBytes[Start + 1] := '_';
    { In expression positions Operator can be a Delphi identifier. }
    if (Tokens[I].Kind = ptKeyword) and (Tokens[I].Text = 'operator')
      and (I < High(Tokens)) then
    begin
      if (Tokens[I - 1].Text = '.') or (Tokens[I + 1].Text = ':=') then
        OperatorIdentifier := True;
      if (Tokens[I + 1].Text = ':=') or (Tokens[I + 1].Text = ':') then
      begin
        OperatorIdentifier := True;
        ParserBytes[Start] := '_';
      end;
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
    and (Pos('_perator', LowerCase(AName)) = 0) then Exit;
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
    if (Tokens[I].Text = 'operator') and SameText(Name, '_perator') then Adapted := True;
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
          or ((Tokens[I].Text = 'operator') and SameText(AName, '_perator'))) then Exit(I);
  if (L < Length(Tokens)) and (Tokens[L].Line = ALine) and
    ((Tokens[L].Column = AColumn) or (L = 0) or (Tokens[L - 1].Line <> ALine)) then Exit(L);
  if (L > 0) and (Tokens[L - 1].Line = ALine) then Exit(L - 1);
  Result := -1;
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
    if SameText(AName, '_perator') then
    begin
      Active := TypePosition(Result.SourceFilename, Result.SourceLinenumber, ASrcPos.Column, False);
      if Active <> nil then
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
    pekString: Result := StringKind;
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
    begin
      Item.Kind := StringKind;
      Item.Name := Item.Text;
    end;
    if (Source.Tokens[Index].Text = 'operator') and SameText(Item.Name, '_perator') then
    begin
      Item.Name := Item.Text;
      if Copy(Item.Name, 1, 1) = '&' then Delete(Item.Name, 1, 1);
    end;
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
var
  Comments: PLWPTPascalCommentMode;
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
    { Of the compiler flags only the comment mode counts here. }
    Comments := @FInputs.FProjects[FSource.Info.ProjectIndex].Search.Comments;
    if Comments^.Flat and not Comments^.Uncertain then
      Result.CurrentModeSwitches := Result.CurrentModeSwitches - [msNestedComment];
    Result.MaxIncludeStackDepth := LintMaxIncludeDepth;
    if FSource.OperatorIdentifier then Result.SetNonToken(tkOperator);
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
  Depth, Prefixes, Includes, Expanded, Index, Start: Integer;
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
      if (Token = tkIdentifier) and SameText(Scanner.CurTokenString, '_perator') then
      begin
        Source := FInputs.Find(Scanner.CurFilename);
        if Source = nil then raise ELWPTLintError.Create('missing identifier source');
        Index := Source.TokenIndex('_perator', Scanner.CurTokenPos.Row, Scanner.CurTokenPos.Column);
        if Index < 0 then raise ELWPTLintError.Create(Scanner.CurFilename + ': missing identifier spelling');
        Start := Source.Tokens[Index].Offset + 1;
        if Source.Bytes[Start] = '&' then Inc(Start);
        Previous := Copy(Source.Bytes, Start, Length('_perator'));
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
        [Path, Scanner.CurTokenPos.Row, Scanner.CurTokenPos.Column, E.Message]);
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
        if not SameText(ExtractFileExt(Entry.RootRelativePath), INCLUDE_EXTENSION) then
        begin
          Tree := TLWPTLintTree.Create(Inputs, Inputs.Find(Entry.RootRelativePath));
          try
            Tree.Parse;
          finally
            Tree.Free;
          end;
        end;
      for Entry in ASelected do
        if SameText(ExtractFileExt(Entry.RootRelativePath), INCLUDE_EXTENSION) then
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

{ Syntax only. The FCL parser reads a closed, manifest-scoped set of
  in-memory sources. Rules receive independent, read-only projections. }
unit LWPT.Lint.AST;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,

  LWPT.Analysis.Scope;

type
  { The selected files. Creating it reads and parses all of them, so a rule
    never meets a syntax error. It keeps what fits in AMaxItems and builds
    the rest again when a rule reads it. }
  TLWPTLintSnapshot = class
  private
    FInputs: TObject;
    FFiles: TFPList;
  public
    { Only tests pass another limit. }
    constructor Create(const AScope: TLWPTAnalysisScope;
      const ASelected: TLWPTAnalysisFileArray; const AMaxItems: Integer);
    destructor Destroy; override;
    property Files: TFPList read FFiles;
  end;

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
  LWPT.DependencyGraph,
  LWPT.Lint.Model;

const
  StringKind = 'string';
  MaxIncludes = 8192;
  LintMaxIncludeDepth = 16;
  MaxSyntaxDepth = 192;
  { First letter of the name that the parser reads instead of a word it would
    take as syntax. }
  StandInLetter = '_';
  TokenNames: array[TLWPTPascalTokenKind] of string =
    ('identifier', 'keyword', 'number', 'string', 'symbol', 'directive');

type
  {$IF FPC_FULLVERSION >= 30301}
  TLWPTLintSourceString = TPasScannerString;
  {$ELSE}
  TLWPTLintSourceString = string;
  {$ENDIF}

  TLWPTLintInputs = class;

  TLWPTLintEntries = class(TLWPTLintPart)
  private
    FInputs: TLWPTLintInputs;
    FPath: string;
    FCount, FBuiltCount, FUsers: Integer;
    FBuilt: Boolean;
    procedure Charge;
  protected
    procedure Build(const AFirst: Boolean); virtual; abstract;
    procedure Release; virtual; abstract;
  public
    constructor Create(const AInputs: TLWPTLintInputs; const APath: string);
    procedure Open; override;
    procedure Close; override;
    function Nodes(const AFile: TLWPTLintFile): TFPList; override;
  end;

  { One source file. The bytes stay for the whole run, the tokens while the
    part is open. }
  TLWPTLintSource = class(TLWPTLintEntries)
  private
    procedure AddTokens;
  protected
    procedure Build(const AFirst: Boolean); override;
    procedure Release; override;
  public
    Info: TLWPTAnalysisFile;
    Selected: TLWPTLintFile;
    Bytes, ParserBytes: string;
    Tokens: TLWPTPascalTokenArray;
    { Tokens the module being parsed reads under a stand-in name; see
      TLWPTActiveTokens. }
    Renamed: array of Boolean;
    { Directives it reads as another one, and "procedure" keywords with an
      initial value next. }
    Replaced, Initialised: array of Boolean;
    HasBytes, HasCode, HasRenamed, QualifiedGenerics: Boolean;
    { A selected module includes it, directly or through other includes. }
    Included: Boolean;
    { The sources that its include directives name, in inactive branches too.
      Known once it was built. }
    Fragments: array of TLWPTLintSource;
    HasFragments, Followed: Boolean;
    destructor Destroy; override;
    procedure Rename(const AIndex: Integer; const ARenamed: Boolean);
    procedure ReplaceDirective(const AIndex: Integer; const AText: string);
    function OriginalName(const AIndex: Integer): string;
    function ParserName(const AIndex: Integer): string;
    function FirstToken(const ALine, AColumn: Integer): Integer;
    function SyntaxType(const AName: string; const ALine, AColumn: Integer): string;
    procedure AdaptSyntax;
    function TokenIndex(const AName: string; const ALine, AColumn: Integer): Integer;
    function DottedName(const AName: string; const ALine, AColumn: Integer): string;
  end;

  { The nodes of one module. Some of them can belong to its include files. }
  TLWPTLintModule = class(TLWPTLintEntries)
  private type
    TLWPTLintFileNodes = record
      Owner: TLWPTLintFile;
      Nodes: TFPList;
    end;
  private
    FSource: TLWPTLintSource;
    FFileNodes: array of TLWPTLintFileNodes;
    { The entry of the last node. Most nodes follow one in the same file. }
    FLast: Integer;
  protected
    procedure Build(const AFirst: Boolean); override;
    procedure Release; override;
  public
    constructor Create(const AInputs: TLWPTLintInputs; const ASource: TLWPTLintSource);
    destructor Destroy; override;
    procedure Add(const AItem: TLWPTLintItem);
    function Nodes(const AFile: TLWPTLintFile): TFPList; override;
  end;

  { The tokens of one module in the order the parser reads them: across
    include files, and only the active arm of a conditional. FPC reserves
    none of the words handled here. It reads each as syntax in one place and
    as a name everywhere else, where the FCL parser rejects some of them.
    Such a name gets a stand-in of the same length, so every position stays
    valid. The escape is no way out: FCL also compares the text of some
    words, escaped or not. }
  TLWPTActiveToken = record
    Source: TLWPTLintSource;
    Index: Integer;
    { Where the scanner reports the token. }
    Line, Column: Integer;
  end;

  TLWPTActiveTokens = class
  private
    FItems: array of TLWPTActiveToken;
    FCount: Integer;
    function Kind(const AItem: Integer): TLWPTPascalTokenKind;
    function WordAt(const AItem: Integer): string;
    function NameAt(const AItem: Integer): Boolean;
    function LiteralAt(const AItem: Integer): Boolean;
    function OperatorDeclaration(AItem: Integer): Boolean;
    function RoutineDirective(AItem: Integer): Boolean;
    function NameExpected(const AItem: Integer): Boolean;
    function UsedAsName(const AItem: Integer): Boolean;
    function UnreadDirective(const AItem: Integer): Boolean;
  public
    destructor Destroy; override;
    procedure Add(const AToken: TLWPTActiveToken);
    procedure Adapt;
    function ModuleName: string;
    function Item(const AItem: Integer): TLWPTActiveToken;
    property Count: Integer read FCount;
  end;

  TLWPTLintInputs = class(TStreamResolver)
  private
    FRoot: string;
    FProjects: TLWPTAnalysisProjectArray;
    FSources: TStringList;
    { Parts in memory, in the order they were built. }
    FLive: TFPList;
    { Sources that the module being built has open. }
    FOpened: TFPList;
    FModules: TObjectList;
    FBytes, FExpanded, FIncludes, FItems, FMaxItems: Integer;
    FBuiltItems: Int64;
    { The module being built, or ''. }
    FModulePath: string;
    procedure ReadBytes(const ASource: TLWPTLintSource);
    { Counts work for the limit of the whole run. }
    procedure Spend(const AItems: Int64);
    procedure SpendReading(const AFiles: Integer; const ABytes: Int64);
    procedure MakeRoom(const APath: string);
    procedure CloseSources;
    function Reader(const AName: string; const AInclude: Boolean): TLineReader;
  public
    constructor Create(const AScope: TLWPTAnalysisScope;
      const AMaxItems: Integer); reintroduce;
    destructor Destroy; override;
    function Find(const APath: string): TLWPTLintSource;
    procedure FollowIncludes(const AFragments: TFPList);
    { The source that an include directive in ACurrent names, or nil. }
    function FindInclude(const ACurrent, APath: string): TLWPTLintSource;
    function IncludePath(const ACurrent, APath: string): string;
    function FindSourceFile(const AName: string): TLineReader; override;
    function FindIncludeFile(const AName: string): TLineReader; override;
  end;

  TLWPTLintScanner = class(TPascalScanner)
  protected
    function HandleDirective(const AText: TLWPTLintSourceString): TToken; override;
    procedure HandleIncludeFile(AParam: TLWPTLintSourceString); override;
    procedure HandleResource(AParam: TLWPTLintSourceString); override;
    function HandleMacro(AIndex: Integer): TToken; override;
  public
    procedure AddParameters;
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
    FModule: TLWPTLintModule;
    FSource: TLWPTLintSource;
    FPositions: TObjectList;
    FTypePositions: TStringList;
    FActive: TLWPTActiveTokens;
    FScanner: TLWPTLintScanner;
    function TypePosition(const AFilename: string; const ALine, AColumn: Integer;
      const ARegister: Boolean): TLWPTLintPosition;
    function Position(const AElement: TPasElement): TLWPTLintPosition;
    procedure Visit(AElement: TPasElement; AArgument: Pointer);
    procedure Connect;
    function NewScanner(const AIncludeDepth: Integer): TLWPTLintScanner;
    procedure ReadTokens;
    procedure SaveOriginalTypes;
    function OriginalMessage(const AMessage, AFilename: string; const ALine: Integer): string;
  public
    constructor Create(const AModule: TLWPTLintModule);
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

{ What an include directive names, or '' for any other token. FPC takes
  "$ I" with a space as a comment. }
function IncludedName(const AToken: TLWPTPascalToken): string;
var
  Directive: TLWPTPascalDirective;
begin
  Directive := ParsePascalDirective(AToken);
  if not Directive.IsInclude or (AToken.Text[Pos('$', AToken.Text) + 1] <= ' ') then Exit('');
  Result := PascalIncludeName(Directive.Operand);
end;

constructor TLWPTLintInputs.Create(const AScope: TLWPTAnalysisScope;
  const AMaxItems: Integer);
var
  Entry: TLWPTAnalysisFile;
  Input: TLWPTLintSource;
begin
  inherited Create;
  FMaxItems := AMaxItems;
  FRoot := AScope.Root;
  FProjects := AScope.Projects;
  FLive := TFPList.Create;
  FOpened := TFPList.Create;
  FModules := TObjectList.Create(True);
  FSources := TStringList.Create;
  FSources.OwnsObjects := True;
  FSources.UseLocale := False;
  {$IFDEF UNIX}
  FSources.CaseSensitive := True;
  {$ENDIF}
  FSources.Sorted := True;
  for Entry in AScope.Files do
  begin
    Input := TLWPTLintSource.Create(Self, Entry.RootRelativePath);
    Input.Info := Entry;
    FSources.AddObject(Entry.RootRelativePath, Input);
  end;
end;

destructor TLWPTLintInputs.Destroy;
begin
  FModules.Free;
  FSources.Free;
  FOpened.Free;
  FLive.Free;
  inherited Destroy;
end;

{ Rules mostly read the files in order, each one once. So keep the parts that
  were built first: they serve the next round, and the last one is done. }
procedure TLWPTLintInputs.MakeRoom(const APath: string);
var
  Path: string;
  I: Integer;
  Part: TLWPTLintEntries;
begin
  for I := FLive.Count - 1 downto 0 do
  begin
    Part := TLWPTLintEntries(FLive[I]);
    if Part.FUsers > 0 then Continue;
    Part.Release;
    Dec(FItems, Part.FCount);
    Part.FCount := 0;
    Part.FBuilt := False;
    FLive.Delete(I);
    if FItems <= FMaxItems then Exit;
  end;
  { Excluding an include file would only make its module fail. }
  if FModulePath <> '' then Path := FModulePath
  else Path := APath;
  raise ELWPTLintError.CreateFmt('%s: lint syntax item budget exceeded, a module with its '
    + 'includes and the files that a rule loops over at the same time can have %d tokens and tree '
    + 'entries: select other files or exclude this module from [analysis]', [Path, FMaxItems]);
end;

procedure TLWPTLintInputs.SpendReading(const AFiles: Integer; const ABytes: Int64);
begin
  Spend(AFiles + ABytes div LintBytesPerItem);
end;

procedure TLWPTLintInputs.Spend(const AItems: Int64);
begin
  Inc(FBuiltItems, AItems);
  if FBuiltItems > Int64(FMaxItems) * LintMaxRebuilds then
    raise ELWPTLintError.Create('lint syntax work budget exceeded, too many files had to be read '
      + 'again: select fewer files or loop over files less often (an include with code costs one '
      + 'loop over all of the modules that share it)');
end;

procedure TLWPTLintInputs.CloseSources;
var
  I: Integer;
begin
  for I := 0 to FOpened.Count - 1 do TLWPTLintSource(FOpened[I]).Close;
  FOpened.Clear;
end;

constructor TLWPTLintEntries.Create(const AInputs: TLWPTLintInputs; const APath: string);
begin
  inherited Create;
  FPath := APath;
  FInputs := AInputs;
end;

procedure TLWPTLintEntries.Charge;
begin
  Inc(FCount);
  Inc(FInputs.FItems);
  FInputs.Spend(1);
  if FInputs.FItems > FInputs.FMaxItems then FInputs.MakeRoom(FPath);
end;

procedure TLWPTLintEntries.Open;
begin
  Inc(FUsers);
  if FBuilt then Exit;
  FBuilt := True;
  FInputs.FLive.Add(Self);
  Build(FBuiltCount = 0);
  if (FBuiltCount <> 0) and (FBuiltCount <> FCount) then
    raise ELWPTLintError.Create(FPath + ': this file or an include changed while lint was running');
  FBuiltCount := FCount;
end;

procedure TLWPTLintEntries.Close;
begin
  Dec(FUsers);
end;

function TLWPTLintEntries.Nodes(const AFile: TLWPTLintFile): TFPList;
begin
  Result := nil;
end;

{ The parser opens only the includes of active branches. Mark the ones that
  the modules name in other branches as well. Open a file that nobody
  selected only while a selected fragment still has no module. }
procedure TLWPTLintInputs.FollowIncludes(const AFragments: TFPList);
var
  Reached: TFPList;
  Source, Fragment: TLWPTLintSource;
  I: Integer;

  function Missing: Boolean;
  var
    J: Integer;
  begin
    for J := 0 to AFragments.Count - 1 do
      if not TLWPTLintSource(AFragments[J]).Included then Exit(True);
    Result := False;
  end;

begin
  Reached := TFPList.Create;
  try
    for I := 0 to FModules.Count - 1 do Reached.Add(TLWPTLintModule(FModules[I]).FSource);
    I := 0;
    while (I < Reached.Count) and Missing do
    begin
      Source := TLWPTLintSource(Reached[I]);
      Inc(I);
      if not Source.HasFragments then
      begin
        Source.Open;
        Source.Close;
      end;
      for Fragment in Source.Fragments do
      begin
        if Fragment.Followed then Continue;
        Fragment.Followed := True;
        Fragment.Included := True;
        Reached.Add(Fragment);
      end;
    end;
  finally
    Reached.Free;
  end;
end;

function TLWPTLintInputs.Find(const APath: string): TLWPTLintSource;
var
  I: Integer;
begin
  I := FSources.IndexOf(APath);
  if I < 0 then Exit(nil);
  Result := TLWPTLintSource(FSources.Objects[I]);
end;

procedure TLWPTLintInputs.ReadBytes(const ASource: TLWPTLintSource);
begin
  if ASource.HasBytes then Exit;
  ASource.HasBytes := True;
  ASource.Bytes := ReadLintInput(FRoot, ASource.Info.AbsolutePath,
    ASource.Info.RootRelativePath, LintMaxFileBytes);
  Inc(FBytes, Length(ASource.Bytes));
  if FBytes > LintMaxSourceBytes then
    raise ELWPTLintError.Create('lint source byte budget exceeded');
end;

destructor TLWPTLintSource.Destroy;
begin
  Release;
  Selected.Free;
  inherited Destroy;
end;

procedure TLWPTLintSource.Build(const AFirst: Boolean);
var
  Search: PLWPTProjectSearch;
  Includes: TLWPTProjectIncludes;
  Token: TLWPTPascalToken;
  Name: string;
  Fragment: TLWPTLintSource;
begin
  FInputs.ReadBytes(Self);
  FInputs.SpendReading(1, Length(Bytes));
  Search := @FInputs.FProjects[Info.ProjectIndex].Search;
  Includes := TLWPTProjectIncludes.Create(FInputs.FRoot, Search^.IncludeDirectories);
  try
    Tokens := TokenizePascal(Bytes, Info.RootRelativePath,
      False, False, Includes.Read, nil, @Search^.Comments);
    { It read these to find out where comments end. }
    FInputs.SpendReading(Includes.Reads, Includes.Bytes);
  finally
    Includes.Free;
  end;
  for Token in Tokens do
  begin
    Charge;
    if Token.Kind <> ptDirective then HasCode := True
    else if AFirst then
    begin
      Name := IncludedName(Token);
      if Name = '' then Continue;
      Fragment := FInputs.FindInclude(FPath, Name);
      if Fragment = nil then Continue;
      SetLength(Fragments, Length(Fragments) + 1);
      Fragments[High(Fragments)] := Fragment;
    end;
  end;
  HasFragments := True;
  AdaptSyntax;
  if Selected = nil then Exit;
  AddTokens;
  Selected.TokenCount := Selected.Tokens.Count;
  Selected.DirectiveCount := Selected.Directives.Count;
end;

procedure TLWPTLintSource.Release;
begin
  Tokens := nil;
  ParserBytes := '';
  Renamed := nil;
  Replaced := nil;
  Initialised := nil;
  if Selected = nil then Exit;
  FreeAndNil(Selected.Directives);
  FreeLintItems(Selected.Tokens);
end;

procedure TLWPTLintSource.AddTokens;
var
  Token: TLWPTPascalToken;
  Item, Previous: TLWPTLintItem;
begin
  Selected.Tokens := TFPList.Create;
  Selected.Directives := TFPList.Create;
  Previous := nil;
  for Token in Tokens do
  begin
    Item := TLWPTLintItem.Create;
    Selected.Tokens.Add(Item);
    Item.Owner := Selected;
    Item.Kind := TokenNames[Token.Kind];
    Item.Category := 'token';
    Item.Name := Token.Text;
    Item.Text := Copy(Bytes, Token.Offset + 1, Token.Length);
    Item.Line := Token.Line;
    Item.Column := Token.Column;
    if Token.Kind = ptDirective then
    begin
      Item.Name := LowerCase(ParsePascalDirective(Token).Name);
      Selected.Directives.Add(Item);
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
  Input.Open;
  FOpened.Add(Input);
  { The scanner reads the whole source, also when its tokens are in memory. }
  SpendReading(1, Length(Input.Bytes));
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

function TLWPTLintInputs.FindInclude(const ACurrent, APath: string): TLWPTLintSource;
var
  Origin: TLWPTLintSource;
  Project: TLWPTAnalysisProject;
  Path, Dir: string;

  function InDirectory(const ADirectory: string): TLWPTLintSource;
  var
    Full, Spelling: string;
    {$IFDEF UNIX}
    Separators: set of Char;
    {$ENDIF}
  begin
    { The origin came from the filesystem. Expand just the include
      relative to it using native separators. Manifest paths outside this
      call must use the same normalisation as install and health. }
    Result := nil;
    for Spelling in IncludeSpellings(Path) do
    begin
      {$IFDEF UNIX}
      Separators := AllowDirectorySeparators;
      AllowDirectorySeparators := ['/'];
      try
        Full := ResolveStoragePath(ADirectory, Spelling);
      finally
        AllowDirectorySeparators := Separators;
      end;
      {$ELSE}
      Full := ResolveStoragePath(ADirectory, Spelling);
      {$ENDIF}
      Result := Find(ProjectRelativePath(FRoot, Full));
      if Result <> nil then Exit;
    end;
  end;

begin
  Origin := Find(ACurrent);
  Result := nil;
  if Origin = nil then Exit;
  Project := FProjects[Origin.Info.ProjectIndex];
  { FPC tries one spelling along its whole search path before the next one. }
  for Path in IncludeNames(EffectiveIncludeName(ACurrent, APath)) do
  begin
    if not SameText(ExtractFileExt(Path), INCLUDE_EXTENSION)
      or (Path[1] in ['/', '\', '~']) or (Pos(':', Path) <> 0) then Continue;
    Result := InDirectory(Copy(Origin.Info.AbsolutePath, 1,
      LastDelimiter(PathDelim, Origin.Info.AbsolutePath)));
    if Result <> nil then Exit;
    for Dir in Project.Search.IncludeDirectories do
    begin
      Result := InDirectory(Dir);
      if Result <> nil then Exit;
    end;
  end;
end;

function TLWPTLintInputs.IncludePath(const ACurrent, APath: string): string;
var
  Candidate: TLWPTLintSource;
begin
  Candidate := FindInclude(ACurrent, PascalIncludeName(Trim(APath)));
  if Candidate = nil then
    raise ELWPTLintError.CreateFmt('%s: include "%s" is not an in-scope .inc file',
      [ACurrent, APath]);
  Result := Candidate.Info.RootRelativePath;
end;

{ The scanner of FCL ends the name of a directive only at a space. FPC also
  reads a tab or a line end there, skips further blanks, and reads
  "$I'name.inc'". }
function TLWPTLintScanner.HandleDirective(const AText: TLWPTLintSourceString): TToken;
var
  Token: TLWPTPascalToken;
  Text: TLWPTLintSourceString;
  I: Integer;
begin
  Token := Default(TLWPTPascalToken);
  Token.Kind := ptDirective;
  Token.Text := '{' + AText + '}';
  Text := AText;
  if IncludedName(Token) <> '' then
    Text := '$I ' + ParsePascalDirective(Token).Operand
  else
    for I := 2 to Length(Text) do
      if Text[I] <= ' ' then
      begin
        Text[I] := ' ';
        while (I < Length(Text)) and (Text[I + 1] <= ' ') do Delete(Text, I + 1, 1);
        Break;
      end;
  Result := inherited HandleDirective(Text);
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

{ The parser of FPC 3.2 refuses "A: procedure = nil", and takes the same type
  with an empty parameter list. Put that list between the keyword and "=" the
  way the scanner expands a macro, so no position moves. }
procedure TLWPTLintScanner.AddParameters;
const
  { Not a name, so no source can use the macro. Expanding it already reads
    its first token. }
  MacroName = '()';
  MacroText = ',()';
var
  Source: TLWPTLintSource;
  Index: Integer;
begin
  Source := TLWPTLintInputs(FileResolver).Find(CurFilename);
  if Source = nil then Exit;
  Index := Source.TokenIndex('', CurTokenPos.Row, CurTokenPos.Column);
  if (Index < 0) or not Source.Initialised[Index] then Exit;
  AddMacro(MacroName, MacroText, True);
  inherited HandleMacro(Macros.IndexOf(MacroName));
end;

procedure TLWPTLintSource.Rename(const AIndex: Integer; const ARenamed: Boolean);
var
  Start: Integer;
begin
  Renamed[AIndex] := ARenamed;
  if ARenamed then HasRenamed := True;
  Start := Tokens[AIndex].Offset + 1;
  if Bytes[Start] = '&' then Inc(Start);
  if ARenamed then ParserBytes[Start] := StandInLetter
  else ParserBytes[Start] := Bytes[Start];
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

{ '' gives the token its own text back. }
procedure TLWPTLintSource.ReplaceDirective(const AIndex: Integer; const AText: string);
var
  I, Start: Integer;
begin
  Replaced[AIndex] := AText <> '';
  Start := Tokens[AIndex].Offset;
  for I := 1 to Tokens[AIndex].Length do
    if not Replaced[AIndex] then ParserBytes[Start + I] := Bytes[Start + I]
    else if I <= Length(AText) then ParserBytes[Start + I] := AText[I]
    else ParserBytes[Start + I] := ' ';
end;

{ A source file can be included by several modules, each with its own active
  tokens. Leave it as it was for the next one. }
destructor TLWPTActiveTokens.Destroy;
var
  I: Integer;
begin
  for I := 0 to FCount - 1 do
    with FItems[I] do
    begin
      if Source.Renamed[Index] then Source.Rename(Index, False);
      if Source.Replaced[Index] then Source.ReplaceDirective(Index, '');
      Source.Initialised[Index] := False;
      Source.HasRenamed := False;
    end;
  inherited Destroy;
end;

procedure TLWPTActiveTokens.Add(const AToken: TLWPTActiveToken);
begin
  if FCount = Length(FItems) then SetLength(FItems, 2 * FCount + 256);
  FItems[FCount] := AToken;
  Inc(FCount);
end;

function TLWPTActiveTokens.Kind(const AItem: Integer): TLWPTPascalTokenKind;
begin
  Result := FItems[AItem].Source.Tokens[FItems[AItem].Index].Kind;
end;

function TLWPTActiveTokens.WordAt(const AItem: Integer): string;
begin
  if (AItem < 0) or (AItem >= FCount) or (Kind(AItem) = ptString) then Exit('');
  Result := LowerCase(FItems[AItem].Source.Tokens[FItems[AItem].Index].Text);
end;

{ An identifier, or a word that FPC reserves in no mode this parser reads. }
function TLWPTActiveTokens.NameAt(const AItem: Integer): Boolean;
const
  ModeWords: array[0..9] of string = ('as', 'class', 'except', 'finalization',
    'finally', 'initialization', 'is', 'property', 'raise', 'try');
var
  Reserved: string;
begin
  if (AItem < 0) or (AItem >= FCount) then Exit(False);
  if Kind(AItem) = ptIdentifier then Exit(True);
  if (Kind(AItem) <> ptKeyword) or PascalReservedWord(WordAt(AItem)) then Exit(False);
  for Reserved in ModeWords do
    if WordAt(AItem) = Reserved then Exit(False);
  Result := True;
end;

function TLWPTActiveTokens.LiteralAt(const AItem: Integer): Boolean;
begin
  Result := (AItem >= 0) and (AItem < FCount) and (Kind(AItem) in [ptNumber, ptString]);
end;

{ Tell "operator := (A: T) R: T" from an expression that starts with a
  variable of that name. Only a declaration names or types a result after
  the parentheses. }
function TLWPTActiveTokens.OperatorDeclaration(AItem: Integer): Boolean;
var
  Depth: Integer;
begin
  if NameAt(AItem + 1) then Exit(True);
  { "class operator +" declares one, and "class Operator: T" is a field. }
  if WordAt(AItem - 1) = 'class' then
    Exit((WordAt(AItem + 1) <> ':') and (WordAt(AItem + 1) <> ','));
  Inc(AItem, 2);
  if WordAt(AItem) <> '(' then Exit(False);
  Depth := 0;
  repeat
    if WordAt(AItem) = '(' then Inc(Depth)
    else if WordAt(AItem) = ')' then Dec(Depth);
    Inc(AItem);
  until (AItem >= FCount) or (Depth = 0);
  Result := NameAt(AItem) or (WordAt(AItem) = ':');
end;

{ "inline;" ends a routine heading or one of its directives. It is a call
  inside a body or in the initialization section, and a parameter in
  "(out Inline; B: Byte)". }
function TLWPTActiveTokens.RoutineDirective(AItem: Integer): Boolean;
var
  Depth: Integer;
begin
  Dec(AItem);
  if (WordAt(AItem) <> ';') and (WordAt(AItem) <> ')') and not NameAt(AItem) then
    Exit(False);
  Depth := 0;
  if WordAt(AItem) = ')' then Inc(Depth);
  repeat
    Dec(AItem);
    if WordAt(AItem) = ')' then Inc(Depth)
    else if WordAt(AItem) = '(' then Dec(Depth);
    if Depth < 0 then Exit(False);
    if (WordAt(AItem) = 'procedure') or (WordAt(AItem) = 'function')
      or (WordAt(AItem) = 'constructor') or (WordAt(AItem) = 'destructor')
      or (WordAt(AItem) = 'operator') and OperatorDeclaration(AItem) then Exit(True);
  until (AItem < 0) or (WordAt(AItem) = 'begin') or (WordAt(AItem) = 'end')
    or (WordAt(AItem) = 'initialization') or (WordAt(AItem) = 'finalization');
  Result := False;
end;

{ "read absolute write absolute" and "A: T absolute inline": the word
  before asks for a name, unless it is itself the type after a colon. }
function TLWPTActiveTokens.NameExpected(const AItem: Integer): Boolean;
var
  Previous: string;
begin
  Previous := WordAt(AItem - 1);
  Result := ((Previous = 'read') or (Previous = 'write') or (Previous = 'stored')
    or (Previous = 'default') or (Previous = 'implements') or (Previous = 'absolute'))
    and (WordAt(AItem - 2) <> ':');
end;

function TLWPTActiveTokens.UsedAsName(const AItem: Integer): Boolean;
var
  Previous, Next, Text: string;

  function EndsType: Boolean;
  begin
    Result := NameAt(AItem - 1) or LiteralAt(AItem - 1)
      or (Previous = 'string') or (Previous = 'file') or (Previous = 'object')
      or (Previous = 'end') or (Previous = '>') or (Previous = '>>')
      or (Previous = ']') or (Previous = ')');
  end;

begin
  Text := WordAt(AItem);
  if not (Kind(AItem) in [ptIdentifier, ptKeyword]) then Exit(False);
  Previous := WordAt(AItem - 1);
  Next := WordAt(AItem + 1);
  Result := False;
  { After a dot only "Demo.specialize TBox<T>" is syntax. A property also
    reads "Demo.Specialize write Demo.Value". }
  if (Previous = '.') and ((Text = 'constref') or (Text = 'generic')
    or (Text = 'on') or (Text = 'operator') or (Text = 'specialize')
    and ((Next = 'write') or (Next = 'stored') or (Next = 'default')
    or (Next = 'nodefault')) and (WordAt(AItem + 2) <> '<')) then Exit(True);
  if (Text = 'constref') or (Text = 'specialize') or (Text = 'on') then
    { constref A: T, specialize T<U>, on E: T do }
    Result := NameExpected(AItem) or not NameAt(AItem + 1)
  else if Text = 'generic' then
    Result := NameExpected(AItem) or not NameAt(AItem + 1) and (Next <> 'procedure')
      and (Next <> 'function') and (Next <> 'class')
  else if Text = 'absolute' then
    { var A: T absolute B, or a number or string as the address }
    Result := NameExpected(AItem) or not EndsType
      or not (NameAt(AItem + 1) or LiteralAt(AItem + 1))
  else if Text = 'inline' then
    Result := NameExpected(AItem) or (Next <> ';') or not RoutineDirective(AItem)
  else if Text = 'operator' then
    Result := NameExpected(AItem) or not OperatorDeclaration(AItem)
  else if (Text = 'cvar') or (Text = 'export') or (Text = 'external') or (Text = 'far')
    or (Text = 'public') or (Text = 'weakexternal') then
    { The parser reads these as modifiers of the variable before them. }
    Result := (Next = ':') or (Next = ',');
end;

{ A directive that the FCL parser of some FPC version refuses. None of them
  shows in the syntax tree. }
function TLWPTActiveTokens.UnreadDirective(const AItem: Integer): Boolean;
const
  Directives: array[0..9] of string = ('cppdecl', 'interrupt', 'iocheck', 'local', 'near',
    'noinline', 'nostackframe', 'rtlproc', 'softfloat', 'winapi');
  { "message Near" and "external Lib name Local" name a constant. }
  Operands: array[0..4] of string = ('dispid', 'external', 'index', 'message', 'name');
var
  Previous, Text: string;
begin
  Result := False;
  if WordAt(AItem + 1) <> ';' then Exit;
  Previous := WordAt(AItem - 1);
  for Text in Operands do
    if Previous = Text then Exit;
  if NameExpected(AItem) then Exit;
  { The parsers read "inline" only after a semicolon. }
  if (WordAt(AItem) = 'inline') and (Previous <> ';') then
    Exit(RoutineDirective(AItem));
  for Text in Directives do
    if WordAt(AItem) = Text then Exit(RoutineDirective(AItem));
end;

{ Change what the parser reads where it would refuse valid Pascal. }
procedure TLWPTActiveTokens.Adapt;
const
  { Every parser version reads these two after a routine heading. FCL 3.2
    reads no "far" after a procedural type and no second one. }
  LongDirective = 'cdecl';
  ShortDirective = 'far';
var
  I: Integer;
begin
  for I := 0 to FCount - 1 do
    with FItems[I] do
      if UsedAsName(I) then Source.Rename(Index, True)
      else if UnreadDirective(I) then
      begin
        { "cdecl noinline;" has no semicolon between them. }
        if WordAt(I - 1) <> ';' then Source.ReplaceDirective(Index, ' ')
        else if Source.Tokens[Index].Length < Length(LongDirective) then
          Source.ReplaceDirective(Index, ShortDirective)
        else
          Source.ReplaceDirective(Index, LongDirective);
      end
      { In "array of procedure =", FCL 3.2 steps back too far for this. }
      else if (WordAt(I) = 'procedure') and (WordAt(I + 1) = '=')
        and (WordAt(I - 1) <> 'of') then
        Source.Initialised[Index] := True;
end;

{ The original name in the module's heading, with its dots, or '' without a
  heading. }
function TLWPTActiveTokens.ModuleName: string;
var
  I: Integer;
begin
  Result := '';
  if (WordAt(0) <> 'unit') and (WordAt(0) <> 'program') and (WordAt(0) <> 'library')
    and (WordAt(0) <> 'package') then Exit;
  I := 1;
  while NameAt(I) or (WordAt(I) = '.') do
  begin
    Result := Result + FItems[I].Source.OriginalName(FItems[I].Index);
    Inc(I);
  end;
end;

function TLWPTActiveTokens.Item(const AItem: Integer): TLWPTActiveToken;
begin
  Result := FItems[AItem];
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
  SetLength(Renamed, Length(Tokens));
  SetLength(Replaced, Length(Tokens));
  SetLength(Initialised, Length(Tokens));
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
    if (Tokens[I].Kind = ptString) and Tokens[I].Multiline then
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
    and not (HasRenamed and (Pos(StandInLetter, AName) <> 0)) then Exit;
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

  { Step over type parameters. AdaptSyntax blanked them, or the parser read
    them and left them out of the name. }
  function SkipParameters(AIndex: Integer): Integer;
  var
    Depth: Integer;
  begin
    Result := AIndex;
    if (AIndex >= Length(Tokens)) or (Tokens[AIndex].Text <> '<')
      or (Copy(Rest, 1, 1) = '<') then Exit;
    Depth := 0;
    repeat
      if Tokens[Result].Text = '<' then Inc(Depth)
      else if Tokens[Result].Text = '>' then Dec(Depth)
      else if Tokens[Result].Text = '>>' then Dec(Depth, 2);
      Inc(Result);
    until (Result >= Length(Tokens)) or (Depth <= 0);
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
      I := SkipParameters(I + 1);
    end;
    if (First < Last) and (Tokens[First].Text = ';') then Break;
  end;
  Result := AName;
end;

constructor TLWPTLintTree.Create(const AModule: TLWPTLintModule);
begin
  inherited Create;
  FModule := AModule;
  FInputs := AModule.FInputs;
  FSource := AModule.FSource;
  FPositions := TObjectList.Create(True);
  FActive := TLWPTActiveTokens.Create;
  FTypePositions := TStringList.Create;
  FTypePositions.OwnsObjects := True;
  FTypePositions.UseLocale := False;
  FTypePositions.CaseSensitive := True;
  FTypePositions.Sorted := True;
end;

destructor TLWPTLintTree.Destroy;
begin
  FActive.Free;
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
    FModule.Charge;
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
  { The parser creates this type when it has read just the keyword. }
  if Result.ClassType = TPasProcedureType then FScanner.AddParameters;
  if Result is TPasUnresolvedTypeRef then
  begin
    if (Copy(AName, 1, 1) = StandInLetter) and (Pos('.', AName) = 0) then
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
  Item.Owner := Source.Selected;
  FModule.Add(Item);
  PosInfo.Item := Item;
  PosInfo.Parent := AElement.Parent;
  Classify(AElement, Item);
  if (Item.Category = 'module') and (Pos(StandInLetter, Item.Name) <> 0)
    and (FActive.ModuleName <> '') then Item.Name := FActive.ModuleName;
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
    if Source.Renamed[Index] and SameText(Item.Name, Source.ParserName(Index)) then
      Item.Name := Source.OriginalName(Index)
    else if Source.HasRenamed and (Pos('.', Item.Name) <> 0) and (Pos(StandInLetter, Item.Name) <> 0)
      and (Item.Category = 'declaration') then
      Item.Name := Source.DottedName(Item.Name, Item.Line, PosInfo.Column);
  end;
  { A type reference is located after its name, perhaps on another line. }
  if (Item.Category = 'type') and (PosInfo.OriginalType <> '')
    and (Pos(StandInLetter, Item.Name) <> 0) then Item.Name := PosInfo.OriginalType;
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

function TLWPTLintTree.NewScanner(const AIncludeDepth: Integer): TLWPTLintScanner;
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
    Result.MaxIncludeStackDepth := AIncludeDepth;
  except
    Result.Free;
    raise;
  end;
end;

{ Guard recursive parser calls using the active token stream. Lexical
  tokens contain every conditional arm, including inactive openings.
  Use the same resolver, expansion limits and defines on both passes.
  Then name the words this module uses as names. }
procedure TLWPTLintTree.ReadTokens;
var
  Scanner: TLWPTLintScanner;
  Token: TToken;
  Depth, Prefixes, Includes, Expanded: Integer;
  Active: TLWPTActiveToken;
begin
  Depth := 0;
  Prefixes := 0;
  Includes := FInputs.FIncludes;
  Expanded := FInputs.FExpanded;
  Scanner := NewScanner(LintMaxIncludeDepth);
  try
    Scanner.OpenFile(FSource.Info.RootRelativePath);
    repeat
      Token := Scanner.FetchToken;
      case Token of
        tkComment, tkWhitespace, tkLineEnding, tkTab: Continue;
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
      if Token <> tkEOF then
      begin
        Active.Source := FInputs.Find(Scanner.CurFilename);
        if Active.Source = nil then raise ELWPTLintError.Create('missing token source');
        Active.Line := Scanner.CurTokenPos.Row;
        Active.Column := Scanner.CurTokenPos.Column;
        Active.Index := Active.Source.TokenIndex('', Active.Line, Active.Column);
        { A multi-line string is located on its last line. }
        if Active.Index < 0 then
          Active.Index := Active.Source.FirstToken(Active.Line, Active.Column) - 1;
        if Active.Index < 0 then
          raise ELWPTLintError.Create(Scanner.CurFilename + ': missing token spelling');
        FActive.Add(Active);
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
  FActive.Adapt;
  SaveOriginalTypes;
end;

{ FCL locates a type at the token after it. }
procedure TLWPTLintTree.SaveOriginalTypes;
var
  I: Integer;
  Name: string;
  Active, Following: TLWPTActiveToken;
  Position: TLWPTLintPosition;
begin
  for I := 0 to FActive.Count - 2 do
  begin
    Active := FActive.Item(I);
    if not Active.Source.Renamed[Active.Index] then Continue;
    Name := Active.Source.OriginalName(Active.Index);
    Following := FActive.Item(I + 1);
    Position := TypePosition(Following.Source.Info.RootRelativePath, Following.Line,
      Following.Column, True);
    if (Position.OriginalType <> '') and not SameText(Position.OriginalType, Name) then
      raise ELWPTLintError.Create(Following.Source.Info.RootRelativePath
        + ': ambiguous conditional type spelling');
    Position.OriginalType := Name;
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
    begin
      Result := StringReplace(Result, '"Identifier ' + Source.ParserName(Index) + '"',
        '"Identifier ' + Source.OriginalName(Index) + '"', []);
      Result := StringReplace(Result, '"' + Source.ParserName(Index) + '"',
        '"' + Source.OriginalName(Index) + '"', []);
    end;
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
  ReadTokens;
  { ReadTokens applied the include limit. AddParameters needs one level more. }
  Scanner := NewScanner(LintMaxIncludeDepth + 1);
  FScanner := Scanner;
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

constructor TLWPTLintModule.Create(const AInputs: TLWPTLintInputs;
  const ASource: TLWPTLintSource);
begin
  inherited Create(AInputs, ASource.FPath);
  FSource := ASource;
end;

destructor TLWPTLintModule.Destroy;
begin
  Release;
  inherited Destroy;
end;

procedure TLWPTLintModule.Add(const AItem: TLWPTLintItem);
begin
  if (FLast > High(FFileNodes)) or (FFileNodes[FLast].Owner <> AItem.Owner) then
  begin
    FLast := 0;
    while (FLast <= High(FFileNodes)) and (FFileNodes[FLast].Owner <> AItem.Owner) do Inc(FLast);
    if FLast > High(FFileNodes) then
    begin
      SetLength(FFileNodes, FLast + 1);
      FFileNodes[FLast].Owner := AItem.Owner;
      FFileNodes[FLast].Nodes := TFPList.Create;
    end;
  end;
  FFileNodes[FLast].Nodes.Add(AItem);
end;

function TLWPTLintModule.Nodes(const AFile: TLWPTLintFile): TFPList;
var
  I: Integer;
begin
  for I := 0 to High(FFileNodes) do
    if FFileNodes[I].Owner = AFile then Exit(FFileNodes[I].Nodes);
  Result := nil;
end;

procedure TLWPTLintModule.Build(const AFirst: Boolean);
var
  Tree: TLWPTLintTree;
  Includes, Expanded, I: Integer;
begin
  Includes := FInputs.FIncludes;
  Expanded := FInputs.FExpanded;
  if not AFirst then
  begin
    { The first time counted against the expansion budget of the run. }
    FInputs.FIncludes := 0;
    FInputs.FExpanded := 0;
  end;
  FInputs.FModulePath := FPath;
  try
    Tree := TLWPTLintTree.Create(Self);
    try
      Tree.Parse;
    finally
      Tree.Free;
    end;
  finally
    FInputs.CloseSources;
    FInputs.FModulePath := '';
  end;
  if AFirst then
    for I := 0 to High(FFileNodes) do
    begin
      Inc(FFileNodes[I].Owner.NodeCount, FFileNodes[I].Nodes.Count);
      FFileNodes[I].Owner.NodeParts.Add(Self);
    end
  else
  begin
    FInputs.FIncludes := Includes;
    FInputs.FExpanded := Expanded;
  end;
end;

procedure TLWPTLintModule.Release;
var
  I: Integer;
begin
  for I := 0 to High(FFileNodes) do FreeLintItems(FFileNodes[I].Nodes);
  FFileNodes := nil;
end;

constructor TLWPTLintSnapshot.Create(const AScope: TLWPTAnalysisScope;
  const ASelected: TLWPTAnalysisFileArray; const AMaxItems: Integer);
var
  Inputs: TLWPTLintInputs;
  Source: TLWPTLintSource;
  Part: TLWPTLintPart;
  Entry: TLWPTAnalysisFile;
  Fragments: TFPList;
  I: Integer;

  function IsInclude: Boolean;
  begin
    Result := SameText(ExtractFileExt(Entry.RootRelativePath), INCLUDE_EXTENSION);
  end;

begin
  inherited Create;
  if Length(ASelected) > LintMaxFiles then
    raise ELWPTLintError.Create('lint file count budget exceeded');
  FFiles := TFPList.Create;
  Inputs := TLWPTLintInputs.Create(AScope, AMaxItems);
  FInputs := Inputs;
  { Choose every owner before opening the first module. }
  for Entry in ASelected do
  begin
    Source := Inputs.Find(Entry.RootRelativePath);
    if (Source = nil) or (Source.Selected <> nil) then
      raise ELWPTLintError.Create(Entry.RootRelativePath + ': inconsistent analysis scope');
    Source.Selected := TLWPTLintFile.Create(Entry);
    Source.Selected.TokenPart := Source;
    FFiles.Add(Source.Selected);
    Inputs.ReadBytes(Source);
  end;
  for Entry in ASelected do
  begin
    Part := Inputs.Find(Entry.RootRelativePath);
    if not IsInclude then
    begin
      Part := TLWPTLintModule.Create(Inputs, TLWPTLintSource(Part));
      Inputs.FModules.Add(Part);
    end;
    Part.Open;
    Part.Close;
  end;
  Fragments := TFPList.Create;
  try
    for Entry in ASelected do
    begin
      Source := Inputs.Find(Entry.RootRelativePath);
      if IsInclude and Source.HasCode then Fragments.Add(Source);
    end;
    Inputs.FollowIncludes(Fragments);
    for I := 0 to Fragments.Count - 1 do
    begin
      Source := TLWPTLintSource(Fragments[I]);
      if not Source.Included then
        raise ELWPTLintError.Create(Source.Info.RootRelativePath
          + ': cannot parse an include fragment alone, select its including Pascal module too');
    end;
  finally
    Fragments.Free;
  end;
end;

destructor TLWPTLintSnapshot.Destroy;
begin
  FInputs.Free;
  FFiles.Free;
  inherited Destroy;
end;

end.

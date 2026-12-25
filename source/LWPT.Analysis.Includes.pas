{ LWPT.Analysis.Includes — the project files that an include directive can
  name when no compiler search is at hand. The formatter, lint, health and
  duplication read them only for the comment mode they set. }
unit LWPT.Analysis.Includes;

{$I Shared.inc}
{$J-}

interface

uses
  LWPT.Analysis.Pascal,
  LWPT.Core,
  LWPT.Manifest;

const
  MaxIncludeDepth = 32;

type
  TLWPTIncludeFrame = record
    Source: string;
    Conditional: Boolean;
  end;

  { How the project's compiles read a source: the directories they search
    for an include, as absolute paths, and the comment mode they start in. }
  TLWPTProjectSearch = record
    IncludeDirectories: TStringArray;
    Comments: TLWPTPascalCommentMode;
  end;
  PLWPTProjectSearch = ^TLWPTProjectSearch;

  { One reader per source: the size limit covers the whole include chain. }
  TLWPTProjectIncludes = class
  private
    FRoot: string;
    FDirectories: TStringArray;
    FBytes: Int64;
    FFrames: array[0..MaxIncludeDepth] of TLWPTIncludeFrame;
    function Search(const AName: string; out APath: string): TLWPTPascalIncludeResult;
    function FoundIn(const ADirectory, AName: string): string;
  public
    constructor Create(const ARoot: string; const ADirectories: TStringArray);
    function Read(const AFrom, AName: string; const ADepth: Integer;
      const AConditional: Boolean; out APath, AContents: string): TLWPTPascalIncludeResult;
  end;

{ What the generated configuration, the manifest and its compiler flags say.
  Compiles that disagree about the mode leave it uncertain. }
function DescribeProjectSearch(const AManifest: TManifest;
  const ARoot: string): TLWPTProjectSearch;
{ Analyse one project file, following its includes for the comment mode. }
function AnalyzeProjectSource(const AText, ASource, ARoot: string;
  const ASearch: TLWPTProjectSearch): TLWPTPascalDocument;

implementation

uses
  Classes,
  StrUtils,
  SysUtils,

  LWPT.BuildSession,
  LWPT.CompilerOptions,
  LWPT.DependencyGraph,
  LWPT.SourceSelection;

type
  TStringArray = LWPT.Core.TStringArray;

const
  MaxIncludeBytes = 16 * 1024 * 1024;

function DescribeProjectSearch(const AManifest: TManifest;
  const ARoot: string): TLWPTProjectSearch;
var
  Entry: TLWPTBuildEntry;
  Lines: TStringList;
  Configuration, Item: string;
  First: Boolean;

  procedure Add(const ADirectory: string);
  var
    Full, Known: string;
  begin
    if ADirectory = '' then Exit;
    Full := ResolveStoragePath(ARoot, ADirectory);
    for Known in Result.IncludeDirectories do
      if SameFileName(Known, Full) then Exit;
    SetLength(Result.IncludeDirectories, Length(Result.IncludeDirectories) + 1);
    Result.IncludeDirectories[High(Result.IncludeDirectories)] := Full;
  end;

  procedure AddOption(const AOption: string; var AComments: TLWPTPascalCommentMode);
  var
    Operand, Path: string;
    Paths: TStringArray;
    Unbounded: Boolean;
  begin
    if PascalCommentOption(AOption, AComments) then Exit;
    if Copy(AOption, 1, 3) = '-Fi' then Operand := Copy(AOption, 4, MaxInt)
    else if Copy(AOption, 1, 2) = '-I' then Operand := Copy(AOption, 3, MaxInt)
    else Exit;
    Paths := nil;
    Unbounded := False;
    AppendConfigurationPaths(ARoot, Operand, Paths, Unbounded);
    for Path in Paths do Add(Path);
  end;

  { The options of one compile, in the order of its command line. }
  procedure AddCompile(const AProfile: string; const AFlags: TStringArray);
  var
    Comments: TLWPTPascalCommentMode;
    Profile: TLWPTCompilerProfile;
    Option: string;
  begin
    Comments := Default(TLWPTPascalCommentMode);
    for Profile in AManifest.CompilerProfiles do
      if SameText(Profile.Name, IfThen(AProfile = '', AManifest.CompilerDefault, AProfile)) then
        for Option in Profile.Runnable.Args do AddOption(Option, Comments);
    for Option in Lines do AddOption(Trim(Option), Comments);
    for Option in AFlags do AddOption(Option, Comments);
    if First then Result.Comments := Comments
    else if (Comments.Flat <> Result.Comments.Flat)
      or (Comments.MixedEnds <> Result.Comments.MixedEnds) then
    begin
      Result.Comments.Flat := False;
      Result.Comments.MixedEnds := Comments.MixedEnds or Result.Comments.MixedEnds;
      Result.Comments.Uncertain := True;
    end;
    First := False;
  end;

begin
  Result := Default(TLWPTProjectSearch);
  First := True;
  for Item in AManifest.Units do Add(Item);
  Lines := TStringList.Create;
  try
    if CaptureInputFile(ARoot, ResolveCfgFile(AManifest), Configuration) <> 'missing' then
      Lines.Text := Configuration;
    for Entry in AManifest.BuildEntries do AddCompile(Entry.CompilerProfile, Entry.Flags);
    AddCompile('', AManifest.TestFlags);
  finally
    Lines.Free;
  end;
end;

function AnalyzeProjectSource(const AText, ASource, ARoot: string;
  const ASearch: TLWPTProjectSearch): TLWPTPascalDocument;
var
  Includes: TLWPTProjectIncludes;
begin
  Includes := TLWPTProjectIncludes.Create(ARoot, ASearch.IncludeDirectories);
  try
    Result := AnalyzePascal(AText, ASource, Includes.Read, @ASearch.Comments);
  finally
    Includes.Free;
  end;
end;

constructor TLWPTProjectIncludes.Create(const ARoot: string;
  const ADirectories: TStringArray);
begin
  inherited Create;
  FRoot := ARoot;
  FDirectories := ADirectories;
end;

function TLWPTProjectIncludes.FoundIn(const ADirectory, AName: string): string;
var
  Spelling: string;
begin
  for Spelling in IncludeSpellings(AName) do
  begin
    Result := ResolveStoragePath(ADirectory, Spelling);
    if InSourceRoot(FRoot, Result) and LongPathFileExists(Result) then Exit;
  end;
  Result := '';
end;

{ Compilations can order the directories differently. Several files with
  the name leave the mode open, unless they have the same content. }
function TLWPTProjectIncludes.Search(const AName: string;
  out APath: string): TLWPTPascalIncludeResult;
var
  Directory, Candidate, First, Other: string;
begin
  Result := irMissing;
  APath := '';
  First := '';
  Other := '';
  for Directory in FDirectories do
  begin
    Candidate := FoundIn(Directory, AName);
    if (Candidate = '') or SameFileName(Candidate, APath) then Continue;
    if APath = '' then
    begin
      APath := Candidate;
      Result := irRead;
      Continue;
    end;
    if ((First = '') and (ReadLocalSource(FRoot, APath, MaxIncludeBytes, First) <> lsrRead))
      or (ReadLocalSource(FRoot, Candidate, MaxIncludeBytes, Other) <> lsrRead)
      or (First <> Other) then Exit(irUnknown);
  end;
end;

function TLWPTProjectIncludes.Read(const AFrom, AName: string; const ADepth: Integer;
  const AConditional: Boolean; out APath, AContents: string): TLWPTPascalIncludeResult;
var
  Name, Full: string;
  I: Integer;
  Conditional, Adjacent: Boolean;
begin
  Result := irMissing;
  if not IsWellFormedTreePath(AName) then Exit;
  Name := EffectiveIncludeName(AFrom, AName);
  if Name = '' then Exit;
  { FPC tries one spelling along its whole search path before the next
    extension, beginning beside the file that has the directive. }
  for Name in IncludeNames(Name) do
  begin
    Full := FoundIn(ExtractFileDir(IncludeTrailingPathDelimiter(FRoot) + NativePath(AFrom)), Name);
    Adjacent := Full <> '';
    if Adjacent then Result := irRead else Result := Search(Name, Full);
    if Result <> irMissing then Break;
  end;
  if Result <> irRead then Exit;
  APath := ProjectRelativePath(FRoot, Full);
  { A guard can stop a recursive include. Follow each file once along
    such a cycle without guessing which branch the compiler takes.
    Only directives within the cycle count. A later, separate include
    must still be scanned in its own incoming mode. }
  FFrames[ADepth].Source := AFrom;
  FFrames[ADepth].Conditional := AConditional;
  Conditional := False;
  for I := ADepth downto 0 do
  begin
    Conditional := Conditional or FFrames[I].Conditional;
    if SameFileName(FFrames[I].Source, APath) then
    begin
      if Conditional then Exit(irMissing);
      raise ELWPTPascalAnalysisError.Create('include cycle: ' + APath);
    end;
  end;
  if ADepth = MaxIncludeDepth then
  begin
    if not IsLocalSource(FRoot, Full) then Exit(irMissing);
    raise ELWPTPascalAnalysisError.Create('include nesting limit exceeded');
  end;
  try
    case ReadLocalSource(FRoot, Full, MaxIncludeBytes - FBytes, AContents) of
      lsrNotLocal:
        { A linked file beside the source never sets the mode. }
        if Adjacent then Exit(irMissing) else Exit(irUnknown);
      lsrTooLarge:
        raise ELWPTPascalAnalysisError.Create('include size limit exceeded: ' + AName);
    end;
    Inc(FBytes, Length(AContents));
  except
    on E: EStreamError do
      raise ELWPTPascalAnalysisError.Create('cannot read include ' + APath + ': ' + E.Message);
  end;
end;

end.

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
    FReads: Integer;
    FBytes: Int64;
    FFrames: array[0..MaxModeIncludeDepth] of TLWPTIncludeFrame;
    function Search(const AName: string; out APath: string): TLWPTPascalIncludeResult;
    function FoundIn(const ADirectory, AName: string): string;
  public
    constructor Create(const ARoot: string; const ADirectories: TStringArray);
    function Read(const AFrom, AName: string; const ADepth: Integer;
      const AConditional: Boolean; out APath, AContents: string): TLWPTPascalIncludeResult;
    { The includes that were looked up, and the size of those found. }
    property Reads: Integer read FReads;
    property Bytes: Int64 read FBytes;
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

  LWPT.BuildRequest,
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
  Configuration, Contents, Item: string;
  First, Unknown: Boolean;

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

  procedure AddDirectories(const AOption: string);
  var
    Operand, Path: string;
    Paths: TStringArray;
    Unbounded: Boolean;
  begin
    if Copy(AOption, 1, 3) = '-Fi' then Operand := Copy(AOption, 4, MaxInt)
    else if Copy(AOption, 1, 2) = '-I' then Operand := Copy(AOption, 3, MaxInt)
    else Exit;
    Paths := nil;
    Unbounded := False;
    AppendConfigurationPaths(ARoot, Operand, Paths, Unbounded);
    for Path in Paths do Add(Path);
  end;

  procedure Append(const AOption: string; var AArguments: TStringArray);
  begin
    SetLength(AArguments, Length(AArguments) + 1);
    AArguments[High(AArguments)] := AOption;
  end;

  { The options of one compile, in the order of its command line. The
    compiler option reader decides which lines of the configuration apply.
    The machine's own FPC configuration stays out: the same project has to
    format the same way everywhere. }
  procedure AddCompile(const AProfile: string; const AFlags: TStringArray);
  var
    Comments: TLWPTPascalCommentMode;
    Profile: TLWPTCompilerProfile;
    Request: TLWPTBuildRequest;
    Files: TLWPTOptionFiles;
    Arguments: TStringArray;
    Option: string;
  begin
    Arguments := nil;
    for Profile in AManifest.CompilerProfiles do
      if SameText(Profile.Name, IfThen(AProfile = '', AManifest.CompilerDefault, AProfile)) then
        for Option in Profile.Runnable.Args do Append(Option, Arguments);
    if Configuration <> '' then Append('@' + Configuration, Arguments);
    for Option in AFlags do Append(Option, Arguments);
    Request := Default(TLWPTBuildRequest);
    Files := CaptureCompilerOptions(ARoot, Arguments, Request);
    { Every branch of every response file. A report reads an include that
      only one compile finds. }
    for Option in Files.PotentialOptions do AddDirectories(Option);
    Files.DefaultOptions := nil;
    Comments := CompilerSearch(Request, Arguments, Files).Comments;
    if First then Result.Comments := Comments
    else
    begin
      Unknown := Result.Comments.FPCUnknown or Comments.FPCUnknown;
      AllowCommentMode(Result.Comments, Comments);
      Result.Comments.FPCUnknown := Unknown;
      { A report starts with the nested reading and falls back to flat. }
      if Result.Comments.Uncertain then Result.Comments.Flat := False;
    end;
    First := False;
  end;

begin
  Result := Default(TLWPTProjectSearch);
  First := True;
  for Item in AManifest.Units do Add(Item);
  Configuration := ResolveStoragePath(ARoot, ResolveCfgFile(AManifest));
  if CaptureInputFile(ARoot, Configuration, Contents) = 'missing' then Configuration := '';
  for Entry in AManifest.BuildEntries do AddCompile(Entry.CompilerProfile, Entry.Flags);
  AddCompile('', AManifest.TestFlags);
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
  Inc(FReads);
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
  if ADepth = MaxModeIncludeDepth then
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

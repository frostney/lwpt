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

{ The include directories of the generated configuration, the manifest and
  its compiler flags, as absolute paths. }
function ProjectIncludeDirectories(const AManifest: TManifest;
  const ARoot: string): TStringArray;
{ Analyse one project file, following its includes for the comment mode. }
function AnalyzeProjectSource(const AText, ASource, ARoot: string;
  const ADirectories: TStringArray): TLWPTPascalDocument;

implementation

uses
  Classes,
  SysUtils,

  LWPT.BuildSession,
  LWPT.CompilerOptions,
  LWPT.DependencyGraph,
  LWPT.SourceSelection;

type
  TStringArray = LWPT.Core.TStringArray;

const
  MaxIncludeBytes = 16 * 1024 * 1024;

function ProjectIncludeDirectories(const AManifest: TManifest;
  const ARoot: string): TStringArray;
var
  Entry: TLWPTBuildEntry;
  Lines: TStringList;
  Configuration, Item: string;

  procedure Add(const ADirectory: string);
  var
    Full, Known: string;
  begin
    if ADirectory = '' then Exit;
    Full := ResolveStoragePath(ARoot, ADirectory);
    for Known in Result do
      if SameFileName(Known, Full) then Exit;
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)] := Full;
  end;

  procedure AddOption(const AOption: string);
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

begin
  Result := nil;
  for Item in AManifest.Units do Add(Item);
  Lines := TStringList.Create;
  try
    if CaptureInputFile(ARoot, ResolveCfgFile(AManifest), Configuration) <> 'missing' then
      Lines.Text := Configuration;
    for Item in Lines do AddOption(Trim(Item));
  finally
    Lines.Free;
  end;
  for Entry in AManifest.BuildEntries do
    for Item in Entry.Flags do AddOption(Item);
  for Item in AManifest.TestFlags do AddOption(Item);
end;

function AnalyzeProjectSource(const AText, ASource, ARoot: string;
  const ADirectories: TStringArray): TLWPTPascalDocument;
var
  Includes: TLWPTProjectIncludes;
begin
  Includes := TLWPTProjectIncludes.Create(ARoot, ADirectories);
  try
    Result := AnalyzePascal(AText, ASource, Includes.Read);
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
  Name, Full, Ext: string;
  I: Integer;
  Conditional, Adjacent: Boolean;
begin
  Result := irMissing;
  if not IsWellFormedTreePath(AName) then Exit;
  Name := EffectiveIncludeName(AFrom, AName);
  if Name = '' then Exit;
  { FPC tries one spelling along its whole search path before the next
    extension, beginning beside the file that has the directive. }
  for Ext in IncludeExtensions do
  begin
    if (Ext <> '') and (ExtractFileExt(Name) <> '') then Break;
    Full := FoundIn(ExtractFileDir(IncludeTrailingPathDelimiter(FRoot) + NativePath(AFrom)),
      Name + Ext);
    Adjacent := Full <> '';
    if Adjacent then Result := irRead else Result := Search(Name + Ext, Full);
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

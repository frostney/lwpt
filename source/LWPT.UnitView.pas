{ LWPT.UnitView — expose selected siblings through canonical filenames.
  Generated paths belong to the invocation, never the cache key. }
unit LWPT.UnitView;

{$I Shared.inc}
{$J-}

interface

uses
  LWPT.BuildRequest,
  LWPT.CompilerDriver,
  LWPT.Core,
  LWPT.UnitVariants;

type
  TLWPTUnitView = record
    Families: TLWPTUnitFamilies;
    Selection: LWPT.Core.TStringArray;
    Key: string;
    RelocateEntry, RelocateRoot, HasInstalledView: Boolean;
  end;

function ResolveUnitView(const ARequest: TLWPTBuildRequest;
  const ACfgPath: string; const ASearchesRoot: Boolean;
  const AArguments: LWPT.Core.TStringArray): TLWPTUnitView;
function PrepareUnitView(const AView: TLWPTUnitView;
  const ARequest: TLWPTBuildRequest; const AJobRoot: string;
  var AOptions: TLWPTCompilerInvocationOptions; var AWorkingDirectory: string):
  TLWPTBuildRequest;

procedure PrepareUnitArguments(const AView: TLWPTUnitView;
  const AOptions: TLWPTCompilerInvocationOptions;
  var AArguments: LWPT.Core.TStringArray);

implementation

uses
  Classes,
  SysUtils,

  LWPT.BuildSession,
  LWPT.UnitDispatch;

procedure AddPath(var APaths: LWPT.Core.TStringArray; const APath: string);
var
  N: Integer;
begin
  N := Length(APaths);
  SetLength(APaths, N + 1);
  APaths[N] := APath;
end;

function ResolveUnitView(const ARequest: TLWPTBuildRequest;
  const ACfgPath: string; const ASearchesRoot: Boolean;
  const AArguments: LWPT.Core.TStringArray): TLWPTUnitView;
var
  Paths, Configuration: LWPT.Core.TStringArray;
  Search: TLWPTCompilerSearch;
  EntryDir, Path, Root, Selected, Identity: string;
  Family: TLWPTUnitFamily;
begin
  Result := Default(TLWPTUnitView);
  Paths := nil;
  Configuration := nil;
  Root := GetCurrentDir;
  EntryDir := ExtractFileDir(ExpandFileName(ARequest.Inputs.EntryPoint));
  if ASearchesRoot then AddPath(Paths, Root);
  AddPath(Paths, EntryDir);
  Search := CompilerSearch(Root, AArguments);
  for Path in Search.UnitPaths do
    if not PathContains(UnitViewRoot, Path) then AddPath(Paths, Path);
  for Path in ARequest.Inputs.UnitPaths do
    if not PathContains(UnitViewRoot, Path) then AddPath(Paths, Path);
  AppendUnitDirsFromCfg(ACfgPath, Configuration);
  for Path in Configuration do
    if PathContains(UnitViewRoot, Path) then Result.HasInstalledView := True
    else AddPath(Paths, Path);
  Result.Families := DiscoverUnitFamilies(Paths);
  if Length(Result.Families) = 0 then Exit;
  Identity := 'unit-siblings-v1' + #0 + ARequest.Target.OS;
  for Family in Result.Families do
  begin
    Selected := SelectedUnitFile(Family, ARequest.Target.OS);
    AddPath(Result.Selection, Selected);
    Identity := Identity + #0 + ExtractRelativePath(
      IncludeTrailingPathDelimiter(Root), Family.Directory + '/' + Selected);
    if Selected = Family.Files[uqGeneric] then Continue;
    if PathsReferToSameObject(EntryDir, Family.Directory) then Result.RelocateEntry := True;
    if ASearchesRoot and PathsReferToSameObject(Root, Family.Directory) then
      Result.RelocateRoot := True;
  end;
  Result.Key := SHA256Hex(BytesOf(Identity));
end;

procedure WriteWrapper(const ADirectory, AName, ASource: string);
var
  Lines: TStringList;
begin
  Lines := TStringList.Create;
  try
    Lines.Add(UnitIncludeLine(ADirectory, ASource));
    AtomicWriteText(ADirectory + '/' + AName, ADirectory, Lines);
  finally
    Lines.Free;
  end;
end;

procedure Prepend(var APaths: LWPT.Core.TStringArray; const APath: string);
var
  I: Integer;
begin
  SetLength(APaths, Length(APaths) + 1);
  for I := High(APaths) downto 1 do APaths[I] := APaths[I - 1];
  APaths[0] := APath;
end;

function PrivateConfiguration(const AView: TLWPTUnitView;
  const ADirectory, ASource: string; const ADepth: Integer): string;
var
  Lines: TStringList;
  I: Integer;
  Line, Flag, Path, Content: string;
begin
  Result := ASource;
  if not (AView.HasInstalledView or AView.RelocateRoot) then Exit;
  if (ASource = '') or not FileExists(ASource) then Exit;
  if ADepth >= 16 then
    raise EManifestError.CreateFmt('too many nested configuration files at "%s"', [ASource]);
  if CaptureInputFile(GetCurrentDir, ASource, Content) = 'missing' then
    raise EManifestError.CreateFmt('configuration file "%s" disappeared', [ASource]);
  Lines := TStringList.Create;
  try
    Lines.Text := Content;
    for I := Lines.Count - 1 downto 0 do
    begin
      Line := Trim(Lines[I]);
      Flag := Copy(Line, 1, 3);
      Path := Copy(Line, 4, MaxInt);
      { A committed forwarding unit may have become stale since install.
        The live selection always supersedes it, even after the last
        qualified source has been removed. }
      if ((Flag = '-Fu') or (Flag = '-Fi')) and PathContains(UnitViewRoot, Path) then
        Lines.Delete(I)
      else if AView.RelocateRoot then
      begin
        if SameText(Copy(Line, 1, 9), '#include ') then
        begin
          Path := Trim(Copy(Line, 10, MaxInt));
          if FileExists(Path) then
            Lines[I] := '#INCLUDE ' + PrivateConfiguration(AView, ADirectory, Path,
              ADepth + 1);
        end
        else if SameText(Copy(Line, 1, 8), '#cfgdir ') then
          Lines[I] := '#CFGDIR ' + ExpandFileName(Trim(Copy(Line, 9, MaxInt)))
        else Lines[I] := RebaseSearchOption(Line);
      end;
    end;
    Result := ADirectory + '/' + Copy(SHA256Hex(BytesOf(ExpandFileName(ASource))), 1, 16)
      + '.cfg';
    AtomicWriteText(Result, ADirectory, Lines);
  finally
    Lines.Free;
  end;
end;

procedure PrepareUnitArguments(const AView: TLWPTUnitView;
  const AOptions: TLWPTCompilerInvocationOptions;
  var AArguments: LWPT.Core.TStringArray);
var
  I, J, FirstPath: Integer;
  Argument, ViewOption, Source: string;
begin
  if AOptions.UnitViewDirectory = '' then Exit;
  FirstPath := -1;
  ViewOption := '-Fu' + AOptions.UnitViewDirectory;
  for I := 0 to High(AArguments) do
  begin
    Argument := AArguments[I];
    if Argument = '' then Continue;
    { A profile may prepend paths of its own. Move only the generated
      -Fu ahead of them. Keep any wrapper command and its operands first. }
    if Copy(Argument, 1, 3) = '-Fu' then
    begin
      if FirstPath < 0 then FirstPath := I
      else if Argument = ViewOption then
      begin
        for J := I downto FirstPath + 1 do AArguments[J] := AArguments[J - 1];
        AArguments[FirstPath] := Argument;
        Continue;
      end;
    end;
    if not AView.RelocateRoot then Continue;
    if Argument[1] = '-' then AArguments[I] := RebaseSearchOption(Argument)
    else if Argument[1] = '@' then
    begin
      Source := Copy(Argument, 2, MaxInt);
      if not PathContains(AOptions.UnitViewDirectory, Source) then
        AArguments[I] := '@' + PrivateConfiguration(AView,
          AOptions.UnitViewDirectory, Source, 0);
    end
    else if FileExists(Argument) or DirectoryExists(Argument) then
      AArguments[I] := ExpandFileName(Argument);
  end;
end;

procedure MakeAbsolute(var APath: string);
begin
  if APath <> '' then APath := ExpandFileName(APath);
end;

function InvocationPaths(const APaths: LWPT.Core.TStringArray;
  const ARelocate: Boolean): LWPT.Core.TStringArray;
var
  Path: string;
begin
  Result := nil;
  for Path in APaths do
  begin
    if (Path <> '') and PathContains(UnitViewRoot, Path) then Continue;
    AddPath(Result, Path);
    if ARelocate then MakeAbsolute(Result[High(Result)]);
  end;
end;

function PrepareUnitView(const AView: TLWPTUnitView;
  const ARequest: TLWPTBuildRequest; const AJobRoot: string;
  var AOptions: TLWPTCompilerInvocationOptions; var AWorkingDirectory: string):
  TLWPTBuildRequest;
var
  Family: TLWPTUnitFamily;
  Directory, Selected, Entry: string;
  I: Integer;
begin
  Result := ARequest;
  if (AView.Key = '') and not AView.HasInstalledView then Exit;
  Directory := ExpandFileName(AJobRoot + '/v');
  LongPathForceDirectories(Directory);
  AOptions.ConfigurationFile := PrivateConfiguration(AView, Directory,
    AOptions.ConfigurationFile, 0);
  for I := 0 to High(AView.Families) do
  begin
    Family := AView.Families[I];
    Selected := AView.Selection[I];
    WriteWrapper(Directory, LowerCase(Family.Files[uqGeneric]), Family.Directory + '/' + Selected);
  end;

  Result.Inputs.UnitPaths := InvocationPaths(ARequest.Inputs.UnitPaths, AView.RelocateRoot);
  Result.Inputs.IncludePaths := InvocationPaths(ARequest.Inputs.IncludePaths, AView.RelocateRoot);
  Result.Inputs.Sources := Copy(ARequest.Inputs.Sources, 0, Length(ARequest.Inputs.Sources));
  if AView.RelocateRoot then
  begin
    { FPC searches the process directory before the main source or any
      -Fu option. Preserve paths relative to the original project root. }
    AWorkingDirectory := Directory;
    MakeAbsolute(Result.Inputs.EntryPoint);
    Result.Inputs.Sources[0] := Result.Inputs.EntryPoint;
    MakeAbsolute(Result.Outputs.Artifact);
    MakeAbsolute(Result.Outputs.ExecutableDirectory);
    MakeAbsolute(Result.Outputs.UnitDirectory);
    MakeAbsolute(Result.Outputs.ObjectDirectory);
    MakeAbsolute(Result.Outputs.ResourceDirectory);
    Prepend(Result.Inputs.UnitPaths, GetCurrentDir);
    Prepend(Result.Inputs.IncludePaths, GetCurrentDir);
  end;
  if AView.RelocateEntry then
  begin
    { FPC searches the entry directory before any configured unit path. }
    Entry := ExpandFileName(ARequest.Inputs.EntryPoint);
    LongPathForceDirectories(Directory + '/entry');
    WriteWrapper(Directory + '/entry', ExtractFileName(Entry), Entry);
    Result.Inputs.EntryPoint := Directory + '/entry/' + ExtractFileName(Entry);
    Result.Inputs.Sources[0] := Result.Inputs.EntryPoint;
    Prepend(Result.Inputs.UnitPaths, ExtractFileDir(Entry));
    Prepend(Result.Inputs.IncludePaths, ExtractFileDir(Entry));
  end;
  Prepend(Result.Inputs.UnitPaths, Directory);
  AOptions.UnitViewDirectory := Directory;
end;

end.

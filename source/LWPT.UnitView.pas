{ LWPT.UnitView — expose selected siblings through canonical filenames.
  Generated paths belong to the invocation, never the cache key. }
unit LWPT.UnitView;

{$I Shared.inc}
{$J-}

interface

uses
  LWPT.BuildRequest,
  LWPT.CompilerDriver,
  LWPT.CompilerOptions,
  LWPT.Core,
  LWPT.UnitVariants;

type
  TLWPTUnitView = record
    Families: TLWPTUnitFamilies;
    Selection, Paths: LWPT.Core.TStringArray;
    Search: TLWPTCompilerSearch;
    Request: TLWPTBuildRequest;
    Key: string;
    RelocateEntry, RelocateRoot, HasInstalledView: Boolean;
  end;

function ConfigureBuildUnitPaths(const AOrder: TLWPTConfigurationUnits;
  var ARequest: TLWPTBuildRequest; var AOptions: TLWPTCompilerInvocationOptions): string;
function UnitSearchView(const ARequest: TLWPTBuildRequest;
  const ASearchesRoot: Boolean; const AArguments: LWPT.Core.TStringArray;
  const AFiles: TLWPTOptionFiles;
  const AForwardingOrder: Boolean = True): TLWPTUnitView;
function ResolveUnitView(const ARequest: TLWPTBuildRequest;
  const ASearchesRoot: Boolean; const AArguments: LWPT.Core.TStringArray;
  const AFiles: TLWPTOptionFiles): TLWPTUnitView;
procedure RestoreImplicitPaths(const AView: TLWPTUnitView;
  var ARequest: TLWPTBuildRequest);
function PrepareUnitView(const AView: TLWPTUnitView;
  const ARequest: TLWPTBuildRequest; const AJobRoot: string;
  var AOptions: TLWPTCompilerInvocationOptions; var AWorkingDirectory: string):
  TLWPTBuildRequest;

procedure PrepareUnitArguments(const AView: TLWPTUnitView;
  const AOptions: TLWPTCompilerInvocationOptions; const AExecutable: string;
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

function ConfigureBuildUnitPaths(const AOrder: TLWPTConfigurationUnits;
  var ARequest: TLWPTBuildRequest; var AOptions: TLWPTCompilerInvocationOptions): string;
var
  Installed, Paths: LWPT.Core.TStringArray;
  Seen: TStringList;

  procedure AppendUnique(const AEntries: LWPT.Core.TStringArray);
  var
    Path, Key: string;
  begin
    for Path in AEntries do
    begin
      if Path = '' then Continue;
      Key := ExpandFileName(Path);
      if Seen.IndexOf(Key) >= 0 then Continue;
      Seen.Add(Key);
      AddPath(Paths, Path);
    end;
  end;
begin
  Result := '';
  if (AOrder = cuNative) or (AOptions.ConfigurationFile = '') then Exit;
  Installed := nil;
  Result := AppendUnitDirsFromCfg(AOptions.ConfigurationFile, Installed);
  { Translate once. The driver gets precisely the paths discovery saw,
    with the live view replacing any installed forwarding directory. }
  AOptions.ConfigurationFile := '';
  if Length(Installed) = 0 then Exit;
  Paths := nil;
  Seen := TStringList.Create;
  try
    Seen.CaseSensitive := True;
    Seen.Sorted := True;
    if AOrder = cuFirst then AppendUnique(Installed);
    AppendUnique(ARequest.Inputs.UnitPaths);
    if AOrder = cuLast then AppendUnique(Installed);
  finally
    Seen.Free;
  end;
  ARequest.Inputs.UnitPaths := Paths;
end;

function UnitSearchView(const ARequest: TLWPTBuildRequest;
  const ASearchesRoot: Boolean; const AArguments: LWPT.Core.TStringArray;
  const AFiles: TLWPTOptionFiles;
  const AForwardingOrder: Boolean): TLWPTUnitView;
var
  Paths: LWPT.Core.TStringArray;
  EntryDir, Path, Root: string;
begin
  Result := Default(TLWPTUnitView);
  Paths := nil;
  Result.Request := ARequest;
  Root := GetCurrentDir;
  EntryDir := ExtractFileDir(ExpandFileName(ARequest.Inputs.EntryPoint));
  if ASearchesRoot then AddPath(Paths, Root);
  AddPath(Paths, EntryDir);
  Result.Search := CompilerSearch(ARequest, AArguments, AFiles, AForwardingOrder);
  Result.HasInstalledView := Result.Search.Installed;
  for Path in Result.Search.UnitPaths do AddPath(Paths, Path);
  for Path in ARequest.Inputs.UnitPaths do
    if PathContains(UnitViewRoot, Path) then Result.HasInstalledView := True
    else AddPath(Paths, Path);
  Result.Paths := Paths;
end;

function ResolveUnitView(const ARequest: TLWPTBuildRequest;
  const ASearchesRoot: Boolean; const AArguments: LWPT.Core.TStringArray;
  const AFiles: TLWPTOptionFiles): TLWPTUnitView;
var
  EntryDir, Root, Selected, Identity, Line: string;
  Configuration: TLWPTConfiguration;
  Family: TLWPTUnitFamily;
begin
  Result := UnitSearchView(ARequest, ASearchesRoot, AArguments, AFiles);
  Root := GetCurrentDir;
  EntryDir := ExtractFileDir(ExpandFileName(ARequest.Inputs.EntryPoint));
  Result.Families := DiscoverUnitFamilies(Result.Paths);
  if Result.Search.DynamicUnit <> '' then
    raise EManifestError.CreateFmt('cannot resolve dynamic unit option "%s". '
      + 'Supply an explicit directory', [Result.Search.DynamicUnit]);
  if (Length(Result.Families) = 0) and not Result.HasInstalledView then Exit;
  if Result.Search.Uncertain <> '' then
    raise EManifestError.CreateFmt('cannot resolve unit variants through %s. '
      + 'Supply an explicit unit directory', [Result.Search.Uncertain]);
  Identity := 'unit-siblings-v2' + #0 + ARequest.Target.OS;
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
  { When the original root is no longer implicit, the original entry
    directory must not jump ahead of it. Move both and restore that order. }
  if Result.RelocateRoot then Result.RelocateEntry := True;
  { PrivateConfiguration can stage a flattened copy long after this
    discovery read. Bind its exact inputs to the publication check, even
    when a define changes without changing the selected sibling. }
  if Result.RelocateRoot or Result.HasInstalledView then
    for Configuration in Result.Search.Configurations do
    begin
      { The test runner may name a private copy of the same response. }
      Identity := Identity + #0 + '@';
      for Line in Configuration.Lines do
        Identity := Identity + #0 + IntToStr(Length(Line)) + ':' + Line;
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

procedure RestoreImplicitPaths(const AView: TLWPTUnitView;
  var ARequest: TLWPTBuildRequest);
var
  EntryDirectory: string;
begin
  if AView.RelocateEntry then
  begin
    EntryDirectory := ExtractFileDir(ExpandFileName(AView.Request.Inputs.EntryPoint));
    Prepend(ARequest.Inputs.UnitPaths, EntryDirectory);
    Prepend(ARequest.Inputs.IncludePaths, EntryDirectory);
  end;
  if AView.RelocateRoot then
  begin
    Prepend(ARequest.Inputs.UnitPaths, GetCurrentDir);
    Prepend(ARequest.Inputs.IncludePaths, GetCurrentDir);
  end;
end;

function PrivateConfiguration(const AView: TLWPTUnitView;
  const ADirectory, ASource: string): string;
var
  Lines: TStringList;
  Configuration: TLWPTConfiguration;
  I: Integer;
  Line, Flag, Path, Content: string;
  Captured: Boolean;
begin
  Result := ASource;
  if not (AView.HasInstalledView or AView.RelocateRoot) or (ASource = '') then Exit;
  Lines := TStringList.Create;
  try
    Captured := False;
    for Configuration in AView.Search.Configurations do
      if SameFileName(ExpandFileName(Configuration.Name), ExpandFileName(ASource)) then
      begin
        for Line in Configuration.Lines do Lines.Add(Line);
        Captured := True;
        Break;
      end;
    if not Captured then
    begin
      { A test expands the run's private, generated configuration inline. }
      if CaptureInputFile(GetCurrentDir, ASource, Content) = 'missing' then Exit;
      Lines.Text := Content;
    end;
    for I := Lines.Count - 1 downto 0 do
    begin
      Line := Trim(Lines[I]);
      Flag := Copy(Line, 1, 3);
      Path := Copy(Line, 4, MaxInt);
      { The live selection supersedes the installed forwarding view, even
        when the last qualified source has been removed. }
      if ((Flag = '-Fu') or (Flag = '-Fi')) and PathContains(UnitViewRoot, Path) then
        Lines.Delete(I)
      else if AView.RelocateRoot then
        Lines[I] := RebaseSearchOption(Line, AView.Request);
    end;
    Result := ADirectory + '/' + Copy(SHA256Hex(BytesOf(ExpandFileName(ASource))), 1, 16)
      + '.cfg';
    AtomicWriteText(Result, ADirectory, Lines);
  finally
    Lines.Free;
  end;
end;

procedure PrepareUnitArguments(const AView: TLWPTUnitView;
  const AOptions: TLWPTCompilerInvocationOptions; const AExecutable: string;
  var AArguments: LWPT.Core.TStringArray);
var
  I, FirstPath: Integer;
  Argument, ViewOption, Source, Path: string;
  Priority: LWPT.Core.TStringArray;

  function ScriptOperand: Boolean;
  var
    Command: string;
  begin
    Command := LowerCase(ChangeFileExt(ExtractFileName(AExecutable), ''));
    Result := (I = 0) and ((Command = 'sh') or (Command = 'bash')
      or (Command = 'dash') or (Command = 'zsh') or (Command = 'python')
      or (Command = 'python3') or (Command = 'perl') or (Command = 'node'));
  end;

  procedure MoveBeforeExplicitPaths(const AOption: string);
  var
    Index, J: Integer;
  begin
    if FirstPath < 0 then Exit;
    for Index := FirstPath to High(AArguments) do
      if AArguments[Index] = AOption then
      begin
        for J := Index downto FirstPath + 1 do AArguments[J] := AArguments[J - 1];
        AArguments[FirstPath] := AOption;
        Inc(FirstPath);
        Exit;
      end;
  end;
begin
  if AOptions.UnitViewDirectory = '' then Exit;
  FirstPath := -1;
  ViewOption := '-Fu' + AOptions.UnitViewDirectory;
  for I := 0 to High(AArguments) do
  begin
    Argument := AArguments[I];
    if Argument = '' then Continue;
    if (FirstPath < 0) and (Copy(Argument, 1, 3) = '-Fu') then FirstPath := I;
    if not AView.RelocateRoot then Continue;
    if Argument[1] = '-' then AArguments[I] := RebaseSearchOption(Argument, AView.Request)
    else if Argument[1] = '@' then
    begin
      Source := Copy(Argument, 2, MaxInt);
      if not PathContains(AOptions.UnitViewDirectory, Source) then
        AArguments[I] := '@' + PrivateConfiguration(AView,
          AOptions.UnitViewDirectory, Source);
    end
    { Only path-bearing wrapper operands move. A mode such as "release"
      must not change when an unrelated release directory exists. }
    else if (ScriptOperand or (Pos('/', Argument) > 0) or (Pos('\', Argument) > 0))
      and FileExists(Argument) then
      AArguments[I] := ExpandFileName(Argument);
  end;
  { Profile and environment paths are explicit. They originally followed
    the implicit root and entry directory, even when both now relocate. }
  MoveBeforeExplicitPaths(ViewOption);
  Priority := nil;
  if AView.RelocateRoot then AddPath(Priority, GetCurrentDir);
  if AView.RelocateEntry then
    AddPath(Priority, ExtractFileDir(ExpandFileName(AView.Request.Inputs.EntryPoint)));
  for Path in Priority do MoveBeforeExplicitPaths('-Fu' + Path);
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
  Configuration: TLWPTConfiguration;
  I: Integer;
begin
  Result := ARequest;
  if (AView.Key = '') and not AView.HasInstalledView then Exit;
  Directory := ExpandFileName(AJobRoot + '/v');
  LongPathForceDirectories(Directory);
  for Configuration in AView.Search.Configurations do
    if (AOptions.ConfigurationFile <> '') and SameFileName(
      ExpandFileName(Configuration.Name), ExpandFileName(AOptions.ConfigurationFile)) then
      AOptions.KeepResponseFile := True;
  AOptions.ConfigurationFile := PrivateConfiguration(AView, Directory,
    AOptions.ConfigurationFile);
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
  end;
  if AView.RelocateEntry then
  begin
    { FPC searches the entry directory before any configured unit path. }
    Entry := ExpandFileName(ARequest.Inputs.EntryPoint);
    LongPathForceDirectories(Directory + '/entry');
    WriteWrapper(Directory + '/entry', ExtractFileName(Entry), Entry);
    Result.Inputs.EntryPoint := Directory + '/entry/' + ExtractFileName(Entry);
    Result.Inputs.Sources[0] := Result.Inputs.EntryPoint;
  end;
  RestoreImplicitPaths(AView, Result);
  Prepend(Result.Inputs.UnitPaths, Directory);
  AOptions.UnitViewDirectory := Directory;
end;

end.

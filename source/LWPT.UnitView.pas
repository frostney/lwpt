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
    Key: string;
    RelocateEntry, RelocateRoot, HasInstalledView: Boolean;
  end;

function ResolveUnitView(const ARequest: TLWPTBuildRequest;
  const ACfgPath: string; const ASearchesRoot: Boolean): TLWPTUnitView;
function PrepareUnitView(const AView: TLWPTUnitView;
  const ARequest: TLWPTBuildRequest; const AJobRoot: string;
  var AOptions: TLWPTCompilerInvocationOptions; var AWorkingDirectory: string):
  TLWPTBuildRequest;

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
  const ACfgPath: string; const ASearchesRoot: Boolean): TLWPTUnitView;
var
  Paths, Configuration: LWPT.Core.TStringArray;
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

procedure PrivateConfiguration(const AView: TLWPTUnitView;
  const ADirectory: string; var AOptions: TLWPTCompilerInvocationOptions);
var
  Lines: TStringList;
  I: Integer;
  Line, Flag, Path: string;
begin
  if not (AView.HasInstalledView or AView.RelocateRoot) then Exit;
  if (AOptions.ConfigurationFile = '') or not FileExists(AOptions.ConfigurationFile) then Exit;
  Lines := TStringList.Create;
  try
    LoadProtectedStrings(Lines, AOptions.ConfigurationFile);
    for I := Lines.Count - 1 downto 0 do
    begin
      Line := Trim(Lines[I]);
      Flag := Copy(Line, 1, 3);
      if (Flag <> '-Fu') and (Flag <> '-Fi') then Continue;
      Path := Copy(Line, 4, MaxInt);
      { A committed forwarding unit may have become stale since install.
        The live selection always supersedes it, even after the last
        qualified source has been removed. }
      if PathContains(UnitViewRoot, Path) then Lines.Delete(I)
      else if AView.RelocateRoot and (Path <> '') then
        Lines[I] := Flag + ExpandFileName(Path);
    end;
    AOptions.ConfigurationFile := ADirectory + '/units.cfg';
    AtomicWriteText(AOptions.ConfigurationFile, ADirectory, Lines);
  finally
    Lines.Free;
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
begin
  Result := ARequest;
  if (AView.Key = '') and not AView.HasInstalledView then Exit;
  Directory := ExpandFileName(AJobRoot + '/v');
  LongPathForceDirectories(Directory);
  PrivateConfiguration(AView, Directory, AOptions);
  for Family in AView.Families do
  begin
    Selected := SelectedUnitFile(Family, ARequest.Target.OS);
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
    AOptions.RebaseSearchPaths := True;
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

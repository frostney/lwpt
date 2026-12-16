{ LWPT.Command.Dependencies — select the same build closure and runnable
  tests as the execution commands, then inspect their logical inputs. }
unit LWPT.Command.Dependencies;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,

  LWPT.Core,
  LWPT.DependencyGraph,
  LWPT.Manifest;

function DependencyGraphs(const AManifest: TManifest; const ASelectors: TStrings;
  const ADefines: TStringArray; const AAll: Boolean): TLWPTDependencyGraphs;

implementation

uses
  StrUtils,
  SysUtils,

  LWPT.BuildRequest,
  LWPT.BuildSession,
  LWPT.Command.Build,
  LWPT.Command.Common,
  LWPT.Command.Testing,
  LWPT.CompilerDriver,
  LWPT.CompilerDriver.FPC,
  LWPT.CompilerOptions,
  LWPT.CompilerRegistry,
  LWPT.UnitView,
  Platform;

procedure Append(var AItems: LWPT.Core.TStringArray; const AValue: string);
var
  N: Integer;
begin
  if AValue = '' then Exit;
  N := Length(AItems);
  SetLength(AItems, N + 1);
  AItems[N] := AValue;
end;

procedure GeneratedFiles(var AInputs: TLWPTDependencyInputs; const AHooks: THookArray);
var
  Hook: THook;
begin
  for Hook in AHooks do Append(AInputs.Generated, DependencyPath(Hook.Output));
end;

function TargetFor(const ADriver: TLWPTCompilerDriver; const AEntry: TLWPTBuildEntry;
  out AAssumed: Boolean): TLWPTTarget;
begin
  AAssumed := False;
  if AEntry.HasTarget then Exit(AEntry.Target);
  Result := ADriver.ConfiguredTarget;
  AAssumed := (Result.OS = '') or (Result.Architecture = '');
  if Result.OS = '' then Result.OS := Platform.GetBuildOS;
  if Result.Architecture = '' then Result.Architecture := Platform.GetBuildArch;
end;

procedure DescribeSearch(const ADriver: TLWPTCompilerDriver;
  const ARequest: TLWPTBuildRequest; const AOptions: TLWPTCompilerInvocationOptions;
  var AInputs: TLWPTDependencyInputs);
var
  Args: LWPT.Core.TStringArray;
  Files: TLWPTOptionFiles;
  Name: string;
begin
  if ADriver is TLWPTFPCCompilerDriver then
    Args := ADriver.InvocationArguments(
      TLWPTFPCCompilerDriver(ADriver).InputArguments(ARequest, AOptions))
  else
  begin
    AInputs.Uncertain := 'search order is not described by ' + ADriver.CompilerID;
    Args := ARequest.Inputs.ExtraArguments;
  end;
  for Name in Args do
    if (Copy(Name, 1, 3) = '-FN') or (Copy(Name, 1, 3) = '-Fa') then
      AInputs.Uncertain := 'compiler unit namespace or alias';
  Files := CaptureCompilerOptions(GetCurrentDir, Args, ARequest);
  for Name in Files.Names do
    if not SameText(ExpandFileName(Name), ExpandFileName(AOptions.ConfigurationFile)) then
      Append(AInputs.Configurations, DependencyPath(Name));
  for Name in ADriver.CacheInputs do Append(AInputs.CompilerInputs, DependencyPath(Name));
  try
    AInputs.View := ResolveUnitView(ARequest, ADriver.SearchesProjectRoot, Args, Files);
  except
    on E: EManifestError do
    begin
      { Preserve the known search roots when the adapter cannot choose
        a sibling. A consumer must not narrow on this partial view. }
      AInputs.Uncertain := E.Message;
      AInputs.View.Request := ARequest;
      AInputs.View.Search := CompilerSearch(ARequest, Args, Files);
      Append(AInputs.View.Paths, GetCurrentDir);
      Append(AInputs.View.Paths, ExtractFileDir(ExpandFileName(AInputs.Entry)));
      for Name in AInputs.View.Search.UnitPaths do Append(AInputs.View.Paths, Name);
      for Name in ARequest.Inputs.UnitPaths do Append(AInputs.View.Paths, Name);
    end;
  end;
end;

function DescribeTarget(const AManifest: TManifest;
  const ASelection: TLWPTCompilerSelection; const AEntry: TLWPTBuildEntry;
  const AKind: string): TLWPTDependencyInputs;
var
  Driver: TLWPTCompilerDriver;
  Request: TLWPTBuildRequest;
  Target: TLWPTTarget;
  Options: TLWPTCompilerInvocationOptions;
  Config: string;
begin
  Result := Default(TLWPTDependencyInputs);
  Result.Kind := AKind;
  Result.Entry := DependencyPath(AEntry.Source);
  Result.Name := AEntry.Name;
  Result.Prerequisites := AEntry.Depends;
  Driver := ASelection.DriverFor(AEntry.CompilerProfile);
  Result.Profile := ASelection.ResolveProfileName(AEntry.CompilerProfile);
  Target := TargetFor(Driver, AEntry, Result.AssumedTarget);
  Request := Driver.CreateBuildRequestForTarget(AEntry.Source, DeclaredOutputBase(AEntry),
    Target);
  Config := ResolveCfgFile(AManifest);
  Append(Result.Configurations, DependencyPath(Config));
  if AKind = 'test' then
  begin
    ConfigurePascalSourceInputs(Request, TestUnitPaths(AManifest), AManifest.TestFlags,
      Config);
    Options := PascalSourceCompilerInvocationOptions(Config);
    GeneratedFiles(Result, AManifest.PreTest);
  end
  else
  begin
    ConfigureBuildInputs(Request, AManifest, AEntry);
    Options := BuildCompilerInvocationOptions(Config, False);
    ConfigureBuildUnitPaths(Driver.ConfigurationUnits, Request, Options);
    Append(Result.Generated, DependencyPath(AManifest.VersionIncOut));
    GeneratedFiles(Result, AManifest.PreBuild);
    GeneratedFiles(Result, AEntry.PreBuild);
  end;
  DescribeSearch(Driver, Request, Options, Result);
end;

function IsPascalSource(const APath: string): Boolean;
var
  Ext: string;
begin
  Ext := LowerCase(ExtractFileExt(APath));
  Result := (Ext = '.pas') or (Ext = '.pp') or (Ext = '.p') or (Ext = '.lpr')
    or (Ext = '.dpr');
end;

procedure Classify(const AManifest: TManifest; const ASelectors: TStrings;
  var AEntries: LWPT.Core.TStringArray; const ATests, AFiles: TStringList);
var
  Value: string;
begin
  for Value in ASelectors do
  begin
    if Value = '' then raise ELWPTError.Create('empty dependency target');
    if FindBuildEntryIndex(AManifest.BuildEntries, Value) >= 0 then
      Append(AEntries, Value)
    else if EndsText('.Test.pas', Value) or not IsPascalSource(Value)
      or LongPathDirectoryExists(Value) or (((Pos('*', Value) <> 0)
        or (Pos('?', Value) <> 0) or (Pos('[', Value) <> 0))
          and not LongPathFileExists(Value)) then
      ATests.Add(Value)
    else
    begin
      if not LongPathFileExists(Value) then
        raise ELWPTError.CreateFmt('source file "%s" is missing', [Value]);
      AFiles.Add(DependencyPath(Value));
    end;
  end;
end;

function DependencyGraphs(const AManifest: TManifest; const ASelectors: TStrings;
  const ADefines: LWPT.Core.TStringArray; const AAll: Boolean): TLWPTDependencyGraphs;
var
  Selection: TLWPTCompilerSelection;
  Index: TLWPTDependencyIndex;
  Builds: LWPT.Core.TStringArray;
  Selected: TLWPTBooleanArray;
  Selectors, Tests, Discovered, Files: TStringList;
  I, Count: Integer;
  Entry: TLWPTBuildEntry;
  Path: string;

  procedure AddTarget(const AEntry: TLWPTBuildEntry; const AKind: string);
  begin
    Result[Count] := Index.Trace(DescribeTarget(AManifest, Selection, AEntry, AKind));
    Inc(Count);
  end;

begin
  Result := nil;
  if not AAll and (ASelectors.Count = 0) then
    raise ELWPTError.Create('expected a build name, test selector or Pascal file');
  Selectors := TStringList.Create;
  Discovered := TStringList.Create;
  Tests := TStringList.Create;
  Files := TStringList.Create;
  Selection := TLWPTCompilerSelection.Create(AManifest, GetCurrentDir);
  Index := TLWPTDependencyIndex.Create(ADefines);
  try
    Files.CaseSensitive := True;
    Files.Duplicates := dupIgnore;
    Files.Sorted := True;
    Builds := nil;
    Classify(AManifest, ASelectors, Builds, Selectors, Files);
    if (Length(Builds) > 0) or (AAll and (Length(AManifest.BuildEntries) > 0)) then
      if ChooseBuild(MANIFEST_FILE, AManifest, Builds, Selected) <> 0 then
        raise ELWPTError.Create('invalid build selection');
    if AAll or (Selectors.Count > 0) then
      ChooseRunnableTests(AManifest, GetCurrentDir, Selectors, Discovered, Tests);
    Count := 0;
    SetLength(Result, Length(Selected) + Tests.Count + Files.Count);
    for I := 0 to High(Selected) do
      if Selected[I] then AddTarget(AManifest.BuildEntries[I], 'build');
    Entry := Default(TLWPTBuildEntry);
    for Path in Tests do
    begin
      Entry.Source := Path;
      Entry.Name := TestRelativePath(GetCurrentDir, Path);
      AddTarget(Entry, 'test');
    end;
    for Path in Files do
    begin
      Entry.Source := Path;
      Entry.Name := Path;
      AddTarget(Entry, 'file');
    end;
    SetLength(Result, Count);
  finally
    Index.Free;
    Selection.Free;
    Files.Free;
    Tests.Free;
    Discovered.Free;
    Selectors.Free;
  end;
end;

end.

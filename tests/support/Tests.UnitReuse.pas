{ A two-build experiment. Only the test owns the store, the compiler
  arguments, and the workspace. Neither an index nor a writable unit
  directory survives the experiment. }
unit Tests.UnitReuse;

{$mode delphi}{$H+}

interface

uses
  Classes,

  LWPT.Core,
  LWPT.DependencyGraph,
  LWPT.ObjectStore;

type
  TLWPTUnitTrialInputs = record
    Graph: TLWPTDependencyGraph;
    Identity: string;
    Digests: LWPT.Core.TStringArray;
  end;

  TLWPTUnitTrialResult = record
    Restored, ExitCode, Attempts: Integer;
    Admitted: Boolean;
    Units, Executable, Log: string;
  end;

  TLWPTUnitTrial = class
  private type
    TLWPTUnitPair = record
      Source, PPU, Obj, PPUHash, ObjHash: string;
    end;
  private
    FStore: TLWPTImmutableObjectStore;
    FInputs: TLWPTUnitTrialInputs;
    FPairs: array of TLWPTUnitPair;
    FExternal: TStringList;
    function SourcesMatch(const AInputs: TLWPTUnitTrialInputs): Boolean;
    function ObserveCompiler(const AInputs: TLWPTUnitTrialInputs;
      const ALog, AUnits: string): Boolean;
    function CapturePairs(const AInputs: TLWPTUnitTrialInputs; const AUnits: string): Boolean;
    function RestorePairs(const AInputs: TLWPTUnitTrialInputs;
      const AUnits, ATemp: string): Integer;
  protected
    function Invoke(const ACompiler: string; const AArguments: LWPT.Core.TStringArray;
      out ALog: string): Integer; virtual;
  public
    constructor Create(const APrivateCache: string);
    destructor Destroy; override;
    function Admit(const AInputs: TLWPTUnitTrialInputs; const ALog, AUnits: string;
      const AExitCode: Integer): Boolean;
    function Restore(const AInputs: TLWPTUnitTrialInputs; const AUnits, ATemp: string;
      const AClean, AUseCache: Boolean): Integer;
    function Compile(const AGraph: TLWPTDependencyGraph; const ACompiler,
      ABackend, ATarget, AWork: string; const AFlags: TStrings;
      const ASeed, AClean, AUseCache: Boolean): TLWPTUnitTrialResult;
    function ObjectPath(const AIndex: Integer; const AObject: Boolean): string;
  end;

function TrialInputs(const AGraph: TLWPTDependencyGraph; const ACompiler,
  ABackend, ATarget: string; const AFlags, AEnvironment: TStrings): TLWPTUnitTrialInputs;
function RetryEmpty(const ARestored, AExitCode: Integer; const ALog: string): Boolean;

implementation

uses
  StrUtils,
  SysUtils,

  Tests.ProcessSupport,

  LWPT.Analysis.References,
  LWPT.BuildCache;

const
  CompilationPrefix = 'Compiling ';
  CompilerTimeoutMilliseconds = 60000;

function Hash(const AText: string): string;
var
  Bytes: TBytes;
begin
  SetLength(Bytes, Length(AText));
  if Length(Bytes) > 0 then Move(AText[1], Bytes[0], Length(Bytes));
  Result := SHA256BytesPrefixed(Bytes);
end;

function Digest(const APath: string): string;
begin
  Result := SHA256File(APath);
  if Length(Result) <> 64 then raise Exception.Create('trial input unavailable: ' + APath);
  Result := 'sha256:' + Result;
end;

function TrialInputs(const AGraph: TLWPTDependencyGraph; const ACompiler,
  ABackend, ATarget: string; const AFlags, AEnvironment: TStrings): TLWPTUnitTrialInputs;
var
  Key, Path: string;
  Edge: TLWPTDependencyEdge;
  I: Integer;

  procedure Add(const AValue: string);
  begin
    Key := Key + IntToStr(Length(AValue)) + ':' + AValue;
  end;

  procedure AddList(const AValues: TStrings);
  var
    Value: string;
  begin
    Add(IntToStr(AValues.Count));
    for Value in AValues do Add(Value);
  end;

  procedure Identify(const APath: string);
  begin
    Add(ExpandFileName(APath));
    Add(Digest(APath));
  end;

begin
  Result := Default(TLWPTUnitTrialInputs);
  if AGraph.TraceFailed or AGraph.Aliases or (Length(AGraph.Uncertainties) > 0)
    or (AGraph.Inputs.Uncertain <> '') or (AGraph.Inputs.Profile <> 'fpc')
    or (AGraph.Inputs.Entry = '') or (Length(AGraph.Files) = 0)
    or (Length(AGraph.Inputs.Generated) > 0) or (ATarget = '')
    or (Length(AGraph.Inputs.CompilerInputs) > 0) then Exit;
  try
    Key := '';
    Add(GetCurrentDir);
    Identify(ACompiler);
    Identify(ABackend);
    Add(ATarget);
    Add(AGraph.Inputs.Profile);
    Add(AGraph.Inputs.Entry);
    AddList(AFlags);
    AddList(AEnvironment);
    if FileExists(MANIFEST_FILE) then Identify(MANIFEST_FILE);
    if FileExists(LOCKFILE) then Identify(LOCKFILE);
    for Path in AGraph.Inputs.Configurations do Identify(Path);
    { If resolution changed, miss the whole seed. Otherwise compare
      source bytes separately to retain independent units. }
    Add(IntToStr(Length(AGraph.Files)));
    SetLength(Result.Digests, Length(AGraph.Files));
    for I := 0 to High(AGraph.Files) do
    begin
      Path := AGraph.Files[I];
      Add(Path);
      Result.Digests[I] := Digest(Path);
    end;
    for Edge in AGraph.Edges do
    begin
      Add(Edge.Source);
      Add(Edge.Resolved);
      Add(IntToStr(Ord(Edge.Reference.Kind)));
      Add(Edge.Reference.Name);
      Add(Edge.Reference.ExplicitPath);
      Add(IntToStr(Length(Edge.Searched)));
      for Path in Edge.Searched do Add(Path);
    end;
    Result.Graph := AGraph;
    Result.Identity := Hash(Key);
  except
    on E: Exception do Result.Identity := '';
  end;
end;

function RetryEmpty(const ARestored, AExitCode: Integer; const ALog: string): Boolean;
begin
  Result := (ARestored > 0) and (AExitCode <> 0) and ContainsText(ALog, 'internal error');
end;

constructor TLWPTUnitTrial.Create(const APrivateCache: string);
begin
  inherited Create;
  FExternal := TStringList.Create;
  FExternal.CaseSensitive := True;
  FExternal.NameValueSeparator := #1;
  FStore := TLWPTImmutableObjectStore.Create(
    IncludeTrailingPathDelimiter(BuildResultCacheRoot(APrivateCache)) + 'objects',
    APrivateCache, BUILD_RESULT_NAMESPACE);
end;

destructor TLWPTUnitTrial.Destroy;
begin
  FExternal.Free;
  FStore.Free;
  inherited;
end;

function TLWPTUnitTrial.SourcesMatch(const AInputs: TLWPTUnitTrialInputs): Boolean;
var
  I: Integer;
begin
  Result := False;
  if AInputs.Identity = '' then Exit;
  for I := 0 to High(AInputs.Graph.Files) do
    if Digest(AInputs.Graph.Files[I]) <> AInputs.Digests[I] then Exit;
  Result := True;
end;

{ Cross-check the graph against FPC's actual source and include reads.
  Record the external configuration and system PPUs read by this toolchain.
  An existing compiled unit anywhere inside the project is ambiguous. }
function TLWPTUnitTrial.ObserveCompiler(const AInputs: TLWPTUnitTrialInputs;
  const ALog, AUnits: string): Boolean;
const
  IncludeRead = 'Start reading includefile ';
  UnitRead = 'PPU Loading ';
  OptionsRead = 'Reading options from file ';
  ConfigProbe = 'Configfile search: ';
var
  Lines, Known, ReadFiles: TStringList;
  Line, Path: string;
  Offset: Integer;
begin
  Result := False;
  FExternal.Clear;
  Lines := TStringList.Create;
  Known := TStringList.Create;
  ReadFiles := TStringList.Create;
  try
    Known.CaseSensitive := True;
    ReadFiles.CaseSensitive := True;
    for Path in AInputs.Graph.Files do Known.Add(ExpandFileName(Path));
    Lines.Text := ALog;
    for Line in Lines do
    begin
      Offset := Pos(IncludeRead, Line);
      if StartsStr(CompilationPrefix, Line) then
        Path := Copy(Line, Length(CompilationPrefix) + 1, MaxInt)
      else if Offset > 0 then Path := Copy(Line, Offset + Length(IncludeRead), MaxInt)
      else
      begin
        if StartsStr(UnitRead, Line) then
        begin
          Path := ExpandFileName(Copy(Line, Length(UnitRead) + 1, MaxInt));
          if PathContains(AUnits, Path) then Continue;
          if PathContains(GetCurrentDir, Path) then Exit;
        end
        else if StartsStr(OptionsRead, Line) then
          Path := ExpandFileName(Copy(Line, Length(OptionsRead) + 1, MaxInt))
        else if StartsStr(ConfigProbe, Line) then
          Path := ExpandFileName(Copy(Line, Length(ConfigProbe) + 1, MaxInt))
        else Continue;
        if Pos(#1, Path) > 0 then Exit;
        if FileExists(Path) then FExternal.Values[Path] := Digest(Path)
        else FExternal.Values[Path] := 'missing';
        Continue;
      end;
      Path := ExpandFileName(Path);
      if Known.IndexOf(Path) < 0 then Exit;
      if ReadFiles.IndexOf(Path) < 0 then ReadFiles.Add(Path);
    end;
    Result := (ReadFiles.Count = Known.Count) and (FExternal.Count > 0);
  finally
    ReadFiles.Free;
    Known.Free;
    Lines.Free;
  end;
end;

function TLWPTUnitTrial.CapturePairs(const AInputs: TLWPTUnitTrialInputs;
  const AUnits: string): Boolean;
var
  Search: TSearchRec;
  Edge: TLWPTDependencyEdge;
  Name, Source, Root: string;
  Index: Integer;
begin
  Result := False;
  Root := IncludeTrailingPathDelimiter(AUnits);
  if FindFirst(Root + '*', faAnyFile, Search) <> 0 then Exit;
  try
    repeat
      if (Search.Name = '.') or (Search.Name = '..') then Continue;
      if (Search.Name = 'program') or SameText(Search.Name, 'program.exe') then Continue;
      if SameText(ExtractFileExt(Search.Name), '.o') then
      begin
        if SameText(ChangeFileExt(Search.Name, ''),
          ChangeFileExt(ExtractFileName(AInputs.Graph.Inputs.Entry), '')) then Continue;
        if not FileExists(Root + ChangeFileExt(Search.Name, '.ppu')) then Exit;
        Continue;
      end;
      if not SameText(ExtractFileExt(Search.Name), '.ppu') then Exit;
      Name := ChangeFileExt(Search.Name, '');
      Source := '';
      for Edge in AInputs.Graph.Edges do
        if (Edge.Reference.Kind = rkUnit) and SameText(Edge.Reference.Name, Name) then
        begin
          if Edge.Resolved = '' then Exit;
          if (Source <> '') and (Edge.Resolved <> Source) then Exit;
          Source := Edge.Resolved;
        end;
      if (Source = '') or not SameText(ChangeFileExt(ExtractFileName(Source), ''), Name)
        then Exit;
      Index := Length(FPairs);
      SetLength(FPairs, Index + 1);
      FPairs[Index].Source := Source;
      FPairs[Index].PPU := Search.Name;
      FPairs[Index].Obj := Name + '.o';
      { Some FPC units produce just a PPU. This experiment admits
        complete pairs only, with no inferred object dependencies. }
      if not FileExists(Root + FPairs[Index].Obj) then Exit;
      FPairs[Index].PPUHash := Digest(Root + Search.Name);
      FPairs[Index].ObjHash := Digest(Root + Name + '.o');
      FStore.Admit(Root + Search.Name, FPairs[Index].PPUHash);
      FStore.Admit(Root + Name + '.o', FPairs[Index].ObjHash);
    until FindNext(Search) <> 0;
  finally
    FindClose(Search);
  end;
  Result := Length(FPairs) > 0;
end;

function TLWPTUnitTrial.Admit(const AInputs: TLWPTUnitTrialInputs; const ALog, AUnits: string;
  const AExitCode: Integer): Boolean;
begin
  FInputs := Default(TLWPTUnitTrialInputs);
  FPairs := nil;
  Result := False;
  if (AExitCode <> 0) or (AInputs.Identity = '') then Exit;
  try
    Result := ObserveCompiler(AInputs, ALog, AUnits) and CapturePairs(AInputs, AUnits)
      and SourcesMatch(AInputs);
    if Result then FInputs := AInputs;
  except
    on E: Exception do Result := False;
  end;
end;

function TLWPTUnitTrial.RestorePairs(const AInputs: TLWPTUnitTrialInputs;
  const AUnits, ATemp: string): Integer;
var
  Dirty: TStringList;
  OldSize, I, Restored: Integer;
  Edge: TLWPTDependencyEdge;
  Pair: TLWPTUnitPair;
  Path, Root: string;
begin
  Result := 0;
  if not SourcesMatch(AInputs) then Exit;
  for I := 0 to FExternal.Count - 1 do
  begin
    Path := FExternal.Names[I];
    if FileExists(Path) then
    begin
      if Digest(Path) <> FExternal.ValueFromIndex[I] then Exit;
    end
    else if FExternal.ValueFromIndex[I] <> 'missing' then Exit;
  end;
  Dirty := TStringList.Create;
  try
    Dirty.CaseSensitive := True;
    for I := 0 to High(AInputs.Digests) do
      if AInputs.Digests[I] <> FInputs.Digests[I] then Dirty.Add(AInputs.Graph.Files[I]);
    repeat
      OldSize := Dirty.Count;
      for Edge in AInputs.Graph.Edges do
        if (Dirty.IndexOf(Edge.Resolved) >= 0) and (Dirty.IndexOf(Edge.Source) < 0)
          then Dirty.Add(Edge.Source);
    until OldSize = Dirty.Count;
    Restored := 0;
    Root := IncludeTrailingPathDelimiter(AUnits);
    for Pair in FPairs do
      if Dirty.IndexOf(Pair.Source) < 0 then
      begin
        if not FStore.Materialize(Pair.PPUHash, Root + Pair.PPU, ATemp)
          or not FStore.Materialize(Pair.ObjHash, Root + Pair.Obj, ATemp) then Exit;
        Inc(Restored);
      end;
    Result := Restored;
  finally
    Dirty.Free;
  end;
end;

function TLWPTUnitTrial.Restore(const AInputs: TLWPTUnitTrialInputs; const AUnits, ATemp: string;
  const AClean, AUseCache: Boolean): Integer;
begin
  Result := 0;
  if AClean or not AUseCache or (FInputs.Identity = '')
    or (AInputs.Identity <> FInputs.Identity) then Exit;
  try
    Result := RestorePairs(AInputs, AUnits, ATemp);
  except
    on E: Exception do Result := 0;
  end;
  { The caller always discards this private candidate on a zero result,
    including partial materializations. No compiler opens it on a miss. }
end;

function TLWPTUnitTrial.Invoke(const ACompiler: string; const AArguments: LWPT.Core.TStringArray;
  out ALog: string): Integer;
begin
  Result := RunChildCommand(GetCurrentDir, ACompiler, AArguments, ALog,
    CompilerTimeoutMilliseconds);
end;

function TLWPTUnitTrial.Compile(const AGraph: TLWPTDependencyGraph; const ACompiler,
  ABackend, ATarget, AWork: string; const AFlags: TStrings;
  const ASeed, AClean, AUseCache: Boolean): TLWPTUnitTrialResult;
var
  Environment: TStringList;
  Inputs, After: TLWPTUnitTrialInputs;
  Root, Candidate: string;
  Args: LWPT.Core.TStringArray;
  I: Integer;
  Eligible: Boolean;

  procedure Attempt(const AName: string);
  begin
    Inc(Result.Attempts);
    Result.Units := Root + AName;
    if AName <> 'candidate' then
      if not CreateDir(Result.Units) then raise Exception.Create('trial directory is not fresh');
    Result.Executable := Result.Units + DirectorySeparator + 'program'{$IFDEF MSWINDOWS}
      + '.exe'{$ENDIF};
    Args[AFlags.Count] := '-FU' + Result.Units;
    Args[AFlags.Count + 1] := '-FE' + Result.Units;
    Args[AFlags.Count + 2] := '-o' + Result.Executable;
    Args[AFlags.Count + 3] := AGraph.Inputs.Entry;
    Result.ExitCode := Invoke(ACompiler, Args, Result.Log);
  end;

begin
  Result := Default(TLWPTUnitTrialResult);
  if ASeed then
  begin
    FInputs := Default(TLWPTUnitTrialInputs);
    FPairs := nil;
  end;
  Root := IncludeTrailingPathDelimiter(ExpandFileName(AWork));
  if not CreateDir(AWork) then raise Exception.Create('trial work root is not fresh');
  Candidate := Root + 'candidate';
  Environment := TStringList.Create;
  try
    AppendProcessEnvironment(Environment);
    SetLength(Args, AFlags.Count + 4);
    Eligible := AUseCache and not AClean;
    for I := 0 to AFlags.Count - 1 do
    begin
      Args[I] := AFlags[I];
      if Args[I] = '-B' then Eligible := False;
    end;
    if Eligible then
      Inputs := TrialInputs(AGraph, ACompiler, ABackend, ATarget, AFlags, Environment);
    if Eligible and not ASeed and CreateDir(Candidate) then
      Result.Restored := Restore(Inputs, Candidate, Root + 'tmp', AClean, AUseCache);
    if Result.Restored > 0 then Attempt('candidate')
    else Attempt('empty');
    if RetryEmpty(Result.Restored, Result.ExitCode, Result.Log) then Attempt('retry');
    if ASeed and Eligible and (Result.ExitCode = 0) then
    begin
      { A private seed has one producer and one consumer. Check the
        context at both boundaries and never promote a warm compile. }
      Environment.Clear;
      AppendProcessEnvironment(Environment);
      After := TrialInputs(AGraph, ACompiler, ABackend, ATarget, AFlags, Environment);
      if After.Identity = Inputs.Identity then
        Result.Admitted := Admit(Inputs, Result.Log, Result.Units, Result.ExitCode);
    end;
  finally
    Environment.Free;
  end;
end;

function TLWPTUnitTrial.ObjectPath(const AIndex: Integer; const AObject: Boolean): string;
begin
  if AObject then Result := FStore.ObjectPath(FPairs[AIndex].ObjHash)
  else Result := FStore.ObjectPath(FPairs[AIndex].PPUHash);
end;

end.

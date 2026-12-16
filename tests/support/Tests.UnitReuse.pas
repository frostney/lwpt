{ A two-build experiment. Only the test owns the store, the compiler
  arguments, and the workspace. Neither an index nor a writable unit
  directory survives the experiment. }
unit Tests.UnitReuse;

{$I Shared.inc}

interface

uses
  Classes,

  LWPT.Core,
  LWPT.DependencyGraph,
  LWPT.ObjectStore;

type
  TLWPTUnitTrialInputs = record
    Graph: TLWPTDependencyGraph;
    Identity, Rejection: string;
    Digests: LWPT.Core.TStringArray;
  end;

  TLWPTUnitTrialResult = record
    Restored, ExitCode, Attempts: Integer;
    Admitted: Boolean;
    Units, Executable, Log, Reason: string;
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
    FReason: string;
    function Restore(const AInputs: TLWPTUnitTrialInputs; const AUnits, ATemp: string): Integer;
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

  Tests.LwptSubprocess,
  Tests.ProcessSupport,

  LWPT.Analysis.References,
  LWPT.BuildCache,
  LWPT.BuildRequest,
  LWPT.CompilerDriver.FPC,
  LWPT.CompilerOptions;

const
  CandidateDirectory = 'candidate';
  TrialProgram = 'program';
  CompilationPrefix = 'Compiling ';
  ObjectExtension = '.o';
  CompilerTimeoutMilliseconds = 60000;

function Digest(const APath: string): string;
begin
  Result := SHA256File(APath);
  if Length(Result) <> 64 then raise Exception.Create('trial input unavailable: ' + APath);
  Result := 'sha256:' + Result;
end;

function TrialInputs(const AGraph: TLWPTDependencyGraph; const ACompiler,
  ABackend, ATarget: string; const AFlags, AEnvironment: TStrings): TLWPTUnitTrialInputs;
var
  Key, Path, CompilerPath, CompilerHash: string;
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
  Result.Rejection := 'unconfirmed compiler or dependency graph';
  if AGraph.TraceFailed or AGraph.Aliases or (Length(AGraph.Uncertainties) > 0)
    or (AGraph.Inputs.Uncertain <> '') or (AGraph.Inputs.Profile <> FPC_COMPILER_ID)
    or (AGraph.Inputs.Entry = '') or (Length(AGraph.Files) = 0)
    or (Length(AGraph.Inputs.Generated) > 0) or (ATarget = '')
    or (Length(AGraph.Inputs.CompilerInputs) > 0) then Exit;
  try
    Key := '';
    Add(GetCurrentDir);
    CompilerPath := ExpandFileName(ACompiler);
    CompilerHash := Digest(CompilerPath);
    Add(CompilerPath);
    Add(CompilerHash);
    if ExpandFileName(ABackend) = CompilerPath then
    begin
      Add(CompilerPath);
      Add(CompilerHash);
    end
    else Identify(ABackend);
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
    Result.Identity := SHA256BytesPrefixed(BytesOf(Key));
    Result.Rejection := '';
  except
    on E: Exception do
    begin
      Result.Identity := '';
      Result.Rejection := CapturedOutputTail(E.Message);
    end;
  end;
end;

function RetryEmpty(const ARestored, AExitCode: Integer; const ALog: string): Boolean;
var
  Driver: TLWPTFPCCompilerDriver;
  Output: TLWPTBuildResult;
  Diagnostic: TLWPTDiagnostic;
begin
  Result := False;
  if (ARestored = 0) or (AExitCode = 0) then Exit;
  { Parse diagnostic positions and severities just as a normal build
    does. A directory name or a trace message is never a retry signal. }
  Driver := TLWPTFPCCompilerDriver.Create;
  try
    Output := Driver.NormalizeResult(Default(TLWPTBuildRequest), AExitCode, ALog);
    for Diagnostic in Output.Diagnostics do
      if (Diagnostic.Severity = DIAGNOSTIC_ERROR)
        and (SameText('Internal error', Diagnostic.MessageText)
        or StartsText('Internal error ', Diagnostic.MessageText)
        or StartsText('Compilation raised exception internally', Diagnostic.MessageText))
        then Exit(True);
  finally
    Driver.Free;
  end;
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
  ReadUnit, Probe: Boolean;
  Observed: string;
begin
  Result := False;
  ReadUnit := False;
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
        Probe := StartsStr(ConfigProbe, Line);
        if StartsStr(UnitRead, Line) then
        begin
          Path := ExpandFileName(Copy(Line, Length(UnitRead) + 1, MaxInt));
          if PathContains(AUnits, Path) then
          begin
            if not FileExists(Path) then Exit;
            Continue;
          end;
          if PathContains(GetCurrentDir, Path) then Exit;
          ReadUnit := True;
        end
        else if StartsStr(OptionsRead, Line) then
          Path := ExpandFileName(Copy(Line, Length(OptionsRead) + 1, MaxInt))
        else if Probe then
          Path := ExpandFileName(Copy(Line, Length(ConfigProbe) + 1, MaxInt))
        else Continue;
        if Pos(#1, Path) > 0 then Exit;
        { A negative config probe is evidence of absence. A successful
          read must always have verifiable bytes. }
        if Probe and not FileExists(Path) then Observed := 'missing'
        else Observed := Digest(Path);
        if (FExternal.IndexOfName(Path) >= 0) and (FExternal.Values[Path] <> Observed)
          then Exit;
        FExternal.Values[Path] := Observed;
        Continue;
      end;
      Path := ExpandFileName(Path);
      if Known.IndexOf(Path) < 0 then Exit;
      if ReadFiles.IndexOf(Path) < 0 then ReadFiles.Add(Path);
    end;
    Result := (ReadFiles.Count = Known.Count) and ReadUnit;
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
  Name, Source, Root, Stored: string;
  Index: Integer;

  function HasPair(const ASource: string): Boolean;
  var
    Pair: TLWPTUnitPair;
  begin
    for Pair in FPairs do
      if Pair.Source = ASource then Exit(True);
    Result := False;
  end;

begin
  Result := False;
  Root := IncludeTrailingPathDelimiter(AUnits);
  if FindFirst(Root + '*', faAnyFile, Search) <> 0 then Exit;
  try
    repeat
      if (Search.Name = '.') or (Search.Name = '..') then Continue;
      if Search.Name = ExpectedExe(TrialProgram) then Continue;
      if SameText(ExtractFileExt(Search.Name), ObjectExtension) then
      begin
        if SameText(ChangeFileExt(Search.Name, ''),
          ChangeFileExt(ExtractFileName(AInputs.Graph.Inputs.Entry), '')) then Continue;
        if not FileExists(Root + ChangeFileExt(Search.Name, CompiledUnitExtension)) then Exit;
        Continue;
      end;
      if not SameText(ExtractFileExt(Search.Name), CompiledUnitExtension) then Exit;
      Name := ChangeFileExt(Search.Name, '');
      Source := '';
      for Edge in AInputs.Graph.Edges do
        if (Edge.Reference.Kind = rkUnit) and SameText(Edge.Reference.Name, Name) then
        begin
          if Edge.Resolved = '' then Exit;
          if (Source <> '') and (Edge.Resolved <> Source) then Exit;
          Source := Edge.Resolved;
        end;
      if (Source = '') or HasPair(Source)
        or not SameText(ChangeFileExt(ExtractFileName(Source), ''), Name) then Exit;
      Index := Length(FPairs);
      SetLength(FPairs, Index + 1);
      FPairs[Index].Source := Source;
      FPairs[Index].PPU := Search.Name;
      FPairs[Index].Obj := Name + ObjectExtension;
      { Some FPC units produce just a PPU. This experiment admits
        complete pairs only, with no inferred object dependencies. }
      if not FileExists(Root + FPairs[Index].Obj) then Exit;
      FPairs[Index].PPUHash := Digest(Root + FPairs[Index].PPU);
      FPairs[Index].ObjHash := Digest(Root + FPairs[Index].Obj);
    until FindNext(Search) <> 0;
  finally
    FindClose(Search);
  end;
  { A directory listing alone cannot reveal a completely absent pair. }
  for Edge in AInputs.Graph.Edges do
    if (Edge.Reference.Kind = rkUnit) and (Edge.Resolved <> '')
      and not HasPair(Edge.Resolved) then
    begin
      FReason := 'missing unit pair for ' + Edge.Resolved;
      Exit;
    end;
  if Length(FPairs) = 0 then Exit;
  FReason := 'store declined a unit pair';
  for Index := 0 to High(FPairs) do
  begin
    if FStore.Admit(Root + FPairs[Index].PPU, FPairs[Index].PPUHash) = '' then Exit;
    if FStore.Admit(Root + FPairs[Index].Obj, FPairs[Index].ObjHash) = '' then Exit;
  end;
  { A later admission can evict an earlier object under a small budget. }
  FReason := 'store did not retain the complete seed';
  for Index := 0 to High(FPairs) do
    if not FStore.Lookup(FPairs[Index].PPUHash, Stored)
      or not FStore.Lookup(FPairs[Index].ObjHash, Stored) then Exit;
  Result := True;
end;

function TLWPTUnitTrial.Admit(const AInputs: TLWPTUnitTrialInputs; const ALog, AUnits: string;
  const AExitCode: Integer): Boolean;
begin
  FInputs := Default(TLWPTUnitTrialInputs);
  FPairs := nil;
  Result := False;
  FReason := 'seed compilation failed';
  if AExitCode <> 0 then Exit;
  FReason := AInputs.Rejection;
  if AInputs.Identity = '' then Exit;
  try
    FReason := 'compiler trace differs from the graph or lacks external reads';
    if not ObserveCompiler(AInputs, ALog, AUnits) then Exit;
    FReason := 'incomplete or ambiguous unit pair';
    if not CapturePairs(AInputs, AUnits) then Exit;
    FReason := 'source contents changed during the seed';
    if not SourcesMatch(AInputs) then Exit;
    FInputs := AInputs;
    FReason := '';
    Result := True;
  except
    on E: Exception do FReason := CapturedOutputTail(E.Message);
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

function TLWPTUnitTrial.Restore(const AInputs: TLWPTUnitTrialInputs;
  const AUnits, ATemp: string): Integer;
begin
  Result := 0;
  FReason := 'no matching seed';
  if (FInputs.Identity = '') or (AInputs.Identity <> FInputs.Identity) then Exit;
  FReason := 'no verified independent pairs';
  try
    Result := RestorePairs(AInputs, AUnits, ATemp);
    if Result > 0 then FReason := '';
  except
    on E: Exception do FReason := CapturedOutputTail(E.Message);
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
  Config: TLWPTConfiguration;
  Line: string;

  procedure Attempt(const AName: string);
  begin
    Inc(Result.Attempts);
    Result.Units := Root + AName;
    if AName <> CandidateDirectory then
      if not CreateDir(Result.Units) then raise Exception.Create('trial directory is not fresh');
    Result.Executable := ExpectedExe(Result.Units + DirectorySeparator + TrialProgram);
    Args[AFlags.Count] := '-FU' + Result.Units;
    Args[AFlags.Count + 1] := '-FE' + Result.Units;
    Args[AFlags.Count + 2] := '-o' + Result.Executable;
    Args[AFlags.Count + 3] := AGraph.Inputs.Entry;
    Result.ExitCode := Invoke(ACompiler, Args, Result.Log);
  end;

begin
  Result := Default(TLWPTUnitTrialResult);
  FReason := '';
  if ASeed then
  begin
    FInputs := Default(TLWPTUnitTrialInputs);
    FPairs := nil;
  end;
  Root := IncludeTrailingPathDelimiter(ExpandFileName(AWork));
  if not CreateDir(AWork) then raise Exception.Create('trial work root is not fresh');
  Candidate := Root + CandidateDirectory;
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
    { CompilerSearch has already selected the active response lines,
      including those from nested configuration files. }
    for Config in AGraph.Inputs.View.Search.Configurations do
      for Line in Config.Lines do
        if Line = '-B' then Eligible := False;
    if Eligible then
      Inputs := TrialInputs(AGraph, ACompiler, ABackend, ATarget, AFlags, Environment);
    if Eligible and not ASeed and CreateDir(Candidate) then
      Result.Restored := Restore(Inputs, Candidate, Root + 'tmp');
    if Result.Restored > 0 then Attempt(CandidateDirectory)
    else Attempt('empty');
    if RetryEmpty(Result.Restored, Result.ExitCode, Result.Log) then Attempt('retry');
    if ASeed and Eligible and (Result.ExitCode = 0) then
    begin
      { A private seed has one producer and one consumer. Check the
        context at both boundaries and never promote a warm compile. }
      Environment.Clear;
      AppendProcessEnvironment(Environment);
      After := TrialInputs(AGraph, ACompiler, ABackend, ATarget, AFlags, Environment);
      FReason := 'seed compiler or context changed';
      if After.Identity = Inputs.Identity then
        Result.Admitted := Admit(Inputs, Result.Log, Result.Units, Result.ExitCode);
    end;
    Result.Reason := CapturedOutputTail(FReason);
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

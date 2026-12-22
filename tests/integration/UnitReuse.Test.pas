{ Compile real FPC units in two disposable sessions. This is an experiment,
  isolated from normal builds and the user's cache. }
program UnitReuse.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  cthreads,
  {$ENDIF}
  Classes,
  StrUtils,
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch,
  Tests.UnitReuse,

  LWPT.CacheLifecycle,
  LWPT.Command.Dependencies,
  LWPT.Core,
  LWPT.DependencyGraph,
  LWPT.Manifest;

const
  StableTime = 1735300000;
  Original = 'unit ClockValue; interface function Tick: Integer; implementation '
    + 'function Tick: Integer; begin Result := 42 end; end.';

type
  TLWPTCompilerTrial = class(TLWPTUnitTrial)
  public
    InternalFailure: Boolean;
    function Invoke(const ACompiler: string; const AArguments: LWPT.Core.TStringArray;
      out ALog: string): Integer; override;
  end;

  TLWPTUnitReuse = class(TTestSuite)
  private
    FOriginal, FOriginalBudget, FRoot, FCompiler, FBackend, FTarget: string;
    FFlags: TStringList;
    FTrial: TLWPTCompilerTrial;
    FGraph: TLWPTDependencyGraph;
    procedure Discover;
    procedure Seed;
    function Compile(const AName: string; const AClean: Boolean = False;
      const AUseCache: Boolean = True): TLWPTUnitTrialResult;
    procedure Run(const ATrial: TLWPTUnitTrialResult; const AExpected: Integer);
    procedure CheckCold(const ATrial: TLWPTUnitTrialResult);
  protected
    procedure BeginTrial;
    procedure EndTrial;
  public
    procedure SetupTests; override;
    procedure TestRepeatedImports;
    procedure TestPreservedTime;
    procedure TestIdentity;
    procedure TestIncomplete;
    procedure TestRetry;
    procedure TestUnconfirmed;
  end;

function TLWPTCompilerTrial.Invoke(const ACompiler: string; const AArguments: LWPT.Core.TStringArray;
  out ALog: string): Integer;
begin
  if InternalFailure then
  begin
    InternalFailure := False;
    ALog := 'Fatal: Internal error 200611031';
    Exit(1);
  end;
  Result := inherited Invoke(ACompiler, AArguments, ALog);
end;

procedure TLWPTUnitReuse.Discover;
var
  Selectors: TStringList;
  Graphs: TLWPTDependencyGraphs;
begin
  Selectors := TStringList.Create;
  try
    Selectors.Add('check');
    Graphs := DependencyGraphs(LoadManifest(MANIFEST_FILE), Selectors, nil);
    Expect<Integer>(Length(Graphs)).ToBe(1);
    FGraph := Graphs[0];
    if Length(FGraph.Uncertainties) <> 0 then Fail(FGraph.Uncertainties[0]);
  finally
    Selectors.Free;
  end;
end;

procedure TLWPTUnitReuse.BeginTrial;
var
  Tool, Output: string;
begin
  FOriginal := GetCurrentDir;
  FOriginalBudget := GetEnvironmentVariable(CACHE_MAX_BYTES_ENV);
  FRoot := '';
  SetProcessEnvironment(CACHE_MAX_BYTES_ENV, IntToStr(DEFAULT_CACHE_MAX_BYTES));
  FRoot := IncludeTrailingPathDelimiter(CreateScratchRoot('unit-reuse'));
  Tool := TestCompilerExecutable;
  if FileExists(Tool) then FCompiler := ExpandFileName(Tool)
  else FCompiler := ExeSearch(Tool, GetEnvironmentVariable('PATH'));
  if FCompiler = '' then Fail('cannot find FPC');
  { A ppc backend such as the Win64 job's ppcrossx64.exe is already
    the selected compiler. Only the fpc driver understands -PB. }
  if StartsText('ppc', ExtractFileName(FCompiler)) then FBackend := FCompiler
  else
  begin
    if RunChildCommand(FRoot, FCompiler, ['-PB'], Output) <> 0 then Fail(Output);
    FBackend := ExpectedExe(Trim(Output));
    if not FileExists(FBackend) then
      FBackend := ExeSearch(FBackend, ExtractFileDir(FCompiler) + PathSeparator
        + GetEnvironmentVariable('PATH'));
    if FBackend = '' then Fail('cannot resolve the FPC backend');
    FBackend := ExpandFileName(FBackend);
  end;
  if RunChildCommand(FRoot, FCompiler, ['-iV', '-iTO', '-iTP', '-iD'], Output) <> 0
    then Fail(Output);
  FTarget := Trim(Output);
  WriteTextFile(FRoot + 'project/' + MANIFEST_FILE, '[package]'#10
    + 'name = "trial"'#10'version = "1.0.0"'#10'units = ["src"]'#10
    + '[build]'#10'check = { source = "check.pas", output = "build/check" }'#10);
  if not SetCurrentDir(FRoot + 'project') then Fail('cannot enter project');
  WriteTextFile(ExpandFileName(CFG_FILE), '-Fusrc'#10'-Fisrc'#10);
  WriteTextFile(ExpandFileName('check.pas'), 'program CheckTrial; uses Bridge, Independent; '
    + 'begin if Value + Delta <> 43 then Halt(17) end.');
  WriteTextFile('src/ClockValue.pas', Original);
  SetFileModificationTime('src/ClockValue.pas', StableTime, 0);
  WriteTextFile('src/Bridge.pas', 'unit Bridge; interface function Value: Integer; '
    + 'implementation uses ClockValue; function Value: Integer; '
    + 'begin Result := Tick end; end.');
  WriteTextFile('src/Independent.pas', 'unit Independent; interface '
    + 'function Delta: Integer; implementation function Delta: Integer; '
    + 'begin Result := {$I value.inc} end; end.');
  WriteTextFile('src/value.inc', '1');
  FFlags := TStringList.Create;
  FFlags.Add('-Mdelphi');
  FFlags.Add('-vu');
  FFlags.Add('-vt');
  FFlags.Add('@' + CFG_FILE);
  FTrial := TLWPTCompilerTrial.Create(FRoot + 'cache');
  Discover;
end;

procedure TLWPTUnitReuse.EndTrial;
begin
  SetProcessEnvironment(CACHE_MAX_BYTES_ENV, FOriginalBudget);
  FreeAndNil(FTrial);
  FreeAndNil(FFlags);
  if not SetCurrentDir(FOriginal) then Fail('cannot leave project');
  if FRoot <> '' then RecursiveDelete(FRoot);
end;

procedure TLWPTUnitReuse.Run(const ATrial: TLWPTUnitTrialResult; const AExpected: Integer);
var
  Output: string;
  Code: Integer;
begin
  if ATrial.ExitCode <> 0 then Fail(CapturedOutputTail(ATrial.Log));
  Code := RunChildCommand(GetCurrentDir, ATrial.Executable, [], Output);
  Expect<Integer>(Code).ToBe(AExpected);
end;

procedure TLWPTUnitReuse.Seed;
var
  Trial: TLWPTUnitTrialResult;
begin
  Trial := FTrial.Compile(FGraph, FCompiler, FBackend, FTarget, FRoot + 'seed',
    FFlags, True, False, True);
  Run(Trial, 0);
  if not Trial.Admitted then
    Fail(Trial.Reason + LineEnding + CapturedOutputTail(Trial.Log));
end;

function TLWPTUnitReuse.Compile(const AName: string; const AClean, AUseCache: Boolean): TLWPTUnitTrialResult;
begin
  Result := FTrial.Compile(FGraph, FCompiler, FBackend, FTarget, FRoot + AName,
    FFlags, False, AClean, AUseCache);
end;

procedure TLWPTUnitReuse.CheckCold(const ATrial: TLWPTUnitTrialResult);
begin
  Expect<Integer>(ATrial.Restored).ToBe(0);
  Expect<string>(ExtractFileName(ATrial.Units)).ToBe('empty');
  Expect<Integer>(ATrial.Attempts).ToBe(1);
  Run(ATrial, 0);
end;

function CompiledSource(const ALog, AName: string): Boolean;
const
  Prefix = 'Compiling ';
var
  Lines: TStringList;
  Line: string;
begin
  Lines := TStringList.Create;
  try
    Lines.Text := ALog;
    for Line in Lines do
      if StartsStr(Prefix, Line)
        and SameText(ExtractFileName(Copy(Line, Length(Prefix) + 1, MaxInt)), AName) then
        Exit(True);
    Result := False;
  finally
    Lines.Free;
  end;
end;

procedure TLWPTUnitReuse.TestRepeatedImports;
begin
  BeginTrial;
  try
    WriteTextFile('src/Independent.pas',
      'unit Independent; interface uses ClockValue; implementation end.');
    Discover;
    Expect<Integer>(FGraph.UnitLookupsForTesting).ToBe(3);
    Expect<Integer>(Length(FGraph.Edges)).ToBe(4);
  finally
    EndTrial;
  end;
end;

procedure TLWPTUnitReuse.TestPreservedTime;
var
  ClockSource: string;
  Warm, Clean: TLWPTUnitTrialResult;
begin
  try
    BeginTrial;
    ClockSource := StringReplace(Original, '42', '42 + {$I tick.inc}', []);
    WriteTextFile('src/ClockValue.pas', ClockSource);
    WriteTextFile('src/tick.inc', '0');
    SetFileModificationTime('src/ClockValue.pas', StableTime, 0);
    Discover;
    Seed;
    WriteTextFile('src/ClockValue.pas', StringReplace(ClockSource, '42', '0', []));
    Expect<Boolean>(FileModificationTimeIsKept('src/ClockValue.pas', StableTime, 0)).ToBe(True);
    Discover;
    Warm := Compile('warm');
    Clean := Compile('clean', True);
    Expect<Integer>(Warm.Restored).ToBe(1);
    Expect<Integer>(Clean.Restored).ToBe(0);
    Expect<Boolean>(CompiledSource(Clean.Log, 'Independent.pas')).ToBe(True);
    Expect<Boolean>(CompiledSource(Warm.Log, 'Independent.pas')).ToBe(False);
    Expect<Boolean>(CompiledSource(Warm.Log, 'ClockValue.pas')).ToBe(True);
    Expect<Boolean>(CompiledSource(Warm.Log, 'Bridge.pas')).ToBe(True);
    Run(Warm, 17);
    Run(Clean, 17);
    WriteTextFile('src/ClockValue.pas', ClockSource);
    Expect<Boolean>(FileModificationTimeIsKept('src/ClockValue.pas', StableTime, 0)).ToBe(True);
    { The second reader, Bridge, is itself a stored unit. It must not
      survive an include edit just because it precedes ClockValue in the trace. }
    WriteTextFile('src/tick.inc', '1');
    Discover;
    Warm := Compile('indirect');
    Clean := Compile('indirect-clean', True);
    Expect<Integer>(Warm.Restored).ToBe(1);
    Expect<Boolean>(CompiledSource(Warm.Log, 'Independent.pas')).ToBe(False);
    Expect<Boolean>(CompiledSource(Warm.Log, 'ClockValue.pas')).ToBe(True);
    Expect<Boolean>(CompiledSource(Warm.Log, 'Bridge.pas')).ToBe(True);
    Run(Warm, 17);
    Run(Clean, 17);
    WriteTextFile('src/tick.inc', '0');
    WriteTextFile('src/value.inc', '0');
    Discover;
    Warm := Compile('include');
    Expect<Integer>(Warm.Restored).ToBe(2);
    Expect<Boolean>(CompiledSource(Warm.Log, 'Independent.pas')).ToBe(True);
    Expect<Boolean>(CompiledSource(Warm.Log, 'Bridge.pas')).ToBe(False);
    Run(Warm, 17);
  finally
    EndTrial;
  end;
end;

procedure TLWPTUnitReuse.TestIdentity;
var
  Inputs: TLWPTUnitTrialInputs;
  Env: TStringList;
  Start, Backend, Before: string;

  procedure CheckForced(const AName: string);
  var
    Trial: TLWPTUnitTrialResult;
  begin
    Trial := FTrial.Compile(FGraph, FCompiler, FBackend, FTarget, FRoot + AName + '-seed',
      FFlags, True, False, True);
    CheckCold(Trial);
    Expect<Boolean>(Trial.Admitted).ToBe(False);
    CheckCold(Compile(AName));
  end;

begin
  try
    BeginTrial;
    Seed;
    CheckCold(Compile('skip', False, False));
    CheckCold(Compile('clean', True));
    FFlags.Add('-dCHANGED');
    CheckCold(Compile('defines'));
    FFlags.Delete(FFlags.Count - 1);
    Env := TStringList.Create;
    try
      Inputs := TrialInputs(FGraph, FCompiler, FBackend, FTarget, FFlags, Env);
      Start := Inputs.Identity;
      Expect<Boolean>(Start <> '').ToBe(True);
      Env.Add('DEMO=1');
      Expect<Boolean>(TrialInputs(FGraph, FCompiler, FBackend, FTarget,
        FFlags, Env).Identity <> Start).ToBe(True);
      Env.Clear;
      Backend := FRoot + 'backend-bytes';
      WriteTextFile(Backend, 'one');
      Before := TrialInputs(FGraph, FCompiler, Backend, FTarget, FFlags, Env).Identity;
      WriteTextFile(Backend, 'two');
      Inputs := TrialInputs(FGraph, FCompiler, Backend, FTarget, FFlags, Env);
      Expect<Boolean>((Before <> '') and (Inputs.Identity <> '')
        and (Inputs.Identity <> Before)).ToBe(True);
      Expect<Boolean>(TrialInputs(FGraph, FCompiler, FBackend, FTarget + '-other',
        FFlags, Env).Identity <> Start).ToBe(True);
    finally
      Env.Free;
    end;
    FGraph.Inputs.Profile := 'other';
    CheckCold(Compile('profile'));
    Discover;
    FGraph.TraceFailed := True;
    CheckCold(Compile('unknown'));
    Discover;
    WriteTextFile(ExpandFileName(CFG_FILE), '-Fusrc'#10'-Fisrc'#10'-dOTHER'#10);
    CheckCold(Compile('config'));
    Discover;
    FFlags.Add('-B');
    CheckForced('forced');
    FFlags.Delete(FFlags.Count - 1);
    WriteTextFile(ExpandFileName(CFG_FILE), '-Fusrc'#10'-Fisrc'#10'-B'#10);
    Discover;
    CheckForced('response');
  finally
    EndTrial;
  end;
end;

procedure TLWPTUnitReuse.TestIncomplete;
var
  Name, Saved: string;
  Trial: TLWPTUnitTrialResult;
begin
  try
    BeginTrial;
    Seed;
    Name := FTrial.ObjectPath(0, True);
    Saved := ReadBinaryFile(Name);
    Trial := Compile('copy');
    Expect<Integer>(Trial.Restored).ToBe(3);
    Run(Trial, 0);
    Expect<Boolean>(PathsReferToSameObject(Name, Trial.Units + '/Independent.o')).ToBe(False);
    Expect<Boolean>(PathsReferToSameObject(Name, Trial.Units + '/Bridge.o')).ToBe(False);
    Expect<Boolean>(PathsReferToSameObject(Name, Trial.Units + '/ClockValue.o')).ToBe(False);
    RecursiveDelete(Trial.Units);
    Expect<string>(ReadBinaryFile(Name)).ToBe(Saved);
    WriteTextFile(Name, 'damaged');
    CheckCold(Compile('corrupt'));
    Trial := FTrial.Compile(FGraph, FCompiler, FBackend, FTarget, FRoot + 'fresh',
      FFlags, True, False, True);
    Run(Trial, 0);
    Expect<Boolean>(Trial.Admitted).ToBe(True);
    Expect<Boolean>(DeleteFile(FTrial.ObjectPath(1, False))).ToBe(True);
    CheckCold(Compile('missing'));
    FreeAndNil(FTrial);
    SetProcessEnvironment(CACHE_MAX_BYTES_ENV, '0');
    FTrial := TLWPTCompilerTrial.Create(FRoot + 'refused-cache');
    Trial := FTrial.Compile(FGraph, FCompiler, FBackend, FTarget, FRoot + 'refused-seed',
      FFlags, True, False, True);
    CheckCold(Trial);
    Expect<Boolean>(Trial.Admitted).ToBe(False);
    Expect<string>(Trial.Reason).ToBe('store declined a unit pair');
    CheckCold(Compile('refused'));
  finally
    EndTrial;
  end;
end;

procedure TLWPTUnitReuse.TestRetry;
var
  Trial: TLWPTUnitTrialResult;
begin
  try
    BeginTrial;
    Seed;
    FTrial.InternalFailure := True;
    Trial := Compile('retry');
    Expect<Integer>(Trial.Restored).ToBe(3);
    Expect<Integer>(Trial.Attempts).ToBe(2);
    Expect<string>(ExtractFileName(Trial.Units)).ToBe('retry');
    Expect<Boolean>(Trial.Admitted).ToBe(False);
    Run(Trial, 0);
    Expect<Boolean>(RetryEmpty(3, 1, 'Fatal: Compilation raised exception internally'))
      .ToBe(True);
    Expect<Boolean>(RetryEmpty(3, 1, 'source.pas(1,2) Fatal: Internal error 42')).ToBe(True);
    Expect<Boolean>(RetryEmpty(3, 1, 'Compiling /internal error/check.pas' + LineEnding
      + 'Error: unexpected token')).ToBe(False);
    Expect<Boolean>(RetryEmpty(3, 1, 'Error: Error while compiling resources')).ToBe(False);
    Expect<Boolean>(RetryEmpty(3, 1, 'Error: unexpected token')).ToBe(False);
    Expect<Boolean>(RetryEmpty(0, 1, 'Fatal: Internal error')).ToBe(False);
    FTrial.InternalFailure := True;
    Trial := FTrial.Compile(FGraph, FCompiler, FBackend, FTarget, FRoot + 'bad-seed',
      FFlags, True, False, True);
    Expect<Integer>(Trial.ExitCode).ToBe(1);
    Expect<Integer>(Trial.Attempts).ToBe(1);
    Expect<Boolean>(Trial.Admitted).ToBe(False);
    CheckCold(Compile('after-failure'));
  finally
    EndTrial;
  end;
end;

procedure TLWPTUnitReuse.TestUnconfirmed;
var
  Trial: TLWPTUnitTrialResult;
  Env: TStringList;
  Inputs: TLWPTUnitTrialInputs;
begin
  try
    BeginTrial;
    Trial := Compile('baseline');
    Run(Trial, 0);
    Env := TStringList.Create;
    try
      AppendProcessEnvironment(Env);
      Inputs := TrialInputs(FGraph, FCompiler, FBackend, FTarget, FFlags, Env);
    finally
      Env.Free;
    end;
    Expect<Boolean>(FTrial.Admit(Inputs, Trial.Log + LineEnding
      + 'Compiling src/Unknown.pas' + LineEnding, Trial.Units, 0)).ToBe(False);
    CheckCold(Compile('extra-read'));
    { An unknown include counts in the FPC 3.2 and the 3.3.1 wording,
      whichever compiler wrote the rest of the log. }
    Expect<Boolean>(FTrial.Admit(Inputs, Trial.Log + LineEnding
      + 'check.pas(1,20)  Start reading includefile src/unknown.inc' + LineEnding,
      Trial.Units, 0)).ToBe(False);
    Expect<Boolean>(FTrial.Admit(Inputs, Trial.Log + LineEnding
      + 'check.pas(1,20) Start reading include file src/unknown.inc' + LineEnding,
      Trial.Units, 0)).ToBe(False);
    Expect<Boolean>(FTrial.Admit(Inputs, Trial.Log + LineEnding
      + 'Reading options from file absent.cfg', Trial.Units, 0)).ToBe(False);
    CheckCold(Compile('missing-config'));
    Expect<Boolean>(FTrial.Admit(Inputs, Trial.Log + LineEnding
      + 'PPU Loading ' + FRoot + 'absent.ppu', Trial.Units, 0)).ToBe(False);
    Expect<Boolean>(FTrial.Admit(Inputs, 'Configfile search: absent.cfg' + LineEnding
      + 'Compiling check.pas'#10'Compiling src/Bridge.pas'#10'Compiling src/ClockValue.pas'#10
      + 'Compiling src/Independent.pas'#10
      + 'src/Independent.pas(1,20)  Start reading includefile src/value.inc',
      Trial.Units, 0)).ToBe(False);
    Expect<Boolean>(FTrial.Admit(Inputs, Trial.Log + LineEnding
      + 'Configfile search: absent.cfg', Trial.Units, 0)).ToBe(True);
    WriteTextFile(ExpandFileName('absent.cfg'), '-dNEW'#10);
    CheckCold(Compile('new-config'));
    Expect<Boolean>(FTrial.Admit(Inputs, Trial.Log, Trial.Units, 0)).ToBe(True);
    Expect<Boolean>(DeleteFile(Trial.Units + DirectorySeparator + 'Independent.o')).ToBe(True);
    Expect<Boolean>(FTrial.Admit(Inputs, Trial.Log, Trial.Units, 0)).ToBe(False);
    CheckCold(Compile('missing-object'));
    Expect<Boolean>(DeleteFile(Trial.Units + DirectorySeparator + 'Independent'
      + CompiledUnitExtension)).ToBe(True);
    Expect<Boolean>(FTrial.Admit(Inputs, Trial.Log, Trial.Units, 0)).ToBe(False);
    CheckCold(Compile('missing-pair'));
  finally
    EndTrial;
  end;
end;

procedure TLWPTUnitReuse.SetupTests;
begin
  Test('repeated imports share a lookup and keep both edges', TestRepeatedImports);
  Test('preserved times invalidate direct, include and transitive readers', TestPreservedTime);
  Test('identity, uncertainty, clean and cache bypasses', TestIdentity);
  Test('private copies, corruption and missing objects', TestIncomplete);
  Test('one empty retry after a compiler internal error', TestRetry);
  Test('unexplained compiler reads and incomplete pairs reject the seed', TestUnconfirmed);
end;

begin
  TestRunnerProgram.AddSuite(TLWPTUnitReuse.Create('unit reuse pilot'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

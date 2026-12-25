{ TestingPascalLibrary.Runner.Test - what a runner reports for hooks and
  tests that fail, a silent runner inside a test, failure details, and how a
  failed assertion shows each string type.

  The program is compiled with string as UnicodeString. The library's own
  strings are AnsiString, and a project in this mode uses it all the same. }

program TestingPascalLibrary.Runner.Test;

{$mode delphiunicode}{$H+}

uses
  {$IFDEF UNIX}
  cwstring,
  {$ENDIF}
  SysUtils,

  TestingPascalLibrary,
  TestingPascalLibrary.FileSystem;

type
  TRunnerTests = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestStringMismatchShowsBothStrings;
    procedure TestNonAsciiMismatchShowsText;
    procedure TestFailuresKeepTheirDetail;
    procedure TestNonExceptionLeavesTheRunAfterCleanup;
    procedure TestAfterAllRunsOnce;
    procedure TestFailedBeforeAllSkipsTheRest;
    procedure TestSilentRunLeavesTheProgramAlone;
    procedure TestRunPrintsTheDetail;
  end;

  ECanaryDetailed = class(Exception)
  private
    FDetail: string;
  public
    constructor CreateDetailed(const AMessage, ADetail: string);
  end;

  TNoException = class(TObject)
  end;

  { What a scripted hook or test does. }
  TStep = (stPass, stAssert, stRaise, stDetailed, stObject);

  { One test whose hooks and body follow a script. FLog records the calls. }
  TScriptedSuite = class(TTestSuite)
  private
    FAfterAll, FAfterEach, FBeforeAll, FBeforeEach, FBody: TStep;
    FLog: string;
    procedure Play(const AName: string; const AStep: TStep);
    procedure Body;
  protected
    procedure BeforeAll; override;
    procedure AfterAll; override;
    procedure BeforeEach; override;
    procedure AfterEach; override;
  public
    procedure SetupTests; override;
  end;

  { The outcome of a silent run of one scripted suite and a passing one. }
  TOutcome = record
    Log, Raised: string;
    Count: Integer;
    First: TTestResult;
  end;

const
  ACTUAL_TEXT = 'evil';
  EXPECTED_TEXT = 'a much longer text than the actual one';
  MISMATCH = 'Expected "' + ACTUAL_TEXT + '" to be "' + EXPECTED_TEXT + '"';

constructor ECanaryDetailed.CreateDetailed(const AMessage, ADetail: string);
begin
  inherited Create(AnsiString(AMessage));
  FDetail := ADetail;
end;

function DetailOf(const AError: TObject): AnsiString;
begin
  if AError is ECanaryDetailed then
    Result := AnsiString(ECanaryDetailed(AError).FDetail)
  else
    Result := '';
end;

procedure TScriptedSuite.SetupTests;
begin
  Test('scripted', Body);
end;

procedure TScriptedSuite.Play(const AName: string; const AStep: TStep);
begin
  FLog := FLog + AName + ';';
  case AStep of
    stAssert: Expect<Integer>(1).ToBe(2);
    stRaise: raise Exception.Create(AnsiString(AName + ' failed'));
    stDetailed: raise ECanaryDetailed.CreateDetailed(AName + ' failed',
      AName + ' context');
    stObject: raise TNoException.Create;
  end;
end;

procedure TScriptedSuite.BeforeAll;
begin
  Play('beforeAll', FBeforeAll);
end;

procedure TScriptedSuite.AfterAll;
begin
  Play('afterAll', FAfterAll);
end;

procedure TScriptedSuite.BeforeEach;
begin
  Play('beforeEach', FBeforeEach);
end;

procedure TScriptedSuite.AfterEach;
begin
  Play('afterEach', FAfterEach);
end;

procedure TScriptedSuite.Body;
begin
  Expect<Integer>(1).ToBe(1);
  Play('body', FBody);
end;

function RunScript(const ABeforeAll, ABeforeEach, ABody, AAfterEach,
  AAfterAll: TStep): TOutcome;
var
  Following, Suite: TScriptedSuite;
  Runner: TTestRunner;
begin
  Result := Default(TOutcome);
  Runner := TTestRunner.Create;
  try
    Runner.Silent := True;
    Suite := TScriptedSuite.Create('scripted suite');
    Suite.FBeforeAll := ABeforeAll;
    Suite.FBeforeEach := ABeforeEach;
    Suite.FBody := ABody;
    Suite.FAfterEach := AAfterEach;
    Suite.FAfterAll := AAfterAll;
    Runner.AddSuite(Suite);
    Following := TScriptedSuite.Create('following suite');
    Runner.AddSuite(Following);
    try
      Runner.Run;
    except
      on E: Exception do Result.Raised := string(E.Message);
      on E: TNoException do Result.Raised := string(E.ClassName);
    end;
    Result.Log := Suite.FLog;
    Result.Count := Runner.Results.Count;
    if Result.Count > 0 then Result.First := Runner.Results[0];
  finally
    Runner.Free;
  end;
end;

procedure TRunnerTests.SetupTests;
begin
  Test('a failed string assertion shows both strings in full',
    TestStringMismatchShowsBothStrings);
  Test('a failed assertion shows non-ASCII text',
    TestNonAsciiMismatchShowsText);
  Test('a failure keeps its own message and detail',
    TestFailuresKeepTheirDetail);
  Test('an object that is no exception leaves the run after AfterEach',
    TestNonExceptionLeavesTheRunAfterCleanup);
  Test('AfterAll runs once and its failure leaves the run',
    TestAfterAllRunsOnce);
  Test('a failed BeforeAll skips the tests and AfterAll',
    TestFailedBeforeAllSkipsTheRest);
  Test('a silent run writes nothing and leaves the program alone',
    TestSilentRunLeavesTheProgramAlone);
  Test('a run prints the detail below the message', TestRunPrintsTheDetail);
end;

procedure TRunnerTests.TestStringMismatchShowsBothStrings;

  procedure ExpectMismatch(const AKind: Integer);
  var
    Shown: string;
  begin
    Shown := '';
    try
      case AKind of
        0: Expect<string>(ACTUAL_TEXT).ToBe(EXPECTED_TEXT);
        1: Expect<AnsiString>(ACTUAL_TEXT).ToBe(EXPECTED_TEXT);
        2: Expect<WideString>(ACTUAL_TEXT).ToBe(EXPECTED_TEXT);
        3: Expect<ShortString>(ACTUAL_TEXT).ToBe(EXPECTED_TEXT);
      end;
    except
      on E: ETestAssertionError do Shown := string(E.Message);
    end;
    Expect<string>(Shown).ToBe(MISMATCH);
  end;

var
  Kind: Integer;
begin
  for Kind := 0 to 3 do ExpectMismatch(Kind);
end;

procedure TRunnerTests.TestNonAsciiMismatchShowsText;
var
  Actual, Expected, Shown: string;
  Saved: TSystemCodePage;
begin
  { An exception's message is an AnsiString in the system code page. }
  Actual := 'caf' + WideChar($00E9);
  Expected := WideChar($00FC) + 'ber';
  Shown := '';
  Saved := DefaultSystemCodePage;
  DefaultSystemCodePage := CP_UTF8;
  try
    try
      Expect<string>(Actual).ToBe(Expected);
    except
      on E: ETestAssertionError do Shown := string(E.Message);
    end;
  finally
    DefaultSystemCodePage := Saved;
  end;
  Expect<Boolean>(Shown = 'Expected "' + Actual + '" to be "' + Expected + '"')
    .ToBe(True);
end;

procedure TRunnerTests.TestFailuresKeepTheirDetail;

  procedure ExpectFailure(const ABeforeEach, ABody, AAfterEach: TStep;
    const AMessage, ADetail, ALog: string);
  var
    Outcome: TOutcome;
  begin
    Outcome := RunScript(stPass, ABeforeEach, ABody, AAfterEach, stPass);
    Expect<Boolean>(Outcome.First.Status = tsFail).ToBe(True);
    Expect<string>(Outcome.First.ErrorMessage).ToBe(AMessage);
    Expect<string>(Outcome.First.ErrorDetail).ToBe(ADetail);
    Expect<string>(Outcome.Log).ToBe('beforeAll;' + ALog + 'afterAll;');
    Expect<Integer>(Outcome.Count).ToBe(2);
  end;

const
  ALL_CALLS = 'beforeEach;body;afterEach;';
begin
  ExpectFailure(stPass, stAssert, stPass, 'Expected 1 to be 2', '', ALL_CALLS);
  ExpectFailure(stPass, stRaise, stPass, 'body failed', '', ALL_CALLS);
  ExpectFailure(stPass, stDetailed, stPass, 'body failed', 'body context',
    ALL_CALLS);
  { AfterEach's own failure fails a passing test, whatever it raised. }
  ExpectFailure(stPass, stPass, stDetailed, 'afterEach failed',
    'afterEach context', ALL_CALLS);
  ExpectFailure(stPass, stPass, stObject, 'TNoException', '', ALL_CALLS);
  { After a failed test it is only added to the message. }
  ExpectFailure(stPass, stDetailed, stDetailed,
    'body failed (AfterEach also failed: afterEach failed)', 'body context',
    ALL_CALLS);
  ExpectFailure(stPass, stRaise, stObject,
    'body failed (AfterEach also failed: TNoException)', '', ALL_CALLS);
  { A failed BeforeEach skips the test and AfterEach. }
  ExpectFailure(stDetailed, stPass, stPass, 'beforeEach failed',
    'beforeEach context', 'beforeEach;');
end;

procedure TRunnerTests.TestNonExceptionLeavesTheRunAfterCleanup;
var
  AfterEach: TStep;
  Outcome: TOutcome;
begin
  for AfterEach in [stPass, stRaise] do
  begin
    Outcome := RunScript(stPass, stPass, stObject, AfterEach, stPass);
    Expect<string>(Outcome.Raised).ToBe('TNoException');
    Expect<string>(Outcome.Log).ToBe(
      'beforeAll;beforeEach;body;afterEach;afterAll;');
    Expect<Integer>(Outcome.Count).ToBe(0);
  end;
end;

procedure TRunnerTests.TestAfterAllRunsOnce;
const
  CALLS = 'beforeAll;beforeEach;body;afterEach;afterAll;';
var
  Outcome: TOutcome;
begin
  Outcome := RunScript(stPass, stPass, stPass, stPass, stPass);
  Expect<string>(Outcome.Log).ToBe(CALLS);
  Expect<string>(Outcome.Raised).ToBe('');
  Expect<Integer>(Outcome.Count).ToBe(2);

  Outcome := RunScript(stPass, stPass, stPass, stPass, stRaise);
  Expect<string>(Outcome.Log).ToBe(CALLS);
  Expect<string>(Outcome.Raised).ToBe('afterAll failed');
  Expect<Integer>(Outcome.Count).ToBe(1);

  Outcome := RunScript(stPass, stPass, stObject, stPass, stRaise);
  Expect<string>(Outcome.Log).ToBe(CALLS);
  Expect<string>(Outcome.Raised).ToBe('afterAll failed');
  Expect<Integer>(Outcome.Count).ToBe(0);
end;

procedure TRunnerTests.TestFailedBeforeAllSkipsTheRest;
var
  Outcome: TOutcome;
begin
  Outcome := RunScript(stRaise, stPass, stPass, stPass, stPass);
  Expect<string>(Outcome.Log).ToBe('beforeAll;');
  Expect<string>(Outcome.Raised).ToBe('beforeAll failed');
  Expect<Integer>(Outcome.Count).ToBe(0);
end;

{ What ARunner writes to standard output. }
function CapturedRun(const ARunner: TTestRunner): string;
var
  Handle: TextFile;
  Line, Path: string;
  SavedOutput: Text;
begin
  Path := UniqueTempFileName('tpl-runner-');
  try
    Flush(Output);
    SavedOutput := Output;
    AssignFile(Output, Path);
    Rewrite(Output);
    try
      ARunner.Run;
    finally
      CloseFile(Output);
      Output := SavedOutput;
    end;
    Result := '';
    AssignFile(Handle, Path);
    Reset(Handle);
    try
      while not EOF(Handle) do
      begin
        ReadLn(Handle, Line);
        Result := Result + Line + #10;
      end;
    finally
      CloseFile(Handle);
    end;
  finally
    RemoveTempTree(Path);
  end;
end;

procedure TRunnerTests.TestSilentRunLeavesTheProgramAlone;
var
  Runner: TTestRunner;
  Suite: TScriptedSuite;
begin
  Runner := TTestRunner.Create;
  try
    Expect<Boolean>(Runner.Silent).ToBe(False);
    Runner.Silent := True;
    Suite := TScriptedSuite.Create('silent suite');
    Suite.FBody := stRaise;
    Runner.AddSuite(Suite);
    Expect<string>(CapturedRun(Runner)).ToBe('');
    Expect<Boolean>(Runner.Results[0].Status = tsFail).ToBe(True);
  finally
    Runner.Free;
  end;
  { The failure belongs to this test, which has not failed. }
  Expect<Integer>(ExitCode).ToBe(0);
  Expect<Boolean>(_ActiveTestSuite = Self).ToBe(True);
end;

procedure TRunnerTests.TestRunPrintsTheDetail;
var
  Runner: TTestRunner;
  Shown: string;
  Suite: TScriptedSuite;
begin
  Runner := TTestRunner.Create;
  try
    Suite := TScriptedSuite.Create('printed suite');
    Suite.FBody := stDetailed;
    Runner.AddSuite(Suite);
    Shown := CapturedRun(Runner);
  finally
    { This runner is not silent, so its failure set the exit code. }
    ExitCode := 0;
    Runner.Free;
  end;
  Expect<Boolean>(Pos('    Error: body failed'#10'    Detail: body context'#10,
    Shown) > 0).ToBe(True);
end;

begin
  TestErrorDetail := @DetailOf;
  TestRunnerProgram.AddSuite(TRunnerTests.Create('test runner'));
  TestRunnerProgram.Run;
end.

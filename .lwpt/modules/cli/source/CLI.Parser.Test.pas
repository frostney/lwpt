{ CLI.Parser.Test — option syntax over real argv and over argument arrays.

  ParseCommandLine reads the process's own arguments, so each of its
  tests spawns this binary in child mode with the argv shape under test.
  The child registers a representative option table, parses its own argv,
  and checks the resulting option objects and positionals.

  ParseArguments, LeadingFlagGiven, FlagGiven and EndOfOptionsIndex take the arguments
  as an array, so the end-of-options marker and stop-at-first-positional
  cases run in-process. }

program CLI.Parser.Test;

{$I Shared.inc}

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  Classes,
  Process,
  SysUtils,

  CLI.Options,
  CLI.Parser,
  TestingPascalLibrary;

const
  CHILD_MODE = '--child';
  {$IFDEF MSWINDOWS}
  RAW_COMMAND_LINE_SCENARIO = 'raw-command-line';
  {$ENDIF}
  { Each child parses its argv and exits at once. }
  CHILD_TIMEOUT_MILLISECONDS = 60000;

type
  TCLIParserSuite = class(TTestSuite)
  private
    function RunChild(const AScenario: string;
      const AArguments: array of string): Integer;
  public
    procedure SetupTests; override;
    procedure TestSeparatedValuedShortOption;
    procedure TestSeparatedShortValueMayStartWithHyphen;
    procedure TestAttachedAndSeparatedRepeatableShortOptions;
    procedure TestAttachedValueRequiresOptIn;
    procedure TestMissingShortValue;
    procedure TestUnknownShortOption;
    procedure TestStrictSingleDashOverProcessArguments;
    procedure TestValuelessShortFlag;
    procedure TestLongEqualsValueUnchanged;
    procedure TestLongSeparatedValueUnchanged;
    procedure TestCommandLineArgumentsStartAtTheGivenPosition;
    {$IFDEF MSWINDOWS}
    procedure TestCommandLineIsReadAsWindowsReadsIt;
    {$ENDIF}
  end;

  TCLIParserArgumentsSuite = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestOptionsAreReadAfterPositionalsByDefault;
    procedure TestEndOfOptionsMarkerMakesTheRestPositional;
    {$IFDEF CLI_UNICODE_STRINGS}
    procedure TestAnUnpairedSurrogateIsRefused;
    {$ENDIF}
    procedure TestEndOfOptionsMarkerIsNotAPositional;
    procedure TestEndOfOptionsMarkerInValuePosition;
    procedure TestEndOfOptionsIndexFollowsTheParser;
    procedure TestStopAtFirstPositionalPassesTheRestThrough;
    procedure TestStopAtFirstPositionalConsumesOnlyALeadingMarker;
    procedure TestStopAtFirstPositionalRejectsLeadingUnknownOptions;
    procedure TestStopAtFirstPositionalEndsAtAnUnmatchedDashToken;
    procedure TestOptionalValueOptionTakesAValueOnlyWithEquals;
    procedure TestOptionalValueSubclassAndDirectCalls;
    procedure TestApplyExplicitTellsEqualsFromNoValue;
    procedure TestApplyOnlySubclassesKeepWorking;
    procedure TestConsumesSeparateValueDefaults;
    procedure TestUnknownDashWordsArePositionalByDefault;
    procedure TestStrictSingleDashRejectsUnknownDashWords;
    procedure TestStrictSingleDashKeepsNumbersValuesAndOperands;
    procedure TestStrictSingleDashWithStopAtFirstPositional;
    procedure TestLeadingFlagGivenBeforeTheFirstPositional;
    procedure TestLeadingFlagNotGivenPastTheEndOfOptions;
    procedure TestLeadingFlagGivenAppliesNothing;
    procedure TestFlagGivenAnywhereBeforeTheEndOfOptions;
    procedure TestFlagGivenSkipsAValueAnOptionTakes;
  end;

  { The rules a program opts in to, each against the default reading. }
  TCLIParserRulesSuite = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestFlagsIgnoreAValueByDefault;
    procedure TestFlagsTakeNoValue;
    procedure TestSeparateValueUnlessOption;
    procedure TestAttachedShortValueAfterEquals;
    procedure TestRejectionsAreUsageErrors;
    procedure TestRulesNameTheOlderParameters;
    procedure TestScansReadUnderTheSameRules;
  end;

  { Records each ApplyExplicit call as `<value>|<has equals>`. }
  TRecordingFlag = class(TFlagOption)
  public
    Calls: string;
    procedure ApplyExplicit(const AValue: string;
      const AHasEquals: Boolean); override;
  end;

  TRecordingString = class(TStringOption)
  public
    Calls: string;
    procedure ApplyExplicit(const AValue: string;
      const AHasEquals: Boolean); override;
  end;

  { A flag subclass that reads its value in Apply only, the way a host
    had to before ApplyExplicit existed. }
  TApplyOnlyFlag = class(TFlagOption)
  public
    Seen: string;
    procedure Apply(const AValue: string); override;
  end;

  { An optional-value option whose Apply override changes the value. }
  TUpperOptional = class(TOptionalStringOption)
  public
    ApplyCalls: Integer;
    procedure Apply(const AValue: string); override;
  end;

  TTestColor = (tcRed, tcGreen);

  { A representative option table for the in-process tests. }
  TParserFixture = class
  public
    Options: TOptionArray;
    Output: TStringOption;
    Define: TRepeatableOption;
    Verbose: TFlagOption;
    constructor Create;
    destructor Destroy; override;
    { ParseArguments, with the positionals joined by `|`. }
    function Parse(const AArguments: array of string;
      const AStopAtFirstPositional: Boolean = False;
      const AStrictSingleDash: Boolean = False): string; overload;
    function Parse(const AArguments: array of string;
      const ARules: TParseRules): string; overload;
    { The TParseError message ParseArguments raises, or '' for none. }
    function ParseError(const AArguments: array of string;
      const AStopAtFirstPositional: Boolean = False;
      const AStrictSingleDash: Boolean = False): string; overload;
    { The same under ARules, led by `usage: ` for a TCLIUsageError. }
    function ParseError(const AArguments: array of string;
      const ARules: TParseRules): string; overload;
    function HelpGiven(const AArguments: array of string): Boolean;
    { FlagGiven for --help, -h and the word `help`. }
    function HelpAnywhere(const AArguments: array of string): Boolean;
  end;

const
  POSITIONAL_SEPARATOR = '|';
  HELP_LONG_NAME = 'help';
  HELP_SHORT_NAME = 'h';

function RecordedCall(const AValue: string;
  const AHasEquals: Boolean): string;
begin
  Result := AValue + '|' + BoolToStr(AHasEquals, 'equals', 'none') + ';';
end;

procedure TRecordingFlag.ApplyExplicit(const AValue: string;
  const AHasEquals: Boolean);
begin
  inherited ApplyExplicit(AValue, AHasEquals);
  Calls := Calls + RecordedCall(AValue, AHasEquals);
end;

procedure TRecordingString.ApplyExplicit(const AValue: string;
  const AHasEquals: Boolean);
begin
  inherited ApplyExplicit(AValue, AHasEquals);
  Calls := Calls + RecordedCall(AValue, AHasEquals);
end;

procedure TApplyOnlyFlag.Apply(const AValue: string);
begin
  inherited Apply(AValue);
  Seen := AValue;
end;

procedure TUpperOptional.Apply(const AValue: string);
begin
  inherited Apply(UpperCase(AValue));
  Inc(ApplyCalls);
end;

{ The positionals ParseArguments returned, joined by `|`; frees them. }
function JoinedPositionals(const APositionals: TStringList): string;
var
  I: Integer;
begin
  Result := '';
  try
    for I := 0 to APositionals.Count - 1 do
    begin
      if I > 0 then Result := Result + POSITIONAL_SEPARATOR;
      Result := Result + APositionals[I];
    end;
  finally
    APositionals.Free;
  end;
end;

{ ParseArguments over AOptions, with the positionals joined by `|`. }
function ParseWith(const AArguments: array of string;
  const AOptions: array of TOptionBase): string;
var
  Options: TOptionArray;
  I: Integer;
begin
  SetLength(Options, Length(AOptions));
  for I := 0 to High(AOptions) do
    Options[I] := AOptions[I];
  Result := JoinedPositionals(ParseArguments(AArguments, Options));
end;

constructor TParserFixture.Create;
begin
  inherited Create;
  Output := TStringOption.Create('output', 'output path');
  Output.ShortName := 'o';
  Define := TRepeatableOption.Create('define', 'conditional symbol');
  Define.ShortName := 'd';
  Define.AllowAttachedShortValue := True;
  Verbose := TFlagOption.Create('verbose', 'say more');
  Verbose.ShortName := 'V';
  SetLength(Options, 3);
  Options[0] := Output;
  Options[1] := Define;
  Options[2] := Verbose;
end;

destructor TParserFixture.Destroy;
begin
  Verbose.Free;
  Define.Free;
  Output.Free;
  inherited Destroy;
end;

function TParserFixture.Parse(const AArguments: array of string;
  const AStopAtFirstPositional: Boolean = False;
  const AStrictSingleDash: Boolean = False): string;
begin
  Result := JoinedPositionals(ParseArguments(AArguments, Options,
    AStopAtFirstPositional, AStrictSingleDash));
end;

function TParserFixture.ParseError(const AArguments: array of string;
  const AStopAtFirstPositional: Boolean = False;
  const AStrictSingleDash: Boolean = False): string;
begin
  Result := '';
  try
    Parse(AArguments, AStopAtFirstPositional, AStrictSingleDash);
  except
    on E: TParseError do Result := E.Message;
  end;
end;

function TParserFixture.Parse(const AArguments: array of string;
  const ARules: TParseRules): string;
begin
  Result := JoinedPositionals(ParseArguments(AArguments, Options, ARules));
end;

function TParserFixture.ParseError(const AArguments: array of string;
  const ARules: TParseRules): string;
begin
  Result := '';
  try
    Parse(AArguments, ARules);
  except
    on E: TCLIUsageError do Result := 'usage: ' + E.Message;
    on E: TParseError do Result := E.Message;
  end;
end;

function TParserFixture.HelpGiven(
  const AArguments: array of string): Boolean;
begin
  Result := LeadingFlagGiven(AArguments, Options, HELP_LONG_NAME,
    HELP_SHORT_NAME);
end;

function TParserFixture.HelpAnywhere(
  const AArguments: array of string): Boolean;
begin
  Result := FlagGiven(AArguments, Options, HELP_LONG_NAME, HELP_SHORT_NAME,
    HELP_LONG_NAME);
end;

function ScenarioFailure(const AMessage: string): Integer;
begin
  WriteLn(ErrOutput, AMessage);
  Result := 1;
end;

{ The child's own arguments start at position 3, after the mode word and
  the scenario name. }
function RunCommandLineArgumentsScenario: Integer;
var
  Arguments: TCommandLineArguments;
begin
  Arguments := GetCommandLineArguments(3);
  if Length(Arguments) <> 3 then
    Exit(ScenarioFailure('wrong argument count from position 3'));
  if (Arguments[0] <> 'first') or (Arguments[1] <> '--') or
     (Arguments[2] <> '-last') then
    Exit(ScenarioFailure('arguments from position 3 differ from argv'));
  if Length(GetCommandLineArguments) <> ParamCount then
    Exit(ScenarioFailure('default position does not start at argv[1]'));
  if Length(GetCommandLineArguments(ParamCount + 1)) <> 0 then
    Exit(ScenarioFailure('a position past argv is not empty'));
  Result := 0;
end;

{$IFDEF MSWINDOWS}
{ U+6E90 and U+1F389 together are in no Windows code page but UTF-8. }
function WideText: UnicodeString;
begin
  Result := 'a ';
  Result := Result + WideChar($6E90) + WideChar($D83C) + WideChar($DF89);
end;

{ What the parent of the scenario below writes after the scenario's name. }
function RawCommandLineTail: UnicodeString;
begin
  Result := 'it''s.pas --mode=release test "" "C:\O''Neil\my dir\\" C:\dir\ '
    + '''a b'' "say \"hi\"" "' + WideText + '" last "--it''s \"new\""';
end;

function RunRawCommandLineScenario: Integer;
const
  FIRST_ARGUMENT = 3;
  WIDE_ARGUMENT = 9;
  UNKNOWN_OPTION = 11;
  EXPECTED: array[0..11] of string = ('it''s.pas', '--mode=release', 'test',
    '', 'C:\O''Neil\my dir\', 'C:\dir\', '''a', 'b''', 'say "hi"', '', 'last',
    '--it''s "new"');
  REJECTION = 'Unknown option: --it''s "new"';
var
  Arguments: TCommandLineArguments;
  Fixture: TParserFixture;
  Plain, Usage: string;
  Wanted: UnicodeString;
  I: Integer;
begin
  Arguments := GetCommandLineArguments(FIRST_ARGUMENT);
  if Length(Arguments) <> Length(EXPECTED) then
    Exit(ScenarioFailure('wrong argument count: '
      + IntToStr(Length(Arguments))));
  for I := 0 to High(EXPECTED) do
  begin
    if I = WIDE_ARGUMENT then
      Wanted := WideText
    else
      Wanted := UnicodeString(EXPECTED[I]);
    if UnicodeString(Arguments[I]) <> Wanted then
      Exit(ScenarioFailure('argument ' + IntToStr(I) + ' is '
        + Arguments[I]));
  end;
  if GetCommandLineArguments(0)[0] <> ParamStr(0) then
    Exit(ScenarioFailure('position 0 is not the program''s path'));
  Fixture := TParserFixture.Create;
  try
    Plain := Fixture.ParseError([Arguments[UNKNOWN_OPTION]], []);
    Usage := Fixture.ParseError([Arguments[UNKNOWN_OPTION]],
      [prRejectionsAreUsageErrors]);
  finally
    Fixture.Free;
  end;
  if (Plain <> REJECTION) or (Usage <> 'usage: ' + REJECTION) then
    Exit(ScenarioFailure('rejected as ' + Plain + ' and ' + Usage));
  Result := 0;
end;
{$ENDIF}

function RunParserScenario(const AScenario: string): Integer;
var
  Options: TOptionArray;
  OutputOption: TStringOption;
  ShortFOption, UnitDirectoryOption, DefineOption: TRepeatableOption;
  HelpOption: TFlagOption;
  Positionals: TStringList;
  ExpectedError: string;
begin
  SetLength(Options, 5);
  OutputOption := TStringOption.Create('output', 'output path');
  OutputOption.ShortName := 'o';
  Options[0] := OutputOption;

  ShortFOption := TRepeatableOption.Create('framework', 'framework');
  ShortFOption.ShortName := 'F';
  ShortFOption.AllowAttachedShortValue := True;
  Options[1] := ShortFOption;

  UnitDirectoryOption := TRepeatableOption.Create(
    'unit-directory', 'unit directory');
  UnitDirectoryOption.ShortName := 'Fu';
  UnitDirectoryOption.AllowAttachedShortValue := True;
  Options[2] := UnitDirectoryOption;

  DefineOption := TRepeatableOption.Create('define', 'conditional symbol');
  DefineOption.ShortName := 'd';
  DefineOption.AllowAttachedShortValue := True;
  Options[3] := DefineOption;

  HelpOption := TFlagOption.Create('help', 'show help');
  HelpOption.ShortName := 'h';
  Options[4] := HelpOption;

  Positionals := nil;
  ExpectedError := '';
  if AScenario = 'missing-value' then
    ExpectedError := '-o requires a value'
  else if AScenario = 'unknown-option' then
    ExpectedError := 'Unknown option: -x'
  else if AScenario = 'strict-unknown-word' then
    ExpectedError := 'Unknown option: -verify';

  try
    try
      Positionals := ParseCommandLine(Options, 3,
        AScenario = 'strict-unknown-word');
    except
      on E: TParseError do
      begin
        if (ExpectedError <> '') and (E.Message = ExpectedError) then
          Exit(0);
        Exit(ScenarioFailure('unexpected parse error: ' + E.Message));
      end;
    end;

    if ExpectedError <> '' then
      Exit(ScenarioFailure('expected parse error: ' + ExpectedError));

    if AScenario = 'separated-value' then
    begin
      if OutputOption.ValueOr('') <> 'out.wasm' then
        Exit(ScenarioFailure('-o did not bind its separated value'));
      if (Positionals.Count <> 1) or
         (Positionals[0] <> 'input.pas') then
        Exit(ScenarioFailure('-o value leaked into positionals'));
    end
    else if AScenario = 'hyphen-value' then
    begin
      if OutputOption.ValueOr('') <> '-generated.wasm' then
        Exit(ScenarioFailure('-o rejected a hyphen-leading value'));
    end
    else if AScenario = 'attached-repeatable' then
    begin
      if ShortFOption.Values.Count <> 0 then
        Exit(ScenarioFailure('-Fu matched the shorter -F prefix'));
      if (UnitDirectoryOption.Values.Count <> 2) or
         (UnitDirectoryOption.Values[0] <> 'source') or
         (UnitDirectoryOption.Values[1] <> 'lib') then
        Exit(ScenarioFailure('-Fu values were not parsed in order'));
      if (DefineOption.Values.Count <> 2) or
         (DefineOption.Values[0] <> 'DEBUG') or
         (DefineOption.Values[1] <> 'TRACE') then
        Exit(ScenarioFailure('-d values were not parsed in order'));
    end
    else if AScenario = 'attached-requires-opt-in' then
    begin
      if OutputOption.Present then
        Exit(ScenarioFailure('-o accepted an attached value without opt-in'));
      if (Positionals.Count <> 1) or
         (Positionals[0] <> '-oout.wasm') then
        Exit(ScenarioFailure('unmatched attached token changed behavior'));
    end
    else if AScenario = 'short-flag' then
    begin
      if not HelpOption.Present then
        Exit(ScenarioFailure('-h did not set the flag'));
    end
    else if (AScenario = 'long-equals') or
            (AScenario = 'long-separated') then
    begin
      if OutputOption.ValueOr('') <> 'out.wasm' then
        Exit(ScenarioFailure('--output did not bind its value'));
    end
    else
      Exit(ScenarioFailure('unknown scenario: ' + AScenario));

    Result := 0;
  finally
    Positionals.Free;
    HelpOption.Free;
    DefineOption.Free;
    UnitDirectoryOption.Free;
    ShortFOption.Free;
    OutputOption.Free;
  end;
end;

{$IFDEF MSWINDOWS}
{ Declared here rather than through the Windows unit, which would shadow
  SysUtils routines. }
function TerminateChildHandle(AProcess: THandle;
  AExitCode: LongWord): LongBool; stdcall;
  external 'kernel32.dll' name 'TerminateProcess';
{$ENDIF}

{ A bounded replacement for poWaitOnExit, which waits forever for a child
  that never exits. Running is a nonblocking status query that also reaps
  the child on Unix, so ExitCode then decodes its status. A child past the
  deadline is killed and reported as an error. }
function FinishChildWithin(AProcess: TProcess;
  const ATimeoutMilliseconds: QWord): Integer;
var
  StartedAt: QWord;
begin
  StartedAt := GetTickCount64;
  while AProcess.Running
    and (GetTickCount64 - StartedAt < ATimeoutMilliseconds) do
    Sleep(10);
  if AProcess.Running then
  begin
    {$IFDEF UNIX}
    FpKill(AProcess.ProcessID, SIGKILL);
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    TerminateChildHandle(AProcess.ProcessHandle, 1);
    {$ENDIF}
    StartedAt := GetTickCount64;
    while AProcess.Running and (GetTickCount64 - StartedAt < 2000) do
      Sleep(10);
    raise Exception.CreateFmt('child %s did not exit within %d ms',
      [AProcess.Executable, ATimeoutMilliseconds]);
  end;
  Result := AProcess.ExitCode;
  if (Result = 0) and (AProcess.ExitStatus <> 0) then
    Result := AProcess.ExitStatus;
end;

function TCLIParserSuite.RunChild(const AScenario: string;
  const AArguments: array of string): Integer;
var
  ProcessInstance: TProcess;
  I: Integer;
begin
  ProcessInstance := TProcess.Create(nil);
  try
    ProcessInstance.Executable := ExpandFileName(ParamStr(0));
    ProcessInstance.Parameters.Add(CHILD_MODE);
    ProcessInstance.Parameters.Add(AScenario);
    for I := 0 to High(AArguments) do
      ProcessInstance.Parameters.Add(AArguments[I]);
    ProcessInstance.Execute;
    Result := FinishChildWithin(ProcessInstance, CHILD_TIMEOUT_MILLISECONDS);
  finally
    ProcessInstance.Free;
  end;
end;

procedure TCLIParserSuite.TestSeparatedValuedShortOption;
begin
  Expect<Integer>(RunChild('separated-value',
    ['-o', 'out.wasm', 'input.pas'])).ToBe(0);
end;

procedure TCLIParserSuite.TestAttachedAndSeparatedRepeatableShortOptions;
begin
  Expect<Integer>(RunChild('attached-repeatable',
    ['-Fusource', '-Fu', 'lib', '-dDEBUG', '-d', 'TRACE'])).ToBe(0);
end;

procedure TCLIParserSuite.TestSeparatedShortValueMayStartWithHyphen;
begin
  Expect<Integer>(RunChild('hyphen-value',
    ['-o', '-generated.wasm'])).ToBe(0);
end;

procedure TCLIParserSuite.TestAttachedValueRequiresOptIn;
begin
  Expect<Integer>(RunChild('attached-requires-opt-in',
    ['-oout.wasm'])).ToBe(0);
end;

procedure TCLIParserSuite.TestMissingShortValue;
begin
  Expect<Integer>(RunChild('missing-value', ['-o'])).ToBe(0);
end;

procedure TCLIParserSuite.TestUnknownShortOption;
begin
  Expect<Integer>(RunChild('unknown-option', ['-x'])).ToBe(0);
end;

procedure TCLIParserSuite.TestStrictSingleDashOverProcessArguments;
begin
  Expect<Integer>(RunChild('strict-unknown-word', ['main.x',
    '-verify'])).ToBe(0);
end;

procedure TCLIParserSuite.TestValuelessShortFlag;
begin
  Expect<Integer>(RunChild('short-flag', ['-h'])).ToBe(0);
end;

procedure TCLIParserSuite.TestLongEqualsValueUnchanged;
begin
  Expect<Integer>(RunChild('long-equals',
    ['--output=out.wasm'])).ToBe(0);
end;

procedure TCLIParserSuite.TestLongSeparatedValueUnchanged;
begin
  Expect<Integer>(RunChild('long-separated',
    ['--output', 'out.wasm'])).ToBe(0);
end;

procedure TCLIParserSuite.TestCommandLineArgumentsStartAtTheGivenPosition;
begin
  Expect<Integer>(RunChild('command-line-arguments',
    ['first', '--', '-last'])).ToBe(0);
end;

{$IFDEF MSWINDOWS}
{ In FPC 3.3.1, ParamStr gives `its.pas --mode=release test ...` for this line
  (#732). The child gets the line as it stands: TProcess puts quotes of its own
  around a parameter. A batch file that calls `"%~dp0"app.exe` quotes only the front of
  the program's path. }
procedure TCLIParserSuite.TestCommandLineIsReadAsWindowsReadsIt;

  procedure ExpectRead(const AProgram: string);
  var
    Child: TProcess;
    Line: RawByteString;
  begin
    Child := TProcess.Create(nil);
    try
      Line := UTF8Encode(UnicodeString(AProgram + ' ' + CHILD_MODE + ' '
        + RAW_COMMAND_LINE_SCENARIO + ' ') + RawCommandLineTail);
      {$PUSH}
      {$WARN SYMBOL_DEPRECATED OFF}
      Child.ApplicationName := ExpandFileName(ParamStr(0));
      Child.CommandLine := Line;
      {$POP}
      Child.Execute;
      Expect<Integer>(FinishChildWithin(Child,
        CHILD_TIMEOUT_MILLISECONDS)).ToBe(0);
    finally
      Child.Free;
    end;
  end;

  procedure ExpectSplit(const ALine, AItems: string);
  var
    Items: TWindowsArguments;
    Joined: UnicodeString;
    I: Integer;
  begin
    Items := SplitCommandLine(UnicodeString(ALine));
    Joined := Items[0];
    for I := 1 to High(Items) do
      Joined := Joined + '|' + Items[I];
    Expect<string>(string(Joined)).ToBe(AItems);
  end;

begin
  ExpectRead('"' + ExpandFileName(ParamStr(0)) + '"');
  ExpectRead('"' + ExtractFilePath(ExpandFileName(ParamStr(0))) + '"'
    + ExtractFileName(ParamStr(0)));

  ExpectSplit('"C:\my dir"\app.exe build "a b"', 'C:\my dir\app.exe|build|a b');
  ExpectSplit('"C:\my dir\"app.exe build', 'C:\my dir\app.exe|build');
  ExpectSplit('C:\my" "dir\app.exe'#9'build ', 'C:\my dir\app.exe|build');
  ExpectSplit('"C:\my dir\app.exe" "" x', 'C:\my dir\app.exe||x');
  ExpectSplit('app.exe', 'app.exe');
  ExpectSplit('"C:\my dir\app.exe build', 'C:\my dir\app.exe build');
  ExpectSplit(' app.exe build', '|app.exe|build');
end;
{$ENDIF}

procedure TCLIParserArgumentsSuite.TestOptionsAreReadAfterPositionalsByDefault;
var
  Fixture: TParserFixture;
begin
  Fixture := TParserFixture.Create;
  try
    Expect<string>(Fixture.Parse(['main.x', '--verbose', 'other',
      '-o', 'out'])).ToBe('main.x|other');
    Expect<Boolean>(Fixture.Verbose.Present).ToBe(True);
    Expect<string>(Fixture.Output.ValueOr('')).ToBe('out');
  finally
    Fixture.Free;
  end;
end;

procedure TCLIParserArgumentsSuite.TestEndOfOptionsMarkerMakesTheRestPositional;
var
  Fixture: TParserFixture;
begin
  Fixture := TParserFixture.Create;
  try
    Expect<string>(Fixture.Parse(['--verbose', 'first', '--', '--output',
      'out', '-dDEBUG', '--unknown', '-x', '--', 'help'])).ToBe(
      'first|--output|out|-dDEBUG|--unknown|-x|--|help');
    Expect<Boolean>(Fixture.Verbose.Present).ToBe(True);
    Expect<Boolean>(Fixture.Output.Present).ToBe(False);
    Expect<Integer>(Fixture.Define.Values.Count).ToBe(0);
  finally
    Fixture.Free;
  end;
end;

{$IFDEF CLI_UNICODE_STRINGS}
{ The positionals are 8-bit text, which has no unpaired surrogate: the
  argument would come back naming another file. }
procedure TCLIParserArgumentsSuite.TestAnUnpairedSurrogateIsRefused;
const
  REFUSAL = 'Invalid argument: a';
var
  Fixture: TParserFixture;
  Lone: string;
begin
  { at run time: a constant is converted by the compiler }
  Lone := 'a';
  Lone := Lone + Char($D800) + '.js';
  Fixture := TParserFixture.Create;
  try
    Expect<Integer>(Pos(REFUSAL, Fixture.ParseError(['first', Lone]))).ToBe(1);
    Expect<Integer>(Pos(REFUSAL, Fixture.ParseError(['--', Lone]))).ToBe(1);
    Expect<Integer>(Pos('usage: ' + REFUSAL, Fixture.ParseError(
      ['first', Lone], [prRejectionsAreUsageErrors]))).ToBe(1);
    Expect<Integer>(Pos('usage: ' + REFUSAL, Fixture.ParseError(
      ['--', Lone], [prRejectionsAreUsageErrors]))).ToBe(1);
    Expect<Integer>(Pos('usage: ' + REFUSAL, Fixture.ParseError(
      ['first', Lone], [prRejectionsAreUsageErrors,
      prStopAtFirstPositional]))).ToBe(1);
    Expect<Integer>(Pos('Invalid value for --define: a',
      Fixture.ParseError(['--define', Lone]))).ToBe(1);
    Expect<Integer>(Pos('Invalid value for --define: a', Fixture.ParseError(
      ['--define', Lone], [prRejectionsAreUsageErrors]))).ToBe(1);
    Expect<string>(Fixture.ParseError(['--output', Lone, 'first'])).ToBe('');
    Expect<Boolean>(Fixture.Output.Value = Lone).ToBe(True);
  finally
    Fixture.Free;
  end;
end;
{$ENDIF}

procedure TCLIParserArgumentsSuite.TestEndOfOptionsMarkerIsNotAPositional;
var
  Fixture: TParserFixture;
begin
  Fixture := TParserFixture.Create;
  try
    Expect<string>(Fixture.Parse(['--'])).ToBe('');
    Expect<string>(Fixture.Parse(['--verbose', '--'])).ToBe('');
    Expect<string>(Fixture.Parse(['first', '--', 'second'])).ToBe(
      'first|second');
  finally
    Fixture.Free;
  end;
end;

procedure TCLIParserArgumentsSuite.TestEndOfOptionsMarkerInValuePosition;
var
  Fixture: TParserFixture;
begin
  Fixture := TParserFixture.Create;
  try
    { A separated long value never begins with a hyphen, so the marker
      is not taken for one. }
    Expect<string>(Fixture.ParseError(['--output', '--', 'out'])).ToBe(
      '--output requires a value');
    { A separated short value may begin with a hyphen, the marker
      included. }
    Expect<string>(Fixture.Parse(['-o', '--', '--verbose'])).ToBe('');
    Expect<string>(Fixture.Output.ValueOr('')).ToBe('--');
    Expect<Boolean>(Fixture.Verbose.Present).ToBe(True);
  finally
    Fixture.Free;
  end;
end;

procedure TCLIParserArgumentsSuite.TestEndOfOptionsIndexFollowsTheParser;
var
  Fixture: TParserFixture;

  function Trailing(const AArgs: array of string;
    const APassThrough: Boolean = False): Integer;
  var
    Values: TStringList;
  begin
    Values := ParseArguments(AArgs, Fixture.Options, APassThrough);
    try
      Result := ArgumentsAfterMarker(Values);
    finally
      Values.Free;
    end;
  end;

begin
  Fixture := TParserFixture.Create;
  try
    Expect<Integer>(EndOfOptionsIndex([], Fixture.Options)).ToBe(0);
    Expect<Integer>(EndOfOptionsIndex(['first', 'second'],
      Fixture.Options)).ToBe(2);
    Expect<Integer>(EndOfOptionsIndex(['first', '--', 'second', '--'],
      Fixture.Options)).ToBe(1);
    Expect<Integer>(EndOfOptionsIndex(['--bogus', '-x', '--'],
      Fixture.Options)).ToBe(2);
    { A valued short option reads the marker as its value; a long one
      never does. }
    Expect<Integer>(EndOfOptionsIndex(['-o', '--', 'first'],
      Fixture.Options)).ToBe(3);
    Expect<Integer>(EndOfOptionsIndex(['-o', '--', '--', 'first'],
      Fixture.Options)).ToBe(2);
    Expect<Integer>(EndOfOptionsIndex(['--output', '--', 'first'],
      Fixture.Options)).ToBe(1);
    Expect<Boolean>(Fixture.Output.Present).ToBe(False);
    Expect<Integer>(Trailing(['first', '--', '', '--help', '--'])).ToBe(3);
    Expect<Integer>(Trailing(['--'])).ToBe(0);
    Expect<Integer>(Trailing(['-o', '--', 'first'])).ToBe(0);
    Expect<Integer>(Trailing(['-o', '--', '--', 'first'])).ToBe(1);
    Expect<Integer>(Trailing(['first', '--', 'second'], True)).ToBe(0);
  finally
    Fixture.Free;
  end;
end;

procedure TCLIParserArgumentsSuite.TestStopAtFirstPositionalPassesTheRestThrough;
var
  Fixture: TParserFixture;
begin
  Fixture := TParserFixture.Create;
  try
    Expect<string>(Fixture.Parse(['--output', 'out', '-dDEBUG', 'main.x',
      '--port', '80', '--', '--verbose', '-o', 'help', '--help'],
      True)).ToBe('main.x|--port|80|--|--verbose|-o|help|--help');
    Expect<string>(Fixture.Output.ValueOr('')).ToBe('out');
    Expect<Integer>(Fixture.Define.Values.Count).ToBe(1);
    Expect<Boolean>(Fixture.Verbose.Present).ToBe(False);
  finally
    Fixture.Free;
  end;
end;

procedure TCLIParserArgumentsSuite.
  TestStopAtFirstPositionalConsumesOnlyALeadingMarker;
var
  Fixture: TParserFixture;
begin
  Fixture := TParserFixture.Create;
  try
    Expect<string>(Fixture.Parse(['--verbose', '--', '--port', 'main.x',
      '--'], True)).ToBe('--port|main.x|--');
    Expect<Boolean>(Fixture.Verbose.Present).ToBe(True);
    Expect<string>(Fixture.Parse(['--'], True)).ToBe('');
  finally
    Fixture.Free;
  end;
end;

procedure TCLIParserArgumentsSuite.
  TestStopAtFirstPositionalRejectsLeadingUnknownOptions;
var
  Fixture: TParserFixture;
begin
  Fixture := TParserFixture.Create;
  try
    Expect<string>(Fixture.ParseError(['--bogus', 'main.x'], True)).ToBe(
      'Unknown option: --bogus');
    Expect<string>(Fixture.ParseError(['-x', 'main.x'], True)).ToBe(
      'Unknown option: -x');
    Expect<string>(Fixture.ParseError(['--output'], True)).ToBe(
      '--output requires a value');
    { The same spellings after the first positional are not read. }
    Expect<string>(Fixture.ParseError(['main.x', '--bogus', '-x',
      '--output'], True)).ToBe('');
  finally
    Fixture.Free;
  end;
end;

procedure TCLIParserArgumentsSuite.
  TestStopAtFirstPositionalEndsAtAnUnmatchedDashToken;
var
  Fixture: TParserFixture;
begin
  Fixture := TParserFixture.Create;
  try
    { An unmatched multi-character single-dash token and a lone hyphen
      are positionals, so each one ends option parsing. }
    Expect<string>(Fixture.Parse(['-abc', '--verbose'], True)).ToBe(
      '-abc|--verbose');
    Expect<string>(Fixture.Parse(['-', '--verbose'], True)).ToBe(
      '-|--verbose');
    Expect<Boolean>(Fixture.Verbose.Present).ToBe(False);
  finally
    Fixture.Free;
  end;
end;

procedure TCLIParserArgumentsSuite.TestLeadingFlagGivenBeforeTheFirstPositional;
var
  Fixture: TParserFixture;
begin
  Fixture := TParserFixture.Create;
  try
    Expect<Boolean>(Fixture.HelpGiven(['--help'])).ToBe(True);
    Expect<Boolean>(Fixture.HelpGiven(['-h'])).ToBe(True);
    Expect<Boolean>(Fixture.HelpGiven(['--verbose', '--output', 'out',
      '-dDEBUG', '-h', 'main.x'])).ToBe(True);
    { Arguments the parser would reject do not hide the flag. }
    Expect<Boolean>(Fixture.HelpGiven(['--bogus', '-x', '--help'])).ToBe(
      True);
    Expect<Boolean>(Fixture.HelpGiven(['--output', '--help'])).ToBe(True);
  finally
    Fixture.Free;
  end;
end;

procedure TCLIParserArgumentsSuite.TestLeadingFlagNotGivenPastTheEndOfOptions;
var
  Fixture: TParserFixture;
begin
  Fixture := TParserFixture.Create;
  try
    Expect<Boolean>(Fixture.HelpGiven([])).ToBe(False);
    Expect<Boolean>(Fixture.HelpGiven(['main.x', '--help', '-h'])).ToBe(
      False);
    Expect<Boolean>(Fixture.HelpGiven(['--', '--help'])).ToBe(False);
    Expect<Boolean>(Fixture.HelpGiven(['-abc', '-h'])).ToBe(False);
    { A valued short option reads the next argument as its value. }
    Expect<Boolean>(Fixture.HelpGiven(['-o', '-h'])).ToBe(False);
    Expect<Boolean>(Fixture.HelpGiven(['-d', '--help'])).ToBe(False);
    { Only the exact spellings count. }
    Expect<Boolean>(Fixture.HelpGiven(['--help=yes'])).ToBe(False);
    Expect<Boolean>(Fixture.HelpGiven(['--HELP', '-H'])).ToBe(False);
    Expect<Boolean>(Fixture.HelpGiven(['help'])).ToBe(False);
  finally
    Fixture.Free;
  end;
end;

procedure TCLIParserArgumentsSuite.TestLeadingFlagGivenAppliesNothing;
var
  Fixture: TParserFixture;
begin
  Fixture := TParserFixture.Create;
  try
    Expect<Boolean>(Fixture.HelpGiven(['--verbose', '--output', 'out',
      '-dDEBUG', '--help'])).ToBe(True);
    Expect<Boolean>(Fixture.Verbose.Present).ToBe(False);
    Expect<Boolean>(Fixture.Output.Present).ToBe(False);
    Expect<Integer>(Fixture.Define.Values.Count).ToBe(0);
  finally
    Fixture.Free;
  end;
end;

procedure TCLIParserArgumentsSuite.TestFlagGivenAnywhereBeforeTheEndOfOptions;
var
  Fixture: TParserFixture;
begin
  Fixture := TParserFixture.Create;
  try
    Expect<Boolean>(Fixture.HelpAnywhere(['--help'])).ToBe(True);
    Expect<Boolean>(Fixture.HelpAnywhere(['main.x', '-h'])).ToBe(True);
    Expect<Boolean>(Fixture.HelpAnywhere(['main.x', 'help'])).ToBe(True);
    { The bare word matches in any letter case; the flags do not. }
    Expect<Boolean>(Fixture.HelpAnywhere(['main.x', 'HELP'])).ToBe(True);
    Expect<Boolean>(Fixture.HelpAnywhere(['--HELP', '-H'])).ToBe(False);
    Expect<Boolean>(Fixture.HelpAnywhere(['-o', 'out', '--help'])).ToBe(True);
    { A `--` that a valued short option takes does not end the options. }
    Expect<Boolean>(Fixture.HelpAnywhere(['-o', '--', '--help'])).ToBe(True);
    Expect<Boolean>(Fixture.HelpAnywhere(['main.x', '--', 'help'])).ToBe(
      False);
    Expect<Boolean>(Fixture.HelpAnywhere(['--output=help', '-o=-h'])).ToBe(
      False);
    { Without a bare word only the flags count. }
    Expect<Boolean>(FlagGiven(['main.x', 'help'], Fixture.Options,
      HELP_LONG_NAME, HELP_SHORT_NAME)).ToBe(False);
    { An empty name matches nothing: a lone `-` is an operand, not the
      short form of a flag that has none. }
    Expect<Boolean>(FlagGiven(['-', 'main.x'], Fixture.Options, 'verbose',
      '')).ToBe(False);
  finally
    Fixture.Free;
  end;
end;

procedure TCLIParserArgumentsSuite.TestFlagGivenSkipsAValueAnOptionTakes;
var
  Fixture: TParserFixture;
begin
  Fixture := TParserFixture.Create;
  try
    Expect<Boolean>(Fixture.HelpAnywhere(['-o', 'help', 'main.x'])).ToBe(
      False);
    Expect<Boolean>(Fixture.HelpAnywhere(['--output', 'help'])).ToBe(False);
    Expect<Boolean>(Fixture.HelpAnywhere(['-o', '-h'])).ToBe(False);
    Expect<Boolean>(Fixture.HelpAnywhere(['-o', '--help'])).ToBe(False);
    Expect<Boolean>(Fixture.HelpAnywhere(['-d', 'help', '-d', '-h'])).ToBe(
      False);
    { A help spelling after the value still counts. }
    Expect<Boolean>(Fixture.HelpAnywhere(['-o', 'help', 'help'])).ToBe(True);
  finally
    Fixture.Free;
  end;
end;

procedure TCLIParserArgumentsSuite.
  TestOptionalValueOptionTakesAValueOnlyWithEquals;

  { Parses AArguments with a fresh `--hot` (`-H`) and returns its state:
    `absent`, `none` or `value=<value>`, then the positionals. }
  function HotAfter(const AArguments: array of string): string;
  var
    Hot: TOptionalStringOption;
    Positionals: string;
  begin
    Hot := TOptionalStringOption.Create('hot', 'reload');
    try
      Hot.ShortName := 'H';
      Hot.AllowAttachedShortValue := True;
      Positionals := ParseWith(AArguments, [Hot]);
      if not Hot.Present then
        Result := 'absent'
      else if Hot.HasValue then
        Result := 'value=' + Hot.Value
      else
        Result := 'none';
      Result := Result + ' ' + Positionals;
    finally
      Hot.Free;
    end;
  end;

begin
  Expect<string>(HotAfter(['main.x'])).ToBe('absent main.x');
  { Named alone it never takes the next argument. }
  Expect<string>(HotAfter(['--hot', 'main.x'])).ToBe('none main.x');
  Expect<string>(HotAfter(['--hot=', 'main.x'])).ToBe('value= main.x');
  Expect<string>(HotAfter(['--hot=restart', 'main.x'])).ToBe(
    'value=restart main.x');
  Expect<string>(HotAfter(['-H', 'main.x'])).ToBe('none main.x');
  Expect<string>(HotAfter(['-Hrestart', 'main.x'])).ToBe(
    'value=restart main.x');
  { The last occurrence wins, including whether it carried a value. }
  Expect<string>(HotAfter(['--hot=restart', '--hot'])).ToBe('none ');
end;

procedure TCLIParserArgumentsSuite.TestOptionalValueSubclassAndDirectCalls;
var
  Watch: TUpperOptional;
  Hot: TOptionalStringOption;
begin
  { A subclass's Apply override sees every command-line occurrence. }
  Watch := TUpperOptional.Create('watch', 'watch');
  try
    Expect<string>(ParseWith(['--watch=abc'], [Watch])).ToBe('');
    Expect<string>(Watch.Value).ToBe('ABC');
    Expect<Boolean>(Watch.HasValue).ToBe(True);
    Expect<string>(ParseWith(['--watch'], [Watch])).ToBe('');
    Expect<Boolean>(Watch.HasValue).ToBe(False);
    Expect<Integer>(Watch.ApplyCalls).ToBe(2);
  finally
    Watch.Free;
  end;

  { A direct Apply, as from a config file, counts as a value; MarkPresent
    does not. Given without a value, ValueOr returns the empty value. }
  Hot := TOptionalStringOption.Create('hot', 'reload');
  try
    Hot.MarkPresent;
    Expect<Boolean>(Hot.Present).ToBe(True);
    Expect<Boolean>(Hot.HasValue).ToBe(False);
    Hot.Apply('');
    Expect<Boolean>(Hot.HasValue).ToBe(True);
    Expect<string>(ParseWith(['--hot'], [Hot])).ToBe('');
    Expect<string>(Hot.ValueOr('default')).ToBe('');
  finally
    Hot.Free;
  end;
end;

procedure TCLIParserArgumentsSuite.TestApplyExplicitTellsEqualsFromNoValue;
var
  Verify: TRecordingFlag;
  Name: TRecordingString;
begin
  Verify := TRecordingFlag.Create('verify', 'verify');
  Name := TRecordingString.Create('name', 'name');
  try
    Verify.ShortName := 'v';
    Name.ShortName := 'n';
    Name.AllowAttachedShortValue := True;
    Expect<string>(ParseWith(['--verify', '--verify=', '--verify=yes', '-v',
      'main.x'], [Verify, Name])).ToBe('main.x');
    Expect<string>(Verify.Calls).ToBe(
      '|none;|equals;yes|equals;|none;');
    Expect<string>(ParseWith(['--name=a', '--name', 'b', '-n', 'c', '-nd',
      '--name='], [Verify, Name])).ToBe('');
    Expect<string>(Name.Calls).ToBe(
      'a|equals;b|none;c|none;d|none;|equals;');
    Expect<string>(Name.Value).ToBe('');
  finally
    Name.Free;
    Verify.Free;
  end;
end;

procedure TCLIParserArgumentsSuite.TestApplyOnlySubclassesKeepWorking;
var
  Hot: TApplyOnlyFlag;
begin
  Hot := TApplyOnlyFlag.Create('hot', 'reload');
  try
    Expect<string>(ParseWith(['--hot=restart', 'main.x'], [Hot])).ToBe(
      'main.x');
    Expect<string>(Hot.Seen).ToBe('restart');
    Expect<Boolean>(Hot.Present).ToBe(True);
    Expect<string>(ParseWith(['--hot', 'main.x'], [Hot])).ToBe('main.x');
    Expect<string>(Hot.Seen).ToBe('');
  finally
    Hot.Free;
  end;
end;

procedure TCLIParserArgumentsSuite.TestConsumesSeparateValueDefaults;
var
  Options: array[0..11] of TOptionBase;
  I: Integer;
begin
  Options[0] := TFlagOption.Create('flag', '');
  Options[1] := TStringOption.Create('string', '');
  Options[2] := TIntegerOption.Create('integer', '');
  Options[3] := TInt64Option.Create('int64', '');
  Options[4] := TRepeatableOption.Create('repeatable', '');
  Options[5] := TOptionalStringOption.Create('optional', '');
  Options[6] := TEnumOption<TTestColor>.Create('color', '');
  Options[7] := TByteSizeOption.Create('bytes', '');
  Options[8] := TDurationOption.Create('duration', '');
  Options[9] := TCountOption.Create('count', '');
  Options[10] := TScopeListOption.Create('scopes', '', '<path>');
  Options[11] := TRemovedOption.Create('removed', 'Demo 2.0', 'use --new');
  try
    Expect<Boolean>(Options[0].ConsumesSeparateValue).ToBe(False);
    Expect<Boolean>(Options[1].ConsumesSeparateValue).ToBe(True);
    Expect<Boolean>(Options[2].ConsumesSeparateValue).ToBe(True);
    Expect<Boolean>(Options[3].ConsumesSeparateValue).ToBe(True);
    Expect<Boolean>(Options[4].ConsumesSeparateValue).ToBe(True);
    Expect<Boolean>(Options[5].ConsumesSeparateValue).ToBe(False);
    Expect<Boolean>(Options[6].ConsumesSeparateValue).ToBe(True);
    Expect<Boolean>(Options[7].ConsumesSeparateValue).ToBe(True);
    Expect<Boolean>(Options[8].ConsumesSeparateValue).ToBe(True);
    Expect<Boolean>(Options[9].ConsumesSeparateValue).ToBe(True);
    Expect<Boolean>(Options[10].ConsumesSeparateValue).ToBe(False);
    Expect<Boolean>(Options[11].ConsumesSeparateValue).ToBe(False);
  finally
    for I := 0 to High(Options) do
      Options[I].Free;
  end;
end;

procedure TCLIParserArgumentsSuite.TestUnknownDashWordsArePositionalByDefault;
var
  Fixture: TParserFixture;
begin
  Fixture := TParserFixture.Create;
  try
    Expect<string>(Fixture.Parse(['-verify', 'f.src', '-42'])).ToBe(
      '-verify|f.src|-42');
    Expect<string>(Fixture.ParseError(['-5'])).ToBe('Unknown option: -5');
  finally
    Fixture.Free;
  end;
end;

procedure TCLIParserArgumentsSuite.TestStrictSingleDashRejectsUnknownDashWords;
var
  Fixture: TParserFixture;
begin
  Fixture := TParserFixture.Create;
  try
    Expect<string>(Fixture.ParseError(['-verify', 'f.src'], False, True)).ToBe(
      'Unknown option: -verify');
    Expect<string>(Fixture.ParseError(['f.src', '-Vx'], False, True)).ToBe(
      'Unknown option: -Vx');
    Expect<string>(Fixture.ParseError(['-x'], False, True)).ToBe(
      'Unknown option: -x');
    { Only a plain decimal number is excepted. }
    Expect<string>(Fixture.ParseError(['-1e5'], False, True)).ToBe(
      'Unknown option: -1e5');
    Expect<string>(Fixture.ParseError(['-1.'], False, True)).ToBe(
      'Unknown option: -1.');
    Expect<string>(Fixture.ParseError(['-.5'], False, True)).ToBe(
      'Unknown option: -.5');
    Expect<string>(Fixture.ParseError(['-1.2.3'], False, True)).ToBe(
      'Unknown option: -1.2.3');
  finally
    Fixture.Free;
  end;
end;

procedure TCLIParserArgumentsSuite.
  TestStrictSingleDashKeepsNumbersValuesAndOperands;
var
  Fixture: TParserFixture;
begin
  Fixture := TParserFixture.Create;
  try
    Expect<string>(Fixture.Parse(['-5', '-42', '-1.5', '-', 'f.src'], False,
      True)).ToBe('-5|-42|-1.5|-|f.src');
    { Declared short options, attached values and consumed values. }
    Expect<string>(Fixture.Parse(['-V', '-dDEBUG', '-o', '-verify', 'f.src'],
      False, True)).ToBe('f.src');
    Expect<string>(Fixture.Output.Value).ToBe('-verify');
    Expect<Boolean>(Fixture.Verbose.Present).ToBe(True);
    Expect<string>(Fixture.Define.Values.CommaText).ToBe('DEBUG');
    Expect<string>(Fixture.Parse(['f.src', '--', '-verify'], False,
      True)).ToBe('f.src|-verify');
  finally
    Fixture.Free;
  end;
end;

procedure TCLIParserArgumentsSuite.
  TestStrictSingleDashWithStopAtFirstPositional;
var
  Fixture: TParserFixture;
begin
  Fixture := TParserFixture.Create;
  try
    Expect<string>(Fixture.Parse(['main.x', '-verify', '-x'], True,
      True)).ToBe('main.x|-verify|-x');
    Expect<string>(Fixture.ParseError(['-verify', 'main.x'], True,
      True)).ToBe('Unknown option: -verify');
    { An unknown dash word is a rejected option, not the first
      positional, so a help flag after it is still leading; a negative
      number is the first positional. }
    Expect<Boolean>(LeadingFlagGiven(['-abc', '-h'], Fixture.Options,
      HELP_LONG_NAME, HELP_SHORT_NAME, True)).ToBe(True);
    Expect<Boolean>(LeadingFlagGiven(['-5', '-h'], Fixture.Options,
      HELP_LONG_NAME, HELP_SHORT_NAME, True)).ToBe(False);
  finally
    Fixture.Free;
  end;
end;

procedure TCLIParserRulesSuite.TestFlagsIgnoreAValueByDefault;
var
  Fixture: TParserFixture;
begin
  Fixture := TParserFixture.Create;
  try
    Expect<string>(Fixture.Parse(['--verbose=no', '-V=1'], [])).ToBe('-V=1');
    Expect<Boolean>(Fixture.Verbose.Present).ToBe(True);
  finally
    Fixture.Free;
  end;
end;

procedure TCLIParserRulesSuite.TestFlagsTakeNoValue;
const
  RULES = [prFlagsTakeNoValue];
  ADVICE = 'Omit the flag to leave it off';
var
  Fixture: TParserFixture;
begin
  Fixture := TParserFixture.Create;
  try
    Expect<string>(Fixture.ParseError(['--verbose=no'], RULES)).ToBe(
      'usage: --verbose does not take a value; got "no". ' + ADVICE);
    Expect<string>(Fixture.ParseError(['--verbose='], RULES)).ToBe(
      'usage: --verbose does not take a value; got "". ' + ADVICE);
    Expect<string>(Fixture.ParseError(['-V=1'], RULES)).ToBe(
      'usage: -V does not take a value; got "1". ' + ADVICE);
    { It names the flag rather than an unknown option. }
    Expect<string>(Fixture.ParseError(['-V='],
      RULES + [prStrictSingleDash])).ToBe(
      'usage: -V does not take a value; got "". ' + ADVICE);
    Expect<Boolean>(Fixture.Verbose.Present).ToBe(False);
    { Everything else reads as before: the flag alone, a valued option, a
      dash word that names no flag, and what follows the marker. }
    Expect<string>(Fixture.Parse(['-V', '--output=a=b', '-x=1', '--',
      '-V=1'], RULES)).ToBe('-x=1|-V=1');
  finally
    Fixture.Free;
  end;
end;

procedure TCLIParserRulesSuite.TestSeparateValueUnlessOption;
const
  RULES = [prSeparateValueUnlessOption];
var
  Fixture: TParserFixture;
begin
  Fixture := TParserFixture.Create;
  try
    { By default the long form refuses every dash and the short form none. }
    Expect<string>(Fixture.ParseError(['--output', '-tmp'], [])).ToBe(
      '--output requires a value');
    Expect<string>(Fixture.Parse(['-o', '--verbose'], [])).ToBe('');

    Expect<string>(Fixture.Parse(['--output', '-tmp', 'f.src'], RULES)).ToBe(
      'f.src');
    Expect<string>(Fixture.Output.Value).ToBe('-tmp');
    Expect<string>(Fixture.Parse(['-o', '-5'], RULES)).ToBe('');
    Expect<string>(Fixture.Output.Value).ToBe('-5');
    Expect<string>(Fixture.Parse(['--output', '-'], RULES)).ToBe('');
    Expect<string>(Fixture.Output.Value).ToBe('-');

    { What is an option of its own is no value, for either spelling. }
    Expect<string>(Fixture.ParseError(['-o', '--verbose'], RULES)).ToBe(
      '-o requires a value');
    Expect<string>(Fixture.ParseError(['-o', '--bogus'], RULES)).ToBe(
      '-o requires a value');
    Expect<string>(Fixture.ParseError(['-o', '-x'], RULES)).ToBe(
      '-o requires a value');
    Expect<string>(Fixture.ParseError(['--output', '-dDEBUG'], RULES)).ToBe(
      '--output requires a value');
    Expect<string>(Fixture.ParseError(['-o', '--', 'out'], RULES)).ToBe(
      '-o requires a value');
    Expect<string>(Fixture.ParseError(['--output'], RULES)).ToBe(
      '--output requires a value');
    { Only the separated form has to tell the two apart. }
    Expect<string>(Fixture.Parse(['--output=--verbose'], RULES)).ToBe('');
    Expect<string>(Fixture.Output.Value).ToBe('--verbose');
  finally
    Fixture.Free;
  end;
end;

procedure TCLIParserRulesSuite.TestAttachedShortValueAfterEquals;
const
  RULES = [prAttachedShortValueAfterEquals];
var
  Fixture: TParserFixture;
  Hot: TOptionalStringOption;
  Options: TOptionArray;
begin
  Fixture := TParserFixture.Create;
  try
    Expect<string>(Fixture.Parse(['-d=A'], [])).ToBe('');
    { Only the first `=` is the separator. }
    Expect<string>(Fixture.Parse(['-d=B', '-dC=1', '-d==', '-d='],
      RULES)).ToBe('');
    Expect<Integer>(Fixture.Define.Values.Count).ToBe(5);
    Expect<string>(Fixture.Define.Values[0]).ToBe('=A');
    Expect<string>(Fixture.Define.Values[1]).ToBe('B');
    Expect<string>(Fixture.Define.Values[2]).ToBe('C=1');
    Expect<string>(Fixture.Define.Values[3]).ToBe('=');
    Expect<string>(Fixture.Define.Values[4]).ToBe('');
    { `-o` did not opt in to attached values. }
    Expect<string>(Fixture.Parse(['-o=out'], RULES)).ToBe('-o=out');
  finally
    Fixture.Free;
  end;

  { `-H=` spells a value, an empty one, as `--hot=` does. }
  Hot := TOptionalStringOption.Create('hot', 'reload');
  try
    Hot.ShortName := 'H';
    Hot.AllowAttachedShortValue := True;
    SetLength(Options, 1);
    Options[0] := Hot;
    Expect<string>(JoinedPositionals(ParseArguments(['-H='], Options,
      RULES))).ToBe('');
    Expect<Boolean>(Hot.HasValue).ToBe(True);
    Expect<string>(Hot.Value).ToBe('');
  finally
    Hot.Free;
  end;
end;

procedure TCLIParserRulesSuite.TestRejectionsAreUsageErrors;
const
  RULES = [prRejectionsAreUsageErrors];
var
  Fixture: TParserFixture;
  Jobs: TIntegerOption;
begin
  Fixture := TParserFixture.Create;
  Jobs := TIntegerOption.Create('jobs', 'how many at once');
  try
    SetLength(Fixture.Options, 4);
    Fixture.Options[3] := Jobs;
    Expect<string>(Fixture.ParseError(['--bogus'], RULES)).ToBe(
      'usage: Unknown option: --bogus');
    Expect<string>(Fixture.ParseError(['-x'], RULES)).ToBe(
      'usage: Unknown option: -x');
    Expect<string>(Fixture.ParseError(['--output'], RULES)).ToBe(
      'usage: --output requires a value');
    Expect<string>(Fixture.ParseError(['-o'], RULES)).ToBe(
      'usage: -o requires a value');
    { With the rule that makes more dash words unknown }
    Expect<string>(Fixture.ParseError(['-verify'],
      RULES + [prStrictSingleDash])).ToBe('usage: Unknown option: -verify');
    { A value that the option refuses is no such error. }
    Expect<string>(Fixture.ParseError(['--jobs=two'], RULES)).ToBe(
      'Invalid integer value for --jobs: two');
    Expect<string>(Fixture.ParseError(['--jobs', 'two'], RULES)).ToBe(
      'Invalid integer value for --jobs: two');
    Expect<string>(Fixture.ParseError(['--bogus'], [])).ToBe(
      'Unknown option: --bogus');
  finally
    Jobs.Free;
    Fixture.Free;
  end;
end;

procedure TCLIParserRulesSuite.TestRulesNameTheOlderParameters;
var
  Fixture: TParserFixture;
begin
  Fixture := TParserFixture.Create;
  try
    Expect<string>(Fixture.Parse(['main.x', '--port'],
      [prStopAtFirstPositional])).ToBe('main.x|--port');
    Expect<string>(Fixture.ParseError(['-verify'], [prStrictSingleDash])).ToBe(
      'Unknown option: -verify');
    Expect<Boolean>(LeadingFlagGiven(['-5', '-h'], Fixture.Options,
      HELP_LONG_NAME, HELP_SHORT_NAME, [prStrictSingleDash])).ToBe(False);
  finally
    Fixture.Free;
  end;
end;

procedure TCLIParserRulesSuite.TestScansReadUnderTheSameRules;
const
  RULES = [prSeparateValueUnlessOption];
var
  Fixture: TParserFixture;
begin
  Fixture := TParserFixture.Create;
  try
    { `-h` is `-o`'s value by default, and an option under the rule. }
    Expect<Boolean>(FlagGiven(['-o', '-h'], Fixture.Options, HELP_LONG_NAME,
      HELP_SHORT_NAME)).ToBe(False);
    Expect<Boolean>(FlagGiven(['-o', '-h'], Fixture.Options, HELP_LONG_NAME,
      HELP_SHORT_NAME, '', RULES)).ToBe(True);
    Expect<Boolean>(LeadingFlagGiven(['-o', '-h'], Fixture.Options,
      HELP_LONG_NAME, HELP_SHORT_NAME, RULES)).ToBe(True);
    Expect<Integer>(EndOfOptionsIndex(['-o', '--', 'first'],
      Fixture.Options)).ToBe(3);
    Expect<Integer>(EndOfOptionsIndex(['-o', '--', 'first'], Fixture.Options,
      RULES)).ToBe(1);
    Expect<Boolean>(Fixture.Output.Present).ToBe(False);
  finally
    Fixture.Free;
  end;
end;

procedure TCLIParserRulesSuite.SetupTests;
begin
  Test('a flag ignores a value by default', TestFlagsIgnoreAValueByDefault);
  Test('prFlagsTakeNoValue refuses a value given to a flag',
    TestFlagsTakeNoValue);
  Test('prSeparateValueUnlessOption takes any next argument but an option',
    TestSeparateValueUnlessOption);
  Test('prAttachedShortValueAfterEquals drops the `=` of `-j=2`',
    TestAttachedShortValueAfterEquals);
  Test('prRejectionsAreUsageErrors makes the parser''s own refusals usage errors',
    TestRejectionsAreUsageErrors);
  Test('two rules stand for the older Boolean parameters',
    TestRulesNameTheOlderParameters);
  Test('the scans read a line under the rules it is parsed with',
    TestScansReadUnderTheSameRules);
end;

procedure TCLIParserArgumentsSuite.SetupTests;
begin
  Test('options are read after positionals by default',
    TestOptionsAreReadAfterPositionalsByDefault);
  Test('the end-of-options marker makes every later argument positional',
    TestEndOfOptionsMarkerMakesTheRestPositional);
  {$IFDEF CLI_UNICODE_STRINGS}
  Test('an unpaired surrogate is refused where a list would keep it',
    TestAnUnpairedSurrogateIsRefused);
  {$ENDIF}
  Test('the end-of-options marker itself is not a positional',
    TestEndOfOptionsMarkerIsNotAPositional);
  Test('the marker is a short option''s value but never a long option''s',
    TestEndOfOptionsMarkerInValuePosition);
  Test('the end-of-options index is the marker the parser reads',
    TestEndOfOptionsIndexFollowsTheParser);
  Test('stop-at-first-positional returns the rest of the line verbatim',
    TestStopAtFirstPositionalPassesTheRestThrough);
  Test('stop-at-first-positional consumes only a leading marker',
    TestStopAtFirstPositionalConsumesOnlyALeadingMarker);
  Test('stop-at-first-positional rejects unknown options before the positional',
    TestStopAtFirstPositionalRejectsLeadingUnknownOptions);
  Test('stop-at-first-positional ends at an unmatched single-dash token',
    TestStopAtFirstPositionalEndsAtAnUnmatchedDashToken);
  Test('an optional-value option takes a value only with = or attached',
    TestOptionalValueOptionTakesAValueOnlyWithEquals);
  Test('an optional-value subclass sees Apply; direct calls set HasValue',
    TestOptionalValueSubclassAndDirectCalls);
  Test('ApplyExplicit tells --name= from --name and a separated value',
    TestApplyExplicitTellsEqualsFromNoValue);
  Test('a flag subclass that overrides only Apply keeps its value',
    TestApplyOnlySubclassesKeepWorking);
  Test('only options that can stand alone decline a separated value',
    TestConsumesSeparateValueDefaults);
  Test('an unknown dash word of several characters is positional by default',
    TestUnknownDashWordsArePositionalByDefault);
  Test('strict single-dash parsing rejects every unknown dash word',
    TestStrictSingleDashRejectsUnknownDashWords);
  Test('strict single-dash parsing keeps numbers, values and operands',
    TestStrictSingleDashKeepsNumbersValuesAndOperands);
  Test('strict single-dash parsing ends at the first positional when asked',
    TestStrictSingleDashWithStopAtFirstPositional);
  Test('a leading flag is found before the first positional',
    TestLeadingFlagGivenBeforeTheFirstPositional);
  Test('a leading flag is not found past the end of options or as a value',
    TestLeadingFlagNotGivenPastTheEndOfOptions);
  Test('looking for a leading flag applies no option',
    TestLeadingFlagGivenAppliesNothing);
  Test('a flag or bare word is found anywhere before the end of options',
    TestFlagGivenAnywhereBeforeTheEndOfOptions);
  Test('a value that an option takes is never the flag or bare word',
    TestFlagGivenSkipsAValueAnOptionTakes);
end;

procedure TCLIParserSuite.SetupTests;
begin
  Test('separated valued short option binds the following argv',
    TestSeparatedValuedShortOption);
  Test('separated short option values may begin with a hyphen',
    TestSeparatedShortValueMayStartWithHyphen);
  Test('attached values support multi-character and repeatable short options',
    TestAttachedAndSeparatedRepeatableShortOptions);
  Test('attached short values require an explicit opt-in',
    TestAttachedValueRequiresOptIn);
  Test('valued short option without a value raises a clear error',
    TestMissingShortValue);
  Test('unknown short option raises TParseError',
    TestUnknownShortOption);
  Test('strict single-dash parsing applies to the process arguments',
    TestStrictSingleDashOverProcessArguments);
  Test('existing valueless short flags remain unchanged',
    TestValuelessShortFlag);
  Test('long equals-separated values remain unchanged',
    TestLongEqualsValueUnchanged);
  Test('long space-separated values remain unchanged',
    TestLongSeparatedValueUnchanged);
  Test('GetCommandLineArguments returns argv from the given position',
    TestCommandLineArgumentsStartAtTheGivenPosition);
  {$IFDEF MSWINDOWS}
  Test('the program''s path, apostrophes, empty arguments and backslashes are read as Windows reads them',
    TestCommandLineIsReadAsWindowsReadsIt);
  {$ENDIF}
end;

begin
  if (ParamCount >= 2) and (ParamStr(1) = CHILD_MODE) then
  begin
    if ParamStr(2) = 'command-line-arguments' then
      ExitCode := RunCommandLineArgumentsScenario
    {$IFDEF MSWINDOWS}
    else if ParamStr(2) = RAW_COMMAND_LINE_SCENARIO then
      ExitCode := RunRawCommandLineScenario
    {$ENDIF}
    else
      ExitCode := RunParserScenario(ParamStr(2));
    Exit;
  end;

  TestRunnerProgram.AddSuite(TCLIParserSuite.Create(
    'CLI.Parser: process arguments'));
  TestRunnerProgram.AddSuite(TCLIParserArgumentsSuite.Create(
    'CLI.Parser: argument arrays'));
  TestRunnerProgram.AddSuite(TCLIParserRulesSuite.Create(
    'CLI.Parser: parse rules'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

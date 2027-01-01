{ CLI.Options.Test — TOptionList, ConcatOptions and the option kinds.

  The list cases pin what a host relies on (#419, #578): the Add methods append
  in call order and return the option, Options hands out that order without
  giving the list's storage away, freeing the list frees every option it
  holds, and ConcatOptions joins option arrays in order. The others cover what
  an option keeps and refuses apart from the parser: checking a value without
  applying it, a rejected value's parts, sizes, durations, counts, scope lists
  and removed options. They run in-process. }

program CLI.Options.Test;

{$I Shared.inc}

uses
  SysUtils,

  CLI.Options,
  TestingPascalLibrary;

type
  { A flag that counts its own destruction, so a case can tell whether the
    list freed it. }
  TCountedFlag = class(TFlagOption)
  public
    destructor Destroy; override;
  end;

  TOptionListSuite = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestNewListHasNoOptions;
    procedure TestAddMethodsAppendInCallOrder;
    procedure TestAddReturnsTheGivenOption;
    procedure TestOptionsIsACopy;
    procedure TestManyOptionsKeepTheirOrder;
    procedure TestFreeingTheListFreesEveryOption;
    procedure TestConcatOptionsPreservesOrder;
  end;

  { What a program keeps about an option beside the package: here a rule for
    its config files. }
  TConfigRules = class
  public
    RequiresTrust: Boolean;
    destructor Destroy; override;
  end;

  TOptionStateSuite = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestNewOptionHasNoTraits;
    procedure TestMarkPresentClearsAString;
    procedure TestOptionOwnsItsExtension;
    procedure TestCheckValueAppliesNothing;
  end;

  TOptionKindSuite = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestUnitValues;
    procedure TestRejectedValueKeepsItsParts;
    procedure TestMaximum;
    procedure TestScopeListAccumulates;
    procedure TestScopeListRejectsEmptyScopes;
    procedure TestScopeListRequiringAScope;
    procedure TestRemovedOption;
    {$IFDEF CLI_UNICODE_STRINGS}
    procedure TestListOptionsRefuseAnUnpairedSurrogate;
    {$ENDIF}
  end;

  TTestColor = (tcRed, tcGreen);

var
  CountedFlagsFreed: Integer;
  ConfigRulesFreed: Integer;

destructor TCountedFlag.Destroy;
begin
  Inc(CountedFlagsFreed);
  inherited Destroy;
end;

destructor TConfigRules.Destroy;
begin
  Inc(ConfigRulesFreed);
  inherited Destroy;
end;

{ The message of the error that applying AValue to AOption raises, or ''. A
  TCLIUsageError is led by `usage: `. }
function ApplyError(const AOption: TOptionBase; const AValue: string;
  const AHasEquals: Boolean = True): string;
begin
  Result := '';
  try
    AOption.ApplyExplicit(AValue, AHasEquals);
  except
    on E: TCLIUsageError do Result := 'usage: ' + E.Message;
    on E: TParseError do Result := E.Message;
  end;
end;

{ The same for CheckValue. }
function CheckError(const AOption: TOptionBase;
  const AValue: string): string;
begin
  Result := '';
  try
    AOption.CheckValue(AValue);
  except
    on E: TCLIUsageError do Result := 'usage: ' + E.Message;
    on E: TParseError do Result := E.Message;
  end;
end;

procedure TOptionListSuite.TestNewListHasNoOptions;
var
  List: TOptionList;
begin
  List := TOptionList.Create;
  try
    Expect<Integer>(Length(List.Options)).ToBe(0);
  finally
    List.Free;
  end;
end;

procedure TOptionListSuite.TestAddMethodsAppendInCallOrder;
var
  List: TOptionList;
  Flag: TFlagOption;
  Output: TStringOption;
  Jobs: TIntegerOption;
  Define: TRepeatableOption;
  Options: TOptionArray;
begin
  List := TOptionList.Create;
  try
    Flag := List.AddFlag('release', 'Optimize', 'build');
    Output := List.AddString('output', 'Output path');
    Jobs := List.AddInteger('jobs', 'Parallel jobs');
    Define := List.AddRepeatable('define', 'Define a symbol');

    Options := List.Options;
    Expect<Integer>(Length(Options)).ToBe(4);
    Expect<Boolean>(Options[0] = Flag).ToBe(True);
    Expect<Boolean>(Options[1] = Output).ToBe(True);
    Expect<Boolean>(Options[2] = Jobs).ToBe(True);
    Expect<Boolean>(Options[3] = Define).ToBe(True);

    Expect<string>(Flag.LongName).ToBe('release');
    Expect<string>(Flag.HelpText).ToBe('Optimize');
    Expect<string>(Flag.Group).ToBe('build');
    Expect<string>(Output.LongName).ToBe('output');
    Expect<string>(Jobs.LongName).ToBe('jobs');
    Expect<string>(Define.LongName).ToBe('define');
    Expect<string>(Define.HelpText).ToBe('Define a symbol');
  finally
    List.Free;
  end;
end;

procedure TOptionListSuite.TestAddReturnsTheGivenOption;
var
  List: TOptionList;
  Given: TInt64Option;
  Options: TOptionArray;
begin
  List := TOptionList.Create;
  try
    List.AddFlag('verbose', 'Say more');
    Given := TInt64Option.Create('limit', 'Byte limit');
    Expect<Boolean>(List.Add(Given) = Given).ToBe(True);

    Options := List.Options;
    Expect<Integer>(Length(Options)).ToBe(2);
    Expect<Boolean>(Options[1] = Given).ToBe(True);
  finally
    List.Free;
  end;
end;

procedure TOptionListSuite.TestOptionsIsACopy;
var
  List: TOptionList;
  Flag: TFlagOption;
  First, Second: TOptionArray;
begin
  List := TOptionList.Create;
  try
    Flag := List.AddFlag('release', 'Optimize');
    First := List.Options;
    First[0] := nil;
    SetLength(First, 0);

    Second := List.Options;
    Expect<Integer>(Length(Second)).ToBe(1);
    Expect<Boolean>(Second[0] = Flag).ToBe(True);

    List.AddFlag('verbose', 'Say more');
    Expect<Integer>(Length(Second)).ToBe(1);
    Expect<Integer>(Length(List.Options)).ToBe(2);
  finally
    List.Free;
  end;
end;

procedure TOptionListSuite.TestManyOptionsKeepTheirOrder;
const
  OPTION_COUNT = 100;
var
  List: TOptionList;
  Options: TOptionArray;
  I: Integer;
begin
  List := TOptionList.Create;
  try
    for I := 0 to OPTION_COUNT - 1 do
      List.AddFlag('flag-' + IntToStr(I), 'Flag ' + IntToStr(I));

    Options := List.Options;
    Expect<Integer>(Length(Options)).ToBe(OPTION_COUNT);
    for I := 0 to OPTION_COUNT - 1 do
      Expect<string>(Options[I].LongName).ToBe('flag-' + IntToStr(I));
  finally
    List.Free;
  end;
end;

procedure TOptionListSuite.TestFreeingTheListFreesEveryOption;
const
  OPTION_COUNT = 9;
var
  List: TOptionList;
  I: Integer;
begin
  CountedFlagsFreed := 0;
  List := TOptionList.Create;
  try
    for I := 1 to OPTION_COUNT do
      List.Add(TCountedFlag.Create('flag-' + IntToStr(I), 'Counted'));
    Expect<Integer>(CountedFlagsFreed).ToBe(0);
  finally
    List.Free;
  end;
  Expect<Integer>(CountedFlagsFreed).ToBe(OPTION_COUNT);
end;

procedure TOptionListSuite.TestConcatOptionsPreservesOrder;
var
  First, Second: TOptionList;
  Alpha, Beta, Gamma: TFlagOption;
  Empty, Combined: TOptionArray;
begin
  Empty := nil;
  Expect<Integer>(Length(ConcatOptions([]))).ToBe(0);
  Expect<Integer>(Length(ConcatOptions([Empty]))).ToBe(0);

  First := TOptionList.Create;
  Second := TOptionList.Create;
  try
    Alpha := First.AddFlag('alpha', 'First');
    Beta := First.AddFlag('beta', 'Second');
    Gamma := Second.AddFlag('gamma', 'Third');

    Combined := ConcatOptions([First.Options, Empty, Second.Options]);
    Expect<Integer>(Length(Combined)).ToBe(3);
    Expect<Boolean>(Combined[0] = Alpha).ToBe(True);
    Expect<Boolean>(Combined[1] = Beta).ToBe(True);
    Expect<Boolean>(Combined[2] = Gamma).ToBe(True);
  finally
    Second.Free;
    First.Free;
  end;
end;

procedure TOptionListSuite.SetupTests;
begin
  Test('a new list has no options', TestNewListHasNoOptions);
  Test('the Add methods append in call order and return the option',
    TestAddMethodsAppendInCallOrder);
  Test('Add takes a given option and returns it',
    TestAddReturnsTheGivenOption);
  Test('Options returns a copy of the list''s order',
    TestOptionsIsACopy);
  Test('many options keep their order', TestManyOptionsKeepTheirOrder);
  Test('freeing the list frees every option it holds',
    TestFreeingTheListFreesEveryOption);
  Test('ConcatOptions joins option arrays in order',
    TestConcatOptionsPreservesOrder);
end;

procedure TOptionStateSuite.TestNewOptionHasNoTraits;
var
  Flag: TFlagOption;
begin
  Flag := TFlagOption.Create('trace', 'Print internals');
  try
    Expect<Boolean>(Flag.Hidden).ToBe(False);
    Expect<Boolean>(Flag.CommandLineOnly).ToBe(False);
    Expect<Boolean>(Flag.Extension = nil).ToBe(True);
    Flag.HelpText := 'Print the internals';
    Expect<string>(Flag.HelpText).ToBe('Print the internals');
  finally
    Flag.Free;
  end;
end;

procedure TOptionStateSuite.TestMarkPresentClearsAString;
var
  Output: TStringOption;
  Hot: TOptionalStringOption;
begin
  Output := TStringOption.Create('output', 'Output path');
  Hot := TOptionalStringOption.Create('hot', 'Reload');
  try
    Output.Apply('configured.map');
    Output.MarkPresent;
    Expect<Boolean>(Output.Present).ToBe(True);
    Expect<string>(Output.ValueOr('fallback')).ToBe('');
    Hot.Apply('restart');
    Hot.MarkPresent;
    Expect<Boolean>(Hot.Present).ToBe(True);
    Expect<Boolean>(Hot.HasValue).ToBe(False);
    Expect<string>(Hot.Value).ToBe('');
  finally
    Hot.Free;
    Output.Free;
  end;
end;

procedure TOptionStateSuite.TestOptionOwnsItsExtension;
var
  Flag: TFlagOption;
  Rules: TConfigRules;
begin
  ConfigRulesFreed := 0;
  Flag := TFlagOption.Create('unsafe', 'Unsafe');
  try
    Rules := TConfigRules.Create;
    Rules.RequiresTrust := True;
    Flag.Extension := Rules;
    Flag.Extension := Rules;
    Expect<Integer>(ConfigRulesFreed).ToBe(0);
    Expect<Boolean>((Flag.Extension as TConfigRules).RequiresTrust).ToBe(
      True);
    Flag.Extension := TConfigRules.Create;
    Expect<Integer>(ConfigRulesFreed).ToBe(1);
  finally
    Flag.Free;
  end;
  Expect<Integer>(ConfigRulesFreed).ToBe(2);
end;

procedure TOptionStateSuite.TestCheckValueAppliesNothing;
const
  { A value each kind refuses. }
  REFUSED: array[0..6] of string = ('x', '1.5', '10MB', '5h', '-1', 'a,,b',
    'blue');
var
  Options: array[0..6] of TOptionBase;
  Text: TStringOption;
  I: Integer;
  Message: string;
begin
  Options[0] := TIntegerOption.Create('integer', '');
  Options[1] := TInt64Option.Create('int64', '');
  Options[2] := TByteSizeOption.Create('bytes', '');
  Options[3] := TDurationOption.Create('duration', '');
  Options[4] := TCountOption.Create('count', '');
  Options[5] := TScopeListOption.Create('scopes', '', '<path>');
  Options[6] := TEnumOption<TTestColor>.Create('color', '');
  Text := TStringOption.Create('text', '');
  try
    for I := 0 to High(Options) do
    begin
      { The error is the one that applying the value raises. }
      Message := CheckError(Options[I], REFUSED[I]);
      Expect<Boolean>(Message <> '').ToBe(True);
      Expect<string>(Message).ToBe(ApplyError(Options[I], REFUSED[I]));
    end;
    { An integer and every 64-bit kind. }
    for I := 0 to 4 do
      Expect<string>(CheckError(Options[I], '5')).ToBe('');
    Expect<string>(CheckError(Options[5], 'a,b')).ToBe('');
    Expect<string>(CheckError(Options[6], 'GREEN')).ToBe('');
    Expect<string>(CheckError(Text, 'anything')).ToBe('');
    for I := 0 to High(Options) do
      Expect<Boolean>(Options[I].Present).ToBe(False);
    Expect<Integer>((Options[5] as TScopeListOption).Scopes.Count).ToBe(0);
    Expect<Boolean>(Text.Present).ToBe(False);
  finally
    Text.Free;
    for I := 0 to High(Options) do
      Options[I].Free;
  end;
end;

procedure TOptionStateSuite.SetupTests;
begin
  Test('a new option has no trait set and its help text can change',
    TestNewOptionHasNoTraits);
  Test('MarkPresent clears a string option''s earlier value',
    TestMarkPresentClearsAString);
  Test('an option owns its extension', TestOptionOwnsItsExtension);
  Test('CheckValue raises what Apply would and applies nothing',
    TestCheckValueAppliesNothing);
end;

procedure TOptionKindSuite.TestUnitValues;
var
  Memory: TByteSizeOption;
  Timeout: TDurationOption;
  Depth: TCountOption;
begin
  Memory := TByteSizeOption.Create('max-memory', 'Memory');
  Timeout := TDurationOption.Create('timeout', 'Timeout');
  Depth := TCountOption.Create('depth', 'Depth');
  try
    Expect<Integer>(Timeout.Milliseconds(750)).ToBe(750);
    Memory.Apply('64MiB');
    Timeout.Apply('5s');
    Depth.Apply('2900');
    Expect<Int64>(Memory.Value).ToBe(64 * 1024 * 1024);
    Expect<Int64>(Timeout.ValueOr(0)).ToBe(5000);
    Expect<Integer>(Timeout.Milliseconds(750)).ToBe(5000);
    Expect<Int64>(Depth.Value).ToBe(2900);
    Expect<string>(Memory.FormatForHelp).ToBe('--max-memory=<bytes>');
    Expect<string>(Timeout.FormatForHelp).ToBe('--timeout=<duration>');
    Expect<string>(Depth.FormatForHelp).ToBe('--depth=<N>');
    { Reading a value sets nothing. }
    Expect<Int64>(Memory.Parse('1KiB')).ToBe(1024);
    Expect<Int64>(Memory.Value).ToBe(64 * 1024 * 1024);
  finally
    Depth.Free;
    Timeout.Free;
    Memory.Free;
  end;
end;

procedure TOptionKindSuite.TestRejectedValueKeepsItsParts;
var
  Depth: TCountOption;
  Message, Value, Reason: string;
begin
  Depth := TCountOption.Create('depth', 'Depth');
  try
    try
      Depth.Apply('-1');
    except
      on E: EOptionValueError do
      begin
        Message := E.Message;
        Value := E.Value;
        Reason := E.Reason;
      end;
    end;
    Expect<string>(Message).ToBe(
      'Invalid value for --depth: -1 (use a non-negative whole number)');
    Expect<string>(Value).ToBe('-1');
    Expect<string>(Reason).ToBe('use a non-negative whole number');
    Expect<Boolean>(Depth.Present).ToBe(False);
  finally
    Depth.Free;
  end;
end;

procedure TOptionKindSuite.TestMaximum;
var
  Number: TInt64Option;
  Memory: TByteSizeOption;
begin
  Number := TInt64Option.Create('number', 'Number');
  Memory := TByteSizeOption.Create('max-memory', 'Memory');
  try
    Expect<string>(ApplyError(Number, '9223372036854775807')).ToBe('');
    Number.Maximum := 10;
    Memory.Maximum := 1024;
    Expect<string>(ApplyError(Number, '10')).ToBe('');
    Expect<string>(ApplyError(Number, '11')).ToBe(
      'Invalid value for --number: 11 (value is too large)');
    Expect<Int64>(Number.Value).ToBe(10);
    Expect<string>(ApplyError(Memory, '1KiB')).ToBe('');
    Expect<string>(CheckError(Memory, '2KiB')).ToBe(
      'Invalid value for --max-memory: 2KiB (value is too large)');
    { Text that is no number keeps the message it had without a maximum. }
    Expect<string>(ApplyError(Number, 'x')).ToBe(
      'Invalid integer value for --number: x');
  finally
    Memory.Free;
    Number.Free;
  end;
end;

procedure TOptionKindSuite.TestScopeListAccumulates;
var
  Allowed: TScopeListOption;
begin
  Allowed := TScopeListOption.Create('allow-read', 'Allow reads', '<path>');
  try
    Expect<string>(Allowed.FormatForHelp).ToBe('--allow-read[=<path>,...]');
    Expect<string>(ApplyError(Allowed, 'a,b c')).ToBe('');
    Expect<Boolean>(Allowed.Unscoped).ToBe(False);
    Expect<string>(ApplyError(Allowed, '', False)).ToBe('');
    Expect<Boolean>(Allowed.Unscoped).ToBe(True);
    { An attached short value has a scope without `=`. }
    Expect<string>(ApplyError(Allowed, '"d"', False)).ToBe('');
    Expect<Integer>(Allowed.Scopes.Count).ToBe(3);
    Expect<string>(Allowed.Scopes[0]).ToBe('a');
    Expect<string>(Allowed.Scopes[1]).ToBe('b c');
    Expect<string>(Allowed.Scopes[2]).ToBe('"d"');
  finally
    Allowed.Free;
  end;
end;

procedure TOptionKindSuite.TestScopeListRejectsEmptyScopes;
const
  WITH_EMPTY_SCOPE: array[0..4] of string = (',', 'a,', ',a', 'a,,b',
    'a, ,b');
var
  Allowed, Plain: TScopeListOption;
  I: Integer;
begin
  Allowed := TScopeListOption.Create('allow-read', 'Allow reads', '<path>',
    'Permissions', False, 'allow every path');
  Plain := TScopeListOption.Create('deny', 'Deny', '<path>');
  try
    for I := 0 to High(WITH_EMPTY_SCOPE) do
      Expect<string>(ApplyError(Allowed, WITH_EMPTY_SCOPE[I])).ToBe(
        'Empty scope in --allow-read=' + WITH_EMPTY_SCOPE[I]);
    Expect<string>(ApplyError(Allowed, '')).ToBe('--allow-read= has an empty ' +
      'scope list; omit "=" to allow every path');
    Expect<string>(ApplyError(Plain, '')).ToBe(
      '--deny= has an empty scope list');
    { A refused list leaves none of its scopes behind. }
    Expect<Integer>(Allowed.Scopes.Count).ToBe(0);
    Expect<Boolean>(Allowed.Present).ToBe(False);
  finally
    Plain.Free;
    Allowed.Free;
  end;
end;

procedure TOptionKindSuite.TestScopeListRequiringAScope;
var
  FFI, Plain: TScopeListOption;
begin
  FFI := TScopeListOption.Create('allow-ffi', 'Allow libraries', '<library>',
    '', True, '', 'name each library');
  Plain := TScopeListOption.Create('plain', '', '<name>', '', True);
  try
    Expect<string>(FFI.FormatForHelp).ToBe('--allow-ffi=<library>,...');
    Expect<string>(ApplyError(FFI, '', False)).ToBe(
      'usage: --allow-ffi needs a scope: name each library');
    Expect<string>(ApplyError(FFI, '')).ToBe(
      'usage: --allow-ffi needs a scope: name each library');
    Expect<string>(CheckError(FFI, '')).ToBe(
      'usage: --allow-ffi needs a scope: name each library');
    Expect<string>(ApplyError(Plain, '')).ToBe('usage: --plain needs a scope');
    Expect<string>(ApplyError(FFI, 'libm')).ToBe('');
    Expect<Boolean>(FFI.Unscoped).ToBe(False);
  finally
    Plain.Free;
    FFI.Free;
  end;
end;

procedure TOptionKindSuite.TestRemovedOption;
const
  MESSAGE = 'usage: --stack-size was removed in Demo 2.0; use --depth instead';
var
  Removed: TRemovedOption;
begin
  Removed := TRemovedOption.Create('stack-size', 'Demo 2.0',
    'use --depth instead');
  try
    Expect<Boolean>(Removed.Hidden).ToBe(True);
    Expect<string>(ApplyError(Removed, '', False)).ToBe(MESSAGE);
    Expect<string>(ApplyError(Removed, '100')).ToBe(MESSAGE);
    Expect<string>(CheckError(Removed, '100')).ToBe(MESSAGE);
    Expect<Boolean>(Removed.Present).ToBe(False);
  finally
    Removed.Free;
  end;
end;

{$IFDEF CLI_UNICODE_STRINGS}
{ The list holds 8-bit text, which has no unpaired surrogate: the value would
  come back with another character in its place, and name another file. }
procedure TOptionKindSuite.TestListOptionsRefuseAnUnpairedSurrogate;
var
  Allowed: TScopeListOption;
  Define: TRepeatableOption;
  Output: TStringOption;
  Lone, Refusal: string;
begin
  Allowed := TScopeListOption.Create('allow-read', 'Allow reads', '<path>');
  Define := TRepeatableOption.Create('define', 'Define a name');
  Output := TStringOption.Create('output', 'Output path');
  try
    { at run time: a constant is converted by the compiler }
    Lone := './k';
    Lone := Lone + Char($D800) + '.txt';
    Refusal := ApplyError(Allowed, 'a,' + Lone);
    Expect<Integer>(Pos('Invalid value for --allow-read: a,./k', Refusal)).ToBe(1);
    Expect<Boolean>(Pos('(' + NOT_KEPT_REASON + ')', Refusal) > 0).ToBe(True);
    Expect<Boolean>(CheckError(Allowed, Lone) <> '').ToBe(True);
    Expect<Integer>(Allowed.Scopes.Count).ToBe(0);
    Expect<Boolean>(Allowed.Present).ToBe(False);
    Expect<Integer>(Pos('Invalid value for --define: ./k',
      ApplyError(Define, Lone))).ToBe(1);
    Expect<Boolean>(CheckError(Define, Lone) <> '').ToBe(True);
    Expect<Boolean>(CheckError(Define, Char($DC00) + 'x') <> '').ToBe(True);
    Expect<Integer>(Define.Values.Count).ToBe(0);
    Expect<Boolean>(Define.Present).ToBe(False);
    { An option with one value keeps it in the program's own string type. }
    Expect<string>(ApplyError(Output, Lone)).ToBe('');
    Expect<Boolean>(Output.Value = Lone).ToBe(True);
  finally
    Output.Free;
    Define.Free;
    Allowed.Free;
  end;
end;
{$ENDIF}

procedure TOptionKindSuite.SetupTests;
begin
  Test('sizes, durations and counts read their units', TestUnitValues);
  Test('a rejected value''s error carries the value and the reason',
    TestRejectedValueKeepsItsParts);
  Test('Maximum bounds a number of any unit', TestMaximum);
  Test('a scope list adds up its occurrences', TestScopeListAccumulates);
  Test('a scope list refuses an empty scope',
    TestScopeListRejectsEmptyScopes);
  Test('a scope list can require a scope', TestScopeListRequiringAScope);
  Test('a removed option names its replacement', TestRemovedOption);
  {$IFDEF CLI_UNICODE_STRINGS}
  Test('an option that keeps a list refuses an unpaired surrogate',
    TestListOptionsRefuseAnUnpairedSurrogate);
  {$ENDIF}
end;

begin
  TestRunnerProgram.AddSuite(TOptionListSuite.Create(
    'CLI.Options: TOptionList'));
  TestRunnerProgram.AddSuite(TOptionStateSuite.Create(
    'CLI.Options: option state'));
  TestRunnerProgram.AddSuite(TOptionKindSuite.Create(
    'CLI.Options: option kinds'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

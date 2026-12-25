{ Exercise private FPC units through the real compiler and generated
  programs. A wrapper controls compiler metadata and selected failures. }
program UnitCache.E2E.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  Classes,
  StrUtils,
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch;

const
  Manifest = '[package]'#10'name = "units"'#10'version = "1.0.0"'#10
    + 'units = ["src"]'#10'[build]'#10
    + 'demo = { source = "src/main.pas", output = "build/demo" }'#10;
  ProgramBody = ' uses Bridge, Side; begin WriteLn(''total='', Mirror + Echo); end.'#10;
  PrivateValue = 'fixture-embedded-value';

type
  TLWPTPrivateUnits = class(TTestSuite)
  private
    FRoot, FTool, FCache: string;
    procedure Provider(const AValue: Integer; const AType: string = 'Integer');
    function Invoke(const AArgs: array of string; const AFault: string = '';
      const AExitCode: Integer = 0): string;
    procedure Compilations(const AText, AFile: string; const ACount: Integer);
    procedure CheckCold(const AText: string);
    procedure CheckInputs(const AEnvironment: TStringArray; const AExpected: Integer;
      const AHit: Boolean);
  public
    procedure BeforeEach; override;
    procedure AfterEach; override;
    procedure SetupTests; override;
    procedure TestEdits;
    procedure TestInvalidation;
    procedure TestSubstitutions;
    procedure TestMacroInputs;
    procedure TestWildcardInputs;
    procedure TestDefaultConfig;
    procedure TestConfigurationRace;
    procedure TestConfigurationBetweenPrograms;
    {$IFDEF UNIX}
    procedure TestExplicitPathPermissions;
    {$ENDIF}
    procedure TestRetry;
    procedure TestShared;
    procedure TestIndependentConsumers;
    procedure TestPrivateAddition;
    procedure TestRefusedPublication;
    procedure TestAdjacentUnits;
    procedure TestSourceUnitPath;
    procedure TestSourceIncludePath;
    procedure TestDifferentConsumers;
    procedure TestSearchInputs;
    procedure TestResponseFile;
    procedure TestDeclaredInputs;
    procedure TestTraceLimit;
    procedure TestRetryIdentity;
    procedure TestRetryArtifact;
    procedure TestExternalInclude;
    procedure TestNamespace;
    procedure TestSourceSearch;
    procedure TestMultilineStrings;
    procedure TestRunConfiguration;
    procedure TestConditionalOptions;
    procedure TestOperandWrapper;
    procedure TestPinnedCompiler;
    procedure TestIndependentWrapper;
    procedure TestTraceDiagnostics;
    procedure TestIncludedMode;
    procedure TestReasons;
    procedure TestLinkedFiles;
    procedure TestIncludeEdits;
    procedure TestRootFiles;
    {$IFDEF UNIX}
    procedure TestLinkedLibrary;
    {$ENDIF}
    procedure TestPrerequisiteOutputs;
    procedure TestWrapperPrerequisite;
    procedure UseWrapper;
    function InstalledCompilerConfig: string;
  end;

procedure TLWPTPrivateUnits.Provider(const AValue: Integer; const AType: string);
var
  Path: string;
begin
  Path := FRoot + '/src/Provider.pas';
  WriteTextFile(Path, 'unit Provider; {$mode delphi} interface function Get: ' + AType
    + '; implementation function Get: ' + AType + '; begin Result := ' + IntToStr(AValue)
    + ' end; end.'#10);
  { All edits have the same old timestamp, including the first version. }
  SetFileModificationTime(Path, 1650000000, 0);
end;

function TLWPTPrivateUnits.Invoke(const AArgs: array of string; const AFault: string;
  const AExitCode: Integer): string;
var
  Run: TLwptResult;
  Env: TStringArray;
begin
  Env := TStringArray.Create(UpperCase(FTool) + '_CACHE_DIR=' + FCache,
    UpperCase(FTool) + '_TEST_UNIT_INTERNAL_ERROR=' + AFault);
  if AFault = '' then Run := RunLwpt(AArgs, FRoot, Env)
  else Run := RunLwptTesting(AArgs, FRoot, Env);
  Result := Run.Stdout + Run.Stderr;
  if AFault = 'always' then Expect<Boolean>(Run.ExitCode <> 0).ToBe(True)
  else if Run.ExitCode <> AExitCode then Fail(Result);
end;

procedure TLWPTPrivateUnits.BeforeEach;
begin
  FTool := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  FRoot := CreateScratchRoot('unit-cache') + '/project with spaces';
  FCache := ExtractFileDir(FRoot) + '/objects';
  WriteTextFile(FRoot + '/' + FTool + '.toml', Manifest);
  Provider(42);
  WriteTextFile(FRoot + '/src/Bridge.pas', 'unit Bridge; {$mode delphi} interface '
    + 'function Mirror: Integer; implementation uses Provider; '
    + 'function Mirror: Integer; begin Result := Get end; end.'#10);
  WriteTextFile(FRoot + '/src/Side.pas', 'unit Side; {$mode delphi} interface '
    + 'function Echo: Integer; implementation function Echo: Integer; '
    + 'begin Result := {$i Value.inc} end; end.'#10);
  WriteTextFile(FRoot + '/src/Value.inc', '10'#10);
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo;' + ProgramBody);
  Invoke(['install']);
end;

procedure TLWPTPrivateUnits.AfterEach;
begin
  RecursiveDelete(ExtractFileDir(FRoot));
end;

procedure TLWPTPrivateUnits.Compilations(const AText, AFile: string; const ACount: Integer);
var
  Lines: TStringList;
  Line: string;
  Count: Integer;
begin
  Count := 0;
  Lines := TStringList.Create;
  try
    Lines.Text := AText;
    for Line in Lines do
      if StartsText('Compiling ', Line) and EndsText(AFile, Line) then Inc(Count);
    if Count <> ACount then Fail(Format('expected %d compiles of %s, got %d'#10'%s',
      [ACount, AFile, Count, AText]));
  finally
    Lines.Free;
  end;
end;

procedure TLWPTPrivateUnits.CheckCold(const AText: string);
begin
  Expect<Integer>(Pos('unit cache: restored', AText)).ToBe(0);
  Compilations(AText, 'Provider.pas', 1);
  Compilations(AText, 'Bridge.pas', 1);
  Compilations(AText, 'Side.pas', 1);
end;

{ Exercise the two consumers separately. A stale test executable could
  still pass even after the new input should make the program fail. }
procedure TLWPTPrivateUnits.CheckInputs(const AEnvironment: TStringArray;
  const AExpected: Integer; const AHit: Boolean);
var
  Child: TLwptResult;
  Log: string;

  procedure CheckCache(const ACommand, AMarker: string);
  begin
    if (Pos(AMarker, Log) > 0) <> AHit then
      Fail(Format('%s with value %d expected cache hit %s'#10'%s',
        [ACommand, AExpected, BoolToStr(AHit, True), Log]));
  end;

begin
  Child := RunLwpt(['build', '--run', '--verbose'], FRoot, AEnvironment);
  Log := Child.Stdout + Child.Stderr;
  if Child.ExitCode <> 0 then Fail(Log);
  Expect<Integer>(Pos(PrivateValue, Log)).ToBe(0);
  if Pos('total=' + IntToStr(AExpected + 10), Log) = 0 then
    Fail(Format('expected total=%d'#10'%s', [AExpected + 10, Log]));
  CheckCache('build', 'cache hit:');
  Child := RunLwpt(['test', 'src/Probe.Test.pas', '--verbose'], FRoot, AEnvironment);
  Log := Child.Stdout + Child.Stderr;
  if Child.ExitCode <> Ord(AExpected <> 42) then Fail(Log);
  Expect<Integer>(Pos(PrivateValue, Log)).ToBe(0);
  if (AExpected <> 42) and (Pos('exit 7', Log) = 0) then Fail('expected exit 7'#10 + Log);
  CheckCache('test', 'cache hit');
end;

procedure TLWPTPrivateUnits.TestSubstitutions;
var
  Env: TStringArray;

  procedure CheckSibling(const AHit: Boolean);
  var
    Child: TLwptResult;
  begin
    Child := RunLwpt(['test', 'src/Sibling.Test.pas', '--verbose'], FRoot, Env);
    if Child.ExitCode <> 0 then Fail(Child.Stdout + Child.Stderr);
    Expect<Boolean>(Pos('cache hit:', Child.Stdout) > 0).ToBe(AHit);
  end;

begin
  WriteTextFile(FRoot + '/src/Provider.pas', 'unit Provider; {$mode delphi} interface '
    + 'function Get: Integer; implementation uses SysUtils; '
    + 'function Get: Integer; begin Result := StrToInt({$I Number.inc}) end; end.'#10);
  WriteTextFile(FRoot + '/src/Number.inc', '{$I %fixture_number%}'#10);
  { An unchanged program can still hit when platform guards share the
    terminator. Both possible imports must preserve their inputs. }
  WriteTextFile(FRoot + '/src/Bridge.pas', 'unit Bridge; {$mode delphi} interface '
    + 'function Mirror: Integer; implementation uses '
    + '{$ifdef UNIX}Provider{$endif}{$ifdef MSWINDOWS}Provider{$endif}; '
    + 'function Mirror: Integer; begin Result := Get end; end.'#10);
  WriteTextFile(FRoot + '/src/Sibling.Test.pas',
    'program Sibling; uses Side; begin if Echo <> 10 then Halt(9) end.'#10);
  WriteTextFile(FRoot + '/src/Probe.Test.pas',
    'program Probe; uses Bridge; begin if Mirror <> 42 then Halt(7) end.'#10);
  Env := TStringArray.Create(UpperCase(FTool) + '_CACHE_DIR=' + FCache, 'FIXTURE_NUMBER=42',
    'UNUSED_NUMBER=1');
  CheckInputs(Env, 42, False);
  Env[2] := 'UNUSED_NUMBER=2';
  CheckInputs(Env, 42, True);
  CheckSibling(False);
  Env[1] := 'FIXTURE_NUMBER=43';
  CheckInputs(Env, 43, False);
  CheckSibling(True);
  { Force program misses while leaving the transitive unit unchanged. }
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo; { edit }' + ProgramBody);
  WriteTextFile(FRoot + '/src/Probe.Test.pas',
    'program Probe; { edit } uses Bridge; begin if Mirror <> 42 then Halt(7) end.'#10);
  Env[1] := 'FIXTURE_NUMBER=44';
  CheckInputs(Env, 44, False);
  { A compiler constant wins over a variable with the same name. }
  WriteTextFile(FRoot + '/src/Number.inc', '''42'' + Copy({$I %FPCVERSION%}, 1, 0)'#10);
  CheckInputs(Env, 42, False);
  Env[2] := 'FPCVERSION=unused';
  CheckInputs(Env, 42, True);
  WriteTextFile(FRoot + '/src/Number.inc', '''42'' + Copy({$I %TIME%}, 1, 0)'#10);
  CheckInputs(Env, 42, False);
  CheckInputs(Env, 42, False);
  WriteTextFile(FRoot + '/src/Number.inc', '''42'' + Copy({$I %DATE%}, 1, 0)'#10);
  CheckInputs(Env, 42, False);
  CheckInputs(Env, 42, False);
  WriteTextFile(FRoot + '/src/Number.inc', '''42'' {$ifdef NEVER_DEFINED}'
    + ' + {$I %NOT-AN-IDENTIFIER%} {$endif}'#10);
  CheckInputs(Env, 42, False);
  CheckInputs(Env, 42, False);
  { FPC also accepts a final dot to open an extensionless include. }
  WriteTextFile(FRoot + '/src/Number.inc', '{$I Literal.}'#10);
  WriteTextFile(FRoot + '/src/Literal', '{$I %FIXTURE_NUMBER%}'#10);
  CheckInputs(Env, 44, False);
  CheckInputs(Env, 44, True);
  Env[1] := 'FIXTURE_NUMBER=42';
  CheckInputs(Env, 42, False);
end;

procedure TLWPTPrivateUnits.TestMacroInputs;
var
  Env: TStringArray;
begin
  { Macro expansion hides the unit containing the substitution. The
    program uses only the number and never prints the extra value. }
  Env := TStringArray.Create(UpperCase(FTool) + '_CACHE_DIR=' + FCache,
    'FIXTURE_NUMBER=42', 'FIXTURE_LABEL=' + PrivateValue);
  WriteTextFile(FRoot + '/src/Provider.pas', 'unit Provider; {$mode delphi} interface '
    + 'function Get: Integer; implementation uses SysUtils; '
    + 'function Get: Integer; begin Result := StrToInt({$I %FIXTURE_NUMBER%})'
    + ' + Length({$I %FIXTURE_LABEL%}) * 0 end; end.'#10);
  WriteTextFile(FRoot + '/src/Probe.Test.pas',
    'program Probe; uses Bridge; begin if Mirror <> 42 then Halt(7) end.'#10);
  WriteTextFile(FRoot + '/src/Bridge.pas', 'unit Bridge; {$mode delphi} interface '
    + 'function Mirror: Integer; implementation {$macro on}{$define Hidden:=Provider} '
    + 'uses Hidden; function Mirror: Integer; begin Result := Get end; end.'#10);
  CheckInputs(Env, 42, False);
  CheckInputs(Env, 42, True);
  Env[1] := 'FIXTURE_NUMBER=43';
  CheckInputs(Env, 43, False);
  WriteTextFile(FRoot + '/src/Bridge.pas', 'unit Bridge; {$mode delphi} interface '
    + 'function Mirror: Integer; implementation {$macro on}{$define Hidden:=Provider,SysUtils} '
    + 'uses Hidden; function Mirror: Integer; begin Result := Get end; end.'#10);
  CheckInputs(Env, 43, False);
  CheckInputs(Env, 43, False);
  Env[1] := 'FIXTURE_NUMBER=42';
  CheckInputs(Env, 42, False);
  { A definition can precede the uses clause in a different file. }
  WriteTextFile(FRoot + '/src/Macros.inc', '{$define Hidden:=Provider}'#10);
  WriteTextFile(FRoot + '/src/Bridge.pas', 'unit Bridge; {$mode delphi} interface '
    + 'function Mirror: Integer; implementation {$macro on}{$I Macros.inc} '
    + 'uses Hidden; function Mirror: Integer; begin Result := Get end; end.'#10);
  CheckInputs(Env, 42, False);
  CheckInputs(Env, 42, True);
  Env[1] := 'FIXTURE_NUMBER=43';
  CheckInputs(Env, 43, False);
  { The option supplies the alias. Ordinary value and type macros
    must not disable the unchanged repeat. }
  WriteTextFile(FRoot + '/src/Macros.inc', '{$define N:=3}{$define LabelText:=''1.0''}'
    + '{$define TItem:=Integer}'#10);
  WriteTextFile(FRoot + '/' + FTool + '.toml', Manifest
    + '[compiler]'#10'default = "custom"'#10'[compiler.profiles.custom]'#10
    + 'driver = "fpc"'#10'args = ["@flags.cfg"]'#10);
  WriteTextFile(FRoot + '/flags.cfg', '-Sm'#10'-dHidden:=Provider'#10);
  CheckInputs(Env, 43, False);
  CheckInputs(Env, 43, True);
  Env[1] := 'FIXTURE_NUMBER=42';
  CheckInputs(Env, 42, False);
end;

procedure TLWPTPrivateUnits.TestWildcardInputs;
var
  Env: TStringArray;
begin
  Env := TStringArray.Create(UpperCase(FTool) + '_CACHE_DIR=' + FCache);
  WriteTextFile(FRoot + '/src/Probe.Test.pas',
    'program Probe; uses Bridge; begin if Mirror <> 42 then Halt(7) end.'#10);
  WriteTextFile(FRoot + '/src/Provider.pas', 'unit Provider; interface uses ExtraUnit; '
    + 'const Get = Value; implementation end.'#10);
  WriteTextFile(FRoot + '/extra/ExtraUnit.pas', 'unit ExtraUnit; interface '
    + 'const Value = 42; implementation end.'#10);
  WriteTextFile(FRoot + '/opts/branch/paths.cfg', '-Fuextra'#10);
  WriteTextFile(FRoot + '/' + FTool + '.cfg', '-Fusrc'#10'-Fuopts/*/../../extra'#10);
  CheckInputs(Env, 42, False);
  CheckInputs(Env, 42, False);
  WriteTextFile(FRoot + '/' + FTool + '.cfg', '-Fusrc'#10
    + '#CFGDIR opts/*'#10'#INCLUDE paths.cfg'#10);
  CheckInputs(Env, 42, False);
  CheckInputs(Env, 42, False);
  WriteTextFile(FRoot + '/extra/ExtraUnit.pas', 'unit ExtraUnit; interface '
    + 'const Value = 43; implementation end.'#10);
  CheckInputs(Env, 43, False);
end;

function TLWPTPrivateUnits.InstalledCompilerConfig: string;
const
  Prefix = 'Reading options from file ';
var
  Lines: TStringList;
  Log, Line: string;
begin
  { Reuse the installed compiler's own RTL and linker settings. Only the
    copy in the scratch directory changes. }
  if RunChildCommand(FRoot, TestCompilerExecutable, ['-vt', '-h'], Log) <> 0 then Fail(Log);
  Result := '';
  Lines := TStringList.Create;
  try
    Lines.Text := Log;
    for Line in Lines do
      if StartsStr(Prefix, Line) then
      begin
        Result := ReadBinaryFile(Copy(Line, Length(Prefix) + 1, MaxInt));
        Break;
      end;
  finally
    Lines.Free;
  end;
  if Result = '' then Fail('could not find the compiler configuration in ' + Log);
end;

procedure TLWPTPrivateUnits.TestDefaultConfig;
var
  Env: TStringArray;
  Config, Selector, Directory: string;
  {$IFDEF UNIX}
  Handle: THandle;
  Listing: pDir;
  {$ENDIF}
begin
  Config := InstalledCompilerConfig;
  Directory := ExtractFileDir(FRoot);
  Selector := Directory + '/selector.cfg';
  WriteTextFile(Directory + '/fpc.cfg', Config + #10'#INCLUDE ../selector.cfg'#10);
  WriteTextFile(Selector, '-dFIRST'#10);
  SetFileModificationTime(Selector, 1650000000, 0);
  WriteTextFile(FRoot + '/src/Provider.pas', 'unit Provider; interface '
    + 'const Get = {$ifdef FIRST}42{$else}43{$endif}; implementation end.'#10);
  WriteTextFile(FRoot + '/src/Probe.Test.pas',
    'program Probe; uses Bridge; begin if Mirror <> 42 then Halt(7) end.'#10);
  Env := TStringArray.Create(UpperCase(FTool) + '_CACHE_DIR=' + FCache,
    'PPC_CONFIG_PATH=' + Directory, 'HOME=' + Directory);
  {$IFDEF MSWINDOWS}
  { The installed configuration can use profile-relative search paths.
    Keep those inputs fixed while testing which configuration wins. }
  SetLength(Env, 5);
  Env[3] := 'USERPROFILE=' + Directory + '/user';
  Env[4] := 'ALLUSERSPROFILE=' + Directory + '/shared';
  {$ENDIF}
  CheckInputs(Env, 42, False);
  CheckInputs(Env, 42, True);
  WriteTextFile(Selector, '-uFIRST'#10);
  SetFileModificationTime(Selector, 1650000000, 0);
  CheckInputs(Env, 43, False);
  WriteTextFile(Directory + '/other/fpc.cfg', Config + #10'-dFIRST'#10);
  Env[1] := 'PPC_CONFIG_PATH=' + Directory + '/other';
  CheckInputs(Env, 42, False);
  CheckInputs(Env, 42, True);
  Env[1] := 'PPC_CONFIG_PATH=' + Directory;
  CheckInputs(Env, 43, True);
  {$IFDEF UNIX}
  WriteTextFile(Directory + '/.fpc.cfg', Config + #10'-dFIRST'#10);
  CheckInputs(Env, 42, False);
  CheckInputs(Env, 42, True);
  if not DeleteFile(Directory + '/.fpc.cfg') then RaiseLastOSError;
  CheckInputs(Env, 43, True);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  WriteTextFile(Directory + '/shared/fpc.cfg', Config + #10'-dFIRST'#10);
  CheckInputs(Env, 43, True);
  Env[1] := 'PPC_CONFIG_PATH=' + Directory + '/empty';
  CheckInputs(Env, 42, False);
  CheckInputs(Env, 42, True);
  WriteTextFile(Directory + '/user/fpc.cfg', Config + #10'-uFIRST'#10);
  CheckInputs(Env, 43, False);
  CheckInputs(Env, 43, True);
  SetLength(Env, 3);
  Env[1] := 'PPC_CONFIG_PATH=' + Directory;
  {$ENDIF}
  { A previously absent project configuration wins over the same user
    configuration, without an environment change. }
  WriteTextFile(FRoot + '/fpc.cfg', Config + #10'-dFIRST'#10);
  CheckInputs(Env, 42, False);
  {$IFDEF UNIX}
  { An inactive branch must not prevent a valid compile. A privileged
    test process can still read the file, so check before asserting a miss. }
  WriteTextFile(FRoot + '/fpc.cfg', Config + #10'-dFIRST'#10
    + '#IFDEF UNUSED_TEST_BRANCH'#10'#INCLUDE ../selector.cfg'#10'#ENDIF'#10);
  if FpChmod(Selector, 0) <> 0 then RaiseLastOSError;
  try
    Handle := FileOpen(Selector, fmOpenRead);
    if Handle <> THandle(-1) then FileClose(Handle)
    else
    begin
      CheckInputs(Env, 42, False);
      CheckInputs(Env, 42, False);
    end;
  finally
    if FpChmod(Selector, &600) <> 0 then RaiseLastOSError;
  end;
  {$ENDIF}
  { Neither input is under a project source root. Both paths come
    solely from the default configuration. }
  WriteTextFile(FRoot + '/fpc.cfg', Config + #10'-Fu../more'#10'-Fi../more'#10
    + '#IFDEF UNUSED_TEST_BRANCH'#10'-Fu../inactive'#10'-Fi../inactive'#10'#ENDIF'#10);
  WriteTextFile(Directory + '/inactive/OffsetUnit.pas', 'unit OffsetUnit; interface '
    + 'const OffsetText = ''0''; implementation end.'#10);
  WriteTextFile(Directory + '/inactive/Number.inc', '''42'''#10);
  WriteTextFile(Directory + '/more/OffsetUnit.pas', 'unit OffsetUnit; interface '
    + 'const OffsetText = {$I %FIXTURE_OFFSET%}; implementation end.'#10);
  WriteTextFile(Directory + '/more/Number.inc', '{$I %FIXTURE_NUMBER%}'#10);
  WriteTextFile(FRoot + '/src/Provider.pas', 'unit Provider; {$mode delphi} interface '
    + 'function Get: Integer; implementation uses SysUtils, OffsetUnit; '
    + 'function Get: Integer; begin Result := StrToInt({$I Number.inc})'
    + ' + StrToInt(OffsetText) end; end.'#10);
  SetLength(Env, 5);
  Env[3] := 'FIXTURE_NUMBER=42';
  Env[4] := 'FIXTURE_OFFSET=0';
  CheckInputs(Env, 42, False);
  CheckInputs(Env, 42, True);
  Env[3] := 'FIXTURE_NUMBER=43';
  CheckInputs(Env, 43, False);
  Env[4] := 'FIXTURE_OFFSET=1';
  CheckInputs(Env, 44, False);
  {$IFDEF UNIX}
  Selector := Directory + '/inactive/Number.inc';
  if FpChmod(Selector, 0) <> 0 then RaiseLastOSError;
  try
    Handle := FileOpen(Selector, fmOpenRead);
    if Handle <> THandle(-1) then FileClose(Handle)
    else CheckInputs(Env, 44, False);
  finally
    if FpChmod(Selector, &600) <> 0 then RaiseLastOSError;
  end;
  { With directory caching disabled FPC can open the known names in
    more/ without listing it. The inactive files must not stand in for
    those sources in either cache. }
  WriteTextFile(FRoot + '/fpc.cfg', Config + #10'-Fd'#10'-Fu../more'#10'-Fi../more'#10
    + '#IFDEF UNUSED_TEST_BRANCH'#10'-Fu../inactive'#10'-Fi../inactive'#10'#ENDIF'#10);
  if FpChmod(Directory + '/more', &111) <> 0 then RaiseLastOSError;
  try
    Listing := FpOpenDir(PChar(Directory + '/more'));
    if Listing <> nil then FpCloseDir(Listing^)
    else
    begin
      CheckInputs(Env, 44, False);
      CheckInputs(Env, 44, False);
      Env[4] := 'FIXTURE_OFFSET=0';
      CheckInputs(Env, 43, False);
    end;
  finally
    if FpChmod(Directory + '/more', &755) <> 0 then RaiseLastOSError;
  end;
  {$ENDIF}
end;

{$IFDEF UNIX}
procedure TLWPTPrivateUnits.TestExplicitPathPermissions;
var
  Env: TStringArray;
  Directory, Unused: string;
  Handle: THandle;
  Listing: pDir;
  Value: Integer;
begin
  Directory := FRoot + '/extra';
  WriteTextFile(FRoot + '/' + FTool + '.cfg', '-Fusrc'#10'-Fd'#10'-Fuextra'#10);
  WriteTextFile(FRoot + '/src/Provider.pas', 'unit Provider; interface uses ExtraUnit; '
    + 'const Get = Value; implementation end.'#10);
  WriteTextFile(FRoot + '/src/Probe.Test.pas',
    'program Probe; uses Bridge; begin if Mirror <> 42 then Halt(7) end.'#10);
  Env := TStringArray.Create(UpperCase(FTool) + '_CACHE_DIR=' + FCache);
  for Value := 42 to 43 do
  begin
    WriteTextFile(Directory + '/extraunit.pas', 'unit ExtraUnit; interface '
      + 'const Value = ' + IntToStr(Value) + '; implementation end.'#10);
    SetFileModificationTime(Directory + '/extraunit.pas', 1650000000, 0);
    if FpChmod(Directory, &111) <> 0 then RaiseLastOSError;
    try
      Listing := FpOpenDir(PChar(Directory));
      if Listing <> nil then FpCloseDir(Listing^)
      else CheckInputs(Env, Value, False);
    finally
      if FpChmod(Directory, &755) <> 0 then RaiseLastOSError;
    end;
  end;
  { A file in the search tree can be unreadable but unused by FPC. }
  Unused := Directory + '/unused.pas';
  WriteTextFile(Unused, 'unit Unused; interface implementation end.'#10);
  if FpChmod(Unused, 0) <> 0 then RaiseLastOSError;
  try
    Handle := FileOpen(Unused, fmOpenRead);
    if Handle <> THandle(-1) then FileClose(Handle)
    else
    begin
      CheckInputs(Env, 43, False);
      CheckInputs(Env, 43, False);
    end;
  finally
    if FpChmod(Unused, &600) <> 0 then RaiseLastOSError;
  end;
  CheckInputs(Env, 43, False);
  CheckInputs(Env, 43, True);
end;
{$ENDIF}

procedure TLWPTPrivateUnits.TestEdits;
var
  Log: string;
begin
  Log := Invoke(['build', '--run', '--verbose']);
  CheckCold(Log);
  { The include trace is input for the cache, not output for the reader. }
  Expect<Integer>(Pos('Value.inc', Log)).ToBe(0);
  Expect<Boolean>(Pos('total=52', Log) > 0).ToBe(True);
  Log := Invoke(['build', '--run', '--verbose']);
  Expect<Boolean>(Pos('cache hit:', Log) > 0).ToBe(True);
  Compilations(Log, 'Provider.pas', 0);
  Provider(43);
  Log := Invoke(['build', '--run', '--verbose']);
  Expect<Boolean>(Pos('total=53', Log) > 0).ToBe(True);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Bridge.pas', 0);
  Compilations(Log, 'Side.pas', 0);
  Provider(44, 'Int64');
  Log := Invoke(['build', '--run', '--verbose']);
  Expect<Boolean>(Pos('total=54', Log) > 0).ToBe(True);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Bridge.pas', 1);
  Compilations(Log, 'Side.pas', 0);
end;

procedure TLWPTPrivateUnits.TestInvalidation;
var
  Child: TLwptResult;
begin
  Invoke(['build']);
  WriteTextFile(FRoot + '/' + FTool + '.toml',
    StringReplace(Manifest, ' }', ', flags = ["-dOTHER_PROFILE"] }', []));
  CheckCold(Invoke(['build', '--verbose']));
  CheckCold(Invoke(['build', '--verbose', '--no-cache']));
  CheckCold(Invoke(['build', '--verbose', '--clean']));
  Provider(77);
  Child := RunLwpt(['build', '--run', '--verbose'], FRoot,
    [UpperCase(FTool) + '_CACHE_DIR=' + FCache + '-empty',
     UpperCase(FTool) + '_CACHE_MAX_BYTES=0',
     UpperCase(FTool) + '_TEST_UNIT_INTERNAL_ERROR=always']);
  if Child.ExitCode <> 0 then Fail(Child.Stdout + Child.Stderr);
  CheckCold(Child.Stdout);
  Expect<Boolean>(Pos('total=87', Child.Stdout) > 0).ToBe(True);
end;

procedure TLWPTPrivateUnits.TestRetry;
var
  Log: string;
begin
  Invoke(['build']);
  Provider(43);
  Log := Invoke(['build', '--run', '--verbose'], 'warm');
  Expect<Boolean>(Pos('retrying from empty units', Log) > 0).ToBe(True);
  Compilations(Log, 'Side.pas', 1);
  Expect<Boolean>(Pos('total=53', Log) > 0).ToBe(True);
  Provider(44);
  Log := Invoke(['build', '--verbose'], 'always');
  Expect<Boolean>(Pos('retrying from empty units', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('Internal error 200611031', Log) > 0).ToBe(True);
  Log := Invoke(['build', '--run', '--verbose']);
  Compilations(Log, 'Provider.pas', 1);
  Expect<Boolean>(Pos('total=54', Log) > 0).ToBe(True);
end;

procedure TLWPTPrivateUnits.TestAdjacentUnits;
var
  Name, Log: string;
begin
  for Name in TStringArray.Create('First', 'Second') do
  begin
    WriteTextFile(FRoot + '/src/' + Name + '/Choice.pas',
      'unit Choice; interface const Value = ''' + Name + '''; implementation end.'#10);
    WriteTextFile(FRoot + '/src/' + Name + '/' + Name + '.Test.pas',
      'program Example; uses Choice; begin WriteLn(''' + Name + '='', Value) end.'#10);
  end;
  Log := Invoke(['test', '--jobs=1', '--verbose']);
  Expect<Boolean>(Pos('First=First', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('Second=Second', Log) > 0).ToBe(True);
  Compilations(Log, 'Choice.pas', 2);
end;

procedure TLWPTPrivateUnits.TestSourceUnitPath;
var
  Log: string;

  procedure CheckChoices;
  begin
    Expect<Boolean>(Pos('ordinary=42', Log) > 0).ToBe(True);
    Expect<Boolean>(Pos('selected=777', Log) > 0).ToBe(True);
    Expect<Boolean>(Pos('source changes the compiler search path', Log) > 0).ToBe(True);
  end;

begin
  { The programs share their directory and flags. The second one adds
    a different Provider before the ordinary search can reach src. }
  WriteTextFile(FRoot + '/tests/extra/Provider.pas',
    'unit Provider; interface const Get = 777; implementation end.'#10);
  WriteTextFile(FRoot + '/tests/A.Test.pas',
    'program Ordinary; uses Provider; begin WriteLn(''ordinary='', Get) end.'#10);
  WriteTextFile(FRoot + '/tests/B.Test.pas',
    'program Selected; {$UNITPATH extra} uses Provider; begin WriteLn(''selected='', Get) end.'#10);
  Log := Invoke(['test', '--jobs=1', '--verbose', 'tests/A.Test.pas', 'tests/B.Test.pas']);
  CheckChoices;
  Compilations(Log, 'Provider.pas', 2);
  Log := Invoke(['test', '--jobs=2', '--verbose', 'tests/A.Test.pas', 'tests/B.Test.pas']);
  CheckChoices;
  Expect<Boolean>(Pos('cache hit:', Log) > 0).ToBe(True);
  Compilations(Log, 'Provider.pas', 1);
end;

procedure TLWPTPrivateUnits.TestSourceIncludePath;
var
  Log: string;
begin
  { The new include directory is outside the manifest's search roots.
    A nested directive changes the meaning of an otherwise ordinary include. }
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo; {$I paths.inc} {$I selected.inc}'
    + ' begin WriteLn(''chosen='', Choice) end.'#10);
  WriteTextFile(FRoot + '/src/paths.inc', '{$INCLUDEPATH extra}'#10);
  WriteTextFile(FRoot + '/extra/selected.inc', 'const Choice = 11;'#10);
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('chosen=11', Log) > 0).ToBe(True);
  WriteTextFile(FRoot + '/extra/selected.inc', 'const Choice = 33;'#10);
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('chosen=33', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('cache miss: unbounded-inputs', Log) > 0).ToBe(True);
end;

{ A build that reuses nothing has to say which construct prevented it. }
procedure TLWPTPrivateUnits.TestReasons;
var
  Log: string;

  procedure Check(const AText: string);
  begin
    if Pos(AText, Log) = 0 then Fail('missing "' + AText + '" in'#10 + Log);
  end;

  procedure CheckSources;
  begin
    Check('src/Side.pas:3: unverified linker input images.rc');
    Check('src/Extra.inc:2: time-dependent source substitution %TIME%');
    Check('src/Bridge.pas:2: unresolved include "Absent.inc"');
  end;

begin
  WriteTextFile(FRoot + '/src/Side.pas', 'unit Side; {$mode delphi} interface'#10
    + 'function Echo: Integer; implementation'#10
    + '{$ifdef NEVER_DEFINED}{$R images.rc}{$endif}{$I Extra.inc}'#10
    + 'function Echo: Integer; begin Result := {$i Value.inc} end; end.'#10);
  WriteTextFile(FRoot + '/src/Extra.inc', #10'const Built = {$I %TIME%};'#10);
  WriteTextFile(FRoot + '/src/Bridge.pas', 'unit Bridge; {$mode delphi} interface'#10
    + '{$ifdef NEVER_DEFINED}{$I Absent.inc}{$endif}'#10
    + 'function Mirror: Integer; implementation uses Provider;'#10
    + 'function Mirror: Integer; begin Result := Get end; end.'#10);
  WriteTextFile(FRoot + '/src/Probe.Test.pas',
    'program Probe; uses Bridge, Side; begin if Mirror + Echo <> 52 then Halt(7) end.'#10);
  Log := Invoke(['build', '--verbose']);
  Check('cache miss: unbounded-inputs: ');
  CheckSources;
  Log := Invoke(['test', '--verbose', 'src/Probe.Test.pas']);
  Check('cache bypass: unavailable (');
  CheckSources;
  Log := Invoke(['build']);
  Expect<Integer>(Pos('Extra.inc', Log)).ToBe(0);
  { The log of a failing entry is printed also without --verbose. }
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo; uses Bridge, Side; begin Missing end.'#10);
  Log := Invoke(['build'], '', 1);
  Delete(Log, 1, Pos('(log: ', Log) + Length('(log: ') - 1);
  Log := ReadBinaryFile(FRoot + '/' + Copy(Log, 1, Pos(')', Log) - 1));
  Check('cache miss: unbounded-inputs' + LineEnding);
  Expect<Integer>(Pos('Extra.inc:', Log)).ToBe(0);
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo;' + ProgramBody);
  { A complete result can still be reused when its units cannot. }
  WriteTextFile(FRoot + '/src/Extra.inc', '{$I ../src/Value.inc}'#10);
  WriteTextFile(FRoot + '/src/Value.inc', '{ empty }'#10);
  WriteTextFile(FRoot + '/src/Side.pas', 'unit Side; {$mode delphi} interface'#10
    + 'function Echo: Integer; implementation'#10
    + '{$I Extra.inc}'#10
    + 'function Echo: Integer; begin Result := 10 end; end.'#10);
  WriteTextFile(FRoot + '/src/Bridge.pas', 'unit Bridge; {$mode delphi} interface '
    + 'function Mirror: Integer; implementation uses Provider; '
    + 'function Mirror: Integer; begin Result := Get end; end.'#10);
  Log := Invoke(['build', '--verbose']);
  Check('cache miss: no-result');
  Check('unit cache bypass: src/Extra.inc:1: explicit path');
  WriteTextFile(FRoot + '/src/Extra.inc', #10);
  Log := Invoke(['build', '--verbose']);
  Check('unit cache: nothing restored: no-result');
  { A failing test prints its log. Only a verbose one explains the units. }
  WriteTextFile(FRoot + '/src/Broken.Test.pas', 'program Broken; uses Bridge; begin WriteLn(''broken''); Halt(3) end.'#10);
  Log := Invoke(['test', 'src/Broken.Test.pas'], '', 1);
  Expect<Integer>(Pos('unit cache', Log)).ToBe(0);
  Expect<Boolean>(Pos('broken', Log) > 0).ToBe(True);
  RecursiveDelete(FCache);
  Log := Invoke(['test', '--verbose', 'src/Broken.Test.pas'], '', 1);
  Check('unit cache: nothing restored: no-result');
  {$IFDEF LINUX}
  { The compile succeeds, but leaves its assembler files. }
  WriteTextFile(FRoot + '/' + FTool + '.toml', StringReplace(Manifest,
    'output = "build/demo"', 'output = "build/demo", flags = ["-a", "-Aas"]', []));
  Log := Invoke(['build', '--verbose']);
  Check('unit cache: not stored: unsupported file beside the units: ');
  {$ENDIF}
  WriteTextFile(FRoot + '/' + FTool + '.toml', StringReplace(Manifest,
    'output = "build/demo"', 'output = "build/demo", flags = ["-Fuopts/*/../../src"]', []));
  Log := Invoke(['build', '--verbose']);
  Check('could not verify all compiler inputs: option "-Fuopts/*/../../src"');
end;

procedure TLWPTPrivateUnits.TestLinkedFiles;
const
  EchoResource = 'function Echo: Integer; implementation uses Classes; {$R page.res}'#10
    + 'function Echo: Integer; var Page: TResourceStream; begin'#10
    + 'Page := TResourceStream.CreateFromID(HInstance, 1, PChar(10));'#10
    + 'Result := Page.ReadByte; Page.Free end;'#10;
var
  Log: string;

  { WriteTextFile changes line ends on Windows. }
  procedure WriteBytes(const APath, AContent: string);
  var
    Stream: TFileStream;
  begin
    ForceDirectories(ExtractFileDir(APath));
    Stream := TFileStream.Create(APath, fmCreate);
    try
      Stream.WriteBuffer(AContent[1], Length(AContent));
    finally
      Stream.Free;
    end;
  end;

  { A binary resource file with one RCDATA entry. }
  procedure StoreResource(const APath: string; const AValue: Byte; const AId: Byte = 1);
  begin
    WriteBytes(APath, #0#0#0#0#$20#0#0#0#$FF#$FF#0#0#$FF#$FF#0#0 + StringOfChar(#0, 16)
      + #1#0#0#0#$20#0#0#0#$FF#$FF#10#0#$FF#$FF + Chr(AId) + #0 + StringOfChar(#0, 16) + Chr(AValue) + #0#0#0);
  end;

  procedure StoreObject(const AValue: Integer);
  var
    Output, Work: string;
  begin
    Work := ExtractFileDir(FRoot) + '/object';
    WriteTextFile(Work + '/stored.pas', 'unit stored; interface function Stored: LongInt;'
      + ' public name ''fixture_stored''; implementation function Stored: LongInt;'
      + ' begin Stored := ' + IntToStr(AValue) + ' end; end.'#10);
    if RunChildCommand(Work, TestCompilerExecutable, ['stored.pas'], Output) <> 0 then Fail(Output);
    WriteBytes(FRoot + '/src/stored.o', ReadBinaryFile(Work + '/stored.o'));
  end;

  procedure Side(const ABody: string);
  begin
    WriteTextFile(FRoot + '/src/Side.pas', 'unit Side; {$mode delphi} interface'#10 + ABody + 'end.'#10);
  end;

  procedure Build(const AValue, AProvider, ASide: Integer);
  begin
    Log := Invoke(['build', '--verbose', '--run']);
    if Pos('total=' + IntToStr(AValue), Log) = 0 then
      Fail(Format('expected total=%d'#10'%s', [AValue, Log]));
    Compilations(Log, 'Provider.pas', AProvider);
    Compilations(Log, 'Side.pas', ASide);
    Compilations(Log, 'Bridge.pas', Ord(Pos('unit cache: restored', Log) = 0));
  end;

begin
  Side(EchoResource);
  StoreResource(FRoot + '/src/page.res', 10);
  Build(52, 1, 1);
  Provider(43);
  Build(53, 1, 0);
  StoreResource(FRoot + '/src/page.res', 20);
  Build(63, 0, 1);
  { A program that does not use the unit keeps its resource. }
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo; uses Bridge;'
    + ' begin WriteLn(''total='', Mirror) end.'#10);
  Provider(44);
  Build(44, 1, 0);
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo;' + ProgramBody);
  Build(64, 0, 0);
  { The program's own resource and strings are never stored. }
  StoreResource(FRoot + '/src/main.res', 5, 2);
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo; {$R main.res}' + ProgramBody);
  Provider(45);
  Build(65, 1, 0);
  Expect<Integer>(Pos('not stored', Log)).ToBe(0);
  { FPC copies each resource under its bare name. }
  WriteTextFile(FRoot + '/src/Bridge.pas', 'unit Bridge; {$mode delphi} interface'#10
    + 'function Mirror: Integer; implementation uses Provider; {$ifdef NEVER_DEFINED}{$R other/page.res}{$endif}'#10
    + 'function Mirror: Integer; begin Result := Get end; end.'#10);
  StoreResource(FRoot + '/src/other/page.res', 30);
  Log := Invoke(['build', '--verbose']);
  Expect<Boolean>(Pos('unit cache bypass: two resources have the name page.res', Log) > 0).ToBe(True);
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo;' + ProgramBody);
  WriteTextFile(FRoot + '/src/Bridge.pas', 'unit Bridge; {$mode delphi} interface'#10
    + 'function Mirror: Integer; implementation uses Provider;'#10
    + 'function Mirror: Integer; begin Result := Get end; end.'#10);
  Side('function Echo: Integer; implementation resourcestring Text = ''text'';'#10
    + 'function Echo: Integer; begin Result := Length(Text) end;'#10);
  Log := Invoke(['build', '--verbose']);
  Provider(46);
  Build(50, 1, 0);
  { FPC looks for an object relative to the unit's source. }
  StoreObject(10);
  Side('function Echo: LongInt; implementation {$L stored.o}'#10
    + 'function Stored: LongInt; external name ''fixture_stored'';'#10
    + 'function Echo: LongInt; begin Result := Stored end;'#10);
  Build(56, 0, 1);
  StoreObject(20);
  Build(66, 0, 1);
  Provider(47);
  Build(67, 1, 1);
  { FPC links a file with the bare name beside the source instead of the
    resource that the directive names. }
  SysUtils.DeleteFile(FRoot + '/src/page.res');
  Side(StringReplace(EchoResource, 'page.res', 'other/page.res', []));
  Build(77, 0, 1);
  Provider(48);
  Build(78, 1, 0);
  StoreResource(FRoot + '/src/page.res', 20);
  Build(68, 1, 1);
  { FPC writes no object file for constants alone, and then it does not copy
    the resource beside the unit either. }
  WriteTextFile(FRoot + '/src/Data.pas', 'unit Data; interface const Id = 1; implementation {$R page.res} end.'#10);
  WriteTextFile(FRoot + '/src/Data.Test.pas', 'program Consumer; {$mode delphi} uses Classes, Data, Bridge;'
    + ' var Page: TResourceStream; begin Page := TResourceStream.CreateFromID(HInstance, Id, PChar(10));'
    + ' WriteLn(''page='', Page.ReadByte + Mirror); Page.Free end.'#10);
  Log := Invoke(['test', '--verbose']);
  Expect<Boolean>(Pos('page=68', Log) > 0).ToBe(True);
  Provider(49);
  Log := Invoke(['test', '--verbose']);
  Expect<Boolean>(Pos('page=69', Log) > 0).ToBe(True);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Bridge.pas', 0);
  Compilations(Log, 'Data.pas', 1);
end;

procedure TLWPTPrivateUnits.TestIncludeEdits;
var
  Log: string;

  procedure Check(const AValue, AProvider, ABridge, ASide: Integer);
  begin
    if Pos('total=' + IntToStr(AValue), Log) = 0 then
      Fail(Format('expected total=%d'#10'%s', [AValue, Log]));
    Compilations(Log, 'Provider.pas', AProvider);
    Compilations(Log, 'Bridge.pas', ABridge);
    Compilations(Log, 'Side.pas', ASide);
  end;

  procedure Build(const AValue, AProvider, ABridge, ASide: Integer);
  begin
    Log := Invoke(['build', '--verbose', '--run']);
    Check(AValue, AProvider, ABridge, ASide);
  end;

  procedure StoreInclude(const AName, AText: string);
  begin
    WriteTextFile(FRoot + '/' + AName, AText + #10);
    { FPC compares only the times of the files that a unit lists. }
    SetFileModificationTime(FRoot + '/' + AName, 1650000000, 0);
  end;

begin
  WriteTextFile(FRoot + '/' + FTool + '.toml', StringReplace(Manifest,
    'src/main.pas', 'src/main.dpr', []) + '[compiler]'#10'default = "custom"'#10
    + '[compiler.profiles.custom]'#10'driver = "fpc"'#10'args = ["-Fiinc"]'#10);
  WriteTextFile(FRoot + '/src/main.dpr', 'program Demo;' + ProgramBody);
  StoreInclude('inc/Shared.inc', '{$mode delphi}');
  StoreInclude('inc/Outer.inc', '{$I Inner.inc}');
  StoreInclude('inc/Inner.inc', '10');
  WriteTextFile(FRoot + '/src/Provider.pas', 'unit Provider; {$I Shared.inc} interface '
    + 'function Get: Integer; implementation function Get: Integer; begin Result := '
    + '{$ifdef SHIFTED}142{$else}42{$endif} end; end.'#10);
  WriteTextFile(FRoot + '/src/Bridge.pas', 'unit Bridge; {$I Shared.inc} interface '
    + 'function Mirror: Integer; implementation uses Provider; '
    + 'function Mirror: Integer; begin Result := Get end; end.'#10);
  WriteTextFile(FRoot + '/src/Side.pas', 'unit Side; {$I Shared.inc} interface '
    + 'function Echo: Integer; implementation function Echo: Integer; '
    + 'begin Result := {$I Outer.inc} end; end.'#10);
  Build(52, 1, 1, 1);
  StoreInclude('inc/Inner.inc', '11');
  Build(53, 0, 0, 1);
  { Only this unit reads the file through another include. }
  StoreInclude('inc/Outer.inc', '1 + {$I Inner.inc}');
  Build(54, 0, 0, 1);
  { A new file can win the search without any change to the old one. }
  StoreInclude('src/Inner.inc', '99');
  Build(54, 0, 0, 0);
  StoreInclude('src/Outer.inc', '20');
  Build(62, 0, 0, 1);
  { The program is not a stored unit, whatever its extension. }
  WriteTextFile(FRoot + '/src/main.dpr', 'program Demo; { edited }' + ProgramBody);
  Build(62, 0, 0, 0);
  Expect<Boolean>(Pos('unit cache: restored 3', Log) > 0).ToBe(True);
  { A program without the unit must not hide the change from the next. }
  WriteTextFile(FRoot + '/src/main.dpr', 'program Demo; uses Bridge;'
    + ' begin WriteLn(''total='', Mirror) end.'#10);
  Build(42, 0, 0, 0);
  StoreInclude('src/Outer.inc', '30');
  WriteTextFile(FRoot + '/src/main.dpr', 'program Demo;' + ProgramBody);
  Build(72, 0, 0, 1);
  { Interfaces from an include reach the units that use them. }
  StoreInclude('inc/Shared.inc', '{$mode delphi}{$define SHIFTED}');
  Build(172, 1, 1, 1);
  { Test programs share the units and follow the same rule. }
  WriteTextFile(FRoot + '/src/One.Test.pas', 'program One;' + ProgramBody);
  WriteTextFile(FRoot + '/src/Two.Test.pas',
    'program Two; uses Side; begin WriteLn(''side='', Echo) end.'#10);
  Log := Invoke(['test', '--jobs=1', '--verbose']);
  Check(172, 1, 1, 1);
  StoreInclude('src/Outer.inc', '40');
  Log := Invoke(['test', '--jobs=1', '--verbose']);
  Check(182, 0, 0, 1);
  Expect<Boolean>(Pos('side=40', Log) > 0).ToBe(True);
  { FPC also reads a feedback file, which the trace does not list. }
  WriteTextFile(FRoot + '/other/probe.pas', 'program Probe; begin end.'#10);
  if RunChildCommand(FRoot + '/other', TestCompilerExecutable,
    ['-FWfeedback.wpo', '-OWdevirtcalls', 'probe.pas'], Log) <> 0 then Fail(Log);
  WriteTextFile(FRoot + '/' + FTool + '.toml', StringReplace(ReadBinaryFile(FRoot + '/' + FTool + '.toml'),
    '"-Fiinc"', '"-Fiinc", "-Fwother/feedback.wpo", "-Owdevirtcalls"', []));
  Build(182, 1, 1, 1);
  StoreInclude('src/Outer.inc', '41');
  Build(183, 1, 1, 1);
  {$IFDEF UNIX}
  { A file with two names makes the trace uncertain. }
  WriteTextFile(FRoot + '/other/Linked.inc', '50');
  if FpSymlink('../other/Linked.inc', PChar(FRoot + '/src/Alias.inc')) <> 0 then Fail('cannot link the include');
  StoreInclude('src/Outer.inc', '{$I Alias.inc}');
  Build(192, 1, 1, 1);
  WriteTextFile(FRoot + '/other/Linked.inc', '60');
  Build(202, 1, 1, 1);
  {$ENDIF}
end;

procedure TLWPTPrivateUnits.TestRootFiles;
var
  Command, Log, Side: string;

  procedure SetArguments(const AArguments: string);
  begin
    WriteTextFile(FRoot + '/' + FTool + '.toml', Manifest + '[compiler]'#10'default = "custom"'#10
      + '[compiler.profiles.custom]'#10'driver = "fpc"'#10'args = [' + AArguments + ']'#10);
  end;

  procedure Check(const AValue: Integer; const AHit: Boolean);
  begin
    if Command = 'build' then Log := Invoke(['build', '--verbose', '--run'])
    else Log := Invoke(['test', '--verbose']);
    if Pos('total=' + IntToStr(AValue), Log) = 0 then
      Fail(Format('%s: expected total=%d'#10'%s', [Command, AValue, Log]));
    if (Pos('cache hit:', Log) > 0) <> AHit then
      Fail(Format('%s: expected cache hit %s'#10'%s', [Command, BoolToStr(AHit, True), Log]));
  end;

begin
  WriteTextFile(FRoot + '/src/One.Test.pas', 'program One;' + ProgramBody);
  for Command in TStringArray.Create('build', 'test') do
  begin
    SetArguments('"-Fiinc"');
    Provider(42);
    SysUtils.DeleteFile(FRoot + '/src/Value.inc');
    WriteTextFile(FRoot + '/inc/Value.inc', '10'#10);
    Check(52, False);
    WriteTextFile(FRoot + '/README.md', 'first');
    WriteTextFile(FRoot + '/unrelated.pas', 'unit unrelated; interface implementation end.');
    Check(52, True);
    WriteTextFile(FRoot + '/README.md', 'second');
    WriteTextFile(FRoot + '/unrelated.pas', 'unit unrelated; interface implementation begin end.');
    Check(52, True);
    { None of them discards the units either. }
    SysUtils.DeleteFile(FRoot + '/README.md');
    SysUtils.DeleteFile(FRoot + '/unrelated.pas');
    WriteTextFile(FRoot + '/notes.txt', Command);
    WriteTextFile(FRoot + '/another.pas', 'unit another; interface implementation end.');
    Provider(43);
    Check(53, False);
    Compilations(Log, 'Provider.pas', 1);
    Compilations(Log, 'Side.pas', 0);
    { FPC tries the root before the include directories. }
    WriteTextFile(FRoot + '/Value.inc', '20'#10);
    Check(63, False);
    Compilations(Log, 'Side.pas', 1);
    Compilations(Log, 'Provider.pas', 0);
    WriteTextFile(FRoot + '/Value.inc', '30'#10);
    Check(73, False);
    Expect<Boolean>(SysUtils.DeleteFile(FRoot + '/Value.inc')).ToBe(True);
    Check(53, True);
    { The root also precedes the unit directories. }
    WriteTextFile(FRoot + '/Provider.pas', 'unit Provider; {$mode delphi} interface function Get: '
      + 'Integer; implementation function Get: Integer; begin Result := 143 end; end.'#10);
    Check(153, False);
    WriteTextFile(FRoot + '/Provider.pas', 'unit Provider; {$mode delphi} interface function Get: '
      + 'Integer; implementation function Get: Integer; begin Result := 243 end; end.'#10);
    Check(253, False);
    Expect<Boolean>(SysUtils.DeleteFile(FRoot + '/Provider.pas')).ToBe(True);
    Check(53, True);
    { FPC looks here first for the units that its own units import. Compiled
      from another source, this one no longer fits them. }
    Side := ReadBinaryFile(FRoot + '/src/Side.pas');
    WriteTextFile(FRoot + '/src/Side.pas', 'unit Side; {$mode delphi} interface uses Classes; '
      + 'function Echo: Integer; implementation function Echo: Integer; '
      + 'begin Result := {$i Value.inc} + Ord(TList = nil) end; end.'#10);
    Check(53, False);
    Check(53, True);
    WriteTextFile(FRoot + '/Types.pas', 'unit Types; interface implementation end.');
    Log := Invoke([Command, '--verbose'], '', 1);
    Expect<Integer>(Pos('cache hit:', Log)).ToBe(0);
    Expect<Boolean>(SysUtils.DeleteFile(FRoot + '/Types.pas')).ToBe(True);
    Check(53, True);
    WriteTextFile(FRoot + '/src/Side.pas', Side);
    { The text of an option can name a root file. }
    WriteTextFile(FRoot + '/named.msg', 'first');
    SetArguments('"-Fiinc", "-dNOTE:=''named.msg''"');
    Check(53, False);
    Check(53, True);
    WriteTextFile(FRoot + '/named.msg', 'second');
    Check(53, False);
    { With the root as a unit directory the same rule holds. }
    WriteTextFile(FRoot + '/' + FTool + '.toml', StringReplace(StringReplace(
      ReadBinaryFile(FRoot + '/' + FTool + '.toml'), '["src"]', '["src", "."]', []),
      ', "-dNOTE:=''named.msg''"', '', []));
    Invoke(['install']);
    Check(53, False);
    WriteTextFile(FRoot + '/notes.txt', 'edited');
    Check(53, True);
    WriteTextFile(FRoot + '/' + FTool + '.toml', Manifest);
    Invoke(['install']);
  end;
  { FPC adds the ending of a character map by itself. }
  Command := 'build';
  SetArguments('"-Fiinc", "-Fm850"');
  WriteTextFile(FRoot + '/850.txt', '0x41'#9'0x0041'#10);
  Log := Invoke(['build', '--verbose']);
  WriteTextFile(FRoot + '/850.txt', '0x41'#9'0x0042'#10);
  Log := Invoke(['build', '--verbose']);
  Expect<Integer>(Pos('cache hit:', Log)).ToBe(0);
  { It runs the tools in a directory that -FD names. }
  SetArguments('"-Fiinc", "-FD."');
  Log := Invoke(['build', '--verbose']);
  WriteTextFile(FRoot + '/tool.txt', 'added');
  Log := Invoke(['build', '--verbose']);
  Expect<Integer>(Pos('cache hit:', Log)).ToBe(0);
end;

{$IFDEF UNIX}
procedure TLWPTPrivateUnits.TestLinkedLibrary;
const
  { FPC removes the version for ELF targets only. }
  VersionedLibrary = {$IFDEF DARWIN}'{$LINKLIB stored}'{$ELSE}'{$LINKLIB stored.so.1}'{$ENDIF};
  { On macOS the installed configuration can name an SDK as the sysroot. }
  Sysroot = {$IFDEF DARWIN}''{$ELSE}'='{$ENDIF};
var
  Flags, Log, Unreadable: string;

  { Make a real archive out of a compiled function. }
  procedure StoreLibrary(const ADirectory: string; const AValue: Integer);
  var
    Output, Work: string;
  begin
    Work := ExtractFileDir(FRoot) + '/library';
    WriteTextFile(Work + '/stored.pas', 'unit stored; interface function Stored: LongInt;'
      + ' public name ''fixture_stored''; implementation function Stored: LongInt;'
      + ' begin Stored := ' + IntToStr(AValue) + ' end; end.'#10);
    if RunChildCommand(Work, 'fpc', ['stored.pas'], Output) <> 0 then Fail(Output);
    ForceDirectories(ADirectory);
    SysUtils.DeleteFile(ADirectory + '/libstored.a');
    if RunChildCommand(Work, 'ar', ['rcs', ADirectory + '/libstored.a', 'stored.o'], Output) <> 0 then Fail(Output);
  end;

  procedure Build(const AValue, AProvider, AOthers: Integer);
  begin
    Log := Invoke(['build', '--verbose', '--run']);
    if Pos('total=' + IntToStr(AValue), Log) = 0 then
      Fail(Format('expected total=%d'#10'%s', [AValue, Log]));
    Compilations(Log, 'Provider.pas', AProvider);
    Compilations(Log, 'Side.pas', AOthers);
  end;

begin
  Flags := StringReplace(Manifest, 'output = "build/demo"',
    'output = "build/demo", flags = ["-Fllibs"]', []);
  WriteTextFile(FRoot + '/' + FTool + '.toml', Flags);
  WriteTextFile(FRoot + '/src/Side.pas', 'unit Side; {$mode delphi} interface'#10
    + '{$LINKLIB c}{$ifdef NEVER_DEFINED}{$LINKLIB absent}{$endif}' + VersionedLibrary + #10
    + 'function Echo: LongInt; external name ''fixture_stored'';'#10
    + 'implementation end.'#10);
  StoreLibrary(FRoot + '/libs', 10);
  Build(52, 1, 1);
  Log := Invoke(['build', '--verbose']);
  Expect<Boolean>(Pos('cache hit:', Log) > 0).ToBe(True);
  Provider(43);
  Build(53, 1, 0);
  StoreLibrary(FRoot + '/libs', 20);
  Build(63, 0, 0);
  { FPC looks in the working directory first. }
  StoreLibrary(FRoot, 30);
  Build(73, 0, 0);
  SysUtils.DeleteFile(FRoot + '/libstored.a');
  Build(63, 0, 0);
  { So can a directory that only the default configuration names. The
    linker reads its leading "=" as the empty sysroot. }
  WriteTextFile(FRoot + '/' + FTool + '.toml', Manifest);
  WriteTextFile(FRoot + '/fpc.cfg', InstalledCompilerConfig + #10'-Fl' + Sysroot
    + ExtractFileDir(FRoot) + '/configured'#10);
  StoreLibrary(ExtractFileDir(FRoot) + '/configured', 35);
  Build(78, 1, 1);
  Log := Invoke(['build', '--verbose']);
  Expect<Boolean>(Pos('cache hit:', Log) > 0).ToBe(True);
  StoreLibrary(ExtractFileDir(FRoot) + '/configured', 36);
  Build(79, 0, 0);
  { An unreadable library might be the one the linker takes. }
  Unreadable := ExtractFileDir(FRoot) + '/configured/libstored.tbd';
  WriteTextFile(Unreadable, 'unreadable');
  if FpChmod(Unreadable, 0) <> 0 then RaiseLastOSError;
  try
    if FpAccess(Unreadable, R_OK) <> 0 then
    begin
      { Apple's linker takes this file and fails. }
      Log := Invoke(['build', '--verbose'], '', {$IFDEF DARWIN}1{$ELSE}0{$ENDIF});
      Expect<Boolean>(Pos('unverified linker input', Log) > 0).ToBe(True);
    end;
  finally
    SysUtils.DeleteFile(Unreadable);
  end;
  SysUtils.DeleteFile(FRoot + '/fpc.cfg');
  { An option that only the linker understands can add a directory. }
  StoreLibrary(FRoot + '/hidden', 40);
  WriteTextFile(FRoot + '/' + FTool + '.toml', StringReplace(Flags, '"-Fllibs"',
    '"-Fllibs", "-k-Lhidden"', []));
  Log := Invoke(['build', '--verbose']);
  Expect<Boolean>(Pos('unverified linker option -k-Lhidden', Log) > 0).ToBe(True);
  {$IFNDEF DARWIN}
  { A sysroot moves every directory of the system. }
  WriteTextFile(FRoot + '/' + FTool + '.toml', StringReplace(Flags, '"-Fllibs"',
    '"-Fllibs", "-XR/"', []));
  Log := Invoke(['build', '--verbose']);
  Expect<Boolean>(Pos('unverified linker option -XR/', Log) > 0).ToBe(True);
  {$ENDIF}
end;
{$ENDIF}

procedure TLWPTPrivateUnits.TestShared;
var
  I: Integer;
  Log, Name: string;
begin
  for I := 1 to 4 do
  begin
    Name := 'Consumer' + IntToStr(I);
    WriteTextFile(FRoot + '/src/' + Name + '.Test.pas', 'program ' + Name + ';' + ProgramBody);
  end;
  Log := Invoke(['test', '--jobs=4', '--verbose']);
  Compilations(Log, 'Provider.pas', 1);
  Provider(43);
  Log := Invoke(['test', '--jobs=4', '--verbose']);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Bridge.pas', 0);
  Compilations(Log, 'Side.pas', 0);
  Expect<Integer>(Length(Log) - Length(StringReplace(Log, 'total=53', '', [rfReplaceAll])))
    .ToBe(4 * Length('total=53'));
  Expect<Integer>(Pos('total=52', Log)).ToBe(0);
  Log := Invoke(['test', '--jobs=4', '--verbose', '--no-cache']);
  Compilations(Log, 'Provider.pas', 4);
  Provider(44);
  Log := Invoke(['test', '--jobs=1', '--verbose'], 'warm');
  Expect<Boolean>(Pos('retrying from empty units', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('total=54', Log) > 0).ToBe(True);
  Expect<Integer>(Pos('total=53', Log)).ToBe(0);
end;

procedure TLWPTPrivateUnits.TestIndependentConsumers;
var
  Name, Log: string;
  I: Integer;
begin
  for I := 1 to 4 do
  begin
    Name := 'Side' + IntToStr(I);
    WriteTextFile(FRoot + '/src/' + Name + '.pas', 'unit ' + Name + '; interface '
      + 'const Extra = ' + IntToStr(I) + '; implementation end.'#10);
    WriteTextFile(FRoot + '/src/' + Name + '.Test.pas',
      'program Consumer; uses Provider, ' + Name + '; begin WriteLn('''
      + Name + '='', Get + Extra) end.'#10);
  end;
  Log := Invoke(['test', '--jobs=4', '--verbose']);
  Compilations(Log, 'Provider.pas', 1);
  for I := 1 to 4 do
  begin
    Compilations(Log, 'Side' + IntToStr(I) + '.pas', 1);
    Expect<Boolean>(Pos('Side' + IntToStr(I) + '=' + IntToStr(42 + I), Log) > 0).ToBe(True);
  end;
  Provider(50);
  Log := Invoke(['test', '--jobs=4', '--verbose']);
  Compilations(Log, 'Provider.pas', 1);
  for I := 1 to 4 do
    Expect<Boolean>(Pos('Side' + IntToStr(I) + '=' + IntToStr(50 + I), Log) > 0).ToBe(True);
end;

procedure TLWPTPrivateUnits.TestPrivateAddition;
var
  Log: string;
begin
  { Run in order. The scheduler cannot assume the macro selects Side.
    The second compiler can use Provider but must keep Side private.
    The third compiler therefore still needs to compile Side. }
  WriteTextFile(FRoot + '/src/A.Test.pas',
    'program First; uses Provider; begin WriteLn(Get) end.'#10);
  WriteTextFile(FRoot + '/src/B.Test.pas',
    'program Hidden; {$macro on}{$define INDIRECT:=Side} uses Provider, INDIRECT;'
    + ' begin WriteLn(''private='', Get + Echo) end.'#10);
  WriteTextFile(FRoot + '/src/C.Test.pas',
    'program Later; uses Provider, Side; begin WriteLn(''later='', Get + Echo) end.'#10);
  Log := Invoke(['test', '--jobs=1', '--verbose']);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Side.pas', 2);
  Expect<Boolean>(Pos('private=52', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('later=52', Log) > 0).ToBe(True);
end;

procedure TLWPTPrivateUnits.TestRefusedPublication;
const
  Refused = 'unit cache: store skipped';
var
  Name: string;
  Child: TLwptResult;
begin
  for Name in TStringArray.Create('A', 'B', 'C') do
    WriteTextFile(FRoot + '/src/' + Name + '.Test.pas', 'program Consumer;' + ProgramBody);
  Child := RunLwpt(['test', '--jobs=3', '--verbose'], FRoot,
    [UpperCase(FTool) + '_CACHE_DIR=' + FCache, UpperCase(FTool) + '_CACHE_MAX_BYTES=0']);
  if Child.ExitCode <> 0 then Fail(Child.Stdout + Child.Stderr);
  { Only the first producer tries to publish. Every worker must still
    compile the missing unit and run its program. }
  Compilations(Child.Stdout, 'Provider.pas', 3);
  Expect<Integer>(Length(Child.Stdout)
    - Length(StringReplace(Child.Stdout, Refused, '', [rfReplaceAll]))).ToBe(Length(Refused));
  Expect<Integer>(Length(Child.Stdout)
    - Length(StringReplace(Child.Stdout, 'total=52', '', [rfReplaceAll]))).ToBe(3 * Length('total=52'));
end;

procedure TLWPTPrivateUnits.TestDifferentConsumers;
var
  Name, Log: string;
begin
  WriteTextFile(FRoot + '/' + FTool + '.toml', Manifest
    + '[test]'#10'flags = ["-Fiincs"]'#10);
  WriteTextFile(FRoot + '/incs/more.inc', 'Bridge, Side'#10);
  WriteTextFile(FRoot + '/src/A.Test.pas',
    'program Early; uses Provider; begin WriteLn(''direct='', Get) end.'#10);
  for Name in TStringArray.Create('B', 'C') do
    WriteTextFile(FRoot + '/src/' + Name + '.Test.pas',
      'program Later; uses Provider, {$i more.inc}; begin WriteLn(''later='', Mirror + Echo) end.'#10);
  Invoke(['test', '--jobs=1']);
  Provider(43, 'Int64');
  Log := Invoke(['test', '--jobs=1', '--verbose']);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Bridge.pas', 1);
  Expect<Boolean>(Pos('later=53', Log) > 0).ToBe(True);
  WriteTextFile(FRoot + '/src/NewShared.pas', 'unit NewShared; interface '
    + 'const Suffix = ''!''; implementation end.'#10);
  WriteTextFile(FRoot + '/incs/more.inc', 'Bridge, Side, NewShared'#10);
  Log := Invoke(['test', '--jobs=3', '--verbose']);
  Compilations(Log, 'NewShared.pas', 1);
end;

procedure TLWPTPrivateUnits.TestSearchInputs;
const
  Flags = 'flags = ["-Fosrc/10", "-Fosrc/11", "-Fi$CHOICE$"]';
var
  Name: string;
  Child: TLwptResult;
begin
  WriteTextFile(FRoot + '/' + FTool + '.toml',
    StringReplace(Manifest, ' }', ', ' + Flags + ' }', []) + '[test]'#10 + Flags + #10);
  WriteTextFile(FRoot + '/src/One.Test.pas', 'program One;' + ProgramBody);
  Expect<Boolean>(DeleteFile(FRoot + '/src/Value.inc')).ToBe(True);
  WriteTextFile(FRoot + '/src/10/Value.inc', '10'#10);
  WriteTextFile(FRoot + '/src/11/Value.inc', '11'#10);
  for Name in TStringArray.Create('10', '11') do
  begin
    Child := RunLwpt(['build', '--verbose', '--run'], FRoot,
      [UpperCase(FTool) + '_CACHE_DIR=' + FCache, 'CHOICE=src/' + Name]);
    if Child.ExitCode <> 0 then Fail(Child.Stdout + Child.Stderr);
    CheckCold(Child.Stdout);
    Expect<Boolean>(Pos('total=' + IntToStr(42 + StrToInt(Name)), Child.Stdout) > 0).ToBe(True);
    Child := RunLwpt(['test', '--verbose'], FRoot,
      [UpperCase(FTool) + '_CACHE_DIR=' + FCache, 'CHOICE=src/' + Name]);
    if Child.ExitCode <> 0 then Fail(Child.Stdout + Child.Stderr);
    CheckCold(Child.Stdout);
    Expect<Boolean>(Pos('total=' + IntToStr(42 + StrToInt(Name)), Child.Stdout) > 0).ToBe(True);
  end;
end;

procedure TLWPTPrivateUnits.TestResponseFile;
var
  Log: string;
begin
  WriteTextFile(FRoot + '/' + FTool + '.toml', Manifest
    + '[compiler]'#10'default = "custom"'#10'[compiler.profiles.custom]'#10
    + 'driver = "fpc"'#10'args = ["@flags.cfg"]'#10);
  WriteTextFile(FRoot + '/flags.cfg', '# a comment about -B'#10
    + '#IFNDEF FPC'#10'-B'#10'#ENDIF'#10'-Fusrc-v2'#10);
  ForceDirectories(FRoot + '/src-v2');
  Invoke(['build']);
  Provider(47);
  Log := Invoke(['build', '--verbose', '--run']);
  Compilations(Log, 'Side.pas', 0);
  Expect<Boolean>(Pos('total=57', Log) > 0).ToBe(True);
  for Log in TStringArray.Create('-B', '-B+', '-Ur') do
  begin
    WriteTextFile(FRoot + '/flags.cfg', Log + #10);
    Provider(47);
    CheckCold(Invoke(['build', '--verbose']));
    Provider(48);
    CheckCold(Invoke(['build', '--verbose']));
  end;
end;

{ A compiler command under the FPC name. Answer capability probes with
  independently changeable metadata and forward real compilation. }
procedure RunCompiler;
var
  I: Integer;
  Args: TStringArray;
  Exe, Mode, Build, Chunk, Captured: string;
  Code: Integer;
  Trace: Boolean;
begin
  Mode := Trim(ReadBinaryFile('../mode'));
  Build := Trim(ReadBinaryFile('../identity'));
  Trace := False;
  for I := 1 to ParamCount do
  begin
    if ParamStr(I) = '-iV' then
    begin
      WriteLn({$I %FPCVERSION%}, ' ', LowerCase({$I %FPCTARGETOS%}), ' ',
        LowerCase({$I %FPCTARGETCPU%}), ' ', {$I %FPCVERSION%}, '-', Build, ' 2026/01/01');
      Halt(0);
    end;
    if ParamStr(I) = '-vt' then Trace := True;
  end;
  if (Mode = 'large') and Trace then
  begin
    Chunk := StringOfChar('x', 65536);
    for I := 1 to 257 do Write(Chunk);
    Halt(1);
  end;
  if Mode = 'internal' then
  begin
    WriteTextFile('../mode', 'normal');
    WriteLn('Using Demo.pas(3,1) Fatal: Internal error 200611031');
    Halt(1);
  end;
  if Mode = 'change' then
  begin
    WriteTextFile('../identity', 'next');
    WriteLn('Fatal: Internal error 200611031');
    Halt(1);
  end;
  SetLength(Args, ParamCount + 1);
  Args[0] := '-d' + Trim(ReadBinaryFile('tools/feature.pas'));
  if (Mode = 'operand') and SameText(ExtractFileName(ParamStr(ParamCount)), 'A.Test.pas') then
    Args[0] := '-dSWITCHED';
  if Mode = 'flat' then Args[0] := '-Mdelphi';
  for I := 1 to ParamCount do Args[I] := ParamStr(I);
  Exe := TestCompilerExecutable;
  if ExtractFileDir(Exe) = '' then Exe := ExeSearch(Exe, GetEnvironmentVariable('PATH'));
  if Mode = 'omit' then Halt(0);
  Code := RunChildCommand('', Exe, Args, Captured);
  Write(Captured);
  if (Code = 0) and (Mode = 'config') then
  begin
    WriteTextFile('../selector.cfg', '-dSWITCHED'#10);
    WriteTextFile('../mode', 'normal');
  end;
  if (Code = 0) and (Mode = 'zero') then
    WriteLn('Using Demo.pas(3,1) Error: rejected after linking');
  if (Code = 0) and (Mode = 'discard') then
  begin
    WriteTextFile('../mode', 'omit');
    WriteLn('Fatal: Internal error 200611031');
    Halt(1);
  end;
  Halt(Code);
end;

procedure TLWPTPrivateUnits.UseWrapper;
var
  Exe: string;
  Source, Target: TFileStream;
begin
  WriteTextFile(FRoot + '/../mode', 'normal');
  WriteTextFile(FRoot + '/../identity', 'current');
  WriteTextFile(FRoot + '/tools/feature.pas', 'PLAIN');
  { The session and project can be on different volumes. }
  Exe := ExpectedExe(FRoot + '/tools/fpc');
  Source := TFileStream.Create(ParamStr(0), fmOpenRead or fmShareDenyNone);
  try
    Target := TFileStream.Create(Exe, fmCreate);
    try
      Target.CopyFrom(Source, 0);
    finally
      Target.Free;
    end;
  finally
    Source.Free;
  end;
  {$IFDEF UNIX}
  if FpChmod(Exe, &755) <> 0 then RaiseLastOSError;
  {$ENDIF}
  WriteTextFile(FRoot + '/' + FTool + '.toml', Manifest
    + '[compiler]'#10'default = "fixture"'#10'[compiler.profiles.fixture]'#10
    + 'driver = "fpc"'#10'command = "' + ExpectedExe('tools/fpc') + '"'#10
    + 'inputs = ["tools/feature.pas"]'#10);
end;

procedure TLWPTPrivateUnits.TestDeclaredInputs;
var
  Log: string;
begin
  UseWrapper;
  WriteTextFile(FRoot + '/src/Value.inc', '{$IFDEF SWITCHED}17{$ELSE}10{$ENDIF}'#10);
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('total=52', Log) > 0).ToBe(True);
  Provider(43);
  Log := Invoke(['build', '--verbose', '--run']);
  Compilations(Log, 'Side.pas', 0);
  { A wrapper can read any file in its working directory. }
  WriteTextFile(FRoot + '/README.md', 'first');
  Log := Invoke(['build', '--verbose']);
  Expect<Integer>(Pos('cache hit:', Log)).ToBe(0);
  Log := Invoke(['build', '--verbose']);
  Expect<Boolean>(Pos('cache hit:', Log) > 0).ToBe(True);
  WriteTextFile(FRoot + '/tools/feature.pas', 'SWITCHED');
  Log := Invoke(['build', '--verbose', '--run']);
  CheckCold(Log);
  Expect<Boolean>(Pos('total=60', Log) > 0).ToBe(True);
end;

procedure TLWPTPrivateUnits.TestTraceLimit;
var
  Log: string;
begin
  UseWrapper;
  WriteTextFile(FRoot + '/src/One.Test.pas', 'program One;' + ProgramBody);
  WriteTextFile(FRoot + '/../mode', 'large');
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('retrying without tracing', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('total=52', Log) > 0).ToBe(True);
  Log := Invoke(['test', '--verbose']);
  Expect<Boolean>(Pos('retrying without tracing', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('total=52', Log) > 0).ToBe(True);
end;

procedure TLWPTPrivateUnits.TestConfigurationRace;
var
  Child: TLwptResult;
  Command, Selector, Log, Output, Previous: string;

  procedure CheckWithoutReuse(const AArguments: array of string);
  var
    Run: TLwptResult;
    Text: string;
  begin
    WriteTextFile(Selector, '-uSWITCHED'#10);
    WriteTextFile(FRoot + '/../mode', 'config');
    Run := RunLwpt(AArguments, FRoot, [UpperCase(FTool) + '_CACHE_DIR=' + FCache]);
    Text := Run.Stdout + Run.Stderr;
    if Pos('selector.cfg', Text) = 0 then Fail(Text);
    Expect<Integer>(Run.ExitCode).ToBe(1);
    Expect<Boolean>(Pos('VOID', Text) > 0).ToBe(True);
  end;

begin
  UseWrapper;
  Selector := FRoot + '/../selector.cfg';
  WriteTextFile(Selector, '-uSWITCHED'#10);
  WriteTextFile(FRoot + '/fpc.cfg', InstalledCompilerConfig + #10'#INCLUDE ../selector.cfg'#10);
  WriteTextFile(FRoot + '/src/Value.inc', '{$IFDEF SWITCHED}17{$ELSE}10{$ENDIF}'#10);
  WriteTextFile(FRoot + '/src/One.Test.pas', 'program One;' + ProgramBody);
  Expect<Boolean>(Pos('total=52', Invoke(['build', '--run'])) > 0).ToBe(True);
  Output := ExpectedExe(FRoot + '/build/demo');
  for Command in TStringArray.Create('build', 'test') do
  begin
    Previous := ReadBinaryFile(Output);
    { The wrapper replaces a nested default option file after a real
      compile, before it hands the binary back to the caller. }
    WriteTextFile(Selector, '-dPENDING_' + UpperCase(Command) + #10);
    WriteTextFile(FRoot + '/../mode', 'config');
    Child := RunLwpt([Command, '--verbose'], FRoot, [UpperCase(FTool) + '_CACHE_DIR=' + FCache]);
    Log := Child.Stdout + Child.Stderr;
    if (Child.ExitCode = 0) or (Pos('inputs changed', Log) = 0) then Fail(Log);
    if Command = 'test' then Expect<Boolean>(Pos('VOID', Log) > 0).ToBe(True);
    Expect<Boolean>(ReadBinaryFile(Output) = Previous).ToBe(True);
    if Command = 'build' then Log := Invoke(['build', '--run', '--verbose'])
    else Log := Invoke(['test', '--verbose']);
    Expect<Integer>(Pos('cache hit:', Log)).ToBe(0);
    Expect<Boolean>(Pos('total=59', Log) > 0).ToBe(True);
  end;
  CheckWithoutReuse(['test', '--no-cache']);
  WriteTextFile(FRoot + '/src/One.Test.pas',
    'program One; const Stamp = {$I %TIME%}; begin WriteLn(Stamp) end.'#10);
  CheckWithoutReuse(['test', '--verbose']);
end;

procedure TLWPTPrivateUnits.TestConfigurationBetweenPrograms;
var
  Child: TLwptResult;
  Directory, Log, Name: string;
begin
  Directory := ExtractFileDir(FRoot);
  WriteTextFile(Directory + '/fpc.cfg', InstalledCompilerConfig + #10'#INCLUDE ../selector.cfg'#10);
  WriteTextFile(Directory + '/selector.cfg', '-uSWITCHED'#10);
  { Either program can run first. Its edit must void the next job before
    it stores or executes a binary compiled under different settings. }
  for Name in TStringArray.Create('First', 'Second') do
    WriteTextFile(FRoot + '/src/' + Name + '.Test.pas',
      'program ' + Name + '; var OutputFile: Text; begin '
      + '{$ifdef SWITCHED}Halt(7){$else}Assign(OutputFile, ''../selector.cfg''); '
      + 'Rewrite(OutputFile); WriteLn(OutputFile, ''-dSWITCHED''); Close(OutputFile){$endif} end.'#10);
  Child := RunLwpt(['test', '--jobs=1', '--verbose'], FRoot,
    [UpperCase(FTool) + '_CACHE_DIR=' + FCache, 'PPC_CONFIG_PATH=' + Directory, 'HOME=' + Directory]);
  Log := Child.Stdout + Child.Stderr;
  if Pos('selector.cfg', Log) = 0 then Fail(Log);
  Expect<Integer>(Child.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('VOID', Log) > 0).ToBe(True);
  Expect<Integer>(Pos('exit 7', Log)).ToBe(0);
  Expect<Integer>(PosEx('cache stored:', Log, Pos('cache stored:', Log) + 1)).ToBe(0);
end;

procedure TLWPTPrivateUnits.TestRetryIdentity;
var
  Child: TLwptResult;
  Log: string;
begin
  UseWrapper;
  WriteTextFile(FRoot + '/src/One.Test.pas', 'program One;' + ProgramBody);
  Invoke(['test']);
  Provider(43);
  WriteTextFile(FRoot + '/../mode', 'change');
  Child := RunLwpt(['test', '--verbose'], FRoot, [UpperCase(FTool) + '_CACHE_DIR=' + FCache]);
  if (Child.ExitCode = 0) or (Pos('changed while it compiled', Child.Stdout + Child.Stderr) = 0) then
    Fail(Child.Stdout + Child.Stderr);
  WriteTextFile(FRoot + '/../mode', 'normal');
  WriteTextFile(FRoot + '/../identity', 'current');
  Log := Invoke(['test', '--verbose']);
  Expect<Integer>(Pos('cache hit:', Log)).ToBe(0);
  Expect<Boolean>(Pos('total=53', Log) > 0).ToBe(True);
end;

procedure TLWPTPrivateUnits.TestRetryArtifact;
var
  Child: TLwptResult;
  Log: string;
begin
  UseWrapper;
  WriteTextFile(FRoot + '/src/One.Test.pas', 'program One;' + ProgramBody);
  Invoke(['build']);
  Invoke(['test']);
  Provider(43);
  WriteTextFile(FRoot + '/../mode', 'discard');
  Child := RunLwpt(['build', '--run', '--verbose'], FRoot, [UpperCase(FTool) + '_CACHE_DIR=' + FCache]);
  if (Child.ExitCode = 0) or (Trim(ReadBinaryFile(FRoot + '/../mode')) <> 'omit') then
    Fail(Child.Stdout + Child.Stderr);
  Expect<Integer>(Pos('total=53', Child.Stdout)).ToBe(0);
  WriteTextFile(FRoot + '/../mode', 'discard');
  Child := RunLwpt(['test', '--verbose'], FRoot, [UpperCase(FTool) + '_CACHE_DIR=' + FCache]);
  if (Child.ExitCode = 0) or (Trim(ReadBinaryFile(FRoot + '/../mode')) <> 'omit') then
    Fail(Child.Stdout + Child.Stderr);
  Expect<Integer>(Pos('total=53', Child.Stdout)).ToBe(0);
  WriteTextFile(FRoot + '/../mode', 'normal');
  Log := Invoke(['test', '--verbose']);
  Expect<Boolean>(Pos('total=53', Log) > 0).ToBe(True);
  Compilations(Log, 'Provider.pas', 1);
end;

procedure TLWPTPrivateUnits.TestExternalInclude;
var
  Log: string;
begin
  WriteTextFile(FRoot + '/src/Side.pas',
    StringReplace(ReadBinaryFile(FRoot + '/src/Side.pas'), 'Value.inc', '../../outside.inc', []));
  WriteTextFile(FRoot + '/src/One.Test.pas', 'program One;' + ProgramBody);
  WriteTextFile(FRoot + '/../outside.inc', '12'#10);
  Log := Invoke(['build', '--run', '--verbose']);
  Expect<Boolean>(Pos(': explicit path', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('total=54', Log) > 0).ToBe(True);
  Log := Invoke(['test', '--verbose']);
  Expect<Boolean>(Pos('total=54', Log) > 0).ToBe(True);
  WriteTextFile(FRoot + '/../outside.inc', '13'#10);
  Log := Invoke(['build', '--run', '--verbose']);
  CheckCold(Log);
  Expect<Boolean>(Pos('total=55', Log) > 0).ToBe(True);
  Log := Invoke(['test', '--verbose']);
  CheckCold(Log);
  Expect<Boolean>(Pos('total=55', Log) > 0).ToBe(True);
end;

procedure TLWPTPrivateUnits.TestNamespace;
var
  Name, Log: string;
  Env: TStringArray;
begin
  WriteTextFile(FRoot + '/' + FTool + '.toml', Manifest
    + '[test]'#10'flags = ["-FNExample"]'#10);
  WriteTextFile(FRoot + '/src/Example.Extra.pas',
    'unit Example.Extra; interface const Suffix = ''fresh''; implementation end.'#10);
  WriteTextFile(FRoot + '/src/A.Test.pas',
    'program Early; uses Provider; begin WriteLn(Get) end.'#10);
  for Name in TStringArray.Create('B', 'C') do
    WriteTextFile(FRoot + '/src/' + Name + '.Test.pas',
      'program Later; uses Provider, Extra; begin WriteLn(Get, Suffix) end.'#10);
  Log := Invoke(['test', '--jobs=1', '--verbose']);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Example.Extra.pas', 1);
  Expect<Boolean>(Pos('42fresh', Log) > 0).ToBe(True);
  { A scope or an automatic import can hide the name of a unit which
    embeds an environment value. The repeat should still be a hit. }
  Env := TStringArray.Create(UpperCase(FTool) + '_CACHE_DIR=' + FCache,
    'FIXTURE_NUMBER=42');
  WriteTextFile(FRoot + '/' + FTool + '.toml', Manifest);
  WriteTextFile(FRoot + '/' + FTool + '.cfg', '-Fusrc'#10'-FNExample'#10);
  WriteTextFile(FRoot + '/src/Example.Extra.pas', 'unit Example.Extra; interface '
    + 'const Value = {$I %FIXTURE_NUMBER%}; implementation end.'#10);
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo; uses SysUtils, Extra; '
    + 'begin WriteLn(''total='', StrToInt(Value) + 10) end.'#10);
  WriteTextFile(FRoot + '/src/Probe.Test.pas', 'program Probe; uses Extra; '
    + 'begin if Value <> ''42'' then Halt(7) end.'#10);
  CheckInputs(Env, 42, False);
  CheckInputs(Env, 42, True);
  Env[1] := 'FIXTURE_NUMBER=43';
  CheckInputs(Env, 43, False);
  WriteTextFile(FRoot + '/' + FTool + '.cfg', '-Fusrc'#10'-FaInjected'#10);
  WriteTextFile(FRoot + '/src/Injected.pas', 'unit Injected; interface '
    + 'const Value = {$I %FIXTURE_NUMBER%}; implementation end.'#10);
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo; uses SysUtils; '
    + 'begin WriteLn(''total='', StrToInt(Value) + 10) end.'#10);
  WriteTextFile(FRoot + '/src/Probe.Test.pas', 'program Probe; '
    + 'begin if Value <> ''42'' then Halt(7) end.'#10);
  CheckInputs(Env, 43, False);
  CheckInputs(Env, 43, True);
  Env[1] := 'FIXTURE_NUMBER=42';
  CheckInputs(Env, 42, False);
end;

{ FPC 3.3.1 reads scopes from the source and can test for a file. }
procedure TLWPTPrivateUnits.TestMultilineStrings;
const
  { FPC 3.2 does not know these strings. }
  Known = {$if FPC_FULLVERSION >= 30301}True{$else}False{$endif};
var
  Opening, Closing, Mode: string;

  procedure Check(const AMode, AInclude: string);
  var
    Log: string;
  begin
    WriteTextFile(FRoot + '/src/' + AInclude, '1');
    WriteTextFile(FRoot + '/src/Bridge.pas', 'unit Bridge; ' + AMode + ' interface'#10
      + 'function Mirror: Integer; implementation'#10'const Opening = ' + Opening + ';'#10
      + 'function Mirror: Integer; begin Result := {$I ' + AInclude + '} end;'#10
      + 'const Closing = ' + Closing + ';'#10'end.'#10);
    WriteTextFile(FRoot + '/src/main.pas', 'program Demo; uses Bridge; begin WriteLn(''total='', Mirror) end.'#10);
    Log := Invoke(['build', '--verbose', '--run']);
    Expect<Boolean>(Pos('total=1', Log) > 0).ToBe(True);
    Log := Invoke(['build', '--verbose', '--run']);
    Expect<Boolean>(Pos('cache hit', Log) > 0).ToBe(True);
    WriteTextFile(FRoot + '/src/' + AInclude, '2');
    Log := Invoke(['build', '--verbose', '--run']);
    Expect<Boolean>(Pos('total=2', Log) > 0).ToBe(True);
    WriteTextFile(FRoot + '/src/main.pas', 'program Demo; uses Bridge; begin WriteLn(''sum='', Mirror) end.'#10);
    Log := Invoke(['build', '--verbose', '--run']);
    Expect<Boolean>(Pos('sum=2', Log) > 0).ToBe(True);
    { A path in the source prevents the reuse of units. }
    if ExtractFilePath(AInclude) = '' then Compilations(Log, 'Bridge.pas', 0);
  end;

begin
  { The braces, the quote and the directives in the strings are no code.
    The include between them is, and FPC does not start on a cache hit. }
  Opening := '''''';
  Closing := '''''';
  if Known then
  begin
    Opening := '`// it''s {$I gone.inc}'#10'{$L gone.o} (* {`';
    Closing := '`} *)`';
  end;
  for Mode in TStringArray.Create('{$mode objfpc}', '{$mode delphi}',
    '{$mode objfpc}{$modeswitch multilinestrings}') do Check(Mode, '../inc/extra.inc');
  if Known then
  begin
    Opening := ''''''''#10'  it''s {$I gone.inc} (* {'#10'  ''''''';
    Closing := ''''''''#10'  } *)'#10'  ''''''';
    Check('{$mode delphi}', '../inc/extra.inc');
  end;
  Check('{$mode objfpc}', 'extra.inc');
end;

procedure TLWPTPrivateUnits.TestSourceSearch;
var
  Log: string;
begin
  WriteTextFile(FRoot + '/src/extra.inc', '1');
  WriteTextFile(FRoot + '/src/Example.Extra.pas', 'unit Example.Extra; interface '
    + 'const Value = {$I extra.inc}; implementation end.'#10);
  WriteTextFile(FRoot + '/src/Bridge.pas', 'unit Bridge; {$mode delphi}{$if FPC_FULLVERSION >= 30301}{$NAMESPACES Example}{$endif}'#10
    + ' interface function Mirror: Integer; implementation'#10
    + ' uses {$if FPC_FULLVERSION >= 30301}Extra{$else}Example.Extra{$endif};'#10
    + ' function Mirror: Integer; begin Result := Value end; end.'#10);
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo; uses Bridge; begin WriteLn(''total='', Mirror) end.'#10);
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('total=1', Log) > 0).ToBe(True);
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('cache hit', Log) > 0).ToBe(True);
  WriteTextFile(FRoot + '/src/extra.inc', '2');
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('total=2', Log) > 0).ToBe(True);
  { The project root can supply that unit, and a new one wins. }
  WriteTextFile(FRoot + '/Example.Extra.pas', 'unit Example.Extra; interface '
    + 'const Value = 5; implementation end.'#10);
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('total=5', Log) > 0).ToBe(True);
  WriteTextFile(FRoot + '/Example.Extra.pas', 'unit Example.Extra; interface '
    + 'const Value = 6; implementation end.'#10);
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('total=6', Log) > 0).ToBe(True);
  { Neither the trace nor a unit records that FPC looked for a file. }
  WriteTextFile(FRoot + '/src/Bridge.pas', 'unit Bridge; {$mode delphi} interface function Mirror: Integer; implementation'#10
    + 'function Mirror: Integer; begin Result := 3;'#10
    + '{$if FPC_FULLVERSION >= 30301}{$if FILEEXISTS(''local.flag'')}Result := 4;{$endif}{$endif} end; end.'#10);
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('total=3', Log) > 0).ToBe(True);
  WriteTextFile(FRoot + '/src/local.flag', '');
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('total=' + {$IF FPC_FULLVERSION >= 30301}'4'{$ELSE}'3'{$ENDIF}, Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('src/Bridge.pas:3: condition on the existence of a file', Log) > 0).ToBe(True);
end;

procedure TLWPTPrivateUnits.TestRunConfiguration;
var
  Log: string;
begin
  WriteTextFile(FRoot + '/src/One.Test.pas', 'program One;' + ProgramBody);
  WriteTextFile(FRoot + '/' + FTool + '.cfg', '#IFDEF FPC'#10'-Fusrc'#10'#ENDIF'#10);
  Invoke(['test']);
  Provider(43);
  Log := Invoke(['test', '--verbose']);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Side.pas', 0);
  Expect<Boolean>(Pos('total=53', Log) > 0).ToBe(True);
end;

procedure TLWPTPrivateUnits.TestConditionalOptions;
var
  Name, FileName: string;
  Child: TLwptResult;
  Env: TStringArray;
begin
  UseWrapper;
  FileName := FRoot + '/' + FTool + '.toml';
  WriteTextFile(FileName, ReadBinaryFile(FileName) + 'args = ["@selector.cfg"]'#10);
  WriteTextFile(FRoot + '/selector.cfg', '-Fosrc/10'#10'-Fosrc/11'#10
    + '#IFDEF PLAIN'#10'-Fi$CHOICE$'#10'#ENDIF'#10);
  WriteTextFile(FRoot + '/src/One.Test.pas', 'program One;' + ProgramBody);
  Expect<Boolean>(DeleteFile(FRoot + '/src/Value.inc')).ToBe(True);
  for Name in TStringArray.Create('10', '11') do
    WriteTextFile(FRoot + '/src/' + Name + '/Value.inc', Name + #10);
  for Name in TStringArray.Create('10', '11') do
  begin
    Env := TStringArray.Create(UpperCase(FTool) + '_CACHE_DIR=' + FCache, 'CHOICE=src/' + Name);
    Child := RunLwpt(['build', '--verbose', '--run'], FRoot, Env);
    if Child.ExitCode <> 0 then Fail(Child.Stdout + Child.Stderr);
    CheckCold(Child.Stdout);
    Expect<Boolean>(Pos('total=' + IntToStr(42 + StrToInt(Name)), Child.Stdout) > 0).ToBe(True);
    Child := RunLwpt(['test', '--verbose'], FRoot, Env);
    if Child.ExitCode <> 0 then Fail(Child.Stdout + Child.Stderr);
    CheckCold(Child.Stdout);
    Expect<Boolean>(Pos('total=' + IntToStr(42 + StrToInt(Name)), Child.Stdout) > 0).ToBe(True);
  end;
  WriteTextFile(FRoot + '/src/Value.inc', '10'#10);
  WriteTextFile(FRoot + '/selector.cfg', '#IFDEF PLAIN'#10'-B'#10'#ENDIF'#10);
  Invoke(['build']);
  Provider(43);
  CheckCold(Invoke(['build', '--verbose']));
end;

procedure TLWPTPrivateUnits.TestOperandWrapper;
var
  Name, Log: string;
begin
  UseWrapper;
  WriteTextFile(FRoot + '/../mode', 'operand');
  WriteTextFile(FRoot + '/src/Value.inc', '{$IFDEF SWITCHED}17{$ELSE}10{$ENDIF}'#10);
  for Name in TStringArray.Create('A', 'B') do
    WriteTextFile(FRoot + '/src/' + Name + '.Test.pas', 'program Example;'
      + StringReplace(ProgramBody, 'total=', Name + '=', []));
  Log := Invoke(['test', '--verbose', '--jobs=1']);
  Expect<Boolean>(Pos('A=59', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('B=52', Log) > 0).ToBe(True);
  Log := Invoke(['test', '--verbose', '--jobs=1', '--no-cache']);
  Expect<Boolean>(Pos('A=59', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('B=52', Log) > 0).ToBe(True);
end;

{ The command names the compiler itself, so no wrapper can come between. }
procedure TLWPTPrivateUnits.TestPinnedCompiler;
var
  Command, Log: string;
begin
  { The compiler itself does not know -PB. }
  if RunChildCommand('', TestCompilerExecutable, ['-PB'], Command) <> 0 then
    Command := TestCompilerExecutable;
  Command := StringReplace(Trim(Command), '\', '/', [rfReplaceAll]);
  WriteTextFile(FRoot + '/' + FTool + '.toml', Manifest
    + '[compiler]'#10'default = "pinned"'#10'[compiler.profiles.pinned]'#10
    + 'driver = "fpc"'#10'command = "' + Command + '"'#10);
  WriteTextFile(FRoot + '/src/A.Test.pas', 'program A;' + ProgramBody);
  WriteTextFile(FRoot + '/src/B.Test.pas', 'program B;' + ProgramBody);
  Log := Invoke(['test', '--verbose', '--jobs=2']);
  Compilations(Log, 'Provider.pas', 1);
  Provider(43);
  Log := Invoke(['test', '--verbose', '--jobs=2']);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Side.pas', 0);
  Expect<Boolean>(Pos('total=53', Log) > 0).ToBe(True);
  Expect<Integer>(Pos('total=52', Log)).ToBe(0);
end;

{ Two programs share units only when the profile says that they may. The
  statement also admits a command of any name. }
procedure TLWPTPrivateUnits.TestIndependentWrapper;
var
  Log, Named, ToolManifest: string;
begin
  UseWrapper;
  WriteTextFile(FRoot + '/src/A.Test.pas', 'program A;' + ProgramBody);
  WriteTextFile(FRoot + '/src/B.Test.pas', 'program B;' + ProgramBody);
  Log := Invoke(['test', '--verbose', '--jobs=1']);
  Compilations(Log, 'Provider.pas', 2);
  Named := ExpectedExe('tools/pinned');
  if not RenameFile(FRoot + '/' + ExpectedExe('tools/fpc'), FRoot + '/' + Named) then
    Fail('cannot rename the wrapper');
  ToolManifest := Manifest + '[compiler]'#10'default = "fixture"'#10
    + '[compiler.profiles.fixture]'#10'driver = "fpc"'#10'command = "' + Named + '"'#10;
  WriteTextFile(FRoot + '/' + FTool + '.toml', ToolManifest);
  Log := Invoke(['test', '--verbose', '--jobs=1']);
  Compilations(Log, 'Provider.pas', 2);
  Expect<Boolean>(Pos('is not an FPC executable', Log) > 0).ToBe(True);
  WriteTextFile(FRoot + '/' + FTool + '.toml', ToolManifest + 'program-independent = true'#10);
  Log := Invoke(['test', '--verbose', '--jobs=1']);
  Compilations(Log, 'Provider.pas', 1);
  Provider(43);
  Log := Invoke(['test', '--verbose', '--jobs=1']);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Side.pas', 0);
  Expect<Boolean>(Pos('total=53', Log) > 0).ToBe(True);
  Expect<Integer>(Pos('total=52', Log)).ToBe(0);
end;

procedure TLWPTPrivateUnits.TestTraceDiagnostics;
var
  Child: TLwptResult;
  Log: string;
begin
  UseWrapper;
  Invoke(['build']);
  Provider(43);
  WriteTextFile(FRoot + '/../mode', 'internal');
  Log := Invoke(['build', '--run', '--verbose']);
  Expect<Boolean>(Pos('retrying from empty units', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('total=53', Log) > 0).ToBe(True);
  Provider(44);
  WriteTextFile(FRoot + '/../mode', 'zero');
  Child := RunLwpt(['build', '--verbose', '--run'], FRoot,
    [UpperCase(FTool) + '_CACHE_DIR=' + FCache]);
  if (Child.ExitCode = 0) or (Pos('rejected after linking', Child.Stdout + Child.Stderr) = 0) then
    Fail(Child.Stdout + Child.Stderr);
  Expect<Integer>(Pos('total=54', Child.Stdout)).ToBe(0);
end;

{ In Delphi mode a comment ends at its first closing brace. The mode is
  set in an include beside the units, then in one on the search path. }
procedure TLWPTPrivateUnits.TestIncludedMode;
const
  FlatHeader = ' {$I Mode.inc} { one { two } interface function Get: Integer; ';
var
  Log: string;
  Value: Integer;

  procedure FlatProvider;
  begin
    Inc(Value);
    WriteTextFile(FRoot + '/src/Provider.pas', 'unit Provider;' + FlatHeader
      + 'implementation function Get: Integer; begin Result := ' + IntToStr(Value) + ' end; end.'#10);
  end;

  procedure CheckReuse;
  begin
    Log := Invoke(['build', '--run', '--verbose']);
    CheckCold(Log);
    Log := Invoke(['build', '--run', '--verbose']);
    if Pos('cache hit:', Log) = 0 then Fail('expected a cache hit'#10 + Log);
    FlatProvider;
    Log := Invoke(['build', '--run', '--verbose']);
    if Pos('total=' + IntToStr(Value + 10), Log) = 0 then Fail(Log);
    Compilations(Log, 'Provider.pas', 1);
    Compilations(Log, 'Bridge.pas', 0);
    Compilations(Log, 'Side.pas', 0);
    Invoke(['health']);
    Invoke(['duplication']);
  end;

  { Flat, the expression reads an include that no search directory holds.
    Nested, it is all one comment. }
  procedure CheckConditional(const AOffset, AExpected: Integer);
  begin
    WriteTextFile(FRoot + '/elsewhere/Offset.inc', IntToStr(AOffset));
    Log := Invoke(['build', '--run', '--verbose']);
    if Pos('total=' + IntToStr(AExpected), Log) = 0 then Fail(Log);
  end;

begin
  Value := 42;
  FlatProvider;
  WriteTextFile(FRoot + '/src/Mode.inc', '{$mode delphi}{$H+}'#10);
  CheckReuse;
  Expect<Boolean>(DeleteFile(FRoot + '/src/Mode.inc')).ToBe(True);
  WriteTextFile(FRoot + '/config/Mode.inc', '{$ifdef FPC}{$mode delphi}{$H+}{$endif}'#10);
  WriteTextFile(FRoot + '/' + FTool + '.toml',
    StringReplace(Manifest, ' }', ', flags = ["-Ficonfig", "-dFLAT"] }', []));
  CheckReuse;
  WriteTextFile(FRoot + '/config/Mode.inc',
    '{$ifdef FLAT}{$mode delphi}{$else}{$mode objfpc}{$endif}'#10);
  WriteTextFile(FRoot + '/src/Provider.pas', 'unit Provider; {$I Mode.inc} interface '
    + 'function Get: Integer; implementation function Get: Integer; begin Result := 1 '
    + '{ one { two } + {$I ../elsewhere/Offset.inc} // }'#10'end; end.'#10);
  CheckConditional(10, 21);
  CheckConditional(20, 31);
  { FPC ignores the misspelled switch. }
  WriteTextFile(FRoot + '/config/Mode.inc', '{$mode delphi}{$modeswitch nestedcommentsx}'#10);
  CheckConditional(10, 21);
  CheckConditional(20, 31);
  { The reports also read a mode that only the options set. }
  WriteTextFile(FRoot + '/' + FTool + '.toml',
    StringReplace(Manifest, ' }', ', flags = ["-Mdelphi"] }', [])
      + '[test]'#10'flags = ["-Mdelphi"]'#10);
  WriteTextFile(FRoot + '/src/Provider.pas', 'unit Provider; { one { two } interface '
    + 'function Get: Integer; implementation function Get: Integer; begin Result := 1 end; end.'#10);
  Invoke(['build']);
  Invoke(['health']);
  Invoke(['duplication']);
  { A wrapper can add an option that no command line shows. }
  UseWrapper;
  WriteTextFile(FRoot + '/../mode', 'flat');
  WriteTextFile(FRoot + '/src/Provider.pas', 'unit Provider; interface '
    + 'function Get: Integer; implementation function Get: Integer; begin Result := 1 '
    + '{ one { two } + {$I ../elsewhere/Offset.inc} // }'#10'end; end.'#10);
  CheckConditional(10, 21);
  CheckConditional(20, 31);
end;

{ The first stage always has new bytes after an edit. Only the files it
  writes for the second compile decide which units that compile reuses. }
procedure TLWPTPrivateUnits.TestPrerequisiteOutputs;
const
  { An empty record and one RCDATA entry with a four-byte payload. }
  ResourceBytes = '#0#0#0#0#32#0#0#0#255#255#0#0#255#255#0#0, StringOfChar(#0, 16), '
    + '#4#0#0#0#32#0#0#0#255#255#10#0#255#255#1#0, StringOfChar(#0, 16)';
var
  Log, Hooks: string;

  procedure Generator(const AInclude, AResource, ARevision: string);
  begin
    WriteTextFile(FRoot + '/src/stage1.pas', 'program Stage1; {$mode delphi}{$H+}'#10
      + 'procedure Put(const AName, AText: AnsiString); var F: file; Old: AnsiString; begin'#10
      + '  Assign(F, ''build/gen/'' + AName); {$I-} Reset(F, 1); {$I+}'#10
      + '  if IOResult = 0 then begin SetLength(Old, FileSize(F));'#10
      + '    BlockRead(F, Old[1], Length(Old)); Close(F); if Old = AText then Exit end;'#10
      + '  Rewrite(F, 1); BlockWrite(F, AText[1], Length(AText)); Close(F) end;'#10
      + 'begin WriteLn(''revision ' + ARevision + ''');'#10
      + '  Put(''Value.inc'', ''' + AInclude + ''');'#10
      + '  Put(''page.res'', Concat(' + ResourceBytes + ', ''' + AResource + ''')) end.'#10);
  end;

  procedure Native(const AValue: string);
  begin
    WriteTextFile(FRoot + '/native/Native.pas', 'unit Native; interface implementation '
      + 'function ReadValue: LongInt; public name ''native_value''; '
      + 'begin ReadValue := ' + AValue + ' end; end.'#10);
  end;

  function Stage: string;
  begin
    Result := Invoke(['build', 'demo', '--run', '--verbose']);
  end;

  procedure ExpectOutput(const AText: string);
  begin
    if Pos(AText, Log) = 0 then Fail('expected ' + AText + #10 + Log);
  end;

begin
  Hooks := 'stage = { command = "' + ExpectedExe('build/stage1') + '" }, '
    + 'native = { command = "' + StringReplace(TestCompilerExecutable, '\', '/', [rfReplaceAll])
    + '", args = ["-FUbuild/gen", "native/Native.pas"], inputs = ["native/Native.pas"], '
    + 'output = "build/gen/Native.o" }';
  WriteTextFile(FRoot + '/' + FTool + '.toml', StringReplace(Manifest, 'output = "build/demo" }',
    'output = "build/demo", flags = ["-Fibuild/gen"], depends = ["stage1"], prebuild = { '
    + Hooks + ' }, postbuild = { again = { command = "' + ExpectedExe('build/stage1')
    + '", inputs = ["' + ExpectedExe('build/stage1') + '"], output = "build/gen/Value.inc" } } }'#10
    + 'stage1 = { source = "src/stage1.pas", output = "build/stage1" }', []));
  Expect<Boolean>(DeleteFile(FRoot + '/src/Value.inc')).ToBe(True);
  ForceDirectories(FRoot + '/build/gen');
  Native('100');
  Generator('10', 'AAAA', 'one');
  Log := Stage;
  CheckCold(Log);
  ExpectOutput('total=52');
  { New generator bytes and an edited unit, but the same include. }
  Generator('10', 'AAAA', 'two');
  Provider(43);
  Log := Stage;
  ExpectOutput('total=53');
  Compilations(Log, 'stage1.pas', 1);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Bridge.pas', 0);
  Compilations(Log, 'Side.pas', 0);
  { FPC compares the time of an include, even if its bytes are the same. }
  SetFileModificationTime(FRoot + '/build/gen/Value.inc', 1650000000, 0);
  Provider(44);
  Log := Stage;
  ExpectOutput('total=54');
  Compilations(Log, 'Bridge.pas', 0);
  Compilations(Log, 'Side.pas', 1);
  { A changed include recompiles its reader. }
  Provider(43);
  Generator('11', 'AAAA', 'two');
  Log := Stage;
  ExpectOutput('total=54');
  Compilations(Log, 'Bridge.pas', 0);
  Compilations(Log, 'Side.pas', 1);
  { The program also embeds a generated resource and links an object. }
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo; {$mode delphi}{$H+}'#10
    + '{$R ../build/gen/page.res}{$L ../build/gen/Native.o}'#10
    + 'uses Classes, Bridge, Side;'#10
    + 'function ReadValue: LongInt; external name ''native_value'';'#10
    + 'var Page: TResourceStream; Text: AnsiString;'#10
    + 'begin Page := TResourceStream.CreateFromID(HInstance, 1, PChar(10));'#10
    + '  SetLength(Text, 4); Page.ReadBuffer(Text[1], 4); Page.Free;'#10
    + '  WriteLn(''page='', Text, '' total='', Mirror + Echo + ReadValue) end.'#10);
  Log := Stage;
  ExpectOutput('page=AAAA total=154');
  Generator('11', 'BBBB', 'two');
  Log := Stage;
  ExpectOutput('page=BBBB total=154');
  Native('200');
  Log := Stage;
  ExpectOutput('page=BBBB total=254');
  Log := Stage;
  ExpectOutput('page=BBBB total=254');
  Expect<Integer>(Pos('cache miss:', Log)).ToBe(0);
end;

{ A command can take its flags from any prerequisite, and FPC's trace does
  not show what the command itself read. }
procedure TLWPTPrivateUnits.TestWrapperPrerequisite;
var
  Path, Log: string;
begin
  UseWrapper;
  Path := FRoot + '/' + FTool + '.toml';
  WriteTextFile(Path, StringReplace(ReadBinaryFile(Path), 'output = "build/demo" }',
    'output = "build/demo", depends = ["stage1"] }'#10
    + 'stage1 = { source = "src/stage1.pas", output = "build/stage1" }', []));
  WriteTextFile(FRoot + '/src/stage1.pas', 'program Stage1; begin WriteLn(1) end.'#10);
  Invoke(['build', 'demo']);
  Provider(43);
  Log := Invoke(['build', 'demo', '--verbose']);
  { The edit also links stage1 again. On macOS the debug information in a dev build names
    the session's object files, so there the output really changed and nothing is reused. }
  {$ifndef DARWIN}
  Compilations(Log, 'Side.pas', 0);
  {$endif}
  WriteTextFile(FRoot + '/src/stage1.pas', 'program Stage1; begin WriteLn(2) end.'#10);
  CheckCold(Invoke(['build', 'demo', '--verbose']));
end;

procedure TLWPTPrivateUnits.SetupTests;
begin
  Test('same-time implementation edits and interface edits recompile different units', TestEdits);
  Test('profiles, clean builds and cache bypasses start from empty units', TestInvalidation);
  Test('source substitutions invalidate both programs and private units', TestSubstitutions);
  Test('option and source macros can select a unit with a substitution', TestMacroInputs);
  Test('wildcard paths that prevent reuse can still compile', TestWildcardInputs);
  Test('implicit compiler settings follow nested files and earlier candidates', TestDefaultConfig);
  Test('a compiler configuration change during compilation prevents publication', TestConfigurationRace);
  Test('a compiler configuration change between programs voids the run', TestConfigurationBetweenPrograms);
  {$IFDEF UNIX}
  Test('unreadable explicit search paths leave compilation to FPC', TestExplicitPathPermissions);
  {$ENDIF}
  Test('a warm internal error retries once and a failed attempt cannot publish units', TestRetry);
  Test('each consumer sees a shared edit and its own private units', TestIndependentConsumers);
  Test('a hidden unit stays private until a producer compiles it', TestPrivateAddition);
  Test('a refused unit set releases the remaining workers to compile privately', TestRefusedPublication);
  Test('different programs refresh a changed interface and a shared include once', TestDifferentConsumers);
  Test('expanded search order is part of unit identity', TestSearchInputs);
  Test('only active or uncertain response options force a rebuild', TestResponseFile);
  Test('wrapper-defined conditions preserve all possible search options', TestConditionalOptions);
  Test('a configured wrapper can vary compilation by program name', TestOperandWrapper);
  Test('the compiler itself as the command shares units like the default', TestPinnedCompiler);
  Test('a wrapper that ignores the program shares units', TestIndependentWrapper);
  Test('trace prefixes cannot hide diagnostics or suppress a retry', TestTraceDiagnostics);
  Test('an include can set the comment mode without preventing reuse', TestIncludedMode);
  Test('verbose output names what prevented reuse', TestReasons);
  Test('a resource or object recompiles only the unit that links it', TestLinkedFiles);
  Test('an include recompiles only the units that read it', TestIncludeEdits);
  Test('a project-root file counts only when the compiler can read it', TestRootFiles);
  {$IFDEF UNIX}
  Test('a linked library changes the executable and never its units', TestLinkedLibrary);
  {$ENDIF}
  Test('Pascal compiler-command inputs keep their content identity', TestDeclaredInputs);
  Test('trace overflow falls back to normal compiler capture limits', TestTraceLimit);
  Test('a test retry cannot publish under a changed compiler identity', TestRetryIdentity);
  Test('a retry cannot reuse a previously linked executable', TestRetryArtifact);
  Test('explicit external includes cannot seed unit reuse', TestExternalInclude);
  Test('a namespace search extends the unit set once', TestNamespace);
  Test('a namespace or a file test in the source affects reuse', TestSourceSearch);
  Test('a multi-line string hides its text from the caches', TestMultilineStrings);
  Test('a session configuration retains its logical identity', TestRunConfiguration);
  Test('a prerequisite discards units only when the compile reads its output', TestPrerequisiteOutputs);
  Test('a compiler command can depend on any prerequisite', TestWrapperPrerequisite);
  Test('the implicit search directory distinguishes adjacent units', TestAdjacentUnits);
  Test('a source unit path cannot import a sibling program''s units', TestSourceUnitPath);
  Test('an include can change the compiler search path', TestSourceIncludePath);
  Test('parallel programs compile the shared edit once and run every program', TestShared);
end;

begin
  if MatchText(ChangeFileExt(ExtractFileName(ParamStr(0)), ''), ['fpc', 'pinned']) then RunCompiler;
  TestRunnerProgram.AddSuite(TLWPTPrivateUnits.Create('private FPC units'));
  TestRunnerProgram.Run;
end.

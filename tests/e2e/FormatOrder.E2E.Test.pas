{ Check compiled behavior after formatting uses clauses and included routines. }
program FormatOrder.E2E.Test;

{$mode delphi}{$H+}

uses
  Classes,
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch;

type
  TFormatOrder = class(TTestSuite)
  private
    FRoot, FManifest, FSource: string;
    procedure Configure(const AValue: string; const AExclude: string = '');
    procedure CheckProgram(const AExpected: string);
  protected
    procedure BeforeEach; override;
  public
    procedure SetupTests; override;
    procedure TestUsesOrder;
    procedure TestSplitRoutine;
    procedure TestInvalidPolicy;
    procedure TestFourGroups;
    procedure TestGroupingOnly;
    procedure TestMissingCompiler;
    procedure TestFlatSort;
    procedure TestEscapedNames;
    procedure TestCompilerProbe;
    procedure TestProbeLimits;
    procedure TestMetadataBudget;
    procedure PrepareProbe;
    procedure Probe(const AMode, AExpected, AInvocations: string);
    procedure CheckFormatted(const AUses, AExpected: string; const AHideCompiler: Boolean = False);
  end;

procedure TFormatOrder.Configure(const AValue: string; const AExclude: string);
var Settings: string;
begin
  Settings := '';
  if AValue <> '' then Settings := '[format]'#10'sort-uses = ' + AValue + #10;
  if AExclude <> '' then Settings := Settings + 'exclude = ["' + AExclude + '"]'#10;
  WriteTextFile(FManifest, '[package]'#10'name = "ordering"'#10
    + 'version = "0.1.0"'#10'units = ["src"]'#10
    + '[build]'#10'app = { source = "src/demo.pas", output = "build/app" }'#10
    + Settings);
end;

procedure TFormatOrder.BeforeEach;
begin
  FRoot := CreateScratchRoot('format-order') + '/ordering';
  FManifest := FRoot + '/' + ChangeFileExt(ExtractFileName(LwptBinaryPath), '.toml');
  FSource := FRoot + '/src/demo.pas';
  Configure('');
  WriteTextFile(FRoot + '/src/Alpha.pas', 'unit Alpha;'#10'interface'#10
    + 'const Owner = ''a'';'#10'implementation'#10
    + 'initialization Write(''A'');'#10'end.');
  WriteTextFile(FRoot + '/src/Zulu.pas', 'unit Zulu;'#10'interface'#10
    + 'const Owner = ''z'';'#10'implementation'#10
    + 'initialization Write(''Z'');'#10'end.');
  WriteTextFile(FSource, 'program demo;'#10'uses'#10'  Zulu, Alpha;'#10
    + 'begin WriteLn(Owner); end.');
end;

procedure TFormatOrder.CheckProgram(const AExpected: string);
var R: TLwptResult;
  Output: string;
begin
  R := RunLwpt(['build', '--no-cache', 'app'], FRoot);
  if R.ExitCode <> 0 then Fail(R.Stdout + R.Stderr);
  Expect<Integer>(RunChildCommand(FRoot, ExpectedExe(FRoot + '/build/app'),
    [], Output)).ToBe(0);
  Expect<string>(Trim(Output)).ToBe(AExpected);
end;

procedure TFormatOrder.TestUsesOrder;
var
  Original: string;
  R: TLwptResult;
begin
  Original := ReadBinaryFile(FSource);
  CheckProgram('ZAa');
  R := RunLwpt(['format', '--check'], FRoot);
  if R.ExitCode <> 0 then Fail(R.Stdout + R.Stderr);
  R := RunLwpt(['format'], FRoot);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<string>(ReadBinaryFile(FSource)).ToBe(Original);
  CheckProgram('ZAa');
  Configure('false');
  R := RunLwpt(['format'], FRoot);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<string>(ReadBinaryFile(FSource)).ToBe(Original);
  Configure('true');
  R := RunLwpt(['format', '--check'], FRoot);
  Expect<Integer>(R.ExitCode).ToBe(1);
  Expect<string>(ReadBinaryFile(FSource)).ToBe(Original);
  R := RunLwpt(['format'], FRoot);
  Expect<Integer>(R.ExitCode).ToBe(0);
  R := RunLwpt(['format', '--check'], FRoot);
  Expect<Integer>(R.ExitCode).ToBe(0);
  CheckProgram('AZz');
end;

procedure TFormatOrder.TestSplitRoutine;
const
  UnitText = 'unit Sample;'#10'interface'#10
    + 'function Twice(Factor: Integer): Integer;'#10
    + 'procedure PrintValue(Count: Integer);'#10'implementation'#10
    + 'function Twice(Factor: Integer): Integer;'#10
    + '  function DoubleValue(Value: Integer): Integer;'#10
    + '  begin DoubleValue := 2 * Value; end;'#10
    + 'begin Twice := DoubleValue(Factor); end;'#10
    + 'var Entry: record Other: Integer; end;'#10
    + '{$I body.inc}'#10'end.'#10;
  Header = 'procedure PrintValue(Count: Integer);'#10;
  Body = 'begin WriteLn(Twice(Count)); end;'#10;
var
  UnitPath, IncludePath, BeforeUnit, BeforeInclude: string;
  R: TLwptResult;

  procedure FormatAndCheck(const ASelector: string);
  begin
    R := RunLwpt(['format', ASelector], FRoot);
    if R.ExitCode <> 0 then Fail(R.Stdout + R.Stderr);
    Expect<Boolean>(Pos('kept parameter names', R.Stdout) > 0).ToBe(True);
    R := RunLwpt(['format', '--check', ASelector], FRoot);
    if R.ExitCode <> 0 then Fail(R.Stdout + R.Stderr);
    Expect<Boolean>(Pos('kept parameter names', R.Stdout) > 0).ToBe(True);
    CheckProgram('42');
  end;

begin
  UnitPath := FRoot + '/src/Sample.pas';
  IncludePath := FRoot + '/src/body.inc';
  WriteTextFile(FSource, 'program demo; uses Sample; begin PrintValue(21); end.');
  WriteTextFile(UnitPath, UnitText);
  WriteTextFile(IncludePath, Header + Body);
  CheckProgram('42');
  BeforeUnit := ReadBinaryFile(UnitPath);
  BeforeInclude := ReadBinaryFile(IncludePath);
  FormatAndCheck('src/body.inc');
  Expect<string>(ReadBinaryFile(UnitPath)).ToBe(BeforeUnit);
  Expect<string>(ReadBinaryFile(IncludePath)).ToBe(BeforeInclude);
  FormatAndCheck('src/Sample.pas');
  Expect<string>(ReadBinaryFile(IncludePath)).ToBe(BeforeInclude);
  Expect<Boolean>(Pos('PrintValue(Count:', ReadBinaryFile(UnitPath)) > 0).ToBe(True);
  Expect<Boolean>(Pos('DoubleValue(AFactor)', ReadBinaryFile(UnitPath)) > 0).ToBe(True);
  Expect<Boolean>(Pos('2 * AValue', ReadBinaryFile(UnitPath)) > 0).ToBe(True);
  FormatAndCheck('src');
  WriteTextFile(IncludePath, Header + 'begin with Entry do WriteLn(Twice(Count)); end;'#10);
  CheckProgram('42');
  FormatAndCheck('src');
  BeforeInclude := ReadBinaryFile(IncludePath);
  Configure('false', 'src/body.inc');
  R := RunLwpt(['format'], FRoot);
  if R.ExitCode <> 0 then Fail(R.Stdout + R.Stderr);
  Expect<string>(ReadBinaryFile(IncludePath)).ToBe(BeforeInclude);
  CheckProgram('42');

  { The include can supply the final end of its parent unit, even if
    its filename looks like a complete module. }
  Configure('');
  WriteTextFile(UnitPath, StringReplace(UnitText, '{$I body.inc}'#10'end.',
    '{$I SampleImpl.pas}', []));
  WriteTextFile(FRoot + '/src/SampleImpl.pas', Header + Body + 'end.'#10);
  CheckProgram('42');
  FormatAndCheck('src/SampleImpl.pas');
  FormatAndCheck('src/Sample.pas');

  { The same file can be a program when compiled with its own define. }
  WriteTextFile(FRoot + '/src/SampleImpl.pas',
    '{$IFDEF STANDALONE}program Standalone;{$ENDIF}'#10 + Header
    + 'begin WriteLn(Count * 2); end;'#10
    + '{$IFDEF STANDALONE}begin PrintValue(21);{$ENDIF}'#10'end.'#10);
  CheckProgram('42');
  FormatAndCheck('src/SampleImpl.pas');

  { A preceding method is not an enclosing routine. Only the second
    overload has a parameter that the formatter could prefix. }
  WriteTextFile(FSource, 'program demo; uses Sample; begin TPrinter.Show(''42''); end.');
  WriteTextFile(UnitPath, 'unit Sample;'#10'{$mode objfpc}'#10'interface'#10
    + 'type TPrinter = class'#10
    + '  class procedure Show(AValue: Integer); overload;'#10
    + '  class procedure Show(Value: string); overload;'#10
    + 'end;'#10'implementation'#10'{$I body.inc}'#10'end.'#10);
  WriteTextFile(IncludePath,
    'class procedure TPrinter.Show(AValue: Integer); begin WriteLn(AValue); end;'#10
    + 'class procedure TPrinter.Show(Value: string); begin WriteLn(Value); end;'#10);
  CheckProgram('42');
  BeforeUnit := ReadBinaryFile(UnitPath);
  BeforeInclude := ReadBinaryFile(IncludePath);
  FormatAndCheck('src/Sample.pas');
  Expect<string>(ReadBinaryFile(UnitPath)).ToBe(BeforeUnit);
  FormatAndCheck('src/body.inc');
  Expect<string>(ReadBinaryFile(IncludePath)).ToBe(BeforeInclude);

  { An external declaration is already exempt from renaming. }
  WriteTextFile(IncludePath, Header + 'external;'#10);
  BeforeInclude := ReadBinaryFile(IncludePath);
  R := RunLwpt(['format', 'src/body.inc'], FRoot);
  if R.ExitCode <> 0 then Fail(R.Stdout + R.Stderr);
  Expect<Boolean>(Pos('kept parameter names', R.Stdout) > 0).ToBe(False);
  Expect<string>(ReadBinaryFile(IncludePath)).ToBe(BeforeInclude);
end;

procedure TFormatOrder.TestInvalidPolicy;
var
  Original: string;
  R: TLwptResult;
begin
  WriteTextFile(FSource, 'program demo;'#10
    + 'procedure lowerCaseName; begin end;'#10'begin end.'#10);
  Original := ReadBinaryFile(FSource);
  R := RunLwpt(['format', '--check'], FRoot);
  Expect<Integer>(R.ExitCode).ToBe(1);
  Configure('"true"');
  R := RunLwpt(['format'], FRoot);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('sort-uses', R.Stderr) > 0).ToBe(True);
  Expect<Boolean>(Pos('boolean', R.Stderr) > 0).ToBe(True);
  Expect<string>(ReadBinaryFile(FSource)).ToBe(Original);
  Configure('true'#10'group-uses = 0');
  R := RunLwpt(['format'], FRoot);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('group-uses', R.Stderr) > 0).ToBe(True);
  Expect<string>(ReadBinaryFile(FSource)).ToBe(Original);
end;

procedure TFormatOrder.CheckFormatted(const AUses, AExpected: string; const AHideCompiler: Boolean);
var
  R: TLwptResult;
  Env: TStringArray;
  Text: string;
begin
  Env := nil;
  if AHideCompiler then
    Env := TStringArray.Create(UpperCase(ChangeFileExt(ExtractFileName(LwptBinaryPath), ''))
      + '_FPC=' + FRoot + '/no-compiler');
  WriteTextFile(FSource, 'program demo;'#10'uses ' + AUses + ';'#10'begin end.'#10);
  R := RunLwpt(['format', 'src/demo.pas'], FRoot, Env);
  if R.ExitCode <> 0 then Fail(R.Stdout + R.Stderr);
  Text := StringReplace(ReadBinaryFile(FSource), #13#10, #10, [rfReplaceAll]);
  Expect<string>(Text).ToBe('program demo;'#10'uses'#10 + AExpected + ';'#10'begin end.'#10);
  R := RunLwpt(['format', '--check', 'src/demo.pas'], FRoot, Env);
  if R.ExitCode <> 0 then Fail(R.Stdout + R.Stderr);
end;

procedure TFormatOrder.TestFourGroups;
const
  {$IFDEF UNIX}
  Platform = 'BaseUnix';
  {$ELSE}
  Platform = 'Windows';
  {$ENDIF}
var
  PackageName: string;
begin
  PackageName := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  WriteTextFile(FManifest, ReadBinaryFile(FManifest)
    + '[workspaces]'#10'include = ["packages/*"]'#10
    + '[format]'#10'group-uses = true'#10'exclude = ["src/Alpha.pas"]'#10);
  WriteTextFile(FRoot + '/packages/flat/' + ExtractFileName(FManifest),
    '[package]'#10'name = "flat"'#10'version = "1.0.0"'#10);
  WriteTextFile(FRoot + '/packages/flat/TypInfo.pas', 'unit TypInfo; interface implementation end.');
  CheckFormatted('TypInfo, SysUtils, Zulu', '  SysUtils,'#10#10'  TypInfo,'#10#10'  Zulu');
  { Shadow real compiler units with files from a workspace, an installed
    dependency and the project. The selected program need not own them. }
  WriteTextFile(FRoot + '/packages/lib/' + ExtractFileName(FManifest),
    '[package]'#10'name = "lib"'#10'version = "1.0.0"'#10'units = ["code"]'#10);
  WriteTextFile(FRoot + '/packages/lib/code/Math.pp', 'unit Math; interface implementation end.');
  WriteTextFile(FRoot + '/.' + PackageName + '/modules/log/code/StrUtils.pas',
    'unit StrUtils; interface implementation end.');
  WriteTextFile(FRoot + '/' + PackageName + '.cfg', '-Fusrc'#10'-Fu.' + PackageName + '/modules/log/code'#10);
  WriteTextFile(FRoot + '/src/DateUtils.pas', 'unit DateUtils; interface implementation end.');
  CheckFormatted('Zulu, SysUtils, Unknown, Math, ' + Platform +
    ', Goccia.Core, StrUtils, Classes, Generics.Collections, DateUtils, Alpha',
    '  ' + Platform + ','#10#10
    + '  Classes,'#10'  Generics.Collections,'#10'  SysUtils,'#10#10
    + '  Goccia.Core,'#10'  Math,'#10'  StrUtils,'#10'  Unknown,'#10#10
    + '  Alpha,'#10'  DateUtils,'#10'  Zulu');
end;

procedure TFormatOrder.TestGroupingOnly;
var
  Text: string;
  R: TLwptResult;
begin
  Configure('false'#10'group-uses = true');
  CheckFormatted('Zulu, SysUtils, Unknown, Alpha, Classes, External',
    '  SysUtils,'#10'  Classes,'#10#10'  Unknown,'#10'  External,'#10#10'  Zulu,'#10'  Alpha');
  CheckFormatted('Zulu in ''src/Zulu.pas'', Classes in ''lib/Alt.pas'', Alpha',
    '  Classes in ''lib/Alt.pas'','#10#10'  Zulu in ''src/Zulu.pas'','#10'  Alpha');
  Text := 'unit Demo;'#10'interface'#10'uses Zulu, { keep } SysUtils;'#10
    + 'implementation'#10'uses Zulu, {$IFDEF TEST}Classes,{$ENDIF} Alpha;'#10'end.'#10;
  WriteTextFile(FSource, Text);
  Text := ReadBinaryFile(FSource);
  R := RunLwpt(['format'], FRoot);
  if R.ExitCode <> 0 then Fail(R.Stdout + R.Stderr);
  Expect<string>(ReadBinaryFile(FSource)).ToBe(Text);
end;

procedure TFormatOrder.TestMissingCompiler;
begin
  Configure('true');
  CheckFormatted('Zulu, Zed, SysUtils, Alpha, Goccia.Core',
    '  Goccia.Core,'#10'  SysUtils,'#10'  Zed,'#10#10'  Alpha,'#10'  Zulu', True);
end;

procedure TFormatOrder.TestFlatSort;
begin
  Configure('true'#10'group-uses = false');
  CheckFormatted('Zulu, SysUtils, Unknown, Alpha',
    '  Alpha,'#10'  SysUtils,'#10'  Unknown,'#10'  Zulu');
end;

procedure TFormatOrder.TestEscapedNames;
var
  R: TLwptResult;
  Text: string;
begin
  WriteTextFile(FRoot + '/src/Unit.Name.pas', 'unit &Unit.Name; interface implementation end.');
  Configure('false'#10'group-uses = true');
  CheckFormatted('Zulu, &Unit.Name, Alpha', '  Zulu,'#10'  &Unit.Name,'#10'  Alpha');
  Configure('true');
  CheckFormatted('Zulu, &Unit.Name, Alpha', '  Alpha,'#10'  &Unit.Name,'#10'  Zulu');
  CheckFormatted('Zulu, &Unit '#12'. Name, Alpha', '  Alpha,'#10'  &Unit '#12'. Name,'#10'  Zulu');
  CheckFormatted('Zulu, &Unit . Name in '#12'''src/Unit.Name.pas'', Alpha',
    '  Alpha,'#10'  &Unit . Name in '#12'''src/Unit.Name.pas'','#10'  Zulu');
  Text := 'program demo;'#10'uses Zulu , { keep } Alpha ;'#10'begin end.'#10;
  WriteTextFile(FSource, Text);
  R := RunLwpt(['format', 'src/demo.pas'], FRoot);
  if R.ExitCode <> 0 then Fail(R.Stdout + R.Stderr);
  Expect<Boolean>(Pos('uses Zulu, { keep } Alpha;', ReadBinaryFile(FSource)) > 0).ToBe(True);
end;

{ The test executable is also a controllable host compiler probe. }
procedure ReportPaths;
var
  Root, Mode, Marker: string;
  I: Integer;
begin
  Root := GetEnvironmentVariable('ORIGIN_PROBE_ROOT');
  for I := 1 to ParamCount do
    if ParamStr(I) = '--manifest-profile' then
    begin
      WriteTextFile(Root + '/profile-invoked', 'yes');
      Halt(1);
    end;
  Mode := GetEnvironmentVariable('ORIGIN_PROBE_MODE');
  if (ParamStr(1) <> '-vt') or (ParamStr(4) <> '-Fu' + Root + PathDelim + 'relative')
    or (ParamStr(5) <> '-Fi' + Root + PathDelim + 'relative') then Halt(2);
  Marker := Root + '/calls';
  WriteTextFile(Marker, Trim(ReadBinaryFile(Marker)) + 'x');
  if Mode = 'timeout' then Sleep(6500);
  WriteLn('Using unit path: ', Root, '/z/rtl/');
  WriteLn('Using unit path: ', Root, '/z/library/');
  WriteLn('Using unit path: ', Root, '/a/rtl/');
  if Mode = 'overflow' then
    for I := 1 to 17 do Write(StringOfChar('x', 65536));
  Halt(1);
end;

procedure TFormatOrder.PrepareProbe;
var
  Valid: RawByteString;

  procedure Put(const AName: string; const ABytes: RawByteString);
  var
    Path: string;
    Stream: TFileStream;
  begin
    Path := FRoot + '/' + AName + '.ppu';
    ForceDirectories(ExtractFileDir(Path));
    Stream := TFileStream.Create(Path, fmCreate);
    try
      Stream.WriteBuffer(ABytes[1], Length(ABytes));
    finally
      Stream.Free;
    end;
  end;

begin
  { Two empty import lists followed by the end of implementation. }
  Valid := 'PPU207' + StringOfChar(#0, 34) + #0#0#0#0#1#3#0#0#0#0#1#3#0#0#0#0#1#253;
  Put('z/rtl/system', Valid);
  Put('z/rtl/First', Valid);
  Put('z/rtl/Broken', Copy(Valid, 1, 40) + #255#255#255#255#1#3);
  Put('z/rtl/Future', 'PPU999' + Copy(Valid, 7, MaxInt));
  Put('z/library/Beta', Valid);
  Put('a/rtl/system', Valid);
  Put('a/rtl/Old', Valid);
end;

const
  AllUnknown = '  Beta,'#10'  Broken,'#10'  First,'#10'  Future,'#10'  Old,'#10'  Other,'#10#10'  Zulu';
  MetadataAbsent = '  Beta,'#10'  Broken,'#10'  First,'#10'  Future,'#10#10'  Old,'#10'  Other,'#10#10'  Zulu';

procedure TFormatOrder.Probe(const AMode, AExpected, AInvocations: string);
var
  R: TLwptResult;
  Env: TStringArray;
  Root, Source, Expected, Second, Tool: string;
begin
  Root := ExpandFileName(FRoot);
  WriteTextFile(FManifest, ReadBinaryFile(FManifest)
    + '[compiler]'#10'default = "project"'#10'[compiler.profiles.project]'#10
    + 'driver = "fpc"'#10'command = "' + StringReplace(StringReplace(ExpandFileName(ParamStr(0)),
      '\', '\\', [rfReplaceAll]), '"', '\"', [rfReplaceAll]) + '"'#10
    + 'args = ["--manifest-profile"]'#10);
  Source := 'program demo;'#10'uses Old, Broken, Beta, Zulu, Other, First, Future;'#10'begin end.'#10;
  Second := FRoot + '/src/second.pas';
  WriteTextFile(FSource, Source);
  WriteTextFile(Second, Source);
  WriteTextFile(FRoot + '/calls', '');
  Tool := UpperCase(ChangeFileExt(ExtractFileName(LwptBinaryPath), ''));
  Env := TStringArray.Create(Tool + '_FPC=' + ExpandFileName(ParamStr(0)),
    Tool + '_FPC_UNIT_PATHS=relative', 'ORIGIN_PROBE_ROOT=' + Root, 'ORIGIN_PROBE_MODE=' + AMode);
  R := RunLwpt(['format'], FRoot, Env);
  if R.ExitCode <> 0 then Fail(R.Stdout + R.Stderr);
  Expect<Boolean>(FileExists(FRoot + '/profile-invoked')).ToBe(False);
  Expect<string>(Trim(ReadBinaryFile(FRoot + '/calls'))).ToBe(AInvocations);
  if AExpected = '' then Expected := Source
  else Expected := 'program demo;'#10'uses'#10 + AExpected + ';'#10'begin end.'#10;
  Expect<string>(StringReplace(ReadBinaryFile(FSource), #13#10, #10, [rfReplaceAll])).ToBe(Expected);
  Expect<string>(ReadBinaryFile(Second)).ToBe(ReadBinaryFile(FSource));
end;

procedure TFormatOrder.TestCompilerProbe;
begin
  PrepareProbe;
  Configure('');
  Probe('ordinary', '', '');
  Configure('true'#10'group-uses = false');
  Probe('ordinary', StringReplace(AllUnknown, #10#10, #10, []), '');
  Configure('true');
  Probe('ordinary', '  First,'#10#10'  Beta,'#10'  Broken,'#10'  Future,'#10#10
    + '  Old,'#10'  Other,'#10#10'  Zulu', 'x');
end;

procedure TFormatOrder.TestProbeLimits;
begin
  PrepareProbe;
  Configure('true');
  Probe('overflow', AllUnknown, 'x');
  Configure('true');
  Probe('timeout', AllUnknown, 'x');
end;

procedure TFormatOrder.TestMetadataBudget;
var
  I: Integer;
begin
  PrepareProbe;
  if not FileExists(FRoot + '/z/rtl/first.ppu') then
  begin
    { Both creation orders must keep a case-ambiguous runtime unit with
      the library, even when only one spelling has readable imports. }
    WriteTextFile(FRoot + '/z/rtl/first.ppu', 'unreadable');
    Configure('true');
    Probe('ordinary', MetadataAbsent, 'x');
    Expect<Boolean>(RenameFile(FRoot + '/z/rtl/First.ppu', FRoot + '/save')).ToBe(True);
    Expect<Boolean>(RenameFile(FRoot + '/save', FRoot + '/z/rtl/First.ppu')).ToBe(True);
    Configure('true');
    Probe('ordinary', MetadataAbsent, 'x');
    Expect<Boolean>(DeleteFile(FRoot + '/z/rtl/first.ppu')).ToBe(True);
  end;
  for I := 1 to 4 do
    CreateSparseFile(FRoot + '/z/rtl/Large' + IntToStr(I) + '.ppu', 16 * 1024 * 1024);
  Configure('true');
  Probe('ordinary', MetadataAbsent, 'x');
  for I := 1 to 4 do
    Expect<Boolean>(RenameFile(FRoot + '/z/rtl/Large' + IntToStr(I) + '.ppu',
      FRoot + '/z/rtl/A' + IntToStr(5 - I) + '.ppu')).ToBe(True);
  Configure('true');
  Probe('ordinary', MetadataAbsent, 'x');
end;

procedure TFormatOrder.SetupTests;
begin
  Test('reordering changes initialization and binding only on opt-in', TestUsesOrder);
  Test('split parameters stay paired regardless of file selection', TestSplitRoutine);
  Test('invalid ordering settings fail before formatting', TestInvalidPolicy);
  Test('resolve all four groups independently of format selection', TestFourGroups);
  Test('group without sorting and leave annotated clauses intact', TestGroupingOnly);
  Test('missing compiler leaves unknown units with packages', TestMissingCompiler);
  Test('sorting can be flat', TestFlatSort);
  Test('escaped names use their identity and retain their spelling', TestEscapedNames);
  Test('one ordered host probe per grouped invocation with incomplete metadata', TestCompilerProbe);
  Test('compiler discovery bounds time and output', TestProbeLimits);
  Test('metadata exhaustion keeps the entire runtime in the library group', TestMetadataBudget);
end;

begin
  if GetEnvironmentVariable('ORIGIN_PROBE_ROOT') <> '' then ReportPaths;
  TestRunnerProgram.AddSuite(TFormatOrder.Create('uses order'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

{ Check the compiled meaning of authored uses order, including shadowed names. }
program FormatOrder.E2E.Test;

{$mode delphi}{$H+}

uses
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch;

type
  TFormatOrder = class(TTestSuite)
  private
    FRoot, FManifest, FSource: string;
    procedure Configure(const AValue: string);
    procedure CheckProgram(const AExpected: string);
  protected
    procedure BeforeEach; override;
  public
    procedure SetupTests; override;
    procedure TestUsesOrder;
    procedure TestInvalidPolicy;
    procedure TestFourGroups;
    procedure TestGroupingOnly;
    procedure TestMissingCompiler;
    procedure TestFlatSort;
    procedure CheckFormatted(const AUses, AExpected: string; const AHideCompiler: Boolean = False);
  end;

procedure TFormatOrder.Configure(const AValue: string);
var Settings: string;
begin
  Settings := '';
  if AValue <> '' then Settings := '[format]'#10'sort-uses = ' + AValue + #10;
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

procedure TFormatOrder.SetupTests;
begin
  Test('reordering changes initialization and binding only on opt-in', TestUsesOrder);
  Test('invalid ordering settings fail before formatting', TestInvalidPolicy);
  Test('resolve all four groups independently of format selection', TestFourGroups);
  Test('group without sorting and leave annotated clauses intact', TestGroupingOnly);
  Test('missing compiler leaves unknown units with packages', TestMissingCompiler);
  Test('sorting can be flat', TestFlatSort);
end;

begin
  TestRunnerProgram.AddSuite(TFormatOrder.Create('uses order'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

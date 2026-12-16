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
end;

procedure TFormatOrder.SetupTests;
begin
  Test('reordering changes initialization and binding only on opt-in', TestUsesOrder);
  Test('a quoted boolean fails before formatting', TestInvalidPolicy);
end;

begin
  TestRunnerProgram.AddSuite(TFormatOrder.Create('uses order'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

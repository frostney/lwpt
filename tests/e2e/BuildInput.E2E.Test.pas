{ BuildInput.E2E.Test — observe execution through a preserved-time edit. }
program BuildInput.E2E.Test;

{$mode delphi}{$H+}

uses
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch;

type
  TBuildInputs = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestRestore;
  end;

procedure TBuildInputs.TestRestore;
var
  Root, Name: string;

  procedure BuildAndRun(const AValue: string; const AHit: Boolean);
  var
    Run: TLwptResult;
    Text: string;
  begin
    WriteTextFile(Root + '/value.inc', AValue + #10);
    Expect<Integer>(FileSetDate(Root + '/value.inc',
      DateTimeToFileDate(EncodeDate(2024, 6, 1)))).ToBe(0);
    Run := RunLwpt(['build', '--verbose'], Root, [
      UpperCase(Name) + '_CACHE_DIR=' + ExtractFileDir(Root) + '/cache']);
    Expect<Integer>(Run.ExitCode).ToBe(0);
    Expect<Boolean>(Pos('cache hit:', Run.Stdout) > 0).ToBe(AHit);
    Expect<Integer>(RunChildCommand(Root, ExpectedExe(Root + '/build/app'),
      [], Text)).ToBe(0);
    Expect<string>(Trim(Text)).ToBe(AValue);
  end;

begin
  SetLwptBinaryPath(ExpandFileName('build/lwpt'));
  Name := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  Root := CreateScratchRoot('build-input') + '/demo';
  WriteTextFile(Root + '/' + Name + '.toml',
    '[package]'#10'name = "demo"'#10'version = "1.0.0"'#10
    + 'units = ["src"]'#10'[build]'#10
    + 'app = { source = "src/app.pas", output = "build/app" }'#10);
  WriteTextFile(Root + '/src/app.pas',
    'program app; begin WriteLn({$I value.inc}); end.'#10);
  BuildAndRun('1', False);
  BuildAndRun('2', False);
  BuildAndRun('1', True);
end;

procedure TBuildInputs.SetupTests;
begin
  Test('restoring a root include finds only the matching result', TestRestore);
end;

begin
  TestRunnerProgram.AddSuite(TBuildInputs.Create('build inputs'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

{ InstantFPC.E2E.Test — run tasks own their transient script caches. }
program InstantFPC.E2E.Test;

{$mode delphi}{$H+}

uses
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.Scratch;

type
  TInstantFPCTests = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestInstantFPCCacheOwnership;
  end;

procedure TInstantFPCTests.TestInstantFPCCacheOwnership;
var
  FScratch, Shared, First, Second: string;
  R: TLwptResult;
begin
  SetLwptBinaryPath(ExpandFileName('build/lwpt'));
  FScratch := CreateScratchRoot('instantfpc');
  WriteTextFile(FScratch + '/lwpt.toml',
    '[package]'#10'name = "instant"'#10'version = "1.0.0"'#10
    + '[first]'#10
    + 'command = "instantfpc"'#10
    + 'args = ["scripts/stamp.pas", "a", "0"]'#10
    + '[second]'#10
    + 'command = "instantfpc"'#10
    + 'args = ["scripts/stamp.pas", "b", "7"]'#10);
  Shared := FScratch + '/shared-cache';
  ForceDirectories(Shared);
  WriteTextFile(Shared + '/stamp.pas', 'keep');
  WriteTextFile(FScratch + '/scripts/stamp.pas',
    'program stamp; uses SysUtils; var F: Text; begin'#10
    + '  Assign(F, ParamStr(1)); Rewrite(F);'#10
    + '  WriteLn(F, GetEnvironmentVariable(''INSTANTFPCCACHE'')); Close(F);'#10
    + '  Halt(StrToInt(ParamStr(2)));'#10
    + 'end.'#10);

  R := RunLwpt(['run', 'first'], FScratch, ['INSTANTFPCCACHE=' + Shared]);
  Expect<Integer>(R.ExitCode).ToBe(0);
  First := Trim(ReadBinaryFile(FScratch + '/a'));
  Expect<Boolean>((First <> '') and (First <> Shared)).ToBe(True);
  Expect<Boolean>(DirectoryExists(First)).ToBe(False);

  R := RunLwpt(['run', 'second', '--silent'], FScratch,
    ['INSTANTFPCCACHE=' + Shared]);
  Expect<Integer>(R.ExitCode).ToBe(7);
  Second := Trim(ReadBinaryFile(FScratch + '/b'));
  Expect<Boolean>((Second <> '') and (Second <> First)).ToBe(True);
  Expect<Boolean>(DirectoryExists(Second)).ToBe(False);
  Expect<string>(Trim(ReadBinaryFile(Shared + '/stamp.pas'))).ToBe('keep');
end;

procedure TInstantFPCTests.SetupTests;
begin
  Test('run tasks own separate caches through success and failure',
    TestInstantFPCCacheOwnership);
end;

begin
  TestRunnerProgram.AddSuite(TInstantFPCTests.Create('InstantFPC tasks'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

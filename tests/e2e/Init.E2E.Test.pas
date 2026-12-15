{ Run the starter as a user would, with no access to the implementation. }
program Init.E2E.Test;

{$mode delphi}{$H+}

uses
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch;

type
  TLWPTInitE2E = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestExistingSource;
  end;

procedure TLWPTInitE2E.TestExistingSource;
var
  Root, Entry, Original, Output: string;
  Run: TLwptResult;
begin
  Root := CreateScratchRoot('starter') + '/hello';
  Entry := Root + '/source/hello.pas';
  WriteTextFile(Entry, 'program existing; begin end.');
  Original := ReadBinaryFile(Entry);
  Run := RunLwpt(['init', '--yes'], Root);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<string>(ReadBinaryFile(Entry)).ToBe(Original);
  Run := RunLwpt(['init', '--yes', '--force'], Root);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Run := RunLwpt(['install'], Root);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Run := RunLwpt(['build'], Root);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Expect<Integer>(RunChildCommand(Root, ExpectedExe(Root + '/build/hello'),
    [], Output)).ToBe(0);
  Expect<string>(Trim(Output)).ToBe('hello from hello');
end;

procedure TLWPTInitE2E.SetupTests;
begin
  Test('an explicit overwrite creates a runnable starter', TestExistingSource);
end;

begin
  TestRunnerProgram.AddSuite(TLWPTInitE2E.Create('init'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

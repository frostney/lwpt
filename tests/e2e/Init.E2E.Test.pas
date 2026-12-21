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
    procedure TestAdoptProgram;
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

procedure TLWPTInitE2E.TestAdoptProgram;

  procedure Check(const ASource, AName: string);
  var
    Root, Entry, Output, Original: string;
    Run: TLwptResult;
  begin
    Root := CreateScratchRoot('from-program') + '/demo';
    Entry := Root + '/' + ASource;
    WriteTextFile(Entry, 'program Example.Pascal.External; begin WriteLn(''original''); end.');
    Original := ReadBinaryFile(Entry);
    Run := RunLwpt(['init', '--from', ASource], Root);
    if Run.ExitCode <> 0 then Fail(Run.Stderr);
    Run := RunLwpt(['install'], Root);
    Expect<Integer>(Run.ExitCode).ToBe(0);
    Run := RunLwpt(['build', AName], Root);
    if Run.ExitCode <> 0 then Fail(Run.Stdout + Run.Stderr);
    Expect<Integer>(RunChildCommand(Root, ExpectedExe(Root + '/build/' + AName),
      [], Output)).ToBe(0);
    Expect<string>(Trim(Output)).ToBe('original');
    Expect<string>(ReadBinaryFile(Entry)).ToBe(Original);
  end;

begin
  Check('src/main.pas', 'main');
  Check('src/demo{v2}.pas', 'app');
  Check('./@demo.pas', 'app');
  Check('./-demo.pas', 'app');
  Check('source/cli.pp', 'cli');
  Check('sample.lpr', 'sample');
  Check('path with spaces/my tool.dpr', 'app');
end;

procedure TLWPTInitE2E.SetupTests;
begin
  Test('an explicit overwrite creates a runnable starter', TestExistingSource);
  Test('init --from builds and runs the original program', TestAdoptProgram);
end;

begin
  TestRunnerProgram.AddSuite(TLWPTInitE2E.Create('init'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

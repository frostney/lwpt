{ Check the file that a CI consumer uses to rerun failed programs. }
program TestReport.E2E.Test;

{$mode delphi}{$H+}

uses
  SysUtils,

  fpjson,
  jsonparser,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.Scratch;

type
  TLWPTTestReports = class(TTestSuite)
  private
    FRoot, FManifest, FPath, FTool: string;
    FDocument: TJSONData;
    procedure CheckReport(const ARun: TLwptResult; const AExitCode: Integer);
    procedure CheckJob(const AIndex: Integer; const APath, AStatus: string);
  public
    procedure BeforeEach; override;
    procedure AfterEach; override;
    procedure SetupTests; override;
    procedure TestFailures;
    procedure TestHooks;
    procedure TestVoided;
    procedure TestPublication;
    procedure TestSelection;
  end;

const
  Project = '[package]'#10'name = "results"'#10'version = "1.0.0"'#10
    + 'units = ["src"]'#10;
  First = 'src/A.Test.pas';
  Second = 'src/B.Test.pas';
  Third = 'src/C.Test.pas';
  Good = 'program Good; begin end.';
  Report = 'out/test results.json';

procedure TLWPTTestReports.BeforeEach;
var
  Run: TLwptResult;
begin
  FTool := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  FRoot := CreateScratchRoot('reports');
  FPath := FRoot + '/' + Report;
  FManifest := FRoot + '/' + FTool + '.toml';
  WriteTextFile(FManifest, Project);
  WriteTextFile(FRoot + '/' + First, Good);
  WriteTextFile(FRoot + '/' + Second, Good);
  Run := RunLwpt(['install'], FRoot);
  if Run.ExitCode <> 0 then Fail(Run.Stdout + Run.Stderr);
end;

procedure TLWPTTestReports.AfterEach;
begin
  FreeAndNil(FDocument);
  RecursiveDelete(FRoot);
end;

procedure TLWPTTestReports.CheckReport(const ARun: TLwptResult;
  const AExitCode: Integer);
begin
  if (ARun.ExitCode <> AExitCode) or not FileExists(FPath) then
    Fail(ARun.Stdout + ARun.Stderr);
  FreeAndNil(FDocument);
  FDocument := GetJSON(ReadBinaryFile(FPath));
  Expect<string>(FDocument.GetPath('schema').AsString).ToBe(FTool + '.test-report');
  Expect<Integer>(FDocument.GetPath('version').AsInteger).ToBe(1);
  Expect<Integer>(FDocument.GetPath('exitCode').AsInteger).ToBe(AExitCode);
end;

procedure TLWPTTestReports.CheckJob(const AIndex: Integer;
  const APath, AStatus: string);
var
  Item: TJSONData;
begin
  Item := FDocument.GetPath('jobs').Items[AIndex];
  Expect<string>(Item.GetPath('path').AsString).ToBe(APath);
  Expect<string>(Item.GetPath('status').AsString).ToBe(AStatus);
end;

procedure TLWPTTestReports.TestFailures;
var
  Run: TLwptResult;
  Log: string;
begin
  WriteTextFile(FRoot + '/' + First,
    'program Fake; begin WriteLn(''FAIL src/B.Test.pas (exit 99)''); Halt(17); end.');
  WriteTextFile(FRoot + '/' + Third, 'broken');
  Run := RunLwpt(['test', '--jobs=2', '--bail=0', '--report', Report], FRoot);
  CheckReport(Run, 1);
  Expect<Boolean>(Pos('summary:', Run.Stdout + Run.Stderr) > 0).ToBe(True);
  Expect<string>(FDocument.GetPath('status').AsString).ToBe('failed');
  Expect<Boolean>(FDocument.GetPath('commandError').IsNull).ToBe(True);
  CheckJob(0, First, 'run-failed');
  CheckJob(1, Second, 'passed');
  CheckJob(2, Third, 'compile-failed');
  Expect<Integer>(FDocument.GetPath('jobs[0].exitCode').AsInteger).ToBe(17);
  Expect<Integer>(FDocument.GetPath('jobs[1].exitCode').AsInteger).ToBe(0);
  Log := FDocument.GetPath('jobs[0].log').AsString;
  Expect<Boolean>(FileExists(FRoot + '/' + Log)).ToBe(True);
  Expect<Integer>(FDocument.GetPath('failedPaths').Count).ToBe(2);
  Expect<string>(FDocument.GetPath('failedPaths[0]').AsString).ToBe(First);
  Expect<string>(FDocument.GetPath('failedPaths[1]').AsString).ToBe(Third);

  Run := RunLwpt(['test', '--jobs=1', '--bail=1', '--report', Report], FRoot);
  CheckReport(Run, 1);
  CheckJob(1, Second, 'cancelled');
  CheckJob(2, Third, 'cancelled');
  Expect<Boolean>(FDocument.GetPath('jobs[2].exitCode').IsNull).ToBe(True);
  Expect<Boolean>(FDocument.GetPath('jobs[2].log').IsNull).ToBe(True);
  Expect<Integer>(FDocument.GetPath('failedPaths').Count).ToBe(1);
end;

procedure TLWPTTestReports.TestHooks;
var
  Run: TLwptResult;

  procedure FailHook(const AStage, AStatus: string);
  begin
    WriteTextFile(FManifest, Project + '[' + AStage + ']'#10
      + 'reject = "missing-test-report-command"'#10);
    Run := RunLwpt(['test', '--silent', '--report', Report], FRoot);
    CheckReport(Run, 1);
    Expect<string>(FDocument.GetPath('status').AsString).ToBe('failed');
    Expect<string>(FDocument.GetPath('commandError').AsString).ToBe(AStage);
    Expect<Integer>(FDocument.GetPath('failedPaths').Count).ToBe(0);
    CheckJob(0, First, AStatus);
    CheckJob(1, Second, AStatus);
  end;

begin
  FailHook('posttest', 'passed');
  FailHook('pretest', 'not-run');
  WriteTextFile(FManifest, 'invalid');
  Run := RunLwpt(['test', '--report', Report], FRoot);
  CheckReport(Run, 1);
  Expect<string>(FDocument.GetPath('commandError').AsString).ToBe('manifest');
  Expect<Integer>(FDocument.GetPath('jobs').Count).ToBe(0);
end;

procedure TLWPTTestReports.TestVoided;
var
  Run: TLwptResult;
begin
  WriteTextFile(FRoot + '/' + First,
    'program Edit; var f: Text; begin Assign(f, ''src/B.Test.pas''); '
    + 'Rewrite(f); WriteLn(f, ''edited''); Close(f); end.');
  Run := RunLwpt(['test', '--jobs=1', '--report', Report], FRoot);
  CheckReport(Run, 1);
  Expect<string>(FDocument.GetPath('status').AsString).ToBe('void');
  Expect<Boolean>(FDocument.GetPath('voidedInput').AsString <> '').ToBe(True);
  Expect<Integer>(FDocument.GetPath('failedPaths').Count).ToBe(0);
  CheckJob(1, Second, 'void');
end;

procedure TLWPTTestReports.TestPublication;
var
  Run: TLwptResult;
  Before: string;
begin
  Run := RunLwpt(['test', '--report', Report, Second], FRoot);
  CheckReport(Run, 0);
  Expect<string>(FDocument.GetPath('status').AsString).ToBe('passed');
  Expect<Integer>(FDocument.GetPath('jobs').Count).ToBe(1);
  CheckJob(0, Second, 'passed');
  Before := ReadBinaryFile(FPath);
  Run := RunLwpt(['test', '--list', '--report', Report], FRoot);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Run := RunLwpt(['test', '--inventory', '--report', Report], FRoot);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<string>(ReadBinaryFile(FPath)).ToBe(Before);
  Before := ReadBinaryFile(FRoot + '/' + Second);
  Run := RunLwpt(['test', '--report', Second], FRoot);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<string>(ReadBinaryFile(FRoot + '/' + Second)).ToBe(Before);
end;

procedure TLWPTTestReports.TestSelection;
var
  Run: TLwptResult;
begin
  Run := RunLwpt(['test', '--report', Report, 'missing.Test.pas'], FRoot);
  CheckReport(Run, 1);
  Expect<string>(FDocument.GetPath('commandError').AsString).ToBe('selection');
  Expect<Integer>(FDocument.GetPath('jobs').Count).ToBe(0);
  Expect<Integer>(FDocument.GetPath('failedPaths').Count).ToBe(0);
  {$IFDEF LINUX}
  WriteTextFile(FRoot + '/src/bad' + AnsiChar($FF) + '.Test.pas', 'bytes');
  Run := RunLwpt(['test', '--report', Report], FRoot);
  CheckReport(Run, 1);
  Expect<string>(FDocument.GetPath('commandError').AsString).ToBe('selection');
  Expect<Boolean>(Pos('UTF-8', Run.Stderr) > 0).ToBe(True);
  {$ENDIF}
end;

procedure TLWPTTestReports.SetupTests;
begin
  Test('reports real failures and cancellation in discovery order', TestFailures);
  Test('reports hook and manifest errors separately', TestHooks);
  Test('withholds rerun paths when inputs changed', TestVoided);
  Test('records selection errors without inventing failures', TestSelection);
  Test('publishes only on valid requests and preserves unrelated files', TestPublication);
end;

begin
  TestRunnerProgram.AddSuite(TLWPTTestReports.Create('test --report'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

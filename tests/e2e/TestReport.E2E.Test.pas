{ Check the file that a CI consumer uses to rerun failed programs. }
program TestReport.E2E.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ELSE}
  Process,
  Windows,
  {$ENDIF}
  SysUtils,

  fpjson,
  jsonparser,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  {$IFDEF MSWINDOWS}
  Tests.ProcessSupport,
  {$ENDIF}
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
    procedure TestReservedPaths;
    procedure TestUnicodeSelection;
    procedure TestReplacement;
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
  Run := RunLwpt(['test', '--jobs=2', '--bail=0', '--report', Report], FRoot,
    [UpperCase(FTool) + '_SESSION_DIR=' + FRoot + '/sessions']);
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
  Expect<Boolean>(Log <> '').ToBe(True);
  if (ExtractFileDrive(Log) = '') and not (Log[1] in ['/', '\']) then
    Log := FRoot + '/' + Log;
  Expect<Boolean>(FileExists(Log)).ToBe(True);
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
  WriteTextFile(FRoot + '/' + First, 'program Bad; begin Halt(17); end.');
  Run := RunLwpt(['test', '--bail=0', '--report', Report], FRoot);
  CheckReport(Run, 1);
  Expect<string>(FDocument.GetPath('commandError').AsString).ToBe('posttest');
  CheckJob(0, First, 'run-failed');
  Expect<string>(FDocument.GetPath('failedPaths[0]').AsString).ToBe(First);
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
  WriteTextFile(FRoot + '/' + First, 'program Bad; begin Halt(17); end.');
  WriteTextFile(FRoot + '/' + Third, Good);
  WriteTextFile(FRoot + '/' + Second,
    'program Edit; var f: Text; begin Assign(f, ''src/C.Test.pas''); '
    + 'Rewrite(f); WriteLn(f, ''edited''); Close(f); end.');
  Run := RunLwpt(['test', '--jobs=1', '--bail=0', '--report', Report], FRoot);
  CheckReport(Run, 1);
  Expect<string>(FDocument.GetPath('status').AsString).ToBe('void');
  Expect<string>(FDocument.GetPath('voidedInput').AsString).ToBe(Third);
  Expect<Integer>(FDocument.GetPath('failedPaths').Count).ToBe(0);
  CheckJob(0, First, 'run-failed');
  CheckJob(2, Third, 'void');
  {$IFDEF UNIX}
  WriteTextFile(FRoot + '/' + Third, Good);
  WriteTextFile(FRoot + '/' + Second,
    'program Edit; var f: Text; begin Assign(f, ''x\y.inc''); '
    + 'Rewrite(f); WriteLn(f, ''edited''); Close(f); end.');
  Run := RunLwpt(['test', '--jobs=1', '--report', Report, Second, Third], FRoot);
  Expect<Integer>(FpUnlink(PChar(FRoot + '/x\y.inc'))).ToBe(0);
  CheckReport(Run, 1);
  Expect<string>(FDocument.GetPath('voidedInput').AsString).ToBe('x\y.inc');
  {$IFDEF LINUX}
  WriteTextFile(FRoot + '/' + Second,
    'program Edit; var f: Text; begin Assign(f, ''x''#255''.inc''); '
    + 'Rewrite(f); WriteLn(f, ''edited''); Close(f); end.');
  Run := RunLwpt(['test', '--jobs=1', '--report', Report, Second, Third], FRoot);
  Expect<Integer>(FpUnlink(PChar(FRoot + '/x'#255'.inc'))).ToBe(0);
  CheckReport(Run, 1);
  Expect<string>(FDocument.GetPath('voidedInput').AsString).ToBe('x\xff.inc');
  {$ENDIF}
  {$ENDIF}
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
  WriteTextFile(FRoot + '/bad-sessions', 'ordinary file');
  Run := RunLwpt(['test', '--report', Report, First], FRoot,
    [UpperCase(FTool) + '_SESSION_DIR=' + FRoot + '/bad-sessions']);
  CheckReport(Run, 1);
  Expect<string>(FDocument.GetPath('commandError').AsString).ToBe('setup');
  Expect<string>(Trim(ReadBinaryFile(FRoot + '/bad-sessions'))).ToBe('ordinary file');
  Before := ReadBinaryFile(FRoot + '/' + Second);
  Run := RunLwpt(['test', '--report', Second], FRoot);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<string>(ReadBinaryFile(FRoot + '/' + Second)).ToBe(Before);
end;

procedure TLWPTTestReports.TestUnicodeSelection;
var
  Run: TLwptResult;
  {$IFDEF UNIX}
  Name: string;
  {$ELSE}
  WideName: UnicodeString;
  Handle: THandle;
  {$ENDIF}
begin
  {$IFDEF UNIX}
  { A three-byte character straddles the log stem byte budget. }
  Name := 'src/' + StringOfChar('a', 15) + #$E7#$8C#$AB'.Test.pas';
  WriteTextFile(FRoot + '/' + Name, Good);
  Run := RunLwpt(['test', '--report', Report, Name], FRoot);
  CheckReport(Run, 0);
  { fpjson.AsString may transcode to the host ANSI page. Compare the
    filename bytes in the serialized UTF-8 document itself. }
  Expect<Boolean>(Pos('"path":"' + Name + '"', ReadBinaryFile(FPath)) > 0).ToBe(True);
  Expect<string>(FDocument.GetPath('jobs[0].status').AsString).ToBe('passed');
  Expect<Boolean>(not FDocument.GetPath('jobs[0].log').IsNull).ToBe(True);
  {$ELSE}
  WideName := UnicodeString(FRoot) + '\src\extra' + WideChar($732B)
    + WideChar($0442) + '.Test.pas';
  Handle := CreateFileW(PWideChar(WideName), GENERIC_WRITE, 0, nil,
    CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, 0);
  if Handle = INVALID_HANDLE_VALUE then Fail('cannot create Unicode test name');
  CloseHandle(Handle);
  try
    Run := RunLwpt(['test', '--report', Report, First], FRoot);
    CheckReport(Run, 0);
    CheckJob(0, First, 'passed');
    WriteTextFile(FRoot + '/.gitignore', 'src/extra*'#10);
    Run := RunLwpt(['test', '--report', Report], FRoot);
    CheckReport(Run, 0);
    Expect<Integer>(FDocument.GetPath('jobs').Count).ToBe(2);
  finally
    DeleteFileW(PWideChar(WideName));
  end;
  {$ENDIF}
end;

procedure TLWPTTestReports.TestReservedPaths;
var
  Run: TLwptResult;
  Target, Alias: string;
  {$IFDEF MSWINDOWS}
  Proc: TProcess;
  {$ENDIF}

  procedure Reject(const APath: string);
  var
    Run: TLwptResult;
  begin
    Expect<Boolean>(FileExists(FRoot + '/' + APath)).ToBe(False);
    Run := RunLwpt(['test', '--report', APath], FRoot);
    Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
    Expect<Boolean>(Pos('--report', Run.Stderr) > 0).ToBe(True);
    Expect<Boolean>(FileExists(FRoot + '/' + APath)).ToBe(False);
  end;

begin
  DeleteFile(FRoot + '/' + FTool + '.lock');
  DeleteFile(FRoot + '/' + FTool + '.cfg');
  Reject(FTool + '.lock');
  Reject(FTool + '.cfg');
  Reject('.' + FTool + '/install.lock');
  WriteTextFile(FManifest, Project + '[' + FTool + ']'#10
    + 'modules-dir = "~/vendor"'#10'archives-dir = "~/archives"'#10
    + 'tmp-dir = "~/tmp"'#10'cfg-file = "~/project.cfg"'#10);
  Run := RunLwpt(['test', '--report', 'home/vendor/result.json'], FRoot,
    ['HOME=' + FRoot + '/home']);
  Expect<Boolean>(Pos('--report', Run.Stderr) > 0).ToBe(True);
  Expect<Boolean>(FileExists(FRoot + '/home/vendor/result.json')).ToBe(False);
  WriteTextFile(FManifest, Project + '[' + FTool + ']'#10
    + 'modules-dir = "vendor"'#10'archives-dir = "archives"'#10
    + 'tmp-dir = "tmp"'#10'cfg-file = "project.cfg"'#10);
  Reject('vendor/report.json');
  Reject('archives/report.json');
  Reject('tmp/report.json');
  Reject('project.cfg');
  Reject('.' + FTool + '/modules/other');
  Target := FRoot + '/vendor/pkg/src';
  ForceDirectories(Target);
  Alias := FRoot + '/alias';
  {$IFDEF UNIX}
  Expect<Integer>(FpSymlink(PChar(Target), PChar(Alias))).ToBe(0);
  {$ELSE}
  Proc := TProcess.Create(nil);
  try
    Proc.Executable := SysUtils.GetEnvironmentVariable('COMSPEC');
    if Proc.Executable = '' then Proc.Executable := 'cmd.exe';
    Proc.Parameters.Add('/C');
    Proc.Parameters.Add('mklink /J "' + StringReplace(Alias, '/', PathDelim, [rfReplaceAll])
      + '" "' + StringReplace(Target, '/', PathDelim, [rfReplaceAll]) + '"');
    Proc.Execute;
    Expect<Integer>(FinishChild(Proc, CHILD_COMPLETION_TIMEOUT_MILLISECONDS,
      'mklink')).ToBe(0);
  finally
    Proc.Free;
  end;
  {$ENDIF}
  Reject('alias/missing/report.json');
  Expect<Boolean>(DirectoryExists(Target + '/missing')).ToBe(False);
  WriteTextFile(FManifest, Project + '[' + FTool + ']'#10
    + 'modules-dir = "vendor"'#10'cfg-file = "project.cfg"'#10
    + '[test]'#10'bail = -1'#10);
  Reject('vendor/failed.json');
  Reject('project.cfg');
  Reject('alias/error.json');
  Run := RunLwpt(['test', '--report', Report], FRoot);
  CheckReport(Run, 1);
  Expect<string>(FDocument.GetPath('commandError').AsString).ToBe('manifest');
end;

procedure TLWPTTestReports.TestReplacement;
var
  Prefix: string;
  Run: TLwptResult;

  procedure Preserve(const AText: string);
  var
    Original: string;
  begin
    WriteTextFile(FPath, AText);
    Original := ReadBinaryFile(FPath);
    Run := RunLwpt(['test', '--report', Report, First], FRoot);
    Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
    Expect<string>(ReadBinaryFile(FPath)).ToBe(Original);
  end;

begin
  ForceDirectories(ExtractFileDir(FPath));
  Prefix := '{"schema":"' + FTool + '.test-report","version":';
  Preserve(Prefix + '1,');
  Preserve(Prefix + '1,"notes":"keep"}'#10);
  Preserve(Prefix + '2,"jobs":[]}'#10);
  DeleteFile(FPath);
  WriteTextFile(FRoot + '/' + First,
    'program Late; var f: Text; begin Assign(f, ''' + Report + '''); '
    + 'Rewrite(f); Write(f, ''late arrival''); Close(f); end.');
  Run := RunLwpt(['test', '--report', Report, First], FRoot);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<string>(ReadBinaryFile(FPath)).ToBe('late arrival');
  DeleteFile(FPath);
  WriteTextFile(FRoot + '/' + First, Good);
  CheckReport(RunLwpt(['test', '--report', Report, First], FRoot), 0);
  WriteTextFile(FRoot + '/' + First,
    'program Edit; var f: Text; begin Assign(f, ''' + Report + '''); '
    + 'Rewrite(f); Write(f, ''user edit''); Close(f); end.');
  Run := RunLwpt(['test', '--report', Report, First], FRoot);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<string>(ReadBinaryFile(FPath)).ToBe('user edit');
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
  {$IFDEF UNIX}
  { Force the staging-path budget failure before any compiler launches. }
  Run := RunLwpt(['test', '--report', Report, First], FRoot,
    [UpperCase(FTool) + '_SESSION_DIR=' + FRoot + '/' + StringOfChar('s', 185)]);
  CheckReport(Run, 1);
  CheckJob(0, First, 'compile-failed');
  Expect<Boolean>(FDocument.GetPath('jobs[0].exitCode').IsNull).ToBe(True);
  {$ENDIF}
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
  Test('reporting preserves Unicode selection and log references', TestUnicodeSelection);
  Test('reports real failures and cancellation in discovery order', TestFailures);
  Test('reports hook and manifest errors separately', TestHooks);
  Test('withholds rerun paths when inputs changed', TestVoided);
  Test('records selection errors without inventing failures', TestSelection);
  Test('protects default and redirected toolkit files', TestReservedPaths);
  Test('preserves incomplete, unrelated and newly arrived files', TestReplacement);
  Test('publishes only on valid requests and preserves unrelated files', TestPublication);
end;

begin
  TestRunnerProgram.AddSuite(TLWPTTestReports.Create('test --report'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

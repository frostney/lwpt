{ Run a published program through the public CLI. A postbuild hook can
  supersede a graph output while LWPT has released the publication lock. }
program BuildRun.E2E.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ELSE}
  Windows,
  Process,
  Tests.ProcessSupport,
  {$ENDIF}
  Classes,
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.Scratch;

type
  TLWPTBuildRun = class(TTestSuite)
  private
    FRoot, FManifest, FTool: string;
    procedure Install(const ABuild: string);
    procedure NoLaunch(const ARun: TLwptResult);
  public
    procedure BeforeEach; override;
    procedure AfterEach; override;
    procedure SetupTests; override;
    procedure TestArguments;
    procedure TestEmptyAndTabArguments;
    procedure TestSingleAndSilent;
    procedure TestDefaultEntry;
    procedure TestInvalidSelection;
    procedure TestBuildFailure;
    procedure TestReplacedOutput;
  end;

const
  Project = '[package]'#10'name = "demo"'#10'version = "1.0.0"'#10
    + 'units = ["src"]'#10'[build]'#10;
  SingleEntry = 'app = { source = "src/main.pas", output = "build/public" }'#10;
  Graph = 'tools = { source = "src/tools.pas", output = "build/tools" }'#10
    + 'app = { source = "src/main.pas", output = "build/public", depends = ["tools"] }'#10;
  ProgramText = 'program Demo;'#10'{$mode delphi}{$H+}'#10
    + 'uses SysUtils; var Marker: Text; i: Integer; begin'#10
    + '  Assign(Marker, ''ran.txt''); Rewrite(Marker);'#10
    + '  WriteLn(Marker, ExpandFileName(ParamStr(0))); Close(Marker);'#10
    + '  WriteLn(''child stdout: '', GetEnvironmentVariable(''RUN_SENTINEL''));'#10
    + '  for i := 1 to ParamCount do WriteLn(i, ''=['', ParamStr(i), '']'');'#10
    + '  WriteLn(StdErr, ''child stderr'');'#10
    + '  if ParamStr(1) = ''--fail'' then Halt(23);'#10
    + '  if ParamStr(1) = ''--127'' then Halt(127);'#10
    + '  if ParamStr(1) = ''--259'' then Halt(259);'#10
    + 'end.'#10;

procedure TLWPTBuildRun.BeforeEach;
begin
  FTool := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  FRoot := CreateScratchRoot('buildrun') + '/project with spaces';
  FManifest := FRoot + '/' + FTool + '.toml';
  WriteTextFile(FRoot + '/src/main.pas', ProgramText);
  WriteTextFile(FRoot + '/src/tools.pas',
    'program Tool; begin WriteLn(''tool executed''); Halt(87); end.');
end;

procedure TLWPTBuildRun.AfterEach;
begin
  RecursiveDelete(ExtractFileDir(FRoot));
end;

procedure TLWPTBuildRun.Install(const ABuild: string);
var
  Run: TLwptResult;
begin
  WriteTextFile(FManifest, Project + ABuild);
  Run := RunLwpt(['install'], FRoot);
  if Run.ExitCode <> 0 then Fail(Run.Stdout + Run.Stderr);
end;

procedure TLWPTBuildRun.NoLaunch(const ARun: TLwptResult);
begin
  Expect<Boolean>(ARun.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(FileExists(FRoot + '/ran.txt')).ToBe(False);
  Expect<Integer>(Pos('tool executed', ARun.Stdout + ARun.Stderr)).ToBe(0);
end;

procedure TLWPTBuildRun.TestArguments;
var
  Run: TLwptResult;
begin
  Install(Graph);
  Run := RunLwpt(['build', 'app', '--run', '--', '--port', '8080',
    'two words', '--', '--silent', '--help'], FRoot, ['RUN_SENTINEL=from parent']);
  if Run.ExitCode <> 0 then Fail(Run.Stdout + Run.Stderr);
  Expect<Boolean>(FileExists(ExpectedExe(FRoot + '/build/tools'))).ToBe(True);
  Expect<string>(Trim(ReadBinaryFile(FRoot + '/ran.txt'))).ToBe(
    ExpandFileName(ExpectedExe(FRoot + '/build/public')));
  Expect<Boolean>(Pos('child stdout: from parent', Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('child stderr', Run.Stderr) > 0).ToBe(True);
  Expect<Boolean>(Pos('1=[--port]', Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('2=[8080]', Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('3=[two words]', Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('4=[--]', Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('5=[--silent]', Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('6=[--help]', Run.Stdout) > 0).ToBe(True);
  Expect<Integer>(Pos('tool executed', Run.Stdout)).ToBe(0);
end;

{$IFDEF MSWINDOWS}
procedure CheckWideArgument(const ARoot: string);
var
  Child: TProcess;
  Value: UnicodeString;
  Bytes: RawByteString;
  Entry, Stdout, Stderr: string;
  Code: Integer;
begin
  WriteTextFile(ARoot + '/src/main.pas',
    'program Wide; uses Windows; var v: UnicodeString; '#10
    + 'b: array[0..63] of WideChar; begin '#10
    + 'v := UnicodeString(''value '') + WideChar($D83D) + WideChar($DE89);'#10
    + 'if Pos(v, UnicodeString(GetCommandLineW)) = 0 then Halt(41);'#10
    + 'if GetEnvironmentVariableW(''RUN_WIDE_VALUE'', @b[0], 64) = 0 then Halt(42);'#10
    + 'if UnicodeString(PWideChar(@b[0])) <> v then Halt(43); end.'#10);
  Value := UnicodeString('value ') + WideChar($D83D) + WideChar($DE89);
  Child := TProcess.Create(nil);
  try
    Child.CurrentDirectory := ARoot;
    Child.Options := [poUsePipes];
    Bytes := UTF8Encode('"' + UnicodeString(LwptBinaryPath)
      + '" build --run -- "' + Value + '"');
    {$PUSH}
    {$WARN SYMBOL_DEPRECATED OFF}
    Child.CommandLine := Bytes;
    {$POP}
    Bytes := UTF8Encode('RUN_WIDE_VALUE=' + Value);
    Entry := Bytes;
    ConfigureLwptChildEnvironment(Child, [Entry]);
    ExecuteOwnedChild(Child);
    Code := FinishChild(Child, Stdout, Stderr, 30000, 'wide arguments');
    if Code <> 0 then
      raise Exception.CreateFmt('wide argument child exited %d %s', [Code, Stdout + Stderr]);
  finally
    Child.Free;
  end;
end;
{$ENDIF}

procedure TLWPTBuildRun.TestEmptyAndTabArguments;
var
  Run: TLwptResult;
begin
  Install(SingleEntry);
  {$IFDEF UNIX}
  Run := RunLwptRelay(FRoot);
  {$ELSE}
  { TProcess passes these quotes through to the Windows command line. }
  Run := RunLwpt(['build', '--run', '--', '""', '"one'#9'two"', 'after'], FRoot);
  {$ENDIF}
  if Run.ExitCode <> 0 then Fail(Run.Stdout + Run.Stderr);
  Expect<Boolean>(Pos('1=[]', Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('2=[one'#9'two]', Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('3=[after]', Run.Stdout) > 0).ToBe(True);
  {$IFDEF MSWINDOWS}
  CheckWideArgument(FRoot);
  {$ENDIF}
end;

{ The one entry of a plain build is the program, wherever it stands and
  whatever it needs. }
procedure TLWPTBuildRun.TestDefaultEntry;
var
  Run: TLwptResult;
begin
  Install(StringReplace(Graph, 'output = "build/tools"',
    'output = "build/tools", default = false', []));
  Run := RunLwpt(['build', '--run'], FRoot);
  if Run.ExitCode <> 0 then Fail(Run.Stdout + Run.Stderr);
  Expect<string>(Trim(ReadBinaryFile(FRoot + '/ran.txt'))).ToBe(
    ExpandFileName(ExpectedExe(FRoot + '/build/public')));
  Expect<Boolean>(FileExists(ExpectedExe(FRoot + '/build/tools'))).ToBe(True);
  SysUtils.DeleteFile(FRoot + '/ran.txt');
  Install('app = { source = "src/main.pas", default = false }'#10);
  Run := RunLwpt(['build', '--run'], FRoot);
  NoLaunch(Run);
  Expect<Boolean>(Pos('--run needs exactly one build entry', Run.Stderr) > 0).ToBe(True);
end;

procedure TLWPTBuildRun.TestSingleAndSilent;
var
  Run: TLwptResult;
begin
  Install(SingleEntry);
  Run := RunLwpt(['build', '--run', '--silent'], FRoot);
  if Run.ExitCode <> 0 then Fail(Run.Stdout + Run.Stderr);
  Expect<Boolean>(FileExists(FRoot + '/ran.txt')).ToBe(True);
  Expect<Integer>(Pos('child std', Run.Stdout + Run.Stderr)).ToBe(0);
  Run := RunLwpt(['build', '--run', '--', '--127'], FRoot);
  Expect<Integer>(Run.ExitCode).ToBe(127);
  Expect<Boolean>(Pos('program exit 127', Run.Stdout) > 0).ToBe(True);
  {$IFDEF MSWINDOWS}
  Run := RunLwpt(['build', '--run', '--silent', '--', '--259'], FRoot, [], 20000);
  Expect<Integer>(Run.ExitCode).ToBe(259);
  {$ENDIF}
  Run := RunLwpt(['run', 'build', 'app', '--run', '--', '--fail'], FRoot);
  Expect<Integer>(Run.ExitCode).ToBe(23);
  Expect<Boolean>(Pos('1=[--fail]', Run.Stdout) > 0).ToBe(True);
  Run := RunLwpt(['build', '--run', '--silent', '--', '--fail'], FRoot);
  Expect<Integer>(Run.ExitCode).ToBe(23);
  Expect<string>(Run.Stdout).ToBe('');
  Expect<Boolean>(Pos('child stdout', Run.Stderr) > 0).ToBe(True);
  Expect<Boolean>(Pos('child stderr', Run.Stderr) > 0).ToBe(True);
  Expect<Boolean>(Pos(FTool + ' build: failed', Run.Stderr)
    > Pos('child stderr', Run.Stderr)).ToBe(True);
end;

procedure TLWPTBuildRun.TestInvalidSelection;
var
  Run: TLwptResult;

  procedure RejectHeader(const ASource, AReason: string);
  begin
    WriteTextFile(FRoot + '/src/main.pas', ASource);
    Run := RunLwpt(['build', 'app', '--run'], FRoot);
    NoLaunch(Run);
    if Pos(AReason, Run.Stderr) = 0 then Fail(Run.Stdout + Run.Stderr);
    Expect<Integer>(Pos('Compiling src/main.pas', Run.Stdout)).ToBe(0);
  end;

  procedure RejectConditional(const AFirst, ASecond: string);
  begin
    WriteTextFile(FRoot + '/src/main.pas',
      '{$IFDEF AS_APP}'#10 + AFirst + ' demo;'#10'{$ELSE}'#10
      + ASecond + ' demo;'#10'{$ENDIF}'#10'begin end.');
    Run := RunLwpt(['build', 'app', '--run'], FRoot);
    NoLaunch(Run);
    if Pos('unconditional', Run.Stderr) = 0 then Fail(Run.Stdout + Run.Stderr);
  end;

begin
  Install(Graph);
  NoLaunch(RunLwpt(['build', '--run'], FRoot));
  NoLaunch(RunLwpt(['build', 'app', 'tools', '--run'], FRoot));
  NoLaunch(RunLwpt(['build', 'app', '--list', '--run'], FRoot));
  NoLaunch(RunLwpt(['build', 'absent', '--run'], FRoot));
  Run := RunLwpt(['build', 'app', '--run'], FRoot,
    ['FPC_TARGET_CPU=x86_64', 'FPC_TARGET_OS=other',
     UpperCase(FTool) + '_SESSION_DIR=' + FRoot + '/unused-sessions']);
  Expect<Boolean>(DirectoryExists(FRoot + '/unused-sessions')).ToBe(False);
  NoLaunch(Run);
  if Pos('host executable', Run.Stderr) = 0 then Fail(Run.Stdout + Run.Stderr);
  Expect<Boolean>(FileExists(ExpectedExe(FRoot + '/build/tools'))).ToBe(False);
  Expect<Boolean>(FileExists(ExpectedExe(FRoot + '/build/public'))).ToBe(False);

  Install('App = { source = "src/main.pas", output = "build/first" }'#10
    + SingleEntry);
  Run := RunLwpt(['build', 'App', '--run'], FRoot);
  NoLaunch(Run);
  Expect<Boolean>(Pos('cannot distinguish', Run.Stderr) > 0).ToBe(True);
  NoLaunch(RunLwpt(['build', 'app', '--run'], FRoot));
  Install('app = { output = "build/public", depends = ["tools"] }'#10
    + 'tools = "src/tools.pas"'#10);
  NoLaunch(RunLwpt(['build', 'app', '--run'], FRoot));
  Expect<Boolean>(FileExists(ExpectedExe(FRoot + '/build/tools'))).ToBe(False);

  Install(SingleEntry);
  WriteTextFile(FRoot + '/src/main.pas', 'library demo; begin end.');
  Run := RunLwpt(['build', 'app', '--run'], FRoot);
  NoLaunch(Run);
  if Pos('found library', Run.Stderr) = 0 then Fail(Run.Stdout + Run.Stderr);
  Install('app = { source = "src/main.pas", output = "build/public", '
    + 'kind = "library" }'#10);
  Run := RunLwpt(['build', 'app', '--run'], FRoot);
  NoLaunch(Run);
  if Pos('--run needs a program, found library', Run.Stderr) = 0 then
    Fail(Run.Stdout + Run.Stderr);
  Install(SingleEntry);
  WriteTextFile(FRoot + '/src/main.pas', 'unit main; interface implementation end.');
  Run := RunLwpt(['build', 'app', '--run'], FRoot);
  NoLaunch(Run);
  if Pos('found unit', Run.Stderr) = 0 then Fail(Run.Stdout + Run.Stderr);
  RejectConditional('library', 'program');
  RejectConditional('program', 'library');
  RejectHeader(#$EF#$BB#$BF'library demo; begin end.', 'found library');
  RejectHeader('{$IF(1=0)}program demo;{$ELSE}library demo;{$ENDIF}begin end.',
    'unconditional');
  WriteTextFile(FRoot + '/src/body.inc', 'library demo; begin end.');
  RejectHeader('{$I body.inc}', 'before an include');
  {$IFDEF UNIX}
  Expect<Boolean>(DeleteFile(FRoot + '/src/main.pas')).ToBe(True);
  Expect<Integer>(FpMkFifo(PChar(FRoot + '/src/main.pas'), &600)).ToBe(0);
  Run := RunLwpt(['build', 'app', '--run'], FRoot, [], 10000);
  NoLaunch(Run);
  if Pos('regular file', Run.Stderr) = 0 then Fail(Run.Stdout + Run.Stderr);
  {$ENDIF}
  Expect<Boolean>(FileExists(ExpectedExe(FRoot + '/build/public'))).ToBe(False);
end;

procedure TLWPTBuildRun.TestBuildFailure;
var
  Run: TLwptResult;
begin
  Install(Graph);
  Run := RunLwpt(['build', 'app'], FRoot);
  if Run.ExitCode <> 0 then Fail(Run.Stdout + Run.Stderr);
  Expect<Boolean>(FileExists(ExpectedExe(FRoot + '/build/public'))).ToBe(True);
  WriteTextFile(FManifest, Project + Graph + '[postbuild]'#10
    + 'fail = "missing-build-run-hook"'#10);
  NoLaunch(RunLwpt(['build', 'app', '--run'], FRoot));
  WriteTextFile(FManifest, Project + Graph);
  WriteTextFile(FRoot + '/src/main.pas', 'broken program');
  NoLaunch(RunLwpt(['build', 'app', '--run'], FRoot));
end;

procedure TLWPTBuildRun.TestReplacedOutput;
var
  SelfPath: string;

  procedure Reject(const AMode, AMessage: string);
  var
    Run: TLwptResult;
  begin
    Install(Graph + '[postbuild]'#10'swap = { command = "'
      + SelfPath + '", args = ["' + AMode + '"] }'#10);
    Run := RunLwpt(['build', 'app', '--run'], FRoot);
    NoLaunch(Run);
    if Pos(AMessage, Run.Stderr) = 0 then Fail(Run.Stdout + Run.Stderr);
    Expect<Boolean>(Pos('RESULT FAIL', Run.Stdout) > 0).ToBe(True);
    Expect<Integer>(Pos('RESULT PASS', Run.Stdout)).ToBe(0);
    Expect<Integer>(Pos('program exit', Run.Stdout)).ToBe(0);
  end;

begin
  SelfPath := StringReplace(ExpandFileName(ParamStr(0)), '\', '\\', [rfReplaceAll]);
  Reject('--identical', 'changed before launch');
  Reject('--mutate', 'changed before launch');
  {$IFDEF UNIX}
  Reject('--no-exec', 'could not execute');
  {$ENDIF}
end;

procedure TLWPTBuildRun.SetupTests;
begin
  Test('launches only the public entry with its arguments and streams', TestArguments);
  Test('preserves empty and tab-delimited arguments', TestEmptyAndTabArguments);
  Test('launches the only entry of a plain build', TestDefaultEntry);
  Test('preserves alias, silent output and child status', TestSingleAndSilent);
  Test('refuses ambiguous and foreign entries before compilation', TestInvalidSelection);
  Test('compile and hook failures never launch old outputs', TestBuildFailure);
  Test('a superseding publication cancels launch', TestReplacedOutput);
end;

procedure ChangeOutput(const AMode: string);
var
  Path: string;
  Source, Target: TFileStream;
  Extra: Byte;
begin
  Path := ExpectedExe('build/public');
  if AMode = '--identical' then
  begin
    if not RenameFile(Path, Path + '.old') then Halt(2);
    Source := TFileStream.Create(Path + '.old', fmOpenRead);
    try
      Target := TFileStream.Create(Path, fmCreate);
      try
        Target.CopyFrom(Source, Source.Size);
      finally
        Target.Free;
      end;
    finally
      Source.Free;
    end;
    {$IFDEF UNIX}
    if FpChmod(Path, &755) <> 0 then Halt(3);
    {$ENDIF}
  end
  else if AMode = '--mutate' then
  begin
    Target := TFileStream.Create(Path, fmOpenReadWrite);
    try
      Target.Position := Target.Size;
      Extra := 0;
      Target.WriteBuffer(Extra, 1);
    finally
      Target.Free;
    end;
  end
  {$IFDEF UNIX}
  else if AMode = '--no-exec' then
  begin
    if FpChmod(Path, &644) <> 0 then Halt(4);
  end
  {$ENDIF}
  else Exit;
  Halt(0);
end;

begin
  {$IFDEF UNIX}
  RelayLwptArguments(['build', '--run', '--', '', 'one'#9'two', 'after']);
  {$ENDIF}
  if ParamCount = 1 then ChangeOutput(ParamStr(1));
  TestRunnerProgram.AddSuite(TLWPTBuildRun.Create('build --run'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

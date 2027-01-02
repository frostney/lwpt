{ Exercise the program owner independently of the build command. }
program LWPT.ProgramProcess.Test;

{$I Shared.inc}

uses
  {$IFDEF UNIX}
  cthreads,
  BaseUnix,
  Classes,
  {$ENDIF}
  Process,
  SysUtils,

  LWPT.BuildRequest,
  LWPT.BuildSession,
  LWPT.Command.Common,
  LWPT.Core,
  LWPT.ProcessRunner,
  LWPT.ProcessTree,
  LWPT.ProgramProcess,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.PayloadHandoff,
  Tests.ProcessSupport,
  Tests.Scratch;

type
  TLWPTProgramOwner = class(TTestSuite)
  private
    procedure CheckCancellation(const ACaptured, ADestroy: Boolean);
    {$IFDEF UNIX}
    procedure AbortSetup(ASender: TObject);
    {$ENDIF}
  public
    procedure SetupTests; override;
    procedure TestCancellation;
    procedure TestStartup;
    {$IFDEF UNIX}
    procedure TestStoppedBeforeExecResumesCleanly;
    {$ELSE}
    procedure TestForwardedTail;
    {$ENDIF}
  end;

{$IFDEF MSWINDOWS}
const
  { What follows `--` on the command line of the `forwarded` child. }
  FORWARDED_TAIL = '"a  b" \"c "" it''s  last';
  FORWARDED_COUNT = 5;
{$ENDIF}

procedure IgnoreOutput(const AData: RawByteString; const AStandardError: Boolean);
begin
end;

procedure ExerciseCancellation(const ACaptured, ADestroy: Boolean);
var
  Root, Candidate, Fingerprint, Marker, Mode: string;
  Request: TLWPTBuildPublicationRequest;
  Receipt: TLWPTPublishedBuild;
  Job: TLWPTRunningProgram;
  Handler: TLWPTProcessOutputHandler;
  Deadline: QWord;
  ChildPID: Integer;

  procedure Require(const ACondition: Boolean; const AMessage: string);
  begin
    if not ACondition then raise Exception.Create(AMessage);
  end;

begin
  Root := CreateScratchRoot('cancel-program');
  Receipt := TLWPTPublishedBuild.Create;
  try
    WriteTextFile(Root + '/' + MANIFEST_FILE, '[package]'#10'name = "app"');
    WriteTextFile(Root + '/source/app.pas', 'program app; begin end.');
    ForceDirectories(Root + '/build');
    Candidate := ExpectedExe(Root + '/candidate');
    Require(CopyFileContent(ExpandFileName(ParamStr(0)), Candidate), 'copy candidate');
    {$IFDEF UNIX}
    Require(FpChmod(Candidate, &755) = 0, 'set executable mode');
    {$ENDIF}
    Request := Default(TLWPTBuildPublicationRequest);
    Request.BuildRequest := DefaultBuildRequest;
    Request.BuildRequest.Compiler.ID := 'test-compiler';
    Request.BuildRequest.Compiler.VersionIdentity := '1.0.0';
    Request.CompilerExecutable := ExpandFileName(ParamStr(0));
    Request.BuildRequest.Target.OS := 'test-os';
    Request.BuildRequest.Target.Architecture := 'test-arch';
    Request.BuildRequest.Inputs.EntryPoint := 'source/app.pas';
    SetLength(Request.BuildRequest.Inputs.Sources, 1);
    Request.BuildRequest.Inputs.Sources[0] := 'source/app.pas';
    Request.BuildRequest.Mode := BUILD_MODE_DEV;
    Request.BuildRequest.Outputs.Artifact := Candidate;
    Request.BuildRequest.OutputKind := BUILD_OUTPUT_EXECUTABLE;
    Request.PublicOutput := ExpectedExe('build/app');
    Request.ManifestContentHash := SHA256File(Root + '/' + MANIFEST_FILE);
    Fingerprint := CaptureBuildPublicationFingerprint(Root, MANIFEST_FILE,
      CFG_FILE, LOCKFILE, MODULES_DIR, Request);
    Require(PublishBuildArtifact(Root, Candidate,
      Request.PublicOutput, Fingerprint, MANIFEST_FILE, CFG_FILE, LOCKFILE,
      MODULES_DIR, Request, '', Receipt) = bprPublished, 'publish candidate');
    Marker := Root + '/ready';
    Handler := nil;
    Mode := 'quiet';
    if ACaptured then
    begin
      Handler := @IgnoreOutput;
      Mode := 'fill';
    end;
    Job := TLWPTRunningProgram.Create(Receipt, ['stay', Mode], Handler);
    try
      Deadline := GetTickCount64 + 5000;
      while not PayloadIsReadable(Marker) and Job.Running and (GetTickCount64 < Deadline) do
        Sleep(10);
      Require(PayloadIsReadable(Marker), 'child did not start');
      ChildPID := StrToInt(Trim(ReadPayloadText(Marker)));
      Require(ProcessIsLive(ChildPID), 'child exited before cancellation');
      Deadline := GetTickCount64 + 10000;
      if ADestroy then FreeAndNil(Job)
      else
      begin
        Job.Cancel;
        Require(not Job.Running, 'still running after cancellation');
        Require(Job.Wait <> 0, 'unexpected success after cancellation');
      end;
      Require(GetTickCount64 < Deadline, 'cancellation exceeded its deadline');
      Require(not ProcessIsLive(ChildPID), 'direct child survived cancellation');
    finally
      Job.Free;
    end;
  finally
    Receipt.Free;
    RecursiveDelete(Root);
  end;
end;

procedure TLWPTProgramOwner.CheckCancellation(const ACaptured, ADestroy: Boolean);
var
  Output: string;
  Code: Integer;
begin
  { An independent process owns the deadline even when destruction blocks. }
  Code := RunChildCommand(GetCurrentDir, ExpandFileName(ParamStr(0)),
    ['exercise', BoolToStr(ACaptured, True), BoolToStr(ADestroy, True)],
    Output, 17000);
  if Code <> 0 then Fail(Output);
  Expect<Integer>(Code).ToBe(0);
end;

procedure TLWPTProgramOwner.TestCancellation;
begin
  CheckCancellation(False, False);
  CheckCancellation(False, True);
  CheckCancellation(True, False);
  CheckCancellation(True, True);
end;

{$IFDEF UNIX}
type
  TStoppedProgramSpawnThread = class(TThread)
  private
    FChild: TLWPTProgramProcess;
    FTree: TLWPTProcessTree;
    FPreviousFork: TProcessForkEvent;
    FErrorMessage: string;
    FChildPID: LongInt;
    procedure StopChildInFork(ASender: TObject);
  protected
    procedure Execute; override;
  public
    constructor Create;
    procedure CleanupChild;
    property Child: TLWPTProgramProcess read FChild;
    property ChildPID: LongInt read FChildPID;
    property ErrorMessage: string read FErrorMessage;
  end;

constructor TStoppedProgramSpawnThread.Create;
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FChild := nil;
  FTree := nil;
  FPreviousFork := nil;
  FErrorMessage := '';
  FChildPID := -1;
end;

procedure TStoppedProgramSpawnThread.StopChildInFork(ASender: TObject);
begin
  if Assigned(FPreviousFork) then FPreviousFork(ASender);
  FpKill(FpGetPid, SIGSTOP);
end;

procedure TStoppedProgramSpawnThread.Execute;
begin
  FChild := TLWPTProgramProcess.Create(nil);
  try
    FChild.Executable := ExpandFileName(ParamStr(0));
    FChild.Parameters.Add('return-0');
    FTree := TLWPTProcessTree.Create(FChild);
    FPreviousFork := FChild.OnForkEvent;
    FChild.OnForkEvent := StopChildInFork;
    FTree.Execute;
    FChildPID := FChild.ProcessID;
  except
    on E: Exception do FErrorMessage := E.Message;
  end;
end;

procedure TStoppedProgramSpawnThread.CleanupChild;
begin
  if Assigned(FChild) then
  begin
    if FChild.ProcessID > 0 then
    begin
      FpKill(FChild.ProcessID, SIGCONT);
      if ManagedProcessRunning(FChild) then
        TerminateChildProcess(FChild);
    end;
    FreeAndNil(FTree);
    FreeAndNil(FChild);
  end
  else
    FreeAndNil(FTree);
end;

procedure TLWPTProgramOwner.AbortSetup(ASender: TObject);
begin
  FpExit(127);
end;
{$ENDIF}

procedure TLWPTProgramOwner.TestStartup;
var
  Child: TLWPTProgramProcess;
  {$IFDEF UNIX}
  Failed: Boolean;
  {$ENDIF}
begin
  {$IFDEF UNIX}
  Failed := False;
  Child := TLWPTProgramProcess.Create(nil);
  try
    Child.Executable := ExpandFileName(ParamStr(0));
    Child.Parameters.Add('return-127');
    Child.OnForkEvent := AbortSetup;
    try
      ExecuteUnmanagedProcess(Child);
    except
      on E: ELWPTProcessStartError do
        Failed := Pos('could not execute', E.Message) > 0;
    end;
    Expect<Boolean>(Failed).ToBe(True);
  finally
    Child.Free;
  end;
  {$ENDIF}
  Child := TLWPTProgramProcess.Create(nil);
  try
    Child.Executable := ExpandFileName(ParamStr(0));
    Child.Parameters.Add('return-127');
    ExecuteUnmanagedProcess(Child);
    FinishChild(Child, 5000, 'program returning 127');
    Expect<Integer>(NormalisedExitCode(Child)).ToBe(127);
  finally
    Child.Free;
  end;
end;

{$IFDEF UNIX}
procedure TLWPTProgramOwner.TestStoppedBeforeExecResumesCleanly;
var
  Worker: TStoppedProgramSpawnThread;
  Deadline: QWord;
  FinishedInTime: Boolean;
begin
  Worker := TStoppedProgramSpawnThread.Create;
  try
    Worker.Start;
    Deadline := GetTickCount64 + 5000;
    while (not Worker.Finished) and (GetTickCount64 < Deadline) do
      Sleep(5);
    FinishedInTime := Worker.Finished;
    if FinishedInTime then Worker.WaitFor;
    Expect<Boolean>(FinishedInTime).ToBe(True);
    Expect<string>(Worker.ErrorMessage).ToBe('');
    Expect<Boolean>(Worker.ChildPID > 0).ToBe(True);
    if Worker.ChildPID > 0 then
    begin
      Expect<LongInt>(FpKill(Worker.ChildPID, SIGCONT)).ToBe(0);
      FinishChild(Worker.Child, 5000, 'resumed program process');
      Expect<Integer>(NormalisedExitCode(Worker.Child)).ToBe(0);
    end;
  finally
    Deadline := GetTickCount64 + 5000;
    while (not Worker.Finished) and (GetTickCount64 < Deadline) do
      Sleep(5);
    if Worker.Finished then
    begin
      Worker.CleanupChild;
      Worker.Free;
    end
    else if Worker.ChildPID > 0 then
      FpKill(Worker.ChildPID, SIGCONT);
  end;
end;
{$ENDIF}

{$IFDEF MSWINDOWS}
{ The child finds its tail behind arguments that the runtime's own splitter
  reads as other ones: with FPC 3.3.1's, `it's` swallows what follows (#732). }
procedure TLWPTProgramOwner.TestForwardedTail;

  function ForwardedExit(const AFront: string): Integer;
  var
    Child: TProcess;
  begin
    Child := TProcess.Create(nil);
    try
      {$PUSH}
      {$WARN SYMBOL_DEPRECATED OFF}
      Child.CommandLine := '"' + ExpandFileName(ParamStr(0)) + '" forwarded '
        + AFront + FORWARDED_TAIL;
      {$POP}
      Child.Execute;
      Result := FinishChild(Child, 5000, 'forwarded tail');
    finally
      Child.Free;
    end;
  end;

begin
  Expect<Integer>(ForwardedExit('-- ')).ToBe(0);
  Expect<Integer>(ForwardedExit('it''s "" "x \" -- y" "C:\my dir\\"'#9'"--"  ')).ToBe(0);
  { Without the marker before the tail there is nothing to forward. }
  Expect<Integer>(ForwardedExit('it''s ')).ToBe(1);
end;
{$ENDIF}

procedure TLWPTProgramOwner.SetupTests;
begin
  Test('cancel and destroy join the direct child with or without pipes', TestCancellation);
  Test('distinguish startup failure from a child exit of 127', TestStartup);
  {$IFDEF UNIX}
  Test('stopped child before exec resumes cleanly without SIGPIPE',
    TestStoppedBeforeExecResumesCleanly);
  {$ELSE}
  Test('find the forwarded arguments behind quotes, apostrophes and backslashes',
    TestForwardedTail);
  {$ENDIF}
end;

var
  Deadline: QWord;
begin
  if ParamStr(1) = 'exercise' then
  begin
    ExerciseCancellation(StrToBool(ParamStr(2)), StrToBool(ParamStr(3)));
    Halt(0);
  end;
  if ParamStr(1) = 'return-0' then Halt(0);
  if ParamStr(1) = 'return-127' then Halt(127);
  {$IFDEF MSWINDOWS}
  if ParamStr(1) = 'forwarded' then
  try
    Halt(Ord(ForwardedProgramTail(FORWARDED_COUNT) <> FORWARDED_TAIL) * 2);
  except
    on EArgumentException do Halt(1);
  end;
  {$ENDIF}
  if ParamStr(1) = 'stay' then
  begin
    PublishReadablePayload(ExpandFileName('ready'), IntToStr(GetProcessID));
    Deadline := GetTickCount64 + 20000;
    while GetTickCount64 < Deadline do
      if ParamStr(2) = 'fill' then WriteLn(StringOfChar('x', 4096))
      else Sleep(10);
    Halt(0);
  end;
  TestRunnerProgram.AddSuite(TLWPTProgramOwner.Create('program owner'));
  TestRunnerProgram.Run;
end.

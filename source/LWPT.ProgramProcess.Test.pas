{ Exercise the program owner independently of the build command. }
program LWPT.ProgramProcess.Test;

{$I Shared.inc}

uses
  {$IFDEF UNIX}
  cthreads,
  BaseUnix,
  {$ENDIF}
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
  end;

procedure IgnoreOutput(const AData: RawByteString; const AStandardError: Boolean);
begin
end;

procedure TLWPTProgramOwner.CheckCancellation(const ACaptured, ADestroy: Boolean);
var
  Root, Candidate, Fingerprint, Marker, Mode: string;
  Request: TLWPTBuildPublicationRequest;
  Receipt: TLWPTPublishedBuild;
  Job: TLWPTRunningProgram;
  Handler: TLWPTProcessOutputHandler;
  Deadline: QWord;
begin
  Root := CreateScratchRoot('cancel-program');
  Receipt := TLWPTPublishedBuild.Create;
  try
    WriteTextFile(Root + '/' + MANIFEST_FILE, '[package]'#10'name = "app"');
    WriteTextFile(Root + '/source/app.pas', 'program app; begin end.');
    ForceDirectories(Root + '/build');
    Candidate := ExpectedExe(Root + '/candidate');
    Expect<Boolean>(CopyFileContent(ExpandFileName(ParamStr(0)), Candidate)).ToBe(True);
    {$IFDEF UNIX}
    Expect<Integer>(FpChmod(Candidate, &755)).ToBe(0);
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
    Expect<Integer>(Ord(PublishBuildArtifact(Root, Candidate,
      Request.PublicOutput, Fingerprint, MANIFEST_FILE, CFG_FILE, LOCKFILE,
      MODULES_DIR, Request, '', Receipt))).ToBe(Ord(bprPublished));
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
      while not FileExists(Marker) and Job.Running and (GetTickCount64 < Deadline) do
        Sleep(10);
      Expect<Boolean>(FileExists(Marker)).ToBe(True);
      Deadline := GetTickCount64 + 10000;
      if ADestroy then FreeAndNil(Job)
      else
      begin
        Job.Cancel;
        Expect<Boolean>(Job.Running).ToBe(False);
        Expect<Boolean>(Job.Wait <> 0).ToBe(True);
      end;
      Expect<Boolean>(GetTickCount64 < Deadline).ToBe(True);
    finally
      Job.Free;
    end;
  finally
    Receipt.Free;
    RecursiveDelete(Root);
  end;
end;

procedure TLWPTProgramOwner.TestCancellation;
begin
  CheckCancellation(False, False);
  CheckCancellation(False, True);
  CheckCancellation(True, False);
  CheckCancellation(True, True);
end;

{$IFDEF UNIX}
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
      on E: EOSError do Failed := Pos('could not execute', E.Message) > 0;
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
    Child.WaitForProgram;
    Expect<Integer>(NormalisedExitCode(Child)).ToBe(127);
  finally
    Child.Free;
  end;
end;

procedure TLWPTProgramOwner.SetupTests;
begin
  Test('cancel and destroy join the direct child with or without pipes', TestCancellation);
  Test('distinguish startup failure from a child exit of 127', TestStartup);
end;

var
  Deadline: QWord;
begin
  if ParamStr(1) = 'return-127' then Halt(127);
  if ParamStr(1) = 'stay' then
  begin
    WriteTextFile(ExpandFileName('ready'), 'started');
    Deadline := GetTickCount64 + 20000;
    while GetTickCount64 < Deadline do
      if ParamStr(2) = 'fill' then WriteLn(StringOfChar('x', 4096))
      else Sleep(10);
    Halt(0);
  end;
  TestRunnerProgram.AddSuite(TLWPTProgramOwner.Create('program owner'));
  TestRunnerProgram.Run;
end.

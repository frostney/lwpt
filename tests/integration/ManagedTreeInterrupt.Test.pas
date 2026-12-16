{ ManagedTreeInterrupt.Test — an interrupted command ends its managed
  process trees (#478).

  With --silent, a hook or run task runs as a managed process tree: its own
  process group on Unix, an LWPT-owned Job Object on Windows. Outside build
  and test, LWPT once installed no signal forwarding for those trees, so a
  terminal Ctrl-C or a SIGTERM ended LWPT and left the command running.

  This program doubles as that command: run with ChildArgument and "hold",
  it publishes its PID, ignores Ctrl-C and Ctrl-Break on Windows, and sleeps
  far longer than any check below. Each test interrupts only processes it
  started: LWPT's own process group or PID on Unix, a console of its own on
  Windows. It then requires that LWPT ended the command. Cleanup stops the
  command by the PID from its own payload only while that command is known
  to run, and otherwise only the processes the test started. }
program ManagedTreeInterrupt.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  cthreads,
  BaseUnix,
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Windows,
  {$ENDIF}
  Classes,
  Process,
  SysUtils,

  LWPT.Core,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.PayloadHandoff,
  Tests.ProcessSupport,
  Tests.Scratch;

const
  ChildArgument = '--managed-tree-interrupt-child';
  { The command outlives every wait below, so only LWPT can end it in time. }
  HoldMilliseconds = 120000;
  StartupMilliseconds = 60000;
  ExitMilliseconds = 30000;
  { LWPT reaps the tree before it exits; this only absorbs the reaping of an
    exited command by its new parent once LWPT is gone. }
  ReapMilliseconds = 5000;
  PollMilliseconds = 10;
  {$IFDEF MSWINDOWS}
  ControllerArgument = '--managed-tree-interrupt-controller';
  { STATUS_CONTROL_C_EXIT, the exit code of a process ended by Ctrl-C. }
  ControlExitCode = DWORD($C000013A);
  {$ENDIF}

type
  TManagedTreeInterrupt = class(TTestSuite)
  private
    FScratch, FProject, FPIDFile: string;
    procedure WriteRunTaskProject;
    procedure WriteHookProject;
    {$IFDEF MSWINDOWS}
    procedure CheckConsoleInterrupt(const AWatch: Boolean; const ASilent: Boolean = True);
    {$ENDIF}
    function ChildEnvironment: TStringArray;
    {$IFDEF UNIX}
    procedure InterruptAndExpectTreeEnded(const AArguments: array of string;
      const ASignal: Integer; const AToProcessGroup: Boolean);
    {$ENDIF}
  protected
    procedure BeforeEach; override;
    procedure AfterEach; override;
  public
    procedure SetupTests; override;
    procedure TestInterruptWatch;
    {$IFDEF UNIX}
    procedure TestGroupSIGINTEndsSilentRunTask;
    procedure TestGroupSIGINTEndsSilentInstallHook;
    procedure TestSIGTERMEndsSilentRunTask;
    procedure TestSIGTERMEndsSilentInstallHook;
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    procedure TestCtrlCEndsSilentRunTask;
    {$ENDIF}
  end;

function TomlString(const AValue: string): string;
begin
  Result := '"' + TomlEscape(AValue) + '"';
end;

{$IFDEF MSWINDOWS}
function IgnoreConsoleControl(AControlType: DWORD): BOOL; stdcall;
begin
  Result := (AControlType = Windows.CTRL_C_EVENT)
    or (AControlType = Windows.CTRL_BREAK_EVENT);
end;

procedure TerminateProcessID(const APID: Integer);
var
  Handle: THandle;
begin
  if not ProcessIsRunning(APID) then Exit;
  Handle := Windows.OpenProcess(Windows.PROCESS_TERMINATE, False,
    DWORD(APID));
  if Handle = 0 then Exit;
  try
    Windows.TerminateProcess(Handle, 1);
  finally
    Windows.CloseHandle(Handle);
  end;
end;
{$ENDIF}

{$IFDEF UNIX}
procedure TerminateProcessID(const APID: Integer);
begin
  if ProcessIsRunning(APID) then FpKill(APID, SIGKILL);
end;
{$ENDIF}

{ The managed command. On Windows it shares LWPT's console and would end on
  the broadcast Ctrl-C by itself, so it ignores console control events: only
  LWPT ending its Job Object can end it. }
function RunHold(const APIDFile: string): Integer;
begin
  {$IFDEF MSWINDOWS}
  if not Windows.SetConsoleCtrlHandler(@IgnoreConsoleControl, True) then
    Exit(3);
  {$ENDIF}
  PublishReadablePayload(APIDFile, IntToStr(GetProcessID));
  Sleep(HoldMilliseconds);
  Result := 0;
end;

{ Polls, bounded, for the payload while LWPT still runs. -1 when it never
  appeared. }
function WaitForHoldPID(AProcess: TProcess; const APIDFile: string): Integer;
var
  StartedAt: QWord;
begin
  StartedAt := GetTickCount64;
  while not PayloadIsReadable(APIDFile) do
  begin
    if not AProcess.Running then Exit(-1);
    if GetTickCount64 - StartedAt >= StartupMilliseconds then Exit(-1);
    Sleep(PollMilliseconds);
  end;
  Result := StrToInt(Trim(ReadPayloadText(APIDFile)));
end;

function WaitUntilGone(const APID: Integer): Boolean;
var
  StartedAt: QWord;
begin
  StartedAt := GetTickCount64;
  repeat
    if not ProcessIsLive(APID) then Exit(True);
    Sleep(PollMilliseconds);
  until GetTickCount64 - StartedAt >= ReapMilliseconds;
  Result := not ProcessIsLive(APID);
end;

{ The command and args keys, joined by ASeparator: ', ' inside an inline
  table, a line ending in a section. }
function HoldCommand(const APIDFile, ASeparator: string): string;
begin
  Result := 'command = ' + TomlString(ExpandFileName(ParamStr(0)))
    + ASeparator + 'args = [' + TomlString(ChildArgument) + ', "hold", '
    + TomlString(APIDFile) + ']';
end;

procedure TManagedTreeInterrupt.BeforeEach;
begin
  FScratch := CreateScratchRoot('managed-tree-interrupt');
  RecursiveDelete(FScratch);
  FProject := FScratch + '/project';
  FPIDFile := FScratch + '/control/hold-pid';
  ForceDirectories(FProject);
  ForceDirectories(FScratch + '/control');
  ForceDirectories(FScratch + '/cache');
end;

procedure TManagedTreeInterrupt.AfterEach;
begin
  RecursiveDelete(FScratch);
end;

procedure TManagedTreeInterrupt.WriteRunTaskProject;
begin
  WriteTextFile(FProject + '/' + PROGRAM_NAME + '.toml',
    '[package]' + LineEnding
    + 'name = "managed-tree-interrupt"' + LineEnding
    + 'version = "0.0.0"' + LineEnding
    + LineEnding
    + '[hold]' + LineEnding
    + HoldCommand(FPIDFile, LineEnding) + LineEnding);
end;

procedure TManagedTreeInterrupt.WriteHookProject;
begin
  WriteTextFile(FProject + '/' + PROGRAM_NAME + '.toml',
    '[package]' + LineEnding
    + 'name = "managed-tree-interrupt"' + LineEnding
    + 'version = "0.0.0"' + LineEnding
    + LineEnding
    + '[postinstall]' + LineEnding
    + 'hold = { ' + HoldCommand(FPIDFile, ', ') + ' }' + LineEnding);
end;

function TManagedTreeInterrupt.ChildEnvironment: TStringArray;
begin
  Result := nil;
  SetLength(Result, 1);
  { Never the real per-user cache. }
  Result[0] := PROJECT_NAME + '_CACHE_DIR=' + FScratch + '/cache';
end;

{$IFDEF UNIX}
{ Starts LWPT as the leader of its own process group, as a shell with job
  control does, waits until its managed command runs, and interrupts it:
  the whole group, as a terminal Ctrl-C does, or LWPT's PID alone. LWPT
  must end the command before it ends itself with the same signal. }
procedure TManagedTreeInterrupt.InterruptAndExpectTreeEnded(
  const AArguments: array of string; const ASignal: Integer;
  const AToProcessGroup: Boolean);
var
  Argument, Output, Errors: string;
  HoldPID: Integer;
  Lwpt: TProcess;
  Exited, Gone: Boolean;
begin
  HoldPID := -1;
  Output := '';
  Errors := '';
  Lwpt := TProcess.Create(nil);
  try
    Lwpt.Executable := LwptBinaryPath;
    Lwpt.CurrentDirectory := FProject;
    Lwpt.Options := [poUsePipes];
    for Argument in AArguments do Lwpt.Parameters.Add(Argument);
    ConfigureProcessEnvironment(Lwpt, ChildEnvironment);
    ExecuteOwnedChild(Lwpt, True);
    HoldPID := WaitForHoldPID(Lwpt, FPIDFile);
    if HoldPID < 0 then
    begin
      DrainChildPipes(Lwpt, Output, Errors);
      Fail('the managed command never started: ' + Output + Errors);
    end;
    if AToProcessGroup then
      Expect<Integer>(FpKill(-Lwpt.ProcessID, ASignal)).ToBe(0)
    else
      Expect<Integer>(FpKill(Lwpt.ProcessID, ASignal)).ToBe(0);
    Exited := WaitForChildExit(Lwpt, Output, Errors, ExitMilliseconds);
    if not Exited then
      Fail('LWPT did not exit after signal ' + IntToStr(ASignal) + ': '
        + Output + Errors);
    { Watch joins its workers and exits normally with 130. One-shot
      commands end with the signal they received. }
    if Lwpt.Parameters.IndexOf('--watch') >= 0 then
      Expect<Integer>(ChildProcessExitCode(Lwpt)).ToBe(130)
    else
      Expect<Integer>(Lwpt.ExitStatus).ToBe(ASignal);
    Gone := WaitUntilGone(HoldPID);
    { A PID that is gone may already name another process. }
    if Gone then HoldPID := -1;
    Expect<Boolean>(Gone).ToBe(True);
  finally
    TerminateProcessID(HoldPID);
    if Lwpt.Running then TerminateChildProcess(Lwpt);
    Lwpt.Free;
  end;
end;

procedure TManagedTreeInterrupt.TestGroupSIGINTEndsSilentRunTask;
begin
  WriteRunTaskProject;
  InterruptAndExpectTreeEnded(['run', '--silent', 'hold'], SIGINT, True);
end;

procedure TManagedTreeInterrupt.TestGroupSIGINTEndsSilentInstallHook;
begin
  WriteHookProject;
  InterruptAndExpectTreeEnded(['install', '--silent'], SIGINT, True);
end;

procedure TManagedTreeInterrupt.TestSIGTERMEndsSilentRunTask;
begin
  WriteRunTaskProject;
  InterruptAndExpectTreeEnded(['run', '--silent', 'hold'], SIGTERM, False);
end;

procedure TManagedTreeInterrupt.TestSIGTERMEndsSilentInstallHook;
begin
  WriteHookProject;
  InterruptAndExpectTreeEnded(['install', '--silent'], SIGTERM, False);
end;
{$ENDIF}

{$IFDEF MSWINDOWS}
{ Runs in its own console, so the broadcast Ctrl-C reaches only this
  controller, the LWPT process it starts, and that process's command. The
  controller ignores the event itself. Exit codes: 0 LWPT ended the
  command; 3 the command never started; 4 the handler could not be set;
  5 the event could not be sent; 6 LWPT did not exit; 7 LWPT exited with
  another code; 8 the command still runs. }
function RunController(const ALwpt, AProject, APIDFile,
  ACacheDir: string; const AWatch, ASilent: Boolean): Integer;
var
  HoldPID: Integer;
  Lwpt: TProcess;
begin
  HoldPID := -1;
  { Clear an inherited Ctrl-C-ignore attribute, so LWPT starts with the
    default Ctrl-C handling a terminal gives it, and ignore the event here
    with a handler, which children do not inherit. }
  if not Windows.SetConsoleCtrlHandler(nil, False) then Exit(4);
  if not Windows.SetConsoleCtrlHandler(@IgnoreConsoleControl, True) then
    Exit(4);
  Lwpt := TProcess.Create(nil);
  try
    Lwpt.Executable := ALwpt;
    Lwpt.CurrentDirectory := AProject;
    if AWatch then
    begin
      Lwpt.Parameters.Add('build');
      Lwpt.Parameters.Add('--watch');
    end
    else
    begin
      Lwpt.Parameters.Add('run');
      Lwpt.Parameters.Add('hold');
    end;
    if ASilent then Lwpt.Parameters.Add('--silent');
    ConfigureProcessEnvironment(Lwpt,
      [PROJECT_NAME + '_CACHE_DIR=' + ACacheDir]);
    Lwpt.Execute;
    HoldPID := WaitForHoldPID(Lwpt, APIDFile);
    if HoldPID < 0 then Exit(3);
    if not Windows.GenerateConsoleCtrlEvent(Windows.CTRL_C_EVENT, 0) then
      Exit(5);
    if not WaitForChildExit(Lwpt, ExitMilliseconds) then Exit(6);
    if AWatch then
    begin
      if ChildProcessExitCode(Lwpt) <> 130 then Exit(7);
    end
    else if DWORD(Lwpt.ExitStatus) <> ControlExitCode then Exit(7);
    if not WaitUntilGone(HoldPID) then Exit(8);
    { A PID that is gone may already name another process. }
    HoldPID := -1;
    Result := 0;
  finally
    TerminateProcessID(HoldPID);
    if Lwpt.Running then TerminateChildProcess(Lwpt);
    Lwpt.Free;
  end;
end;

{ The controller stops the command it found running. If the controller
  itself has to be ended, its Job Object takes LWPT and the command with
  it. }
procedure TManagedTreeInterrupt.CheckConsoleInterrupt(const AWatch, ASilent: Boolean);
var
  Controller: TProcess;
begin
  Controller := TProcess.Create(nil);
  try
    Controller.Executable := ExpandFileName(ParamStr(0));
    Controller.Parameters.Add(ControllerArgument);
    Controller.Parameters.Add(ExpandFileName(LwptBinaryPath));
    Controller.Parameters.Add(FProject);
    Controller.Parameters.Add(FPIDFile);
    Controller.Parameters.Add(FScratch + '/cache');
    if AWatch then Controller.Parameters.Add('--watch');
    if not ASilent then Controller.Parameters.Add('--normal');
    Controller.Options := [poNewConsole];
    ExecuteOwnedChild(Controller);
    if not WaitForChildExit(Controller,
      QWord(StartupMilliseconds + 2 * ExitMilliseconds)) then
      Fail('the console controller did not exit');
    Expect<Integer>(Controller.ExitStatus).ToBe(0);
  finally
    if Controller.Running then TerminateChildProcess(Controller);
    Controller.Free;
  end;
end;
procedure TManagedTreeInterrupt.TestCtrlCEndsSilentRunTask;
begin
  WriteRunTaskProject;
  CheckConsoleInterrupt(False);
end;
{$ENDIF}

procedure TManagedTreeInterrupt.TestInterruptWatch;
begin
  WriteTextFile(FProject + '/main.pas', 'program Demo; begin end.');
  WriteTextFile(FProject + '/' + PROGRAM_NAME + '.toml',
    '[package]'#10'name = "watch"'#10'version = "1.0.0"'#10
    + '[build]'#10'app = "main.pas"'#10'[prebuild]'#10
    + 'hold = { ' + HoldCommand(FPIDFile, ', ') + ' }'#10);
  {$IFDEF UNIX}
  InterruptAndExpectTreeEnded(['build', '--silent', '--watch'], SIGINT, True);
  {$ELSE}
  CheckConsoleInterrupt(True);
  {$ENDIF}
  Expect<Boolean>(SysUtils.DeleteFile(FPIDFile)).ToBe(True);
  {$IFDEF UNIX}
  InterruptAndExpectTreeEnded(['build', '--watch'], SIGINT, False);
  {$ELSE}
  CheckConsoleInterrupt(True, False);
  {$ENDIF}
end;

procedure TManagedTreeInterrupt.SetupTests;
begin
  Test('Ctrl-C joins the active watch cycle and ends its hook', TestInterruptWatch);
  {$IFDEF UNIX}
  Test('SIGINT to the process group ends a silent run task',
    TestGroupSIGINTEndsSilentRunTask);
  Test('SIGINT to the process group ends a silent install hook',
    TestGroupSIGINTEndsSilentInstallHook);
  Test('SIGTERM to LWPT alone ends a silent run task',
    TestSIGTERMEndsSilentRunTask);
  Test('SIGTERM to LWPT alone ends a silent install hook',
    TestSIGTERMEndsSilentInstallHook);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Test('Ctrl-C ends a silent run task that ignores Ctrl-C',
    TestCtrlCEndsSilentRunTask);
  {$ENDIF}
end;

begin
  if (ParamCount >= 3) and (ParamStr(1) = ChildArgument)
     and (ParamStr(2) = 'hold') then
    Halt(RunHold(ParamStr(3)));
  {$IFDEF MSWINDOWS}
  if (ParamCount >= 5) and (ParamStr(1) = ControllerArgument) then
    Halt(RunController(ParamStr(2), ParamStr(3), ParamStr(4), ParamStr(5),
      ParamStr(6) = '--watch', ParamStr(7) <> '--normal'));
  {$ENDIF}
  TestRunnerProgram.AddSuite(TManagedTreeInterrupt.Create(
    'interrupted commands end their managed process trees'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

{ A small project and a running watch command. Control files and the
  isolated worker coordinator live outside the project being observed. }
unit Tests.Watch;

{$mode delphi}{$H+}

interface

uses
  Process,

  TestingPascalLibrary;

const
  Header = '[package]'#10'name = "watch"'#10'version = "1.0.0"'#10
    + 'units = ["src"]'#10'[build]'#10;
  Project = Header + 'tool = { source = "src/tool.pas", output = "out/tool" }'#10
    + 'app = { source = "src/main.pas", output = "out/app", depends = ["tool"] }'#10
    + 'other = { source = "src/other.pas", output = "out/other" }'#10;
  Deadline = 45000;
  StableTime = 1735300000;
  {$IFDEF MSWINDOWS}
  ExecutableSuffix = '.exe';
  {$ELSE}
  ExecutableSuffix = '';
  {$ENDIF}

type
  TLWPTWatchFixture = class(TTestSuite)
  protected
    FRoot, FProject, FTool, FManifest, FOutput, FErrors: string;
    FChild: TProcess;
    procedure Save(const APath, AContent: string);
    procedure AssertGone(const AFile: string);
    procedure Start(const AArguments: array of string; const ALocalState: Boolean = False);
    procedure Await(const AText: string; const AFile: Boolean = False);
    procedure AwaitAfter(const AOffset: Integer; const AText: string);
    procedure Idle(const ANext: string);
    procedure BeforeEach; override;
    procedure AfterEach; override;
    procedure AfterAll; override;
  end;

{ A hook that runs the test program again to copy build/input.txt to
  src/generated.inc. A program that uses it calls RunInputCopy first; in such
  a copy that call does not return. }
function Generator(const APattern: string): string;
procedure RunInputCopy;

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ELSE}
  Windows,
  {$ENDIF}
  SysUtils,

  Tests.LwptSubprocess,
  Tests.PayloadHandoff,
  Tests.ProcessSupport,
  Tests.Scratch;

const
  { Cover the 1600 ms ceiling, debounce and another short scan. }
  IdleObservation = 2350;

procedure TLWPTWatchFixture.BeforeEach;
begin
  { Retire any fixture left by incomplete setup or cleanup. }
  if FRoot <> '' then AfterEach;
  FRoot := CreateScratchRoot('watch');
  FProject := FRoot + '/project with spaces';
  FTool := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  FManifest := FTool + '.toml';
  FOutput := '';
  FErrors := '';
  WriteTextFile(FProject + '/' + FManifest, Project);
  WriteTextFile(FProject + '/src/tool.pas', 'program Tool; begin end.');
  WriteTextFile(FProject + '/src/main.pas', 'program Main; begin end.');
  WriteTextFile(FProject + '/src/other.pas',
    'program Other; uses Data; begin WriteLn(X) end.');
  WriteTextFile(FProject + '/src/Data.pas', 'unit Data; interface const X=0; implementation end.');
  SetFileModificationTime(FProject + '/src/Data.pas', StableTime, 0);
end;

procedure TLWPTWatchFixture.AfterEach;
begin
  if FChild <> nil then
    try
      if FChild.Running then
      begin
        {$IFDEF UNIX}
        if FpKill(FChild.ProcessID, SIGINT) = 0 then
          WaitForChildExit(FChild, FOutput, FErrors, Deadline);
        {$ENDIF}
        if FChild.Running then TerminateChildProcess(FChild, FOutput, FErrors);
      end;
      if not ReapChild(FChild) then Fail('could not reap watch command');
    finally
      FreeAndNil(FChild);
    end;
  RecursiveDelete(FRoot);
  FRoot := '';
end;

procedure TLWPTWatchFixture.AfterAll;
begin
  if FRoot <> '' then AfterEach;
end;

procedure TLWPTWatchFixture.Save(const APath, AContent: string);
var
  Name, Temp: string;
  Started: QWord;
begin
  Name := FProject + '/' + APath;
  Temp := Name + '.tmp';
  WriteTextFile(Temp, AContent);
  SetFileModificationTime(Temp, StableTime, 0);
  Started := GetTickCount64;
  repeat
    {$IFDEF UNIX}
    if RenameFile(Temp, Name) then Exit;
    {$ELSE}
    if MoveFileExW(PWideChar(UnicodeString(Temp)), PWideChar(UnicodeString(Name)),
      MOVEFILE_REPLACE_EXISTING) then Exit;
    {$ENDIF}
    Sleep(10);
  until GetTickCount64 - Started > Deadline;
  Fail('cannot replace ' + APath);
end;

procedure TLWPTWatchFixture.Start(const AArguments: array of string; const ALocalState: Boolean);
var
  Arg, Prefix, Home, Temp: string;
begin
  FChild := TProcess.Create(nil);
  FChild.Executable := LwptBinaryPath;
  FChild.CurrentDirectory := FProject;
  FChild.Options := [poUsePipes];
  for Arg in AArguments do FChild.Parameters.Add(Arg);
  Prefix := UpperCase(FTool);
  if ALocalState then
  begin
    Home := FProject + '/home';
    Temp := FProject + '/temporary';
    ForceDirectories(Home);
    ForceDirectories(Temp);
    ConfigureProcessEnvironment(FChild, [Prefix + '_WORKER_LEASE_TOKEN=',
      Prefix + '_WORKER_BUDGET=2', Prefix + '_WORKER_STATE_DIR=',
      Prefix + '_CACHE_DIR=' + FProject + '/cache', 'XDG_CONFIG_HOME=' + Home,
      'HOME=' + Home, 'TMPDIR=' + Temp, 'TMP=' + Temp, 'TEMP=' + Temp]);
  end
  else
    ConfigureProcessEnvironment(FChild, [Prefix + '_WORKER_LEASE_TOKEN=',
      Prefix + '_WORKER_BUDGET=2', Prefix + '_WORKER_STATE_DIR=' + FRoot + '/state',
      Prefix + '_CACHE_DIR=' + FProject + '/cache']);
  ExecuteOwnedChild(FChild, True);
end;

procedure TLWPTWatchFixture.Await(const AText: string; const AFile: Boolean);
var
  Started: QWord;
begin
  Started := GetTickCount64;
  repeat
    DrainChildPipes(FChild, FOutput, FErrors);
    if not FChild.Running then Break;
    if AFile then
    begin
      if PayloadIsReadable(FRoot + '/' + AText) then Exit;
    end
    else if Pos(AText, FOutput) > 0 then Exit;
    Sleep(15);
  until GetTickCount64 - Started >= Deadline;
  Fail('missing ' + AText + ': ' + FOutput + FErrors);
end;

procedure TLWPTWatchFixture.AwaitAfter(const AOffset: Integer; const AText: string);
var
  Started: QWord;
begin
  Started := GetTickCount64;
  repeat
    DrainChildPipes(FChild, FOutput, FErrors);
    if not FChild.Running then Break;
    if Pos(AText, Copy(FOutput, AOffset + 1, MaxInt)) > 0 then Exit;
    Sleep(15);
  until GetTickCount64 - Started >= Deadline;
  Fail('missing ' + AText + ': ' + FOutput + FErrors);
end;

procedure TLWPTWatchFixture.Idle(const ANext: string);
begin
  Sleep(IdleObservation);
  DrainChildPipes(FChild, FOutput, FErrors);
  Expect<Boolean>(FChild.Running).ToBe(True);
  if Pos(ANext, FOutput) > 0 then Fail('unexpected cycle: ' + FOutput + FErrors);
end;

procedure TLWPTWatchFixture.AssertGone(const AFile: string);
var
  PID: Integer;
begin
  PID := StrToInt(Trim(ReadPayloadText(FRoot + '/' + AFile)));
  Expect<Boolean>(PID > 0).ToBe(True);
  if ProcessIsLive(PID) then Fail('still running: ' + AFile + ' PID ' + IntToStr(PID));
end;

function Generator(const APattern: string): string;
var
  Child: string;
begin
  Child := StringReplace(StringReplace(ExpandFileName(ParamStr(0)),
    '\', '\\', [rfReplaceAll]), '"', '\"', [rfReplaceAll]);
  Result := 'copy = { command = "' + Child + '", args = ["--copy-input"], '
    + 'inputs = ["' + APattern + '"], output = "src/generated.inc" }';
end;

procedure RunInputCopy;
begin
  if ParamStr(1) = '--copy-input' then
  begin
    if Trim(ReadBinaryFile('build/input.txt')) = 'stop' then Halt(9);
    WriteTextFile('src/generated.inc', ReadBinaryFile('build/input.txt'));
    Halt(0);
  end;
end;

end.

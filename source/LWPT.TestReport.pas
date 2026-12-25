{ Machine-readable test results are a projection of joined jobs. Child
  output is deliberately absent, even when a child prints a result line. }
unit LWPT.TestReport;

{$I Shared.inc}
{$J-}

interface

uses
  LWPT.Manifest;

const
  PhaseManifest = 'manifest';
  PhaseSelection = 'selection';
  PhaseSetup = 'setup';
  PhasePretest = 'pretest';
  PhaseInventory = 'inventory';
  PhaseStaging = 'staging';
  PhaseScheduler = 'scheduler';
  PhaseResults = 'results';
  PhasePosttest = 'posttest';
  PhaseCleanup = 'cleanup';

type
  TLWPTTestJobStatus = (tjsPending, tjsCompiling, tjsRunning, tjsPassed,
    tjsCompileFailed, tjsRunFailed, tjsCancelled, tjsWorkerError, tjsVoided,
    tjsTimedOut);

  TLWPTTestReport = class
  private type
    TLWPTResult = record
      Path, Log: string;
      Status: TLWPTTestJobStatus;
      ExitCode: Integer;
      HasProcessResult: Boolean;
    end;
  private
    FPath, FSession, FVoidedInput, FProjectRoot: string;
    FPrevious: RawByteString;
    FProtected: array of string;
    FJobs: array of TLWPTResult;
    procedure CheckProjectPaths;
    procedure CheckDestination(const AInitial: Boolean);
    function Document(const AExitCode: Integer): string;
  public
    Phase, ErrorPhase: string;
    constructor Create(const APath: string);
    function Enabled: Boolean;
    procedure ProtectState(const AManifest: TManifest);
    procedure Select(const ACount: Integer);
    procedure Prepare(const AIndex: Integer; const ASource: string);
    procedure RecordJob(const AIndex: Integer; const ALog: string;
      const AStatus: TLWPTTestJobStatus; const AHasProcessResult: Boolean;
      const AExitCode: Integer);
    procedure Publish(const AExitCode: Integer);
    procedure PublishError;
    property Session: string write FSession;
    property VoidedInput: string write FVoidedInput;
  end;

function ReportPhysicalPath(const APath: string): string;
{$IFDEF MSWINDOWS}
function ReportLockPath(const APath: string): string;
{$ENDIF}

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  Unix,
  {$ELSE}
  Windows,
  {$ENDIF}
  Classes,
  SysUtils,

  LWPT.Analysis.JSON,
  LWPT.BuildSession,
  LWPT.Command.Common,
  LWPT.Core;

const
  ReportPrefix = '{"schema":"' + PROGRAM_NAME + '.test-report","version":1,';
  Labels: array[TLWPTTestJobStatus] of string = (
    'not-run', 'not-run', 'not-run', 'passed', 'compile-failed',
    'run-failed', 'cancelled', 'worker-error', 'void',
    'timed-out');

{ Replacement accepts only the complete, compact v1 shape emitted below.
  Read the machine-written document without introducing another runtime
  dependency or evaluating user-provided values. }
function IsPreviousReport(const AText: RawByteString): Boolean;
var
  Position: Integer;

  function Take(const AToken: RawByteString): Boolean;
  begin
    Result := Copy(AText, Position, Length(AToken)) = AToken;
    if Result then Inc(Position, Length(AToken));
  end;

  function TakeString: Boolean;
  var
    Index: Integer;
  begin
    Result := False;
    if not Take('"') then Exit;
    while Position <= Length(AText) do
    begin
      if Take('"') then Exit(True);
      if AText[Position] < #32 then Exit;
      if Take('\') then
      begin
        if Position > Length(AText) then Exit;
        if Take('u') then
        begin
          for Index := 1 to 4 do
          begin
            if (Position > Length(AText)) or
              not (AText[Position] in ['0'..'9', 'A'..'F', 'a'..'f']) then Exit;
            Inc(Position);
          end;
          Continue;
        end;
        if not (AText[Position] in ['"', '\', 'n', 't', 'r', 'b', 'f']) then Exit;
      end;
      Inc(Position);
    end;
  end;

  function NullableText: Boolean;
  begin
    Result := Take('null') or TakeString;
  end;

  function TakeCode: Boolean;
  var
    Start, Value: Integer;
  begin
    Start := Position;
    Take('-');
    if not Take('0') then
      while (Position <= Length(AText)) and (AText[Position] in ['0'..'9']) do
        Inc(Position);
    Result := TryStrToInt(Copy(AText, Start, Position - Start), Value);
  end;

  function TakeJob: Boolean;
  var
    Status: TLWPTTestJobStatus;
  begin
    Result := False;
    if not (Take('{"path":') and TakeString and Take(',"status":"')) then Exit;
    for Status := Low(Status) to High(Status) do
      if Take(Labels[Status] + '"') then
        Exit(Take(',"exitCode":') and (Take('null') or TakeCode)
          and Take(',"log":') and NullableText and Take('}'));
  end;

begin
  Position := 1;
  Result := False;
  if not (Take(ReportPrefix) and Take('"session":') and NullableText
    and Take(',"status":') and (Take('"passed"') or Take('"failed"') or Take('"void"'))
    and Take(',"exitCode":') and TakeCode
    and Take(',"commandError":') and NullableText
    and Take(',"voidedInput":') and NullableText and Take(',"jobs":[')) then Exit;
  if not Take(']') then
  begin
    repeat
      if not TakeJob then Exit;
    until not Take(',');
    if not Take(']') then Exit;
  end;
  if not Take(',"failedPaths":[') then Exit;
  if not Take(']') then
  begin
    repeat
      if not TakeString then Exit;
    until not Take(',');
    if not Take(']') then Exit;
  end;
  Result := Take('}'#10) and (Position > Length(AText))
    and IsWellFormedTreePath(AText);
end;

constructor TLWPTTestReport.Create(const APath: string);
begin
  inherited Create;
  if APath = '' then Exit;
  FProjectRoot := GetCurrentDir;
  FPath := ExpandFileName(APath);
  ProtectState(Default(TManifest));
  CheckDestination(True);
end;

function TLWPTTestReport.Enabled: Boolean;
begin
  Result := FPath <> '';
end;

procedure TLWPTTestReport.ProtectState(const AManifest: TManifest);

  procedure Protect(const APath: string);
  var
    Index: Integer;
  begin
    Index := Length(FProtected);
    SetLength(FProtected, Index + 1);
    FProtected[Index] := ResolveStoragePath(FProjectRoot, APath);
  end;

begin
  if not Enabled then Exit;
  Protect(LWPT_DIR);
  Protect(MANIFEST_FILE);
  Protect(LWPT.Core.LOCKFILE);
  Protect(ResolveModulesDir(AManifest));
  Protect(ResolveArchivesDir(AManifest));
  Protect(ResolveTmpDir(AManifest));
  Protect(ResolveCfgFile(AManifest));
  Protect(BuildSessionsProjectRoot(FProjectRoot, ResolveBuildSessionsRoot(
    FProjectRoot, ResolveSessionsDir(AManifest), FProjectRoot)));
  CheckProjectPaths;
end;

{ Follow links in all existing ancestors. A new destination or a
  configured directory may have several missing path components. }
{$IFDEF MSWINDOWS}
function ReportLockPath(const APath: string): string;
begin
  Result := APath + '.' + PROGRAM_NAME + '-publishing';
end;
{$ENDIF}

function ReportPhysicalPath(const APath: string): string;
begin
  Result := ResolvedOutputPath(APath, '--report');
end;

procedure TLWPTTestReport.CheckProjectPaths;
var
  Current, Parent, Root, Destination: string;
begin
  Destination := ReportPhysicalPath(FPath);
  for Root in FProtected do
    if PathContains(LowerCase(ReportPhysicalPath(Root)), LowerCase(Destination)) then
      raise ELWPTError.CreateFmt(
        '--report cannot write toolkit state at "%s"', [FPath]);
  Current := FPath;
  repeat
    for Root in FProtected do
      if PathContains(LowerCase(Root), LowerCase(Current))
         or PathsReferToSameObject(Root, Current)
         or (SameText(ExtractFileName(Root), ExtractFileName(Current))
           and PathsReferToSameObject(ExtractFileDir(Root),
             ExtractFileDir(Current))) then
        raise ELWPTError.CreateFmt(
          '--report cannot write toolkit state at "%s"', [FPath]);
    Parent := ExtractFileDir(Current);
    if (Parent = '') or (Parent = Current) then Break;
    Current := Parent;
  until False;
end;

procedure TLWPTTestReport.CheckDestination(const AInitial: Boolean);
var
  Input: TLWPTProtectedFileStream;
  Contents: RawByteString;
  {$IFDEF UNIX}
  Info: BaseUnix.Stat;
  {$ENDIF}

  procedure Refuse;
  begin
    raise ELWPTError.CreateFmt(
      '--report needs a new file or an unchanged previous test report at "%s"',
      [FPath]);
  end;

begin
  if IsDirSymlinkOrJunction(FPath) or LongPathDirectoryExists(FPath) then Refuse;
  {$IFDEF UNIX}
  if (FpLStat(FPath, Info) = 0) and not FpS_ISREG(Info.st_mode) then Refuse;
  {$ENDIF}
  if not LongPathFileExists(FPath) then
  begin
    if FPrevious <> '' then Refuse;
    Exit;
  end;
  if not AInitial and (FPrevious = '') then Refuse;
  Input := OpenProtectedFileStream(FPath, fmOpenRead or fmShareDenyNone);
  try
    if (Input.Size < Length(ReportPrefix)) or (Input.Size > High(SizeInt)) then
      Refuse;
    SetLength(Contents, Length(ReportPrefix));
    Input.ReadBuffer(Contents[1], Length(Contents));
    if Contents <> ReportPrefix then Refuse;
    SetLength(Contents, Input.Size);
    if Length(Contents) > Length(ReportPrefix) then
      Input.ReadBuffer(Contents[Length(ReportPrefix) + 1],
        Length(Contents) - Length(ReportPrefix));
  finally
    Input.Free;
  end;
  if AInitial then
  begin
    if not IsPreviousReport(Contents) then Refuse;
    FPrevious := Contents;
  end
  else if Contents <> FPrevious then Refuse;
end;

procedure TLWPTTestReport.Select(const ACount: Integer);
begin
  SetLength(FJobs, ACount);
end;

procedure TLWPTTestReport.Prepare(const AIndex: Integer; const ASource: string);
begin
  {$IFDEF UNIX}
  if not IsWellFormedTreePath(ASource) then
  begin
    SetLength(FJobs, 0);
    raise ELWPTError.Create('test path is not valid UTF-8: '
      + EscapeTreePath(ASource));
  end;
  {$ENDIF}
  FJobs[AIndex].Path := ASource;
end;

procedure TLWPTTestReport.RecordJob(const AIndex: Integer;
  const ALog: string; const AStatus: TLWPTTestJobStatus;
  const AHasProcessResult: Boolean; const AExitCode: Integer);
begin
  FJobs[AIndex].HasProcessResult := AHasProcessResult;
  FJobs[AIndex].Status := AStatus;
  FJobs[AIndex].ExitCode := AExitCode;
  FJobs[AIndex].Log := ALog;
end;

{ Escape UTF-8 bytes. A backslash byte can be the second byte of a
  native character on Windows. Keep the encoded bytes through the
  builder and the final stream write. }
function ReportString(const AValue: string): string;
{$IFDEF MSWINDOWS}
var
  Bytes: RawByteString;
begin
  Bytes := UTF8Encode(UnicodeString(AValue));
  SetCodePage(Bytes, DefaultSystemCodePage, False);
  Result := JSONString(Bytes);
end;
{$ELSE}
begin
  Result := JSONString(AValue);
end;
{$ENDIF}

function OptionalString(const AValue: string): string;
begin
  if AValue = '' then Result := 'null'
  else Result := ReportString(AValue);
end;

function TLWPTTestReport.Document(const AExitCode: Integer): string;
var
  Job: TLWPTResult;
  Items, Failures: TStringBuilder;
  Log, Code, State: string;
begin
  Items := TStringBuilder.Create;
  Failures := TStringBuilder.Create;
  try
    for Job in FJobs do
    begin
      Code := 'null';
      if Job.HasProcessResult
         and (Job.Status in [tjsPassed, tjsCompileFailed, tjsRunFailed, tjsWorkerError]) then
        Code := IntToStr(Job.ExitCode);
      Log := '';
      if (Job.Log <> '') and LongPathFileExists(Job.Log) then Log := Job.Log;
      if Items.Length > 0 then Items.Append(',');
      Items.Append('{"path":' + ReportString(Job.Path)
        + ',"status":' + ReportString(Labels[Job.Status]) + ',"exitCode":' + Code
        + ',"log":' + OptionalString(Log) + '}');
      if (FVoidedInput = '') and (Job.Status in [tjsCompileFailed, tjsRunFailed,
        tjsTimedOut]) then
      begin
        if Failures.Length > 0 then Failures.Append(',');
        Failures.Append(ReportString(Job.Path));
      end;
    end;
    if FVoidedInput <> '' then State := 'void'
    else if AExitCode <> 0 then State := 'failed'
    else State := 'passed';
    Result := ReportPrefix + '"session":' + OptionalString(FSession)
      + ',"status":' + ReportString(State) + ',"exitCode":' + IntToStr(AExitCode)
      + ',"commandError":' + OptionalString(ErrorPhase)
      + ',"voidedInput":' + OptionalString(FVoidedInput)
      + ',"jobs":[' + Items.ToString + '],"failedPaths":[' + Failures.ToString + ']}';
  finally
    Failures.Free;
    Items.Free;
  end;
end;

{ Serialize the compare-and-replace at the destination. An absolute
  report may be shared by runs from different project roots. }
function LockReport(const APath: string): THandle;
begin
  {$IFDEF UNIX}
  Result := OpenProtectedDescriptor(APath, O_RDONLY or O_NONBLOCK);
  if Result >= 0 then
  begin
    if FpFlock(Result, LOCK_EX or LOCK_NB) = 0 then Exit;
    FpClose(Result);
  end;
  {$ELSE}
  { Windows cannot replace a file held open without delete sharing.
    Reserve an adjacent name exclusively. The kernel releases it on
    process exit, including an interrupted publication. }
  Result := Windows.CreateFileW(PWideChar(WindowsExtendedPath(
    ReportLockPath(APath))), GENERIC_WRITE, 0,
    nil, CREATE_NEW, FILE_ATTRIBUTE_TEMPORARY or FILE_FLAG_DELETE_ON_CLOSE, 0);
  if Result <> THandle(INVALID_HANDLE_VALUE) then Exit;
  {$ENDIF}
  raise ELWPTError.CreateFmt('--report cannot lock "%s" for replacement', [APath]);
end;

procedure TLWPTTestReport.PublishError;
begin
  ErrorPhase := Phase;
  try
    Publish(1);
  except
    on Secondary: Exception do
      WriteLn(ErrOutput, PROGRAM_NAME, ' test: cannot write report: ', Secondary.Message);
  end;
end;

procedure TLWPTTestReport.Publish(const AExitCode: Integer);
var
  Contents: RawByteString;
  Lock: THandle;
  Stream: TLWPTProtectedFileStream;
  Staged: string;
  Published: Boolean;
begin
  if not Enabled then Exit;
  Contents := Document(AExitCode) + #10;
  if not IsWellFormedTreePath(Contents) then
    raise ELWPTError.Create('test result cannot be represented as UTF-8');
  CheckProjectPaths;
  Staged := MakeTmpPath(ExtractFileDir(FPath), 'report');
  try
    Stream := OpenProtectedFileStream(Staged, fmCreate);
    try
      Stream.WriteBuffer(Contents[1], Length(Contents));
    finally
      Stream.Free;
    end;
    Lock := THandle(-1);
    try
      if FPrevious <> '' then
        Lock := LockReport(FPath);
      CheckProjectPaths;
      CheckDestination(False);
      if FPrevious <> '' then Published := AtomicReplaceFile(Staged, FPath)
      else
      begin
        { A late arrival must survive. Both operations fail on collision. }
        {$IFDEF UNIX}
        Published := FpLink(PChar(Staged), PChar(FPath)) = 0;
        {$ELSE}
        Published := LongPathRenameFile(Staged, FPath);
        {$ENDIF}
      end;
      if not Published then
        raise ELWPTError.CreateFmt('cannot publish test report at "%s"', [FPath]);
    finally
      if Lock <> THandle(-1) then FileClose(Lock);
    end;
  finally
    if LongPathFileExists(Staged) then LongPathDeleteFile(Staged);
  end;
end;

end.

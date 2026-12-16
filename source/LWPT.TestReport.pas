{ Machine-readable test results are a projection of joined jobs. Child
  output is deliberately absent, even when a child prints a result line. }
unit LWPT.TestReport;

{$I Shared.inc}
{$J-}

interface

type
  TLWPTTestJobStatus = (tjsPending, tjsCompiling, tjsRunning, tjsPassed,
    tjsCompileFailed, tjsRunFailed, tjsCancelled, tjsWorkerError, tjsVoided);

  TLWPTTestReport = class
  private type
    TLWPTResult = record
      Path, Log: string;
      Status: TLWPTTestJobStatus;
      ExitCode: Integer;
    end;
  private
    FPath, FSession, FVoidedInput: string;
    FJobs: array of TLWPTResult;
    procedure CheckDestination;
    function Document(const AExitCode: Integer): string;
  public
    Phase, ErrorPhase: string;
    constructor Create(const APath: string);
    function Enabled: Boolean;
    procedure Select(const ACount: Integer);
    procedure RecordJob(const AIndex: Integer; const ASource, ALog: string;
      const AStatus: TLWPTTestJobStatus; const AExitCode: Integer);
    procedure Publish(const AExitCode: Integer);
    property Session: string write FSession;
    property VoidedInput: string write FVoidedInput;
  end;

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  Classes,
  SysUtils,

  LWPT.Analysis.JSON,
  LWPT.Core;

const
  ReportPrefix = '{"schema":"' + PROGRAM_NAME + '.test-report","version":1,';
  Labels: array[TLWPTTestJobStatus] of string = (
    'not-run', 'not-run', 'not-run', 'passed', 'compile-failed',
    'run-failed', 'cancelled', 'worker-error', 'void');

constructor TLWPTTestReport.Create(const APath: string);
begin
  inherited Create;
  if APath = '' then Exit;
  FPath := ExpandFileName(APath);
  CheckDestination;
end;

function TLWPTTestReport.Enabled: Boolean;
begin
  Result := FPath <> '';
end;

procedure TLWPTTestReport.CheckDestination;
var
  Input: TLWPTProtectedFileStream;
  Prefix: string;
  {$IFDEF UNIX}
  Info: BaseUnix.Stat;
  {$ENDIF}

  procedure Refuse;
  begin
    raise ELWPTError.CreateFmt(
      '--report needs a new file or a previous test report at "%s"', [FPath]);
  end;

begin
  { Check again after the hooks. A file created during the run may
    belong to the project even though the original name was unused. }
  if IsDirSymlinkOrJunction(FPath) or LongPathDirectoryExists(FPath) then Refuse;
  {$IFDEF UNIX}
  if (FpLStat(FPath, Info) = 0) and not FpS_ISREG(Info.st_mode) then Refuse;
  {$ENDIF}
  if not LongPathFileExists(FPath) then Exit;
  Input := OpenProtectedFileStream(FPath, fmOpenRead or fmShareDenyNone);
  try
    SetLength(Prefix, Length(ReportPrefix));
    if (Input.Read(Prefix[1], Length(Prefix)) <> Length(Prefix))
       or (Prefix <> ReportPrefix) then Refuse;
  finally
    Input.Free;
  end;
end;

procedure TLWPTTestReport.Select(const ACount: Integer);
begin
  SetLength(FJobs, ACount);
end;

procedure TLWPTTestReport.RecordJob(const AIndex: Integer;
  const ASource, ALog: string; const AStatus: TLWPTTestJobStatus;
  const AExitCode: Integer);
begin
  FJobs[AIndex].Path := ASource;
  FJobs[AIndex].Status := AStatus;
  FJobs[AIndex].ExitCode := AExitCode;
  FJobs[AIndex].Log := ALog;
end;

function OptionalString(const AValue: string): string;
begin
  if AValue = '' then Result := 'null'
  else Result := JSONString(AValue);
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
      if Job.Status in [tjsPassed, tjsCompileFailed, tjsRunFailed] then
        Code := IntToStr(Job.ExitCode);
      Log := '';
      if (Job.Log <> '') and LongPathFileExists(Job.Log) then Log := Job.Log;
      if Items.Length > 0 then Items.Append(',');
      Items.Append('{"path":' + JSONString(Job.Path)
        + ',"status":' + JSONString(Labels[Job.Status]) + ',"exitCode":' + Code
        + ',"log":' + OptionalString(Log) + '}');
      if (FVoidedInput = '') and (Job.Status in [tjsCompileFailed, tjsRunFailed]) then
      begin
        if Failures.Length > 0 then Failures.Append(',');
        Failures.Append(JSONString(Job.Path));
      end;
    end;
    if FVoidedInput <> '' then State := 'void'
    else if AExitCode <> 0 then State := 'failed'
    else State := 'passed';
    Result := ReportPrefix + '"session":' + OptionalString(FSession)
      + ',"status":' + JSONString(State) + ',"exitCode":' + IntToStr(AExitCode)
      + ',"commandError":' + OptionalString(ErrorPhase)
      + ',"voidedInput":' + OptionalString(FVoidedInput)
      + ',"jobs":[' + Items.ToString + '],"failedPaths":[' + Failures.ToString + ']}';
  finally
    Failures.Free;
    Items.Free;
  end;
end;

procedure TLWPTTestReport.Publish(const AExitCode: Integer);
var
  Contents: RawByteString;
  Bytes: TBytes;
begin
  if not Enabled then Exit;
  { The runner uses native paths. Serialize them as UTF-8 without changing
    the process code page or applying a second conversion during I/O. }
  {$IFDEF MSWINDOWS}
  Contents := UTF8Encode(UnicodeString(Document(AExitCode) + #10));
  {$ELSE}
  Contents := Document(AExitCode) + #10;
  {$ENDIF}
  if not IsWellFormedTreePath(Contents) then
    raise ELWPTError.Create('test result cannot be represented as UTF-8');
  SetLength(Bytes, Length(Contents));
  Move(Contents[1], Bytes[0], Length(Contents));
  CheckDestination;
  AtomicWriteBytes(FPath, ExtractFileDir(FPath), Bytes);
end;

end.

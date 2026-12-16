program LWPT.TestReport.Test;

{$I Shared.inc}

uses
  SysUtils,

  LWPT.TestReport,
  TestingPascalLibrary,
  Tests.Scratch;

type
  TLWPTReportProjection = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestWorkerResults;
    procedure TestPathEncoding;
  end;

procedure TLWPTReportProjection.TestWorkerResults;
var
  Root, Path, Document: string;
  Report: TLWPTTestReport;
begin
  Root := CreateScratchRoot('worker-results');
  Path := Root + '/worker.json';
  Report := TLWPTTestReport.Create(Path);
  try
    Report.Select(2);
    Report.Prepare(0, 'first.Test.pas');
    Report.Prepare(1, 'second.Test.pas');
    Report.RecordJob(0, '', tjsWorkerError, True, 17);
    Report.RecordJob(1, '', tjsWorkerError, False, 1);
    Report.Publish(1);
    Document := ReadBinaryFile(Path);
    Expect<Boolean>(Pos('"first.Test.pas","status":"worker-error","exitCode":17',
      Document) > 0).ToBe(True);
    Expect<Boolean>(Pos('"second.Test.pas","status":"worker-error","exitCode":null',
      Document) > 0).ToBe(True);
    Expect<Boolean>(Pos('"failedPaths":[]', Document) > 0).ToBe(True);
  finally
    Report.Free;
    RecursiveDelete(Root);
  end;
end;

procedure TLWPTReportProjection.TestPathEncoding;
const
  Utf8Name = 'src/'#$E8#$A1#$A8'data.Test.pas';
var
  Root, Path, Document, Name: string;
  Report: TLWPTTestReport;
  {$IFDEF MSWINDOWS}
  OriginalPage: TSystemCodePage;
  {$ENDIF}
begin
  Root := CreateScratchRoot('report-encoding');
  Path := Root + '/result.json';
  Report := TLWPTTestReport.Create(Path);
  try
    {$IFDEF MSWINDOWS}
    OriginalPage := DefaultSystemCodePage;
    try
      { This character ends with a backslash byte in Windows-932. }
      SetMultiByteConversionCodePage(932);
      Name := string(UnicodeString('src/') + WideChar($8868) + 'data.Test.pas');
      Expect<Integer>(Ord(Name[6])).ToBe($5C);
    {$ELSE}
      Name := Utf8Name;
    {$ENDIF}
      Report.Select(1);
      Report.Prepare(0, Name);
      Report.RecordJob(0, '', tjsRunFailed, True, 7);
      Report.Publish(1);
    {$IFDEF MSWINDOWS}
    finally
      SetMultiByteConversionCodePage(OriginalPage);
    end;
    {$ENDIF}
    Document := ReadBinaryFile(Path);
    Expect<Boolean>(Pos('"path":"' + Utf8Name + '"', Document) > 0).ToBe(True);
    Expect<Boolean>(Pos('"failedPaths":["' + Utf8Name + '"]', Document) > 0).ToBe(True);
  finally
    Report.Free;
    RecursiveDelete(Root);
  end;
end;

procedure TLWPTReportProjection.SetupTests;
begin
  Test('keep an observed process result when cleanup fails', TestWorkerResults);
  Test('encode native path bytes before escaping JSON', TestPathEncoding);
end;

begin
  TestRunnerProgram.AddSuite(TLWPTReportProjection.Create('test report'));
  TestRunnerProgram.Run;
end.

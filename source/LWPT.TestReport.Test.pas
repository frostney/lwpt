program LWPT.TestReport.Test;

{$I Shared.inc}

uses
  SysUtils,

  LWPT.Command.Testing,
  LWPT.TestReport,
  TestingPascalLibrary,
  Tests.Scratch;

type
  TLWPTReportProjection = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestWorkerResults;
    procedure TestPathEncoding;
    procedure TestConcurrentDestinations;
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

procedure TLWPTReportProjection.TestConcurrentDestinations;
var
  Root, Path, Original, Published: string;
  First, Other: TLWPTTestReport;
  Rejected: Boolean;
begin
  Root := CreateScratchRoot('concurrent-reports');
  Original := GetCurrentDir;
  Path := ExpandFileName(Root + '/shared.json');
  First := nil;
  Other := nil;
  try
    First := TLWPTTestReport.Create(Path);
    First.Publish(0);
    FreeAndNil(First);
    ForceDirectories(Root + '/other');
    First := TLWPTTestReport.Create(Path);
    SetCurrentDir(Root + '/other');
    Expect<Boolean>(Original <> GetCurrentDir).ToBe(True);
    Other := TLWPTTestReport.Create(Path);
    SetCurrentDir(Original);
    First.Session := 'first';
    Other.Session := 'other';
    First.Publish(0);
    Published := ReadBinaryFile(Path);
    Rejected := False;
    try
      Other.Publish(0);
    except
      on E: Exception do Rejected := Pos('--report', E.Message) > 0;
    end;
    Expect<Boolean>(Rejected).ToBe(True);
    Expect<string>(ReadBinaryFile(Path)).ToBe(Published);
  finally
    SetCurrentDir(Original);
    First.Free;
    Other.Free;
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
  Native: RawByteString;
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
      { A constant Unicode-to-string cast can be folded with the build
        host's code page. Supply the native bytes at run time. }
      Native := 'src/XXdata.Test.pas';
      Native[5] := #$95;
      Native[6] := #$5C;
      SetCodePage(Native, 932, False);
      Name := Native;
      Expect<Integer>(Ord(Name[6])).ToBe($5C);
      Expect<Integer>(Ord(UnicodeString(Name)[5])).ToBe($8868);
    {$ELSE}
      Name := Utf8Name;
    {$ENDIF}
      Report.Select(1);
      Name := StringReplace(Name, '/', DirectorySeparator, [rfReplaceAll]);
      Report.Prepare(0, TestRelativePath(Root,
        IncludeTrailingPathDelimiter(Root) + Name));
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
  Test('two checkouts cannot replace the same previous result', TestConcurrentDestinations);
  Test('encode native path bytes before escaping JSON', TestPathEncoding);
end;

begin
  TestRunnerProgram.AddSuite(TLWPTReportProjection.Create('test report'));
  TestRunnerProgram.Run;
end.

{ LWPT.LinkFiles.Test — linker maps and object files kept with a cached
  executable (ADR-0077). }
program LWPT.LinkFiles.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  cthreads,
  {$ENDIF}
  SysUtils,

  LWPT.BuildRequest,
  LWPT.Core,
  LWPT.LinkFiles,
  LWPT.TestArtifactSet,
  TestingPascalLibrary,
  Tests.Scratch;

type
  TLinkFilesTests = class(TTestSuite)
  private
    FScratch: string;
    function Staging(const AProject: string): TLWPTLinkStaging;
  protected
    procedure BeforeAll; override;
    procedure AfterAll; override;
  public
    procedure SetupTests; override;
    procedure TestRelocatesOnlyWholeRoots;
    procedure TestRelocatesWindowsSpellings;
    procedure TestRestoredMapNamesRestoredObjects;
    procedure TestMissingMapIsRefused;
  end;

procedure TLinkFilesTests.BeforeAll;
begin
  FScratch := CreateScratchRoot('link-files');
end;

procedure TLinkFilesTests.AfterAll;
begin
  RecursiveDelete(FScratch);
end;

function TLinkFilesTests.Staging(const AProject: string): TLWPTLinkStaging;
begin
  Result.ProjectRoot := FScratch + '/' + AProject;
  Result.StagingRoot := Result.ProjectRoot + '/staging/' + AProject;
  Result.ExecutableDirectory := Result.StagingRoot + '/bin';
  Result.ObjectDirectory := Result.StagingRoot + '/units';
  ForceDirectories(Result.ExecutableDirectory);
  ForceDirectories(Result.ObjectDirectory);
end;

procedure TLinkFilesTests.TestRelocatesOnlyWholeRoots;
begin
  Expect<string>(string(RelocatePaths(
    'LOAD /old/job/units/a.o'#10' .text 0x10 /old/job/units/a.o'#10
    + '(/old/lib/b.o) /old/job/x',
    ['/old/job', '/old'], ['/new/longer/job', '/n'], False)))
    .ToBe('LOAD /new/longer/job/units/a.o'#10
      + ' .text 0x10 /new/longer/job/units/a.o'#10
      + '(/n/lib/b.o) /new/longer/job/x');
  { A longer name, a deeper path and another case are other paths. }
  Expect<string>(string(RelocatePaths(
    '/old/jobs/a.o /mnt/old/job/a.o /OLD/job/a.o /old/job',
    ['/old/job'], ['/new'], False)))
    .ToBe('/old/jobs/a.o /mnt/old/job/a.o /OLD/job/a.o /old/job');
  Expect<string>(string(RelocatePaths('', ['/old'], ['/new'], False)))
    .ToBe('');
end;

procedure TLinkFilesTests.TestRelocatesWindowsSpellings;
begin
  Expect<string>(string(RelocatePaths(
    'LOAD c:/Old\Job\units\a.o'#13#10'LOAD C:\old\jobs\a.o',
    ['C:\old\job'], ['D:\new'], True)))
    .ToBe('LOAD D:\new\units\a.o'#13#10'LOAD C:\old\jobs\a.o');
end;

procedure TLinkFilesTests.TestRestoredMapNamesRestoredObjects;
var
  Artifacts, Restored: TLWPTArtifactArray;
  Bundle, Reason: string;
  Source, Target: TLWPTLinkStaging;
begin
  Source := Staging('first');
  Target := Staging('second');
  WriteTextFile(Source.ExecutableDirectory + '/app.map',
    'LOAD ' + ExpandFileName(Source.ObjectDirectory + '/app.o') + #10
    + 'LOAD ' + ExpandFileName(Source.ProjectRoot + '/lib/c.o') + #10);
  WriteTextFile(Source.ObjectDirectory + '/app.o', 'object');
  WriteTextFile(Source.ObjectDirectory + '/app.ppu', 'unit');

  Artifacts := CollectLinkFiles(Source);
  Bundle := FScratch + '/bundle';
  WriteTestArtifactSet(Source.StagingRoot, Bundle, Artifacts);
  Expect<Boolean>(MaterializeTestArtifactSet(Bundle, Target.StagingRoot,
    Restored, Reason)).ToBe(True);
  RelocateLinkFiles(Target);

  Expect<string>(Trim(StringReplace(ReadBinaryFile(RequireLinkMap(Target)),
    #13, '', [rfReplaceAll]))).ToBe(
    'LOAD ' + ExpandFileName(Target.ObjectDirectory + '/app.o') + #10
    + 'LOAD ' + ExpandFileName(Target.ProjectRoot + '/lib/c.o'));
  Expect<string>(Trim(ReadBinaryFile(Target.ObjectDirectory + '/app.o')))
    .ToBe('object');
  { Only what the linker read is kept, and the note is gone. }
  Expect<Boolean>(FileExists(Target.ObjectDirectory + '/app.ppu'))
    .ToBe(False);
  Expect<Boolean>(FileExists(Target.StagingRoot + '/link-roots'))
    .ToBe(False);
end;

procedure TLinkFilesTests.TestMissingMapIsRefused;
var
  Raised: Boolean;
begin
  Raised := False;
  try
    CollectLinkFiles(Staging('empty'));
  except
    on E: ELWPTError do Raised := Pos('no linker map', E.Message) > 0;
  end;
  Expect<Boolean>(Raised).ToBe(True);
end;

procedure TLinkFilesTests.SetupTests;
begin
  Test('relocation moves whole roots and leaves other paths alone',
    TestRelocatesOnlyWholeRoots);
  Test('relocation reads both separators and any case for Windows',
    TestRelocatesWindowsSpellings);
  Test('a restored map names the restored object files',
    TestRestoredMapNamesRestoredObjects);
  Test('a program without a linker map is refused', TestMissingMapIsRefused);
end;

begin
  TestRunnerProgram.AddSuite(TLinkFilesTests.Create('link files'));
  TestRunnerProgram.Run;
end.

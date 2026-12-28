{ TestPostbuild.Test — [test.postbuild] commands, which `lwpt test` runs on
  each linked test program before the program itself (ADR-0079).

  Every case spawns the CLI against a scratch project. The step leaves a note
  beside the program that it was given, and the program reads it back. }
program TestPostbuild.Test;

{$mode delphi}{$H+}

uses
  Classes,
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.Scratch;

type
  TTestPostbuildIntegration = class(TTestSuite)
  private
    FScratch: string;
    procedure SetupProject(const AStep: string);
    procedure AddProgram(const AName, ANote: string);
    procedure AddStep(const ABody: string);
    function RunTests(const AArguments: array of string): TLwptResult;
  protected
    procedure BeforeAll; override;
    procedure AfterAll; override;
  public
    procedure SetupTests; override;
    procedure TestStepRunsOnCompiledAndCachedPrograms;
    procedure TestStepReadsLinkFiles;
    procedure TestFailedStepFailsItsProgram;
    procedure TestStepTimesOut;
    procedure TestPatternWithoutProgramIsRejected;
  end;

const
  { Long enough to see a surviving child write. }
  SURVIVOR_OBSERVATION_MILLISECONDS = 500;
  { Leaves AText beside the program, and a mark at the program's end. A
    program that already has the mark was not stored as the linker left it.
    macOS refuses to run a signed program whose end changed, so there the
    step signs the program again, which changes it just as well. }
  NOTE_PROCEDURE =
      'procedure Mark(const APath: string);'#10
    + 'const Text: AnsiString = ''changed by step'';'#10
    + 'var Found: AnsiString; Stream: TFileStream;'#10
    + 'begin'#10
    + '  Stream := TFileStream.Create(APath, fmOpenReadWrite);'#10
    + '  try'#10
    + '    SetLength(Found, Length(Text));'#10
    + '    Stream.Seek(-Length(Text), soFromEnd);'#10
    + '    Stream.ReadBuffer(Found[1], Length(Text));'#10
    + '    if Found = Text then Halt(5);'#10
    + '    Stream.WriteBuffer(Text[1], Length(Text));'#10
    + '  finally Stream.Free; end;'#10
    + 'end;'#10
    + 'function Codesign(const AOptions: array of string): string;'#10
    + 'var Status: Integer;'#10
    + 'begin'#10
    + '  RunCommandInDir('''', ''/usr/bin/codesign'', AOptions, Result,'#10
    + '    Status, [poStderrToOutPut]);'#10
    + 'end;'#10
    + 'procedure Resign(const APath: string);'#10
    + 'const Mark = ''Identifier=changed.by.step'';'#10
    + 'begin'#10
    + '  if Pos(Mark, Codesign([''-d'', ''-v'', APath])) > 0 then Halt(5);'#10
    + '  Codesign([''-f'', ''-s'', ''-'', ''-i'', ''changed.by.step'', APath]);'#10
    + '  if Pos(Mark, Codesign([''-d'', ''-v'', APath])) = 0 then Halt(6);'#10
    + 'end;'#10
    + 'procedure Note(const AText: string);'#10
    + 'var Lines: TStringList; Path: string;'#10
    + 'begin'#10
    + '  Path := GetEnvironmentVariable(''LWPT_BUILD_OUTPUT'');'#10
    + '  if not FileExists(Path) then Halt(4);'#10
    + '  {$IFDEF DARWIN} Resign(Path); {$ELSE} Mark(Path); {$ENDIF}'#10
    + '  Lines := TStringList.Create;'#10
    + '  if FileExists(Path + ''.note'') then'#10
    + '    Lines.LoadFromFile(Path + ''.note'');'#10
    + '  Lines.Add(AText);'#10
    + '  Lines.SaveToFile(Path + ''.note'');'#10
    + 'end;'#10;

procedure TTestPostbuildIntegration.BeforeAll;
begin
  FScratch := CreateScratchRoot('test-postbuild');
  SetLwptBinaryPath(ExpandFileName('build/lwpt'));
end;

procedure TTestPostbuildIntegration.AfterAll;
begin
  RecursiveDelete(FScratch);
end;

procedure TTestPostbuildIntegration.SetupProject(const AStep: string);
begin
  RecursiveDelete(FScratch);
  ForceDirectories(FScratch + '/source');
  ForceDirectories(FScratch + '/scripts');
  ForceDirectories(FScratch + '/build');
  WriteTextFile(FScratch + '/lwpt.toml',
    '[package]'#10'name = "test-postbuild"'#10'version = "0.0.0"'#10
    + 'units = ["source"]'#10#10'[test]'#10'timeout-seconds = 60'#10#10
    + '[test.postbuild]'#10
    + 'step = { command = "instantfpc", args = ["scripts/step.pas"]'
    + AStep + ' }'#10);
  WriteTextFile(FScratch + '/source/Helper.pas',
    'unit Helper;'#10'interface'#10'function Answer: Integer;'#10
    + 'implementation'#10'function Answer: Integer;'#10
    + 'begin Answer := 42; end;'#10'end.'#10);
end;

{ Passes only when its step left exactly ANote; '' expects no note. }
procedure TTestPostbuildIntegration.AddProgram(const AName, ANote: string);
begin
  WriteTextFile(FScratch + '/source/' + AName + '.Test.pas',
    'program ' + AName + ';'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses Classes, SysUtils, Helper;'#10
    + 'var Lines: TStringList; Path: string;'#10
    + 'begin'#10
    + '  Lines := TStringList.Create;'#10
    + '  Lines.SaveToFile(''build/' + AName + '.ran'');'#10
    + '  Path := ParamStr(0) + ''.note'';'#10
    + '  if FileExists(Path) then Lines.LoadFromFile(Path);'#10
    + '  WriteLn(''note: '', Trim(Lines.Text));'#10
    + '  if (Trim(Lines.Text) <> ''' + ANote + ''')'#10
    + '    or (Answer <> 42) then Halt(1);'#10
    + 'end.'#10);
end;

procedure TTestPostbuildIntegration.AddStep(const ABody: string);
begin
  WriteTextFile(FScratch + '/scripts/step.pas',
    'program Step;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses Classes, Process, SysUtils;'#10
    + NOTE_PROCEDURE + ABody);
end;

function TTestPostbuildIntegration.RunTests(
  const AArguments: array of string): TLwptResult;
var
  Arguments: array of string;
  i: Integer;
begin
  SetLength(Arguments, Length(AArguments) + 2);
  Arguments[0] := 'test';
  Arguments[1] := '--verbose';
  for i := 0 to High(AArguments) do Arguments[i + 2] := AArguments[i];
  Result := RunLwpt(Arguments, FScratch,
    ['LWPT_CACHE_DIR=' + FScratch + '/cache']);
end;

procedure TTestPostbuildIntegration.TestStepRunsOnCompiledAndCachedPrograms;
const
  TELL_CONTEXT =
      'begin'#10
    + '  Note(GetEnvironmentVariable(''LWPT_BUILD_ENTRY'') + '' '''#10
    + '    + GetEnvironmentVariable(''LWPT_BUILD_MODE'') + '' '''#10
    + '    + LowerCase(GetEnvironmentVariable(''LWPT_BUILD_TARGET_OS''))'#10
    + '    + GetEnvironmentVariable(''LWPT_BUILD_LINK_MAP'')'#10
    + '    + GetEnvironmentVariable(''LWPT_BUILD_PUBLIC_OUTPUT''));'#10
    + 'end.'#10;
var
  Context: string;
  Run: TLwptResult;
begin
  SetupProject('');
  Context := 'source/First.Test.pas dev ' + LowerCase({$I %FPCTARGETOS%});
  AddProgram('First', Context);
  AddStep(TELL_CONTEXT);
  Run := RunTests([]);
  DumpRunFailure('step after a compile', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('cache stored:', Run.Stdout) > 0).ToBe(True);

  Run := RunTests([]);
  DumpRunFailure('step after a cache hit', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('cache hit:', Run.Stdout) > 0).ToBe(True);

  { An inventory starts the program, so it needs the step as well. }
  Run := RunTests(['--inventory']);
  Expect<Boolean>(Pos('note: ' + Context, Run.Stdout + Run.Stderr) > 0)
    .ToBe(True);

  { Another step gives the same reused program another result. }
  AddStep('begin Note(''changed''); end.'#10);
  Run := RunTests([]);
  Expect<Integer>(Run.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('cache hit:', Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('note: changed', Run.Stdout + Run.Stderr) > 0)
    .ToBe(True);

  { The step hears the mode of the run, not always the default one. }
  AddProgram('First', 'source/First.Test.pas release '
    + LowerCase({$I %FPCTARGETOS%}));
  AddStep(TELL_CONTEXT);
  Run := RunTests(['--mode=release']);
  DumpRunFailure('step of a release run', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
end;

procedure TTestPostbuildIntegration.TestStepReadsLinkFiles;
var
  Run: TLwptResult;
begin
  SetupProject(', programs = ["source/Linked.*"], link-files = true');
  AddProgram('Linked', 'map');
  AddProgram('Plain', '');
  AddStep(
      'function Plain(const S: string): string;'#10
    + 'begin'#10
    + '  Result := LowerCase(StringReplace(S, ''\'', ''/'','#10
    + '    [rfReplaceAll]));'#10
    + 'end;'#10
    + 'var Map: TStringList;'#10
    + 'procedure Require(const AName: string);'#10
    + 'var Path: string;'#10
    + 'begin'#10
    + '  Path := ExpandFileName(GetEnvironmentVariable('#10
    + '    ''LWPT_BUILD_OBJECT_DIR'') + ''/'' + AName);'#10
    + '  if not FileExists(Path) then'#10
    + '  begin WriteLn(''no '', Path); Halt(1); end;'#10
    + '  if Pos(Plain(Path), Plain(Map.Text)) = 0 then'#10
    + '  begin WriteLn(''unmapped '', Path); Halt(2); end;'#10
    + 'end;'#10
    + 'begin'#10
    + '  Map := TStringList.Create;'#10
    + '  Map.LoadFromFile(GetEnvironmentVariable(''LWPT_BUILD_LINK_MAP''));'#10
    + '  Require(''Helper.o'');'#10
    + '  Require(''Linked.Test.o'');'#10
    + '  Note(''map'');'#10
    + 'end.'#10);
  Run := RunTests([]);
  DumpRunFailure('link files after a compile', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('cache stored:', Run.Stdout) > 0).ToBe(True);

  Run := RunTests([]);
  DumpRunFailure('link files after a cache hit', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('cache hit:', Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('cache miss:', Run.Stdout) > 0).ToBe(False);
end;

procedure TTestPostbuildIntegration.TestFailedStepFailsItsProgram;
var
  Run: TLwptResult;
begin
  SetupProject(', programs = ["source/Broken.Test.pas"]');
  AddProgram('Broken', '');
  AddProgram('Sound', '');
  AddStep('begin WriteLn(''step output''); Halt(3); end.'#10);
  Run := RunTests([]);
  Expect<Integer>(Run.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('Broken.Test.pas ... FAIL (postbuild "step": exit 3)',
    Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('step output', Run.Stdout + Run.Stderr) > 0)
    .ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/build/Broken.ran')).ToBe(False);
  Expect<Boolean>(FileExists(FScratch + '/build/Sound.ran')).ToBe(True);

  Run := RunTests(['source/Broken.Test.pas']);
  Expect<Integer>(Run.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('cache hit:', Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Pos('FAIL (postbuild "step": exit 3)', Run.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/build/Broken.ran')).ToBe(False);

  { The command's program need not be part of the run. }
  Run := RunTests(['source/Sound.Test.pas']);
  DumpRunFailure('a run without the selected program', Run, 0);
  Expect<Integer>(Run.ExitCode).ToBe(0);
end;

procedure TTestPostbuildIntegration.TestStepTimesOut;
var
  Manifest, Written: string;
  Run: TLwptResult;
begin
  SetupProject('');
  Manifest := ReadBinaryFile(FScratch + '/lwpt.toml');
  WriteTextFile(FScratch + '/lwpt.toml', StringReplace(Manifest,
    'timeout-seconds = 60', 'timeout-seconds = 20', []));
  AddProgram('Waiting', '');
  { The command and its child, which keeps writing, outlast the limit. On macOS
    and the BSDs ParamStr(0) is the step's source file, so the child starts
    through instantfpc there. Elsewhere it is the step's program. On Windows
    a second instantfpc would try to replace that program while it runs, and
    fail. }
  AddStep(
      'var Child: TProcess; Tick: Integer;'#10
    + 'begin'#10
    + '  if ParamStr(1) = ''child'' then'#10
    + '    for Tick := 1 to 3000 do'#10
    + '    begin'#10
    + '      with TFileStream.Create(''build/child.log'','#10
    + '        fmOpenReadWrite or fmShareDenyNone) do'#10
    + '      try Seek(0, soFromEnd); WriteByte(46); finally Free; end;'#10
    + '      Sleep(20);'#10
    + '    end'#10
    + '  else'#10
    + '  begin'#10
    + '    TFileStream.Create(''build/child.log'', fmCreate).Free;'#10
    + '    Child := TProcess.Create(nil);'#10
    + '    Child.Executable := ParamStr(0);'#10
    + '    {$IF DEFINED(UNIX) AND NOT DEFINED(LINUX)}'#10
    + '    Child.Executable := ExeSearch(''instantfpc'','#10
    + '      GetEnvironmentVariable(''PATH''));'#10
    + '    Child.Parameters.Add(''scripts/step.pas'');'#10
    + '    {$ENDIF}'#10
    + '    Child.Parameters.Add(''child'');'#10
    + '    Child.Execute;'#10
    + '    Sleep(60000);'#10
    + '  end;'#10
    + 'end.'#10);
  Run := RunTests([]);
  Expect<Integer>(Run.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('FAIL (postbuild "step": timed out after 20 s)',
    Run.Stdout) > 0).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/build/Waiting.ran')).ToBe(False);
  Written := ReadBinaryFile(FScratch + '/build/child.log');
  Expect<Boolean>(Written <> '').ToBe(True);
  Sleep(SURVIVOR_OBSERVATION_MILLISECONDS);
  Expect<string>(ReadBinaryFile(FScratch + '/build/child.log')).ToBe(Written);
end;

procedure TTestPostbuildIntegration.TestPatternWithoutProgramIsRejected;
var
  Run: TLwptResult;
begin
  SetupProject(', programs = ["source/Renamed.Test.pas"]');
  AddProgram('Any', '');
  AddStep('begin end.'#10);
  Run := RunTests([]);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('"source/Renamed.Test.pas" matches no discovered test '
    + 'program', Run.Stdout + Run.Stderr) > 0).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/build/Any.ran')).ToBe(False);
  Run := RunLwpt(['test', '--list'], FScratch);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('matches no discovered test program',
    Run.Stdout + Run.Stderr) > 0).ToBe(True);
end;

procedure TTestPostbuildIntegration.SetupTests;
begin
  Test('a step runs before a compiled and a reused program',
    TestStepRunsOnCompiledAndCachedPrograms);
  Test('a step reads the link files of a compiled and a reused program',
    TestStepReadsLinkFiles);
  Test('a failed step fails its program without running it',
    TestFailedStepFailsItsProgram);
  Test('a step past the time limit fails its program', TestStepTimesOut);
  Test('a pattern that matches no program is rejected',
    TestPatternWithoutProgramIsRejected);
end;

begin
  TestRunnerProgram.AddSuite(TTestPostbuildIntegration.Create(
    'test postbuild'));
  TestRunnerProgram.Run;
end.

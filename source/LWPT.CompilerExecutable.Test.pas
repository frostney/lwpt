{ Tells the programs of FPC from other commands, whatever their names. }
program LWPT.CompilerExecutable.Test;

{$I Shared.inc}

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  Classes,
  SysUtils,

  LWPT.CompilerExecutable,
  LWPT.Core,
  Tests.ProcessSupport,
  Tests.Scratch,
  TestingPascalLibrary;

type
  TCompilerExecutableTests = class(TTestSuite)
  private
    FRoot: string;
    procedure CopyExecutable(const ASource, AName: string);
    function Kind(const AName: string): Integer;
  public
    procedure BeforeAll; override;
    procedure AfterAll; override;
    procedure SetupTests; override;
    procedure TestCompiler;
    procedure TestWrappers;
    procedure TestReplacedFile;
  end;

{ The compiler that the default fpc command starts. That command can be a
  script on the machine that runs the tests, or the compiler itself, which
  does not know -PB. }
function InstalledCompiler(out ADirectory: string): string;
var
  Output: string;
begin
  if RunChildCommand('', FPCExecutable, ['-PB'], Output) <> 0 then
    Output := FPCExecutable;
  ADirectory := ExtractFilePath(Trim(Output));
  Result := ResolveCompilerExecutable(Trim(Output));
  if Result = '' then raise Exception.Create('no compiler at ' + Output);
end;

procedure TCompilerExecutableTests.BeforeAll;
begin
  FRoot := CreateScratchRoot('compiler-executable');
end;

procedure TCompilerExecutableTests.AfterAll;
begin
  RecursiveDelete(FRoot);
end;

procedure TCompilerExecutableTests.CopyExecutable(const ASource, AName: string);
var
  Source, Target: TFileStream;
begin
  Source := TFileStream.Create(ASource, fmOpenRead or fmShareDenyNone);
  try
    Target := TFileStream.Create(FRoot + '/' + AName, fmCreate);
    try
      Target.CopyFrom(Source, 0);
    finally
      Target.Free;
    end;
  finally
    Source.Free;
  end;
end;

function TCompilerExecutableTests.Kind(const AName: string): Integer;
begin
  Result := Ord(CompilerExecutableKind(FRoot + '/' + AName));
end;

procedure TCompilerExecutableTests.TestCompiler;
var
  Directory, Driver: string;
begin
  CopyExecutable(InstalledCompiler(Directory), 'pinned-3.exe');
  Expect<Integer>(Kind('pinned-3.exe')).ToBe(Ord(cxFPCCompiler));
  { A toolchain keeps its driver beside the compiler. A package can link
    the compiler into another directory than the driver. }
  Driver := Directory + 'fpc' {$IFDEF MSWINDOWS}+ '.exe'{$ENDIF};
  if not FileExists(Driver) then Driver := ResolveCompilerExecutable(TestCompilerExecutable);
  if Driver = '' then Fail('no fpc driver beside ' + Directory + ' or on PATH');
  CopyExecutable(Driver, 'driver.exe');
  Expect<Integer>(Kind('driver.exe')).ToBe(Ord(cxFPCDriver));
end;

procedure TCompilerExecutableTests.TestWrappers;
var
  First: string;
begin
  { FPC built this program too, but it is not FPC. }
  CopyExecutable(ParamStr(0), 'fpc.exe');
  Expect<Integer>(Kind('fpc.exe')).ToBe(Ord(cxOther));
  { The whole text must not end up in this program. }
  First := IntToStr(0);
  WriteTextFile(FRoot + '/ppcx64', '#!/bin/sh'#10'# ' + First + '1002_I_Target OS: $1'#10'exec fpc "$@"'#10);
  Expect<Integer>(Kind('ppcx64')).ToBe(Ord(cxOther));
  WriteTextFile(FRoot + '/empty', '');
  Expect<Integer>(Kind('empty')).ToBe(Ord(cxOther));
  Expect<Integer>(Kind('missing')).ToBe(Ord(cxOther));
  {$IFDEF UNIX}
  { Opening it would wait for a writer. }
  Expect<Integer>(FpMkfifo(FRoot + '/pipe', &755)).ToBe(0);
  Expect<Integer>(Kind('pipe')).ToBe(Ord(cxOther));
  {$ENDIF}
end;

procedure TCompilerExecutableTests.TestReplacedFile;
var
  Directory: string;
begin
  CopyExecutable(InstalledCompiler(Directory), 'shim.exe');
  Expect<Integer>(Kind('shim.exe')).ToBe(Ord(cxFPCCompiler));
  WriteTextFile(FRoot + '/shim.exe', '#!/bin/sh'#10);
  Expect<Integer>(Kind('shim.exe')).ToBe(Ord(cxOther));
end;

procedure TCompilerExecutableTests.SetupTests;
begin
  Test('finds the programs of FPC under any name', TestCompiler);
  Test('treats every other command as a wrapper', TestWrappers);
  Test('looks again when the file changed', TestReplacedFile);
end;

begin
  TestRunnerProgram.AddSuite(TCompilerExecutableTests.Create('CompilerExecutable'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

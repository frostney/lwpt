{ ReleaseStrip.E2E.Test — a release build keeps its -Xs through the public CLI.
  FPC reads -XX- as -XX followed by -X-, which resets every linker option. }
program ReleaseStrip.E2E.Test;

{$mode delphi}{$H+}

uses
  Classes,
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.Scratch;

type
  TLWPTReleaseStrip = class(TTestSuite)
  private
    FRoot, FManifest: string;
    procedure Save(const AFlags, ATest: string);
    procedure ExpectRefusal(const ARun: TLwptResult; const AFlag: string);
  public
    procedure BeforeEach; override;
    procedure AfterEach; override;
    procedure SetupTests; override;
    procedure TestBuild;
    procedure TestTest;
  end;

const
  Project = '[package]'#10'name = "demo"'#10'version = "1.0.0"'#10
    + 'units = ["src"]'#10'[build]'#10
    + 'app = { source = "src/main.pas", output = "build/app", flags = [%s] }'#10;

procedure TLWPTReleaseStrip.BeforeEach;
begin
  FRoot := CreateScratchRoot('releasestrip') + '/project';
  FManifest := FRoot + '/'
    + ChangeFileExt(ExtractFileName(LwptBinaryPath), '') + '.toml';
  WriteTextFile(FRoot + '/src/main.pas',
    'program Demo; begin WriteLn(''demo'') end.'#10);
  WriteTextFile(FRoot + '/tests/Probe.Test.pas',
    'program Probe; begin end.'#10);
end;

procedure TLWPTReleaseStrip.AfterEach;
begin
  RecursiveDelete(ExtractFileDir(FRoot));
end;

procedure TLWPTReleaseStrip.Save(const AFlags, ATest: string);
var
  Run: TLwptResult;
begin
  WriteTextFile(FManifest, Format(Project, [AFlags]) + ATest);
  Run := RunLwpt(['install'], FRoot);
  if Run.ExitCode <> 0 then Fail(Run.Stdout + Run.Stderr);
end;

procedure TLWPTReleaseStrip.ExpectRefusal(const ARun: TLwptResult;
  const AFlag: string);
begin
  Expect<Boolean>(ARun.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('extra argument "' + AFlag + '" resets every linker '
    + 'option, the -Xs of a release build among them', ARun.Stdout
    + ARun.Stderr) > 0).ToBe(True);
  Expect<Boolean>(Pos('write -XS to link without smart linking, or -Xs- to '
    + 'keep the symbol table', ARun.Stdout + ARun.Stderr) > 0).ToBe(True);
end;

{ An ELF section-name table names .symtab only while the symbol table is
  there. }
function KeepsSymbolTable(const APath: string): Boolean;
var
  Bytes: TBytesStream;
  Content: RawByteString;
begin
  Bytes := TBytesStream.Create;
  try
    Bytes.LoadFromFile(APath);
    SetLength(Content, Bytes.Size);
    if Bytes.Size > 0 then Move(Bytes.Bytes[0], Content[1], Bytes.Size);
  finally
    Bytes.Free;
  end;
  Result := Pos('.symtab', Content) > 0;
end;

procedure TLWPTReleaseStrip.TestBuild;
var
  Run: TLwptResult;
begin
  Save('"-CX-", "-XX-"', '');
  Run := RunLwpt(['build', '--mode', 'release'], FRoot);
  ExpectRefusal(Run, '-XX-');
  Expect<Boolean>(FileExists(ExpectedExe(FRoot + '/build/app'))).ToBe(False);

  Save('"-CX-", "-XS"', '');
  Run := RunLwpt(['build', '--mode', 'release'], FRoot);
  if Run.ExitCode <> 0 then Fail(Run.Stdout + Run.Stderr);
  Expect<Boolean>(FileExists(ExpectedExe(FRoot + '/build/app'))).ToBe(True);
  {$IF DEFINED(UNIX) AND NOT DEFINED(DARWIN)}
  Expect<Boolean>(KeepsSymbolTable(FRoot + '/build/app')).ToBe(False);

  { -Xs- still keeps the symbol table on purpose. }
  Save('"-CX-", "-XX-", "-Xs-"', '');
  Run := RunLwpt(['build', '--mode', 'release'], FRoot);
  if Run.ExitCode <> 0 then Fail(Run.Stdout + Run.Stderr);
  Expect<Boolean>(KeepsSymbolTable(FRoot + '/build/app')).ToBe(True);
  {$ENDIF}
end;

procedure TLWPTReleaseStrip.TestTest;
var
  Run: TLwptResult;
begin
  Save('', '[test]'#10'flags = ["-XX-"]'#10);
  ExpectRefusal(RunLwpt(['test', '--mode', 'release'], FRoot), '-XX-');
  { A dev build adds no -Xs to lose. }
  Run := RunLwpt(['test'], FRoot);
  if Run.ExitCode <> 0 then Fail(Run.Stdout + Run.Stderr);
end;

procedure TLWPTReleaseStrip.SetupTests;
begin
  Test('a release build refuses -XX- and strips with -XS', TestBuild);
  Test('a release test run refuses -XX- in [test] flags', TestTest);
end;

begin
  TestRunnerProgram.AddSuite(TLWPTReleaseStrip.Create('release strip'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

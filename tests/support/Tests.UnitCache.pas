{ A small project whose compiled units the tests edit, restore and reuse,
  and a compiler wrapper that controls metadata and selected failures. }
unit Tests.UnitCache;

{$mode delphi}{$H+}

interface

uses
  TestingPascalLibrary;

const
  Manifest = '[package]'#10'name = "units"'#10'version = "1.0.0"'#10
    + 'units = ["src"]'#10'[build]'#10
    + 'demo = { source = "src/main.pas", output = "build/demo" }'#10;
  ProgramBody = ' uses Bridge, Side; begin WriteLn(''total='', Mirror + Echo); end.'#10;

type
  TLWPTUnitCacheFixture = class(TTestSuite)
  protected
    FRoot, FTool, FCache: string;
    procedure Provider(const AValue: Integer; const AType: string = 'Integer');
    function Invoke(const AArgs: array of string; const AFault: string = '';
      const AExitCode: Integer = 0): string;
    procedure Compilations(const AText, AFile: string; const ACount: Integer);
    procedure CheckCold(const AText: string);
    procedure UseWrapper;
    function InstalledCompilerConfig: string;
  public
    procedure BeforeEach; override;
    procedure AfterEach; override;
  end;

{ UseWrapper installs a copy of the test program as the compiler. A program
  that uses it calls this first; in such a copy it does not return. }
procedure RunCompilerCopy;

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  Classes,
  StrUtils,
  SysUtils,

  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch;

procedure TLWPTUnitCacheFixture.Provider(const AValue: Integer; const AType: string);
var
  Path: string;
begin
  Path := FRoot + '/src/Provider.pas';
  WriteTextFile(Path, 'unit Provider; {$mode delphi} interface function Get: ' + AType
    + '; implementation function Get: ' + AType + '; begin Result := ' + IntToStr(AValue)
    + ' end; end.'#10);
  { All edits have the same old timestamp, including the first version. }
  SetFileModificationTime(Path, 1650000000, 0);
end;

function TLWPTUnitCacheFixture.Invoke(const AArgs: array of string; const AFault: string;
  const AExitCode: Integer): string;
var
  Run: TLwptResult;
  Env: TStringArray;
begin
  Env := TStringArray.Create(UpperCase(FTool) + '_CACHE_DIR=' + FCache,
    UpperCase(FTool) + '_TEST_UNIT_INTERNAL_ERROR=' + AFault);
  if AFault = '' then Run := RunLwpt(AArgs, FRoot, Env)
  else Run := RunLwptTesting(AArgs, FRoot, Env);
  Result := Run.Stdout + Run.Stderr;
  if AFault = 'always' then Expect<Boolean>(Run.ExitCode <> 0).ToBe(True)
  else if Run.ExitCode <> AExitCode then Fail(Result);
end;

procedure TLWPTUnitCacheFixture.BeforeEach;
begin
  FTool := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  FRoot := CreateScratchRoot('unit-cache') + '/project with spaces';
  FCache := ExtractFileDir(FRoot) + '/objects';
  WriteTextFile(FRoot + '/' + FTool + '.toml', Manifest);
  Provider(42);
  WriteTextFile(FRoot + '/src/Bridge.pas', 'unit Bridge; {$mode delphi} interface '
    + 'function Mirror: Integer; implementation uses Provider; '
    + 'function Mirror: Integer; begin Result := Get end; end.'#10);
  WriteTextFile(FRoot + '/src/Side.pas', 'unit Side; {$mode delphi} interface '
    + 'function Echo: Integer; implementation function Echo: Integer; '
    + 'begin Result := {$i Value.inc} end; end.'#10);
  WriteTextFile(FRoot + '/src/Value.inc', '10'#10);
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo;' + ProgramBody);
  Invoke(['install']);
end;

procedure TLWPTUnitCacheFixture.AfterEach;
begin
  RecursiveDelete(ExtractFileDir(FRoot));
end;

procedure TLWPTUnitCacheFixture.Compilations(const AText, AFile: string; const ACount: Integer);
var
  Lines: TStringList;
  Line: string;
  Count: Integer;
begin
  Count := 0;
  Lines := TStringList.Create;
  try
    Lines.Text := AText;
    for Line in Lines do
      if StartsText('Compiling ', Line) and EndsText(AFile, Line) then Inc(Count);
    if Count <> ACount then Fail(Format('expected %d compiles of %s, got %d'#10'%s',
      [ACount, AFile, Count, AText]));
  finally
    Lines.Free;
  end;
end;

procedure TLWPTUnitCacheFixture.CheckCold(const AText: string);
begin
  Expect<Integer>(Pos('unit cache: restored', AText)).ToBe(0);
  Compilations(AText, 'Provider.pas', 1);
  Compilations(AText, 'Bridge.pas', 1);
  Compilations(AText, 'Side.pas', 1);
end;

{ A compiler command under the FPC name. Answer capability probes with
  independently changeable metadata and forward real compilation. }
procedure RunCompiler;
var
  I: Integer;
  Args: TStringArray;
  Exe, Mode, Build, Chunk, Captured: string;
  Code: Integer;
  Trace: Boolean;
begin
  Mode := Trim(ReadBinaryFile('../mode'));
  Build := Trim(ReadBinaryFile('../identity'));
  Trace := False;
  for I := 1 to ParamCount do
  begin
    if ParamStr(I) = '-iV' then
    begin
      WriteLn({$I %FPCVERSION%}, ' ', LowerCase({$I %FPCTARGETOS%}), ' ',
        LowerCase({$I %FPCTARGETCPU%}), ' ', {$I %FPCVERSION%}, '-', Build, ' 2026/01/01');
      Halt(0);
    end;
    if ParamStr(I) = '-vt' then Trace := True;
  end;
  if (Mode = 'large') and Trace then
  begin
    Chunk := StringOfChar('x', 65536);
    for I := 1 to 257 do Write(Chunk);
    Halt(1);
  end;
  if Mode = 'internal' then
  begin
    WriteTextFile('../mode', 'normal');
    WriteLn('Using Demo.pas(3,1) Fatal: Internal error 200611031');
    Halt(1);
  end;
  if Mode = 'change' then
  begin
    WriteTextFile('../identity', 'next');
    WriteLn('Fatal: Internal error 200611031');
    Halt(1);
  end;
  SetLength(Args, ParamCount + 1);
  Args[0] := '-d' + Trim(ReadBinaryFile('tools/feature.pas'));
  if (Mode = 'operand') and SameText(ExtractFileName(ParamStr(ParamCount)), 'A.Test.pas') then
    Args[0] := '-dSWITCHED';
  if Mode = 'flat' then Args[0] := '-Mdelphi';
  for I := 1 to ParamCount do Args[I] := ParamStr(I);
  Exe := TestCompilerExecutable;
  if ExtractFileDir(Exe) = '' then Exe := ExeSearch(Exe, GetEnvironmentVariable('PATH'));
  if Mode = 'omit' then Halt(0);
  Code := RunChildCommand('', Exe, Args, Captured);
  Write(Captured);
  if (Code = 0) and (Mode = 'config') then
  begin
    WriteTextFile('../selector.cfg', '-dSWITCHED'#10);
    WriteTextFile('../mode', 'normal');
  end;
  if (Code = 0) and (Mode = 'zero') then
    WriteLn('Using Demo.pas(3,1) Error: rejected after linking');
  if (Code = 0) and (Mode = 'discard') then
  begin
    WriteTextFile('../mode', 'omit');
    WriteLn('Fatal: Internal error 200611031');
    Halt(1);
  end;
  Halt(Code);
end;

procedure TLWPTUnitCacheFixture.UseWrapper;
var
  Exe: string;
  Source, Target: TFileStream;
begin
  WriteTextFile(FRoot + '/../mode', 'normal');
  WriteTextFile(FRoot + '/../identity', 'current');
  WriteTextFile(FRoot + '/tools/feature.pas', 'PLAIN');
  { The session and project can be on different volumes. }
  Exe := ExpectedExe(FRoot + '/tools/fpc');
  Source := TFileStream.Create(ParamStr(0), fmOpenRead or fmShareDenyNone);
  try
    Target := TFileStream.Create(Exe, fmCreate);
    try
      Target.CopyFrom(Source, 0);
    finally
      Target.Free;
    end;
  finally
    Source.Free;
  end;
  {$IFDEF UNIX}
  if FpChmod(Exe, &755) <> 0 then RaiseLastOSError;
  {$ENDIF}
  WriteTextFile(FRoot + '/' + FTool + '.toml', Manifest
    + '[compiler]'#10'default = "fixture"'#10'[compiler.profiles.fixture]'#10
    + 'driver = "fpc"'#10'command = "' + ExpectedExe('tools/fpc') + '"'#10
    + 'inputs = ["tools/feature.pas"]'#10);
end;

function TLWPTUnitCacheFixture.InstalledCompilerConfig: string;
const
  Prefix = 'Reading options from file ';
var
  Lines: TStringList;
  Log, Line: string;
begin
  { Reuse the installed compiler's own RTL and linker settings. Only the
    copy in the scratch directory changes. }
  if RunChildCommand(FRoot, TestCompilerExecutable, ['-vt', '-h'], Log) <> 0 then Fail(Log);
  Result := '';
  Lines := TStringList.Create;
  try
    Lines.Text := Log;
    for Line in Lines do
      if StartsStr(Prefix, Line) then
      begin
        Result := ReadBinaryFile(Copy(Line, Length(Prefix) + 1, MaxInt));
        Break;
      end;
  finally
    Lines.Free;
  end;
  if Result = '' then Fail('could not find the compiler configuration in ' + Log);
end;

procedure RunCompilerCopy;
begin
  if MatchText(ChangeFileExt(ExtractFileName(ParamStr(0)), ''), ['fpc', 'pinned']) then RunCompiler;
end;

end.

{ CLIUnitClosure.Test — a host of the cli package links no Generics.* unit,
  compiles without Free Pascal warnings, and can compile the package with
  UnicodeString as its string type.

  Every unit a program uses is linked into it and initialized at every
  start. Generics.Collections brings a closure of its own (with FPC 3.2.2
  on Linux and macOS: Generics.MemoryExpanders, Generics.Defaults,
  Generics.Helpers, Generics.Strings, Generics.Hashes, Variants, VarUtils)
  that costs a host start-up time, peak memory and binary size even when
  the host never uses a generic collection (#419). This program compiles a
  probe host that uses every unit in packages/cli/source with the real
  compiler under `-vu` (failing when any Generics.* unit is registered) and
  under `-vw`, along with every `packages/cli/source/*.Test.pas` program
  under `-vw` (failing when any source warning is reported, #578).

  The package's own test programs also run compiled with
  -dCLI_UNICODE_STRINGS, the build a host in a Unicode mode asks for (#629).
  `lwpt test` runs them without it. A probe in delphiunicode mode that
  uses every unit and overrides an option method compiles with the define
  and must not compile without it, so the define cannot lose its effect
  unnoticed.

  Canary probes prove both detections: one uses Generics.Collections directly,
  and one leaves a dynamic-array Result uninitialized before SetLength, so
  either guard fails instead of passing vacuously if compiler output changes. }

program CLIUnitClosure.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  cthreads,
  {$ENDIF}
  Classes,
  SysUtils,

  TestingPascalLibrary,
  Tests.ProcessSupport,
  Tests.Scratch;

const
  CLI_SOURCE = 'packages/cli/source';
  TESTING_SOURCE = 'packages/testing/source';
  { How the compiler reports, under -vu, each unit a compilation uses. }
  REGISTERED_UNIT_MARKER = 'Registering new unit ';
  FORBIDDEN_UNIT_PREFIX = 'GENERICS.';
  { Selects UnicodeString in packages/cli/source/Shared.inc. }
  UNICODE_STRINGS_FLAG = '-dCLI_UNICODE_STRINGS';

type
  TCLIUnitClosure = class(TTestSuite)
  private
    FScratch: string;
    function CompileFileLog(const AName, ASourceFile, AVerbosityFlag: string;
      const AExtraUnitPath: string = ''): string;
    function CompileProbeLog(const AName, ASource,
      AVerbosityFlag: string): string;
    function CompileProbe(const AName, AUsesList: string): TStringList;
  protected
    procedure BeforeAll; override;
    procedure AfterAll; override;
  public
    procedure SetupTests; override;
    procedure TestCanaryRegistersGenericsCollections;
    procedure TestCLIPackageRegistersNoGenericsUnit;
    procedure TestCanaryReportsUninitializedManagedResult;
    procedure TestCLIPackageCompilesWithoutWarnings;
    procedure TestCLITestProgramsCompileWithoutWarnings;
    procedure TestUnicodeHostOverridesOptionMethods;
    procedure TestCLITestProgramsPassWithUnicodeStrings;
  end;

{ The package's units, from the file names in its source directory, test
  programs left out, so a new unit is covered without editing this list. }
function CLIPackageUnits: TStringList;
var
  Search: TSearchRec;
begin
  Result := TStringList.Create;
  Result.Sorted := True;
  if FindFirst(CLI_SOURCE + '/*.pas', faAnyFile, Search) = 0 then
  try
    repeat
      if not SameText(Copy(Search.Name, Length(Search.Name) - 8, 9),
        '.Test.pas') then
        Result.Add(ChangeFileExt(Search.Name, ''));
    until FindNext(Search) <> 0;
  finally
    FindClose(Search);
  end;
end;

{ Every *.Test.pas program in the cli package's source directory, sorted. }
function CLITestPrograms: TStringList;
var
  Search: TSearchRec;
begin
  Result := TStringList.Create;
  Result.Sorted := True;
  if FindFirst(CLI_SOURCE + '/*.Test.pas', faAnyFile, Search) = 0 then
  try
    repeat
      Result.Add(Search.Name);
    until FindNext(Search) <> 0;
  finally
    FindClose(Search);
  end;
end;

{ The upper-case unit names the compiler registered, in its order. }
function RegisteredUnits(const ALog: string): TStringList;
var
  Lines: TStringList;
  Index, MarkerAt: Integer;
  Line: string;
begin
  Result := TStringList.Create;
  Lines := TStringList.Create;
  try
    Lines.Text := ALog;
    for Index := 0 to Lines.Count - 1 do
    begin
      Line := Lines[Index];
      MarkerAt := Pos(REGISTERED_UNIT_MARKER, Line);
      if MarkerAt > 0 then
        Result.Add(UpperCase(Trim(Copy(Line,
          MarkerAt + Length(REGISTERED_UNIT_MARKER), MaxInt))));
    end;
  finally
    Lines.Free;
  end;
end;

{ Every file name in packages/cli/source, sorted, so warning checks over test
  programs stay scoped to cli files rather than dependency units on -Fu. }
function CLISourceFiles: TStringList;
var
  Search: TSearchRec;
begin
  Result := TStringList.Create;
  Result.Sorted := True;
  Result.CaseSensitive := False;
  if FindFirst(CLI_SOURCE + '/*', faAnyFile, Search) = 0 then
  try
    repeat
      if (Search.Attr and faDirectory) = 0 then
        Result.Add(Search.Name);
    until FindNext(Search) <> 0;
  finally
    FindClose(Search);
  end;
end;

{ Whether a source warning line names a file in AAllowedFiles. When
  AAllowedFiles is nil, every source warning line matches. }
function WarningMatchesFiles(const ALine: string;
  const AAllowedFiles: TStringList): Boolean;
var
  ParenAt: Integer;
  FileName: string;
begin
  if not Assigned(AAllowedFiles) then
    Exit(True);
  ParenAt := Pos('(', ALine);
  if ParenAt <= 1 then
    Exit(False);
  FileName := ExtractFileName(Copy(ALine, 1, ParenAt - 1));
  Result := AAllowedFiles.IndexOf(FileName) >= 0;
end;

{ The compiler warning lines reported at source positions in ALog, optionally
  filtered to files listed in AAllowedFiles. }
function SourceWarnings(const ALog: string;
  const AAllowedFiles: TStringList = nil): string;
var
  Lines: TStringList;
  Index: Integer;
  Line: string;
begin
  Result := '';
  Lines := TStringList.Create;
  try
    Lines.Text := ALog;
    for Index := 0 to Lines.Count - 1 do
    begin
      Line := Trim(Lines[Index]);
      if (Pos(') Warning: ', Line) > 0) and
         WarningMatchesFiles(Line, AAllowedFiles) then
      begin
        if Result <> '' then
          Result := Result + #10;
        Result := Result + Line;
      end;
    end;
  finally
    Lines.Free;
  end;
end;

procedure TCLIUnitClosure.BeforeAll;
begin
  FScratch := CreateScratchRoot('cli-unit-closure');
end;

procedure TCLIUnitClosure.AfterAll;
begin
  RecursiveDelete(FScratch);
end;

{ Compiles ASourceFile uncached without linking, using AVerbosityFlag and
  optional extra unit/include path, and returns the full compiler log.
  Fails the case when it does not compile. }
function TCLIUnitClosure.CompileFileLog(const AName, ASourceFile,
  AVerbosityFlag, AExtraUnitPath: string): string;
var
  Directory, CLISource, Log: string;
  Args: array of string;
  ExitStatus: Integer;
begin
  Directory := FScratch + '/' + AName;
  CLISource := ExpandFileName(CLI_SOURCE);
  ForceDirectories(Directory + '/units');
  if AExtraUnitPath <> '' then
    Args := ['-B', '-Cn', AVerbosityFlag, '-Fu' + CLISource, '-Fi' + CLISource,
      '-Fu' + AExtraUnitPath, '-Fi' + AExtraUnitPath,
      '-FU' + Directory + '/units', ASourceFile]
  else
    Args := ['-B', '-Cn', AVerbosityFlag, '-Fu' + CLISource, '-Fi' + CLISource,
      '-FU' + Directory + '/units', ASourceFile];
  ExitStatus := RunChildCommand(Directory, TestCompilerExecutable, Args, Log);
  if ExitStatus <> 0 then
    Fail(Format('probe %s did not compile (exit %d):'#10'%s',
      [AName, ExitStatus, CapturedOutputTail(Log)]));
  Result := Log;
end;

{ Writes ASource to a probe program under FScratch/AName, compiles it
  uncached with AVerbosityFlag, and returns the compiler log. }
function TCLIUnitClosure.CompileProbeLog(const AName, ASource,
  AVerbosityFlag: string): string;
var
  Directory: string;
begin
  Directory := FScratch + '/' + AName;
  ForceDirectories(Directory);
  WriteTextFile(Directory + '/probe.pas', ASource);
  Result := CompileFileLog(AName, 'probe.pas', AVerbosityFlag);
end;

{ Compiles a program that uses AUsesList, without linking, and returns the
  units the compiler registered for it. }
function TCLIUnitClosure.CompileProbe(const AName,
  AUsesList: string): TStringList;
var
  Log: string;
begin
  Log := CompileProbeLog(AName,
      'program Probe;'#10
    + '{$mode delphi}{$H+}'#10
    + 'uses ' + AUsesList + ';'#10
    + 'begin'#10
    + 'end.'#10,
    '-vu');
  Result := RegisteredUnits(Log);
end;

procedure TCLIUnitClosure.TestCanaryRegistersGenericsCollections;
var
  Units: TStringList;
begin
  Units := CompileProbe('canary', 'Generics.Collections');
  try
    Expect<Boolean>(Units.IndexOf('GENERICS.COLLECTIONS') >= 0).ToBe(True);
  finally
    Units.Free;
  end;
end;

procedure TCLIUnitClosure.TestCLIPackageRegistersNoGenericsUnit;
var
  PackageUnits, Units: TStringList;
  Index: Integer;
  Missing, Forbidden: string;
begin
  PackageUnits := CLIPackageUnits;
  Units := nil;
  try
    Expect<Boolean>(PackageUnits.IndexOf('CLI.Options') >= 0).ToBe(True);
    PackageUnits.Delimiter := ',';
    PackageUnits.StrictDelimiter := True;
    Units := CompileProbe('cli-package', PackageUnits.DelimitedText);

    Missing := '';
    for Index := 0 to PackageUnits.Count - 1 do
      if Units.IndexOf(UpperCase(PackageUnits[Index])) < 0 then
        Missing := Missing + ' ' + PackageUnits[Index];
    Expect<string>(Missing).ToBe('');

    Forbidden := '';
    for Index := 0 to Units.Count - 1 do
      if Copy(Units[Index], 1, Length(FORBIDDEN_UNIT_PREFIX))
         = FORBIDDEN_UNIT_PREFIX then
        Forbidden := Forbidden + ' ' + Units[Index];
    Expect<string>(Forbidden).ToBe('');
  finally
    Units.Free;
    PackageUnits.Free;
  end;
end;

procedure TCLIUnitClosure.TestCanaryReportsUninitializedManagedResult;
var
  Log, Warnings: string;
begin
  Log := CompileProbeLog('warning-canary',
      'program Probe;'#10
    + '{$mode delphi}{$H+}'#10
    + 'type TStrings = array of string;'#10
    + 'function MakeOne: TStrings;'#10
    + 'begin'#10
    + '  SetLength(Result, 1);'#10
    + '  Result[0] := ''ok'';'#10
    + 'end;'#10
    + 'begin'#10
    + '  if Length(MakeOne) = 0 then ;'#10
    + 'end.'#10,
    '-vw');
  Warnings := SourceWarnings(Log);
  Expect<Boolean>(Pos('does not seem to be initialized', Warnings) > 0).ToBe(True);
end;

procedure TCLIUnitClosure.TestCLIPackageCompilesWithoutWarnings;
var
  PackageUnits: TStringList;
  Log: string;
begin
  PackageUnits := CLIPackageUnits;
  try
    PackageUnits.Delimiter := ',';
    PackageUnits.StrictDelimiter := True;
    Log := CompileProbeLog('cli-warnings',
        'program Probe;'#10
      + '{$mode delphi}{$H+}'#10
      + 'uses ' + PackageUnits.DelimitedText + ';'#10
      + 'begin'#10
      + 'end.'#10,
      '-vw');
    Expect<string>(SourceWarnings(Log)).ToBe('');
  finally
    PackageUnits.Free;
  end;
end;

procedure TCLIUnitClosure.TestCLITestProgramsCompileWithoutWarnings;
var
  Programs, AllowedFiles: TStringList;
  CLISource, TestingSource, Log, Warnings, AllWarnings: string;
  Index: Integer;
begin
  Programs := CLITestPrograms;
  AllowedFiles := CLISourceFiles;
  try
    Expect<Boolean>(Programs.Count > 0).ToBe(True);
    CLISource := ExpandFileName(CLI_SOURCE);
    TestingSource := ExpandFileName(TESTING_SOURCE);
    AllWarnings := '';
    for Index := 0 to Programs.Count - 1 do
    begin
      Log := CompileFileLog('cli-test-' + IntToStr(Index),
        CLISource + '/' + Programs[Index], '-vw', TestingSource);
      Warnings := SourceWarnings(Log, AllowedFiles);
      if Warnings <> '' then
      begin
        if AllWarnings <> '' then
          AllWarnings := AllWarnings + #10;
        AllWarnings := AllWarnings + Programs[Index] + ': ' + Warnings;
      end;
    end;
    Expect<string>(AllWarnings).ToBe('');
  finally
    AllowedFiles.Free;
    Programs.Free;
  end;
end;

procedure TCLIUnitClosure.TestUnicodeHostOverridesOptionMethods;
var
  CLISource, Directory, Log: string;
  PackageUnits: TStringList;

  function CompileWith(const AFlag: string): Integer;
  begin
    Result := RunChildCommand(Directory, TestCompilerExecutable,
      ['-B', '-Cn', AFlag, '-Fu' + CLISource, '-Fi' + CLISource,
       '-FU' + Directory, 'probe.pas'], Log);
  end;

begin
  CLISource := ExpandFileName(CLI_SOURCE);
  Directory := FScratch + '/unicode-host';
  ForceDirectories(Directory);
  PackageUnits := CLIPackageUnits;
  try
    PackageUnits.Delimiter := ',';
    PackageUnits.StrictDelimiter := True;
    WriteTextFile(Directory + '/probe.pas',
        'program Probe;'#10
      + '{$mode delphiunicode}{$H+}'#10
      + 'uses ' + PackageUnits.DelimitedText + ';'#10
      + 'type'#10
      + '  TOwnOption = class(TStringOption)'#10
      + '    procedure Apply(const AValue: string); override;'#10
      + '  end;'#10
      + 'procedure TOwnOption.Apply(const AValue: string);'#10
      + 'begin'#10
      + '  inherited Apply(AValue);'#10
      + 'end;'#10
      + 'begin'#10
      + 'end.'#10);
  finally
    PackageUnits.Free;
  end;
  if CompileWith(UNICODE_STRINGS_FLAG) <> 0 then
    Fail('the Unicode host did not compile:'#10 + CapturedOutputTail(Log));
  { A define the package does not know: the default string type. }
  Expect<Boolean>(CompileWith('-dCLI_DEFAULT_STRINGS') <> 0).ToBe(True);
  Expect<Boolean>(Pos('Apply', Log) > 0).ToBe(True);
end;

procedure TCLIUnitClosure.TestCLITestProgramsPassWithUnicodeStrings;
var
  Programs: TStringList;
  CLISource, Directory, Executable, Log, TestingSource: string;
  ExitStatus, Index: Integer;
begin
  Programs := CLITestPrograms;
  try
    Expect<Boolean>(Programs.Count > 0).ToBe(True);
    CLISource := ExpandFileName(CLI_SOURCE);
    TestingSource := ExpandFileName(TESTING_SOURCE);
    { One directory for all, without -B: the units are compiled once. }
    Directory := FScratch + '/unicode';
    ForceDirectories(Directory);
    for Index := 0 to Programs.Count - 1 do
    begin
      Executable := Directory + '/' + ChangeFileExt(Programs[Index], '')
        {$IFDEF WINDOWS} + '.exe' {$ENDIF};
      ExitStatus := RunChildCommand(Directory, TestCompilerExecutable,
        [UNICODE_STRINGS_FLAG, '-Fu' + CLISource, '-Fi' + CLISource,
         '-Fu' + TestingSource, '-Fi' + TestingSource, '-FU' + Directory,
         '-o' + Executable, CLISource + '/' + Programs[Index]], Log);
      if ExitStatus <> 0 then
        Fail(Format('%s did not compile (exit %d):'#10'%s',
          [Programs[Index], ExitStatus, CapturedOutputTail(Log)]));
      ExitStatus := RunChildCommand('', Executable, [], Log);
      if ExitStatus <> 0 then
        Fail(Format('%s failed (exit %d):'#10'%s',
          [Programs[Index], ExitStatus, CapturedOutputTail(Log)]));
    end;
  finally
    Programs.Free;
  end;
end;

procedure TCLIUnitClosure.SetupTests;
begin
  Test('a probe that uses Generics.Collections registers it',
    TestCanaryRegistersGenericsCollections);
  Test('a host of every cli package unit registers no Generics.* unit',
    TestCLIPackageRegistersNoGenericsUnit);
  Test('a probe with an uninitialized managed result reports a warning',
    TestCanaryReportsUninitializedManagedResult);
  Test('a host of every cli package unit compiles without warnings',
    TestCLIPackageCompilesWithoutWarnings);
  Test('every cli test program compiles without warnings',
    TestCLITestProgramsCompileWithoutWarnings);
  Test('a Unicode-mode host overrides option methods only with the define',
    TestUnicodeHostOverridesOptionMethods);
  Test('every cli test program passes with UnicodeString as its string type',
    TestCLITestProgramsPassWithUnicodeStrings);
end;

begin
  TestRunnerProgram.AddSuite(TCLIUnitClosure.Create(
    'CLIUnitClosure: the cli package links no Generics.* unit, emits no warnings and has a Unicode build'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

{ LWPT.BuildOutput.Test — the published and recorded names of a build entry
  on each kind of target. }
program LWPT.BuildOutput.Test;

{$I Shared.inc}

uses
  SysUtils,

  LWPT.BuildOutput,
  LWPT.BuildRequest,
  LWPT.CompilerDriver,
  LWPT.CompilerDriver.FPC,
  LWPT.Core,
  LWPT.Manifest,
  TestingPascalLibrary;

type
  TBuildOutputTests = class(TTestSuite)
  private
    FRoot: string;
    function Entry(const AFields: string): TLWPTBuildEntry;
    function Request(const AFields, AOS: string): TLWPTBuildRequest;
    procedure Refuse(const AFields, AMessage: string);
  protected
    procedure BeforeAll; override;
  public
    procedure SetupTests; override;
    procedure TestDerivedNames;
    procedure TestDeclaredFileName;
    procedure TestRecordedNames;
    procedure TestUnknownTarget;
    procedure TestPrograms;
    procedure TestInvalidDeclarations;
  end;

procedure TBuildOutputTests.BeforeAll;
begin
  FRoot := ExpandFileName('build/tests/tmp/build-output');
  ForceDirectories(FRoot);
end;

function TBuildOutputTests.Entry(const AFields: string): TLWPTBuildEntry;
var
  Path: string;
  Text: TextFile;
begin
  Path := FRoot + '/entry.toml';
  AssignFile(Text, Path);
  Rewrite(Text);
  try
    Write(Text, '[package]'#10'name = "demo"'#10'version = "1.4.0"'#10
      + '[build]'#10'probe = { source = "src/Probe.Main.pas"'
      + AFields + ' }'#10);
  finally
    CloseFile(Text);
  end;
  Result := LoadManifest(Path).BuildEntries[0];
end;

function TBuildOutputTests.Request(const AFields, AOS: string):
  TLWPTBuildRequest;
var
  Driver: TLWPTFPCCompilerDriver;
  Target: TLWPTTarget;
begin
  Target := Default(TLWPTTarget);
  Target.OS := AOS;
  Target.Architecture := 'x86_64';
  Driver := TLWPTFPCCompilerDriver.Create('unused');
  try
    Result := CreateEntryRequestForTarget(Driver, Entry(AFields), Target);
  finally
    Driver.Free;
  end;
end;

procedure TBuildOutputTests.Refuse(const AFields, AMessage: string);
var
  Raised: string;
begin
  Raised := '';
  try
    Entry(AFields);
  except
    on E: EManifestError do Raised := E.Message;
  end;
  Expect<string>(Copy(Raised, Pos(AMessage, Raised), Length(AMessage)))
    .ToBe(AMessage);
end;

procedure TBuildOutputTests.TestDerivedNames;
var
  Plain, Versioned: TLWPTBuildEntry;
begin
  Plain := Entry(', output = "build/goccia", kind = "library"');
  Expect<string>(PublishedOutputPath(Plain, 'linux'))
    .ToBe('build/libgoccia.so');
  Expect<string>(PublishedOutputPath(Plain, 'freebsd'))
    .ToBe('build/libgoccia.so');
  Expect<string>(PublishedOutputPath(Plain, 'darwin'))
    .ToBe('build/libgoccia.dylib');
  Expect<string>(PublishedOutputPath(Plain, 'win64'))
    .ToBe('build/goccia.dll');
  Versioned := Entry(', output = "build/goccia", kind = "library", '
    + 'interface-version = "3"');
  Expect<string>(PublishedOutputPath(Versioned, 'linux'))
    .ToBe('build/libgoccia.so.3');
  Expect<string>(PublishedOutputPath(Versioned, 'darwin'))
    .ToBe('build/libgoccia.3.dylib');
  Expect<string>(PublishedOutputPath(Versioned, 'windows'))
    .ToBe('build/goccia-3.dll');
  { A dotted unit name in the default output is not an extension. }
  Expect<string>(PublishedOutputPath(Entry(', kind = "library"'), 'linux'))
    .ToBe('src/libProbe.Main.so');
end;

procedure TBuildOutputTests.TestDeclaredFileName;
const
  Fields = ', output = "build/plugin.node", kind = "library"';
var
  Declared: TLWPTBuildEntry;
begin
  Declared := Entry(Fields);
  Expect<string>(PublishedOutputPath(Declared, 'linux'))
    .ToBe('build/plugin.node');
  Expect<string>(PublishedOutputPath(Declared, 'win32'))
    .ToBe('build/plugin.node');
  Expect<string>(Request(Fields, 'linux').Outputs.LinkedName)
    .ToBe('plugin.node');
end;

procedure TBuildOutputTests.TestRecordedNames;
const
  Library_ = ', output = "build/goccia", kind = "library", '
    + 'interface-version = "3"';
  Named = Library_ + ', install-name = "@loader_path/{item.name}.dylib", '
    + 'soname = "libgoccia.so"';
var
  Built: TLWPTBuildRequest;
begin
  Built := Request(Library_, 'darwin');
  Expect<string>(Built.OutputKind).ToBe(BUILD_OUTPUT_LIBRARY);
  Expect<string>(Built.Outputs.LinkedName).ToBe('@rpath/libgoccia.3.dylib');
  Expect<string>(CandidateFileName(Built)).ToBe('libgoccia.3.dylib');
  Built := Request(Library_, 'linux');
  Expect<string>(Built.Outputs.LinkedName).ToBe('libgoccia.so.3');
  Expect<string>(CandidateFileName(Built)).ToBe('libgoccia.so.3');
  Built := Request(Library_, 'win64');
  Expect<string>(Built.Outputs.LinkedName).ToBe('');
  Expect<string>(CandidateFileName(Built)).ToBe('goccia-3.dll');

  Built := Request(Named, 'darwin');
  Expect<string>(Built.Outputs.LinkedName).ToBe('@loader_path/probe.dylib');
  Expect<string>(CandidateFileName(Built)).ToBe('libgoccia.3.dylib');
  { An ELF linker takes the soname from the file it writes. }
  Built := Request(Named, 'linux');
  Expect<string>(Built.Outputs.LinkedName).ToBe('libgoccia.so');
  Expect<string>(CandidateFileName(Built)).ToBe('libgoccia.so');
  Expect<string>(Built.Outputs.Artifact).ToBe('build/libgoccia.so.3');
end;

procedure TBuildOutputTests.TestUnknownTarget;
var
  Derived: TLWPTBuildEntry;
  Paths: TStringArray;
begin
  Derived := Entry(', output = "build/goccia", kind = "library"');
  Expect<Boolean>(OutputNeedsTarget(Derived)).ToBe(True);
  Paths := PossibleOutputPaths(Derived);
  Expect<Integer>(Length(Paths)).ToBe(3);
  Expect<string>(Paths[0]).ToBe('build/libgoccia.so');
  Expect<string>(Paths[1]).ToBe('build/libgoccia.dylib');
  Expect<string>(Paths[2]).ToBe('build/goccia.dll');
  Expect<Boolean>(OutputNeedsTarget(
    Entry(', output = "build/goccia.so", kind = "library"'))).ToBe(False);
end;

procedure TBuildOutputTests.TestPrograms;
var
  App: TLWPTBuildEntry;
begin
  App := Entry(', output = "build/app", kind = "program"');
  Expect<string>(PublishedOutputPath(App, 'linux')).ToBe('build/app');
  Expect<string>(PublishedOutputPath(App, 'win64')).ToBe('build/app.exe');
  Expect<Boolean>(OutputNeedsTarget(App)).ToBe(True);
  Expect<string>(Request(', output = "build/app"', 'linux').OutputKind)
    .ToBe(BUILD_OUTPUT_EXECUTABLE);
  Expect<string>(Request(', output = "build/app"', 'linux')
    .Outputs.LinkedName).ToBe('');
end;

procedure TBuildOutputTests.TestInvalidDeclarations;
begin
  Refuse(', kind = "dll"', 'build.probe.kind must be "program" or "library"');
  Refuse(', kind = 1', 'build.probe.kind must be a string');
  Refuse(', interface-version = "1"',
    'build.probe.interface-version applies to a library');
  Refuse(', soname = "libx.so"', 'build.probe.soname applies to a library');
  Refuse(', install-name = "x"',
    'build.probe.install-name applies to a library');
  Refuse(', kind = "library", interface-version = "1/2"',
    'may contain only letters');
  Refuse(', kind = "library", interface-version = "1", '
    + 'output = "build/libx.so"', 'already names the file');
  Refuse(', kind = "library", soname = "lib/x.so"', 'without a directory');
  Refuse(', kind = "library", soname = ".."', 'without a directory');
  Refuse(', kind = "library", soname = "lib x.so"',
    'quotes or "$"; build.probe.soname has');
  Refuse(', kind = "library", soname = "lib$x.so"',
    'quotes or "$"; build.probe.soname has');
  Refuse(', kind = "library", install-name = "@rpath/a b"',
    'quotes or "$"; build.probe.install-name has');
  Refuse(', kind = "library", output = "my build/my probe"',
    'quotes or "$"; build.probe.output has');
end;

procedure TBuildOutputTests.SetupTests;
begin
  Test('a library name takes the target''s prefix, ending and version',
    TestDerivedNames);
  Test('an output with an extension names the library itself',
    TestDeclaredFileName);
  Test('a library records its published name unless the manifest sets it',
    TestRecordedNames);
  Test('an unknown target leaves every possible name',
    TestUnknownTarget);
  Test('a program keeps its output path', TestPrograms);
  Test('library keys reject values they cannot use',
    TestInvalidDeclarations);
end;

begin
  TestRunnerProgram.AddSuite(TBuildOutputTests.Create(
    PROJECT_NAME + '.BuildOutput: published names'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

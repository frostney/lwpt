{ Build a shared library through the public CLI and use it from C: linked at
  start-up and loaded at run time, from a fresh build and from the cache.
  Needs a C compiler: cc, or LLVM's clang, lld-link and llvm-lib on Windows. }
program SharedLibrary.E2E.Test;

{$mode delphi}{$H+}

uses
  Classes,
  Process,
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch;

type
  TSharedLibraryTests = class(TTestSuite)
  private
    FRoot, FCache, FTool, FCompiler, FLibraryTool: string;
    procedure Install(const ABuild: string);
    function Build: string;
    function Run(const AExecutable: string; const AArgs: array of string;
      const ADirectory: string = ''): string;
    procedure UseFromC(const ADirectory, APublished, ARecorded: string);
  public
    procedure BeforeEach; override;
    procedure AfterEach; override;
    procedure SetupTests; override;
    procedure TestBuiltAndCachedLibrary;
    procedure TestManifestNames;
    procedure TestKindMatchesSource;
  end;

const
  {$IFDEF DARWIN}
  VersionedName = 'libprobe.2.dylib';
  DeclaredName = 'custom.dylib';
  RecordedName = 'alias.dylib';
  {$ELSE}
  {$IFDEF UNIX}
  VersionedName = 'libprobe.so.2';
  DeclaredName = 'custom.so.2.1';
  RecordedName = 'alias.so.2';
  {$ELSE}
  VersionedName = 'probe-2.dll';
  DeclaredName = 'custom.dll';
  RecordedName = DeclaredName;
  {$ENDIF}
  {$ENDIF}
  {$IFDEF CPU64}
  ClangTarget = 'x86_64-pc-windows-msvc';
  LibraryMachine = 'x64';
  {$ELSE}
  ClangTarget = 'i686-pc-windows-msvc';
  LibraryMachine = 'x86';
  {$ENDIF}
  Answer = '42';
  Project = '[package]'#10'name = "demo"'#10'version = "1.0.0"'#10
    + 'units = ["src"]'#10'[build]'#10;
  LibraryText = 'library Probe;'#10'{$mode delphi}{$H+}'#10
    + '{$IFDEF DARWIN}{$LINKLIB z}{$ENDIF}'#10
    + '{$I Number.inc}'#10
    + 'function probe_number: Integer; cdecl;'#10
    + 'begin'#10'  Result := NUMBER;'#10'end;'#10
    + 'exports probe_number;'#10'begin'#10'end.'#10;
  { A host program that this project builds first: it generates source before
    the library compiles, and makes the import library afterwards. It also
    leaves a log in the project root, which the compile never reads. }
  StepsText = 'program Steps;'#10'{$mode delphi}{$H+}'#10
    + 'uses {$IFDEF MSWINDOWS}Windows, {$ENDIF}Process, SysUtils;'#10
    + 'procedure Save(const APath, AText: string);'#10
    + 'var F: TextFile;'#10
    + 'begin Assign(F, APath); Rewrite(F); Write(F, AText); Close(F); end;'#10
    + 'var Published, Base: string; Child: TProcess; Deadline: QWord;'#10
    + 'begin'#10
    + '  if ParamStr(1) = ''number'' then'#10
    + '    Save(ParamStr(2), ''const NUMBER = ' + Answer + ';'')'#10
    + '  else begin'#10
    + '    if not FileExists(ParamStr(2)) then Halt(3);'#10
    + '    if ParamStr(2) <> GetEnvironmentVariable(ParamStr(3) + ''_BUILD_OUTPUT'') then Halt(4);'#10
    + '    Published := GetEnvironmentVariable(ParamStr(3) + ''_BUILD_PUBLIC_OUTPUT'');'#10
    + '    Save(''build/published.txt'', Published);'#10
    + '    Save(''build.log'', Published);'#10
    + '    if ExtractFileExt(Published) <> ''.dll'' then Halt(0);'#10
    + '    Base := ChangeFileExt(Published, '''');'#10
    + '    Save(Base + ''.def'', ''LIBRARY '' + ExtractFileName(Published)'#10
    + '      + #10''EXPORTS''#10''  probe_number''#10);'#10
    + '    Child := TProcess.Create(nil);'#10
    + '    Child.Executable := ParamStr(4);'#10
    + '    Child.Parameters.Add(''/def:'' + Base + ''.def'');'#10
    + '    Child.Parameters.Add(''/machine:'' + ParamStr(5));'#10
    + '    Child.Parameters.Add(''/out:'' + Base + ''.lib'');'#10
    + '    Child.Execute;'#10
    + '    Deadline := GetTickCount64 + 60000;'#10
    + '    while Child.Running do begin'#10
    + '      if GetTickCount64 > Deadline then begin'#10
    + '        {$IFDEF MSWINDOWS}TerminateProcess(Child.ProcessHandle, 1);{$ENDIF}'#10
    + '        Halt(6);'#10
    + '      end;'#10
    + '      Sleep(10);'#10
    + '    end;'#10
    + '    if Child.ExitStatus <> 0 then Halt(5);'#10
    + '    Child.Free;'#10
    + '  end;'#10
    + 'end.'#10;
  LinkedText = '#include <stdio.h>'#10
    + '#ifdef _WIN32'#10'__declspec(dllimport)'#10'#endif'#10
    + 'int probe_number(void);'#10
    + 'int main(void) { printf("%d\n", probe_number()); return 0; }'#10;
  LoadedText = '#include <stdio.h>'#10
    + '#ifdef _WIN32'#10
    + '#include <windows.h>'#10
    + '#define OPEN(path) LoadLibraryA(path)'#10
    + '#define FIND(handle, name) GetProcAddress(handle, name)'#10
    + '#else'#10
    + '#include <dlfcn.h>'#10
    + '#define OPEN(path) dlopen(path, RTLD_NOW)'#10
    + '#define FIND(handle, name) dlsym(handle, name)'#10
    + '#endif'#10
    + 'int main(int count, char **values) {'#10
    + '  int (*number)(void);'#10
    + '  void *handle = count > 1 ? (void *)OPEN(values[1]) : 0;'#10
    + '  if (!handle) return 3;'#10
    + '  number = (int (*)(void))FIND(handle, "probe_number");'#10
    + '  if (!number) return 4;'#10
    + '  printf("%d\n", number());'#10
    + '  return 0;'#10
    + '}'#10;

function FindTool(const AName: string): string;
var
  Search: string;
begin
  Search := GetEnvironmentVariable('PATH');
  {$IFDEF MSWINDOWS}
  { The directory of the LLVM installer, which need not be on the path. }
  Search := Search + PathSeparator
    + GetEnvironmentVariable('ProgramFiles') + '\LLVM\bin' + PathSeparator
    + GetEnvironmentVariable('ProgramW6432') + '\LLVM\bin';
  {$ENDIF}
  Result := ExeSearch(AName{$IFDEF MSWINDOWS} + '.exe'{$ENDIF}, Search);
  if Result = '' then
    raise Exception.CreateFmt('this test needs "%s" on the path', [AName]);
end;

procedure CopyBytes(const ASource, ATarget: string);
var
  Source, Target: TFileStream;
begin
  Target := nil;
  Source := TFileStream.Create(ASource, fmOpenRead or fmShareDenyWrite);
  try
    Target := TFileStream.Create(ATarget, fmCreate);
    Target.CopyFrom(Source, 0);
  finally
    Target.Free;
    Source.Free;
  end;
end;

procedure TSharedLibraryTests.BeforeEach;
begin
  FTool := ChangeFileExt(ExtractFileName(LwptBinaryPath), '');
  {$IFDEF UNIX}
  FCompiler := FindTool('cc');
  {$ELSE}
  FCompiler := FindTool('clang');
  FLibraryTool := FindTool('llvm-lib');
  {$ENDIF}
  FRoot := CreateScratchRoot('shared-library');
  FCache := FRoot + '/cache';
  WriteTextFile(FRoot + '/project/src/Probe.pas', LibraryText);
  WriteTextFile(FRoot + '/project/src/Steps.pas', StepsText);
  WriteTextFile(FRoot + '/linked.c', LinkedText);
  WriteTextFile(FRoot + '/loaded.c', LoadedText);
end;

procedure TSharedLibraryTests.AfterEach;
begin
  RecursiveDelete(FRoot);
end;

procedure TSharedLibraryTests.Install(const ABuild: string);
var
  Installed: TLwptResult;
begin
  WriteTextFile(FRoot + '/project/' + FTool + '.toml', Project
    + 'steps = { source = "src/Steps.pas", output = "build/steps" }'#10
    + ABuild);
  Installed := RunLwpt(['install'], FRoot + '/project');
  if Installed.ExitCode <> 0 then
    Fail(Installed.Stdout + Installed.Stderr);
end;

{ A development build adds stack checks, which stop a library from loading in
  a C program under Free Pascal releases without frostney/fpc-toolchain#129. }
function TSharedLibraryTests.Build: string;
var
  Built: TLwptResult;
begin
  Built := RunLwpt(['build', 'probe', '--mode', 'release', '--verbose'],
    FRoot + '/project', [UpperCase(FTool) + '_CACHE_DIR=' + FCache]);
  Result := Built.Stdout + Built.Stderr;
  if Built.ExitCode <> 0 then Fail(Result);
end;

function TSharedLibraryTests.Run(const AExecutable: string;
  const AArgs: array of string; const ADirectory: string): string;
var
  Argument, Error: string;
  Child: TProcess;
  Code: Integer;
begin
  Result := '';
  Error := '';
  Child := TProcess.Create(nil);
  try
    Child.Executable := AExecutable;
    for Argument in AArgs do Child.Parameters.Add(Argument);
    Child.CurrentDirectory := ADirectory;
    Child.Options := [poUsePipes];
    ExecuteOwnedChild(Child);
    Code := FinishChild(Child, Result, Error, 120000, AExecutable);
    if Code <> 0 then
      raise Exception.CreateFmt('%s exited %d'#10'%s%s',
        [AExecutable, Code, Result, Error]);
  finally
    Child.Free;
  end;
end;

{ The library reaches ADirectory under the name it records, and its published
  file goes before a program starts, so a recorded path cannot find it. }
procedure TSharedLibraryTests.UseFromC(const ADirectory, APublished,
  ARecorded: string);
var
  Library_, Linked, Loaded: string;
begin
  Library_ := ADirectory + '/' + ARecorded;
  ForceDirectories(ADirectory);
  CopyBytes(FRoot + '/project/build/' + APublished, Library_);
  Linked := ExpectedExe(ADirectory + '/linked');
  Loaded := ExpectedExe(ADirectory + '/loaded');
  {$IFDEF UNIX}
  Run(FCompiler, [FRoot + '/linked.c', '-o', Linked, Library_,
    '-Wl,-rpath,' + ADirectory]);
  Run(FCompiler, [FRoot + '/loaded.c', '-o', Loaded
    {$IFDEF LINUX}, '-ldl'{$ENDIF}]);
  {$ELSE}
  { Microsoft's linker starts vctip.exe, which outlives it. }
  Run(FCompiler, ['--target=' + ClangTarget, '-fuse-ld=lld',
    FRoot + '/linked.c', '-o', Linked,
    FRoot + '/project/build/' + ChangeFileExt(APublished, '.lib')]);
  Run(FCompiler, ['--target=' + ClangTarget, '-fuse-ld=lld',
    FRoot + '/loaded.c', '-o', Loaded]);
  {$ENDIF}
  Expect<Boolean>(DeleteFile(FRoot + '/project/build/' + APublished))
    .ToBe(True);
  Expect<string>(Trim(Run(Linked, [], ADirectory))).ToBe(Answer);
  Expect<string>(Trim(Run(Loaded, [Library_], FRoot))).ToBe(Answer);
end;

procedure TSharedLibraryTests.TestBuiltAndCachedLibrary;
const
  Outputs: array[0..2] of string = (VersionedName, 'published.txt',
    'probe-2.lib');
var
  Name, Output, PostBuild: string;
  Published: Integer;
begin
  PostBuild := '"library", "{item.output}", "' + UpperCase(FTool) + '"';
  {$IFDEF MSWINDOWS}
  PostBuild := PostBuild + ', "'
    + StringReplace(FLibraryTool, '\', '\\', [rfReplaceAll]) + '", "'
    + LibraryMachine + '"';
  {$ENDIF}
  Install('probe = { source = "src/Probe.pas", output = "build/probe", '
    + 'kind = "library", interface-version = "2", depends = ["steps"], '
    + 'prebuild = { number = { command = "build/steps", '
    + 'args = ["number", "src/Number.inc"], inputs = ["src/Steps.pas"], '
    + 'output = "src/Number.inc" } }, '
    + 'postbuild = { import-library = { command = "build/steps", args = ['
    + PostBuild + '] } } }'#10);

  Output := Build;
  if Pos('-> build/' + VersionedName, Output) = 0 then Fail(Output);
  Expect<string>(ReadBinaryFile(FRoot + '/project/build/published.txt'))
    .ToBe('build/' + VersionedName);
  UseFromC(FRoot + '/built', VersionedName, VersionedName);

  { The cached result runs the postbuild hook again. The log in the project
    root does not matter to it. }
  WriteTextFile(FRoot + '/project/build.log', 'changed');
  for Name in Outputs do
    DeleteFile(FRoot + '/project/build/' + Name);
  Output := Build;
  Published := Pos('-> build/' + VersionedName, Output);
  if (Published = 0)
     or (Pos('cache hit', Copy(Output, Published, MaxInt)) = 0) then
    Fail(Output);
  Expect<string>(ReadBinaryFile(FRoot + '/project/build/published.txt'))
    .ToBe('build/' + VersionedName);
  UseFromC(FRoot + '/cached', VersionedName, VersionedName);
end;

procedure TSharedLibraryTests.TestManifestNames;
var
  Output, PostBuild: string;
begin
  WriteTextFile(FRoot + '/project/src/Number.inc',
    'const NUMBER = ' + Answer + ';'#10);
  PostBuild := '';
  {$IFDEF MSWINDOWS}
  PostBuild := ', postbuild = { import-library = { command = "build/steps", '
    + 'args = ["library", "{item.output}", "' + UpperCase(FTool) + '", "'
    + StringReplace(FLibraryTool, '\', '\\', [rfReplaceAll]) + '", "'
    + LibraryMachine + '"] } }';
  {$ENDIF}
  Install('probe = { source = "src/Probe.pas", output = "build/'
    + DeclaredName + '", kind = "library", depends = ["steps"], '
    + 'install-name = "@rpath/' + RecordedName + '", soname = "'
    + RecordedName + '"' + PostBuild + ' }'#10);
  Output := Build;
  if Pos('-> build/' + DeclaredName, Output) = 0 then Fail(Output);
  UseFromC(FRoot + '/declared', DeclaredName, RecordedName);
end;

procedure TSharedLibraryTests.TestKindMatchesSource;

  procedure Refuse(const ABuild, AMessage: string);
  var
    Found: TSearchRec;
    Refused: TLwptResult;
    Search: Integer;
  begin
    Install(ABuild);
    Refused := RunLwpt(['build', 'probe'], FRoot + '/project');
    Expect<Boolean>(Refused.ExitCode <> 0).ToBe(True);
    if Pos(AMessage, Refused.Stderr) = 0 then
      Fail(Refused.Stdout + Refused.Stderr);
    Search := FindFirst(FRoot + '/project/build/*probe*', faAnyFile, Found);
    FindClose(Found);
    Expect<Boolean>(Search = 0).ToBe(False);
  end;

begin
  Refuse('probe = { source = "src/Probe.pas", output = "build/probe" }'#10,
    '"src/Probe.pas" is a library; add kind = "library" to build entry '
    + '"probe"');
  { A directive block before the header does not hide it. }
  WriteTextFile(FRoot + '/project/src/Probe.pas',
    '{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}'#10 + LibraryText);
  Refuse('probe = { source = "src/Probe.pas", output = "build/probe" }'#10,
    '"src/Probe.pas" is a library');
  Refuse('probe = { source = "src/Steps.pas", output = "build/probe", '
    + 'kind = "library" }'#10,
    'build entry "probe" has kind = "library", but "src/Steps.pas" is not a '
    + 'library');
end;

procedure TSharedLibraryTests.SetupTests;
begin
  Test('a C program uses a built and a cached library',
    TestBuiltAndCachedLibrary);
  Test('the manifest sets the file name and the recorded name',
    TestManifestNames);
  Test('the declared kind has to match the source', TestKindMatchesSource);
end;

begin
  TestRunnerProgram.AddSuite(TSharedLibraryTests.Create(
    'shared libraries'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

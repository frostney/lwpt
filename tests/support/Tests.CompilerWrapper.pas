{ Tests.CompilerWrapper — a compiler profile whose command reads a file
  that no compiler argument names, for the reusable-result cache tests.

  The wrapper is an InstantFPC script, so it runs on every platform the
  suites run on. It reads the first line of tools/layout.txt, passes it to
  the test compiler as a define (-d<line>), and hands on every other
  argument, so a program compiled through it differs only by what that
  file says. LWPT never sees the file in the compile's arguments: only the
  profile's declared inputs can bring it into a fingerprint.

  A wrapper that reports its build also answers FPC's -i probes itself,
  with the line as the build suffix of its full version (-iW). It then
  stands for a command that stays the same on disk while the compiler
  behind it changes, as a shim on PATH does when its target is relinked. }

unit Tests.CompilerWrapper;

{$mode delphi}{$H+}

interface

const
  { The file the wrapper reads, relative to the project root. }
  WRAPPER_LAYOUT_FILE = 'tools/layout.txt';
  WRAPPER_SCRIPT_FILE = 'tools/wrap.pas';
  WRAPPER_LOG_ENV = 'WRAPPER_CACHE_LOG';

{ Writes the wrapper script below AProjectRoot and starts its layout file
  with the define AInitialDefine. With AReportsBuild, the wrapper answers
  -i probes and reports the line as its build. }
procedure WriteLayoutWrapper(const AProjectRoot, AInitialDefine: string;
  const AReportsBuild: Boolean = False);
{ A [compiler] section whose default profile runs the wrapper, with AInputs
  (TOML array items, such as '"tools/layout.txt"') as its declared inputs,
  or no inputs key when AInputs is empty. }
function LayoutWrapperCompilerSection(const AInputs: string): string;

{ Probe and compilation invocations must use distinct private directories
  under the relocated project namespace and remove them on return. }
procedure CheckWrapperCaches(const AProjectRoot, AParent, ALog: string);

implementation

uses
  Classes,
  SysUtils,

  LWPT.BuildSession,
  LWPT.Core,
  Tests.Scratch;

procedure CheckWrapperCaches(const AProjectRoot, AParent, ALog: string);
var
  Lines, Paths: TStringList;
  i: Integer;
  Path, Namespace: string;
  Probe, Compile: Boolean;
begin
  Namespace := BuildSessionsProjectRoot(AProjectRoot, AParent);
  Probe := False;
  Compile := False;
  Lines := TStringList.Create;
  Paths := TStringList.Create;
  try
    Lines.LoadFromFile(ALog);
    for i := 0 to Lines.Count - 1 do
    begin
      Probe := Probe or (Copy(Lines[i], 1, 1) = 'P');
      Compile := Compile or (Copy(Lines[i], 1, 1) = 'C');
      Path := Copy(Lines[i], 2, MaxInt);
      if not PathContains(Namespace, Path) or DirectoryExists(Path)
         or (Paths.IndexOf(Path) >= 0) then
        raise Exception.Create('unexpected or retained wrapper cache ' + Path);
      Paths.Add(Path);
    end;
    if not (Probe and Compile) then
      raise Exception.Create('expected both wrapper probes and compilation');
  finally
    Paths.Free;
    Lines.Free;
  end;
end;

procedure WriteLayoutWrapper(const AProjectRoot, AInitialDefine: string;
  const AReportsBuild: Boolean);
var
  Probe: string;
begin
  { The answers come from the compiler instantfpc built the wrapper with,
    usually but not always the test compiler that compiles (LWPT_FPC or FPC
    can name another one). No test through this wrapper constrains the
    version, so only -iW's build suffix matters. }
  Probe := '';
  if AReportsBuild then
    Probe := '  Probe := '''';'#10
      + '  for i := 1 to ParamCount do'#10
      + '    if Copy(ParamStr(i), 1, 2) = ''-i'' then'#10
      + '    begin'#10
      + '      if Probe <> '''' then Probe := Probe + '' '';'#10
      + '      if ParamStr(i) = ''-iV'' then'#10
      + '        Probe := Probe + {$I %FPCVERSION%}'#10
      + '      else if ParamStr(i) = ''-iW'' then'#10
      + '        Probe := Probe + {$I %FPCVERSION%} + ''-'' + LowerCase(Line)'#10
      + '      else if ParamStr(i) = ''-iD'' then'#10
      + '        Probe := Probe + ''2026/01/01'''#10
      + '      else if ParamStr(i) = ''-iTO'' then'#10
      + '        Probe := Probe + LowerCase({$I %FPCTARGETOS%})'#10
      + '      else if ParamStr(i) = ''-iTP'' then'#10
      + '        Probe := Probe + LowerCase({$I %FPCTARGETCPU%});'#10
      + '    end;'#10
      + '  if Probe <> '''' then'#10
      + '  begin'#10
      + '    WriteLn(Probe);'#10
      + '    Halt(0);'#10
      + '  end;'#10;
  WriteTextFile(AProjectRoot + '/' + WRAPPER_SCRIPT_FILE,
      'program wrap;'#10
    + '{$mode objfpc}{$H+}'#10
    + 'uses SysUtils, Classes;'#10
    + 'const COMPILER = ''' + TestCompilerExecutable + ''';'#10
    + 'var'#10
    + '  Layout: TStringList;'#10
    + '  Arguments: array of string;'#10
    + '  Executable, Line, Probe, LogPath, Phase, Cache: string;'#10
    + '  LogFile: Text;'#10
    + '  i: Integer;'#10
    + 'begin'#10
    + '  LogPath := GetEnvironmentVariable(''' + WRAPPER_LOG_ENV + ''');'#10
    + '  if LogPath <> '''' then'#10
    + '  begin'#10
    + '    Cache := GetEnvironmentVariable(''INSTANTFPCCACHE'');'#10
    + '    if not DirectoryExists(Cache) then Halt(11);'#10
    + '    Phase := ''C'';'#10
    + '    for i := 1 to ParamCount do'#10
    + '      if Copy(ParamStr(i), 1, 2) = ''-i'' then Phase := ''P'';'#10
    + '    Assign(LogFile, LogPath);'#10
    + '    if FileExists(LogPath) then Append(LogFile) else Rewrite(LogFile);'#10
    + '    WriteLn(LogFile, Phase, Cache); Close(LogFile);'#10
    + '  end;'#10
    + '  Layout := TStringList.Create;'#10
    + '  try'#10
    + '    Layout.LoadFromFile(''' + WRAPPER_LAYOUT_FILE + ''');'#10
    + '    Line := Trim(Layout[0]);'#10
    + '  finally'#10
    + '    Layout.Free;'#10
    + '  end;'#10
    + Probe
    + '  SetLength(Arguments, ParamCount + 1);'#10
    + '  Arguments[0] := ''-d'' + Line;'#10
    + '  for i := 1 to ParamCount do Arguments[i] := ParamStr(i);'#10
    + '  Executable := COMPILER;'#10
    + '  if ExtractFileDir(Executable) = '''' then'#10
    + '    Executable := ExeSearch(Executable,'#10
    + '      GetEnvironmentVariable(''PATH''));'#10
    + '  Halt(ExecuteProcess(Executable, Arguments));'#10
    + 'end.'#10);
  WriteTextFile(AProjectRoot + '/' + WRAPPER_LAYOUT_FILE,
    AInitialDefine + #10);
end;

function LayoutWrapperCompilerSection(const AInputs: string): string;
begin
  Result := '[compiler]'#10
    + 'default = "wrapped"'#10
    + '[compiler.profiles.wrapped]'#10
    + 'driver = "fpc"'#10
    + 'command = "instantfpc"'#10
    + 'args = ["' + WRAPPER_SCRIPT_FILE + '"]'#10;
  if AInputs <> '' then
    Result := Result + 'inputs = [' + AInputs + ']'#10;
end;

end.

{ Tests.CompilerWrapper — a compiler profile whose command reads a file
  that no compiler argument names, for the reusable-result cache tests.

  The wrapper is an InstantFPC script, so it runs on every platform the
  suites run on. It reads the first line of tools/layout.txt, passes it to
  the test compiler as a define (-d<line>), and hands on every other
  argument, so a program compiled through it differs only by what that
  file says. LWPT never sees the file in the compile's arguments: only the
  profile's declared inputs can bring it into a fingerprint. }

unit Tests.CompilerWrapper;

{$mode delphi}{$H+}

interface

const
  { The file the wrapper reads, relative to the project root. }
  WRAPPER_LAYOUT_FILE = 'tools/layout.txt';
  WRAPPER_SCRIPT_FILE = 'tools/wrap.pas';

{ Writes the wrapper script below AProjectRoot and starts its layout file
  with the define AInitialDefine. }
procedure WriteLayoutWrapper(const AProjectRoot, AInitialDefine: string);
{ A [compiler] section whose default profile runs the wrapper, with AInputs
  (TOML array items, such as '"tools/layout.txt"') as its declared inputs,
  or no inputs key when AInputs is empty. }
function LayoutWrapperCompilerSection(const AInputs: string): string;

implementation

uses
  Tests.Scratch;

procedure WriteLayoutWrapper(const AProjectRoot, AInitialDefine: string);
begin
  WriteTextFile(AProjectRoot + '/' + WRAPPER_SCRIPT_FILE,
      'program wrap;'#10
    + '{$mode objfpc}{$H+}'#10
    + 'uses SysUtils, Classes;'#10
    + 'const COMPILER = ''' + TestCompilerExecutable + ''';'#10
    + 'var'#10
    + '  Layout: TStringList;'#10
    + '  Arguments: array of string;'#10
    + '  Executable: string;'#10
    + '  i: Integer;'#10
    + 'begin'#10
    + '  Layout := TStringList.Create;'#10
    + '  try'#10
    + '    Layout.LoadFromFile(''' + WRAPPER_LAYOUT_FILE + ''');'#10
    + '    SetLength(Arguments, ParamCount + 1);'#10
    + '    Arguments[0] := ''-d'' + Trim(Layout[0]);'#10
    + '  finally'#10
    + '    Layout.Free;'#10
    + '  end;'#10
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

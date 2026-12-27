{ Check how includes, linked files and prerequisites decide which private
  units a build restores. }
program UnitCacheSources.E2E.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  Classes,
  SysUtils,

  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch,
  Tests.UnitCache;

type
  TLWPTUnitSources = class(TLWPTUnitCacheFixture)
  public
    procedure SetupTests; override;
    procedure TestAdjacentUnits;
    procedure TestSourceUnitPath;
    procedure TestSourceIncludePath;
    procedure TestExternalInclude;
    procedure TestSourceSearch;
    procedure TestMultilineStrings;
    procedure TestIncludedMode;
    procedure TestReasons;
    procedure TestLinkedFiles;
    procedure TestIncludeEdits;
    procedure TestRootFiles;
    {$IFDEF UNIX}
    procedure TestLinkedLibrary;
    {$ENDIF}
    procedure TestPrerequisiteOutputs;
  end;

procedure TLWPTUnitSources.TestAdjacentUnits;
var
  Name, Log: string;
begin
  for Name in TStringArray.Create('First', 'Second') do
  begin
    WriteTextFile(FRoot + '/src/' + Name + '/Choice.pas',
      'unit Choice; interface const Value = ''' + Name + '''; implementation end.'#10);
    WriteTextFile(FRoot + '/src/' + Name + '/' + Name + '.Test.pas',
      'program Example; uses Choice; begin WriteLn(''' + Name + '='', Value) end.'#10);
  end;
  Log := Invoke(['test', '--jobs=1', '--verbose']);
  Expect<Boolean>(Pos('First=First', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('Second=Second', Log) > 0).ToBe(True);
  Compilations(Log, 'Choice.pas', 2);
end;

procedure TLWPTUnitSources.TestSourceUnitPath;
var
  Log: string;

  procedure CheckChoices;
  begin
    Expect<Boolean>(Pos('ordinary=42', Log) > 0).ToBe(True);
    Expect<Boolean>(Pos('selected=777', Log) > 0).ToBe(True);
    Expect<Boolean>(Pos('source changes the compiler search path', Log) > 0).ToBe(True);
  end;

begin
  { The programs share their directory and flags. The second one adds
    a different Provider before the ordinary search can reach src. }
  WriteTextFile(FRoot + '/tests/extra/Provider.pas',
    'unit Provider; interface const Get = 777; implementation end.'#10);
  WriteTextFile(FRoot + '/tests/A.Test.pas',
    'program Ordinary; uses Provider; begin WriteLn(''ordinary='', Get) end.'#10);
  WriteTextFile(FRoot + '/tests/B.Test.pas',
    'program Selected; {$UNITPATH extra} uses Provider; begin WriteLn(''selected='', Get) end.'#10);
  Log := Invoke(['test', '--jobs=1', '--verbose', 'tests/A.Test.pas', 'tests/B.Test.pas']);
  CheckChoices;
  Compilations(Log, 'Provider.pas', 2);
  Log := Invoke(['test', '--jobs=2', '--verbose', 'tests/A.Test.pas', 'tests/B.Test.pas']);
  CheckChoices;
  Expect<Boolean>(Pos('cache hit:', Log) > 0).ToBe(True);
  Compilations(Log, 'Provider.pas', 1);
end;

procedure TLWPTUnitSources.TestSourceIncludePath;
var
  Log: string;
begin
  { The new include directory is outside the manifest's search roots.
    A nested directive changes the meaning of an otherwise ordinary include. }
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo; {$I paths.inc} {$I selected.inc}'
    + ' begin WriteLn(''chosen='', Choice) end.'#10);
  WriteTextFile(FRoot + '/src/paths.inc', '{$INCLUDEPATH extra}'#10);
  WriteTextFile(FRoot + '/extra/selected.inc', 'const Choice = 11;'#10);
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('chosen=11', Log) > 0).ToBe(True);
  WriteTextFile(FRoot + '/extra/selected.inc', 'const Choice = 33;'#10);
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('chosen=33', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('cache miss: unbounded-inputs', Log) > 0).ToBe(True);
end;

{ A build that reuses nothing has to say which construct prevented it. }
procedure TLWPTUnitSources.TestReasons;
var
  Log: string;

  procedure Check(const AText: string);
  begin
    if Pos(AText, Log) = 0 then Fail('missing "' + AText + '" in'#10 + Log);
  end;

  procedure CheckSources;
  begin
    Check('src/Side.pas:3: unverified linker input images.rc');
    Check('src/Extra.inc:2: time-dependent source substitution %TIME%');
    Check('src/Bridge.pas:2: unresolved include "Absent.inc"');
  end;

begin
  WriteTextFile(FRoot + '/src/Side.pas', 'unit Side; {$mode delphi} interface'#10
    + 'function Echo: Integer; implementation'#10
    + '{$ifdef NEVER_DEFINED}{$R images.rc}{$endif}{$I Extra.inc}'#10
    + 'function Echo: Integer; begin Result := {$i Value.inc} end; end.'#10);
  WriteTextFile(FRoot + '/src/Extra.inc', #10'const Built = {$I %TIME%};'#10);
  WriteTextFile(FRoot + '/src/Bridge.pas', 'unit Bridge; {$mode delphi} interface'#10
    + '{$ifdef NEVER_DEFINED}{$I Absent.inc}{$endif}'#10
    + 'function Mirror: Integer; implementation uses Provider;'#10
    + 'function Mirror: Integer; begin Result := Get end; end.'#10);
  WriteTextFile(FRoot + '/src/Probe.Test.pas',
    'program Probe; uses Bridge, Side; begin if Mirror + Echo <> 52 then Halt(7) end.'#10);
  Log := Invoke(['build', '--verbose']);
  Check('cache miss: unbounded-inputs: ');
  CheckSources;
  Log := Invoke(['test', '--verbose', 'src/Probe.Test.pas']);
  Check('cache bypass: unavailable (');
  CheckSources;
  Log := Invoke(['build']);
  Expect<Integer>(Pos('Extra.inc', Log)).ToBe(0);
  { The log of a failing entry is printed also without --verbose. }
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo; uses Bridge, Side; begin Missing end.'#10);
  Log := Invoke(['build'], '', 1);
  Delete(Log, 1, Pos('(log: ', Log) + Length('(log: ') - 1);
  Log := ReadBinaryFile(FRoot + '/' + Copy(Log, 1, Pos(')', Log) - 1));
  Check('cache miss: unbounded-inputs' + LineEnding);
  Expect<Integer>(Pos('Extra.inc:', Log)).ToBe(0);
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo;' + ProgramBody);
  { A complete result can still be reused when its units cannot. }
  WriteTextFile(FRoot + '/src/Extra.inc', '{$I ../src/Value.inc}'#10);
  WriteTextFile(FRoot + '/src/Value.inc', '{ empty }'#10);
  WriteTextFile(FRoot + '/src/Side.pas', 'unit Side; {$mode delphi} interface'#10
    + 'function Echo: Integer; implementation'#10
    + '{$I Extra.inc}'#10
    + 'function Echo: Integer; begin Result := 10 end; end.'#10);
  WriteTextFile(FRoot + '/src/Bridge.pas', 'unit Bridge; {$mode delphi} interface '
    + 'function Mirror: Integer; implementation uses Provider; '
    + 'function Mirror: Integer; begin Result := Get end; end.'#10);
  Log := Invoke(['build', '--verbose']);
  Check('cache miss: no-result');
  Check('unit cache bypass: src/Extra.inc:1: explicit path');
  WriteTextFile(FRoot + '/src/Extra.inc', #10);
  Log := Invoke(['build', '--verbose']);
  Check('unit cache: nothing restored: no-result');
  { A failing test prints its log. Only a verbose one explains the units. }
  WriteTextFile(FRoot + '/src/Broken.Test.pas', 'program Broken; uses Bridge; begin WriteLn(''broken''); Halt(3) end.'#10);
  Log := Invoke(['test', 'src/Broken.Test.pas'], '', 1);
  Expect<Integer>(Pos('unit cache', Log)).ToBe(0);
  Expect<Boolean>(Pos('broken', Log) > 0).ToBe(True);
  RecursiveDelete(FCache);
  Log := Invoke(['test', '--verbose', 'src/Broken.Test.pas'], '', 1);
  Check('unit cache: nothing restored: no-result');
  {$IFDEF LINUX}
  { The compile succeeds, but leaves its assembler files. }
  WriteTextFile(FRoot + '/' + FTool + '.toml', StringReplace(Manifest,
    'output = "build/demo"', 'output = "build/demo", flags = ["-a", "-Aas"]', []));
  Log := Invoke(['build', '--verbose']);
  Check('unit cache: not stored: unsupported file beside the units: ');
  {$ENDIF}
  WriteTextFile(FRoot + '/' + FTool + '.toml', StringReplace(Manifest,
    'output = "build/demo"', 'output = "build/demo", flags = ["-Fuopts/*/../../src"]', []));
  Log := Invoke(['build', '--verbose']);
  Check('could not verify all compiler inputs: option "-Fuopts/*/../../src"');
end;

procedure TLWPTUnitSources.TestLinkedFiles;
const
  EchoResource = 'function Echo: Integer; implementation uses Classes; {$R page.res}'#10
    + 'function Echo: Integer; var Page: TResourceStream; begin'#10
    + 'Page := TResourceStream.CreateFromID(HInstance, 1, PChar(10));'#10
    + 'Result := Page.ReadByte; Page.Free end;'#10;
var
  Log: string;

  { WriteTextFile changes line ends on Windows. }
  procedure WriteBytes(const APath, AContent: string);
  var
    Stream: TFileStream;
  begin
    ForceDirectories(ExtractFileDir(APath));
    Stream := TFileStream.Create(APath, fmCreate);
    try
      Stream.WriteBuffer(AContent[1], Length(AContent));
    finally
      Stream.Free;
    end;
  end;

  { A binary resource file with one RCDATA entry. }
  procedure StoreResource(const APath: string; const AValue: Byte; const AId: Byte = 1);
  begin
    WriteBytes(APath, #0#0#0#0#$20#0#0#0#$FF#$FF#0#0#$FF#$FF#0#0 + StringOfChar(#0, 16)
      + #1#0#0#0#$20#0#0#0#$FF#$FF#10#0#$FF#$FF + Chr(AId) + #0 + StringOfChar(#0, 16) + Chr(AValue) + #0#0#0);
  end;

  procedure StoreObject(const AValue: Integer);
  var
    Output, Work: string;
  begin
    Work := ExtractFileDir(FRoot) + '/object';
    WriteTextFile(Work + '/stored.pas', 'unit stored; interface function Stored: LongInt;'
      + ' public name ''fixture_stored''; implementation function Stored: LongInt;'
      + ' begin Stored := ' + IntToStr(AValue) + ' end; end.'#10);
    if RunChildCommand(Work, TestCompilerExecutable, ['stored.pas'], Output) <> 0 then Fail(Output);
    WriteBytes(FRoot + '/src/stored.o', ReadBinaryFile(Work + '/stored.o'));
  end;

  procedure Side(const ABody: string);
  begin
    WriteTextFile(FRoot + '/src/Side.pas', 'unit Side; {$mode delphi} interface'#10 + ABody + 'end.'#10);
  end;

  procedure Build(const AValue, AProvider, ASide: Integer);
  begin
    Log := Invoke(['build', '--verbose', '--run']);
    if Pos('total=' + IntToStr(AValue), Log) = 0 then
      Fail(Format('expected total=%d'#10'%s', [AValue, Log]));
    Compilations(Log, 'Provider.pas', AProvider);
    Compilations(Log, 'Side.pas', ASide);
    Compilations(Log, 'Bridge.pas', Ord(Pos('unit cache: restored', Log) = 0));
  end;

begin
  Side(EchoResource);
  StoreResource(FRoot + '/src/page.res', 10);
  Build(52, 1, 1);
  Provider(43);
  Build(53, 1, 0);
  StoreResource(FRoot + '/src/page.res', 20);
  Build(63, 0, 1);
  { A program that does not use the unit keeps its resource. }
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo; uses Bridge;'
    + ' begin WriteLn(''total='', Mirror) end.'#10);
  Provider(44);
  Build(44, 1, 0);
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo;' + ProgramBody);
  Build(64, 0, 0);
  { The program's own resource and strings are never stored. }
  StoreResource(FRoot + '/src/main.res', 5, 2);
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo; {$R main.res}' + ProgramBody);
  Provider(45);
  Build(65, 1, 0);
  Expect<Integer>(Pos('not stored', Log)).ToBe(0);
  { FPC copies each resource under its bare name. }
  WriteTextFile(FRoot + '/src/Bridge.pas', 'unit Bridge; {$mode delphi} interface'#10
    + 'function Mirror: Integer; implementation uses Provider; {$ifdef NEVER_DEFINED}{$R other/page.res}{$endif}'#10
    + 'function Mirror: Integer; begin Result := Get end; end.'#10);
  StoreResource(FRoot + '/src/other/page.res', 30);
  Log := Invoke(['build', '--verbose']);
  Expect<Boolean>(Pos('unit cache bypass: two resources have the name page.res', Log) > 0).ToBe(True);
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo;' + ProgramBody);
  WriteTextFile(FRoot + '/src/Bridge.pas', 'unit Bridge; {$mode delphi} interface'#10
    + 'function Mirror: Integer; implementation uses Provider;'#10
    + 'function Mirror: Integer; begin Result := Get end; end.'#10);
  Side('function Echo: Integer; implementation resourcestring Text = ''text'';'#10
    + 'function Echo: Integer; begin Result := Length(Text) end;'#10);
  Log := Invoke(['build', '--verbose']);
  Provider(46);
  Build(50, 1, 0);
  { FPC looks for an object relative to the unit's source. }
  StoreObject(10);
  Side('function Echo: LongInt; implementation {$L stored.o}'#10
    + 'function Stored: LongInt; external name ''fixture_stored'';'#10
    + 'function Echo: LongInt; begin Result := Stored end;'#10);
  Build(56, 0, 1);
  StoreObject(20);
  Build(66, 0, 1);
  Provider(47);
  Build(67, 1, 1);
  { FPC links a file with the bare name beside the source instead of the
    resource that the directive names. }
  SysUtils.DeleteFile(FRoot + '/src/page.res');
  Side(StringReplace(EchoResource, 'page.res', 'other/page.res', []));
  Build(77, 0, 1);
  Provider(48);
  Build(78, 1, 0);
  StoreResource(FRoot + '/src/page.res', 20);
  Build(68, 1, 1);
  { FPC writes no object file for constants alone without debug
    information, and then it does not copy the resource beside the unit. }
  WriteTextFile(FRoot + '/src/Data.pas', 'unit Data; interface const Id = 1; implementation {$R page.res} end.'#10);
  WriteTextFile(FRoot + '/src/Data.Test.pas', 'program Consumer; {$mode delphi} uses Classes, Data, Bridge;'
    + ' var Page: TResourceStream; begin Page := TResourceStream.CreateFromID(HInstance, Id, PChar(10));'
    + ' WriteLn(''page='', Page.ReadByte + Mirror); Page.Free end.'#10);
  Log := Invoke(['test', '--verbose', '--mode', 'release']);
  Expect<Boolean>(Pos('page=68', Log) > 0).ToBe(True);
  Provider(49);
  Log := Invoke(['test', '--verbose', '--mode', 'release']);
  Expect<Boolean>(Pos('page=69', Log) > 0).ToBe(True);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Bridge.pas', 0);
  Compilations(Log, 'Data.pas', 1);
end;

procedure TLWPTUnitSources.TestIncludeEdits;
var
  Log: string;

  procedure Check(const AValue, AProvider, ABridge, ASide: Integer);
  begin
    if Pos('total=' + IntToStr(AValue), Log) = 0 then
      Fail(Format('expected total=%d'#10'%s', [AValue, Log]));
    Compilations(Log, 'Provider.pas', AProvider);
    Compilations(Log, 'Bridge.pas', ABridge);
    Compilations(Log, 'Side.pas', ASide);
  end;

  procedure Build(const AValue, AProvider, ABridge, ASide: Integer);
  begin
    Log := Invoke(['build', '--verbose', '--run']);
    Check(AValue, AProvider, ABridge, ASide);
  end;

  procedure StoreInclude(const AName, AText: string);
  begin
    WriteTextFile(FRoot + '/' + AName, AText + #10);
    { FPC compares only the times of the files that a unit lists. }
    SetFileModificationTime(FRoot + '/' + AName, 1650000000, 0);
  end;

begin
  WriteTextFile(FRoot + '/' + FTool + '.toml', StringReplace(Manifest,
    'src/main.pas', 'src/main.dpr', []) + '[compiler]'#10'default = "custom"'#10
    + '[compiler.profiles.custom]'#10'driver = "fpc"'#10'args = ["-Fiinc"]'#10);
  WriteTextFile(FRoot + '/src/main.dpr', 'program Demo;' + ProgramBody);
  StoreInclude('inc/Shared.inc', '{$mode delphi}');
  StoreInclude('inc/Outer.inc', '{$I Inner.inc}');
  StoreInclude('inc/Inner.inc', '10');
  WriteTextFile(FRoot + '/src/Provider.pas', 'unit Provider; {$I Shared.inc} interface '
    + 'function Get: Integer; implementation function Get: Integer; begin Result := '
    + '{$ifdef SHIFTED}142{$else}42{$endif} end; end.'#10);
  WriteTextFile(FRoot + '/src/Bridge.pas', 'unit Bridge; {$I Shared.inc} interface '
    + 'function Mirror: Integer; implementation uses Provider; '
    + 'function Mirror: Integer; begin Result := Get end; end.'#10);
  WriteTextFile(FRoot + '/src/Side.pas', 'unit Side; {$I Shared.inc} interface '
    + 'function Echo: Integer; implementation function Echo: Integer; '
    + 'begin Result := {$I Outer.inc} end; end.'#10);
  Build(52, 1, 1, 1);
  StoreInclude('inc/Inner.inc', '11');
  Build(53, 0, 0, 1);
  { Only this unit reads the file through another include. }
  StoreInclude('inc/Outer.inc', '1 + {$I Inner.inc}');
  Build(54, 0, 0, 1);
  { A new file can win the search without any change to the old one. }
  StoreInclude('src/Inner.inc', '99');
  Build(54, 0, 0, 0);
  StoreInclude('src/Outer.inc', '20');
  Build(62, 0, 0, 1);
  { The program is not a stored unit, whatever its extension. }
  WriteTextFile(FRoot + '/src/main.dpr', 'program Demo; { edited }' + ProgramBody);
  Build(62, 0, 0, 0);
  Expect<Boolean>(Pos('unit cache: restored 3', Log) > 0).ToBe(True);
  { A program without the unit must not hide the change from the next. }
  WriteTextFile(FRoot + '/src/main.dpr', 'program Demo; uses Bridge;'
    + ' begin WriteLn(''total='', Mirror) end.'#10);
  Build(42, 0, 0, 0);
  StoreInclude('src/Outer.inc', '30');
  WriteTextFile(FRoot + '/src/main.dpr', 'program Demo;' + ProgramBody);
  Build(72, 0, 0, 1);
  { Interfaces from an include reach the units that use them. }
  StoreInclude('inc/Shared.inc', '{$mode delphi}{$define SHIFTED}');
  Build(172, 1, 1, 1);
  { Test programs share the units and follow the same rule. }
  WriteTextFile(FRoot + '/src/One.Test.pas', 'program One;' + ProgramBody);
  WriteTextFile(FRoot + '/src/Two.Test.pas',
    'program Two; uses Side; begin WriteLn(''side='', Echo) end.'#10);
  Log := Invoke(['test', '--jobs=1', '--verbose']);
  Check(172, 1, 1, 1);
  StoreInclude('src/Outer.inc', '40');
  Log := Invoke(['test', '--jobs=1', '--verbose']);
  Check(182, 0, 0, 1);
  Expect<Boolean>(Pos('side=40', Log) > 0).ToBe(True);
  { FPC also reads a feedback file, which the trace does not list. }
  WriteTextFile(FRoot + '/other/probe.pas', 'program Probe; begin end.'#10);
  if RunChildCommand(FRoot + '/other', TestCompilerExecutable,
    ['-FWfeedback.wpo', '-OWdevirtcalls', 'probe.pas'], Log) <> 0 then Fail(Log);
  WriteTextFile(FRoot + '/' + FTool + '.toml', StringReplace(ReadBinaryFile(FRoot + '/' + FTool + '.toml'),
    '"-Fiinc"', '"-Fiinc", "-Fwother/feedback.wpo", "-Owdevirtcalls"', []));
  Build(182, 1, 1, 1);
  StoreInclude('src/Outer.inc', '41');
  Build(183, 1, 1, 1);
  {$IFDEF UNIX}
  { A file with two names makes the trace uncertain. }
  WriteTextFile(FRoot + '/other/Linked.inc', '50');
  if FpSymlink('../other/Linked.inc', PChar(FRoot + '/src/Alias.inc')) <> 0 then Fail('cannot link the include');
  StoreInclude('src/Outer.inc', '{$I Alias.inc}');
  Build(192, 1, 1, 1);
  WriteTextFile(FRoot + '/other/Linked.inc', '60');
  Build(202, 1, 1, 1);
  {$ENDIF}
end;

procedure TLWPTUnitSources.TestRootFiles;
var
  Command, Log, Side: string;

  procedure SetArguments(const AArguments: string);
  begin
    WriteTextFile(FRoot + '/' + FTool + '.toml', Manifest + '[compiler]'#10'default = "custom"'#10
      + '[compiler.profiles.custom]'#10'driver = "fpc"'#10'args = [' + AArguments + ']'#10);
  end;

  procedure Check(const AValue: Integer; const AHit: Boolean);
  begin
    if Command = 'build' then Log := Invoke(['build', '--verbose', '--run'])
    else Log := Invoke(['test', '--verbose']);
    if Pos('total=' + IntToStr(AValue), Log) = 0 then
      Fail(Format('%s: expected total=%d'#10'%s', [Command, AValue, Log]));
    if (Pos('cache hit:', Log) > 0) <> AHit then
      Fail(Format('%s: expected cache hit %s'#10'%s', [Command, BoolToStr(AHit, True), Log]));
  end;

begin
  WriteTextFile(FRoot + '/src/One.Test.pas', 'program One;' + ProgramBody);
  for Command in TStringArray.Create('build', 'test') do
  begin
    SetArguments('"-Fiinc"');
    Provider(42);
    SysUtils.DeleteFile(FRoot + '/src/Value.inc');
    WriteTextFile(FRoot + '/inc/Value.inc', '10'#10);
    Check(52, False);
    WriteTextFile(FRoot + '/README.md', 'first');
    WriteTextFile(FRoot + '/unrelated.pas', 'unit unrelated; interface implementation end.');
    Check(52, True);
    WriteTextFile(FRoot + '/README.md', 'second');
    WriteTextFile(FRoot + '/unrelated.pas', 'unit unrelated; interface implementation begin end.');
    Check(52, True);
    { None of them discards the units either. }
    SysUtils.DeleteFile(FRoot + '/README.md');
    SysUtils.DeleteFile(FRoot + '/unrelated.pas');
    WriteTextFile(FRoot + '/notes.txt', Command);
    WriteTextFile(FRoot + '/another.pas', 'unit another; interface implementation end.');
    Provider(43);
    Check(53, False);
    Compilations(Log, 'Provider.pas', 1);
    Compilations(Log, 'Side.pas', 0);
    { FPC tries the root before the include directories. }
    WriteTextFile(FRoot + '/Value.inc', '20'#10);
    Check(63, False);
    Compilations(Log, 'Side.pas', 1);
    Compilations(Log, 'Provider.pas', 0);
    WriteTextFile(FRoot + '/Value.inc', '30'#10);
    Check(73, False);
    Expect<Boolean>(SysUtils.DeleteFile(FRoot + '/Value.inc')).ToBe(True);
    Check(53, True);
    { The root also precedes the unit directories. }
    WriteTextFile(FRoot + '/Provider.pas', 'unit Provider; {$mode delphi} interface function Get: '
      + 'Integer; implementation function Get: Integer; begin Result := 143 end; end.'#10);
    Check(153, False);
    WriteTextFile(FRoot + '/Provider.pas', 'unit Provider; {$mode delphi} interface function Get: '
      + 'Integer; implementation function Get: Integer; begin Result := 243 end; end.'#10);
    Check(253, False);
    Expect<Boolean>(SysUtils.DeleteFile(FRoot + '/Provider.pas')).ToBe(True);
    Check(53, True);
    { FPC looks here first for the units that its own units import. Compiled
      from another source, this one no longer fits them. }
    Side := ReadBinaryFile(FRoot + '/src/Side.pas');
    WriteTextFile(FRoot + '/src/Side.pas', 'unit Side; {$mode delphi} interface uses Classes; '
      + 'function Echo: Integer; implementation function Echo: Integer; '
      + 'begin Result := {$i Value.inc} + Ord(TList = nil) end; end.'#10);
    Check(53, False);
    Check(53, True);
    WriteTextFile(FRoot + '/Types.pas', 'unit Types; interface implementation end.');
    Log := Invoke([Command, '--verbose'], '', 1);
    Expect<Integer>(Pos('cache hit:', Log)).ToBe(0);
    Expect<Boolean>(SysUtils.DeleteFile(FRoot + '/Types.pas')).ToBe(True);
    Check(53, True);
    WriteTextFile(FRoot + '/src/Side.pas', Side);
    { The text of an option can name a root file. }
    WriteTextFile(FRoot + '/named.msg', 'first');
    SetArguments('"-Fiinc", "-dNOTE:=''named.msg''"');
    Check(53, False);
    Check(53, True);
    WriteTextFile(FRoot + '/named.msg', 'second');
    Check(53, False);
    { With the root as a unit directory the same rule holds. }
    WriteTextFile(FRoot + '/' + FTool + '.toml', StringReplace(StringReplace(
      ReadBinaryFile(FRoot + '/' + FTool + '.toml'), '["src"]', '["src", "."]', []),
      ', "-dNOTE:=''named.msg''"', '', []));
    Invoke(['install']);
    Check(53, False);
    WriteTextFile(FRoot + '/notes.txt', 'edited');
    Check(53, True);
    WriteTextFile(FRoot + '/' + FTool + '.toml', Manifest);
    Invoke(['install']);
  end;
  { FPC adds the ending of a character map by itself. }
  Command := 'build';
  SetArguments('"-Fiinc", "-Fm850"');
  WriteTextFile(FRoot + '/850.txt', '0x41'#9'0x0041'#10);
  Log := Invoke(['build', '--verbose']);
  WriteTextFile(FRoot + '/850.txt', '0x41'#9'0x0042'#10);
  Log := Invoke(['build', '--verbose']);
  Expect<Integer>(Pos('cache hit:', Log)).ToBe(0);
  { It runs the tools in a directory that -FD names. }
  SetArguments('"-Fiinc", "-FD."');
  Log := Invoke(['build', '--verbose']);
  WriteTextFile(FRoot + '/tool.txt', 'added');
  Log := Invoke(['build', '--verbose']);
  Expect<Integer>(Pos('cache hit:', Log)).ToBe(0);
end;

{$IFDEF UNIX}
procedure TLWPTUnitSources.TestLinkedLibrary;
const
  { FPC removes the version for ELF targets only. }
  VersionedLibrary = {$IFDEF DARWIN}'{$LINKLIB stored}'{$ELSE}'{$LINKLIB stored.so.1}'{$ENDIF};
  { On macOS the installed configuration can name an SDK as the sysroot. }
  Sysroot = {$IFDEF DARWIN}''{$ELSE}'='{$ENDIF};
var
  Flags, Log, Unreadable: string;

  { Make a real archive out of a compiled function. }
  procedure StoreLibrary(const ADirectory: string; const AValue: Integer);
  var
    Output, Work: string;
  begin
    Work := ExtractFileDir(FRoot) + '/library';
    WriteTextFile(Work + '/stored.pas', 'unit stored; interface function Stored: LongInt;'
      + ' public name ''fixture_stored''; implementation function Stored: LongInt;'
      + ' begin Stored := ' + IntToStr(AValue) + ' end; end.'#10);
    if RunChildCommand(Work, 'fpc', ['stored.pas'], Output) <> 0 then Fail(Output);
    ForceDirectories(ADirectory);
    SysUtils.DeleteFile(ADirectory + '/libstored.a');
    if RunChildCommand(Work, 'ar', ['rcs', ADirectory + '/libstored.a', 'stored.o'], Output) <> 0 then Fail(Output);
  end;

  procedure Build(const AValue, AProvider, AOthers: Integer);
  begin
    Log := Invoke(['build', '--verbose', '--run']);
    if Pos('total=' + IntToStr(AValue), Log) = 0 then
      Fail(Format('expected total=%d'#10'%s', [AValue, Log]));
    Compilations(Log, 'Provider.pas', AProvider);
    Compilations(Log, 'Side.pas', AOthers);
  end;

begin
  Flags := StringReplace(Manifest, 'output = "build/demo"',
    'output = "build/demo", flags = ["-Fllibs"]', []);
  WriteTextFile(FRoot + '/' + FTool + '.toml', Flags);
  WriteTextFile(FRoot + '/src/Side.pas', 'unit Side; {$mode delphi} interface'#10
    + '{$LINKLIB c}{$ifdef NEVER_DEFINED}{$LINKLIB absent}{$endif}' + VersionedLibrary + #10
    + 'function Echo: LongInt; external name ''fixture_stored'';'#10
    + 'implementation end.'#10);
  StoreLibrary(FRoot + '/libs', 10);
  Build(52, 1, 1);
  Log := Invoke(['build', '--verbose']);
  Expect<Boolean>(Pos('cache hit:', Log) > 0).ToBe(True);
  Provider(43);
  Build(53, 1, 0);
  StoreLibrary(FRoot + '/libs', 20);
  Build(63, 0, 0);
  { FPC looks in the working directory first. }
  StoreLibrary(FRoot, 30);
  Build(73, 0, 0);
  SysUtils.DeleteFile(FRoot + '/libstored.a');
  Build(63, 0, 0);
  { So can a directory that only the default configuration names. The
    linker reads its leading "=" as the empty sysroot. }
  WriteTextFile(FRoot + '/' + FTool + '.toml', Manifest);
  WriteTextFile(FRoot + '/fpc.cfg', InstalledCompilerConfig + #10'-Fl' + Sysroot
    + ExtractFileDir(FRoot) + '/configured'#10);
  StoreLibrary(ExtractFileDir(FRoot) + '/configured', 35);
  Build(78, 1, 1);
  Log := Invoke(['build', '--verbose']);
  Expect<Boolean>(Pos('cache hit:', Log) > 0).ToBe(True);
  StoreLibrary(ExtractFileDir(FRoot) + '/configured', 36);
  Build(79, 0, 0);
  { An unreadable library might be the one the linker takes. }
  Unreadable := ExtractFileDir(FRoot) + '/configured/libstored.tbd';
  WriteTextFile(Unreadable, 'unreadable');
  if FpChmod(Unreadable, 0) <> 0 then RaiseLastOSError;
  try
    if FpAccess(Unreadable, R_OK) <> 0 then
    begin
      { Apple's linker takes this file and fails. }
      Log := Invoke(['build', '--verbose'], '', {$IFDEF DARWIN}1{$ELSE}0{$ENDIF});
      Expect<Boolean>(Pos('unverified linker input', Log) > 0).ToBe(True);
    end;
  finally
    SysUtils.DeleteFile(Unreadable);
  end;
  SysUtils.DeleteFile(FRoot + '/fpc.cfg');
  { An option that only the linker understands can add a directory. }
  StoreLibrary(FRoot + '/hidden', 40);
  WriteTextFile(FRoot + '/' + FTool + '.toml', StringReplace(Flags, '"-Fllibs"',
    '"-Fllibs", "-k-Lhidden"', []));
  Log := Invoke(['build', '--verbose']);
  Expect<Boolean>(Pos('unverified linker option -k-Lhidden', Log) > 0).ToBe(True);
  {$IFNDEF DARWIN}
  { A sysroot moves every directory of the system. }
  WriteTextFile(FRoot + '/' + FTool + '.toml', StringReplace(Flags, '"-Fllibs"',
    '"-Fllibs", "-XR/"', []));
  Log := Invoke(['build', '--verbose']);
  Expect<Boolean>(Pos('unverified linker option -XR/', Log) > 0).ToBe(True);
  {$ENDIF}
end;
{$ENDIF}

procedure TLWPTUnitSources.TestExternalInclude;
var
  Log: string;
begin
  WriteTextFile(FRoot + '/src/Side.pas',
    StringReplace(ReadBinaryFile(FRoot + '/src/Side.pas'), 'Value.inc', '../../outside.inc', []));
  WriteTextFile(FRoot + '/src/One.Test.pas', 'program One;' + ProgramBody);
  WriteTextFile(FRoot + '/../outside.inc', '12'#10);
  Log := Invoke(['build', '--run', '--verbose']);
  Expect<Boolean>(Pos(': explicit path', Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('total=54', Log) > 0).ToBe(True);
  Log := Invoke(['test', '--verbose']);
  Expect<Boolean>(Pos('total=54', Log) > 0).ToBe(True);
  WriteTextFile(FRoot + '/../outside.inc', '13'#10);
  Log := Invoke(['build', '--run', '--verbose']);
  CheckCold(Log);
  Expect<Boolean>(Pos('total=55', Log) > 0).ToBe(True);
  Log := Invoke(['test', '--verbose']);
  CheckCold(Log);
  Expect<Boolean>(Pos('total=55', Log) > 0).ToBe(True);
end;

{ FPC 3.3.1 reads scopes from the source and can test for a file. }
procedure TLWPTUnitSources.TestMultilineStrings;
const
  { FPC 3.2 does not know these strings. }
  Known = {$if FPC_FULLVERSION >= 30301}True{$else}False{$endif};
var
  Opening, Closing, Mode: string;

  procedure Check(const AMode, AInclude: string);
  var
    Log: string;
  begin
    WriteTextFile(FRoot + '/src/' + AInclude, '1');
    WriteTextFile(FRoot + '/src/Bridge.pas', 'unit Bridge; ' + AMode + ' interface'#10
      + 'function Mirror: Integer; implementation'#10'const Opening = ' + Opening + ';'#10
      + 'function Mirror: Integer; begin Result := {$I ' + AInclude + '} end;'#10
      + 'const Closing = ' + Closing + ';'#10'end.'#10);
    WriteTextFile(FRoot + '/src/main.pas', 'program Demo; uses Bridge; begin WriteLn(''total='', Mirror) end.'#10);
    Log := Invoke(['build', '--verbose', '--run']);
    Expect<Boolean>(Pos('total=1', Log) > 0).ToBe(True);
    Log := Invoke(['build', '--verbose', '--run']);
    Expect<Boolean>(Pos('cache hit', Log) > 0).ToBe(True);
    WriteTextFile(FRoot + '/src/' + AInclude, '2');
    Log := Invoke(['build', '--verbose', '--run']);
    Expect<Boolean>(Pos('total=2', Log) > 0).ToBe(True);
    WriteTextFile(FRoot + '/src/main.pas', 'program Demo; uses Bridge; begin WriteLn(''sum='', Mirror) end.'#10);
    Log := Invoke(['build', '--verbose', '--run']);
    Expect<Boolean>(Pos('sum=2', Log) > 0).ToBe(True);
    { A path in the source prevents the reuse of units. }
    if ExtractFilePath(AInclude) = '' then Compilations(Log, 'Bridge.pas', 0);
  end;

begin
  { The braces, the quote and the directives in the strings are no code.
    The include between them is, and FPC does not start on a cache hit. }
  Opening := '''''';
  Closing := '''''';
  if Known then
  begin
    Opening := '`// it''s {$I gone.inc}'#10'{$L gone.o} (* {`';
    Closing := '`} *)`';
  end;
  for Mode in TStringArray.Create('{$mode objfpc}', '{$mode delphi}',
    '{$mode objfpc}{$modeswitch multilinestrings}') do Check(Mode, '../inc/extra.inc');
  if Known then
  begin
    Opening := ''''''''#10'  it''s {$I gone.inc} (* {'#10'  ''''''';
    Closing := ''''''''#10'  } *)'#10'  ''''''';
    Check('{$mode delphi}', '../inc/extra.inc');
  end;
  Check('{$mode objfpc}', 'extra.inc');
end;

procedure TLWPTUnitSources.TestSourceSearch;
var
  Log: string;
begin
  WriteTextFile(FRoot + '/src/extra.inc', '1');
  WriteTextFile(FRoot + '/src/Example.Extra.pas', 'unit Example.Extra; interface '
    + 'const Value = {$I extra.inc}; implementation end.'#10);
  WriteTextFile(FRoot + '/src/Bridge.pas', 'unit Bridge; {$mode delphi}{$if FPC_FULLVERSION >= 30301}{$NAMESPACES Example}{$endif}'#10
    + ' interface function Mirror: Integer; implementation'#10
    + ' uses {$if FPC_FULLVERSION >= 30301}Extra{$else}Example.Extra{$endif};'#10
    + ' function Mirror: Integer; begin Result := Value end; end.'#10);
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo; uses Bridge; begin WriteLn(''total='', Mirror) end.'#10);
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('total=1', Log) > 0).ToBe(True);
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('cache hit', Log) > 0).ToBe(True);
  WriteTextFile(FRoot + '/src/extra.inc', '2');
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('total=2', Log) > 0).ToBe(True);
  { The project root can supply that unit, and a new one wins. }
  WriteTextFile(FRoot + '/Example.Extra.pas', 'unit Example.Extra; interface '
    + 'const Value = 5; implementation end.'#10);
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('total=5', Log) > 0).ToBe(True);
  WriteTextFile(FRoot + '/Example.Extra.pas', 'unit Example.Extra; interface '
    + 'const Value = 6; implementation end.'#10);
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('total=6', Log) > 0).ToBe(True);
  { Neither the trace nor a unit records that FPC looked for a file. }
  WriteTextFile(FRoot + '/src/Bridge.pas', 'unit Bridge; {$mode delphi} interface function Mirror: Integer; implementation'#10
    + 'function Mirror: Integer; begin Result := 3;'#10
    + '{$if FPC_FULLVERSION >= 30301}{$if FILEEXISTS(''local.flag'')}Result := 4;{$endif}{$endif} end; end.'#10);
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('total=3', Log) > 0).ToBe(True);
  WriteTextFile(FRoot + '/src/local.flag', '');
  Log := Invoke(['build', '--verbose', '--run']);
  Expect<Boolean>(Pos('total=' + {$IF FPC_FULLVERSION >= 30301}'4'{$ELSE}'3'{$ENDIF}, Log) > 0).ToBe(True);
  Expect<Boolean>(Pos('src/Bridge.pas:3: condition on the existence of a file', Log) > 0).ToBe(True);
end;

{ In Delphi mode a comment ends at its first closing brace. The mode is
  set in an include beside the units, then in one on the search path. }
procedure TLWPTUnitSources.TestIncludedMode;
const
  FlatHeader = ' {$I Mode.inc} { one { two } interface function Get: Integer; ';
var
  Log: string;
  Value: Integer;

  procedure FlatProvider;
  begin
    Inc(Value);
    WriteTextFile(FRoot + '/src/Provider.pas', 'unit Provider;' + FlatHeader
      + 'implementation function Get: Integer; begin Result := ' + IntToStr(Value) + ' end; end.'#10);
  end;

  procedure CheckReuse;
  begin
    Log := Invoke(['build', '--run', '--verbose']);
    CheckCold(Log);
    Log := Invoke(['build', '--run', '--verbose']);
    if Pos('cache hit:', Log) = 0 then Fail('expected a cache hit'#10 + Log);
    FlatProvider;
    Log := Invoke(['build', '--run', '--verbose']);
    if Pos('total=' + IntToStr(Value + 10), Log) = 0 then Fail(Log);
    Compilations(Log, 'Provider.pas', 1);
    Compilations(Log, 'Bridge.pas', 0);
    Compilations(Log, 'Side.pas', 0);
    Invoke(['health']);
    Invoke(['duplication']);
  end;

  { Flat, the expression reads an include that no search directory holds.
    Nested, it is all one comment. }
  procedure CheckConditional(const AOffset, AExpected: Integer);
  begin
    WriteTextFile(FRoot + '/elsewhere/Offset.inc', IntToStr(AOffset));
    Log := Invoke(['build', '--run', '--verbose']);
    if Pos('total=' + IntToStr(AExpected), Log) = 0 then Fail(Log);
  end;

begin
  Value := 42;
  FlatProvider;
  WriteTextFile(FRoot + '/src/Mode.inc', '{$mode delphi}{$H+}'#10);
  CheckReuse;
  Expect<Boolean>(DeleteFile(FRoot + '/src/Mode.inc')).ToBe(True);
  WriteTextFile(FRoot + '/config/Mode.inc', '{$ifdef FPC}{$mode delphi}{$H+}{$endif}'#10);
  WriteTextFile(FRoot + '/' + FTool + '.toml',
    StringReplace(Manifest, ' }', ', flags = ["-Ficonfig", "-dFLAT"] }', []));
  CheckReuse;
  WriteTextFile(FRoot + '/config/Mode.inc',
    '{$ifdef FLAT}{$mode delphi}{$else}{$mode objfpc}{$endif}'#10);
  WriteTextFile(FRoot + '/src/Provider.pas', 'unit Provider; {$I Mode.inc} interface '
    + 'function Get: Integer; implementation function Get: Integer; begin Result := 1 '
    + '{ one { two } + {$I ../elsewhere/Offset.inc} // }'#10'end; end.'#10);
  CheckConditional(10, 21);
  CheckConditional(20, 31);
  { FPC ignores the misspelled switch. }
  WriteTextFile(FRoot + '/config/Mode.inc', '{$mode delphi}{$modeswitch nestedcommentsx}'#10);
  CheckConditional(10, 21);
  CheckConditional(20, 31);
  { The reports also read a mode that only the options set. }
  WriteTextFile(FRoot + '/' + FTool + '.toml',
    StringReplace(Manifest, ' }', ', flags = ["-Mdelphi"] }', [])
      + '[test]'#10'flags = ["-Mdelphi"]'#10);
  WriteTextFile(FRoot + '/src/Provider.pas', 'unit Provider; { one { two } interface '
    + 'function Get: Integer; implementation function Get: Integer; begin Result := 1 end; end.'#10);
  Invoke(['build']);
  Invoke(['health']);
  Invoke(['duplication']);
  { A wrapper can add an option that no command line shows. }
  UseWrapper;
  WriteTextFile(FRoot + '/../mode', 'flat');
  WriteTextFile(FRoot + '/src/Provider.pas', 'unit Provider; interface '
    + 'function Get: Integer; implementation function Get: Integer; begin Result := 1 '
    + '{ one { two } + {$I ../elsewhere/Offset.inc} // }'#10'end; end.'#10);
  CheckConditional(10, 21);
  CheckConditional(20, 31);
end;

{ The first stage always has new bytes after an edit. Only the files it
  writes for the second compile decide which units that compile reuses. }
procedure TLWPTUnitSources.TestPrerequisiteOutputs;
const
  { An empty record and one RCDATA entry with a four-byte payload. }
  ResourceBytes = '#0#0#0#0#32#0#0#0#255#255#0#0#255#255#0#0, StringOfChar(#0, 16), '
    + '#4#0#0#0#32#0#0#0#255#255#10#0#255#255#1#0, StringOfChar(#0, 16)';
var
  Log, Hooks: string;

  procedure Generator(const AInclude, AResource, ARevision: string);
  begin
    WriteTextFile(FRoot + '/src/stage1.pas', 'program Stage1; {$mode delphi}{$H+}'#10
      + 'procedure Put(const AName, AText: AnsiString); var F: file; Old: AnsiString; begin'#10
      + '  Assign(F, ''build/gen/'' + AName); {$I-} Reset(F, 1); {$I+}'#10
      + '  if IOResult = 0 then begin SetLength(Old, FileSize(F));'#10
      + '    BlockRead(F, Old[1], Length(Old)); Close(F); if Old = AText then Exit end;'#10
      + '  Rewrite(F, 1); BlockWrite(F, AText[1], Length(AText)); Close(F) end;'#10
      + 'begin WriteLn(''revision ' + ARevision + ''');'#10
      + '  Put(''Value.inc'', ''' + AInclude + ''');'#10
      + '  Put(''page.res'', Concat(' + ResourceBytes + ', ''' + AResource + ''')) end.'#10);
  end;

  procedure Native(const AValue: string);
  begin
    WriteTextFile(FRoot + '/native/Native.pas', 'unit Native; interface implementation '
      + 'function ReadValue: LongInt; public name ''native_value''; '
      + 'begin ReadValue := ' + AValue + ' end; end.'#10);
  end;

  function Stage: string;
  begin
    Result := Invoke(['build', 'demo', '--run', '--verbose']);
  end;

  procedure ExpectOutput(const AText: string);
  begin
    if Pos(AText, Log) = 0 then Fail('expected ' + AText + #10 + Log);
  end;

begin
  Hooks := 'stage = { command = "' + ExpectedExe('build/stage1') + '" }, '
    + 'native = { command = "' + StringReplace(TestCompilerExecutable, '\', '/', [rfReplaceAll])
    + '", args = ["-FUbuild/gen", "native/Native.pas"], inputs = ["native/Native.pas"], '
    + 'output = "build/gen/Native.o" }';
  WriteTextFile(FRoot + '/' + FTool + '.toml', StringReplace(Manifest, 'output = "build/demo" }',
    'output = "build/demo", flags = ["-Fibuild/gen"], depends = ["stage1"], prebuild = { '
    + Hooks + ' }, postbuild = { again = { command = "' + ExpectedExe('build/stage1')
    + '", inputs = ["' + ExpectedExe('build/stage1') + '"], output = "build/gen/Value.inc" } } }'#10
    + 'stage1 = { source = "src/stage1.pas", output = "build/stage1" }', []));
  Expect<Boolean>(DeleteFile(FRoot + '/src/Value.inc')).ToBe(True);
  ForceDirectories(FRoot + '/build/gen');
  Native('100');
  Generator('10', 'AAAA', 'one');
  Log := Stage;
  CheckCold(Log);
  ExpectOutput('total=52');
  { New generator bytes and an edited unit, but the same include. }
  Generator('10', 'AAAA', 'two');
  Provider(43);
  Log := Stage;
  ExpectOutput('total=53');
  Compilations(Log, 'stage1.pas', 1);
  Compilations(Log, 'Provider.pas', 1);
  Compilations(Log, 'Bridge.pas', 0);
  Compilations(Log, 'Side.pas', 0);
  { FPC compares the time of an include, even if its bytes are the same. }
  SetFileModificationTime(FRoot + '/build/gen/Value.inc', 1650000000, 0);
  Provider(44);
  Log := Stage;
  ExpectOutput('total=54');
  Compilations(Log, 'Bridge.pas', 0);
  Compilations(Log, 'Side.pas', 1);
  { A changed include recompiles its reader. }
  Provider(43);
  Generator('11', 'AAAA', 'two');
  Log := Stage;
  ExpectOutput('total=54');
  Compilations(Log, 'Bridge.pas', 0);
  Compilations(Log, 'Side.pas', 1);
  { The program also embeds a generated resource and links an object. }
  WriteTextFile(FRoot + '/src/main.pas', 'program Demo; {$mode delphi}{$H+}'#10
    + '{$R ../build/gen/page.res}{$L ../build/gen/Native.o}'#10
    + 'uses Classes, Bridge, Side;'#10
    + 'function ReadValue: LongInt; external name ''native_value'';'#10
    + 'var Page: TResourceStream; Text: AnsiString;'#10
    + 'begin Page := TResourceStream.CreateFromID(HInstance, 1, PChar(10));'#10
    + '  SetLength(Text, 4); Page.ReadBuffer(Text[1], 4); Page.Free;'#10
    + '  WriteLn(''page='', Text, '' total='', Mirror + Echo + ReadValue) end.'#10);
  Log := Stage;
  ExpectOutput('page=AAAA total=154');
  Generator('11', 'BBBB', 'two');
  Log := Stage;
  ExpectOutput('page=BBBB total=154');
  Native('200');
  Log := Stage;
  ExpectOutput('page=BBBB total=254');
  Log := Stage;
  ExpectOutput('page=BBBB total=254');
  Expect<Integer>(Pos('cache miss:', Log)).ToBe(0);
end;

procedure TLWPTUnitSources.SetupTests;
begin
  Test('an include can set the comment mode without preventing reuse', TestIncludedMode);
  Test('verbose output names what prevented reuse', TestReasons);
  Test('a resource or object recompiles only the unit that links it', TestLinkedFiles);
  Test('an include recompiles only the units that read it', TestIncludeEdits);
  Test('a project-root file counts only when the compiler can read it', TestRootFiles);
  {$IFDEF UNIX}
  Test('a linked library changes the executable and never its units', TestLinkedLibrary);
  {$ENDIF}
  Test('explicit external includes cannot seed unit reuse', TestExternalInclude);
  Test('a namespace or a file test in the source affects reuse', TestSourceSearch);
  Test('a multi-line string hides its text from the caches', TestMultilineStrings);
  Test('a prerequisite discards units only when the compile reads its output', TestPrerequisiteOutputs);
  Test('the implicit search directory distinguishes adjacent units', TestAdjacentUnits);
  Test('a source unit path cannot import a sibling program''s units', TestSourceUnitPath);
  Test('an include can change the compiler search path', TestSourceIncludePath);
end;

begin
  RunCompilerCopy;
  TestRunnerProgram.AddSuite(TLWPTUnitSources.Create('sources of private FPC units'));
  TestRunnerProgram.Run;
end.

program LWPT.UnitVariants.Test;

{$I Shared.inc}
{$J-}

uses
  SysUtils,

  LWPT.BuildRequest,
  LWPT.BuildSession,
  LWPT.CompilerDriver,
  LWPT.CompilerDriver.Blaise,
  LWPT.CompilerDriver.Delphi,
  LWPT.CompilerDriver.Lakon,
  LWPT.CompilerOptions,
  LWPT.UnitView,
  LWPT.Core,
  LWPT.UnitVariants,
  TestingPascalLibrary,
  Tests.Scratch;

type
  TUnitVariantTests = class(TTestSuite)
  private
    FRoot: string;
    procedure Put(const AFile, AName: string);
    procedure Rejected(const AFragment: string);
  protected
    procedure BeforeEach; override;
    procedure AfterEach; override;
  public
    procedure SetupTests; override;
    procedure TestTargets;
    procedure TestDotted;
    procedure TestMismatches;
    procedure TestSearchOrder;
    procedure TestSearchOptions;
    procedure TestCommentOptions;
    procedure TestAdapterDirectories;
  end;

procedure TUnitVariantTests.BeforeEach;
begin
  FRoot := CreateScratchRoot('variants');
end;

procedure TUnitVariantTests.AfterEach;
begin
  RecursiveDelete(FRoot);
end;

procedure TUnitVariantTests.Put(const AFile, AName: string);
begin
  WriteTextFile(FRoot + '/' + AFile,
    '{ unit Decoy; }'#10'{$mode delphi}'#10'unit ' + AName + ';'#10
    + 'interface implementation end.'#10);
end;

procedure TUnitVariantTests.Rejected(const AFragment: string);
var Diagnostic: string;
begin
  Diagnostic := '';
  try
    DiscoverUnitFamilies([FRoot]);
  except
    on E: EManifestError do Diagnostic := E.Message;
  end;
  Expect<Boolean>(Pos(AFragment, Diagnostic) > 0).ToBe(True);
end;

procedure TUnitVariantTests.TestTargets;
var
  Families: TLWPTUnitFamilies;
begin
  Put('Foo.pas', 'Foo');
  Put('Foo.Unix.pas', 'foo');
  Put('Foo.Windows.pas', 'Foo');
  Families := DiscoverUnitFamilies([FRoot]);
  Expect<Integer>(Length(Families)).ToBe(1);
  Expect<string>(SelectedUnitFile(Families[0], 'darwin')).ToBe('Foo.Unix.pas');
  Put('Foo.Darwin.pas', 'Foo');
  Families := DiscoverUnitFamilies([FRoot, FRoot + '/.']);
  Expect<Integer>(Length(Families)).ToBe(1);
  Expect<string>(SelectedUnitFile(Families[0], 'darwin')).ToBe('Foo.Darwin.pas');
  Expect<string>(SelectedUnitFile(Families[0], 'linux')).ToBe('Foo.Unix.pas');
  Expect<string>(SelectedUnitFile(Families[0], 'FreeBSD')).ToBe('Foo.Unix.pas');
  Expect<string>(SelectedUnitFile(Families[0], 'windows')).ToBe('Foo.Windows.pas');
  Expect<string>(SelectedUnitFile(Families[0], 'win64')).ToBe('Foo.Windows.pas');
  Expect<string>(SelectedUnitFile(Families[0], 'other')).ToBe('Foo.pas');
end;

procedure TUnitVariantTests.TestDotted;
var
  Families: TLWPTUnitFamilies;
begin
  WriteTextFile(FRoot + '/Main.pas', 'program Main; begin end.');
  WriteTextFile(FRoot + '/Main.Unix.pas', 'program UnixMain; begin end.');
  WriteTextFile(FRoot + '/Case.Test.pas', 'begin end.');
  WriteTextFile(FRoot + '/Case.Test.Windows.pas', 'begin end.');
  WriteTextFile(FRoot + '/Demo.pas', '{$I Shared.inc}unit Demo;');
  Put('Foo.Windows.pas', 'Foo.Windows');
  WriteTextFile(FRoot + '/Demo.Windows.pas', '{$I Shared.inc}program App; uses Demo; begin end.');
  Put('Bar.Win32.pas', 'Bar.Win32');
  Put('Bar.pas', 'Bar');
  Put('Bar.Unix.inc', 'Other');
  Expect<Integer>(Length(DiscoverUnitFamilies([FRoot]))).ToBe(0);
  Put('Data.Type.pp', 'Data.Type');
  Put('Data.Type.Unix.pp', 'Data.Type');
  Families := DiscoverUnitFamilies([FRoot]);
  Expect<Integer>(Length(Families)).ToBe(1);
  Expect<string>(SelectedUnitFile(Families[0], 'linux')).ToBe('Data.Type.Unix.pp');
  Expect<string>(SelectedUnitFile(Families[0], 'win32')).ToBe('Data.Type.pp');
end;

procedure TUnitVariantTests.TestMismatches;
begin
  { Only an option can make this header compile. }
  WriteTextFile(FRoot + '/Flat.pas', '{ one { two } unit Flat;');
  WriteTextFile(FRoot + '/Flat.Unix.pas', '{ one { two } unit Flat;');
  Expect<Integer>(Length(DiscoverUnitFamilies([FRoot]))).ToBe(1);
  Put('Foo.pas', 'Foo');
  Put('Foo.Windows.pas', 'Foo.Windows');
  Rejected('must declare "unit Foo;"');
  WriteTextFile(FRoot + '/Foo.Windows.pas', '{$I unit.inc}unit Foo;');
  Rejected('must declare "unit Foo;"');
  WriteTextFile(FRoot + '/Foo.Windows.pas', '{$IFDEF X}unit Foo;{$ENDIF}');
  Rejected('must declare "unit Foo;"');
  Put('Foo.Windows.pas', 'Foo');
  Put('Foo.unix.pas', 'Foo');
  Rejected('ambiguous');
  if not FileExists(FRoot + '/Foo.Unix.pas') then
  begin
    Put('Foo.Unix.pas', 'Foo');
    Rejected('ambiguous');
  end;
end;

procedure TUnitVariantTests.TestSearchOrder;
begin
  Put('first/Foo.pas', 'Foo');
  Put('second/Foo.pas', 'Foo');
  Put('second/Foo.Unix.pas', 'Foo');
  Expect<string>(SelectedUnitFile(DiscoverUnitFamilies(
    [FRoot + '/first', FRoot + '/second'])[0], 'linux')).ToBe('Foo.pas');
  Expect<Integer>(Length(DiscoverUnitFamilies(
    [FRoot + '/second', FRoot + '/first']))).ToBe(1);
end;

procedure TUnitVariantTests.TestSearchOptions;
var
  Request: TLWPTBuildRequest;
  Files: TLWPTOptionFiles;
  Search, InlineSearch: TLWPTCompilerSearch;
  Arguments: LWPT.Core.TStringArray;
  Root, Cfg, Nested: string;
  I: Integer;
begin
  Request := Default(TLWPTBuildRequest);
  Request.Target.Architecture := 'x86_64';
  Request.Target.OS := 'windows';
  Expect<string>(RebaseSearchOption('-Fi=incs', Request))
    .ToBe('-Fi' + ExpandFileName('incs'));
  Expect<string>(RebaseSearchOption('-Fl=/lib;obj', Request))
    .ToBe('-Fl=/lib;' + ExpandFileName('obj'));
  Root := IncludeTrailingPathDelimiter(FRoot);
  Cfg := Root + 'outer.cfg';
  Nested := Root + 'x86_64-win64.cfg';
  WriteTextFile(Cfg, '#IFDEF UNIX'#10'-Fuinactive'#10'#ELSE'#10
    + '-Fu=$FPCTARGET'#10'#ENDIF'#10'#IFDEF WIN64'#10
    + '#INCLUDE ' + Root + '$FPCTARGET.cfg'#10'#ENDIF'#10);
  WriteTextFile(Nested, '-Fucaptured'#10'-Fl=/lib'#10);
  SetLength(Arguments, 2);
  Arguments[0] := '@' + Cfg;
  Arguments[1] := '-Fupriority';
  Files := CaptureCompilerOptions(GetCurrentDir, Arguments, Request);
  WriteTextFile(Nested, '-Fuedited'#10);
  Search := CompilerSearch(Request, Arguments, Files);
  Expect<Boolean>(Search.DynamicLink).ToBe(True);
  Expect<string>(Search.Uncertain).ToBe('');
  Expect<Integer>(Length(Search.UnitPaths)).ToBe(3);
  Expect<string>(Search.UnitPaths[0]).ToBe('priority');
  Expect<string>(Search.UnitPaths[1]).ToBe('captured');
  Expect<string>(Search.UnitPaths[2]).ToBe('x86_64-win64');
  Request.Target.Architecture := 'x86';
  WriteTextFile(Cfg, '#IFDEF WIN32'#10'-Fu$FPCTARGET'#10'#ENDIF'#10);
  Files := CaptureCompilerOptions(GetCurrentDir, Arguments, Request);
  Search := CompilerSearch(Request, Arguments, Files);
  Expect<string>(Search.UnitPaths[1]).ToBe('i386-win32');
  WriteTextFile(Cfg, '#INCLUDE ' + Root + '$FPCTARGET.cfg'#10);
  Files := CaptureCompilerOptions(GetCurrentDir, Arguments, Request);
  Search := CompilerSearch(Request, Arguments, Files);
  Expect<Boolean>(Pos('i386-win32.cfg', Search.DynamicUnit) > 0).ToBe(True);

  { Bind native enumeration order independently of argument spelling.
    FPC reverses the matches for a response, but not the CLI. }
  WriteTextFile(Root + 'dirs/left/u/Provider.pas', 'unit Provider;');
  WriteTextFile(Root + 'dirs/right/u/Provider.pas', 'unit Provider;');
  Arguments[0] := '-Fu' + Root + 'dirs/*/u';
  Arguments[1] := '-Fi' + Root + 'dirs/*/u';
  WriteTextFile(Cfg, Arguments[0] + #10 + Arguments[1] + #10);
  Files := CaptureCompilerOptions(GetCurrentDir, Arguments, Request);
  InlineSearch := CompilerSearch(Request, Arguments, Files);
  SetLength(Arguments, 1);
  Arguments[0] := '@' + Cfg;
  Files := CaptureCompilerOptions(GetCurrentDir, Arguments, Request);
  Search := CompilerSearch(Request, Arguments, Files);
  Expect<Integer>(Length(InlineSearch.ExpandedSearch)).ToBe(4);
  Expect<Integer>(Length(Search.ExpandedSearch)).ToBe(4);
  for I := 0 to 1 do
  begin
    Expect<string>(InlineSearch.UnitPaths[I]).ToBe(Search.UnitPaths[1 - I]);
    Expect<string>(InlineSearch.IncludePaths[I]).ToBe(Search.IncludePaths[1 - I]);
    Expect<string>(InlineSearch.ExpandedSearch[I]).ToBe('wildcard:-Fu'
      + ProjectRelativePath(GetCurrentDir, ExpandFileName(InlineSearch.UnitPaths[I])));
    Expect<string>(InlineSearch.ExpandedSearch[I + 2]).ToBe('wildcard:-Fi'
      + ProjectRelativePath(GetCurrentDir, ExpandFileName(InlineSearch.IncludePaths[I])));
    Expect<string>(InlineSearch.ExpandedSearch[I]).ToBe(Search.ExpandedSearch[I]);
    Expect<string>(InlineSearch.ExpandedSearch[I + 2]).ToBe(Search.ExpandedSearch[I + 2]);
  end;
  { A symbol supplied by an external profile may activate paths which
    were absent from the advisory unit view. }
  WriteTextFile(Cfg, '#IFDEF EXTERNAL_SYMBOL'#10'-Fu' + Root + 'dirs/*/u'#10'#ENDIF'#10);
  Files := CaptureCompilerOptions(GetCurrentDir, Arguments, Request);
  Search := CompilerSearch(Request, Arguments, Files);
  Expect<Integer>(Length(Search.UnitPaths)).ToBe(0);
  Expect<Integer>(Length(Search.ExpandedSearch)).ToBe(2);
  for I := 0 to 1 do
    Expect<string>(Search.ExpandedSearch[I]).ToBe(InlineSearch.ExpandedSearch[I]);
  Request.Target.Architecture := 'x86_64';
  WriteTextFile(Cfg, '#IFDEF CPU64'#10'-Fu' + Root + 'dirs/*/u'#10'#ENDIF'#10);
  Files := CaptureCompilerOptions(GetCurrentDir, Arguments, Request);
  Search := CompilerSearch(Request, Arguments, Files);
  Expect<Integer>(Length(Search.UnitPaths)).ToBe(2);
  Expect<Integer>(Length(Search.ExpandedSearch)).ToBe(2);
  for I := 0 to 1 do
    Expect<string>(Search.UnitPaths[I]).ToBe(InlineSearch.UnitPaths[1 - I]);
end;

{ The mode options reach every module before its own directives. A line
  that only FPC can activate leaves both ways to end a comment open. }
procedure TUnitVariantTests.TestCommentOptions;
var
  Request: TLWPTBuildRequest;
  Files: TLWPTOptionFiles;
  Arguments: LWPT.Core.TStringArray;
  Cfg: string;

  procedure Check(const AConfiguration: string; const AFlat, AUncertain: Boolean;
    const ADefault: string = '');
  var
    Search: TLWPTCompilerSearch;
  begin
    WriteTextFile(Cfg, AConfiguration);
    Files := CaptureCompilerOptions(GetCurrentDir, Arguments, Request);
    Files.DefaultOptions := nil;
    if ADefault <> '' then Files.DefaultOptions := LWPT.Core.TStringArray.Create(ADefault);
    Search := CompilerSearch(Request, Arguments, Files);
    Expect<Boolean>(Search.Comments.Uncertain).ToBe(AUncertain);
    if not AUncertain then Expect<Boolean>(Search.Comments.Flat).ToBe(AFlat);
  end;

begin
  Request := Default(TLWPTBuildRequest);
  Cfg := IncludeTrailingPathDelimiter(FRoot) + 'mode.cfg';
  Arguments := LWPT.Core.TStringArray.Create('-O2', '@' + Cfg);
  Check('-O1'#10, False, False);
  Check('-Mdelphi'#10, True, False);
  Check('#IFDEF FPC'#10'-Mdelphi'#10'#ENDIF'#10, True, False);
  Check('#IFDEF OUTSIDE'#10'-Mdelphi'#10'#ENDIF'#10, False, True);
  { The machine's configuration counts unless the project names a mode.
    A switch for nesting alone does not name one. }
  Check('-O1'#10, False, True, '-Mdelphi');
  Check('-Mobjfpc'#10, False, False, '-Mdelphi');
  Check('-Mnestedcomments-'#10, True, True, '-Miso');
  Arguments := LWPT.Core.TStringArray.Create('@' + Cfg, '-Mobjfpc');
  Check('-Mdelphi'#10, False, False);
  Arguments := LWPT.Core.TStringArray.Create('-Mobjfpc', '@' + Cfg);
  Check('-Mdelphi'#10, True, False);
end;

procedure TUnitVariantTests.TestAdapterDirectories;

  procedure Check(const ADriver: TLWPTCompilerDriver; const AExpected, AFlag: string);
  var
    Request: TLWPTBuildRequest;
    Options: TLWPTCompilerInvocationOptions;
    Arguments: LWPT.Core.TStringArray;
    Argument, Directory: string;
    View: TLWPTUnitView;
    Target: TLWPTTarget;
    Found: Boolean;
  begin
    try
      if ADriver.CompilerID = BLAISE_COMPILER_ID then
      begin
        Target := Default(TLWPTTarget);
        Target.OS := 'linux';
        Target.Architecture := 'x86_64';
      end
      else Target := ADriver.ConfiguredTarget;
      Request := ADriver.CreateBuildRequestForTarget(FRoot + '/main.pas',
        FRoot + '/build/app', Target);
      SetLength(Request.Inputs.UnitPaths, 1);
      Request.Inputs.UnitPaths[0] := FRoot + '/source';
      Options := BuildCompilerInvocationOptions(FRoot + '/paths.cfg', False);
      ConfigureBuildUnitPaths(ADriver.ConfigurationUnits, Request, Options);
      Expect<string>(Options.ConfigurationFile).ToBe('');
      View := ResolveUnitView(Request, False, nil, Default(TLWPTOptionFiles));
      Expect<Integer>(Length(View.Families)).ToBe(1);
      Expect<string>(View.Selection[0]).ToBe(AExpected);
      Expect<Boolean>(View.HasInstalledView).ToBe(True);
      Directory := GetCurrentDir;
      Request := PrepareUnitView(View, Request, FRoot + '/' + ADriver.CompilerID,
        Options, Directory);
      Arguments := ADriver.BuildArguments(Request, Options);
      Found := False;
      for Argument in Arguments do
      begin
        Expect<Boolean>(Pos('stale-dispatch', Argument) = 0).ToBe(True);
        if Argument = AFlag + Options.UnitViewDirectory then Found := True;
      end;
      Expect<Boolean>(Found).ToBe(True);
    finally
      ADriver.Free;
    end;
  end;
begin
  WriteTextFile(FRoot + '/paths.cfg', '-Fu' + FRoot + '/dep'#10
    + '-Fu.lwpt/variants/stale-dispatch'#10);
  Put('dep/Value.pas', 'Value');
  Put('dep/Value.Unix.pas', 'Value');
  Put('dep/Value.Windows.pas', 'Value');
  Check(TLWPTBlaiseCompilerDriver.Create, 'Value.Unix.pas', '');
  Check(TLWPTDelphiCompilerDriver.Create('dcc64.exe'), 'Value.Windows.pas', '-U');
  Check(TLWPTLakonCompilerDriver.Create, 'Value.pas', '');
end;

procedure TUnitVariantTests.SetupTests;
begin
  Test('requested target selects Darwin, Unix, Windows or fallback', TestTargets);
  Test('standalone dotted units retain their full identity', TestDotted);
  Test('reject conflicting declarations and spelling', TestMismatches);
  Test('an earlier ordinary unit retains priority', TestSearchOrder);
  Test('discover installed units before translating adapter flags', TestAdapterDirectories);
  Test('resolve response files from one snapshot and preserve sysroot paths', TestSearchOptions);
  Test('compiler options set the comment mode of every module', TestCommentOptions);
end;

begin
  TestRunnerProgram.AddSuite(TUnitVariantTests.Create('Pascal unit siblings'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

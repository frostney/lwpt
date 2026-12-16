program LWPT.UnitVariants.Test;

{$I Shared.inc}
{$J-}

uses
  SysUtils,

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
  Put('Demo.pas', 'Demo');
  WriteTextFile(FRoot + '/Demo.Windows.pas', 'program App; uses Demo; begin end.');
  Put('Foo.Windows.pas', 'Foo.Windows');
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

procedure TUnitVariantTests.SetupTests;
begin
  Test('requested target selects Darwin, Unix, Windows or fallback', TestTargets);
  Test('standalone dotted units retain their full identity', TestDotted);
  Test('reject conflicting declarations and spelling', TestMismatches);
  Test('an earlier ordinary unit retains priority', TestSearchOrder);
end;

begin
  TestRunnerProgram.AddSuite(TUnitVariantTests.Create('Pascal unit siblings'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

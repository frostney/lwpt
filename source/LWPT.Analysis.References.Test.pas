program LWPT.Analysis.References.Test;

{$I Shared.inc}

uses
  SysUtils,

  LWPT.Analysis.Pascal,
  LWPT.Analysis.References,
  LWPT.Core,
  TestingPascalLibrary;

type
  TLWPTReferenceTests = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure Sections;
    procedure ConditionalTerminators;
    procedure Includes;
    procedure Branches;
    procedure Defines;
    procedure Fragments;
    procedure GuardedFiles;
    procedure DottedNames;
    procedure ByteOrderMark;
    procedure IndependentGuards;
  end;

function References(const AText, ASource: string; const ADefines: LWPT.Core.TStringArray;
  const AInUses: Boolean): TLWPTSourceReferences;
begin
  Result := SourceReferences(AText, ASource, ADefines, AInUses,
    Default(TLWPTPascalCommentMode), nil);
end;

procedure TLWPTReferenceTests.ConditionalTerminators;
var
  Refs: TLWPTSourceReferences;
  Mode, Problem, Text: string;
begin
  { A semicolon in the other branch does not close the selected list.
    Keep a later include even after skipping unrelated routine tokens. }
  Refs := References('unit Demo; interface'#10
    + '{$ifdef TARGET}UsEs Active{$else}const Value = 1;{$endif}'#10
    + ', Next in ''../src/Next.pas'';'#10
    + 'implementation procedure Run; begin &uses := 0; {$i ../body.inc} end; end.',
    'demo.pas', ['TARGET'], False);
  Expect<Integer>(Length(Refs.Items)).ToBe(3);
  Expect<string>(Refs.Items[0].Name).ToBe('Active');
  Expect<string>(Refs.Items[1].ExplicitPath).ToBe('../src/Next.pas');
  Expect<Integer>(Refs.Items[1].Line).ToBe(3);
  Expect<string>(Refs.Items[2].Name).ToBe('../body.inc');
  Expect<Integer>(Refs.Items[2].Line).ToBe(4);
  Expect<string>(Refs.Uncertain).ToBe('');
  Refs := References('const S = ''line'#10'break'';', 'demo.pas', nil, False);
  Expect<Boolean>(Pos('line break', Refs.Uncertain) > 0).ToBe(True);
  Refs := References('{$ifndef X}don''t{$else}'#10'{$I body.inc}'#10'{$endif}'#10'{$ifndef X}can''t{$endif}',
    'demo.pas', ['X'], False);
  Expect<Boolean>(Pos('line break', Refs.Uncertain) > 0).ToBe(True);
  Refs := References('{$modeswitch multilinestrings+}const S = `line { '''#10'uses No;`; {$I body.inc}', 'demo.pas', nil, False);
  Expect<Integer>(Length(Refs.Items)).ToBe(1);
  Expect<string>(Refs.Uncertain).ToBe('');
  Refs := References('{$mode delphi}const S = '''''''#10'it''s {'#10'uses No;'#10'''''''; {$I body.inc}', 'demo.pas', nil, False);
  Expect<Integer>(Length(Refs.Items)).ToBe(1);
  Expect<string>(Refs.Uncertain).ToBe('');
  { FPC reads such a string line by line where it skips it. Its closing
    quotes hide the rest of their line, and a brace inside it opens a
    comment, so these conditions pair up differently there. Other modes
    have no such strings. }
  for Mode in LWPT.Core.TStringArray.Create('delphi', 'fpc') do
    for Text in LWPT.Core.TStringArray.Create('a'#10'''''''; {$ifdef X}', '{'#10'''''''; {$ifdef X} }') do
    begin
      Problem := '';
      try
        Refs := References('{$mode ' + Mode + '}{$ifdef Z}const S = '''''''#10 + Text + #10'{$else}'#10'{$I body.inc}'#10'{$endif}'#10
          + '{$endif}', 'demo.pas', ['X'], False);
        Problem := Refs.Uncertain;
      except
        on E: ELWPTPascalAnalysisError do Problem := E.Message;
      end;
      Expect<Boolean>(Problem <> '').ToBe(True);
    end;
  for Text in LWPT.Core.TStringArray.Create('`alt/foo.pas`', ''''''''#10'alt/foo.pas'#10'''''''') do
  begin
    Refs := References('program Demo; {$mode objfpc} uses Foo in ' + Text + ';', 'demo.pas', nil, False);
    Expect<Boolean>(Pos('unit filename', Refs.Uncertain) > 0).ToBe(True);
  end;
end;

procedure TLWPTReferenceTests.Sections;
var
  Refs: TLWPTSourceReferences;
begin
  Refs := References('unit Example; interface uses &Unit.Name, '#10
    + 'Second in ''dir/It''''s me.pp''; // uses Never;'#10
    + 'const S = ''uses No; {$I Hidden.inc}''; {uses Nope;} '#10
    + 'implementation uses Third; end.', 'Example.pas', nil, False);
  Expect<Integer>(Length(Refs.Items)).ToBe(3);
  Expect<string>(Refs.Items[0].Name).ToBe('Unit.Name');
  Expect<Integer>(Refs.Items[1].Line).ToBe(2);
  Expect<string>(Refs.Items[1].ExplicitPath).ToBe('dir/It''s me.pp');
  Expect<string>(Refs.Items[2].Name).ToBe('Third');
  Expect<string>(Refs.Uncertain).ToBe('');
end;

procedure TLWPTReferenceTests.Includes;
var
  Refs: TLWPTSourceReferences;
begin
  Refs := References('{$I-}{$I+}{$I %FILE%}{$I %DATE}{$I "A B.inc"}'
    + '{$I ''%DATE%''}{$I "%FILE%"}{$I ''%FILENUM''}'
    + '(*$INCLUDE ''Inner.inc'' extra*){$i local extra}'
    + '(*$include %mixed_Case%*)', 'p.pas', nil, False);
  Expect<Integer>(Length(Refs.Items)).ToBe(3);
  Expect<Boolean>(Refs.Items[0].Kind = rkInclude).ToBe(True);
  Expect<string>(Refs.Items[0].Name).ToBe('A B.inc');
  Expect<string>(Refs.Items[1].Name).ToBe('Inner.inc');
  Expect<string>(Refs.Items[2].Name).ToBe('local');
  Expect<Integer>(Length(Refs.Substitutions)).ToBe(6);
  Expect<string>(Refs.Substitutions[1]).ToBe('DATE');
  Expect<string>(Refs.Substitutions[2]).ToBe('DATE');
  Expect<string>(Refs.Substitutions[5]).ToBe('MIXED_CASE');
end;

procedure TLWPTReferenceTests.Branches;
var
  Refs: TLWPTSourceReferences;
begin
  Refs := References('uses A {$if x}, B; {$elseif y}, C; '
    + '{$else}, D {$ifdef E}, E{$endif};{$ifend} begin Done; end.',
    'p.pas', nil, False);
  Expect<Integer>(Length(Refs.Items)).ToBe(5);
  Expect<string>(Refs.Items[2].Name).ToBe('C');
  Expect<string>(Refs.Items[4].Name).ToBe('E');
  Expect<string>(Refs.Uncertain).ToBe('');
  Refs := References('uses {$ifdef UNIX}BaseUnix;{$endif}'
    + '{$ifdef MSWINDOWS}Windows;{$endif}const Magic = 1;',
    'p.pas', nil, False);
  Expect<Integer>(Length(Refs.Items)).ToBe(2);
  Expect<string>(Refs.Uncertain).ToBe('');
  { The last name can be selected by two independent platform guards
    with a shared terminator, as in the toolkit's own uses clauses. }
  Refs := References('uses Common, {$ifdef UNIX}BaseUnix, Termio{$endif}'
    + '{$ifdef MSWINDOWS}Windows{$endif};', 'p.pas', nil, False);
  Expect<Boolean>(Refs.Incomplete).ToBe(False);
  Expect<Integer>(Length(Refs.Items)).ToBe(4);
  Expect<string>(Refs.Items[2].Name).ToBe('Termio');
  Expect<string>(Refs.Items[3].Name).ToBe('Windows');
  Refs := References('uses Common, First Second;', 'p.pas', nil, False);
  Expect<Boolean>(Refs.Incomplete).ToBe(True);
  Refs := References('uses {$ifdef A}Provider in{$endif}'
    + '{$ifdef B}Filename{$endif};', 'p.pas', nil, False);
  Expect<Boolean>(Refs.Incomplete).ToBe(True);
end;

procedure TLWPTReferenceTests.Defines;
var
  Refs: TLWPTSourceReferences;
begin
  Refs := References('uses {$ifndef X}One{$else}Two{$endif},'
    + '{$ifdef Y}Three{$else}Four{$endif},'
    + '{$ifdef X}Five{$else}Six{$endif};{$undef X}'
    + '{$ifdef X}uses Seven;{$else}uses Eight;{$endif}',
    'p.pas', LWPT.Core.TStringArray.Create('x'), False);
  Expect<Integer>(Length(Refs.Items)).ToBe(6);
  Expect<string>(Refs.Items[0].Name).ToBe('Two');
  Expect<string>(Refs.Items[3].Name).ToBe('Five');
  Expect<string>(Refs.Items[5].Name).ToBe('Eight');
end;

procedure TLWPTReferenceTests.Fragments;
var
  Refs: TLWPTSourceReferences;
begin
  Refs := References('uses A, {$I list.inc}, C;', 'p.pas', nil, False);
  Expect<Boolean>(Refs.Uncertain <> '').ToBe(True);
  Expect<Boolean>(Refs.Incomplete).ToBe(False);
  Expect<Boolean>(Refs.Items[1].InUses).ToBe(True);
  Refs := References('uses A, {$I list.inc}, C; {$define UNITNAME:=D,E}',
    'p.pas', nil, False);
  Expect<Boolean>(Refs.Incomplete).ToBe(True);
  Refs := References('{$define Name := D} uses Name;', 'p.pas', nil, False);
  Expect<string>(Refs.UnitMacros[0].Name).ToBe('Name');
  Expect<string>(Refs.UnitMacros[0].Replacement).ToBe('D');
  Refs := References('{$define N:=3}{$define LabelText:=''Don''''t''}'
    + '{$define TItem:=Integer}', 'p.pas', nil, False);
  Expect<Boolean>(Refs.Incomplete).ToBe(False);
  Expect<Integer>(Length(Refs.UnitMacros)).ToBe(1);
  Expect<string>(Refs.UnitMacros[0].Replacement).ToBe('Integer');
  Refs := References('{$define Imports:=uses}', 'p.pas', nil, False);
  Expect<Boolean>(Refs.Incomplete).ToBe(True);
  Refs := References('{$define N:=3, Another}', 'p.pas', nil, False);
  Expect<Boolean>(Refs.Incomplete).ToBe(True);
  Refs := References('{$define Name:=''text'', Another}', 'p.pas', nil, False);
  Expect<Boolean>(Refs.Incomplete).ToBe(True);
  Refs := References('B, &uses', 'list.inc', nil, True);
  Expect<Integer>(Length(Refs.Items)).ToBe(2);
  Expect<string>(Refs.Items[1].Name).ToBe('uses');
  Refs := References('{$UNITPATH ..}', 'p.pas', nil, False);
  Expect<Boolean>(Refs.Uncertain <> '').ToBe(True);
  Expect<Boolean>(Refs.ChangesSearchPath).ToBe(True);
  Refs := References('uses A, {$I list.inc}, B; {$INCLUDEPATH ..}', 'p.pas', nil, False);
  Expect<Boolean>(Refs.ChangesSearchPath).ToBe(True);
  Refs := References('{$LINKLIB c}{$linklib libs/libz.a, static}{$LINKLIB ''a b'',shared}'
    + '{$LINKLIB "q.so"}{$LINKLIB}', 'p.pas', nil, False);
  Expect<Boolean>(Refs.ChangesSearchPath).ToBe(False);
  Expect<Boolean>(Refs.UnverifiedLink).ToBe(False);
  Expect<Integer>(Length(Refs.LinkedLibraries)).ToBe(4);
  Expect<string>(Refs.LinkedLibraries[0]).ToBe('c');
  Expect<string>(Refs.LinkedLibraries[1]).ToBe('libs/libz.a');
  Expect<string>(Refs.LinkedLibraries[2]).ToBe('a b');
  Expect<string>(Refs.LinkedLibraries[3]).ToBe('q.so');
  Refs := References('{$ifdef A}{$LINKLIB used}{$else}{$LINKLIB skipped}{$endif}',
    'p.pas', TStringArray.Create('A'), False);
  Expect<Integer>(Length(Refs.LinkedLibraries)).ToBe(1);
  Expect<string>(Refs.LinkedLibraries[0]).ToBe('used');
  Refs := References('{$ifdef A}{$LINKLIB $dir/z}{$endif}', 'p.pas', nil, False);
  Expect<Boolean>(Refs.UnverifiedLink).ToBe(True);
  Refs := References('{$NAMESPACES Vendor, Other.Part}', 'p.pas', nil, False);
  Expect<Integer>(Length(Refs.UnitScopes)).ToBe(2);
  Expect<string>(Refs.UnitScopes[0]).ToBe('Vendor');
  Expect<string>(Refs.UnitScopes[1]).ToBe('Other');
  Expect<Boolean>(Refs.Uncertain <> '').ToBe(True);
  { FPC does not evaluate the condition of a nested branch it skips. }
  Refs := References('{$ifndef A}{$if fileexists(''x'')}{$endif}{$endif}', 'p.pas',
    TStringArray.Create('A'), False);
  Expect<Integer>(Length(Refs.Problems)).ToBe(0);
  Refs := References('{$if fileexists(''x'')}{$endif}', 'p.pas', nil, False);
  Expect<Integer>(Length(Refs.Problems)).ToBe(1);
  Refs := References(#10'{$ifdef B}{$elseif FILEEXISTS(''x'')}{$endif}', 'p.pas', nil, False);
  Expect<Integer>(Length(Refs.Problems)).ToBe(1);
  Expect<Integer>(Refs.Problems[0].Line).ToBe(2);
  Refs := References('{$L+}{$L-}{$R+}{$R-}', 'p.pas', nil, False);
  Expect<string>(Refs.Uncertain).ToBe('');
  Expect<Integer>(Length(Refs.LinkedObjects) + Length(Refs.LinkedResources)).ToBe(0);
  Refs := References('{$R ../a.res}(*$RESOURCE ''a b.res''*)'
    + '{$L ../code/value.o}{$LINK bare}', 'p.pas', nil, False);
  Expect<Boolean>(Refs.UnverifiedLink).ToBe(False);
  Expect<Integer>(Length(Refs.LinkedResources)).ToBe(2);
  Expect<string>(Refs.LinkedResources[0]).ToBe('../a.res');
  Expect<string>(Refs.LinkedResources[1]).ToBe('a b.res');
  Expect<Integer>(Length(Refs.LinkedObjects)).ToBe(2);
  Expect<string>(Refs.LinkedObjects[0]).ToBe('../code/value.o');
  Expect<string>(Refs.LinkedObjects[1]).ToBe('bare.o');
  Refs := References('{$R *.res}', 'p.pas', nil, False);
  Expect<Boolean>(Refs.UnverifiedLink).ToBe(False);
  Expect<string>(Refs.LinkedResources[0]).ToBe('*.res');
  Refs := References('{$R assets/*.res}', 'p.pas', nil, False);
  Expect<Boolean>(Refs.UnverifiedLink).ToBe(True);
  Refs := References('{$R images.rc}', 'p.pas', nil, False);
  Expect<Boolean>(Refs.UnverifiedLink).ToBe(True);
  Refs := References('{$OBJECTPATH ../code}', 'p.pas', nil, False);
  Expect<Boolean>(Refs.ChangesSearchPath).ToBe(True);
end;

procedure TLWPTReferenceTests.GuardedFiles;
const
  Text = 'uses A {$ifdef ALT}in ''alt/A.pas''{$endif}, B;';
var
  Refs: TLWPTSourceReferences;
begin
  Refs := References(Text, 'app.pas', nil, False);
  Expect<Integer>(Length(Refs.Items)).ToBe(3);
  Expect<string>(Refs.Items[0].ExplicitPath).ToBe('alt/A.pas');
  Expect<string>(Refs.Items[1].Name).ToBe('A');
  Expect<string>(Refs.Items[1].ExplicitPath).ToBe('');
  Expect<string>(Refs.Items[2].Name).ToBe('B');
  Refs := References(Text, 'app.pas', LWPT.Core.TStringArray.Create('ALT'), False);
  Expect<Integer>(Length(Refs.Items)).ToBe(2);
  Expect<string>(Refs.Items[0].ExplicitPath).ToBe('alt/A.pas');
  Expect<string>(Refs.Items[1].Name).ToBe('B');
  Refs := References('uses A in {$if x}''first.pas''{$else}''second.pas''{$endif},'
    + ' {$ifdef Z}Z{$else}Y{$endif} in ''last.pas'';', 'app.pas', nil, False);
  Expect<Integer>(Length(Refs.Items)).ToBe(4);
  Expect<string>(Refs.Items[0].ExplicitPath).ToBe('first.pas');
  Expect<string>(Refs.Items[1].ExplicitPath).ToBe('second.pas');
  Expect<string>(Refs.Items[2].Name).ToBe('Z');
  Expect<string>(Refs.Items[3].Name).ToBe('Y');
  Expect<string>(Refs.Uncertain).ToBe('');
end;

procedure TLWPTReferenceTests.IndependentGuards;
var
  Refs: TLWPTSourceReferences;
  Assumptions: LWPT.Core.TStringArray;
begin
  Assumptions := ['X', 'Y'];
  Refs := References('{$undef Other}{$define X}{$I ''%FILE%''}{$undef Y}'
    + 'uses {$ifdef X}First{$else}Incorrect{$endif},'
    + '{$ifdef Y}Second{$else}Third{$endif};', 'app.pas', Assumptions, False);
  Expect<Integer>(Length(Refs.Items)).ToBe(3);
  Expect<string>(Refs.Items[0].Name).ToBe('First');
  Expect<string>(Assumptions[1]).ToBe('Y');
end;

procedure TLWPTReferenceTests.DottedNames;
const
  Text = 'uses {$ifdef NS}Vendor.{$endif}Clock, '
    + 'Other{$ifdef NS}.Date{$endif}, Platform.{$ifopt R+}A{$else}B{$endif};';
var
  Refs: TLWPTSourceReferences;
begin
  Refs := References(Text, 'main.pas', nil, False);
  Expect<string>(Refs.Uncertain).ToBe('');
  Expect<Integer>(Length(Refs.Items)).ToBe(6);
  Expect<string>(Refs.Items[0].Name).ToBe('Vendor.Clock');
  Expect<string>(Refs.Items[1].Name).ToBe('Clock');
  Expect<string>(Refs.Items[2].Name).ToBe('Other.Date');
  Expect<string>(Refs.Items[3].Name).ToBe('Other');
  Expect<string>(Refs.Items[4].Name).ToBe('Platform.A');
  Expect<string>(Refs.Items[5].Name).ToBe('Platform.B');
  Refs := References(Text, 'main.pas', ['NS'], False);
  Expect<Integer>(Length(Refs.Items)).ToBe(4);
  Expect<string>(Refs.Items[0].Name).ToBe('Vendor.Clock');
  Expect<string>(Refs.Items[1].Name).ToBe('Other.Date');
  Refs := References('uses A' + StringReplace(StringOfChar('!', 15), '!',
    '{$ifdef X}.P{$else}.Q{$endif}', [rfReplaceAll]) + ';', 'main.pas', nil, False);
  Expect<Boolean>(Pos('too many conditional', Refs.Uncertain) > 0).ToBe(True);
end;

procedure TLWPTReferenceTests.ByteOrderMark;
const
  BOM = #$EF#$BB#$BF;
var
  Refs: TLWPTSourceReferences;
begin
  Refs := References(BOM + 'uses Clock; begin end.', 'main.pas', nil, False);
  Expect<string>(Refs.Items[0].Name).ToBe('Clock');
  Expect<Integer>(Refs.Items[0].Line).ToBe(1);
  Refs := References(BOM + 'Clock, Widget', 'list.inc', nil, True);
  Expect<string>(Refs.Items[0].Name).ToBe('Clock');
  Expect<string>(Refs.Items[1].Name).ToBe('Widget');
  Refs := References('uses', 'start.inc', nil, False);
  Expect<Boolean>(Pos('file boundary', Refs.Uncertain) > 0).ToBe(True);
end;

procedure TLWPTReferenceTests.SetupTests;
begin
  Test('keep conditional terminators, explicit paths and body includes', ConditionalTerminators);
  Test('retain alternative dotted names through conditionals', DottedNames);
  Test('read UTF-8 programs and flag open include boundaries', ByteOrderMark);
  Test('carry pending explicit paths through conditional arms', GuardedFiles);
  Test('preserve independent assumptions through substitutions', IndependentGuards);
  Test('preserve spelling, line and explicit path across both sections', Sections);
  Test('separate both include styles from switches and substitutions', Includes);
  Test('union nested conditional branches that end their own uses list', Branches);
  Test('narrow only known simple guards while definitions hold', Defines);
  Test('propagate uses context into fragments and identify uncertain inputs', Fragments);
end;

begin
  TestRunnerProgram.AddSuite(TLWPTReferenceTests.Create(PROJECT_NAME + '.Analysis.References'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

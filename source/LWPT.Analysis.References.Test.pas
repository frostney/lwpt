program LWPT.Analysis.References.Test;

{$I Shared.inc}

uses
  SysUtils,

  LWPT.Analysis.References,
  LWPT.Core,
  TestingPascalLibrary;

type
  TReferences = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure Sections;
    procedure Includes;
    procedure Branches;
    procedure Defines;
    procedure Fragments;
  end;

procedure TReferences.Sections;
var
  Refs: TLWPTSourceReferences;
begin
  Refs := SourceReferences('unit Example; interface uses &Unit.Name, '#10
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

procedure TReferences.Includes;
var
  Refs: TLWPTSourceReferences;
begin
  Refs := SourceReferences('{$I-}{$I+}{$I %FILE%}{$I "A B.inc"}'
    + '(*$INCLUDE ''Inner.inc''*){$i local}', 'p.pas', nil, False);
  Expect<Integer>(Length(Refs.Items)).ToBe(3);
  Expect<Boolean>(Refs.Items[0].Kind = rkInclude).ToBe(True);
  Expect<string>(Refs.Items[0].Name).ToBe('A B.inc');
  Expect<string>(Refs.Items[1].Name).ToBe('Inner.inc');
  Expect<string>(Refs.Items[2].Name).ToBe('local');
end;

procedure TReferences.Branches;
var
  Refs: TLWPTSourceReferences;
begin
  Refs := SourceReferences('uses A {$if x}, B; {$elseif y}, C; '
    + '{$else}, D {$ifdef E}, E{$endif};{$ifend} begin Done; end.',
    'p.pas', nil, False);
  Expect<Integer>(Length(Refs.Items)).ToBe(5);
  Expect<string>(Refs.Items[2].Name).ToBe('C');
  Expect<string>(Refs.Items[4].Name).ToBe('E');
  Expect<string>(Refs.Uncertain).ToBe('');
  Refs := SourceReferences('uses {$ifdef UNIX}BaseUnix;{$endif}'
    + '{$ifdef MSWINDOWS}Windows;{$endif}const Magic = 1;',
    'p.pas', nil, False);
  Expect<Integer>(Length(Refs.Items)).ToBe(2);
  Expect<string>(Refs.Uncertain).ToBe('');
end;

procedure TReferences.Defines;
var
  Refs: TLWPTSourceReferences;
begin
  Refs := SourceReferences('uses {$ifndef X}One{$else}Two{$endif},'
    + '{$ifdef Y}Three{$else}Four{$endif},'
    + '{$ifdef X}Five{$else}Six{$endif};{$undef X}'
    + '{$ifdef X}uses Seven;{$else}uses Eight;{$endif}',
    'p.pas', LWPT.Core.TStringArray.Create('x'), False);
  Expect<Integer>(Length(Refs.Items)).ToBe(6);
  Expect<string>(Refs.Items[0].Name).ToBe('Two');
  Expect<string>(Refs.Items[3].Name).ToBe('Five');
  Expect<string>(Refs.Items[5].Name).ToBe('Eight');
end;

procedure TReferences.Fragments;
var
  Refs: TLWPTSourceReferences;
begin
  Refs := SourceReferences('uses A, {$I list.inc}, C;', 'p.pas', nil, False);
  Expect<Boolean>(Refs.Uncertain <> '').ToBe(True);
  Expect<Boolean>(Refs.Items[1].InUses).ToBe(True);
  Refs := SourceReferences('B, &uses', 'list.inc', nil, True);
  Expect<Integer>(Length(Refs.Items)).ToBe(2);
  Expect<string>(Refs.Items[1].Name).ToBe('uses');
  Refs := SourceReferences('{$UNITPATH ..}', 'p.pas', nil, False);
  Expect<Boolean>(Refs.Uncertain <> '').ToBe(True);
end;

procedure TReferences.SetupTests;
begin
  Test('preserve spelling, line and explicit path across both sections', Sections);
  Test('separate both include styles from switches and substitutions', Includes);
  Test('union nested conditional branches that end their own uses list', Branches);
  Test('narrow only known simple guards while definitions hold', Defines);
  Test('propagate uses context into fragments and identify uncertain inputs', Fragments);
end;

begin
  TestRunnerProgram.AddSuite(TReferences.Create(PROJECT_NAME + '.Analysis.References'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

program LWPT.Impact.Test;

{$I Shared.inc}

uses
  SysUtils,

  LWPT.Changes,
  LWPT.Core,
  LWPT.DependencyGraph,
  LWPT.Impact,
  LWPT.Manifest,
  TestingPascalLibrary;

type
  TLWPTImpactTests = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure Records;
    procedure InvalidRecords;
    procedure Empty;
    procedure OutsideRoot;
    procedure Aliases;
    procedure Readers;
  end;

procedure TLWPTImpactTests.Records;
var
  Events: TLWPTChanges;
begin
  Events := Default(TLWPTChanges);
  ParseChangeLine(Events, '');
  ParseChangeLine(Events, './docs/a b.md');
  ParseChangeLine(Events, 'D'#9'docs/b.md');
  ParseChangeLine(Events, 'A'#9'docs/c.md');
  ParseChangeLine(Events, 'M'#9'docs/d.md');
  ParseChangeLine(Events, 'R'#9'docs/x=y.md'#9'docs/a.md');
  Expect<Integer>(Length(Events.Items)).ToBe(5);
  Expect<string>(Events.Items[0].Path).ToBe('docs/a b.md');
  Expect<string>(ChangeName(Events.Items[1].Kind)).ToBe('deleted');
  Expect<string>(ChangeName(Events.Items[2].Kind)).ToBe('added');
  Expect<string>(ChangeName(Events.Items[3].Kind)).ToBe('modified');
  Expect<string>(ChangeName(Events.Items[4].Kind)).ToBe('renamed');
  Expect<string>(Events.Items[4].Previous).ToBe('docs/x=y.md');
  Expect<string>(Events.Items[4].Path).ToBe('docs/a.md');
end;

procedure TLWPTImpactTests.InvalidRecords;
const
  Rows: array[0..6] of string = (#9, 'X'#9'a', 'R'#9'b', 'R'#9#9'b', 'D'#9,
    'A'#9'x'#9'y', 'R'#9'a'#9'b'#9'c');
var
  Events: TLWPTChanges;
  Row: string;
  Rejected: Boolean;
begin
  Events := Default(TLWPTChanges);
  for Row in Rows do
  begin
    Rejected := False;
    try
      ParseChangeLine(Events, Row);
    except
      on ELWPTError do Rejected := True;
    end;
    if not Rejected then Fail('accepted invalid row ' + QuotedStr(Row));
    Expect<Integer>(Length(Events.Items)).ToBe(0);
  end;
end;

procedure TLWPTImpactTests.Empty;
var
  Events: TLWPTChanges;
  Graphs: TLWPTDependencyGraphs;
  Impact: TLWPTImpact;
begin
  Events := Default(TLWPTChanges);
  SetLength(Graphs, 1);
  Graphs[0].Inputs.Kind := 'test';
  Impact := AnalyzeImpact(Default(TManifest), Graphs, Events, nil);
  Expect<string>(Impact.Items[0].Run.Reason).ToBe('');
  Events.Fallback := 'lookup failed';
  Impact := AnalyzeImpact(Default(TManifest), Graphs, Events, nil);
  Expect<string>(Impact.Items[0].Run.Reason).ToBe('lookup failed');
end;

procedure TLWPTImpactTests.OutsideRoot;
var
  Events: TLWPTChanges;
  Graphs: TLWPTDependencyGraphs;
  Impact: TLWPTImpact;
begin
  Events := Default(TLWPTChanges);
  AddChange(Events, ckModified, 'docs/a.md');
  SetLength(Graphs, 1);
  Graphs[0].Inputs.Configurations := ['../compiler.cfg'];
  Impact := AnalyzeImpact(Default(TManifest), Graphs, Events, nil);
  Expect<string>(Impact.Fallback).ToBe('');
  Events.FromGit := True;
  Impact := AnalyzeImpact(Default(TManifest), Graphs, Events, nil);
  Expect<string>(Impact.Fallback).ToBe('search outside the Git diff');
  Events.Items := nil;
  Impact := AnalyzeImpact(Default(TManifest), Graphs, Events, nil);
  Expect<string>(Impact.Fallback).ToBe('search outside the Git diff');
  Graphs[0].Inputs.Configurations := nil;
  Impact := AnalyzeImpact(Default(TManifest), Graphs, Events, ['../inputs/**']);
  Expect<string>(Impact.Fallback).ToBe('extra input outside the Git diff');
end;

procedure TLWPTImpactTests.Aliases;
var
  Events: TLWPTChanges;
  Graphs: TLWPTDependencyGraphs;
  Impact: TLWPTImpact;
begin
  Events := Default(TLWPTChanges);
  AddChange(Events, ckModified, 'config/V2/data.cfg');
  SetLength(Graphs, 2);
  Impact := AnalyzeImpact(Default(TManifest), Graphs, Events, ['config/**/*.cfg']);
  Expect<string>(Impact.Items[1].Run.Reason).ToBe('extra input');
  Graphs[0].Inputs.CompilerInputs := ['config/v2'];
  Impact := AnalyzeImpact(Default(TManifest), Graphs, Events, nil);
  Expect<string>(Impact.Items[1].Run.Reason).ToBe('compiler profile input');
  Graphs[0].Inputs.CompilerInputs := nil;
  Graphs[0].Inputs.Generated := ['CONFIG/v2/data.cfg'];
  Impact := AnalyzeImpact(Default(TManifest), Graphs, Events, nil);
  Expect<string>(Impact.Items[1].Run.Reason).ToBe('generated output');
end;

procedure TLWPTImpactTests.Readers;
var
  Events: TLWPTChanges;
  Graphs: TLWPTDependencyGraphs;
  Impact: TLWPTImpact;
begin
  Events := Default(TLWPTChanges);
  AddChange(Events, ckRenamed, 'moved.txt', 'before.inc');
  SetLength(Graphs, 3);
  Graphs[0].Files := ['before.inc'];
  Graphs[1].Files := ['moved.txt'];
  Graphs[2].Inputs.Kind := 'test';
  Impact := AnalyzeImpact(Default(TManifest), Graphs, Events, nil);
  Expect<string>(Impact.Items[0].Reader.Path).ToBe('before.inc');
  Expect<string>(Impact.Items[1].Reader.Path).ToBe('moved.txt');
  Expect<string>(Impact.Items[2].Reader.Path).ToBe('');
  Expect<string>(Impact.Items[2].Run.Reason).ToBe('runtime coverage unknown');
end;

procedure TLWPTImpactTests.SetupTests;
begin
  Test('accept plain paths and tab-delimited changes', Records);
  Test('reject truncated records and surplus fields', InvalidRecords);
  Test('distinguish a clean tree from failed enumeration', Empty);
  Test('keep Git queries broad for inputs beyond the project', OutsideRoot);
  Test('match declared globs and conservatively fold path case', Aliases);
  Test('check both paths of a rename and keep runtime tests separate', Readers);
end;

begin
  TestRunnerProgram.AddSuite(TLWPTImpactTests.Create(PROJECT_NAME + '.Impact'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

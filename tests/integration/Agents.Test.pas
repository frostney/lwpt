{ Agents.Test — pins lwpt agents subcommand semantics (ADR-0027,
  ADR-0075).

  `lwpt agents` writes a constant marker-fenced block into the project's
  AGENTS.md, `--check` verifies it byte for byte, and `--schema` prints
  the manifest schema. The block's exact text is pinned here because
  changing it makes the block committed in every project stale. }

program Agents.Test;

{$mode delphi}{$H+}

uses
  Classes,
  SysUtils,

  LWPT.Manifest.Schema,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.Scratch;

const
  MARKER_BEGIN = '<!-- lwpt:agents:begin -->';
  MARKER_END   = '<!-- lwpt:agents:end -->';
  BLOCK = MARKER_BEGIN + #10#10
    + '- `lwpt --help` lists the toolkit''s commands and '
    + '`lwpt <command> --help` describes one.'#10
    + '- `lwpt run` lists this project''s tasks.'#10
    + '- `lwpt agents --schema` prints the `lwpt.toml` schema.'#10#10
    + MARKER_END;
  { Shape of a block an earlier release wrote. }
  OLD_BLOCK = MARKER_BEGIN + #10#10
    + '## `lwpt` command reference'#10#10
    + '### Subcommands'#10#10
    + '- `lwpt install [--frozen]` — Resolve and fetch dependencies'#10#10
    + '### Run tasks'#10#10
    + 'No run tasks declared in `lwpt.toml`.'#10#10
    + MARKER_END;

type
  TAgentsE2E = class(TTestSuite)
  private
    FOrigDir, FScratch: string;
    procedure SetupScratchProject;
    function AgentsPath: string;
    function ReadAgents: string;
  protected
    procedure BeforeAll; override;
    procedure AfterAll;  override;
  public
    procedure SetupTests; override;
    procedure TestGenerateCreatesTheBlock;
    procedure TestSecondRunIsByteIdempotent;
    procedure TestCheckFreshExitsZero;
    procedure TestCheckStaleExitsOneAndWritesNothing;
    procedure TestOlderBlockIsStaleThenReplaced;
    procedure TestSchemaPrintsWithoutManifest;
    procedure TestSchemaRejectsCheckAndSilent;
    procedure TestPositionalIsRefusedWithoutWriting;
    procedure TestCorruptMarkersExitNonZero;
    procedure TestDuplicateMarkersExitNonZero;
    procedure TestInlineMarkerMentionIsProse;
    procedure TestMarkerlessCRLFAppendPreservesBytes;
    procedure TestMixedCaseReservedTaskNameFailsAtLoad;
    procedure TestMissingManifestExitsNonZero;
    procedure TestEveryCommandNameIsReserved;
    procedure TestRepositoryBlockIsCurrent;
  end;

procedure TAgentsE2E.SetupScratchProject;
begin
  WriteTextFile(FScratch + '/lwpt.toml',
    '[package]'#10 +
    'name = "agents-e2e"'#10 +
    'version = "0.0.0"'#10);
end;

{ Byte-exact fixture writer. Tests.Scratch's WriteTextFile round-trips
  through TStringList, which rewrites line endings to the platform
  default — unusable for fixtures whose exact bytes (LF vs CRLF) are
  the thing under test. }
procedure WriteBytesFile(const APath, AContent: string);
var
  Stream: TFileStream;
begin
  Stream := TFileStream.Create(APath, fmCreate);
  try
    if AContent <> '' then
      Stream.WriteBuffer(AContent[1], Length(AContent));
  finally
    Stream.Free;
  end;
end;

function TAgentsE2E.AgentsPath: string;
begin
  Result := FScratch + '/AGENTS.md';
end;

function TAgentsE2E.ReadAgents: string;
begin
  Result := ReadBinaryFile(AgentsPath);
end;

procedure TAgentsE2E.BeforeAll;
begin
  FOrigDir := GetCurrentDir;
  FScratch := CreateScratchRoot('agents-e2e');
  SetLwptBinaryPath(ExpandFileName('build/lwpt'));

  RecursiveDelete(FScratch);
  ForceDirectories(FScratch);
  SetupScratchProject;
end;

procedure TAgentsE2E.AfterAll;
begin
  SetCurrentDir(FOrigDir);
end;

procedure TAgentsE2E.TestGenerateCreatesTheBlock;
var
  R: TLwptResult;
begin
  R := RunLwpt(['agents'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<string>(ReadAgents).ToBe(
    '# Agent Instructions'#10#10 + BLOCK + #10);
end;

procedure TAgentsE2E.TestSecondRunIsByteIdempotent;
var
  R: TLwptResult;
  Before, After: string;
begin
  RunLwpt(['agents'], FScratch);
  Before := ReadAgents;
  R := RunLwpt(['agents'], FScratch);
  After := ReadAgents;
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Boolean>(Pos('up to date', R.Stdout) > 0).ToBe(True);
  Expect<Boolean>(Before = After).ToBe(True);
end;

procedure TAgentsE2E.TestCheckFreshExitsZero;
var
  R: TLwptResult;
begin
  RunLwpt(['agents'], FScratch);
  R := RunLwpt(['agents', '--check'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
end;

procedure TAgentsE2E.TestCheckStaleExitsOneAndWritesNothing;
var
  R: TLwptResult;
  Sabotaged: string;
begin
  RunLwpt(['agents'], FScratch);
  Sabotaged := StringReplace(ReadAgents, 'describes one',
    'describes one SABOTAGED', []);
  WriteBytesFile(AgentsPath, Sabotaged);

  R := RunLwpt(['agents', '--check'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('stale', R.Stderr) > 0).ToBe(True);
  { --check must not have rewritten the file. }
  Expect<Boolean>(ReadAgents = Sabotaged).ToBe(True);
end;

procedure TAgentsE2E.TestOlderBlockIsStaleThenReplaced;
const
  BEFORE = '# Mine'#10#10'Hand-written preamble.'#10#10;
  AFTER = #10#10'Hand-written epilogue.'#10;
var
  R: TLwptResult;
begin
  WriteBytesFile(AgentsPath, BEFORE + OLD_BLOCK + AFTER);
  R := RunLwpt(['agents', '--check'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('run "lwpt agents"', R.Stderr) > 0).ToBe(True);
  Expect<string>(ReadAgents).ToBe(BEFORE + OLD_BLOCK + AFTER);

  R := RunLwpt(['agents'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<string>(ReadAgents).ToBe(BEFORE + BLOCK + AFTER);
  R := RunLwpt(['agents', '--check'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
end;

procedure TAgentsE2E.TestSchemaPrintsWithoutManifest;
var
  R: TLwptResult;
  Bare: string;
begin
  Bare := FScratch + '/schema-only';
  ForceDirectories(Bare);
  R := RunLwpt(['agents', '--schema'], Bare);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<Integer>(Pos('- `[package]` — table; all manifests;', R.Stdout))
    .ToBe(1);
  Expect<Boolean>(Pos('  - `flags`: array of strings; optional; default: '
    + '`empty`; root manifest only; invalid values are errors.', R.Stdout) > 0)
    .ToBe(True);
  Expect<Boolean>(FileExists(Bare + '/AGENTS.md')).ToBe(False);
end;

procedure TAgentsE2E.TestSchemaRejectsCheckAndSilent;
var
  R: TLwptResult;
begin
  R := RunLwpt(['agents', '--schema', '--check'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(1);
  Expect<string>(R.Stdout).ToBe('');
  Expect<Boolean>(Pos('--schema cannot be combined with --check', R.Stderr)
    > 0).ToBe(True);
  R := RunLwpt(['agents', '--schema', '--silent'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(1);
  Expect<string>(R.Stdout).ToBe('');
  Expect<Boolean>(Pos('--silent cannot be combined with --schema', R.Stderr)
    > 0).ToBe(True);
end;

procedure TAgentsE2E.TestPositionalIsRefusedWithoutWriting;
var
  R: TLwptResult;
begin
  WriteBytesFile(AgentsPath, OLD_BLOCK);
  R := RunLwpt(['agents', 'extra'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(1);
  Expect<Boolean>(Pos('unexpected argument "extra"', R.Stderr) > 0).ToBe(True);
  Expect<string>(ReadAgents).ToBe(OLD_BLOCK);
end;

procedure TAgentsE2E.TestCorruptMarkersExitNonZero;
var
  R: TLwptResult;
  Content, Corrupt: string;
begin
  RunLwpt(['agents'], FScratch);
  Content := ReadAgents;
  Corrupt := StringReplace(Content, MARKER_BEGIN, '', []);
  WriteBytesFile(AgentsPath, Corrupt);

  R := RunLwpt(['agents'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('marker', R.Stderr) > 0).ToBe(True);
  { The corrupt file must be left untouched for the user to repair. }
  Expect<Boolean>(ReadAgents = Corrupt).ToBe(True);

  { Repair for later tests. }
  WriteBytesFile(AgentsPath, Content);
end;

procedure TAgentsE2E.TestDuplicateMarkersExitNonZero;
var
  R: TLwptResult;
  Content, Doubled: string;
begin
  RunLwpt(['agents'], FScratch);
  Content := ReadAgents;
  { A second begin marker on its own line makes the pair ambiguous;
    splicing against a guessed pair could eat prose, so it must be a
    hard error that leaves the file untouched. }
  Doubled := Content + #10 + MARKER_BEGIN + #10;
  WriteBytesFile(AgentsPath, Doubled);

  R := RunLwpt(['agents'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('marker', R.Stderr) > 0).ToBe(True);
  Expect<Boolean>(ReadAgents = Doubled).ToBe(True);

  WriteBytesFile(AgentsPath, Content);
end;

procedure TAgentsE2E.TestInlineMarkerMentionIsProse;
var
  R: TLwptResult;
  Content, WithMention, Mention: string;
begin
  RunLwpt(['agents'], FScratch);
  { Marker text mid-line is prose, not a marker: it must neither trip
    the duplicate-marker guard nor shift the splice boundaries. }
  Mention := 'This doc mentions ' + MARKER_BEGIN + ' inline as prose.';
  WithMention := Mention + #10#10 + ReadAgents;
  WriteBytesFile(AgentsPath, WithMention);

  R := RunLwpt(['agents'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Content := ReadAgents;
  Expect<Boolean>(Pos(Mention, Content) > 0).ToBe(True);
  R := RunLwpt(['agents', '--check'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
end;

procedure TAgentsE2E.TestMarkerlessCRLFAppendPreservesBytes;
var
  R: TLwptResult;
  Original, Content: string;
begin
  DeleteFile(AgentsPath);
  { A hand-written CRLF file without markers: the append must keep the
    existing bytes as an exact prefix — no line-ending rewriting. }
  Original := '# My CRLF notes'#13#10#13#10'Hand-written.'#13#10;
  WriteBytesFile(AgentsPath, Original);

  R := RunLwpt(['agents'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Content := ReadAgents;
  Expect<Boolean>(Copy(Content, 1, Length(Original)) = Original).ToBe(True);
  Expect<Boolean>(Pos(MARKER_BEGIN, Content) > 0).ToBe(True);
  { And re-running stays idempotent. }
  R := RunLwpt(['agents', '--check'], FScratch);
  Expect<Integer>(R.ExitCode).ToBe(0);

  DeleteFile(AgentsPath);
  RunLwpt(['agents'], FScratch);
end;

procedure TAgentsE2E.TestMixedCaseReservedTaskNameFailsAtLoad;
var
  R: TLwptResult;
begin
  { Dispatch is case-insensitive, so a case-variant section like
    [Agents] would list as a task yet be unreachable. The reserved-
    name guard must reject it at manifest load. }
  WriteTextFile(FScratch + '/lwpt.toml',
    '[package]'#10 +
    'name = "agents-e2e"'#10 +
    'version = "0.0.0"'#10 +
    'units = ["scripts"]'#10 +
    ''#10 +
    '[Agents]'#10 +
    'command = "instantfpc"'#10 +
    'args = ["scripts/hello.pas"]'#10);

  R := RunLwpt(['agents'], FScratch);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(Pos('shadows', R.Stderr) > 0).ToBe(True);

  SetupScratchProject;
  RunLwpt(['agents'], FScratch);
end;

procedure TAgentsE2E.TestMissingManifestExitsNonZero;
var
  R: TLwptResult;
  Bare: string;
begin
  Bare := FScratch + '/no-manifest';
  ForceDirectories(Bare);
  R := RunLwpt(['agents'], Bare);
  Expect<Boolean>(R.ExitCode <> 0).ToBe(True);
  Expect<Boolean>(FileExists(Bare + '/AGENTS.md')).ToBe(False);
end;

procedure TAgentsE2E.TestEveryCommandNameIsReserved;
var
  R: TLwptResult;
  Name: string;
  Lines: TStringList;
  First, i, SpacePos: Integer;
begin
  R := RunLwpt(['--help']);
  Expect<Integer>(R.ExitCode).ToBe(0);
  { A command also participates in run dispatch. A missing reservation
    would let the manifest advertise a task shadowed by the CLI. }
  Lines := TStringList.Create;
  try
    Lines.Text := R.Stdout;
    First := Lines.IndexOf('commands:') + 1;
    Expect<Boolean>(First > 0).ToBe(True);
    for i := First to Lines.Count - 1 do
    begin
      Name := Trim(Lines[i]);
      if Name = '' then Break;
      SpacePos := Pos(' ', Name);
      if SpacePos > 0 then
        Name := Copy(Name, 1, SpacePos - 1);
      if not IsReservedManifestTaskName(Name) then
        Fail('Unreserved command name: ' + Name);
    end;
  finally
    Lines.Free;
  end;
end;

procedure TAgentsE2E.TestRepositoryBlockIsCurrent;
var
  R: TLwptResult;
  Before: string;
begin
  Before := ReadBinaryFile(FOrigDir + '/AGENTS.md');
  R := RunLwpt(['agents', '--check'], FOrigDir);
  Expect<Integer>(R.ExitCode).ToBe(0);
  Expect<string>(ReadBinaryFile(FOrigDir + '/AGENTS.md')).ToBe(Before);
end;

procedure TAgentsE2E.SetupTests;
begin
  Test('agents creates AGENTS.md with the constant block',
    TestGenerateCreatesTheBlock);
  Test('a second run is byte-idempotent and reports up to date',
    TestSecondRunIsByteIdempotent);
  Test('--check on a fresh block exits 0',
    TestCheckFreshExitsZero);
  Test('--check on an edited block exits 1 without writing',
    TestCheckStaleExitsOneAndWritesNothing);
  Test('a block from an earlier release is stale, then replaced in place',
    TestOlderBlockIsStaleThenReplaced);
  Test('--schema prints the manifest schema and needs no manifest',
    TestSchemaPrintsWithoutManifest);
  Test('--schema refuses --check and --silent',
    TestSchemaRejectsCheckAndSilent);
  Test('a positional argument is refused and nothing is written',
    TestPositionalIsRefusedWithoutWriting);
  Test('a corrupt marker pair exits non-zero and leaves the file untouched',
    TestCorruptMarkersExitNonZero);
  Test('duplicate markers exit non-zero and leave the file untouched',
    TestDuplicateMarkersExitNonZero);
  Test('an inline marker mention is prose, not a marker',
    TestInlineMarkerMentionIsProse);
  Test('appending to a markerless CRLF file preserves its bytes exactly',
    TestMarkerlessCRLFAppendPreservesBytes);
  Test('a case-variant reserved task name ([Agents]) fails at manifest load',
    TestMixedCaseReservedTaskNameFailsAtLoad);
  Test('missing lwpt.toml exits non-zero (agents is project-scoped)',
    TestMissingManifestExitsNonZero);
  Test('every --help command is a reserved task name',
    TestEveryCommandNameIsReserved);
  Test('the block in this repository is current',
    TestRepositoryBlockIsCurrent);
end;

begin
  TestRunnerProgram.AddSuite(TAgentsE2E.Create('lwpt agents: subprocess'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

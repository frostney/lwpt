{ LWPT.Command.Agents — agents subcommand entrypoint (ADR-0027, ADR-0075).

  Writes (or, with --check, verifies) a marker-fenced region inside the
  project's AGENTS.md that points agents at the installed binary's own
  help, task list and manifest schema. --schema prints that schema.

  Region contract (the compat surface pinned by ADR-0027 and ADR-0075):

    - Fenced by the HTML comments `<!-- lwpt:agents:begin -->` and
      `<!-- lwpt:agents:end -->` on their own lines. Markers are
      matched as whole lines only (marker text mid-line is prose) and
      each may appear at most once. Everything between them is
      machine-written; everything outside is never touched.
    - The text is one constant with LF line endings. It depends on
      neither the project nor the release, so changing it turns every
      committed block stale and needs an ADR.
    - Missing AGENTS.md → a minimal file (heading + region) is
      created. Existing file without markers → the region is appended
      after a blank-line separator, preserving the existing bytes
      exactly. Markers present → the region between them is replaced
      in place. A lone, duplicated, or out-of-order marker is a hard
      error: silently regenerating around corrupt markers could eat
      hand-written prose.
    - --check byte-compares the whole spliced result; any difference
      (edited or older block, missing file, missing markers) exits 1
      and writes nothing. }
unit LWPT.Command.Agents;

{$I Shared.inc}

interface

function CmdAgents(const AManifestPath: string; ACheck: Boolean): Integer;
procedure PrintManifestSchema;

implementation

uses
  Classes,
  StrUtils,
  SysUtils,

  LWPT.Core,
  LWPT.Manifest,
  LWPT.Manifest.Schema;

const
  { AGENTS.md is the cross-harness agent-instructions convention
    (agents.md); the filename is the industry standard, not a
    PROGRAM_NAME derivative. }
  AGENTS_FILE = 'AGENTS.md';

  MARKER_ID     = PROGRAM_NAME + ':agents';
  MARKER_BEGIN  = '<!-- ' + MARKER_ID + ':begin -->';
  MARKER_END    = '<!-- ' + MARKER_ID + ':end -->';

  { The full marker-fenced region, ending without a trailing newline
    (the splice supplies context). }
  REGION = MARKER_BEGIN + #10
    + #10
    + '- `' + PROGRAM_NAME + ' --help` lists the toolkit''s commands and `'
    + PROGRAM_NAME + ' <command> --help` describes one.' + #10
    + '- `' + PROGRAM_NAME + ' run` lists this project''s tasks.' + #10
    + '- `' + PROGRAM_NAME + ' agents --schema` prints the `' + MANIFEST_FILE
    + '` schema.' + #10
    + #10
    + MARKER_END;

{ One bullet per manifest section and one nested bullet per field, from
  the registry that manifest validation reads. }
procedure PrintManifestSchema;
var
  Section: TLWPTManifestSchemaSection;
  Field: TLWPTManifestSchemaField;
  SectionSpec: TLWPTManifestSectionSpec;
  FieldSpec: TLWPTManifestFieldSpec;
  Line: string;
begin
  for Section := Low(TLWPTManifestSchemaSection)
    to High(TLWPTManifestSchemaSection) do
  begin
    SectionSpec := ManifestSchemaSection(Section);
    Line := '- `' + SectionSpec.Path + '` — ' + SectionSpec.Shape
      + '; ' + ManifestScopeText(SectionSpec.Scope) + '; '
      + ManifestInvalidPolicyText(SectionSpec.InvalidPolicy) + '; '
      + ManifestUnknownKeyPolicyText(SectionSpec.UnknownKeyPolicy)
      + '. ' + SectionSpec.Description;
    WriteLn(Line);
    for Field := SectionSpec.FirstField to SectionSpec.LastField do
    begin
      FieldSpec := ManifestSectionField(Section, Field);
      Line := '  - `' + FieldSpec.Name + '`: '
        + ManifestValueKindText(FieldSpec.ValueKind) + '; '
        + ManifestRequirementText(FieldSpec.Requirement);
      if FieldSpec.DefaultValue <> '' then
        Line := Line + '; default: `' + FieldSpec.DefaultValue + '`';
      if (FieldSpec.Scope = mscRootOnly)
        and (SectionSpec.Scope = mscAllManifests) then
        Line := Line + '; ' + ManifestScopeText(FieldSpec.Scope);
      Line := Line + '; '
        + ManifestInvalidPolicyText(FieldSpec.InvalidPolicy) + '. '
        + FieldSpec.Description;
      WriteLn(Line);
    end;
  end;
end;

function ReadAllText(const APath: string): string;
var
  Stream : TFileStream;
begin
  Result := '';
  if not FileExists(APath) then Exit;
  Stream := TFileStream.Create(APath, fmOpenRead or fmShareDenyWrite);
  try
    SetLength(Result, Stream.Size);
    if Stream.Size > 0 then
      Stream.ReadBuffer(Result[1], Stream.Size);
  finally
    Stream.Free;
  end;
end;

{ Locate AMarker as a complete line within AText: preceded by
  start-of-text or a newline, followed by end-of-text or a line break
  (LF or CRLF). Inline mentions of the marker text mid-line are prose,
  not markers, and are ignored. Returns the 1-based position of the
  marker's first character, or 0 when absent. More than one whole-line
  occurrence raises: splicing against an ambiguous pair could eat
  hand-written content. }
function FindMarkerLine(const AText, AMarker: string): Integer;
var
  SearchFrom, P, After : Integer;
  AtLineStart, AtLineEnd : Boolean;
begin
  Result := 0;
  SearchFrom := 1;
  repeat
    P := PosEx(AMarker, AText, SearchFrom);
    if P = 0 then Break;
    AtLineStart := (P = 1) or (AText[P - 1] = #10);
    After := P + Length(AMarker);
    AtLineEnd := (After > Length(AText)) or (AText[After] = #10)
      or ((AText[After] = #13)
          and ((After + 1 > Length(AText)) or (AText[After + 1] = #10)));
    if AtLineStart and AtLineEnd then
    begin
      if Result <> 0 then
        raise ELWPTError.CreateFmt(
          '%s contains the marker "%s" on more than one line; keep '
          + 'exactly one %s block (remove the extra markers), then '
          + 're-run %s agents',
          [AGENTS_FILE, AMarker, MARKER_ID, PROGRAM_NAME]);
      Result := P;
    end;
    SearchFrom := P + 1;
  until False;
end;

{ Does AText end in a blank line (two consecutive line breaks, LF or
  CRLF)? Drives how much separator the append path must add. }
function EndsWithBlankLine(const AText: string): Boolean;
var
  i : Integer;
begin
  i := Length(AText);
  if (i = 0) or (AText[i] <> #10) then Exit(False);
  Dec(i);
  if (i > 0) and (AText[i] = #13) then Dec(i);
  Result := (i > 0) and (AText[i] = #10);
end;

{ What AGENTS.md should contain: AExisting with the marker region
  replaced (or created). Pure so --check and the write path share one
  definition of "fresh". The append path treats AExisting as an exact
  byte prefix — hand-written content outside the region is never
  rewritten, only separated from the new block. }
function SpliceRegion(const AExisting, ARegion: string): string;
var
  BeginPos, EndPos : Integer;
  Separator : string;
begin
  if AExisting = '' then
    Exit('# Agent Instructions' + #10 + #10 + ARegion + #10);

  BeginPos := FindMarkerLine(AExisting, MARKER_BEGIN);
  EndPos   := FindMarkerLine(AExisting, MARKER_END);

  if (BeginPos = 0) and (EndPos = 0) then
  begin
    if EndsWithBlankLine(AExisting) then
      Separator := ''
    else if AExisting[Length(AExisting)] = #10 then
      Separator := #10
    else
      Separator := #10 + #10;
    Exit(AExisting + Separator + ARegion + #10);
  end;

  if (BeginPos = 0) or (EndPos = 0) or (EndPos < BeginPos) then
    raise ELWPTError.CreateFmt(
      '%s has a corrupt %s marker pair (need "%s" on its own line '
      + 'before "%s"); restore both markers or remove the block, '
      + 'then re-run %s agents',
      [AGENTS_FILE, MARKER_ID, MARKER_BEGIN, MARKER_END, PROGRAM_NAME]);

  Result := Copy(AExisting, 1, BeginPos - 1)
    + ARegion
    + Copy(AExisting, EndPos + Length(MARKER_END), MaxInt);
end;

function CmdAgents(const AManifestPath: string; ACheck: Boolean): Integer;
var
  Man      : TManifest;
  Existing : string;
  Desired  : string;
  Bytes    : TBytes;
begin
  { Manifest required: the command writes the project's AGENTS.md. }
  Man := LoadManifest(AManifestPath);

  Existing := ReadAllText(AGENTS_FILE);
  Desired  := SpliceRegion(Existing, REGION);

  if Desired = Existing then
  begin
    WriteLn(AGENTS_FILE, ' agents block is up to date');
    Exit(0);
  end;

  if ACheck then
  begin
    WriteLn(ErrOutput, AGENTS_FILE, ' agents block is stale — run "',
      PROGRAM_NAME, ' agents" to refresh it');
    Exit(1);
  end;

  SetLength(Bytes, Length(Desired));
  if Length(Desired) > 0 then
    Move(Desired[1], Bytes[0], Length(Desired));
  { Expanded destination path: AtomicMoveFile derives its rename-aside
    backup from the destination's directory, and a bare filename would
    make that the filesystem root (same convention as the manifest
    writer in LWPT.Install). Staging honours the manifest's
    [lwpt] tmp-dir override, like every other toolkit-state write. }
  AtomicWriteBytes(ExpandFileName(AGENTS_FILE), ResolveTmpDir(Man), Bytes);
  WriteLn(AGENTS_FILE, ' agents block updated');
  Result := 0;
end;

end.

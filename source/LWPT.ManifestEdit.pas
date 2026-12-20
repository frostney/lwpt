{ LWPT.ManifestEdit — comment-preserving textual edits to the manifest's
  [dependencies] section (ADR-0019).

  `lwpt add` / `lwpt remove` edit exactly one `name = "<source>@<spec>"`
  line (plus the [dependencies] header when the section doesn't exist
  yet) and leave every other byte of the manifest alone. The editor
  validates a candidate line boundary with the same TOML parser that
  validated the complete document. Anything beyond the canonical
  single-line forms (a [dependencies.<name>] dotted table, a multi-line
  value) is out of scope; callers hard-error with a "edit by hand"
  pointer instead of guessing. }
unit LWPT.ManifestEdit;

{$I Shared.inc}
{$J-}
{$modeswitch nestedcomments+}

interface

uses
  Classes,
  SysUtils,

  LWPT.Core,
  LWPT.Manifest;

function  DeriveDependencyName(const ADep: TDependency): string;
function DirectDependencyIndex(const AMan: TManifest; const AName: string): Integer;
procedure RequireNotWorkspacePackage(const AMan: TManifest; const AName: string);
procedure SetManifestLines(const AContent: string; ALines: TStringList);
procedure CheckManifestEdit(var AContext: TManifestContext; const ALines: TStringList);
procedure SetDependencyLine(ALines: TStringList; const AName, ABareSpec: string;
  out AReplaced: Boolean; const ASection: TLWPTDependencySection = dsDependencies;
  const APrevious: TLWPTDependencySection = dsUnspecified);
function SetDependencyPatch(ALines: TStringList; const ADep: TDependency;
  const APath: string): Boolean;
function  SetDependencyVersionConstraint(ALines: TStringList;
  const AName, ANewConstraint: string;
  const ASection: TLWPTDependencySection = dsDependencies): Boolean;
function  RemoveDependencyLine(ALines: TStringList; const AName: string;
  const ASection: TLWPTDependencySection = dsDependencies): Boolean;

implementation

uses
  TOML;

function SectionName(const ASection: TLWPTDependencySection): string;
begin
  case ASection of
    dsDependencies: Result := 'dependencies';
    dsDevDependencies: Result := 'dev-dependencies';
    else raise EManifestError.Create('expected a dependency section');
  end;
end;

{ ValidPackageName lives in LWPT.Manifest — the name grammar is the
  manifest's, shared with init's prompts and install's prune guard. }

{ Default dependency name from a parsed source: the repo half of a
  git-host "owner/repo" slug, or the basename of a local path. URL and
  workspace sources have no usable basename — the caller must require
  --name for those. Returns '' (caller errors) when no segment survives
  or the segment fails the package-name grammar (e.g. "my.lib"). }
function DeriveDependencyName(const ADep: TDependency): string;
var
  L: string;
  i: Integer;
begin
  Result := '';
  { A registry dependency's key is its package name (ADR-0051). }
  if ADep.SrcKind = skRegistry then Exit(ADep.SrcLocator);
  if not (ADep.SrcKind in [skGitHost, skLocal]) then Exit;
  L := ADep.SrcLocator;
  while (L <> '') and (L[Length(L)] in ['/', '\']) do
    SetLength(L, Length(L) - 1);
  for i := Length(L) downto 1 do
    if L[i] in ['/', '\'] then
    begin
      L := Copy(L, i + 1, MaxInt);
      Break;
    end;
  if ValidPackageName(L) then
    Result := L;
end;

{ Keep the authored spelling for module paths even when a CLI argument
  uses a different case. Implicit workspace members have no editable line. }
function DirectDependencyIndex(const AMan: TManifest; const AName: string): Integer;
var k: Integer;
begin
  for k := 0 to High(AMan.Deps) do
    if (AMan.Deps[k].DeclaredIn <> dsUnspecified)
        and SameText(AMan.Deps[k].Name, AName) then Exit(k);
  Result := -1;
end;

{ Shared add/remove guard: workspace packages are managed by
  [workspaces] discovery, never by a [dependencies] entry — both
  editing directions are nonsense for them. }
procedure RequireNotWorkspacePackage(const AMan: TManifest;
  const AName: string);
var k: Integer;
begin
  for k := 0 to High(AMan.Workspaces) do
    if SameText(AMan.Workspaces[k].Name, AName) then
      raise EManifestError.CreateFmt(
        '"%s" is a workspace package (discovered via [workspaces] at %s); '
        + 'workspace packages are managed by [workspaces], not by a '
        + '[dependencies] entry', [AName, AMan.Workspaces[k].Path]);
end;

{ Load the manifest for a textual round-trip, preserving the file's
  line-ending style. TStringList.SaveToFile writes TextLineBreakStyle's
  break for every line — left at the platform default, a one-line edit
  on Windows would rewrite an LF manifest wholesale to CRLF. Detect the
  authored style from the raw bytes and pin it for the write-back. }
procedure SetManifestLines(const AContent: string; ALines: TStringList);
var
  Stream: TStringStream;
begin
  Stream := TStringStream.Create(AContent);
  try
    ALines.LoadFromStream(Stream);
  finally
    Stream.Free;
  end;
  if Pos(#13#10, AContent) > 0 then
    ALines.TextLineBreakStyle := tlbsCRLF
  else
    ALines.TextLineBreakStyle := tlbsLF;
end;

{ The line editor preserves comments and whitespace. Parse its output
  before running hooks so a header or key inside a multiline string can
  never stand in for the dependency the transaction intends to change. }
procedure CheckManifestEdit(var AContext: TManifestContext; const ALines: TStringList);
var
  Edited: TManifest;
  i, j: Integer;
  Expected, Found: TDependency;

  procedure Refuse;
  begin
    raise EManifestError.CreateFmt(
      'cannot safely rewrite dependency declarations. Edit %s manually.',
      [MANIFEST_FILE]);
  end;

begin
  Edited := ParseManifestContent(AContext.Path, ALines.Text, True);
  if Length(Edited.Deps) <> Length(AContext.Manifest.Deps) then Refuse;
  for i := 0 to High(AContext.Manifest.Deps) do
  begin
    Expected := AContext.Manifest.Deps[i];
    j := 0;
    while (j < Length(Edited.Deps)) and (Edited.Deps[j].Name <> Expected.Name) do
      Inc(j);
    if j = Length(Edited.Deps) then Refuse;
    Found := Edited.Deps[j];
    if (Found.DeclaredIn <> Expected.DeclaredIn)
       or (Found.SrcOriginal <> Expected.SrcOriginal)
       or (Found.PatchFile <> Expected.PatchFile)
       or (Found.SrcLocator <> Expected.SrcLocator)
       or (Found.VersionKind <> Expected.VersionKind)
       or (Found.VersionSpec <> Expected.VersionSpec) then Refuse;
  end;
  { Use the declaration order a subsequent frozen install will see. }
  AContext.Manifest.Deps := Edited.Deps;
end;

{ A dependency section header in any TOML-equivalent spelling the parser
  accepts: whitespace inside the brackets ("[ dependencies ]") and a
  quoted key ('["dependencies"]'), plus trailing whitespace + comment.
  Missing an equivalent form would make SetDependencyLine append a
  SECOND [dependencies] table — a duplicate definition the next parse
  hard-errors on. A commented-out header (init's "# [dependencies]"
  scaffold hint) is not a header — Trim leaves the '#' in front. A
  dotted header ([dependencies.x]) is not this section. }
function IsDependenciesHeader(const ALine: string;
  const ASection: TLWPTDependencySection): Boolean;
var
  T, Inner, Rest: string;
  CloseIdx: Integer;
begin
  Result := False;
  T := Trim(ALine);
  if (T = '') or (T[1] <> '[') then Exit;
  CloseIdx := Pos(']', T);
  if CloseIdx = 0 then Exit;
  Inner := Trim(Copy(T, 2, CloseIdx - 2));
  if (Length(Inner) >= 2)
     and (((Inner[1] = '"') and (Inner[Length(Inner)] = '"'))
          or ((Inner[1] = '''') and (Inner[Length(Inner)] = ''''))) then
    Inner := Copy(Inner, 2, Length(Inner) - 2);
  if Inner <> SectionName(ASection) then Exit;
  Rest := Trim(Copy(T, CloseIdx + 1, MaxInt));
  Result := (Rest = '') or (Rest[1] = '#');
end;

function IsSectionHeader(const ALine: string): Boolean;
var T: string;
begin
  T := Trim(ALine);
  Result := (T <> '') and (T[1] = '[');
end;

{ Locate the selected dependency section. AStart is the header's line index;
  AEnd is exclusive (the next section header, or Count). False when the
  manifest has no such section. }
{ The prefix up to an actual header or declaration is a complete TOML
  document. An apparent declaration in an example leaves the prefix
  inside a string or array. Do this only for the lines we would edit. }
procedure RequireEditBoundary(const ALines: TStringList; const AIndex: Integer);
var
  Prefix: TStringList;
  Parser: TTOMLParser;
  i: Integer;
begin
  Prefix := TStringList.Create;
  Parser := TTOMLParser.Create;
  try
    for i := 0 to AIndex - 1 do Prefix.Add(ALines[i]);
    try
      Parser.ParseDocument(Prefix.Text).Free;
    except
      on ETOMLParseError do
        raise EManifestError.CreateFmt(
          'ambiguous dependency declaration. Edit %s manually.', [MANIFEST_FILE]);
    end;
  finally
    Parser.Free;
    Prefix.Free;
  end;
end;

function FindDependenciesSection(const ALines: TStringList;
  const ASection: TLWPTDependencySection; out AStart, AEnd: Integer): Boolean;
var i: Integer;
begin
  AStart := -1;
  AEnd := ALines.Count;
  for i := 0 to ALines.Count - 1 do
    if (AStart < 0) and IsDependenciesHeader(ALines[i], ASection) then
    begin
      RequireEditBoundary(ALines, i);
      AStart := i;
    end
    else if (AStart >= 0) and IsSectionHeader(ALines[i]) then
    begin
      RequireEditBoundary(ALines, i);
      AEnd := i;
      Break;
    end;
  Result := AStart >= 0;
end;

{ Does this line declare key AName? Handles bare and quoted keys
  (names are validated to the bare-key grammar, but a user may have
  quoted theirs). SameText matching mirrors the lockfile's
  case-insensitive name comparisons. }
function LineDeclaresKey(const ALine, AName: string): Boolean;
var
  T, Key: string;
  Eq: Integer;
begin
  Result := False;
  T := Trim(ALine);
  if (T = '') or (T[1] = '#') or (T[1] = '[') then Exit;
  Eq := Pos('=', T);
  if Eq = 0 then Exit;
  Key := Trim(Copy(T, 1, Eq - 1));
  if (Length(Key) >= 2)
     and (((Key[1] = '"') and (Key[Length(Key)] = '"'))
          or ((Key[1] = '''') and (Key[Length(Key)] = ''''))) then
    Key := Copy(Key, 2, Length(Key) - 2);
  Result := SameText(Key, AName);
end;

{ Everything on the matched line after its value — whitespace plus a
  trailing `# comment` — survives a replacement. Scans past the quoted
  value (basic "..." with backslash escapes, or literal '...') starting
  at the '=' separator; a value that isn't a quoted string yields ''
  (the inline-table case is rejected before this runs). }
function ValueTail(const ALine: string; AEq: Integer): string;
var
  i: Integer;
  Quote: Char;
begin
  Result := '';
  i := AEq + 1;
  while (i <= Length(ALine)) and (ALine[i] in [' ', #9]) do Inc(i);
  if (i > Length(ALine)) or not (ALine[i] in ['"', '''']) then Exit;
  Quote := ALine[i];
  Inc(i);
  while i <= Length(ALine) do
  begin
    if (Quote = '"') and (ALine[i] = '\') then
      Inc(i, 2)             { skip the escaped character }
    else if ALine[i] = Quote then
    begin
      Result := Copy(ALine, i + 1, MaxInt);
      if Trim(Result) = '' then Result := '';
      Exit;
    end
    else
      Inc(i);
  end;
end;

function DependencyLine(const ALines: TStringList; const AName: string;
  const ASection: TLWPTDependencySection; out AFirst, ALast: Integer): Integer;
var
  i: Integer;
begin
  Result := -1;
  AFirst := -1;
  ALast := ALines.Count;
  if (ASection = dsUnspecified)
     or not FindDependenciesSection(ALines, ASection, AFirst, ALast) then Exit;
  for i := AFirst + 1 to ALast - 1 do
    if LineDeclaresKey(ALines[i], AName) then
    begin
      RequireEditBoundary(ALines, i);
      Exit(i);
    end;
end;

procedure RemoveForMove(ALines: TStringList; const AName: string;
  const APrevious: TLWPTDependencySection);
var
  First, Last, i, Eq: Integer;
  Value: string;
begin
  { A comment may explain a tool version or a workaround. Leave the
    declaration in place if we cannot move it without losing that context. }
  i := DependencyLine(ALines, AName, APrevious, First, Last);
  if i >= 0 then
  begin
    Eq := Pos('=', ALines[i]);
    Value := Trim(Copy(ALines[i], Eq + 1, MaxInt));
    if (Length(Value) >= 2) and (Value[1] in ['"', #39])
       and (Value[Length(Value)] = Value[1]) and (Value[2] <> Value[1])
       and (ValueTail(ALines[i], Eq) = '')
       and (Copy(Trim(ALines[i - 1]), 1, 1) <> '#') then
    begin
      ALines.Delete(i);
      Exit;
    end;
  end;
  raise EManifestError.CreateFmt(
    'cannot move dependency "%s" from [%s] without losing fields or comments. Edit %s manually.',
    [AName, SectionName(APrevious), MANIFEST_FILE]);
end;

procedure SetDependencyLine(ALines: TStringList;
  const AName, ABareSpec: string; out AReplaced: Boolean;
  const ASection, APrevious: TLWPTDependencySection);
var
  SecStart, SecEnd, i, InsertAt, Eq: Integer;
  NewLine, ValuePart: string;
begin
  AReplaced := (APrevious <> dsUnspecified) and (APrevious <> ASection);
  if AReplaced then RemoveForMove(ALines, AName, APrevious);
  NewLine := AName + ' = "' + TomlEscape(ABareSpec) + '"';

  i := DependencyLine(ALines, AName, ASection, SecStart, SecEnd);
  if SecStart < 0 then
  begin
    if (ALines.Count > 0) and (Trim(ALines[ALines.Count - 1]) <> '') then
      ALines.Add('');
    ALines.Add('[' + SectionName(ASection) + ']');
    ALines.Add(NewLine);
    Exit;
  end;

  if i >= 0 then
  begin
    { Replacing an inline table with a bare string would silently
      drop its include/exclude globs — refuse, point at the file. }
    Eq := Pos('=', ALines[i]);
    ValuePart := Trim(Copy(ALines[i], Eq + 1, MaxInt));
    if (ValuePart <> '') and (ValuePart[1] = '{') then
      raise EManifestError.CreateFmt(
        'dependency "%s" is declared as an inline table (it may carry '
        + 'include/exclude globs); edit %s manually to change it',
        [AName, MANIFEST_FILE]);
    ALines[i] := NewLine + ValueTail(ALines[i], Eq);
    AReplaced := True;
    Exit;
  end;
  { Append at the end of the section, before any blank-line padding
    that separates it from the next section. }
  InsertAt := SecEnd;
  while (InsertAt - 1 > SecStart)
        and (Trim(ALines[InsertAt - 1]) = '') do
    Dec(InsertAt);
  ALines.Insert(InsertAt, NewLine);
end;

function RemoveDependencyLine(ALines: TStringList;
  const AName: string; const ASection: TLWPTDependencySection): Boolean;
var
  SecStart, SecEnd, i: Integer;
begin
  i := DependencyLine(ALines, AName, ASection, SecStart, SecEnd);
  Result := i >= 0;
  if Result then ALines.Delete(i);
end;

{ Rewrite only the version half of a [dependencies] entry so include /
  exclude globs on an inline table survive `lwpt update`. Bare
  `name = "source@spec"` lines get a new @spec; single-line inline
  tables get their version = "..." value replaced (or inserted).
  Returns False when the name has no editable line. }
function UnquoteTomlKey(const AKey: string): string;
begin
  Result := AKey;
  if (Length(Result) >= 2)
     and (((Result[1] = '"') and (Result[Length(Result)] = '"'))
          or ((Result[1] = #39) and (Result[Length(Result)] = #39))) then
    Result := Copy(Result, 2, Length(Result) - 2);
end;

function ReplaceQuotedValueAt(const ALine: string; AQuoteStart: Integer;
  const ANewValue: string): string;
var
  i: Integer;
  Quote: Char;
begin
  Quote := ALine[AQuoteStart];
  i := AQuoteStart + 1;
  while i <= Length(ALine) do
  begin
    if (Quote = '"') and (ALine[i] = '\') then
      Inc(i, 2)
    else if ALine[i] = Quote then
    begin
      Result := Copy(ALine, 1, AQuoteStart) + TomlEscape(ANewValue)
        + Copy(ALine, i, MaxInt);
      Exit;
    end
    else
      Inc(i);
  end;
  Result := ALine;
end;

function ReplaceBareSpecVersion(const ALine, ANewConstraint: string;
  out ANewLine: string): Boolean;
var
  Eq, i, LastAt, QuoteStart: Integer;
  Quote: Char;
  Value: string;
begin
  Result := False;
  ANewLine := ALine;
  Eq := Pos('=', ALine);
  if Eq = 0 then Exit;
  i := Eq + 1;
  while (i <= Length(ALine)) and (ALine[i] in [' ', #9]) do Inc(i);
  if (i > Length(ALine)) or not (ALine[i] in ['"', #39]) then Exit;
  QuoteStart := i;
  Quote := ALine[i];
  if (i + 2 <= Length(ALine))
     and (ALine[i + 1] = Quote)
     and (ALine[i + 2] = Quote) then
    Exit;
  Inc(i);
  LastAt := 0;
  while i <= Length(ALine) do
  begin
    if (Quote = '"') and (ALine[i] = '\') then
      Inc(i, 2)
    else if ALine[i] = Quote then
      Break
    else
    begin
      if ALine[i] = '@' then LastAt := i;
      Inc(i);
    end;
  end;
  if i > Length(ALine) then Exit;
  if LastAt > QuoteStart then
    ANewLine := Copy(ALine, 1, LastAt) + TomlEscape(ANewConstraint)
      + Copy(ALine, i, MaxInt)
  else
  begin
    Value := Copy(ALine, QuoteStart + 1, i - QuoteStart - 1);
    ANewLine := ReplaceQuotedValueAt(ALine, QuoteStart,
      Value + '@' + ANewConstraint);
  end;
  Result := True;
end;

procedure SkipInlineTableValue(const ALine: string; var i: Integer;
  ALimit: Integer);
var
  Depth: Integer;
  Quote: Char;
begin
  if i >= ALimit then Exit;
  if ALine[i] in ['"', #39] then
  begin
    Quote := ALine[i];
    Inc(i);
    while i < ALimit do
    begin
      if (Quote = '"') and (ALine[i] = '\') then
        Inc(i, 2)
      else if ALine[i] = Quote then
      begin
        Inc(i);
        Exit;
      end
      else
        Inc(i);
    end;
    Exit;
  end;
  if ALine[i] = '[' then
  begin
    Depth := 1;
    Inc(i);
    while (i < ALimit) and (Depth > 0) do
    begin
      if ALine[i] in ['"', #39] then
      begin
        Quote := ALine[i];
        Inc(i);
        while i < ALimit do
        begin
          if (Quote = '"') and (ALine[i] = '\') then
            Inc(i, 2)
          else if ALine[i] = Quote then
          begin
            Inc(i);
            Break;
          end
          else
            Inc(i);
        end;
      end
      else
      begin
        if ALine[i] = '[' then Inc(Depth)
        else if ALine[i] = ']' then Dec(Depth);
        Inc(i);
      end;
    end;
    Exit;
  end;
  while (i < ALimit) and (ALine[i] <> ',') do Inc(i);
end;

function FindInlineTableClose(const ALine: string; AOpen: Integer): Integer;
var
  i: Integer;
  Quote: Char;
begin
  Result := 0;
  i := AOpen + 1;
  while i <= Length(ALine) do
  begin
    if ALine[i] = '#' then
      Exit;
    if ALine[i] in ['"', #39] then
    begin
      Quote := ALine[i];
      Inc(i);
      while i <= Length(ALine) do
      begin
        if (Quote = '"') and (ALine[i] = '\') then
          Inc(i, 2)
        else if ALine[i] = Quote then
        begin
          Inc(i);
          Break;
        end
        else
          Inc(i);
      end;
    end
    else if ALine[i] = '}' then
    begin
      Result := i;
      Exit;
    end
    else
      Inc(i);
  end;
end;

function ReplaceInlineTableValue(const ALine, AField, ANewValue: string;
  out ANewLine: string): Boolean;
var
  Brace, CloseBrace, i, KeyStart, KeyEnd: Integer;
  Key: string;
begin
  Result := False;
  ANewLine := ALine;
  Brace := Pos('{', ALine);
  if Brace = 0 then Exit;
  CloseBrace := FindInlineTableClose(ALine, Brace);
  if CloseBrace = 0 then Exit;

  i := Brace + 1;
  while i < CloseBrace do
  begin
    while (i < CloseBrace) and (ALine[i] in [' ', #9, ',']) do Inc(i);
    if i >= CloseBrace then Break;
    KeyStart := i;
    while (i < CloseBrace) and not (ALine[i] in ['=', ' ', #9]) do Inc(i);
    KeyEnd := i;
    Key := UnquoteTomlKey(Trim(Copy(ALine, KeyStart, KeyEnd - KeyStart)));
    while (i < CloseBrace) and (ALine[i] in [' ', #9]) do Inc(i);
    if (i >= CloseBrace) or (ALine[i] <> '=') then
    begin
      while (i < CloseBrace) and (ALine[i] <> ',') do Inc(i);
      Continue;
    end;
    Inc(i);
    while (i < CloseBrace) and (ALine[i] in [' ', #9]) do Inc(i);
    if (Key = AField) and (i < CloseBrace)
       and (ALine[i] in ['"', #39]) then
    begin
      ANewLine := ReplaceQuotedValueAt(ALine, i, ANewValue);
      Exit(True);
    end;
    SkipInlineTableValue(ALine, i, CloseBrace);
  end;

  ANewLine := TrimRight(Copy(ALine, 1, CloseBrace - 1));
  if (ANewLine <> '') and not (ANewLine[Length(ANewLine)] in ['{', ',']) then
    ANewLine := ANewLine + ',';
  ANewLine := ANewLine + ' ' + AField + ' = "' + TomlEscape(ANewValue) + '" '
    + Copy(ALine, CloseBrace, MaxInt);
  Result := True;
end;

function SetDependencyPatch(ALines: TStringList; const ADep: TDependency;
  const APath: string): Boolean;
var
  First, Last, Idx, Eq: Integer;
  Value, Line: string;
begin
  Result := False;
  Idx := DependencyLine(ALines, ADep.Name, ADep.DeclaredIn, First, Last);
  if Idx < 0 then Exit;
  Eq := Pos('=', ALines[Idx]);
  if Eq = 0 then Exit;
  Value := Trim(Copy(ALines[Idx], Eq + 1, MaxInt));
  if (Value <> '') and (Value[1] = '{') then
  begin
    if not ReplaceInlineTableValue(ALines[Idx], 'patch', APath, Line) then Exit;
  end
  else
  begin
    Line := Copy(ALines[Idx], 1, Eq) + ' { source = "' + TomlEscape(ADep.SrcOriginal) + '"';
    if ADep.VersionSpec <> '' then
      Line := Line + ', version = "' + TomlEscape(ADep.VersionSpec) + '"';
    Line := Line + ', patch = "' + TomlEscape(APath) + '" }' + ValueTail(ALines[Idx], Eq);
  end;
  ALines[Idx] := Line;
  Result := True;
end;

function SetDependencyVersionConstraint(ALines: TStringList;
  const AName, ANewConstraint: string; const ASection: TLWPTDependencySection): Boolean;
var
  SecStart, SecEnd, i, Eq: Integer;
  ValuePart, NewLine: string;
begin
  Result := False;
  i := DependencyLine(ALines, AName, ASection, SecStart, SecEnd);
  if i < 0 then Exit;
  Eq := Pos('=', ALines[i]);
  if Eq = 0 then Exit;
  ValuePart := Trim(Copy(ALines[i], Eq + 1, MaxInt));
  if (ValuePart <> '') and (ValuePart[1] = '{') then
  begin
    if not ReplaceInlineTableValue(ALines[i], 'version', ANewConstraint, NewLine) then
      Exit;
  end
  else if not ReplaceBareSpecVersion(ALines[i], ANewConstraint, NewLine) then
    Exit;
  ALines[i] := NewLine;
  Result := True;
end;

end.

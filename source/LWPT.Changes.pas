{ LWPT.Changes — path events for local queries. No inference from timestamps. }
unit LWPT.Changes;

{$I Shared.inc}
{$J-}

interface

type
  TLWPTChangeKind = (ckModified, ckAdded, ckDeleted, ckRenamed);
  TLWPTChange = record
    Kind: TLWPTChangeKind;
    Path, Previous: string;
  end;
  TLWPTChanges = record
    Items: array of TLWPTChange;
    Fallback: string;
    FromGit: Boolean;
  end;

procedure AddChange(var AChanges: TLWPTChanges; const AKind: TLWPTChangeKind;
  const APath: string; const APrevious: string = '');
procedure ParseChangeLine(var AChanges: TLWPTChanges; const ALine: string);
function RevisionChanges(const ABase, AHead: string): TLWPTChanges;
function ChangeName(const AKind: TLWPTChangeKind): string;

implementation

uses
  SysUtils,

  LWPT.Core,
  LWPT.DependencyGraph,
  LWPT.LocalGit;

function ChangeName(const AKind: TLWPTChangeKind): string;
const
  Names: array[TLWPTChangeKind] of string = ('modified', 'added', 'deleted', 'renamed');
begin
  Result := Names[AKind];
end;

procedure AddChange(var AChanges: TLWPTChanges; const AKind: TLWPTChangeKind;
  const APath, APrevious: string);
var
  N: Integer;
begin
  if (APath = '') or ((AKind = ckRenamed) and (APrevious = '')) then
    raise ELWPTError.Create('expected a nonempty path for ' + ChangeName(AKind));
  N := Length(AChanges.Items);
  SetLength(AChanges.Items, N + 1);
  AChanges.Items[N].Kind := AKind;
  AChanges.Items[N].Path := DependencyPath(APath);
  if APrevious <> '' then AChanges.Items[N].Previous := DependencyPath(APrevious);
end;

procedure ParseChangeLine(var AChanges: TLWPTChanges; const ALine: string);
var
  Value: string;
  Separator: Integer;
begin
  if ALine = '' then Exit;
  if Pos(#9, ALine) = 0 then
  begin
    AddChange(AChanges, ckModified, ALine);
    Exit;
  end;
  if (Length(ALine) < 2) or (ALine[2] <> #9) then
    raise ELWPTError.Create('expected M, A, D or R followed by a tab and path');
  Value := Copy(ALine, 3, MaxInt);
  Separator := Pos(#9, Value);
  if (Separator > 0) and (ALine[1] <> 'R') then
    raise ELWPTError.Create('unexpected field in change record');
  case ALine[1] of
    'M': AddChange(AChanges, ckModified, Value);
    'A': AddChange(AChanges, ckAdded, Value);
    'D': AddChange(AChanges, ckDeleted, Value);
    'R':
      begin
        if (Separator = 0) or (Pos(#9, Copy(Value, Separator + 1, MaxInt)) > 0) then
          raise ELWPTError.Create('expected R, the old path and the new path separated by tabs');
        AddChange(AChanges, ckRenamed, Copy(Value, Separator + 1, MaxInt),
          Copy(Value, 1, Separator - 1));
      end;
    else raise ELWPTError.Create('unknown change kind, expected M, A, D or R');
  end;
end;

function Revision(const ARef: string; out ASHA: string): Boolean;
var
  C: Char;
begin
  Result := False;
  if (ARef = '') or (ARef[1] = '-') then Exit;
  if not LocalGit(['rev-parse', '--verify', '--end-of-options', ARef + '^{commit}'],
    ASHA) then Exit;
  ASHA := Trim(ASHA);
  if not (Length(ASHA) in [40, 64]) then Exit;
  for C in ASHA do
    if not (C in ['0'..'9', 'a'..'f']) then Exit;
  Result := True;
end;

function ParseDiff(const AData: string; var AChanges: TLWPTChanges;
  const AUntracked: Boolean): Boolean;
var
  Offset: Integer;
  Code, Name, Renamed: string;

  function Take(out AValue: string): Boolean;
  var
    First: Integer;
  begin
    First := Offset;
    while (Offset <= Length(AData)) and (AData[Offset] <> #0) do Inc(Offset);
    Result := (Offset > First) and (Offset <= Length(AData));
    if not Result then Exit;
    AValue := Copy(AData, First, Offset - First);
    Result := IsWellFormedTreePath(AValue);
    Inc(Offset);
  end;

begin
  Result := False;
  Offset := 1;
  while Offset <= Length(AData) do
  begin
    if AUntracked then Code := 'A'
    else
    begin
      if not Take(Code) or (Copy(Code, 1, 1) <> ':')
        or (Length(Code) < 16) or (Code[8] <> ' ') or (Code[15] <> ' ') then Exit;
      { A gitlink reports one directory, omitting its changed sources. }
      if (Copy(Code, 2, 6) = '160000') or (Copy(Code, 9, 6) = '160000') then
      begin
        AChanges.Fallback := 'submodule contents outside the Git diff';
        Exit;
      end;
      Code := Copy(Code, LastDelimiter(' ', Code) + 1, MaxInt);
      if Code = '' then Exit;
    end;
    if not Take(Name) then Exit;
    if AUntracked and (Name[Length(Name)] = '/') then
    begin
      AChanges.Fallback := 'untracked directory outside the Git diff';
      Exit;
    end;
    case Code[1] of
      'M': AddChange(AChanges, ckModified, Name);
      'A': AddChange(AChanges, ckAdded, Name);
      'D': AddChange(AChanges, ckDeleted, Name);
      'R':
        begin
          if not Take(Renamed) then Exit;
          AddChange(AChanges, ckRenamed, Renamed, Name);
        end;
      else Exit;
    end;
  end;
  Result := True;
end;

function RevisionChanges(const ABase, AHead: string): TLWPTChanges;
var
  Base, Head, Current, Data, Untracked: string;
begin
  Result := Default(TLWPTChanges);
  Result.FromGit := True;
  Result.Fallback := 'base revision is unavailable';
  if not Revision(ABase, Base) then Exit;
  if AHead <> '' then
  begin
    Result.Fallback := 'head revision is unavailable';
    if not Revision(AHead, Head) or not Revision('HEAD', Current) then Exit;
    Result.Fallback := 'head must match a clean checkout';
    if (Head <> Current) or not LocalGit(['-c', 'core.fsmonitor=false',
      'status', '--porcelain=v1', '-z', '--untracked-files=all',
      '--ignore-submodules=none', '--', '.'], Data)
      or (Data <> '') then Exit;
  end;
  { The graph always describes the working tree. Never infer today's
    readers for a different revision. Both forms include staged changes. }
  Result.Fallback := 'cannot enumerate the complete local diff';
  if not LocalGit(['-c', 'core.fsmonitor=false', 'diff', '--no-ext-diff',
    '--no-textconv', '--relative', '--raw', '--ignore-submodules=none',
    '--find-renames', '-z',
    Base, '--', '.'], Data) then Exit;
  if not LocalGit(['-c', 'core.fsmonitor=false', 'ls-files', '--others',
    '--exclude-standard', '-z', '--', '.'], Untracked) then Exit;
  if not ParseDiff(Data, Result, False)
    or not ParseDiff(Untracked, Result, True) then Exit;
  Result.Fallback := '';
end;

end.

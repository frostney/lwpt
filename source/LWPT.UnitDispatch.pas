{ LWPT.UnitDispatch — portable FPC forwarding units for a checkout
  that has only a compiler. A generated configuration selects one
  complete directory. Published generations never change in place. }
unit LWPT.UnitDispatch;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,

  LWPT.Core,
  LWPT.UnitVariants;

const
  UnitViewRoot = LWPT_DIR + '/variants/';

function UnitIncludeLine(const ADirectory, AFile: string): string;
procedure ConfigureUnitDispatch(const AProjectRoot, ATmpRoot: string;
  const ADirectories: LWPT.Core.TStringArray; const ALines: TStrings;
  const ACheckOnly: Boolean);

implementation

uses
  SysUtils,

  LWPT.BuildSession;

function UnitIncludeLine(const ADirectory, AFile: string): string;
var
  Relative: string;
begin
  Relative := ExtractRelativePath(IncludeTrailingPathDelimiter(
    ExpandFileName(ADirectory)), ExpandFileName(AFile));
  Relative := CanonicalTreeHashPath(Relative, DirectorySeparator);
  if (Pos('''', Relative) > 0) or (Pos('}', Relative) > 0)
     or (Pos(#10, Relative) > 0) or (Pos(#13, Relative) > 0) then
    raise EManifestError.CreateFmt('cannot represent "%s" in an include directive',
      [EscapeTreePath(Relative)]);
  Result := '{$I ''' + Relative + '''}';
end;

function DispatchSource(const ADirectory: string;
  const AFamily: TLWPTUnitFamily): string;
  function IncludeFile(const AQualifier: TLWPTUnitQualifier): string;
  begin
    Result := UnitIncludeLine(ADirectory, AFamily.Directory + '/' +
      AFamily.Files[AQualifier]) + #10;
  end;

  function Conditional(const ASymbol: string;
    const AQualifier: TLWPTUnitQualifier; const AFallback: string): string;
  begin
    if AFamily.Files[AQualifier] = '' then Exit(AFallback);
    Result := '{$IFDEF ' + ASymbol + '}' + #10 + IncludeFile(AQualifier) +
      '{$ELSE}' + #10 + AFallback + '{$ENDIF}' + #10;
  end;

begin
  Result := IncludeFile(uqGeneric);
  Result := Conditional('UNIX', uqUnix, Result);
  Result := Conditional('DARWIN', uqDarwin, Result);
  Result := Conditional('WINDOWS', uqWindows, Result);
end;

procedure VerifyGeneration(const ADirectory: string;
  const ANames, ASources: LWPT.Core.TStringArray);
var
  Actual, Path: string;
  I: Integer;
begin
  if not LongPathDirectoryExists(ADirectory) and not IsDirSymlinkOrJunction(ADirectory) then
    raise EManifestError.CreateFmt(
      'missing generated unit directory "%s". Run %s install --offline', [ADirectory, PROGRAM_NAME]);
  if IsDirSymlinkOrJunction(ADirectory) or (FindTreeLink(ADirectory) <> '')
     or (Length(ListDirectoryEntries(ADirectory, '*', faAnyFile)) <> Length(ANames)) then
    raise EManifestError.CreateFmt(
      'changed generated unit directory "%s". Restore it from version control', [ADirectory]);
  for I := 0 to High(ANames) do
  begin
    Path := ADirectory + '/' + ANames[I];
    if (CaptureInputFile(GetCurrentDir, Path, Actual) = 'missing')
       or (StringReplace(Actual, #13#10, #10, [rfReplaceAll]) <> ASources[I]) then
      raise EManifestError.CreateFmt(
        'changed generated unit "%s". Restore it from version control', [Path]);
  end;
end;

procedure ConfigureUnitDispatch(const AProjectRoot, ATmpRoot: string;
  const ADirectories: LWPT.Core.TStringArray; const ALines: TStrings;
  const ACheckOnly: Boolean);
var
  Families: TLWPTUnitFamilies;
  Root, Digest, Directory, Staged, Local, Identity: string;
  Names, Sources: LWPT.Core.TStringArray;
  I: Integer;
begin
  Families := DiscoverUnitFamilies(ADirectories);
  if Length(Families) = 0 then Exit;
  Root := IncludeTrailingPathDelimiter(AProjectRoot) + UnitViewRoot;
  if IsDirSymlinkOrJunction(ExcludeTrailingPathDelimiter(Root)) then
    raise EManifestError.CreateFmt('generated unit directory "%s" is a link', [Root]);
  Identity := 'unit-dispatch-v1' + #0;
  SetLength(Names, Length(Families));
  SetLength(Sources, Length(Families));
  for I := 0 to High(Families) do
  begin
    Names[I] := LowerCase(Families[I].Files[uqGeneric]);
    { Only the depth of the generation directory enters relative paths. }
    Sources[I] := DispatchSource(Root + 'generation', Families[I]);
    Identity := Identity + Names[I] + #0 + Sources[I] + #0;
  end;
  Digest := Copy(SHA256Hex(BytesOf(Identity)), 1, 24);
  Directory := Root + Digest;
  if ACheckOnly or LongPathDirectoryExists(Directory)
     or IsDirSymlinkOrJunction(Directory) then
    VerifyGeneration(Directory, Names, Sources)
  else
  begin
    Staged := MakeTmpPath(ATmpRoot, 'variants');
    LongPathForceDirectories(Staged);
    try
      for I := 0 to High(Names) do
        AtomicWriteBytes(Staged + '/' + Names[I], ATmpRoot, BytesOf(Sources[I]));
      LongPathForceDirectories(Root);
      { A configured scratch tree may be on another volume. Complete
        the cross-device copy at an unpublished destination first. }
      Local := MakeSiblingTmpPath(Directory, 'stage');
      try
        if not AtomicMoveDir(Staged, Local) or not LongPathRenameFile(Local, Directory) then
          raise EManifestError.CreateFmt(
            'could not publish generated unit directory "%s"', [Directory]);
      finally
        if LongPathDirectoryExists(Local) then WipeDir(Local);
      end;
    finally
      if LongPathDirectoryExists(Staged) then WipeDir(Staged);
    end;
  end;
  { FPC prepends paths read from a response file, last path first. }
  ALines.Add('-Fu' + UnitViewRoot + Digest);
end;

end.

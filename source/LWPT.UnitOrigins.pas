{ Resolve formatter groups once per invocation. An installed compiler and
  dependencies are optional. Merely formatting a file never runs a command
  from a project manifest. See ADR-0066. }
unit LWPT.UnitOrigins;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,
  SysUtils,

  LWPT.Manifest;

type
  TLWPTUnitOrigin = (uoPlatform, uoLibrary, uoPackage, uoProject);

  TLWPTUnitOrigins = class
  private
    FRoot: string;
    FProjectDirs, FProject, FPackages, FCompiler, FPlatform: TStringList;
    FProbed: Boolean;
    procedure DiscoverCompiler;
    procedure ReadRuntime(const ADirectory: string);
  public
    constructor Create(const AManifest: TManifest; const ARoot: string);
    destructor Destroy; override;
    function Origin(const AEntry: string): TLWPTUnitOrigin;
  end;

function UsesIdentifier(const AEntry: string): string;

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  Process,
  StrUtils,

  LWPT.BuildSession,
  LWPT.Core,
  LWPT.DependencyGraph,
  LWPT.ProcessRunner,
  LWPT.UnitVariants;

const
  MaxProbeMilliseconds = 3000;
  MaxProbeBytes = 1024 * 1024;
  MaxProbeDirectories = 512;
  MaxRuntimeBytes = 64 * 1024 * 1024;
  MaxUnitBytes = 16 * 1024 * 1024;
  MaxImports = 1024;
  HeaderBytes = 40;
  EntryHeaderBytes = SizeOf(LongWord) + 2;
  ChecksumBytes = 3 * SizeOf(LongWord);

{ Identifier escapes and spaces between dotted components are spelling,
  distinct from the name used for lookup and ordering. Keep the original
  entry untouched, including any quoted path. }
function UsesIdentifier(const AEntry: string): string;
var
  I, N, Last: Integer;
begin
  Last := Pos('''', AEntry);
  if Last = 0 then Last := Length(AEntry)
  else
  begin
    Dec(Last);
    while (Last > 0) and (AEntry[Last] in [' ', #9, #12]) do Dec(Last);
    Dec(Last, Length('in'));
  end;
  SetLength(Result, Length(AEntry));
  N := 0;
  for I := 1 to Last do
    if not (AEntry[I] in ['&', ' ', #9, #12]) then
    begin
      Inc(N);
      Result[N] := AEntry[I];
    end;
  SetLength(Result, N);
end;

function NewSet: TStringList;
begin
  Result := TStringList.Create;
  Result.CaseSensitive := False;
  Result.UseLocale := False;
  Result.Sorted := True;
  Result.Duplicates := dupIgnore;
end;

procedure IndexUnits(const ADir: string; const ANames: TStringList;
  const ACompiled: Boolean);
var
  Entry: TLWPTDirectoryEntry;
  Stem: string;
begin
  if not LongPathDirectoryExists(ADir) then Exit;
  for Entry in ListDirectoryEntries(ADir, '*', faAnyFile) do
  begin
    if (Entry.Attr and faDirectory) <> 0 then Continue;
    if SameText(ExtractFileExt(Entry.Name), CompiledUnitExtension) then
      ANames.Add(ChangeFileExt(Entry.Name, ''))
    else if not ACompiled then
    begin
      Stem := PascalUnitStem(Entry.Name);
      if Stem <> '' then ANames.Add(Stem);
    end;
  end;
end;

constructor TLWPTUnitOrigins.Create(const AManifest: TManifest; const ARoot: string);
var
  Dir, Full, Modules: string;
  Member: TWorkspace;
  Dirs: LWPT.Core.TStringArray;
begin
  inherited Create;
  FRoot := ARoot;
  FProjectDirs := NewSet;
  {$IFDEF UNIX}
  FProjectDirs.CaseSensitive := True;
  {$ENDIF}
  FProject := NewSet;
  FPackages := NewSet;
  FCompiler := NewSet;
  FPlatform := NewSet;
  FPlatform.OwnsObjects := True;
  for Dir in AManifest.Units do
  begin
    Full := ExcludeTrailingPathDelimiter(ResolveStoragePath(ARoot, Dir));
    FProjectDirs.Add(Full);
    IndexUnits(Full, FProject, False);
  end;
  for Member in AManifest.Workspaces do
    if Length(Member.Units) = 0 then
      IndexUnits(Member.Path, FPackages, False)
    else
      for Dir in Member.Units do
        IndexUnits(ResolveStoragePath(Member.Path, Dir), FPackages, False);

  { Use the installed -Fu directories, including transitive packages. Avoid
    treating an arbitrary additional search path as a project unit root. }
  Dirs := nil;
  try
    AppendUnitDirsFromCfg(ResolveStoragePath(ARoot, ResolveCfgFile(AManifest)), Dirs);
  except
    on ELWPTError do Exit;
    on EStreamError do Exit;
  end;
  Modules := ResolveStoragePath(ARoot, ResolveModulesDir(AManifest));
  for Dir in Dirs do
  begin
    Full := ResolveStoragePath(ARoot, Dir);
    if PathContains(Modules, Full) then IndexUnits(Full, FPackages, False);
  end;
end;

destructor TLWPTUnitOrigins.Destroy;
begin
  FPlatform.Free;
  FCompiler.Free;
  FPackages.Free;
  FProject.Free;
  FProjectDirs.Free;
  inherited Destroy;
end;

{ Probe only the host FPC in an empty directory, with no project inputs,
  linker or assembler. The named source does not exist. FPC prints the
  expanded unit paths before it diagnoses that missing file. }
procedure ReadCompilerPaths(const APaths: TStringList);
const
  Prefix = 'Using unit path: ';
var
  Exe, Temp, Output, Errors, Line, Dir: string;
  P: TProcess;
  Runner: TLWPTDuplexProcessRunner;
  Options: TLWPTProcessRunOptions;
  Lines: TStringList;
  I, FirstPath: Integer;
begin
  Exe := FPCExecutable;
  if ExtractFileDir(Exe) = '' then
    Exe := FileSearch(Exe, GetEnvironmentVariable('PATH'), [sfoStripQuotes]);
  if (Exe = '') or not LongPathFileExists(Exe) then Exit;
  Temp := MakeTmpPath(GetTempDir(False), 'format-probe');
  if not CreateDir(Temp) then Exit;
  P := TProcess.Create(nil);
  try
    P.Executable := ExpandFileName(Exe);
    P.CurrentDirectory := Temp;
    P.Parameters.Add('-vt');
    P.Parameters.Add('-s');
    P.Parameters.Add('-Cn');
    { The probe runs in an empty directory. Preserve the caller's base
      directory for relative -Fu and -Fi environment entries. }
    FirstPath := P.Parameters.Count;
    AddEnvUnitPathParameters(P.Parameters);
    for I := FirstPath to P.Parameters.Count - 1 do
      P.Parameters[I] := Copy(P.Parameters[I], 1, 3)
        + ExpandFileName(Copy(P.Parameters[I], 4, MaxInt));
    P.Parameters.Add('absent.pas');
    Runner := TLWPTDuplexProcessRunner.Create(P);
    try
      Options := DefaultProcessRunOptions('reading the host compiler unit paths');
      Options.TimeoutMilliseconds := MaxProbeMilliseconds;
      Options.MaximumStandardOutputBytes := MaxProbeBytes;
      Runner.Run('', Options, Output, Errors);
    finally
      Runner.Free;
    end;
  finally
    P.Free;
    RemoveDir(Temp);
  end;
  Lines := TStringList.Create;
  try
    Lines.Text := Output;
    for Line in Lines do
      if StartsStr(Prefix, Line) then
      begin
        Dir := ExcludeTrailingPathDelimiter(NativePath(Trim(Copy(Line, Length(Prefix) + 1, MaxInt))));
        if (Dir <> '') and (ExpandFileName(Dir) = Dir) and (APaths.Count < MaxProbeDirectories) then
          APaths.Add(Dir);
      end;
  finally
    Lines.Free;
  end;
end;

{ The FPC 207 and 208 unit formats use a 40-byte header and entries
  introduced by a little-endian size, class and kind. Only the two
  ibloadunit lists are relevant. Each name has three following CRCs.
  Unrecognised or incomplete metadata leaves the unit in the library. }
function ReadImports(const ABytes: RawByteString; const ANames: TStrings): Boolean;
const
  MainEntry = 1;
  LoadUnit = 3;
  EndImplementation = 253;
var
  N, Offset, Limit, Lists, Size, NameSize, Kind, EntryClass: Integer;
  EncodedSize: LongWord;
begin
  Result := False;
  N := Length(ABytes);
  if (Copy(ABytes, 1, 6) <> 'PPU207') and (Copy(ABytes, 1, 6) <> 'PPU208') then Exit;
  Offset := HeaderBytes + 1;
  Lists := 0;
  while Offset <= N + 1 - EntryHeaderBytes do
  begin
    Move(ABytes[Offset], EncodedSize, SizeOf(EncodedSize));
    EncodedSize := LEtoN(EncodedSize);
    EntryClass := Ord(ABytes[Offset + SizeOf(EncodedSize)]);
    Kind := Ord(ABytes[Offset + SizeOf(EncodedSize) + 1]);
    Inc(Offset, EntryHeaderBytes);
    if EncodedSize > LongWord(N + 1 - Offset) then Exit;
    Size := Integer(EncodedSize);
    Limit := Offset + Size;
    if EntryClass = MainEntry then
    begin
      if Kind = EndImplementation then Exit(Lists = 2);
      if Kind = LoadUnit then
      begin
        Inc(Lists);
        while Offset < Limit do
        begin
          NameSize := Ord(ABytes[Offset]);
          Inc(Offset);
          if (NameSize = 0) or (Offset + NameSize + ChecksumBytes > Limit)
             or (ANames.Count >= MaxImports) then Exit;
          ANames.Add(Copy(ABytes, Offset, NameSize));
          Inc(Offset, NameSize + ChecksumBytes);
        end;
      end;
    end;
    Offset := Limit;
  end;
end;

function RuntimeImports(const APath: string; const ANames: TStrings;
  var ABudget: Int64): Boolean;
var
  Stream: TLWPTProtectedFileStream;
  Bytes: RawByteString;
  Size: Int64;
  {$IFDEF UNIX}
  Descriptor: LongInt;
  Info: BaseUnix.Stat;
  {$ENDIF}
begin
  Result := False;
  {$IFDEF UNIX}
  Descriptor := OpenProtectedDescriptor(APath, O_RDONLY or O_NONBLOCK, 0);
  if Descriptor < 0 then Exit;
  if (FpFStat(Descriptor, Info) <> 0) or not FpS_ISREG(Info.st_mode) then
  begin
    FpClose(Descriptor);
    Exit;
  end;
  Stream := TLWPTProtectedFileStream.Create(THandle(Descriptor));
  {$ELSE}
  Stream := OpenProtectedFileStream(APath, fmOpenRead or fmShareDenyNone);
  {$ENDIF}
  try
    Size := Stream.Size;
    if (Size <= HeaderBytes) or (Size > MaxUnitBytes) then Exit;
    { Never depend on which subset happened to fit in enumeration order. }
    if Size > ABudget then raise ELWPTError.Create('runtime index exceeds the metadata budget');
    Dec(ABudget, Size);
    SetLength(Bytes, Size);
    Stream.ReadBuffer(Bytes[1], Size);
  finally
    Stream.Free;
  end;
  Result := ReadImports(Bytes, ANames);
end;

procedure TLWPTUnitOrigins.ReadRuntime(const ADirectory: string);
var
  Entry: TLWPTDirectoryEntry;
  Name, Used: string;
  Names, Files: TStringList;
  Budget: Int64;
  I, Previous: Integer;
begin
  { Platform support and high-level RTL units share a directory. Find
    the largest closed set below SysUtils, including cycles. }
  Budget := MaxRuntimeBytes;
  Files := NewSet;
  try
    Files.Duplicates := dupAccept;
    for Entry in ListDirectoryEntries(ADirectory, '*', faAnyFile) do
      if ((Entry.Attr and faDirectory) = 0)
         and SameText(ExtractFileExt(Entry.Name), CompiledUnitExtension) then
        Files.Add(Entry.Name);
    for I := 0 to Files.Count - 1 do
    begin
      { Ambiguous spellings stay in the library group. }
      if ((I > 0) and SameText(Files[I - 1], Files[I]))
         or ((I + 1 < Files.Count) and SameText(Files[I + 1], Files[I])) then Continue;
      Name := ChangeFileExt(Files[I], '');
      if SameText(Name, 'SysUtils') then Continue;
      Names := TStringList.Create;
      try
        if RuntimeImports(IncludeTrailingPathDelimiter(ADirectory) + Files[I], Names, Budget) then
        begin
          FPlatform.AddObject(Name, Names);
          Names := nil;
        end;
      finally
        Names.Free;
      end;
    end;
  finally
    Files.Free;
  end;
  repeat
    Previous := FPlatform.Count;
    for I := FPlatform.Count - 1 downto 0 do
      for Used in TStringList(FPlatform.Objects[I]) do
        if FPlatform.IndexOf(Used) < 0 then
        begin
          FPlatform.Delete(I);
          Break;
        end;
  until FPlatform.Count = Previous;
end;

procedure TLWPTUnitOrigins.DiscoverCompiler;
var
  Paths: TStringList;
  Runtime, Dir: string;
begin
  FProbed := True;
  { FPC lists directories in search order. Keep all spellings and the
    first matching runtime, including on a case-sensitive filesystem. }
  Paths := TStringList.Create;
  try
    try
      ReadCompilerPaths(Paths);
      Runtime := '';
      for Dir in Paths do
        if LongPathFileExists(IncludeTrailingPathDelimiter(Dir) + 'system' + CompiledUnitExtension) then
        begin
          Runtime := Dir;
          Break;
        end;
      if Runtime = '' then Exit;
      for Dir in Paths do
        if SameFileName(ExtractFileDir(Dir), ExtractFileDir(Runtime)) then
          IndexUnits(Dir, FCompiler, True);
      ReadRuntime(Runtime);
    except
      { A compiler is optional for formatting. Do not use a partial graph. }
      on E: Exception do FPlatform.Clear;
    end;
  finally
    Paths.Free;
  end;
end;

function TLWPTUnitOrigins.Origin(const AEntry: string): TLWPTUnitOrigin;
var
  Name, Dir: string;
  QuotePos: Integer;
begin
  { FPC resolves an explicit path from its working directory, even when
    the main program lives below another source root. }
  QuotePos := Pos('''', AEntry);
  if QuotePos > 0 then
  begin
    Dir := ExtractFileDir(ResolveStoragePath(FRoot,
      NativePath(AnsiDequotedStr(Copy(AEntry, QuotePos, MaxInt), ''''))));
    if FProjectDirs.IndexOf(Dir) >= 0 then Exit(uoProject);
    Exit(uoPackage);
  end;
  Name := UsesIdentifier(AEntry);
  if FProject.IndexOf(Name) >= 0 then Exit(uoProject);
  if FPackages.IndexOf(Name) >= 0 then Exit(uoPackage);
  if not FProbed then DiscoverCompiler;
  if FPlatform.IndexOf(Name) >= 0 then Exit(uoPlatform);
  if FCompiler.IndexOf(Name) >= 0 then Exit(uoLibrary);
  Result := uoPackage;
end;

end.

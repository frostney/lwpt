{ LWPT.CompilerOptions — one grammar for compiler input discovery,
  ordered unit lookup and rebasing private compiler invocations. }
unit LWPT.CompilerOptions;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,

  LWPT.Analysis.Pascal,
  LWPT.Analysis.References,
  LWPT.BuildRequest,
  LWPT.Core;

const
  { Stands for a path segment that only the compiler can name: the value of
    an FPC macro such as $FPCTARGET. DEL is above the control characters
    that trimming an entry removes. }
  UNKNOWN_SEARCH_SEGMENT = #127;
  { FPC 3.2's macros in a search path that name such a segment: a version,
    date, CPU, OS, target, subarchitecture, ABI or memory model. }
  SEARCH_SEGMENT_MACROS: array[0..8] of string = ('$FPCVERSION',
    '$FPCFULLVERSION', '$FPCDATE', '$FPCCPU', '$FPCOS', '$FPCTARGET',
    '$FPCSUBARCH', '$FPCABI', '$FPCMEMORYMODEL');

  { FPC's Interpret_file stops past 15 nested files. }
  MAXIMUM_OPTION_FILE_DEPTH = 16;

type
  TLWPTOptionFiles = record
    Names, States, Contents, Directories: TStringArray;
    DefaultOptions: TStringArray;
    ProjectDefault: Boolean;
    { Before evaluating response-file conditions, including options
      whose symbols a configured command may define itself. }
    PotentialOptions: TStringArray;
    Unbounded: string;
  end;
  TLWPTConfiguration = record
    Name: string;
    Lines: TStringArray;
    { Generated options in this response and its active includes. }
    GeneratedPaths: TStringArray;
  end;
  TLWPTCompilerSearch = record
    UnitPaths, IncludePaths: TStringArray;
    Configurations: array of TLWPTConfiguration;
    Uncertain, DynamicUnit, DynamicInclude: string;
    { Advisory readers distinguish a failed read from empty content
      and record resolution options they cannot model. }
    Unreadable, Unsupported: string;
    Installed, DynamicLink: Boolean;
    LinkPaths, WildcardRoots: TStringArray;
    { Macro expansion and filesystem enumeration can change the winner
      without changing a raw option. Retain order and search kind. }
    ExpandedSearch: TStringArray;
    { The mode the options give every module before its own directives. }
    Comments: TLWPTPascalCommentMode;
  end;

function GeneratedResponseHeader(const ADefault: Boolean): string;
function GeneratedOptions(const ASearch: TLWPTCompilerSearch;
  const AConfiguration: string): string;
procedure AppendResponseDirectories(var APaths: TStringArray; const AEntries: TStringArray);
function GeneratedSearchPaths(const ALines: TStrings): Boolean;
procedure RemoveGeneratedPaths(const ALines: TStrings;
  var AUnitPaths, AIncludePaths: TStringArray);
procedure WriteSearchOrder(const ALines: TStrings);
procedure InlineSearchOrder(const ALines: TStrings);
function HasConfigurationDirectives(const ALines: TStrings): Boolean;
function ExpandedOption(const ARequest: TLWPTBuildRequest; const AValue: string;
  var AUnbounded: Boolean): string;
function ExpandSearchMacros(const AValue: string;
  var AExhausted: Boolean): string;
procedure AppendSearchEntries(const AEntries: string;
  const ALibrary, AExactOnly: Boolean; const ASysroots: TStringArray;
  var ADirectories: TStringArray; var AUnbounded: Boolean;
  const AEffective: Boolean = False);
function WithoutSeparators(const ALine: string): string;
procedure SplitConfigurationDirective(const ALine: string;
  out ADirective, AOperand: string);
function ConfigurationCandidates(const ADirectories: TStringArray;
  const AName: string): TStringArray;
procedure AppendConfigurationPaths(const ARoot, AOperand: string;
  var APaths: TStringArray; var AUnbounded: Boolean);
function DefaultFPCConfigurations(const ARequest: TLWPTBuildRequest;
  const AExecutable: string; const AArguments: array of string): TStringArray;
function DefaultSourcePaths(const AOptions: TStringArray;
  out AUnits, AIncludes: TStringArray; out AUnverified: string): Boolean;
function DefaultLibraryPaths(const AOptions: TStringArray;
  out ALibraries: TStringArray; out AUnverified: string): Boolean;
{ The directories that the compiler and the system linker search without
  an option. APrefix is for tests. }
function SystemLibraryPaths(const APrefix: string = ''): TStringArray;
function CollectCompilerImports(const AFiles: TLWPTOptionFiles; var AMacros: TLWPTUnitMacros;
  out AScopes, AAutoUnits: TStringArray; out AUnverified: string): Boolean;
function CompilerSearch(const ARequest: TLWPTBuildRequest;
  const AArguments: array of string; const AFiles: TLWPTOptionFiles): TLWPTCompilerSearch;
function RebaseSearchOption(const AOption: string;
  const ARequest: TLWPTBuildRequest): string;

{ AValue with each of SEARCH_SEGMENT_MACROS as UNKNOWN_SEARCH_SEGMENT. }
function ReplaceSegmentMacros(const AValue: string): string;

implementation

uses
  {$IFDEF MSWINDOWS}
  Windows,
  {$ENDIF}
  StrUtils,
  SysUtils,

  LWPT.CompilerDriver.FPC,
  LWPT.CompilerExecutable,
  LWPT.UnitDispatch,
  LWPT.UnitVariants;

const
  FPCResponseOrder = '# FPC reads these search paths last to first.';

type
  TStringArray = LWPT.Core.TStringArray;

{$IFDEF MSWINDOWS}
function SHGetFolderPathW(AWindow: HWND; AFolder: LongInt; AToken: THandle;
  AFlags: DWORD; APath: PWideChar): HRESULT; stdcall;
  external 'shell32.dll' name 'SHGetFolderPathW';
{$ENDIF}

{ FPC's Replace: every ANeedle in AText, compared without case, becomes
  AValue; text that AValue brings in is not searched again. }
procedure ReplaceSearchMacro(var AText: string; const ANeedle,
  AValue: string);
var
  Offset, Position: Integer;
begin
  Offset := 1;
  repeat
    Position := Pos(UpperCase(ANeedle), UpperCase(Copy(AText, Offset,
      MaxInt)));
    if Position = 0 then Exit;
    Position := Offset + Position - 1;
    Delete(AText, Position, Length(ANeedle));
    Insert(AValue, AText, Position);
    Offset := Position + Length(AValue);
  until False;
end;

function ReplaceSegmentMacros(const AValue: string): string;
var
  Macro: string;
begin
  Result := AValue;
  for Macro in SEARCH_SEGMENT_MACROS do
    ReplaceSearchMacro(Result, Macro, UNKNOWN_SEARCH_SEGMENT);
end;

{ FPC 3.2's DefaultReplacements (compiler/globals.pas), which the compiler
  applies to search options, -XR, #INCLUDE and #CFGDIR. Each of
  SEARCH_SEGMENT_MACROS becomes UNKNOWN_SEARCH_SEGMENT, a relative part of
  the path.
  On Windows its special-folder macros become those folders, and on OpenBSD
  its base macros become their directories. Then each "$NAME$" whose
  environment variable is set, even to nothing, becomes its value, from the
  left, until a name is not set; the compiler inherits this environment.
  AExhausted becomes True when the expansion stopped at its bound with a
  variable still to replace, so what the compiler reads is not known. }
function ExpandSearchMacros(const AValue: string;
  var AExhausted: Boolean): string;
const
  { A value that names itself cannot expand for good. }
  MAXIMUM_ENVIRONMENT_EXPANSIONS = 64;
  {$IFDEF MSWINDOWS}
  CSIDL_FLAG_DONT_VERIFY = $4000;
  SPECIAL_FOLDER_NAMES: array[0..6] of string = ('$LOCAL_APPDATA',
    '$APPDATA', '$COMMON_APPDATA', '$PERSONAL', '$PROGRAM_FILES',
    '$PROGRAM_FILES_COMMON', '$PROFILE');
  SPECIAL_FOLDER_IDS: array[0..6] of LongInt = ($1C, $1A, $23, $05, $26,
    $2B, $28);

  { The folder FPC's GetWindowsSpecialDir names, without creating it. }
  function SpecialFolder(const AID: LongInt): string;
  var
    Buffer: array[0..Windows.MAX_PATH] of WideChar;
  begin
    Result := '';
    FillChar(Buffer, SizeOf(Buffer), 0);
    if SHGetFolderPathW(0, AID or CSIDL_FLAG_DONT_VERIFY, 0, 0,
         @Buffer[0]) = 0 then
      Result := IncludeTrailingPathDelimiter(
        UTF8Encode(UnicodeString(PWideChar(@Buffer[0]))));
  end;
  {$ENDIF}
  {$IFDEF OPENBSD}

  function EnvironmentOr(const AName, ADefault: string): string;
  begin
    Result := GetEnvironmentVariable(AName);
    if Result = '' then Result := ADefault;
  end;
  {$ENDIF}

  { FPC's GetEnvPChar: a variable that is set, empty or not, has a value;
    on Windows its name is compared without case. }
  function EnvironmentValue(const AName: string; out AFound: string): Boolean;
  var
    Entry: string;
    Environment: TStringList;
  begin
    AFound := '';
    Result := False;
    if AName = '' then Exit;
    Environment := TStringList.Create;
    try
      AppendProcessEnvironment(Environment);
      for Entry in Environment do
      begin
        {$IFDEF MSWINDOWS}
        if SameText(Copy(Entry, 1, Length(AName) + 1), AName + '=') then
        {$ELSE}
        if Copy(Entry, 1, Length(AName) + 1) = AName + '=' then
        {$ENDIF}
        begin
          AFound := Copy(Entry, Length(AName) + 2, MaxInt);
          Exit(True);
        end;
      end;
    finally
      Environment.Free;
    end;
  end;

var
  Expansions, Position: Integer;
  {$IFDEF MSWINDOWS}
  i: Integer;
  {$ENDIF}
  Name, Value: string;
begin
  Result := ReplaceSegmentMacros(AValue);
  {$IFDEF MSWINDOWS}
  for i := 0 to High(SPECIAL_FOLDER_NAMES) do
    if Pos(SPECIAL_FOLDER_NAMES[i], Result) > 0 then
      ReplaceSearchMacro(Result, SPECIAL_FOLDER_NAMES[i],
        SpecialFolder(SPECIAL_FOLDER_IDS[i]));
  {$ENDIF}
  {$IFDEF OPENBSD}
  ReplaceSearchMacro(Result, '$OPENBSD_LOCALBASE',
    EnvironmentOr('LOCALBASE', '/usr/local'));
  ReplaceSearchMacro(Result, '$OPENBSD_X11BASE',
    EnvironmentOr('X11BASE', '/usr/X11R6'));
  {$ENDIF}
  Expansions := 0;
  Position := Pos('$', Result);
  while (Position > 0) and (Expansions < MAXIMUM_ENVIRONMENT_EXPANSIONS) do
  begin
    Name := Copy(Result, Position + 1, MaxInt);
    if Pos('$', Name) = 0 then Break;
    Name := Copy(Name, 1, Pos('$', Name) - 1);
    if not EnvironmentValue(Name, Value) then Break;
    ReplaceSearchMacro(Result, '$' + Name + '$', Value);
    Inc(Expansions);
    Position := Pos('$', Result);
  end;
  if Expansions >= MAXIMUM_ENVIRONMENT_EXPANSIONS then AExhausted := True;
end;

{ Appends the directories that one search option's value AEntries names,
  its macros already expanded. An entry with a wildcard or an unknown
  segment adds its fixed leading directory, which holds what it resolves
  to unless a ".." follows. Then, or for any such entry when AExactOnly,
  AUnbounded becomes True, and with AExactOnly nothing is added.
  AEffective keeps wildcard paths intact for selection. Its callers
  check the bounds separately before reusing a result. }
procedure AppendSearchEntries(const AEntries: string;
  const ALibrary, AExactOnly: Boolean; const ASysroots: TStringArray;
  var ADirectories: TStringArray; var AUnbounded: Boolean;
  const AEffective: Boolean = False);

  procedure AddDirectory(APath: string);
  var
    Count, Position: Integer;
    Rest: string;
  begin
    { A backslash can be a literal Unix filename byte, but FPC reads it
      as a separator. Windows already recognizes both spellings. Keep
      the original spelling of drive paths and expanded Windows macros. }
    {$IFDEF UNIX}
    if Pos('\', APath) > 0 then APath := StringReplace(APath, '\', '/', [rfReplaceAll]);
    {$ENDIF}
    if AEffective then
    begin
      if (Pos(UNKNOWN_SEARCH_SEGMENT, APath) > 0) or (Pos('$', APath) > 0) then
        AUnbounded := True
      else if APath <> '' then
      begin
        Count := Length(ADirectories);
        SetLength(ADirectories, Count + 1);
        ADirectories[Count] := APath;
      end;
      Exit;
    end;
    for Position := 1 to Length(APath) do
      if APath[Position] in ['*', '?', '$', UNKNOWN_SEARCH_SEGMENT] then
      begin
        Rest := '/' + StringReplace(Copy(APath, Position, MaxInt), '\', '/',
          [rfReplaceAll]) + '/';
        if AExactOnly or (Pos('/../', Rest) > 0) then
        begin
          AUnbounded := True;
          if AExactOnly then Exit;
        end;
        APath := Copy(APath, 1, Position - 1);
        while (APath <> '') and not (APath[Length(APath)] in ['/', '\']) do
          Delete(APath, Length(APath), 1);
        if APath = '' then APath := '.';
        Break;
      end;
    if APath = '' then Exit;
    Count := Length(ADirectories);
    SetLength(ADirectories, Count + 1);
    ADirectories[Count] := APath;
  end;

  { FPC's DePascalQuote: a leading ' starts a quoted entry in which ''
    stands for one quote; without its closing quote the entry stays as
    written. }
  function PascalUnquoted(const AEntry: string): string;
  var
    Position: Integer;
  begin
    Result := '';
    Position := 2;
    while Position <= Length(AEntry) do
    begin
      if AEntry[Position] = '''' then
      begin
        if (Position < Length(AEntry)) and (AEntry[Position + 1] = '''') then
          Inc(Position)
        else
          Exit;
      end;
      Result := Result + AEntry[Position];
      Inc(Position);
    end;
    Result := AEntry;
  end;

  procedure AddEntry(AEntry: string);
  var
    Bare: string;
    i: Integer;
  begin
    AEntry := Trim(AEntry);
    { A double-quoted entry reaches FPC as written, since no shell or
      response-file reader removes the quotes: watch both spellings. }
    if not AEffective and (Length(AEntry) >= 2) and (AEntry[1] = '"')
       and (AEntry[Length(AEntry)] = '"') then
      AddEntry(Copy(AEntry, 2, Length(AEntry) - 2))
    else if (AEntry <> '') and (AEntry[1] = '''') then
      AEntry := PascalUnquoted(AEntry);
    if (AEffective and ALibrary) or (AEntry = '') or (AEntry[1] <> '=') then
    begin
      AddDirectory(AEntry);
      Exit;
    end;
    Bare := Copy(AEntry, 2, MaxInt);
    if ALibrary then
      for i := 0 to High(ASysroots) do AddDirectory(ASysroots[i] + Bare);
    AddDirectory(Bare);
  end;

var
  Position, StartAt: Integer;
begin
  StartAt := 1;
  for Position := 1 to Length(AEntries) + 1 do
    if (Position > Length(AEntries)) or (AEntries[Position] = ';')
       {$IFNDEF MSWINDOWS}or (AEntries[Position] = ':'){$ENDIF} then
    begin
      AddEntry(Copy(AEntries, StartAt, Position - StartAt));
      StartAt := Position + 1;
    end;
end;

function GeneratedResponseHeader(const ADefault: Boolean): string;
begin
  if ADefault then
    Result := '# ' + CFG_FILE + ' - generated by ' + PROGRAM_NAME
      + '; do not edit. Use:  fpc @' + CFG_FILE + ' <program>.pas'
  else
    Result := '# FPC response file generated by ' + PROGRAM_NAME + '; do not edit.';
end;

function GeneratedOptions(const ASearch: TLWPTCompilerSearch;
  const AConfiguration: string): string;
var
  Response: TLWPTConfiguration;
  Lines: TStringList;
  Line: string;
begin
  Result := '';
  Lines := TStringList.Create;
  try
    for Response in ASearch.Configurations do
      if SameFileName(ExpandFileName(Response.Name), ExpandFileName(AConfiguration)) then
        for Line in Response.GeneratedPaths do Lines.Add(Line);
    Result := Lines.Text;
  finally
    Lines.Free;
  end;
end;

function SearchLines(const ALines: TStrings; const AFirst: Integer): Boolean;
var
  I: Integer;
  Flag: string;
begin
  for I := AFirst to ALines.Count - 1 do
  begin
    Flag := Copy(ALines[I], 1, 3);
    if (Flag <> '-Fu') and (Flag <> '-Fi') then Exit(False);
  end;
  Result := True;
end;

function GeneratedList(const ALines: TStrings): Boolean;
begin
  Result := (ALines.Count >= 2) and ((ALines[0] = GeneratedResponseHeader(True))
    or (ALines[0] = GeneratedResponseHeader(False)))
    and SearchLines(ALines, 1 + Ord(ALines[1] = FPCResponseOrder));
end;

function GeneratedSearchPaths(const ALines: TStrings): Boolean;
begin
  { A single generated unit/include pair needs no order marker. }
  Result := GeneratedList(ALines) and ((ALines[1] = FPCResponseOrder)
    or (ALines.Count <= 3) or ((ALines.Count = 4)
    and PathContains(UnitViewRoot, Copy(ALines[3], 4, MaxInt))));
end;

procedure RemoveGeneratedPaths(const ALines: TStrings;
  var AUnitPaths, AIncludePaths: TStringArray);
var
  Options: TStringList;
  procedure Filter(var APaths: TStringArray; const AFlag: string);
  var
    I, Count: Integer;
  begin
    Count := 0;
    for I := 0 to High(APaths) do
      if Options.IndexOf(AFlag + APaths[I]) < 0 then
      begin
        APaths[Count] := APaths[I];
        Inc(Count);
      end;
    SetLength(APaths, Count);
  end;
begin
  { Do not promote manifest roots to command-line overrides. In particular
    FPC expands -Fu*/source in opposite orders on the two input channels. }
  Options := TStringList.Create;
  try
    Options.CaseSensitive := True;
    Options.Assign(ALines);
    Options.Sorted := True;
    Filter(AUnitPaths, '-Fu');
    Filter(AIncludePaths, '-Fi');
  finally
    Options.Free;
  end;
end;

procedure ReverseSearchPaths(const ALines: TStrings; AFirst: Integer);
var
  Last: Integer;
begin
  Last := ALines.Count - 1;
  while AFirst < Last do
  begin
    ALines.Exchange(AFirst, Last);
    Inc(AFirst);
    Dec(Last);
  end;
end;

procedure WriteSearchOrder(const ALines: TStrings);
begin
  { FPC prepends response-file entries but appends command-line entries.
    A single directory already has the same priority in both forms. }
  if ALines.Count <= 3 then Exit;
  ALines.Insert(1, FPCResponseOrder);
  ReverseSearchPaths(ALines, 2);
end;

procedure InlineSearchOrder(const ALines: TStrings);
begin
  if GeneratedList(ALines) and (ALines[1] = FPCResponseOrder) then
    ReverseSearchPaths(ALines, 2);
end;

function HasConfigurationDirectives(const ALines: TStrings): Boolean;
var
  Line, Directive, Operand: string;
  I: Integer;
begin
  for I := 0 to ALines.Count - 1 do
  begin
    Line := WithoutSeparators(ALines[I]);
    if (Line = '') or (Line[1] <> '#') then Continue;
    SplitConfigurationDirective(Line, Directive, Operand);
    if (Directive = 'INCLUDE') or (Directive = 'CFGDIR') or (Directive = 'SECTION')
       or (Directive = 'IFDEF') or (Directive = 'IFNDEF') or (Directive = 'DEFINE')
       or (Directive = 'UNDEF') then Exit(True);
  end;
  Result := False;
end;

function IsAbsolute(const APath: string): Boolean;
begin
  Result := (APath <> '') and ((APath[1] in ['/', '\'])
    or ((Length(APath) >= 2) and (APath[1] in ['a'..'z', 'A'..'Z'])
      and (APath[2] = ':')));
end;

{ FPC's RemoveSep: spaces, tabs and commas around a line are not part of
  it. }
function WithoutSeparators(const ALine: string): string;
var
  First, Last: Integer;
begin
  First := 1;
  while (First <= Length(ALine)) and (ALine[First] in [',', ' ', #9]) do
    Inc(First);
  Last := Length(ALine);
  while (Last >= First) and (ALine[Last] in [',', ' ', #9]) do Dec(Last);
  Result := Copy(ALine, First, Last - First + 1);
end;

procedure Append(var AValues: TStringArray; const AValue: string);
begin
  SetLength(AValues, Length(AValues) + 1);
  AValues[High(AValues)] := AValue;
end;

procedure SplitConfigurationDirective(const ALine: string;
  out ADirective, AOperand: string);
var
  Position: Integer;
begin
  Position := 2;
  while (Position <= Length(ALine))
        and (ALine[Position] in ['a'..'z', 'A'..'Z', '0'..'9', '_', '-']) do
    Inc(Position);
  ADirective := UpperCase(Copy(ALine, 2, Position - 2));
  AOperand := Trim(Copy(ALine, Position + 1, MaxInt));
end;

function ConfigurationCandidates(const ADirectories: TStringArray;
  const AName: string): TStringArray;
var
  Directory, Prefix: string;
begin
  Result := nil;
  if not IsAbsolute(AName) then
    for Directory in ADirectories do
    begin
      Prefix := IncludeTrailingPathDelimiter(Directory);
      Append(Result, Prefix + AName);
      {$IFNDEF MSWINDOWS}
      if LowerCase(AName) <> AName then Append(Result, Prefix + LowerCase(AName));
      if UpperCase(AName) <> AName then Append(Result, Prefix + UpperCase(AName));
      {$ENDIF}
    end;
  Append(Result, AName);
end;

function Processor(const ARequest: TLWPTBuildRequest): string;
begin
  Result := LowerCase(ARequest.Target.Architecture);
  if Result = 'x86' then Result := 'i386';
  if Result = 'arm64' then Result := 'aarch64';
end;

{ fpc is a driver. The compiler it starts supplies the directory used
  for configuration lookup. Follow fpc.pp's -Xp, sibling and PATH order
  without starting a compiler on a cache hit. }
function FPCExecutableDirectory(const ARequest: TLWPTBuildRequest;
  const AExecutable: string; const AArguments: array of string): string;
var
  Driver, Extra, Version, Suffix, Argument, Backend: string;
  Kind: TLWPTCompilerExecutable;
  {$IFNDEF DARWIN}
  Cross: string;
  Dispatch: Boolean;
  {$ENDIF}

  function FindBackend(const AName: string): string;
  var
    Name: string;
  begin
    Name := AName + Version;
    {$IFDEF MSWINDOWS}
    Name := Name + '.exe';
    {$ENDIF}
    if (Extra <> '') and FileExists(Extra + Name) then
      Result := Extra + Name
    else if FileExists(ExtractFilePath(Driver) + Name) then
      Result := ExtractFilePath(Driver) + Name
    else Result := Name;
    Result := ResolveCompilerExecutable(Result);
  end;

begin
  Result := GetEnvironmentVariable('PPC_EXEC_PATH');
  if Result <> '' then Exit;
  Driver := ResolveCompilerExecutable(AExecutable);
  if Driver = '' then Exit;
  Kind := CompilerExecutableKind(Driver);
  if (Kind = cxFPCCompiler) or ((Kind = cxOther)
    and (Copy(LowerCase(ExtractFileName(Driver)), 1, 3) = 'ppc')) then
    Exit(ExtractFileDir(Driver));
  { A profile wrapper normally invokes fpc from PATH. Its own directory
    is not the compiler's. The profile declares any additional inputs. }
  if (Kind = cxOther)
    and not SameText(ChangeFileExt(ExtractFileName(AExecutable), ''), 'fpc') then
  begin
    Driver := ResolveCompilerExecutable('fpc');
    if Driver = '' then Exit;
  end;
  Extra := '';
  Version := '';
  {$IFNDEF DARWIN}
  Dispatch := False;
  {$ENDIF}
  Suffix := Processor(ARequest);
  for Argument in AArguments do
    if Copy(Argument, 1, 3) = '-Xp' then
    begin
      Extra := Copy(Argument, 4, MaxInt);
      if Extra <> '' then Extra := IncludeTrailingPathDelimiter(Extra);
    end
    else if Copy(Argument, 1, 2) = '-V' then Version := '-' + Copy(Argument, 3, MaxInt)
    else if Copy(Argument, 1, 2) = '-P' then
    begin
      Suffix := Copy(Argument, 3, MaxInt);
      {$IFNDEF DARWIN}
      Dispatch := True;
      {$ENDIF}
    end;
  if Suffix = 'x86_64' then Suffix := 'x64'
  else if Suffix = 'i386' then Suffix := '386'
  else if Suffix = 'aarch64' then Suffix := 'a64'
  else if Suffix = 'i8086' then Suffix := '8086'
  else if Suffix = 'm68k' then Suffix := '68k'
  else if Suffix = 'powerpc' then Suffix := 'ppc'
  else if Suffix = 'powerpc64' then Suffix := 'ppc64';
  Backend := FindBackend('ppc' + Suffix);
  {$IFNDEF DARWIN}
  { A wrapper can report the cross target without -P. The Windows
    x64 add-on, for example, supplies only ppcrossx64. With -P,
    the driver can select either backend depending on its own CPU.
    Do not guess between two configuration locations. }
  if Dispatch or (Backend = '') then
  begin
    Cross := FindBackend('ppcross' + Suffix);
    if Backend = '' then Backend := Cross
    else if (Cross <> '') and not SameFileName(ExtractFileDir(Cross), ExtractFileDir(Backend)) then
      Exit('');
  end;
  {$ENDIF}
  Result := ExtractFileDir(Backend);
end;

{ FPC 3.2.2 options.pas, check_configfile. An empty candidate is a
  location we could not resolve. Stop at the first file actually read,
  keeping the missing prefix so a new earlier file changes the key. }
function DefaultFPCConfigurations(const ARequest: TLWPTBuildRequest;
  const AExecutable: string; const AArguments: array of string): TStringArray;
const
  ConfigName = 'fpc.cfg';
var
  Argument, Directory: string;
begin
  Result := nil;
  if ARequest.Compiler.ID <> FPC_COMPILER_ID then Exit;
  for Argument in AArguments do
    if Argument = '-n' then Exit;
  Append(Result, ConfigName);
  {$IFDEF UNIX}
  Directory := GetEnvironmentVariable('HOME');
  if Directory <> '' then Append(Result, IncludeTrailingPathDelimiter(Directory) + '.' + ConfigName);
  {$ENDIF}
  Directory := GetEnvironmentVariable('PPC_CONFIG_PATH');
  if Directory <> '' then Append(Result, IncludeTrailingPathDelimiter(Directory) + ConfigName);
  {$IFDEF MSWINDOWS}
  Directory := GetEnvironmentVariable('USERPROFILE');
  if Directory <> '' then Append(Result, IncludeTrailingPathDelimiter(Directory) + ConfigName);
  Directory := GetEnvironmentVariable('ALLUSERSPROFILE');
  if Directory <> '' then Append(Result, IncludeTrailingPathDelimiter(Directory) + ConfigName);
  {$ELSE}
  if Directory = '' then
  {$ENDIF}
  begin
    Directory := FPCExecutableDirectory(ARequest, AExecutable, AArguments);
    if Directory = '' then Append(Result, '')
    else
    begin
      {$IFDEF UNIX}
      Directory := ExpandFileName(IncludeTrailingPathDelimiter(Directory) + '../etc');
      {$ENDIF}
      Append(Result, IncludeTrailingPathDelimiter(Directory) + ConfigName);
    end;
  end;
  {$IFDEF UNIX}
  Append(Result, '/etc/' + ConfigName);
  {$ENDIF}
end;

function ExpandedOption(const ARequest: TLWPTBuildRequest; const AValue: string;
  var AUnbounded: Boolean): string;
var
  CPU, OS: string;
begin
  Result := AValue;
  if Pos('$', Result) = 0 then Exit;
  CPU := Processor(ARequest);
  OS := LowerCase(FPCOperatingSystemName(ARequest.Target));
  ReplaceSearchMacro(Result, '$FPCTARGET', CPU + '-' + OS);
  ReplaceSearchMacro(Result, '$FPCCPU', CPU);
  ReplaceSearchMacro(Result, '$FPCOS', OS);
  { FPC's DefaultReplacements uses the flat model outside i8086. }
  if (CPU <> '') and (CPU <> 'i8086') then ReplaceSearchMacro(Result, '$FPCMEMORYMODEL', 'flat');
  if ARequest.Compiler.VersionIdentity <> '' then
    ReplaceSearchMacro(Result, '$FPCVERSION', ARequest.Compiler.VersionIdentity);
  Result := ExpandSearchMacros(Result, AUnbounded);
end;

function SearchFlag(const AOption: string): string;
begin
  Result := Copy(AOption, 1, 3);
  if Copy(Result, 1, 2) = '-I' then Result := '-I'
  else if (Result <> '-Fu') and (Result <> '-Fi') and (Result <> '-Fo')
    and (Result <> '-Fl') and (Result <> '-Fr') and (Result <> '-FD')
    and (Result <> '-XR') then Result := '';
end;

function RebaseSearchOption(const AOption: string;
  const ARequest: TLWPTBuildRequest): string;
var
  Flag, Entry, Operand: string;
  Paths: TStringArray;
  Unbounded: Boolean;
begin
  Result := AOption;
  Flag := SearchFlag(AOption);
  if (Flag = '') or (Length(AOption) <= Length(Flag)) then Exit;
  Paths := nil;
  Unbounded := False;
  Operand := ExpandedOption(ARequest, Copy(AOption, Length(Flag) + 1, MaxInt), Unbounded);
  AppendSearchEntries(Operand, Flag = '-Fl', True, nil, Paths, Unbounded, True);
  if Unbounded then
    raise EManifestError.CreateFmt('cannot relocate dynamic search option "%s" '
      + 'for a project-root unit variant. Use a separate unit directory', [AOption]);
  if Length(Paths) = 0 then Exit;
  Result := Flag;
  for Entry in Paths do
  begin
    if Result <> Flag then Result := Result + ';';
    { GNU library paths starting with = use the compiler sysroot. }
    if (Flag = '-Fl') and (Entry[1] = '=') then Result := Result + Entry
    else Result := Result + ExpandFileName(Entry);
  end;
end;

procedure ReverseTail(var AItems: TStringArray; AFirst: Integer);
var
  Last: Integer;
  Temp: string;
begin
  Last := High(AItems);
  while AFirst < Last do
  begin
    Temp := AItems[Last];
    AItems[Last] := AItems[AFirst];
    AItems[AFirst] := Temp;
    Inc(AFirst);
    Dec(Last);
  end;
end;

type
  TWildcardExpansion = record
    Pattern: string;
    Matches: TStringArray;
  end;
  TWildcardExpansions = array of TWildcardExpansion;

{ Use one directory enumeration per pattern for selection and cache
  identity, including patterns that occur in more than one branch. }
function WildcardMatches(var ACache: TWildcardExpansions; const APath: string): TStringArray;
var
  Star, I: Integer;
  Parent, Suffix, Candidate: string;
  Entry: TSearchRec;
begin
  for I := 0 to High(ACache) do
    if ACache[I].Pattern = APath then Exit(ACache[I].Matches);
  Result := nil;
  I := Length(ACache);
  SetLength(ACache, I + 1);
  ACache[I].Pattern := APath;
  Star := Pos('*', APath);
  Parent := ExtractFilePath(Copy(APath, 1, Star));
  Suffix := Copy(APath, Star + 1, MaxInt);
  if SysUtils.FindFirst(Parent + '*', faAnyFile, Entry) <> 0 then Exit;
  try
    repeat
      if (Entry.Attr and faDirectory = 0) or (Entry.Name = '.') or (Entry.Name = '..') then
        Continue;
      Candidate := Parent + Entry.Name + Suffix;
      if DirectoryExists(Candidate) then Append(Result, Candidate);
    until SysUtils.FindNext(Entry) <> 0;
  finally
    SysUtils.FindClose(Entry);
  end;
  ACache[I].Matches := Result;
end;

{ FPC appends #CFGDIR entries in declaration order. Enumerate a
  wildcard for selecting nested files even when it rules out reuse. }
procedure AppendConfigurationPaths(const ARoot, AOperand: string;
  var APaths: TStringArray; var AUnbounded: Boolean);
var
  Paths: TStringArray;
  Entry, Path, Match: string;
  Cache: TWildcardExpansions;
begin
  Paths := nil;
  Cache := nil;
  AppendSearchEntries(AOperand, False, True, nil, Paths, AUnbounded, True);
  for Entry in Paths do
  begin
    Path := Entry;
    if Pos('*', Path) > 0 then Path := ResolveStoragePath(ARoot, Path);
    if Pos('*', Path) = 0 then Append(APaths, Path)
    else for Match in WildcardMatches(Cache, Path) do Append(APaths, Match);
  end;
end;

{ Entries arrive in lookup order. FPC reads the response backwards
  relative to that order. A literal takes precedence again when repeated,
  but a wildcard never promotes a directory already in the search list. }
procedure ResolveResponseDirectories(var APaths: TStringArray;
  const AEntries: TStringArray; var ACache: TWildcardExpansions);
var
  I, First: Integer;
  Entry, Candidate: string;
  Seen: TStringList;

  procedure Add(const APath: string; const AWildcard: Boolean);
  var
    Key: string;
  begin
    Key := ExcludeTrailingPathDelimiter(ExpandFileName(APath));
    if AWildcard and (Seen.IndexOf(Key) >= 0) then Exit;
    Seen.Add(Key);
    Append(APaths, APath);
  end;

begin
  I := 0;
  while (I < Length(AEntries)) and (Pos('*', AEntries[I]) = 0) do Inc(I);
  if I = Length(AEntries) then
  begin
    for Entry in AEntries do Append(APaths, Entry);
    Exit;
  end;
  First := Length(APaths);
  Seen := TStringList.Create;
  try
    {$IFNDEF MSWINDOWS}
    Seen.CaseSensitive := True;
    {$ENDIF}
    Seen.Sorted := True;
    Seen.Duplicates := dupIgnore;
    for I := High(AEntries) downto 0 do
    begin
      Entry := AEntries[I];
      if Pos('*', Entry) = 0 then Add(Entry, False)
      else for Candidate in WildcardMatches(ACache, Entry) do Add(Candidate, True);
    end;
    ReverseTail(APaths, First);
  finally
    Seen.Free;
  end;
end;

procedure AppendResponseDirectories(var APaths: TStringArray; const AEntries: TStringArray);
var
  Cache: TWildcardExpansions;
begin
  Cache := nil;
  ResolveResponseDirectories(APaths, AEntries, Cache);
end;

{ Implicit search entries follow the project's own paths. They are
  fallbacks for finding inputs, never new project unit roots. }
function DefaultDirectories(const AOptions, AFlags: array of string;
  var AUnverified: string): TStringArray;
var
  I, J, Position: Integer;
  Flag, Operand, Rest: string;
  Entries: TStringArray;
  Unbounded: Boolean;

  { An installation often ships paths for other targets, e.g.
    units/$fpctarget/$fpcsubarch-$fpcmemorymodel/rtl. An unknown
    segment cannot select a source when no such directory exists.
    Check again on each lookup. Otherwise defer to the compiler. }
  function MissingSegment(const APath: string): Boolean;
  var
    Pattern: string;
    At: Integer;
    Entry: TSearchRec;
  begin
    Result := False;
    At := Pos(UNKNOWN_SEARCH_SEGMENT, APath);
    if (At = 0) or (Pos(';', APath) > 0) or (Pos('$', APath) > 0)
      or (Pos('''', APath) > 0) or (Pos('*', Copy(APath, 1, At)) > 0) then Exit;
    while (At <= Length(APath)) and not (APath[At] in ['/', '\']) do Inc(At);
    Pattern := StringReplace(Copy(APath, 1, At - 1), UNKNOWN_SEARCH_SEGMENT, '*', [rfReplaceAll]);
    {$IFDEF UNIX}
    Pattern := StringReplace(Pattern, '\', '/', [rfReplaceAll]);
    {$ENDIF}
    Result := SysUtils.FindFirst(ResolveStoragePath(GetCurrentDir, Pattern), faAnyFile, Entry) <> 0;
    if not Result then SysUtils.FindClose(Entry);
  end;

begin
  Result := nil;
  Entries := nil;
  { Later FPC options take precedence. Keep that order before expanding
    any wildcards. }
  for I := High(AOptions) downto 0 do
  begin
    Flag := SearchFlag(AOptions[I]);
    if not MatchStr(Flag, AFlags) then Continue;
    Operand := Copy(AOptions[I], Length(Flag) + 1, MaxInt);
    if MissingSegment(Operand) then Continue;
    Unbounded := False;
    AppendSearchEntries(Operand, Flag = '-Fl', True, nil, Entries, Unbounded, True);
    if Unbounded then AUnverified := AOptions[I];
  end;
  for J := 0 to High(Entries) do
  begin
    { Expanding the path can erase a wildcard and a following parent
      segment. The compiler can still use it, but the cache cannot
      bound its inputs by the prefix before the wildcard. }
    for Position := 1 to Length(Entries[J]) do
      if Entries[J][Position] in ['*', '?'] then
      begin
        Rest := StringReplace(Copy(Entries[J], Position, MaxInt), '\', '/', [rfReplaceAll]);
        if Pos('/../', Rest + '/') > 0 then AUnverified := Entries[J];
        Break;
      end;
    { A leading "=" in -Fl means the sysroot. Without -XR it is empty. }
    if StartsStr('=', Entries[J]) then Delete(Entries[J], 1, 1);
    Entries[J] := ResolveStoragePath(GetCurrentDir, Entries[J]);
  end;
  AppendResponseDirectories(Result, Entries);
end;

{ This is the union of FPC's lists for each target (t_linux.pas and
  t_bsd.pas) and the usual defaults of GNU ld, ld64 and lld. Debian
  keeps the libraries of each target in a directory such as
  x86_64-linux-gnu. }
function SystemLibraryPaths(const APrefix: string): TStringArray;
{$IFDEF UNIX}
const
  Roots: array[0..9] of string = ('/lib', '/lib64', '/lib32', '/usr/lib', '/usr/lib64',
    '/usr/lib32', '/usr/local/lib', '/usr/local/lib64', '/usr/local/lib32', '/usr/X11R6/lib');
  Targets = '/*-linux-*';
var
  Root, Path: string;
  Entry: TSearchRec;
  Seen: TStringList;

  { /lib is often a link to /usr/lib. }
  procedure Add(const APath: string);
  begin
    if not SysUtils.DirectoryExists(APath) or (Seen.IndexOf(ResolvedRealPath(APath)) >= 0) then Exit;
    Seen.Add(ResolvedRealPath(APath));
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)] := APath;
  end;

begin
  Result := nil;
  Seen := TStringList.Create;
  try
    Seen.CaseSensitive := True;
    for Root in Roots do
    begin
      Path := APrefix + Root;
      Add(Path);
      if SysUtils.FindFirst(Path + Targets, faDirectory, Entry) = 0 then
      try
        repeat
          Add(Path + '/' + Entry.Name);
        until SysUtils.FindNext(Entry) <> 0;
      finally
        SysUtils.FindClose(Entry);
      end;
    end;
    { GNU ld also searches its own directories, such as
      /usr/x86_64-linux-gnu/lib. }
    if SysUtils.FindFirst(APrefix + '/usr' + Targets, faDirectory, Entry) = 0 then
    try
      repeat
        Add(APrefix + '/usr/' + Entry.Name + '/lib');
        Add(APrefix + '/usr/' + Entry.Name + '/lib64');
      until SysUtils.FindNext(Entry) <> 0;
    finally
      SysUtils.FindClose(Entry);
    end;
  finally
    Seen.Free;
  end;
end;
{$ELSE}
begin
  Result := nil;
end;
{$ENDIF}

function DefaultSourcePaths(const AOptions: TStringArray;
  out AUnits, AIncludes: TStringArray; out AUnverified: string): Boolean;
begin
  AUnverified := '';
  AUnits := DefaultDirectories(AOptions, ['-Fu'], AUnverified);
  AIncludes := DefaultDirectories(AOptions, ['-I', '-Fi'], AUnverified);
  Result := AUnverified = '';
end;

function DefaultLibraryPaths(const AOptions: TStringArray;
  out ALibraries: TStringArray; out AUnverified: string): Boolean;
begin
  AUnverified := '';
  ALibraries := DefaultDirectories(AOptions, ['-Fl'], AUnverified);
  Result := AUnverified = '';
end;

{ Collect possible imports across configuration branches. Both the
  original name and every candidate matter for cache freshness, even
  when an option alone can cause FPC to load a unit. }
function CollectCompilerImports(const AFiles: TLWPTOptionFiles; var AMacros: TLWPTUnitMacros;
  out AScopes, AAutoUnits: TStringArray; out AUnverified: string): Boolean;

  procedure AddNames(const AOption: string; const ASeparator: Char; var ANames: TStringArray);
  var
    First, I: Integer;
    Name: string;
  begin
    First := 4;
    for I := First to Length(AOption) + 1 do
      if (I > Length(AOption)) or (AOption[I] = ASeparator) then
      begin
        Name := Trim(Copy(AOption, First, I - First));
        if IsValidIdent(Name, True, True) then Append(ANames, Name)
        else AUnverified := AOption;
        First := I + 1;
      end;
  end;

  procedure ReadOptions(const AOptions: TStringArray);
  var
    Option: string;
  begin
    for Option in AOptions do
      if Copy(Option, 1, 3) = '-FN' then AddNames(Option, ';', AScopes)
      else if Copy(Option, 1, 3) = '-Fa' then AddNames(Option, ',', AAutoUnits)
      else if (Copy(Option, 1, 2) = '-d') and (Pos(':=', Option) > 0)
        and not RecordUnitMacro(Copy(Option, 3, MaxInt), AMacros) then
        AUnverified := Option;
  end;

begin
  AUnverified := '';
  AScopes := nil;
  AAutoUnits := nil;
  ReadOptions(AFiles.DefaultOptions);
  ReadOptions(AFiles.PotentialOptions);
  Result := AUnverified = '';
end;

{ FPC reads its own configuration first and then the arguments in order,
  a response file in place of its argument. An option that may be in an
  inactive branch leaves both readings possible. }
function InitialComments(const AArguments: array of string; const AFiles: TLWPTOptionFiles;
  const ASearch: TLWPTCompilerSearch): TLWPTPascalCommentMode;
var
  Chosen: Boolean;
  Argument, Option: string;
  ConfigIndex: Integer;

  procedure Choose(const AOption: string);
  begin
    if SameText(AOption, UNDEFINE_FPC_OPTION) then Result.FPCUnknown := True;
    PascalCommentOption(AOption, Result, @Chosen);
  end;

  procedure Consider(const AOptions: TStringArray);
  var
    Possible: string;
    Other: TLWPTPascalCommentMode;
  begin
    for Possible in AOptions do
    begin
      if SameText(Possible, UNDEFINE_FPC_OPTION) then Result.FPCUnknown := True;
      Other := Result;
      if PascalCommentOption(Possible, Other) then AllowCommentMode(Result, Other);
      Result.MultilineStrings := Result.MultilineStrings or Other.MultilineStrings;
    end;
  end;

begin
  Result := Default(TLWPTPascalCommentMode);
  Chosen := False;
  ConfigIndex := 0;
  for Argument in AArguments do
    if Copy(Argument, 1, 1) <> '@' then Choose(Argument)
    else if ConfigIndex < Length(ASearch.Configurations) then
    begin
      for Option in ASearch.Configurations[ConfigIndex].Lines do Choose(Option);
      Inc(ConfigIndex);
    end;
  if not Chosen then Consider(AFiles.DefaultOptions);
  if ASearch.Uncertain <> '' then Consider(AFiles.PotentialOptions);
end;

{ The fingerprint walker deliberately visits every potential include.
  Selection only follows the first matching file in the active search
  context, consuming the bytes that walker already captured. }
function CompilerSearch(const ARequest: TLWPTBuildRequest;
  const AArguments: array of string; const AFiles: TLWPTOptionFiles): TLWPTCompilerSearch;
var
  Search: TLWPTCompilerSearch;
  Response, Directories, ResponseUnits, ResponseIncludes: TStringArray;
  Expansions: TWildcardExpansions;
  Symbols: TStringList;
  ConfigIndex: Integer;

  procedure Uncertain(const AReason: string);
  begin
    if Search.Uncertain = '' then Search.Uncertain := AReason;
  end;

  procedure RecordExpansion(const AOption: string);
  var
    Flag, Operand, Path, Match: string;
    Paths: TStringArray;
    Unbounded: Boolean;
  begin
    if (Pos('$', AOption) = 0) and (Pos('*', AOption) = 0) then Exit;
    Flag := SearchFlag(AOption);
    if Flag = '' then Exit;
    Unbounded := False;
    Operand := ExpandedOption(ARequest, Copy(AOption, Length(Flag) + 1, MaxInt), Unbounded);
    if Pos('$', AOption) > 0 then Append(Search.ExpandedSearch, Flag + Operand);
    if (Pos('*', Operand) = 0) or
      ((Flag <> '-Fu') and (Flag <> '-Fi') and (Flag <> '-I')) then Exit;
    { The directory digest sorts entries. Also bind native iteration
      order when only the compiler knows whether a branch is active. }
    Paths := nil;
    AppendSearchEntries(Operand, False, True, nil, Paths, Unbounded, True);
    for Path in Paths do
      if Pos('*', Path) > 0 then
        for Match in WildcardMatches(Expansions, Path) do
          Append(Search.ExpandedSearch, 'wildcard:' + Flag
            + ProjectRelativePath(GetCurrentDir, ExpandFileName(Match)));
  end;

  procedure AddOption(const AOption: string; const AResponse: Boolean);
  var
    Flag, Path, Operand: string;
    Paths: TStringArray;
    Unbounded: Boolean;

    procedure AddDirectory(var APaths, AEntries: TStringArray);
    var
      Match: string;
    begin
      if AResponse then Append(AEntries, Path)
      else if Pos('*', Path) = 0 then Append(APaths, Path)
      else for Match in WildcardMatches(Expansions, Path) do Append(APaths, Match);
    end;

  begin
    if (Copy(AOption, 1, 3) = '-FN') or (Copy(AOption, 1, 3) = '-Fa') then
      Search.Unsupported := 'compiler unit namespace or alias';
    Flag := SearchFlag(AOption);
    if (Flag <> '-Fu') and (Flag <> '-Fi') and (Flag <> '-I')
      and (Flag <> '-Fo') and (Flag <> '-Fl') then Exit;
    Paths := nil;
    Unbounded := False;
    Operand := ExpandedOption(ARequest, Copy(AOption, Length(Flag) + 1, MaxInt), Unbounded);
    if (Flag = '-Fo') or (Flag = '-Fl') then
    begin
      AppendSearchEntries(Operand, Flag = '-Fl', False, nil, Paths, Unbounded);
      if Unbounded or (Pos('=', Operand) > 0) then
        Search.DynamicLink := True
      else
        for Path in Paths do Append(Search.LinkPaths, Path);
      Exit;
    end;
    AppendSearchEntries(Operand, False, True, nil, Paths, Unbounded, True);
    if Unbounded then
    begin
      if Flag = '-Fu' then Search.DynamicUnit := AOption
      else Search.DynamicInclude := AOption;
    end;
    for Path in Paths do
    begin
      { An empty expansion can be a removed directory. Retain the
        prefix independently of the currently visible matches. }
      if Pos('*', Path) > 0 then
        Append(Search.WildcardRoots, ExtractFilePath(Copy(Path, 1, Pos('*', Path))));
      if PathContains(UnitViewRoot, Path) then Search.Installed := True
      else if Flag = '-Fu' then AddDirectory(Search.UnitPaths, ResponseUnits)
      else AddDirectory(Search.IncludePaths, ResponseIncludes);
    end;
  end;

  procedure Define(const AName: string; const AValue: Boolean);
  begin
    if AName <> '' then Symbols.Values[UpperCase(AName)] := IntToStr(Ord(AValue));
  end;

  procedure CommandSymbol(const AOption: string);
  var
    Name: string;
  begin
    if (Copy(AOption, 1, 2) <> '-d') and (Copy(AOption, 1, 2) <> '-u') then Exit;
    Name := Copy(AOption, 3, MaxInt);
    if Pos(':=', Name) > 0 then SetLength(Name, Pos(':=', Name) - 1);
    Define(Name, AOption[2] = 'd');
  end;

  function DefinedSymbol(const AName: string): Boolean;
  var
    Value: string;
  begin
    Value := Symbols.Values[UpperCase(AName)];
    if Value = '' then Uncertain('conditional symbol "' + AName + '"');
    Result := Value = '1';
  end;

  function FindFile(const AName: string): Integer;
  var
    Candidate: string;
    I: Integer;
  begin
    for Candidate in ConfigurationCandidates(Directories, AName) do
      for I := 0 to High(AFiles.Names) do
        if SameFileName(ExpandFileName(AFiles.Names[I]),
          ExpandFileName(Candidate)) and (AFiles.States[I] <> 'missing') then
          Exit(I);
    Result := -1;
  end;

  procedure ReadConfiguration(const AName: string; const ADepth: Integer);
  var
    Lines: TStringList;
    FileIndex, I, Level: Integer;
    Generated: Boolean;
    Line, Directive, Operand: string;
    Skip: array[0..MAXIMUM_OPTION_FILE_DEPTH] of Boolean;
    Unbounded: Boolean;
  begin
    if ADepth >= MAXIMUM_OPTION_FILE_DEPTH then
    begin
      Uncertain('configuration nesting at "' + AName + '"');
      Exit;
    end;
    FileIndex := FindFile(AName);
    if FileIndex < 0 then
    begin
      if ADepth > 0 then Search.DynamicUnit := '#INCLUDE ' + AName;
      Uncertain('configuration file "' + AName + '"');
      Exit;
    end;
    if (AFiles.States[FileIndex] = '') and (Search.Unreadable = '') then
      Search.Unreadable := AFiles.Names[FileIndex];
    Lines := TStringList.Create;
    try
      Lines.Text := AFiles.Contents[FileIndex];
      Generated := GeneratedSearchPaths(Lines);
      Level := 0;
      Skip[0] := False;
      for I := 0 to Lines.Count - 1 do
      begin
        Line := WithoutSeparators(Lines[I]);
        if (Line = '') or (Line[1] = ';') then Continue;
        if Line[1] = '#' then
        begin
          SplitConfigurationDirective(Line, Directive, Operand);
          if (Directive = 'IFDEF') or (Directive = 'IFNDEF') then
          begin
            if Level >= High(Skip) then
              raise EManifestError.CreateFmt('too many nested conditions in "%s"', [AName]);
            Inc(Level);
            Skip[Level] := Skip[Level - 1] or
              (DefinedSymbol(Operand) = (Directive = 'IFNDEF'));
            Continue;
          end;
          if Directive = 'ELSE' then
          begin
            if Level > 0 then Skip[Level] := Skip[Level - 1] or not Skip[Level]
            else Uncertain(Line);
            Continue;
          end;
          if Directive = 'ENDIF' then
          begin
            if Level > 0 then Dec(Level) else Uncertain(Line);
            Continue;
          end;
          if Directive = 'SECTION' then
          begin
            Skip[0] := not SameText(Operand, 'COMMON') and not DefinedSymbol(Operand);
            Continue;
          end;
          if Skip[Level] then Continue;
          if Directive = 'DEFINE' then Define(Operand, True);
          if Directive = 'UNDEF' then Define(Operand, False);
          if (Directive = 'INCLUDE') or (Directive = 'CFGDIR') then
          begin
            Unbounded := False;
            Operand := ExpandedOption(ARequest, Operand, Unbounded);
            if Directive = 'INCLUDE' then ReadConfiguration(Operand, ADepth + 1)
            else AppendConfigurationPaths(GetCurrentDir, Operand, Directories, Unbounded);
            if Unbounded then Search.DynamicUnit := Line;
            Continue;
          end;
        end;
        if Skip[Level] then Continue;
        if Line[1] = '-' then CommandSymbol(Line);
        if Generated and (Line[1] = '-') then
          Append(Search.Configurations[ConfigIndex].GeneratedPaths, Line);
        Append(Search.Configurations[ConfigIndex].Lines, Line);
        Append(Response, Line);
      end;
      if Level <> 0 then Uncertain('unclosed conditional in "' + AName + '"');
    finally
      Lines.Free;
    end;
  end;

var
  Argument, OS, CPU: string;
  I: Integer;
  Platform: TLWPTUnitQualifier;
begin
  Search := Default(TLWPTCompilerSearch);
  { Keep every possibly active search operand before filtering or
    deduplicating. A command can supply defines that LWPT never sees. }
  Expansions := nil;
  for Argument in AFiles.PotentialOptions do RecordExpansion(Argument);
  ResponseUnits := nil;
  ResponseIncludes := nil;
  Response := nil;
  Directories := nil;
  for Argument in AArguments do AddOption(Argument, False);
  if Length(AFiles.Names) = 0 then
  begin
    Search.Comments := InitialComments(AArguments, AFiles, Search);
    Exit(Search);
  end;
  Symbols := TStringList.Create;
  try
    OS := LowerCase(FPCOperatingSystemName(ARequest.Target));
    CPU := Processor(ARequest);
    Platform := UnitQualifierForOS(OS);
    Define('FPC', True);
    Define('WINDOWS', Platform = uqWindows);
    Define('UNIX', Platform in [uqUnix, uqDarwin]);
    Define('DARWIN', Platform = uqDarwin);
    Define('LINUX', OS = 'linux');
    Define('WIN32', OS = 'win32');
    Define('WIN64', OS = 'win64');
    Define(OS, True);
    Define('CPU' + CPU, True);
    Define('CPU64', (CPU = 'aarch64') or (CPU = 'x86_64'));
    Define('CPU32', (CPU = 'arm') or (CPU = 'i386'));
    for Argument in AArguments do CommandSymbol(Argument);
    for Argument in AArguments do
    begin
      if (Length(Argument) < 2) or (Argument[1] <> '@') then Continue;
      ConfigIndex := Length(Search.Configurations);
      SetLength(Search.Configurations, ConfigIndex + 1);
      Search.Configurations[ConfigIndex].Name := Copy(Argument, 2, MaxInt);
      ReadConfiguration(Search.Configurations[ConfigIndex].Name, 0);
    end;
    for I := High(Response) downto 0 do AddOption(Response[I], True);
    ResolveResponseDirectories(Search.UnitPaths, ResponseUnits, Expansions);
    ResolveResponseDirectories(Search.IncludePaths, ResponseIncludes, Expansions);
  finally
    Symbols.Free;
  end;
  Search.Comments := InitialComments(AArguments, AFiles, Search);
  Result := Search;
end;

end.

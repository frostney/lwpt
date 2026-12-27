{ LWPT.ToolProcess — per-invocation storage for an InstantFPC command.
  InstantFPC names its cached source and executable after the script's
  basename. Two unrelated projects can otherwise run each other's program. }
unit LWPT.ToolProcess;

{$I Shared.inc}
{$J-}

interface

uses
  Process,

  LWPT.ProcessTree;

type
  TLWPTToolProcess = class(TLWPTProcess)
  private
    FCachePath: string;
    FInstantFPC: Boolean;
    FPrepared: Boolean;
    FSessionRoot: string;
    function ScriptName(out AScriptIndex: Integer): string;
    {$IFDEF MSWINDOWS}
    procedure PutScriptFirst(const AScriptIndex: Integer);
    {$ENDIF}
  public
    procedure PrepareBeforeSpawn; override;
    procedure Execute; override;
    destructor Destroy; override;
    property SessionRoot: string read FSessionRoot write FSessionRoot;
    property InstantFPC: Boolean read FInstantFPC write FInstantFPC;
  end;

function IsInstantFPCCommand(const ACommand: string): Boolean;
function InstantFPCScriptLabel(const ACommand, AFirst: string): string;

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  SysUtils,

  LWPT.BuildSession,
  LWPT.CacheTrust,
  LWPT.Core;

function IsInstantFPCName(const AName: string): Boolean;
begin
  {$IFDEF MSWINDOWS}
  Result := SameText(AName, 'instantfpc') or SameText(AName, 'instantfpc.exe');
  {$ELSE}
  Result := AName = 'instantfpc';
  {$ENDIF}
end;

function IsInstantFPCCommand(const ACommand: string): Boolean;
var
  Name: string;
  {$IFDEF UNIX}
  Selected: string;
  {$ENDIF}
begin
  Name := ExtractFileName(ACommand);
  Result := IsInstantFPCName(Name);
  {$IFDEF UNIX}
  if Result or not SameText(Name, 'instantfpc') then Exit;
  { Preserve a distinct mixed-case executable on a case-sensitive volume. }
  Selected := ACommand;
  { TProcess checks its own working directory first, before changing
    to CurrentDirectory in the child. Match that order for both forms. }
  if not FileExists(Selected) then
    Selected := ExeSearch(ACommand, GetEnvironmentVariable('PATH'));
  if Selected <> '' then
    Result := PathsReferToSameObject(Selected,
      ExtractFilePath(Selected) + 'instantfpc');
  {$ENDIF}
end;

function NextArgumentPart(var AArgument: string;
  const AFirst: Boolean): string;
var
  Separator: Integer;
begin
  Separator := 0;
  if AFirst then Separator := Pos(' ', AArgument);
  if Separator = 0 then Separator := Length(AArgument) + 1;
  Result := Copy(AArgument, 1, Separator - 1);
  Delete(AArgument, 1, Separator);
end;

function InstantFPCScriptLabel(const ACommand, AFirst: string): string;
var
  Remaining, Part: string;
  i: Integer;
begin
  Result := '';
  { A listing must not resolve an executable or display script arguments.
    Suppress ambiguous first arguments, including shebang syntax. }
  if not IsInstantFPCName(ExtractFileName(ACommand)) then Exit;
  Remaining := AFirst;
  Part := NextArgumentPart(Remaining, True);
  if (Part = '') or (Part <> AFirst) or (Part[1] = '-') then Exit;
  for i := 1 to Length(Part) do
    if Part[i] in [#0..#31, '"', #39] then Exit;
  if SameText(ExtractFileExt(Part), '.pas') or
     SameText(ExtractFileExt(Part), '.pp') then Result := ExtractFileName(Part);
end;

{ AScriptIndex is the parameter that holds the script, or -1 without a named
  one. }
function TLWPTToolProcess.ScriptName(out AScriptIndex: Integer): string;
var
  Index: Integer;
  {$IFDEF MSWINDOWS}
  CharacterIndex: Integer;
  {$ENDIF}
  Argument, Part: string;
begin
  Result := '';
  AScriptIndex := -1;
  { InstantFPC 3.2.2 splits the first parameter at spaces (shebang syntax)
    and stops interpreting options at the script or --. The script owns
    all further arguments. }
  for Index := 0 to Parameters.Count - 1 do
  begin
    Argument := Parameters[Index];
    {$IFDEF MSWINDOWS}
    { Windows strips embedded quoting when forming ParamStr. A quoted
      cache option must not become a script boundary in our parser. }
    { FPC also treats unquoted control characters as argument separators. }
    for CharacterIndex := 1 to Length(Argument) do
      if Argument[CharacterIndex] < ' ' then
        raise ELWPTError.Create('remove control characters from InstantFPC '
          + 'options and the script path.');
    if Pos('"', Argument) <> 0 then
      raise ELWPTError.Create('remove literal quotes from InstantFPC options '
        + 'and the script path. Pass each as one argument.');
    {$ENDIF}
    while Argument <> '' do
    begin
      Part := NextArgumentPart(Argument, Index = 0);
      if Part = '' then Continue;
      if Part = '--' then Exit;
      if Part[1] <> '-' then
      begin
        AScriptIndex := Index;
        Exit(ExtractFileName(Part));
      end;
      if Copy(Part, 1, Length('--set-cache=')) = '--set-cache=' then
        raise ELWPTError.Create(
          'remove --set-cache from the InstantFPC command. '
          + PROGRAM_NAME + ' supplies a private cache for each invocation.');
    end;
  end;
end;

{$IFDEF MSWINDOWS}
{ On Windows, InstantFPC drops only its first parameter before it starts the
  script, where on Unix it steps over every option. The script would get the
  options after the first one and its own path. So the script goes first, and
  the compiler's options into INSTANTFPCOPTIONS, which InstantFPC puts before
  those of its command line.

  InstantFPC's own options stay in front of the script, in the first parameter,
  which it splits at spaces. That one starts with a space: after one that
  starts with '-', InstantFPC would pass the script's arguments that do on to
  the compiler. }
procedure TLWPTToolProcess.PutScriptFirst(const AScriptIndex: Integer);
const
  OPTIONS_VARIABLE = 'INSTANTFPCOPTIONS';
var
  Argument, CompilerOptions, OwnOptions, Part: string;
  Index: Integer;

  procedure RequireNoSpace(const AArgument: string);
  begin
    if Pos(' ', AArgument) > 0 then
      raise ELWPTError.CreateFmt('remove the space from "%s". On Windows, '
        + 'an option of InstantFPC itself and the path of a script after '
        + 'options cannot contain one.', [AArgument]);
  end;

begin
  { The first parameter holds the script, options before it included, as a
    shebang line does. }
  if AScriptIndex < 1 then Exit;

  CompilerOptions := '';
  OwnOptions := '';
  for Index := 0 to AScriptIndex - 1 do
  begin
    Argument := Parameters[Index];
    while Argument <> '' do
    begin
      Part := NextArgumentPart(Argument, Index = 0);
      if Part = '' then Continue;
      if (Copy(Part, 1, 2) = '--') or (Part = '-v') or (Part = '-h') then
      begin
        RequireNoSpace(Part);
        OwnOptions := OwnOptions + ' ' + Part;
      end
      else if Pos(' ', Part) > 0 then
        CompilerOptions := CompilerOptions + ' "' + Part + '"'
      else
        CompilerOptions := CompilerOptions + ' ' + Part;
    end;
  end;
  RequireNoSpace(Parameters[AScriptIndex]);

  if OwnOptions <> '' then
    Parameters[AScriptIndex] := OwnOptions + ' ' + Parameters[AScriptIndex];
  for Index := AScriptIndex - 1 downto 0 do Parameters.Delete(Index);
  if CompilerOptions <> '' then
    SetProcessEnvironmentEntry(Environment, OPTIONS_VARIABLE,
      Trim(ProcessEnvironmentEntry(Environment, OPTIONS_VARIABLE)
      + CompilerOptions));
end;
{$ENDIF}

procedure TLWPTToolProcess.PrepareBeforeSpawn;
const
  { InstantFPC nests compiler output below __tmp<PID>. Include space
    for a 32-bit PID, both separators and the executable extension. }
  StagingOverhead = Length('/__tmp4294967295/.exe');
  MinimumFileName = Length('link4294967295.res');
var
  Candidate, Parent, Script: string;
  FileLength, ScriptIndex: Integer;
begin
  if FPrepared then Exit;
  if FInstantFPC or IsInstantFPCCommand(Executable) then
  begin
    { Reserve the directory, and only take ownership after creation. Do
      this at launch, after the scheduler has prepared the environment
      and only on cache misses that actually start a process. }
    Script := ScriptName(ScriptIndex);
    Parent := FSessionRoot;
    if Parent = '' then Parent := TrustedTemporaryParent(GetTempDir(False));
    Candidate := MakeTmpPath(Parent, 'ifpc');
    FileLength := Length(Script);
    if FileLength < MinimumFileName then FileLength := MinimumFileName;
    if Length(Candidate) + StagingOverhead + FileLength > COMPILER_PATH_LIMIT then
      raise ELWPTError.CreateFmt('InstantFPC staging below "%s" would exceed '
        + 'the %d-character compiler limit. Use a shorter temporary directory '
        + 'or set %s to a shorter path for builds and tests.',
        [Parent, COMPILER_PATH_LIMIT, BUILD_SESSION_DIR_ENV]);
    {$IFDEF UNIX}
    if FpMkDir(PChar(Candidate), &700) <> 0 then
    {$ELSE}
    if not CreateDir(Candidate) then
    {$ENDIF}
      raise ELWPTError.CreateFmt('cannot reserve InstantFPC cache "%s"', [Candidate]);
    FCachePath := Candidate;
    if Environment.Count = 0 then AppendProcessEnvironment(Environment);
    SetProcessEnvironmentEntry(Environment, 'INSTANTFPCCACHE', FCachePath);
    {$IFDEF MSWINDOWS}
    PutScriptFirst(ScriptIndex);
    {$ENDIF}
  end;
  FPrepared := True;
end;

procedure TLWPTToolProcess.Execute;
begin
  PrepareBeforeSpawn;
  inherited Execute;
end;

destructor TLWPTToolProcess.Destroy;
begin
  try
    if FCachePath <> '' then
      try
        WipeDir(FCachePath);
      except
        on E: Exception do
          WriteLn(ErrOutput, 'warning: could not remove InstantFPC cache "',
            FCachePath, '": ', E.Message);
      end;
  finally
    inherited Destroy;
  end;
end;

end.

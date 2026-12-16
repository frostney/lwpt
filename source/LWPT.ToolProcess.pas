{ LWPT.ToolProcess — per-invocation storage for an InstantFPC command.
  InstantFPC names its cached source and executable after the script's
  basename. Two unrelated projects can otherwise run each other's program. }
unit LWPT.ToolProcess;

{$I Shared.inc}
{$J-}

interface

uses
  Process;

type
  TLWPTToolProcess = class(TProcess)
  private
    FCachePath: string;
    FInstantFPC: Boolean;
    FSessionRoot: string;
    function ScriptName: string;
  public
    procedure Execute; override;
    destructor Destroy; override;
    property SessionRoot: string read FSessionRoot write FSessionRoot;
    property InstantFPC: Boolean read FInstantFPC write FInstantFPC;
  end;

function IsInstantFPCCommand(const ACommand: string): Boolean;

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  SysUtils,

  LWPT.BuildSession,
  LWPT.CacheTrust,
  LWPT.Core,
  LWPT.ProcessTree;

function IsInstantFPCCommand(const ACommand: string): Boolean;
var
  Name: string;
  {$IFDEF UNIX}
  Selected: string;
  {$ENDIF}
begin
  Name := ExtractFileName(ACommand);
  {$IFDEF MSWINDOWS}
  Result := SameText(Name, 'instantfpc') or SameText(Name, 'instantfpc.exe');
  {$ELSE}
  if Name = 'instantfpc' then Exit(True);
  Result := False;
  if not SameText(Name, 'instantfpc') then Exit;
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

function TLWPTToolProcess.ScriptName: string;
var
  Index, Separator: Integer;
  {$IFDEF MSWINDOWS}
  CharacterIndex: Integer;
  {$ENDIF}
  Argument, Part: string;
begin
  Result := '';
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
      Separator := 0;
      if Index = 0 then Separator := Pos(' ', Argument);
      if Separator = 0 then Separator := Length(Argument) + 1;
      Part := Copy(Argument, 1, Separator - 1);
      Delete(Argument, 1, Separator);
      if Part = '' then Continue;
      if Part = '--' then Exit;
      if Part[1] <> '-' then Exit(ExtractFileName(Part));
      if Copy(Part, 1, Length('--set-cache=')) = '--set-cache=' then
        raise ELWPTError.Create(
          'remove --set-cache from the InstantFPC command. '
          + PROGRAM_NAME + ' supplies a private cache for each invocation.');
    end;
  end;
end;

procedure TLWPTToolProcess.Execute;
const
  { InstantFPC nests compiler output below __tmp<PID>. Include space
    for a 32-bit PID, both separators and the executable extension. }
  StagingOverhead = Length('/__tmp4294967295/.exe');
  MinimumFileName = Length('link4294967295.res');
var
  Candidate, Parent, Script: string;
  FileLength: Integer;
begin
  if FInstantFPC or IsInstantFPCCommand(Executable) then
  begin
    { Reserve the directory, and only take ownership after creation. Do
      this at launch, after the scheduler has prepared the environment
      and only on cache misses that actually start a process. }
    Script := ScriptName;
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
  end;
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

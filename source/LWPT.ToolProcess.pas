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
    procedure CheckCacheOptions;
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

  LWPT.CacheTrust,
  LWPT.Core,
  LWPT.ProcessTree;

function IsInstantFPCCommand(const ACommand: string): Boolean;
begin
  {$IFDEF MSWINDOWS}
  Result := SameText(ACommand, 'instantfpc') or SameText(ACommand, 'instantfpc.exe');
  {$ELSE}
  Result := ACommand = 'instantfpc';
  {$ENDIF}
end;

procedure TLWPTToolProcess.CheckCacheOptions;
var
  Index, Separator: Integer;
  Argument, Part: string;
begin
  { InstantFPC 3.2.2 splits the first parameter at spaces (shebang syntax)
    and stops interpreting options at the script or --. The script owns
    all further arguments. }
  for Index := 0 to Parameters.Count - 1 do
  begin
    Argument := Parameters[Index];
    while Argument <> '' do
    begin
      Separator := 0;
      if Index = 0 then Separator := Pos(' ', Argument);
      if Separator = 0 then Separator := Length(Argument) + 1;
      Part := Copy(Argument, 1, Separator - 1);
      Delete(Argument, 1, Separator);
      if Part = '' then Continue;
      if (Part = '--') or (Part[1] <> '-') then Exit;
      if Copy(Part, 1, Length('--set-cache=')) = '--set-cache=' then
        raise ELWPTError.Create(
          'remove --set-cache from the InstantFPC command. '
          + PROGRAM_NAME + ' supplies a private cache for each invocation.');
    end;
  end;
end;

procedure TLWPTToolProcess.Execute;
var
  Candidate, Parent: string;
begin
  if FInstantFPC or IsInstantFPCCommand(ExtractFileName(Executable)) then
  begin
    { Reserve the directory, and only take ownership after creation. Do
      this at launch, after the scheduler has prepared the environment
      and only on cache misses that actually start a process. }
    CheckCacheOptions;
    Parent := FSessionRoot;
    if Parent = '' then Parent := TrustedTemporaryParent(GetTempDir(False));
    Candidate := MakeTmpPath(Parent, 'ifpc');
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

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
  public
    procedure Execute; override;
    destructor Destroy; override;
    property InstantFPC: Boolean read FInstantFPC write FInstantFPC;
  end;

function IsInstantFPCCommand(const ACommand: string): Boolean;

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  SysUtils,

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

procedure TLWPTToolProcess.Execute;
var
  Candidate: string;
begin
  if FInstantFPC or IsInstantFPCCommand(ExtractFileName(Executable)) then
  begin
    { Reserve the directory, and only take ownership after creation. Do
      this at launch, after the scheduler has prepared the environment
      and only on cache misses that actually start a process. }
    Candidate := MakeTmpPath(ExpandFileName(GetTempDir(False)), 'ifpc');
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
    if FCachePath <> '' then WipeDir(FCachePath);
  finally
    inherited Destroy;
  end;
end;

end.

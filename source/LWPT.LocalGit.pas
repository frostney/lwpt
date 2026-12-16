{ LWPT.LocalGit — bounded reads of the caller's local project history. }
unit LWPT.LocalGit;

{$I Shared.inc}
{$J-}

interface

function LocalGit(const AArguments: array of string; out AOutput: string;
  const AHistoryDeadline: QWord = 0): Boolean;
function GitObjectID(const AValue: string): Boolean;
function GitRevision(const ARoot, ARef: string; out ASHA: string): Boolean;

implementation

uses
  Process,
  SysUtils,

  LWPT.Core,
  LWPT.ProcessRunner;

const
  GitTimeoutMilliseconds = 30000;
  HistoryBatchTimeoutMilliseconds = 3000;
  HistoryBatchOutputBytes = 4 * 1024 * 1024;

function GitObjectID(const AValue: string): Boolean;
var
  C: Char;
begin
  Result := False;
  if not (Length(AValue) in [40, 64]) then Exit;
  for C in AValue do
    if not (C in ['0'..'9', 'a'..'f']) then Exit;
  Result := True;
end;

function GitRevision(const ARoot, ARef: string; out ASHA: string): Boolean;
begin
  Result := False;
  if (ARef = '') or (ARef[1] = '-') then Exit;
  if not LocalGit(['-C', ARoot, 'rev-parse', '--verify', '--end-of-options',
    ARef + '^{commit}'], ASHA) then Exit;
  ASHA := Trim(ASHA);
  Result := GitObjectID(ASHA);
end;

function LocalGit(const AArguments: array of string; out AOutput: string;
  const AHistoryDeadline: QWord): Boolean;
var
  Argument: string;
  Options: TLWPTProcessRunOptions;
  Child: TProcess;
  Runner: TLWPTDuplexProcessRunner;
  StandardError: string;
  NowTick: QWord;
begin
  AOutput := '';
  Result := False;
  Child := TProcess.Create(nil);
  Runner := nil;
  try
    Child.Executable := 'git';
    if AHistoryDeadline <> 0 then
    begin
      { Limit pack mappings and cached deltas while scanning many
        unrelated objects. Never change the repository configuration. }
      Child.Parameters.Add('-c');
      Child.Parameters.Add('core.deltaBaseCacheLimit=2m');
      Child.Parameters.Add('-c');
      Child.Parameters.Add('core.packedGitLimit=4m');
      Child.Parameters.Add('-c');
      Child.Parameters.Add('core.packedGitWindowSize=1m');
    end;
    for Argument in AArguments do Child.Parameters.Add(Argument);
    AppendProcessEnvironment(Child.Environment);
    Child.Environment.Values['GIT_OPTIONAL_LOCKS'] := '0';
    Child.Environment.Values['GIT_NO_LAZY_FETCH'] := '1';
    Child.Environment.Values['GIT_TERMINAL_PROMPT'] := '0';
    Child.Environment.Values['GIT_ALLOW_PROTOCOL'] := 'none';
    Options := DefaultProcessRunOptions('local Git query');
    Options.TimeoutMilliseconds := GitTimeoutMilliseconds;
    Options.SeparateStandardError := True;
    { Large optional scans should promptly yield to the ordinary query. }
    if AHistoryDeadline <> 0 then
    begin
      NowTick := GetTickCount64;
      if NowTick >= AHistoryDeadline then Exit;
      Options.TimeoutMilliseconds := AHistoryDeadline - NowTick;
      if Options.TimeoutMilliseconds > HistoryBatchTimeoutMilliseconds then
        Options.TimeoutMilliseconds := HistoryBatchTimeoutMilliseconds;
      Options.MaximumStandardOutputBytes := HistoryBatchOutputBytes;
    end;
    Runner := TLWPTDuplexProcessRunner.Create(Child);
    try
      Result := Runner.Run('', Options, AOutput, StandardError) = 0;
      if AHistoryDeadline <> 0 then Result := Result and (StandardError = '')
        and (QWord(Length(AOutput)) < Options.MaximumStandardOutputBytes);
    except
      on E: Exception do AOutput := '';
    end;
  finally
    Runner.Free;
    Child.Free;
  end;
end;

end.

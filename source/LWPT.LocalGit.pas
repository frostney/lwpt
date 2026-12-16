{ LWPT.LocalGit — bounded reads of the caller's local project history. }
unit LWPT.LocalGit;

{$I Shared.inc}
{$J-}

interface

function LocalGit(const AArguments: array of string; out AOutput: string): Boolean;

implementation

uses
  Process,
  SysUtils,

  LWPT.Core,
  LWPT.ProcessRunner;

const
  GitTimeoutMilliseconds = 30000;

function LocalGit(const AArguments: array of string; out AOutput: string): Boolean;
var
  Argument: string;
  Options: TLWPTProcessRunOptions;
  Child: TProcess;
  Runner: TLWPTDuplexProcessRunner;
  StandardError: string;
begin
  AOutput := '';
  Result := False;
  Child := TProcess.Create(nil);
  Runner := nil;
  try
    Child.Executable := 'git';
    for Argument in AArguments do Child.Parameters.Add(Argument);
    AppendProcessEnvironment(Child.Environment);
    Child.Environment.Values['GIT_OPTIONAL_LOCKS'] := '0';
    Child.Environment.Values['GIT_NO_LAZY_FETCH'] := '1';
    Child.Environment.Values['GIT_TERMINAL_PROMPT'] := '0';
    Child.Environment.Values['GIT_ALLOW_PROTOCOL'] := 'none';
    Options := DefaultProcessRunOptions('local Git query');
    Options.TimeoutMilliseconds := GitTimeoutMilliseconds;
    Options.SeparateStandardError := True;
    Runner := TLWPTDuplexProcessRunner.Create(Child);
    try
      Result := Runner.Run('', Options, AOutput, StandardError) = 0;
    except
      on E: Exception do AOutput := '';
    end;
  finally
    Runner.Free;
    Child.Free;
  end;
end;

end.

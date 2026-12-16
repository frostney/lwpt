{ LWPT.ProgramProcess — launch a published executable with its own argv. }
unit LWPT.ProgramProcess;

{$I Shared.inc}
{$J-}

interface

uses
  Process;

type
  TLWPTProgramProcess = class(TProcess)
  {$IFDEF UNIX}
  private
    FArguments, FVariables: array of PChar;
    FStorage: array of string;
    FPreviousFork: TProcessForkEvent;
    FEmpty: Char;
    procedure StartProgram(ASender: TObject);
  {$ENDIF}
  public
    procedure Execute; override;
  end;

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  SysUtils;

{$IFDEF UNIX}
{$if not declared(FD_CLOEXEC)}
const
  FD_CLOEXEC = 1;
{$endif}

procedure TLWPTProgramProcess.StartProgram(ASender: TObject);
const
  Failure = 'could not execute the published program'#10;
begin
  { TProcess has already set up the working directory and pipes. Preserve
    the tree runner's group and acknowledgement setup. Nothing after fork
    may allocate or take a lock. }
  if Assigned(FPreviousFork) then FPreviousFork(ASender);
  if Length(FVariables) = 0 then
    FpExecV(FArguments[0], @FArguments[0])
  else
    FpExecVE(FArguments[0], @FArguments[0], @FVariables[0]);
  FpWrite(StdErrorHandle, Failure[1], Length(Failure));
  FpExit(127);
end;

procedure TLWPTProgramProcess.Execute;
var
  i, Count: Integer;
  Ready: TFilDes;
  Unused: Byte;
begin
  { FPC 3.2.2 builds argv with StrNew, which returns nil for an empty
    string. That truncates argv before every argument that follows it.
    Hold all bytes in the parent, with a non-nil empty argument. }
  Count := Parameters.Count + 1;
  SetLength(FStorage, Count + Environment.Count);
  SetLength(FArguments, Count + 1);
  FStorage[0] := Executable;
  FArguments[0] := PChar(FStorage[0]);
  for i := 1 to Count - 1 do
  begin
    FStorage[i] := Parameters[i - 1];
    if FStorage[i] = '' then FArguments[i] := @FEmpty
    else FArguments[i] := PChar(FStorage[i]);
  end;
  Parameters.Clear;
  if Environment.Count > 0 then
  begin
    SetLength(FVariables, Environment.Count + 1);
    for i := 0 to Environment.Count - 1 do
    begin
      FStorage[Count + i] := Environment[i];
      FVariables[i] := PChar(FStorage[Count + i]);
    end;
  end;

  { A fork alone cannot release the publication locks. The child's copy
    of this write end closes at exec or on failure. Both spawn paths
    already hold the process-handle setup guard. }
  if FpPipe(Ready) <> 0 then RaiseLastOSError;
  try
    try
      if (FpFcntl(Ready[0], F_SetFD, FD_CLOEXEC) < 0)
         or (FpFcntl(Ready[1], F_SetFD, FD_CLOEXEC) < 0) then RaiseLastOSError;
      FPreviousFork := OnForkEvent;
      OnForkEvent := StartProgram;
      try
        inherited Execute;
      finally
        OnForkEvent := FPreviousFork;
      end;
    finally
      FpClose(Ready[1]);
    end;
    while FpRead(Ready[0], Unused, 1) < 0 do
      if FpGetErrno <> ESysEINTR then RaiseLastOSError;
  finally
    FpClose(Ready[0]);
  end;
end;
{$ENDIF}
{$IFDEF MSWINDOWS}
procedure TLWPTProgramProcess.Execute;
var
  i, j: Integer;
  Argument: string;
begin
  { TProcess only quotes a parameter containing a space. The FPC startup
    reader also splits on tabs and skips unquoted empty parameters. }
  for i := 0 to Parameters.Count - 1 do
  begin
    Argument := Parameters[i];
    if Argument = '' then Parameters[i] := '""'
    else
      for j := 1 to Length(Argument) do
        if Argument[j] < ' ' then
        begin
          Parameters[i] := '"' + Argument + '"';
          Break;
        end;
  end;
  inherited Execute;
end;
{$ENDIF}

end.

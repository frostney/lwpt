{ Finds the file behind a compiler command and tells the programs of FPC
  itself from a wrapper that starts them. }
unit LWPT.CompilerExecutable;

{$I Shared.inc}
{$J-}

interface

type
  { cxOther is a wrapper, another compiler or a file that LWPT cannot read. }
  TLWPTCompilerExecutable = (cxOther, cxFPCDriver, cxFPCCompiler);

{ The absolute path of the file that ACommand starts, or an empty string. }
function ResolveCompilerExecutable(const ACommand: string): string;
{ Reads the resolved file. A script is always cxOther. The answer holds
  while the file keeps its size and time. Threads can call this. }
function CompilerExecutableKind(const AExecutable: string): TLWPTCompilerExecutable;

implementation

uses
  Classes,
  SysUtils,

  LWPT.Core;

const
  { Constant texts of the ppc* compilers, from errore.msg, and of the fpc
    driver, from fpc.pp. FPC 3.0.4 up to the current main have them. Each
    lacks its first character here, because this unit would otherwise make
    LWPT itself look like FPC. }
  CompilerMark = '1002_I_Target OS: $1';
  CompilerMarkStart = '0';
  DriverProcessorMark = 'llegal processor type "';
  DriverProcessorMarkStart = 'I';
  DriverFailureMark = 'an''t be executed, error message: ';
  DriverFailureMarkStart = 'c';
  MaxExecutableSize = 64 * 1024 * 1024;

var
  KindLock: TRTLCriticalSection;
  Kinds: TStringList;

function ResolveCompilerExecutable(const ACommand: string): string;
begin
  Result := ACommand;
  if Result = '' then Exit;
  {$IFDEF MSWINDOWS}
  if ExtractFileExt(Result) = '' then Result := Result + '.exe';
  {$ENDIF}
  if not FileExists(Result) then
    Result := ExeSearch(Result, GetEnvironmentVariable('PATH'));
  if Result = '' then Exit;
  Result := ExpandFileName(Result);
  {$IFDEF LINUX}
  { ParamStr(0) comes from /proc/self/exe on Linux. }
  Result := ResolvedRealPath(Result);
  {$ENDIF}
end;

function IsNativeProgram(const AContent: RawByteString): Boolean;
begin
  Result := (Copy(AContent, 1, 4) = #$7F'ELF') or (Copy(AContent, 1, 2) = 'MZ')
    { Mach-O for 64 and 32 bits, then a universal file. }
    or (Copy(AContent, 1, 4) = #$CF#$FA#$ED#$FE) or (Copy(AContent, 1, 4) = #$CE#$FA#$ED#$FE)
    or (Copy(AContent, 1, 4) = #$CA#$FE#$BA#$BE);
end;

function Contains(const AContent: RawByteString; const AStart: AnsiChar;
  const AMark: RawByteString): Boolean;
var
  Offset: SizeInt;
begin
  Offset := Pos(AMark, AContent);
  while Offset > 0 do
  begin
    if (Offset > 1) and (AContent[Offset - 1] = AStart) then Exit(True);
    Offset := Pos(AMark, AContent, Offset + 1);
  end;
  Result := False;
end;

function ReadKind(const AExecutable: string): TLWPTCompilerExecutable;
var
  Content: RawByteString;
  Stream: TFileStream;
begin
  Result := cxOther;
  Stream := TFileStream.Create(AExecutable, fmOpenRead or fmShareDenyNone);
  try
    if Stream.Size > MaxExecutableSize then Exit;
    Content := '';
    SetLength(Content, Stream.Size);
    if Content = '' then Exit;
    Stream.ReadBuffer(Content[1], Length(Content));
  finally
    Stream.Free;
  end;
  if not IsNativeProgram(Content) then Exit;
  if Contains(Content, CompilerMarkStart, CompilerMark) then Result := cxFPCCompiler
  else if Contains(Content, DriverProcessorMarkStart, DriverProcessorMark)
    and Contains(Content, DriverFailureMarkStart, DriverFailureMark) then
    Result := cxFPCDriver;
end;

function CompilerExecutableKind(const AExecutable: string): TLWPTCompilerExecutable;
var
  Info: TSearchRec;
  Path, State: string;
  I: Integer;
begin
  Result := cxOther;
  Path := ResolveCompilerExecutable(AExecutable);
  if Path = '' then Exit;
  {$IFDEF UNIX}
  Path := ResolvedRealPath(Path);
  {$ENDIF}
  if (Path = '') or (FindFirst(Path, faAnyFile, Info) <> 0) then Exit;
  { Opening a FIFO blocks until something writes to it. }
  if Info.Attr and (faDirectory or faSysFile) <> 0 then
  begin
    FindClose(Info);
    Exit;
  end;
  State := Path + #0 + IntToStr(Info.Size) + #0 + IntToStr(Info.Time);
  FindClose(Info);
  EnterCriticalSection(KindLock);
  try
    I := Kinds.IndexOf(State);
    if I < 0 then
    begin
      { LWPT treats an unreadable file as a wrapper. }
      try
        Result := ReadKind(Path);
      except
        on Exception do Result := cxOther;
      end;
      I := Kinds.AddObject(State, TObject(PtrInt(Ord(Result))));
    end;
    Result := TLWPTCompilerExecutable(PtrInt(Kinds.Objects[I]));
  finally
    LeaveCriticalSection(KindLock);
  end;
end;

initialization
  InitCriticalSection(KindLock);
  Kinds := TStringList.Create;
  Kinds.CaseSensitive := True;

finalization
  Kinds.Free;
  DoneCriticalSection(KindLock);

end.

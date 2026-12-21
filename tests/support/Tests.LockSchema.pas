{ Fixtures for the schema-v4 reader, frozen installs and rollback. }
unit Tests.LockSchema;

{$mode delphi}{$H+}

interface

procedure RemoveLockKeys(const APath: string; const AKeys: array of string);
function UnsupportedLock(const ALock: string): string;
{ Change only the version, leaving a readable document with real entries. }
procedure SetUnsupportedSchema(const AProject: string);
{ The value of AField in the [package.<AName>] entry of ALock, or ''. }
function LockEntryField(const ALock, AName, AField: string): string;
{ Empties AModule/AUnit and adds a root file named after the unit's first
  line, holding the rest. The framed digest must detect both changes. }
procedure SubstituteModuleLayout(const AModule, AUnit: string);
{ Every file and directory below ARoot, one per line, with each file's
  SHA-256. Relative paths starting with an entry of AExcludes are left out. }
function ProjectSnapshot(const ARoot: string;
  const AExcludes: array of string): string;
{ Writes exact bytes, creating parent directories. }
procedure WriteExactFile(const APath, AContent: string);
{ Simulate a retry after earlier restores consumed the lock and cfg records. }
procedure PlantModuleRollback(const AProject, AName: string);
{ True while any *.rollback marker is left below ATmpRoot's transactions. }
function HasPendingRollback(const ATmpRoot: string): Boolean;

implementation

uses
  Classes,
  SysUtils,

  LWPT.Core;

procedure WriteExactFile(const APath, AContent: string);
var Stream: TFileStream;
begin
  ForceDirectories(ExtractFileDir(APath));
  Stream := TFileStream.Create(APath, fmCreate);
  try
    if Length(AContent) > 0 then Stream.WriteBuffer(AContent[1],
      Length(AContent));
  finally
    Stream.Free;
  end;
end;

function ReadExactFile(const APath: string): string;
var Stream: TFileStream;
begin
  Stream := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    SetLength(Result, Stream.Size);
    if Length(Result) > 0 then Stream.ReadBuffer(Result[1], Length(Result));
  finally
    Stream.Free;
  end;
end;

procedure RemoveLockKeys(const APath: string; const AKeys: array of string);
var Lines: TStringList; i, k: Integer;
begin
  Lines := TStringList.Create;
  try
    Lines.LoadFromFile(APath);
    for i := Lines.Count - 1 downto 0 do
      for k := 0 to High(AKeys) do
        if Pos(AKeys[k] + ' = ', Lines[i]) = 1 then
        begin
          Lines.Delete(i);
          Break;
        end;
    Lines.SaveToFile(APath);
  finally
    Lines.Free;
  end;
end;

function UnsupportedLock(const ALock: string): string;
begin
  Result := StringReplace(ALock, 'version = 4', 'version = 3', []);
  if Result = ALock then raise Exception.Create('missing lock schema');
end;

procedure SetUnsupportedSchema(const AProject: string);
var Path: string;
begin
  Path := AProject + '/' + LOCKFILE;
  WriteExactFile(Path, UnsupportedLock(ReadExactFile(Path)));
end;

function LockEntryField(const ALock, AName, AField: string): string;
var Rest: string; Start: Integer;
begin
  Result := '';
  Rest := StringReplace(ALock, #13#10, #10, [rfReplaceAll]);
  Start := Pos('[package.' + AName + ']'#10, Rest);
  if Start = 0 then Exit;
  Rest := Copy(Rest, Start, MaxInt);
  Start := Pos(#10 + AField + ' = "', Rest);
  if Start = 0 then Exit;
  Rest := Copy(Rest, Start + Length(AField) + 5, MaxInt);
  Result := Copy(Rest, 1, Pos('"', Rest) - 1);
end;

procedure SubstituteModuleLayout(const AModule, AUnit: string);
var Original: string; Split: Integer;
begin
  Original := ReadExactFile(AModule + '/' + AUnit);
  Split := Pos(#10, Original);
  if Split <= 1 then
    raise Exception.Create('fixture: ' + AUnit + ' has no first line');
  WriteExactFile(AModule + '/' + AUnit, '');
  WriteExactFile(AModule + '/' + Copy(Original, 1, Split - 1),
    Copy(Original, Split + 1, MaxInt));
end;

procedure CollectSnapshot(const ARoot, ARel: string;
  const AExcludes: array of string; AList: TStringList);
var Search: TSearchRec; Rel: string; k: Integer; Excluded: Boolean;
begin
  if FindFirst(ARoot + '/' + ARel + '*', faAnyFile, Search) <> 0 then Exit;
  try
    repeat
      if (Search.Name = '.') or (Search.Name = '..') then Continue;
      Rel := ARel + Search.Name;
      Excluded := False;
      for k := 0 to High(AExcludes) do
        if Copy(Rel, 1, Length(AExcludes[k])) = AExcludes[k] then
          Excluded := True;
      if Excluded then Continue;
      if (Search.Attr and faDirectory) <> 0 then
      begin
        AList.Add(Rel + '/');
        CollectSnapshot(ARoot, Rel + '/', AExcludes, AList);
      end
      else
        AList.Add(Rel + ' ' + SHA256File(ARoot + '/' + Rel));
    until FindNext(Search) <> 0;
  finally
    FindClose(Search);
  end;
end;

function ProjectSnapshot(const ARoot: string;
  const AExcludes: array of string): string;
var List: TStringList;
begin
  List := TStringList.Create;
  try
    CollectSnapshot(ARoot, '', AExcludes, List);
    List.Sort;
    Result := List.Text;
  finally
    List.Free;
  end;
end;

procedure PlantModuleRollback(const AProject, AName: string);
var
  Transaction, Backup, Destination: string;
begin
  Transaction := AProject + '/.lwpt/tmp/install-transaction.test';
  Destination := ExpandFileName(AProject + '/.lwpt/modules/' + AName);
  WriteExactFile(Transaction + '/transaction.state', 'restoring'#10);
  if not AtomicRetainPath(Destination, Transaction, 'module-' + AName, Backup) then
    raise Exception.Create('cannot retain test module');
end;

function HasPendingRollback(const ATmpRoot: string): Boolean;
var Search, Marker: TSearchRec;
begin
  Result := False;
  if FindFirst(ATmpRoot + '/*', faAnyFile, Search) <> 0 then Exit;
  try
    repeat
      if (Search.Name = '.') or (Search.Name = '..') then Continue;
      if (Search.Attr and faDirectory) = 0 then Continue;
      if FindFirst(ATmpRoot + '/' + Search.Name + '/*.rollback', faAnyFile,
           Marker) = 0 then
      begin
        FindClose(Marker);
        Exit(True);
      end;
    until FindNext(Search) <> 0;
  finally
    FindClose(Search);
  end;
end;

end.

{ LWPT.Command.Selection — render a fully validated request without resolving
  a compiler, creating a session or running project commands. }
unit LWPT.Command.Selection;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,

  LWPT.Manifest;

function ScriptName(const AHook: THook): string;
procedure ShowBuildSelection(const AManifest: TManifest;
  const ASelected: array of Boolean; const ARequested: array of string;
  AJSON: Boolean);
procedure ShowTestSelection(const AManifest: TManifest;
  ADiscovered: Integer; APrograms: TStrings; AJSON: Boolean);

implementation

uses
  SysUtils,

  LWPT.Analysis.JSON,
  LWPT.Core;

const
  SelectionHeader = '{"schema":"' + PROGRAM_NAME + '.selection","version":1';

function HookNames(const AHooks: THookArray): string;
var
  i: Integer;
  Names: LWPT.Core.TStringArray;
begin
  SetLength(Names, Length(AHooks));
  for i := 0 to High(AHooks) do Names[i] := AHooks[i].Name;
  Result := SerializeStringArray(Names);
end;

{ Never echo arbitrary arguments. Only display an unambiguous InstantFPC
  script in the first argument, without local directories or other options. }
function ScriptName(const AHook: THook): string;
var
  Launcher, Script: string;
begin
  Result := '';
  Launcher := ExtractFileName(AHook.RawCommand);
  if not (SameText(Launcher, 'instantfpc') or SameText(Launcher, 'instantfpc.exe'))
     or (Length(AHook.RawArgs) = 0) then Exit;
  if Copy(AHook.RawArgs[0], 1, 1) = '-' then Exit;
  Script := ExtractFileName(AHook.RawArgs[0]);
  if SameText(ExtractFileExt(Script), '.pas') or
     SameText(ExtractFileExt(Script), '.pp') then Result := Script;
end;

procedure ShowHooks(const ALabel: string; const AHooks: THookArray);
var
  i: Integer;
  Script: string;
begin
  if Length(AHooks) = 0 then Exit;
  Write(ALabel, '  ');
  for i := 0 to High(AHooks) do
  begin
    if i > 0 then Write(', ');
    Write(AHooks[i].Name);
    Script := ScriptName(AHooks[i]);
    if Script <> '' then Write(' (', Script, ')');
  end;
  WriteLn;
end;

function IsRequested(const AName: string;
  const ARequested: array of string): Boolean;
var i: Integer;
begin
  if Length(ARequested) = 0 then Exit(True);
  for i := 0 to High(ARequested) do
    if SameText(ARequested[i], AName) then Exit(True);
  Result := False;
end;

procedure ShowBuildSelection(const AManifest: TManifest;
  const ASelected: array of Boolean; const ARequested: array of string;
  AJSON: Boolean);
var
  Entry: TLWPTBuildEntry;
  Base, Profile, Target, Separator: string;
  Requested: Boolean;
  i, j: Integer;
begin
  if AJSON then
    Write(SelectionHeader, ',"kind":"build","prebuild":', HookNames(AManifest.PreBuild),
      ',"postbuild":', HookNames(AManifest.PostBuild), ',"entries":[')
  else
  begin
    WriteLn(AManifest.Name, ' | declared outputs');
    ShowHooks('  prebuild', AManifest.PreBuild);
  end;
  Separator := '';
  for i := 0 to High(AManifest.BuildEntries) do
  begin
    if not ASelected[i] then Continue;
    Entry := AManifest.BuildEntries[i];
    Requested := IsRequested(Entry.Name, ARequested);
    Base := Entry.Output;
    if Base = '' then Base := ChangeFileExt(Entry.Source, '');
    Profile := Entry.CompilerProfile;
    if Profile = '' then Profile := AManifest.CompilerDefault;
    if Profile = '' then Profile := 'host default';
    if Entry.HasTarget then
    begin
      Target := Entry.Target.OS + '/' + Entry.Target.Architecture;
      if Entry.Target.ABI <> '' then Target := Target + ' abi=' + Entry.Target.ABI;
      if Entry.Target.Environment <> '' then
        Target := Target + ' environment=' + Entry.Target.Environment;
    end
    else
      Target := 'driver default';
    if AJSON then
    begin
      Write(Separator, '{"name":', JSONString(Entry.Name),
        ',"requested":', LowerCase(BoolToStr(Requested, True)),
        ',"source":', JSONString(Entry.Source), ',"outputBase":', JSONString(Base),
        ',"compilerProfile":', JSONString(Profile), ',"target":', JSONString(Target),
        ',"prebuild":', HookNames(Entry.PreBuild),
        ',"postbuild":', HookNames(Entry.PostBuild),
        ',"depends":', SerializeStringArray(Entry.Depends), '}');
      Separator := ',';
    end
    else
    begin
      Write('  ', Entry.Name, '   ', Entry.Source, ' -> ', Base,
        '  [', Profile, ' | ', Target, ']');
      if not Requested then Write('  (prerequisite)');
      for j := 0 to High(Entry.Depends) do Write('  needs ', Entry.Depends[j]);
      WriteLn;
      ShowHooks('    prebuild', Entry.PreBuild);
      ShowHooks('    postbuild', Entry.PostBuild);
    end;
  end;
  if AJSON then WriteLn(']}')
  else ShowHooks('  postbuild', AManifest.PostBuild);
end;

procedure ShowTestSelection(const AManifest: TManifest;
  ADiscovered: Integer; APrograms: TStrings; AJSON: Boolean);
var i: Integer;
begin
  if AJSON then
  begin
    Write(SelectionHeader, ',"kind":"test","pretest":', HookNames(AManifest.PreTest),
      ',"posttest":', HookNames(AManifest.PostTest),
      ',"discovered":', ADiscovered, ',"programs":[');
    for i := 0 to APrograms.Count - 1 do
    begin
      if i > 0 then Write(',');
      Write(JSONString(APrograms[i]));
    end;
    WriteLn(']}');
  end
  else
  begin
    WriteLn(APrograms.Count, ' of ', ADiscovered, ' test programs selected');
    ShowHooks('  pretest', AManifest.PreTest);
    for i := 0 to APrograms.Count - 1 do WriteLn('  ', APrograms[i]);
    ShowHooks('  posttest', AManifest.PostTest);
  end;
end;

end.

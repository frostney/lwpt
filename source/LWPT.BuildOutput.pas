{ LWPT.BuildOutput — what a build entry publishes on a target: the file's
  name and the name a library records for itself. }
unit LWPT.BuildOutput;

{$I Shared.inc}
{$J-}

interface

uses
  SysUtils,

  LWPT.BuildRequest,
  LWPT.CompilerDriver,
  LWPT.Core,
  LWPT.Manifest;

{ Whether the published name depends on the target, so that a caller which
  does not know the target cannot name the file. }
function OutputNeedsTarget(const AEntry: TLWPTBuildEntry): Boolean;
function PublishedOutputPath(const AEntry: TLWPTBuildEntry;
  const ATargetOS: string): string;
{ Every name the entry can publish under when the target is unknown. }
function PossibleOutputPaths(const AEntry: TLWPTBuildEntry): TStringArray;
{ The request for AEntry, for its declared target or the driver's default. }
function CreateEntryRequest(const ADriver: TLWPTCompilerDriver;
  const AEntry: TLWPTBuildEntry): TLWPTBuildRequest;
function CreateEntryRequestForTarget(const ADriver: TLWPTCompilerDriver;
  const AEntry: TLWPTBuildEntry; const ATarget: TLWPTTarget):
  TLWPTBuildRequest;
{ The name to link under. An ELF linker driven by a compiler takes the
  soname from the file it writes, so a soname that differs from the
  published name is the private candidate's name. }
function CandidateFileName(const ARequest: TLWPTBuildRequest): string;

implementation

const
  RUNTIME_PATH_PREFIX = '@rpath/';
  LIBRARY_PREFIX = 'lib';
  ELF_LIBRARY_EXTENSION = '.so';
  DARWIN_LIBRARY_EXTENSION = '.dylib';
  WINDOWS_LIBRARY_EXTENSION = '.dll';

function OutputIsFileName(const AEntry: TLWPTBuildEntry): Boolean;
begin
  Result := AEntry.OutputDeclared
    and (ExtractFileExt(AEntry.Output) <> '');
end;

function OutputNeedsTarget(const AEntry: TLWPTBuildEntry): Boolean;
begin
  if AEntry.Kind = BUILD_OUTPUT_LIBRARY then
    Exit(not OutputIsFileName(AEntry));
  Result := ExtractFileExt(DeclaredOutputBase(AEntry)) = '';
end;

function LibraryPath(const AEntry: TLWPTBuildEntry;
  const ATargetOS: string): string;
var
  Name, Version: string;
begin
  Result := DeclaredOutputBase(AEntry);
  if OutputIsFileName(AEntry) then Exit;
  Name := ExtractFileName(Result);
  Version := AEntry.InterfaceVersion;
  if IsWindowsOperatingSystem(ATargetOS) then
  begin
    if Version <> '' then Name := Name + '-' + Version;
    Name := Name + WINDOWS_LIBRARY_EXTENSION;
  end
  else
  begin
    Name := LIBRARY_PREFIX + Name;
    if IsDarwinOperatingSystem(ATargetOS) then
    begin
      if Version <> '' then Name := Name + '.' + Version;
      Name := Name + DARWIN_LIBRARY_EXTENSION;
    end
    else
    begin
      Name := Name + ELF_LIBRARY_EXTENSION;
      if Version <> '' then Name := Name + '.' + Version;
    end;
  end;
  Result := ExtractFilePath(Result) + Name;
end;

function PublishedOutputPath(const AEntry: TLWPTBuildEntry;
  const ATargetOS: string): string;
begin
  if AEntry.Kind = BUILD_OUTPUT_LIBRARY then
    Result := LibraryPath(AEntry, ATargetOS)
  else
    Result := TargetArtifactPath(DeclaredOutputBase(AEntry), ATargetOS);
end;

function PossibleOutputPaths(const AEntry: TLWPTBuildEntry): TStringArray;
begin
  if not OutputNeedsTarget(AEntry) then
    Exit(TStringArray.Create(DeclaredOutputBase(AEntry)));
  Result := TStringArray.Create(PublishedOutputPath(AEntry, 'linux'),
    PublishedOutputPath(AEntry, 'darwin'),
    PublishedOutputPath(AEntry, 'windows'));
end;

procedure DescribeEntryOutput(const AEntry: TLWPTBuildEntry;
  var ARequest: TLWPTBuildRequest);
var
  FileName: string;
begin
  if AEntry.Kind <> BUILD_OUTPUT_LIBRARY then Exit;
  ARequest.OutputKind := BUILD_OUTPUT_LIBRARY;
  ARequest.Outputs.Artifact :=
    PublishedOutputPath(AEntry, ARequest.Target.OS);
  if IsWindowsOperatingSystem(ARequest.Target.OS) then Exit;
  FileName := ExtractFileName(ARequest.Outputs.Artifact);
  if IsDarwinOperatingSystem(ARequest.Target.OS) then
  begin
    ARequest.Outputs.LinkedName := AEntry.InstallName;
    if ARequest.Outputs.LinkedName = '' then
      ARequest.Outputs.LinkedName := RUNTIME_PATH_PREFIX + FileName;
  end
  else
  begin
    ARequest.Outputs.LinkedName := AEntry.SoName;
    if ARequest.Outputs.LinkedName = '' then
      ARequest.Outputs.LinkedName := FileName;
  end;
end;

function CreateEntryRequest(const ADriver: TLWPTCompilerDriver;
  const AEntry: TLWPTBuildEntry): TLWPTBuildRequest;
begin
  if AEntry.HasTarget then
    Exit(CreateEntryRequestForTarget(ADriver, AEntry, AEntry.Target));
  Result := ADriver.CreateBuildRequest(AEntry.Source,
    DeclaredOutputBase(AEntry));
  DescribeEntryOutput(AEntry, Result);
end;

function CreateEntryRequestForTarget(const ADriver: TLWPTCompilerDriver;
  const AEntry: TLWPTBuildEntry; const ATarget: TLWPTTarget):
  TLWPTBuildRequest;
begin
  Result := ADriver.CreateBuildRequestForTarget(AEntry.Source,
    DeclaredOutputBase(AEntry), ATarget);
  DescribeEntryOutput(AEntry, Result);
end;

function CandidateFileName(const ARequest: TLWPTBuildRequest): string;
begin
  if (ARequest.Outputs.LinkedName <> '')
     and not IsDarwinOperatingSystem(ARequest.Target.OS) then
    Exit(ARequest.Outputs.LinkedName);
  Result := ExtractFileName(ARequest.Outputs.Artifact);
end;

end.

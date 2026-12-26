{ LWPT.CompilerRegistry — root profiles and embedding-host commands. }
unit LWPT.CompilerRegistry;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,

  LWPT.CompilerDriver,
  LWPT.Manifest;

type
  TLWPTCompilerHost = class
  private
    type
      TCommandEntry = record
        DriverID: string;
        Runnable: TLWPTRunnableCommand;
        VersionConstraint: string;
      end;
  private
    FDefaultProfile: string;
    FCommands: array of TCommandEntry;
    function FindCommand(const ADriverID: string): Integer;
  public
    procedure RegisterCommand(const ADriverID, ACommand: string;
      const AArguments: array of string;
      const AVersionConstraint: string = '*';
      const ABindAsDefault: Boolean = False);
    property DefaultProfile: string read FDefaultProfile write FDefaultProfile;
  end;

  TLWPTCompilerSelection = class
  private
    type
      TDriverEntry = class
      public
        ProfileName: string;
        Driver: TLWPTCompilerDriver;
        destructor Destroy; override;
      end;
  private
    FManifest: TManifest;
    FProjectRoot: string;
    FHost: TLWPTCompilerHost;
    FDrivers: TList;
    { The command a profile runs: its own, or else the embedding host's
      command for its driver, whose index ACommandIndex gives (-1 when
      the host's command is not used). }
    function SelectedCommand(const AProfile: TLWPTCompilerProfile;
      out ACommandIndex: Integer): string;
    { ACommand is the command the driver runs, as SelectedCommand gives
      it. }
    function CreateDriver(const AProfile: TLWPTCompilerProfile;
      out ACommand: string):
      TLWPTCompilerDriver;
    function FindManifestProfile(const AName: string;
      out AProfile: TLWPTCompilerProfile): Boolean;
  public
    function ResolveProfileName(const ABuildEntryProfile: string): string;
    constructor Create(const AManifest: TManifest;
      const AProjectRoot: string; const AHost: TLWPTCompilerHost = nil);
    destructor Destroy; override;
    function DriverFor(const ABuildEntryProfile: string):
      TLWPTCompilerDriver;
  end;

implementation

uses
  SysUtils,

  LWPT.CompilerDriver.Blaise,
  LWPT.CompilerDriver.Delphi,
  LWPT.CompilerDriver.External,
  LWPT.CompilerDriver.FPC,
  LWPT.CompilerDriver.Lakon,
  LWPT.Core;

const
  IMPLICIT_FPC_PROFILE = FPC_COMPILER_ID;

function IsAbsoluteFilesystemPath(const APath: string): Boolean; inline;
begin
  Result := False;
  if APath = '' then Exit;
  if APath[1] in ['/', '\'] then Exit(True);
  if (Length(APath) >= 3) and (APath[2] = ':')
     and (APath[3] in ['/', '\']) then
    Exit(True);
end;

function TLWPTCompilerHost.FindCommand(const ADriverID: string): Integer;
begin
  for Result := 0 to High(FCommands) do
    if SameText(FCommands[Result].DriverID, ADriverID) then Exit;
  Result := -1;
end;

procedure TLWPTCompilerHost.RegisterCommand(const ADriverID,
  ACommand: string; const AArguments: array of string;
  const AVersionConstraint: string; const ABindAsDefault: Boolean);
var
  i, Index: Integer;
begin
  if Trim(ADriverID) = '' then
    raise ELWPTCompilerDriverError.Create(
      'embedding compiler command ID must not be empty');
  if Trim(ACommand) = '' then
    raise ELWPTCompilerDriverError.CreateFmt(
      'embedding compiler command "%s" must name a command', [ADriverID]);
  if Trim(AVersionConstraint) = '' then
    raise ELWPTCompilerDriverError.CreateFmt(
      'embedding compiler command "%s" version must not be empty',
      [ADriverID]);
  if SameText(ADriverID, FPC_COMPILER_ID)
     or SameText(ADriverID, BLAISE_COMPILER_ID)
     or SameText(ADriverID, DELPHI_COMPILER_ID) then
    raise ELWPTCompilerDriverError.Create(
      'embedding compiler commands cannot shadow built-in "'
      + LowerCase(ADriverID) + '"');
  Index := FindCommand(ADriverID);
  if Index >= 0 then
    raise ELWPTCompilerDriverError.CreateFmt(
      'embedding compiler command "%s" is already registered',
      [ADriverID]);
  Index := Length(FCommands);
  SetLength(FCommands, Index + 1);
  FCommands[Index].DriverID := ADriverID;
  FCommands[Index].Runnable.Command := ACommand;
  SetLength(FCommands[Index].Runnable.Args, Length(AArguments));
  for i := 0 to High(AArguments) do
    FCommands[Index].Runnable.Args[i] := AArguments[i];
  FCommands[Index].VersionConstraint := AVersionConstraint;
  if ABindAsDefault then FDefaultProfile := ADriverID;
end;

destructor TLWPTCompilerSelection.TDriverEntry.Destroy;
begin
  Driver.Free;
  inherited Destroy;
end;

constructor TLWPTCompilerSelection.Create(const AManifest: TManifest;
  const AProjectRoot: string; const AHost: TLWPTCompilerHost);
begin
  inherited Create;
  FManifest := AManifest;
  FProjectRoot := ExpandFileName(AProjectRoot);
  FHost := AHost;
  FDrivers := TList.Create;
end;

destructor TLWPTCompilerSelection.Destroy;
var
  i: Integer;
begin
  for i := 0 to FDrivers.Count - 1 do TDriverEntry(FDrivers[i]).Free;
  FDrivers.Free;
  inherited Destroy;
end;

function TLWPTCompilerSelection.FindManifestProfile(const AName: string;
  out AProfile: TLWPTCompilerProfile): Boolean;
var
  i: Integer;
begin
  AProfile := Default(TLWPTCompilerProfile);
  for i := 0 to High(FManifest.CompilerProfiles) do
    if SameText(FManifest.CompilerProfiles[i].Name, AName) then
    begin
      AProfile := FManifest.CompilerProfiles[i];
      Exit(True);
    end;
  Result := False;
end;

function TLWPTCompilerSelection.ResolveProfileName(
  const ABuildEntryProfile: string): string;
begin
  if ABuildEntryProfile <> '' then Exit(ABuildEntryProfile);
  if FManifest.CompilerDefault <> '' then Exit(FManifest.CompilerDefault);
  if Assigned(FHost) and (FHost.DefaultProfile <> '') then
    Exit(FHost.DefaultProfile);
  Result := IMPLICIT_FPC_PROFILE;
end;

function ResolveConfiguredCommand(const AProjectRoot, ACommand: string): string;
begin
  Result := ACommand;
  if ACommand = '' then Exit;
  if IsAbsoluteFilesystemPath(ACommand) then
    Result := ExpandFileName(ACommand)
  else if (Pos('/', ACommand) > 0) or (Pos('\', ACommand) > 0) then
    Result := ExpandFileName(IncludeTrailingPathDelimiter(AProjectRoot)
      + ACommand);
end;

{ What a profile's fingerprints hash beyond the compile's arguments: its
  command, when that names a file inside the project (a wrapper script,
  say) rather than a program found on PATH or a compiler installed
  elsewhere, whose live version the fingerprint already covers; and its
  declared inputs. Each is spelled as the manifest spells it. }
function ProfileCacheInputs(const AProjectRoot, ACommand: string;
  const AInputs: TStringArray): TStringArray;
var
  Resolved: string;
  i, Count: Integer;
begin
  SetLength(Result, 0);
  Resolved := ResolveConfiguredCommand(AProjectRoot, ACommand);
  if ((Resolved <> ACommand) or IsAbsoluteFilesystemPath(ACommand))
     and PathWithinRoot(Resolved, AProjectRoot) then
  begin
    SetLength(Result, 1);
    Result[0] := ACommand;
  end;
  for i := 0 to High(AInputs) do
  begin
    Count := Length(Result);
    SetLength(Result, Count + 1);
    Result[Count] := AInputs[i];
  end;
end;

function TLWPTCompilerSelection.SelectedCommand(
  const AProfile: TLWPTCompilerProfile; out ACommandIndex: Integer): string;
begin
  ACommandIndex := -1;
  Result := AProfile.Runnable.Command;
  if (Result = '') and Assigned(FHost) then
  begin
    ACommandIndex := FHost.FindCommand(AProfile.Driver);
    if ACommandIndex >= 0 then
      Result := FHost.FCommands[ACommandIndex].Runnable.Command;
  end;
end;

function TLWPTCompilerSelection.CreateDriver(
  const AProfile: TLWPTCompilerProfile; out ACommand: string):
  TLWPTCompilerDriver;
var
  CommandPath, VersionConstraint: string;
  CommandIndex: Integer;
begin
  ACommand := SelectedCommand(AProfile, CommandIndex);
  CommandPath := ResolveConfiguredCommand(FProjectRoot, ACommand);

  if CommandIndex >= 0 then
  begin
    VersionConstraint := AProfile.VersionConstraint;
    if VersionConstraint = '*' then
      VersionConstraint := FHost.FCommands[CommandIndex].VersionConstraint;
    Exit(TLWPTExternalCompilerDriver.Create(AProfile.Driver, CommandPath,
      FHost.FCommands[CommandIndex].Runnable.Args, VersionConstraint,
      FProjectRoot));
  end;

  if SameText(AProfile.Driver, FPC_COMPILER_ID) then
  begin
    Result := TLWPTFPCCompilerDriver.Create(CommandPath,
      AProfile.VersionConstraint);
    Result.ConfigureCommand('', AProfile.Runnable.Args,
      FProjectRoot);
    Exit;
  end;

  if SameText(AProfile.Driver, DELPHI_COMPILER_ID) then
  begin
    Result := TLWPTDelphiCompilerDriver.Create(CommandPath,
      AProfile.VersionConstraint);
    Result.ConfigureCommand('', AProfile.Runnable.Args,
      FProjectRoot);
    Exit;
  end;

  if SameText(AProfile.Driver, BLAISE_COMPILER_ID) then
  begin
    Result := TLWPTBlaiseCompilerDriver.Create(CommandPath,
      AProfile.VersionConstraint);
    Result.ConfigureCommand('', AProfile.Runnable.Args,
      FProjectRoot);
    Exit;
  end;

  if SameText(AProfile.Driver, LAKON_COMPILER_ID) then
  begin
    Result := TLWPTLakonCompilerDriver.Create(CommandPath,
      AProfile.VersionConstraint);
    Result.ConfigureCommand('', AProfile.Runnable.Args,
      FProjectRoot);
    Exit;
  end;

  if CommandPath = '' then
    raise ELWPTCompilerDriverError.CreateFmt(
      'compiler profile "%s" selects custom driver "%s" but does not '
      + 'declare required command',
      [AProfile.Name, AProfile.Driver]);
  Result := TLWPTExternalCompilerDriver.Create(AProfile.Driver,
    CommandPath, AProfile.Runnable.Args, AProfile.VersionConstraint,
    FProjectRoot);
end;

function TLWPTCompilerSelection.DriverFor(
  const ABuildEntryProfile: string): TLWPTCompilerDriver;
var
  DriverEntry: TDriverEntry;
  Profile: TLWPTCompilerProfile;
  Command, ProfileName: string;
  i: Integer;
begin
  ProfileName := ResolveProfileName(ABuildEntryProfile);
  for i := 0 to FDrivers.Count - 1 do
  begin
    DriverEntry := TDriverEntry(FDrivers[i]);
    if SameText(DriverEntry.ProfileName, ProfileName) then
      Exit(DriverEntry.Driver);
  end;

  if not FindManifestProfile(ProfileName, Profile) then
  begin
    Profile := Default(TLWPTCompilerProfile);
    Profile.Name := ProfileName;
    Profile.Driver := ProfileName;
    Profile.VersionConstraint := '*';
  end;
  DriverEntry := TDriverEntry.Create;
  try
    DriverEntry.ProfileName := ProfileName;
    DriverEntry.Driver := CreateDriver(Profile, Command);
    if not Assigned(DriverEntry.Driver) then
      raise ELWPTCompilerDriverError.CreateFmt(
        'compiler command "%s" returned no driver', [Profile.Driver]);
    DriverEntry.Driver.ConfigureCacheInputs(ProfileCacheInputs(FProjectRoot,
      Command, Profile.Inputs));
    DriverEntry.Driver.ProgramIndependent := Profile.ProgramIndependent;
    FDrivers.Add(DriverEntry);
    Result := DriverEntry.Driver;
  except
    DriverEntry.Free;
    raise;
  end;
end;

end.

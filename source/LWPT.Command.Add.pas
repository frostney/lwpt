{ LWPT.Command.Add — add subcommand entrypoint (ADR-0019). }
unit LWPT.Command.Add;

{$I Shared.inc}
{$J-}
{$modeswitch nestedcomments+}

interface

procedure CmdAdd(const AManifestPath, ASpec, ANameOverride: string;
  const ADevelopment: Boolean = False);

implementation

uses
  Classes,
  SysUtils,

  LWPT.Command.Common,
  LWPT.Core,
  LWPT.Install,
  LWPT.Manifest,
  LWPT.ManifestEdit;

{ CmdAdd — validate the bare-string spec, stage the one-line manifest
  edit, then hand both to the mutation transaction, which installs the
  amended graph and commits lwpt.toml + prunes orphans INSIDE the
  cross-process install lock. A failed resolve/fetch leaves the
  manifest byte-identical — see ADR-0019 §"Install-before-write". }
{ A `registry:[<alias>/]<package>[@<version>]` spec names its dependency
  key: the package (ADR-0051). Any other spec is returned unchanged so parse
  errors keep naming it. }
function RegistryPackageOfSpec(const ASpec: string): string;
var Source: string; At, Slash: Integer;
begin
  Result := ASpec;
  if Copy(ASpec, 1, Length(REGISTRY_SOURCE_PREFIX) + 1)
     <> REGISTRY_SOURCE_PREFIX + ':' then Exit;
  Source := ASpec;
  At := LastDelimiter('@', Source);
  if At > 0 then Source := Copy(Source, 1, At - 1);
  Source := Copy(Source, Length(REGISTRY_SOURCE_PREFIX) + 2, MaxInt);
  Slash := LastDelimiter('/', Source);
  Result := Copy(Source, Slash + 1, MaxInt);
end;

procedure CmdAdd(const AManifestPath, ASpec, ANameOverride: string;
  const ADevelopment: Boolean);
var
  Ctx : TManifestContext;
  Dep : TDependency;
  Name, Action : string;
  Mutation: TLWPTManifestMutation;
  Lines : TStringList;
  Replaced : Boolean;
  Slot: Integer;
  Previous: TLWPTDependencySection;
begin
  Ctx := LoadMutationContext(AManifestPath, Mutation);

  Dep := Default(TDependency);
  { Pre-name the dep so parse errors read "dependency "<something>"";
    the real name may not be derivable until the parse succeeded. }
  if ANameOverride <> '' then Dep.Name := ANameOverride
  else Dep.Name := RegistryPackageOfSpec(ASpec);
  ParseBareDepString(ASpec, Ctx.Manifest.CustomSources, Dep);

  if ANameOverride <> '' then Name := ANameOverride
  else Name := DeriveDependencyName(Dep);
  if Name = '' then
    raise EManifestError.CreateFmt(
      'cannot derive a dependency name from "%s"; pass --name <name>',
      [ASpec]);
  if not ValidPackageName(Name) then
    raise EManifestError.CreateFmt(
      'dependency name "%s" is not valid (ASCII letters/digits/'
      + 'hyphen/underscore); pass --name <name> to pick another',
      [Name]);
  RequireNotWorkspacePackage(Ctx.Manifest, Name);
  Slot := DirectDependencyIndex(Ctx.Manifest, Name);
  Previous := dsUnspecified;
  if Slot >= 0 then
  begin
    Name := Ctx.Manifest.Deps[Slot].Name;
    Previous := Ctx.Manifest.Deps[Slot].DeclaredIn;
    if Ctx.Manifest.Deps[Slot].PatchFile <> '' then
      raise EManifestError.CreateFmt(
        'dependency "%s" has a patch. Use `%s update` or edit %s to preserve it.',
        [Name, PROGRAM_NAME, MANIFEST_FILE]);
  end;
  Dep.Name := Name;
  if ADevelopment then Dep.DeclaredIn := dsDevDependencies
  else Dep.DeclaredIn := dsDependencies;

  Lines := TStringList.Create;
  try
    SetManifestLines(Mutation.Content, Lines);
    SetDependencyLine(Lines, Name, ASpec, Replaced, Dep.DeclaredIn, Previous);
    { A direct dep that exists in the parsed manifest but has no
      editable line is declared in a form the textual editor can't
      handle (a [dependencies.<name>] dotted table). Inserting a bare
      line alongside it would define the key twice and brick the
      manifest on its next load — hard-error instead, mirroring the
      remove path's guard. }
    if (not Replaced) and (Slot >= 0) then
      raise EManifestError.CreateFmt(
        'dependency "%s" is declared in a form `%s add` cannot edit '
        + '(e.g. a dotted table for "%s"); edit %s manually',
        [Name, PROGRAM_NAME, Name, MANIFEST_FILE]);
    if Replaced then Action := 'updated' else Action := 'added';

    { Amend the in-memory manifest the transaction resolves against. }
    if Slot < 0 then
    begin
      Slot := Length(Ctx.Manifest.Deps);
      SetLength(Ctx.Manifest.Deps, Slot + 1);
    end;
    Ctx.Manifest.Deps[Slot] := Dep;

    WriteLn('package: ', Ctx.Manifest.Name, ' ', Ctx.Manifest.Version);
    WriteLn('adding ', Name, ' = "', ASpec, '"');
    CheckManifestEdit(Ctx, Lines);
    RunHooks('preinstall', Ctx.Manifest.PreInstall, Ctx.ProjectRoot,
      ResolveTmpDir(Ctx.Manifest));
    RunManifestMutationTransaction(Ctx, Mutation, Lines);
    RunHooks('postinstall', Ctx.Manifest.PostInstall, Ctx.ProjectRoot,
      ResolveTmpDir(Ctx.Manifest));
    WriteLn(Action, ' ', Name, ' in ', MANIFEST_FILE);
  finally
    Lines.Free;
  end;
end;

end.

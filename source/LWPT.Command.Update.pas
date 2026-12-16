{ LWPT.Command.Update — bump authored constraints that no longer cover
  the latest tag, then run the install transaction (ADR-0039). }
unit LWPT.Command.Update;

{$I Shared.inc}
{$J-}
{$modeswitch nestedcomments+}

interface

procedure CmdUpdate(const AManifestPath: string;
  const ANames: array of string);

implementation

uses
  Classes,
  SysUtils,

  LWPT.Command.Common,
  LWPT.Core,
  LWPT.DependencyUpdate,
  LWPT.GitProtocol,
  LWPT.Install,
  LWPT.Manifest,
  LWPT.ManifestEdit;

function SelectDirectDependencies(const AManifest: TManifest;
  const ANames: array of string): TManifest;
var
  i, j, n: Integer;
  Found: Boolean;
begin
  { Resolve only the requested names for the version comparison. The
    install transaction still sees every edge, including workspace edges. }
  Result := AManifest;
  if Length(ANames) = 0 then Exit;
  Result.Deps := nil;
  for i := 0 to High(ANames) do
  begin
    Found := False;
    for j := 0 to High(AManifest.Deps) do
      if SameText(ANames[i], AManifest.Deps[j].Name)
         and IsUpdatableSource(AManifest.Deps[j]) then
      begin
        if not HasDirectDep(Result, ANames[i]) then
        begin
          n := Length(Result.Deps);
          SetLength(Result.Deps, n + 1);
          Result.Deps[n] := AManifest.Deps[j];
        end;
        Found := True;
        Break;
      end;
    if not Found then
      raise EManifestError.CreateFmt(
        'no updatable git-host dependency named "%s"', [ANames[i]]);
  end;
end;

procedure CmdUpdate(const AManifestPath: string;
  const ANames: array of string);
var
  Ctx: TManifestContext;
  Mutation: TLWPTManifestMutation;
  Entries, Selected, Planned: TOutdatedEntryArray;
  Direct: TManifest;
  Lines: TStringList;
  NewConstraint: string;
  i, j, N: Integer;
  NeedManifestWrite: Boolean;
begin
  Ctx := LoadMutationContext(AManifestPath, Mutation);

  Direct := SelectDirectDependencies(Ctx.Manifest, ANames);
  Entries := CollectOutdated(Direct, Mutation.Lock, @ListRemoteRefs);
  if Length(ANames) > 0 then
  begin
    SetLength(Mutation.UpdateNames, Length(Direct.Deps));
    for i := 0 to High(Direct.Deps) do
      Mutation.UpdateNames[i] := Direct.Deps[i].Name;
    Selected := FilterNamedEntries(Entries, Mutation.UpdateNames);
  end
  else
    Selected := Entries;

  SetLength(Planned, 0);
  N := 0;
  for i := 0 to High(Selected) do
    if Selected[i].Status <> ousCurrent then
    begin
      SetLength(Planned, N + 1);
      Planned[N] := Selected[i];
      Inc(N);
    end;

  WriteLn('package: ', Ctx.Manifest.Name, ' ', Ctx.Manifest.Version);
  if Length(Planned) = 0 then
  begin
    WriteLn('already up to date');
    Exit;
  end;

  Lines := TStringList.Create;
  try
    SetManifestLines(Mutation.Content, Lines);
    NeedManifestWrite := False;
    for i := 0 to High(Planned) do
    begin
      if ConstraintSatisfiesLatest(Planned[i].Constraint, Planned[i].Kind,
        Planned[i].Latest, Planned[i].LatestRef) then
      begin
        WriteLn('refreshing ', Planned[i].Name, ': locked ',
          Planned[i].Locked, ' -> ', Planned[i].LatestRef,
          ' (constraint ', Planned[i].Constraint, ' still covers it)');
        Continue;
      end;

      NewConstraint := BumpConstraint(Planned[i].Constraint, Planned[i].Kind,
        Planned[i].Latest, Planned[i].LatestRef);
      if not SetDependencyVersionConstraint(Lines, Planned[i].Name,
        NewConstraint, Planned[i].Dep.DeclaredIn) then
        raise EManifestError.CreateFmt(
          'dependency "%s" is declared in a form `%s update` cannot edit '
          + '(e.g. a dotted table for "%s"); edit %s manually',
          [Planned[i].Name, PROGRAM_NAME, Planned[i].Name, MANIFEST_FILE]);

      for j := 0 to High(Ctx.Manifest.Deps) do
        if SameText(Ctx.Manifest.Deps[j].Name, Planned[i].Name) then
        begin
          ParseVersionSpec(NewConstraint, Ctx.Manifest.Deps[j].VersionKind,
            Ctx.Manifest.Deps[j].VersionSpec);
          Break;
        end;

      WriteLn('updating ', Planned[i].Name, ': locked ',
        Planned[i].Locked, ' -> ', Planned[i].LatestRef,
        ' (constraint ', Planned[i].Constraint, ' -> ', NewConstraint, ')');
      NeedManifestWrite := True;
    end;

    if NeedManifestWrite then CheckManifestEdit(Ctx, Lines);
    RunHooks('preinstall', Ctx.Manifest.PreInstall, Ctx.ProjectRoot,
      ResolveTmpDir(Ctx.Manifest));
    if NeedManifestWrite then
      RunManifestMutationTransaction(Ctx, Mutation, Lines)
    else
      RunManifestMutationTransaction(Ctx, Mutation, nil);
    RunHooks('postinstall', Ctx.Manifest.PostInstall, Ctx.ProjectRoot,
      ResolveTmpDir(Ctx.Manifest));
    WriteLn('updated ', IntToStr(Length(Planned)), ' dependenc',
      BoolToStr(Length(Planned) = 1, 'y', 'ies'));
  finally
    Lines.Free;
  end;
end;

end.

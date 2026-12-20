{ LWPT.Command.Install — install subcommand entrypoint. }
unit LWPT.Command.Install;

{$I Shared.inc}
{$J-}
{$modeswitch nestedcomments+}

interface

{ AAcceptMovedTags lets an online install re-pin a locked tag that the host
  now advertises at a different commit; without it such a tag fails the
  install. }
procedure CmdInstall(const AManifestPath: string; AFrozen: Boolean;
  AOffline: Boolean = False; AAcceptMovedTags: Boolean = False);

procedure CmdInstallPreview(const AManifestPath, AName: string;
  const AJSON: Boolean);

implementation

uses
  Classes,
  SysUtils,

  LWPT.Analysis.JSON,
  LWPT.Command.Common,
  LWPT.Command.Selection,
  LWPT.Core,
  LWPT.Install,
  LWPT.Manifest,
  LWPT.PackageFiles;

procedure CmdInstall(const AManifestPath: string; AFrozen: Boolean;
  AOffline: Boolean; AAcceptMovedTags: Boolean);
var
  Ctx : TManifestContext;
  Mode : TInstallTransactionMode;
begin
  Ctx := LoadManifestContext(AManifestPath);
  { The transaction checks the lock again after any preinstall hooks. }
  if Length(Ctx.Manifest.PreInstall) > 0 then RequireProjectLockfileSchema(Ctx);
  WriteLn('package: ', Ctx.Manifest.Name, ' ', Ctx.Manifest.Version);
  RunHooks('preinstall', Ctx.Manifest.PreInstall, Ctx.ProjectRoot,
    ResolveTmpDir(Ctx.Manifest));
  if AFrozen then
    Mode := itmFrozenVerify
  else if AOffline then
    Mode := itmOfflineMaterialize
  else
    Mode := itmMaterialize;
  RunInstallTransaction(Ctx, Mode, AAcceptMovedTags);
  RunHooks('postinstall', Ctx.Manifest.PostInstall, Ctx.ProjectRoot,
    ResolveTmpDir(Ctx.Manifest));
end;

procedure CmdInstallPreview(const AManifestPath, AName: string;
  const AJSON: Boolean);
const
  Reasons: array[TLWPTSelectionReason] of string = (
    'default', 'protected', 'author-ignore', 'outside-include',
    'consumer-exclude', 'consumer-include', 'patch');
var
  Preview: TLWPTPackagePreview;
  Sorted: TStringList;
  Item: TLWPTPackageFile;
  Index: Integer;
  LabelText: string;
begin
  Preview := PreviewPackageFiles(LoadManifestContext(AManifestPath), AName);
  Sorted := TStringList.Create;
  try
    for Index := 0 to High(Preview.Files) do
      Sorted.AddObject(Preview.Files[Index].Path, TObject(PtrInt(Index)));
    Sorted.CustomSort(@TreeHashPathCompare);
    if AJSON then
      Write('{"schema":"', PROGRAM_NAME, '.package-files","version":1,"name":',
        JSONString(Preview.Name), ',"resolvedRef":', JSONString(Preview.ResolvedRef),
        ',"archiveHash":', JSONString(Preview.ArchiveHash),
        ',"computedHash":', JSONString(Preview.ComputedHash),
        ',"hasAuthorRules":', LowerCase(BoolToStr(Preview.HasAuthorRules, True)),
        ',"requiresMigration":', LowerCase(BoolToStr(Preview.RequiresMigration, True)),
        ',"files":[')
    else
    begin
      WriteLn('Package ', ListingText(Preview.Name), ' ',
        ListingText(Preview.ResolvedRef));
      if Preview.ArchiveHash <> '' then WriteLn('Archive ', Preview.ArchiveHash);
      WriteLn('Selected tree ', Preview.ComputedHash);
      if Preview.RequiresMigration then
        WriteLn('Adjust consumer filters to retain ', MANIFEST_FILE,
          ' before installing.');
    end;
    for Index := 0 to Sorted.Count - 1 do
    begin
      Item := Preview.Files[PtrInt(Sorted.Objects[Index])];
      if AJSON then
      begin
        if Index > 0 then Write(',');
        Write('{"path":', JSONString(Item.Path));
        if Item.EscapedPath then Write(',"pathEncoding":"escaped-bytes"');
        Write(',"included":',
          LowerCase(BoolToStr(Item.Included, True)), ',"reason":',
          JSONString(Reasons[Item.Reason]), ',"pattern":', JSONString(Item.Pattern), '}');
      end
      else
      begin
        if Item.Included then LabelText := 'keep' else LabelText := 'omit';
        Write(LabelText, ' ', ListingText(Item.Path));
        if Item.EscapedPath then Write(' [escaped bytes]');
        Write(' (', Reasons[Item.Reason]);
        if Item.Pattern <> '' then Write(' ', ListingText(Item.Pattern));
        WriteLn(')');
      end;
    end;
    if AJSON then WriteLn(']}');
  finally
    Sorted.Free;
  end;
end;

end.

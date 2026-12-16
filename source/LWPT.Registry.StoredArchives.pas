{ LWPT.Registry.StoredArchives — check the distinct objects in an accepted
  origin or mirror proof without imposing synchronization transfer limits. }
unit LWPT.Registry.StoredArchives;

{$I Shared.inc}
{$J-}

interface

uses
  LWPT.Core,
  LWPT.Registry.Verification;

procedure VerifyStoredArchives(const ADirectory: string;
  const APackages: TLWPTRegistryPackageArray; const AProgress: TSHA256Progress);

implementation

uses
  Classes,
  Generics.Collections,
  SysUtils,

  LWPT.Registry.Filesystem,
  LWPT.Registry.Store;

procedure VerifyStoredArchives(const ADirectory: string;
  const APackages: TLWPTRegistryPackageArray; const AProgress: TSHA256Progress);
var
  Sizes: TDictionary<string, Int64>;
  Package: TLWPTRegistryPackage;
  PreviousSize: Int64;
  Stream: TStream;
  Path: string;
begin
  Sizes := TDictionary<string, Int64>.Create;
  try
    for Package in APackages do
    begin
      if Assigned(AProgress) then AProgress;
      if Sizes.TryGetValue(Package.ArchiveHash, PreviousSize) then
      begin
        if PreviousSize <> Package.ArchiveSize then
          raise ELWPTRegistryError.CreateStable('registry_archive_size_conflict',
            'authenticated records disagree on the size of ' + Package.ArchiveHash);
        Continue;
      end;
      Path := IncludeTrailingPathDelimiter(ADirectory) + RegistryDigestHex(Package.ArchiveHash);
      try
        Stream := OpenRegistryFileWithoutFollowingLinks(Path);
      except
        on ELWPTRegistryFileOpenError do
          raise ELWPTRegistryError.CreateStable('state_missing',
            'cannot open archive ' + Package.ArchiveHash);
      end;
      try
        try
          VerifyRegistryArtifact(Package, Stream, AProgress);
        except
          on E: ELWPTRegistryError do
            if RegistryErrorCode(E.Message) = 'object_hash_mismatch' then
              raise ELWPTRegistryError.CreateStable('object_hash_mismatch',
                'archive does not match the signed record for ' + Package.ArchiveHash)
            else raise;
        end;
      finally
        Stream.Free;
      end;
      Sizes.Add(Package.ArchiveHash, Package.ArchiveSize);
    end;
  finally
    Sizes.Free;
  end;
end;

end.

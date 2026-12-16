{ LWPT.Registry.StoredArchives — check the distinct objects in an accepted
  origin or mirror proof without imposing synchronization transfer limits. }
unit LWPT.Registry.StoredArchives;

{$I Shared.inc}
{$J-}

interface

uses
  LWPT.Core,
  LWPT.Registry.Verification;

type
  TLWPTArchiveIndexes = array of Integer;

{ Check the entire authenticated plan before opening or transferring
  anything. Keep the first record for each digest, in input order. }
function DistinctRegistryArchives(const APackages: TLWPTRegistryPackageArray;
  const AProgress: TSHA256Progress): TLWPTArchiveIndexes;

procedure VerifyStoredArchives(const ADirectory: string;
  const APackages: TLWPTRegistryPackageArray; const AProgress: TSHA256Progress);

implementation

uses
  Classes,
  Generics.Collections,
  SysUtils,

  LWPT.Registry.Filesystem,
  LWPT.Registry.Store;

function DistinctRegistryArchives(const APackages: TLWPTRegistryPackageArray;
  const AProgress: TSHA256Progress): TLWPTArchiveIndexes;
var
  Sizes: TDictionary<string, Int64>;
  Index: Integer;
  PreviousSize: Int64;
  Package: TLWPTRegistryPackage;
begin
  SetLength(Result, Length(APackages));
  Sizes := TDictionary<string, Int64>.Create;
  try
    for Index := 0 to High(APackages) do
    begin
      if Assigned(AProgress) then AProgress;
      Package := APackages[Index];
      if Sizes.TryGetValue(Package.ArchiveHash, PreviousSize) then
      begin
        if PreviousSize <> Package.ArchiveSize then
          raise ELWPTRegistryError.CreateStable('registry_archive_size_conflict',
            'authenticated records disagree on the size of ' + Package.ArchiveHash);
        Continue;
      end;
      Result[Sizes.Count] := Index;
      Sizes.Add(Package.ArchiveHash, Package.ArchiveSize);
    end;
    SetLength(Result, Sizes.Count);
  finally
    Sizes.Free;
  end;
end;

procedure VerifyStoredArchives(const ADirectory: string;
  const APackages: TLWPTRegistryPackageArray; const AProgress: TSHA256Progress);
var
  Index: Integer;
  Package: TLWPTRegistryPackage;
  Stream: TStream;
  Path: string;
begin
  for Index in DistinctRegistryArchives(APackages, AProgress) do
  begin
    if Assigned(AProgress) then AProgress;
    Package := APackages[Index];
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
  end;
end;

end.

{ LWPT.Registry.OriginProof — exercise a fresh client's metadata reads
  against a candidate checkpoint without publishing it or making requests. }
unit LWPT.Registry.OriginProof;

{$I Shared.inc}
{$J-}

interface

uses
  SysUtils,

  LWPT.Core,
  LWPT.Registry.Store,
  LWPT.Registry.Verification;

function VerifyOriginProof(const AStore: TLWPTRegistryStore;
  const AState: TLWPTRegistryState; const ATrust: TLWPTRegistryTrust;
  const ACheckpoint, ASignature: TBytes; const ASource: TLWPTRegistryDocumentSource;
  const ALimits: TLWPTRegistryVerificationLimits;
  const AProgress: TSHA256Progress): TLWPTVerifiedRegistry;

implementation

uses
  Classes,
  StrUtils,

  LWPT.Registry.Client,
  LWPT.Registry.Control;

type
  TLWPTOriginAcquisition = class(TLWPTRegistryAcquisition)
  private
    FStore: TLWPTRegistryStore;
    FState: TLWPTRegistryState;
    FCheckpoint, FSignature: TBytes;
    FSequences: TStringList;
    FOffset: Integer;
    FProgress: TSHA256Progress;
    function RotationPage(const APath: string): TBytes;
  protected
    function Fetch(const AURL, AMediaType: string;
      const AMaximumBytes: Int64): TBytes; override;
  public
    destructor Destroy; override;
  end;

destructor TLWPTOriginAcquisition.Destroy;
begin
  FSequences.Free;
  inherited Destroy;
end;

function TLWPTOriginAcquisition.RotationPage(const APath: string): TBytes;
var
  Last: Int64;
  Cursor: string;
begin
  { The local reader always starts at the original key. Use the very
    same page size, cursor and serialization as a newly seeded mirror. }
  if FSequences = nil then FSequences := FStore.RotationSequences(FState, FProgress);
  Last := 0;
  Cursor := '';
  if FOffset > 0 then
  begin
    Last := StrToInt64(FSequences[FOffset - 1]);
    Cursor := RegistryRotationCursor(Identity, 0, Last);
  end;
  if APath <> RegistryRotationsRoute + RegistryRotationQuery(0, RegistryRotationPageLimit, Cursor) then
    raise ELWPTRegistryError.CreateStable('rotation_chain_invalid',
      'unexpected request for a local rotation page');
  Result := RegistryRotationPageBody(FStore.Config, FSequences,
    0, Last, RegistryRotationPageLimit);
  Inc(FOffset, RegistryRotationPageLimit);
  if FOffset > FSequences.Count then FOffset := FSequences.Count;
end;

function TLWPTOriginAcquisition.Fetch(const AURL, AMediaType: string;
  const AMaximumBytes: Int64): TBytes;
var
  Path, KeyID: string;
begin
  if Assigned(FProgress) then FProgress;
  if AURL = Contact + RegistryDiscoveryRoute then
    Exit(RegistryDiscoveryBody(FStore.Config));
  if not StartsStr(Contact + RegistryAPIPrefix, AURL) then
    raise ELWPTRegistryError.CreateStable('registry_discovery_scope_mismatch',
      'unexpected origin document request');
  Path := Copy(AURL, Length(Contact) + 1, MaxInt);
  { Publication adds fields to capabilities. Reserve room for that larger
    document even when the origin currently has no publication tokens. }
  if Path = RegistryCapabilitiesRoute then Exit(RegistryCapabilitiesBody(True));
  if Path = RegistryCheckpointRoute then Exit(FCheckpoint);
  if Path = RegistrySignatureRoute then Exit(FSignature);
  if StartsStr(RegistryRotationsRoute + '?', Path) then Exit(RotationPage(Path));
  if StartsStr(RegistryKeyPrefix, Path) and EndsStr(RegistryKeySuffix, Path) then
  begin
    KeyID := Copy(Path, Length(RegistryKeyPrefix) + 1,
      Length(Path) - Length(RegistryKeyPrefix) - Length(RegistryKeySuffix));
    Path := RegistryKeyStoragePath(KeyID);
  end
  else if StartsStr(RegistryRotationsRoute + '/', Path) then
    Path := Copy(Path, Length(RegistryAPIPrefix) + 1, MaxInt)
  else
    raise ELWPTRegistryError.CreateStable('registry_discovery_scope_mismatch',
      'unexpected origin resource');
  Result := FStore.LoadResource(Path, FProgress, AMaximumBytes, True);
end;

function VerifyOriginProof(const AStore: TLWPTRegistryStore;
  const AState: TLWPTRegistryState; const ATrust: TLWPTRegistryTrust;
  const ACheckpoint, ASignature: TBytes; const ASource: TLWPTRegistryDocumentSource;
  const ALimits: TLWPTRegistryVerificationLimits;
  const AProgress: TSHA256Progress): TLWPTVerifiedRegistry;
var
  Reader: TLWPTOriginAcquisition;
  Budget: TLWPTRegistryMetadataBudget;
begin
  Reader := nil;
  Budget := TLWPTRegistryMetadataBudget.Create(ALimits);
  try
    Reader := TLWPTOriginAcquisition.Create(Budget);
    Reader.FStore := AStore;
    Reader.FState := AState;
    Reader.FProgress := AProgress;
    Reader.FCheckpoint := ACheckpoint;
    Reader.FSignature := ASignature;
    Reader.Contact := AStore.Config.BaseURL;
    Reader.Identity := ATrust.Origin;
    Reader.TrustKeyId := ATrust.KeyId;
    Reader.TrustPublicKey := ATrust.PublicKey;
    Reader.AlwaysFetchRootKey := True;
    Reader.Acquire;
    { Check whether this head was acquirable at publication time. Restoring
      retained bytes does not require renewing an expired checkpoint. }
    Result := VerifyRegistryProof(Reader.Proof, ATrust,
      Default(TLWPTRegistryAcceptedState), Reader.Hint.PublishedAt,
      rvmAcquire, ASource, ALimits);
    if (Result.State.Sequence <> Int64(AState.Sequence))
      or (Result.State.Snapshot <> AState.SnapshotHash) then
      raise ELWPTRegistryError.CreateStable('state_corrupt',
        'verified checkpoint differs from the selected snapshot');
  finally
    Reader.Free;
    Budget.Free;
  end;
end;

end.

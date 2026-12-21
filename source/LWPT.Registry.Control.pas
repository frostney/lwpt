{ LWPT.Registry.Control — the same discovery, capability and rotation
  documents for local origin verification and HTTP readers. }
unit LWPT.Registry.Control;

{$I Shared.inc}
{$J-}

interface

uses
  Classes,
  SysUtils,

  LWPT.Core,
  LWPT.Registry.Store;

const
  RegistryDiscoveryRoute = '/.well-known/' + PROGRAM_NAME + '-registry';
  RegistryAPIPath = '/v1';
  RegistryAPIPrefix = RegistryAPIPath + '/';
  RegistryCapabilitiesRoute = RegistryAPIPrefix + 'capabilities';
  RegistryCheckpointRoute = RegistryAPIPrefix + 'checkpoints/latest.toml';
  RegistrySignatureRoute = RegistryAPIPrefix + 'checkpoints/latest.sig.toml';
  RegistryRotationsRoute = RegistryAPIPrefix + 'rotations';
  RegistryKeysPath = '/keys/';
  RegistryKeyPrefix = RegistryAPIPath + RegistryKeysPath;
  RegistryKeySuffix = '.toml';

function RegistryRotationQuery(const AAfter, ALimit: Int64;
  const ACursor: string): string;
function RegistryDiscoveryBody(const AConfig: TLWPTRegistryConfig): TBytes;
function RegistryCapabilitiesBody(const APublication: Boolean): TBytes;
function RegistryRotationCursor(const AOrigin: string;
  const AAfter, ASequence: Int64): string;
function RegistryRotationPageBody(const AConfig: TLWPTRegistryConfig;
  const ASequences: TStrings; const AAfter, ALast, ALimit: Int64): TBytes;

implementation

uses
  LWPT.Registry.Verification;

function RegistryRotationQuery(const AAfter, ALimit: Int64;
  const ACursor: string): string;
begin
  Result := '?after=' + IntToStr(AAfter) + '&limit=' + IntToStr(ALimit);
  if ACursor <> '' then Result := Result + '&cursor=' + RegistryQueryEncode(ACursor);
end;

function ControlBytes(const ABody: string): TBytes;
begin
  Result := TEncoding.UTF8.GetBytes(UnicodeString(ABody));
end;

function RegistryDiscoveryBody(const AConfig: TLWPTRegistryConfig): TBytes;
var
  RoleName: string;
begin
  RoleName := 'origin';
  if AConfig.Role = rrMirror then RoleName := 'mirror';
  Result := ControlBytes('schema = "' + PROGRAM_NAME
      + '-registry-discovery-v1"' + #10 + 'protocol = 1' + #10
      + 'origin = "' + AConfig.Identity + '"' + #10
      + 'base_url = "' + AConfig.BaseURL + '"' + #10
      + 'role = "' + RoleName + '"' + #10 + 'api = "' + AConfig.BaseURL
      + RegistryAPIPath + '"' + #10 + 'capabilities = "' + AConfig.BaseURL
      + RegistryCapabilitiesRoute + '"' + #10 + 'checkpoint = "'
      + AConfig.BaseURL + RegistryCheckpointRoute + '"' + #10
      + 'rotations = "' + AConfig.BaseURL + RegistryRotationsRoute + '"' + #10);
end;

function RegistryCapabilitiesBody(const APublication: Boolean): TBytes;
var
  Body: string;
begin
  Body := 'schema = "' + PROGRAM_NAME
    + '-registry-capabilities-v1"' + #10 + 'protocol = 1' + #10
    + 'hashes = ["sha256"]' + #10 + 'signatures = ["ed25519"]' + #10
    + 'schemas = ["' + PROGRAM_NAME + '-registry-capabilities-v1", "'
    + PROGRAM_NAME + '-registry-checkpoint-v1", "' + PROGRAM_NAME
    + '-registry-discovery-v1", "' + PROGRAM_NAME
    + '-registry-error-v1", "' + PROGRAM_NAME
    + '-registry-key-rotation-v1", "' + PROGRAM_NAME
    + '-registry-key-v1", "' + PROGRAM_NAME
    + '-registry-package-v1", "' + PROGRAM_NAME
    + '-registry-page-v1", "' + PROGRAM_NAME
    + '-registry-rotation-page-v1", "' + PROGRAM_NAME
    + '-registry-signature-v1", "' + PROGRAM_NAME
    + '-registry-snapshot-v1"]' + #10;
  if APublication then
    Body := Body + 'features = ["package-list-v1", "publication-v1", '
      + '"rotation-chain-v1", "snapshot-sync-v1"]' + #10
      + 'auth_schemes = ["bearer"]' + #10
  else
    Body := Body + 'features = ["package-list-v1", "rotation-chain-v1", '
      + '"snapshot-sync-v1"]' + #10 + 'auth_schemes = []' + #10;
  Body := Body + 'max_page_size = ' + IntToStr(RegistryRotationPageLimit)
    + #10;
  Result := ControlBytes(Body);
end;

function RegistryRotationCursor(const AOrigin: string;
  const AAfter, ASequence: Int64): string;
begin
  Result := SHA256Hex(ControlBytes(AOrigin + #10 + IntToStr(AAfter)
    + #10 + IntToStr(ASequence))) + '.' + IntToStr(ASequence);
end;

function RegistryRotationPageBody(const AConfig: TLWPTRegistryConfig;
  const ASequences: TStrings; const AAfter, ALast, ALimit: Int64): TBytes;
var
  Entry, NextCursor, Prefix, Body: string;
  Sequence, LastSequence: Int64;
  Count: Integer;
begin
  LastSequence := ALast;
  Count := 0;
  NextCursor := '';
  Body := 'schema = ' + RegistryTOMLQuote(PROGRAM_NAME + '-registry-rotation-page-v1') + #10
    + 'origin = ' + RegistryTOMLQuote(AConfig.Identity) + #10 + 'items = [';
  for Entry in ASequences do
  begin
    Sequence := StrToInt64(Entry);
    if Sequence <= LastSequence then Continue;
    if Count >= ALimit then
    begin
      NextCursor := RegistryRotationCursor(AConfig.Identity, AAfter, LastSequence);
      Break;
    end;
    if Count > 0 then Body := Body + ', ';
    Prefix := AConfig.BaseURL + RegistryAPIPrefix;
    Body := Body + '{ effective_sequence = ' + Entry
      + ', rotation = ' + RegistryTOMLQuote(Prefix + RegistryRotationPath(Sequence,
        RegistryRotationDocumentSuffix))
      + ', old_signature = ' + RegistryTOMLQuote(Prefix + RegistryRotationPath(Sequence,
        RegistryRotationOldSignatureSuffix))
      + ', new_signature = ' + RegistryTOMLQuote(Prefix + RegistryRotationPath(Sequence,
        RegistryRotationNewSignatureSuffix)) + ' }';
    Inc(Count);
    LastSequence := Sequence;
  end;
  Body := Body + ']' + #10 + 'next_cursor = ' + RegistryTOMLQuote(NextCursor) + #10;
  Result := ControlBytes(Body);
end;

end.

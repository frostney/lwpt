program LWPT.Registry.Store.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  cthreads,
  {$ENDIF}
  Classes,
  SysUtils,
  {$IF DEFINED(MSWINDOWS) OR DEFINED(DARWIN) OR DEFINED(FREEBSD)}
  Process,
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Windows,
  {$ENDIF}
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}

  LWPT.Core,
  LWPT.ProducerLease,
  LWPT.Registry.Control,
  LWPT.Registry.Filesystem,
  LWPT.Registry.Server,
  LWPT.Registry.Server.NetworkFramework,
  LWPT.Registry.Store,
  LWPT.Registry.StoredArchives,
  LWPT.Registry.Verification,
  LWPT.Registry.Writes,
  TransportSecurity,
  TestingPascalLibrary,
  Tests.LwptSubprocess,
  Tests.ProcessSupport,
  Tests.Scratch;

{$IFDEF FREEBSD}
function PathLimit(APath: PAnsiChar; AName: LongInt): PtrInt; cdecl;
  external 'c' name 'pathconf';
{$ENDIF}

const
  INITIAL_TIME = '2026-08-23T10:00:00Z';
  SECOND_TIME = '2026-08-23T11:00:00Z';

type
  TReaderThread = class(TThread)
  private
    FStore: TLWPTRegistryStore;
    FFailure: string;
  protected
    procedure Execute; override;
  public
    constructor Create(AStore: TLWPTRegistryStore);
    property Failure: string read FFailure;
  end;

  TPublisherThread = class(TThread)
  private
    FStore: TLWPTRegistryStore;
    FFailure: string;
  protected
    procedure Execute; override;
  public
    constructor Create(AStore: TLWPTRegistryStore);
    property Failure: string read FFailure;
  end;

  TRecoveryThread = class(TThread)
  private
    FFailure: string;
    FRoot: string;
  protected
    procedure Execute; override;
  public
    constructor Create(const ARoot: string);
    property Failure: string read FFailure;
  end;

procedure SetFailurePoint(const AValue: string);
begin
  SetRegistryFailurePointForTesting(AValue);
end;

procedure ReplaceFileWithSameLength(const APath: string;
  const AByte: Byte);
var
  Buffer: TBytes;
  Existing, Replacement: TFileStream;
  ReplacementPath: string;
begin
  Existing := TFileStream.Create(APath, fmOpenRead or fmShareDenyNone);
  try
    if Existing.Size > MaxInt then
      raise Exception.Create('test replacement exceeds addressable memory');
    SetLength(Buffer, Integer(Existing.Size));
  finally
    Existing.Free;
  end;
  if Length(Buffer) > 0 then FillChar(Buffer[0], Length(Buffer), AByte);
  ReplacementPath := APath + '.same-length-replacement';
  Replacement := TFileStream.Create(ReplacementPath, fmCreate);
  try
    if Length(Buffer) > 0 then
      Replacement.WriteBuffer(Buffer[0], Length(Buffer));
  finally
    Replacement.Free;
  end;
  if not AtomicReplaceFile(ReplacementPath, APath) then
    raise Exception.Create('could not install same-length test replacement');
end;

procedure ReplaceFileWithSize(const APath: string; const ASize: Int64);
var
  Replacement: TFileStream;
  ReplacementPath: string;
begin
  ReplacementPath := APath + '.sized-replacement';
  Replacement := TFileStream.Create(ReplacementPath, fmCreate);
  try
    Replacement.Size := ASize;
  finally
    Replacement.Free;
  end;
  if not AtomicReplaceFile(ReplacementPath, APath) then
    raise Exception.Create('could not install sized test replacement');
end;

{$IFDEF MSWINDOWS}
const
  FSCTL_SET_SPARSE_LWPT = $000900C4;

procedure MarkTestFileSparse(AStream: TFileStream);
var
  ErrorCode, Returned: DWORD;
begin
  if Windows.DeviceIoControl(AStream.Handle, FSCTL_SET_SPARSE_LWPT, nil, 0,
    nil, 0, Returned, nil) then Exit;
  ErrorCode := Windows.GetLastError;
  raise Exception.CreateFmt('failed to mark oversized fixture sparse (%d)',
    [ErrorCode]);
end;

function TryCreateWindowsJunction(const ALinkDirectory,
  ALinkTarget: string): Boolean;
var
  CommandInterpreter: string;
  ProcessInstance: TProcess;
begin
  Result := False;
  CommandInterpreter := SysUtils.GetEnvironmentVariable('COMSPEC');
  if CommandInterpreter = '' then CommandInterpreter := 'cmd.exe';
  ProcessInstance := TProcess.Create(nil);
  try
    ProcessInstance.Executable := CommandInterpreter;
    ProcessInstance.Parameters.Add('/C');
    ProcessInstance.Parameters.Add('mklink /J "'
      + StringReplace(ALinkDirectory, '/', '\', [rfReplaceAll]) + '" "'
      + StringReplace(ALinkTarget, '/', '\', [rfReplaceAll]) + '"');
    try
      ProcessInstance.Execute;
      { A cmd.exe past the deadline is ended and raises, so the junction is
        reported as not created. }
      Result := FinishChild(ProcessInstance,
        CHILD_COMPLETION_TIMEOUT_MILLISECONDS, 'mklink') = 0;
    except
      Result := False;
    end;
  finally
    ProcessInstance.Free;
  end;
end;

procedure RemoveWindowsJunctionIfPresent(const ALinkDirectory: string);
var
  ErrorCode: DWORD;
begin
  if Windows.RemoveDirectoryW(PWideChar(UnicodeString(ALinkDirectory))) then
    Exit;
  ErrorCode := Windows.GetLastError;
  if ErrorCode in [Windows.ERROR_FILE_NOT_FOUND,
     Windows.ERROR_PATH_NOT_FOUND] then Exit;
  raise Exception.CreateFmt('failed to remove registry junction fixture (%d)',
    [ErrorCode]);
end;
{$ENDIF}

type
  TRegistryStoreContract = class(TTestSuite)
  private
    FScratch: string;
    FResourceProgressCalls: Integer;
    FObservedRenewalGuard: Boolean;
    FMoveAttempted: Boolean;
    procedure CheckResourceProgress;
    procedure CheckStateProgress;
    procedure CheckRenewalGuard;
    procedure MoveCommitDirectory;
    function DefaultConfig: TLWPTRegistryConfig;
    function IndexPath(const AName: string): string;
    function InitializeStore: TLWPTRegistryStore;
    function PublishExample(AStore: TLWPTRegistryStore;
      const AByte: Byte): TLWPTRegistryState;
  protected
    procedure BeforeEach; override;
    procedure AfterAll; override;
  public
    procedure SetupTests; override;
    procedure TestDefaultIdentityIsDeterministic;
    procedure TestDefaultIdentitySurvivesHTTPSReconfiguration;
    procedure TestExplicitIdentitySurvivesReconfiguration;
    procedure TestPlainHTTPRejectsRemoteBinding;
    procedure TestInvalidConfigurationLeavesFreshRootUncommitted;
    procedure TestCommittedInitializationMarkerIsReconciled;
    procedure TestInitialCheckpointVerifiesAfterRestart;
    procedure TestPublicationIsImmutableAndIdempotent;
    procedure TestVersionIndexRetainsEveryPublishedVersion;
    procedure TestReservedPackageNameUsesPortableIndexKey;
    procedure TestIncompleteInitializationIsRecovered;
    procedure TestOversizedInitializationMarkerIsRejected;
    procedure TestPlainResourceSendChecksDeadlineAfterShortWrites;
    procedure TestCallerOwnedRootIsPreserved;
    procedure TestInitializationUsesAnOperatingSystemLease;
    procedure TestRecoveryClearsIncompleteStaging;
    procedure TestCheckpointCrashDoesNotActivatePublication;
    procedure TestActivationCrashRebuildsDerivedIndex;
    procedure TestCheckpointRenewsWithoutNewSequence;
    procedure TestOriginSignsOnlyTheMaximumLifetime;
    procedure TestRegistryPathsRejectLinks;
    procedure TestRegistryCreatePreservesExistingFile;
    procedure TestRegistryLeaseRetirement;
    procedure TestActivationRechecksDirectory;
    procedure TestRegistryDirectoryPermissions;
    {$IFDEF FREEBSD}
    procedure TestRegistryAccessListGrant;
    {$ENDIF}
    procedure TestCanonicalURLValidation;
    procedure TestConfiguredEncodedBasePathRoutes;
    procedure TestUnsupportedListenerFamilyFailsDuringInitialization;
    procedure TestSigningSeedIsPrivateFromCreation;
    procedure TestServerRejectsCorruptContentAddressedBytes;
    procedure TestLargeResourceUsesStreamedDescriptor;
    procedure TestOversizedResourceIsRejectedBeforeHashing;
    procedure TestResourceOpenRejectsUnsafeFilesystemKinds;
    procedure TestNetworkFrameworkBlockABI;
    procedure TestNetworkFrameworkTeardownOrdering;
    procedure TestNetworkFrameworkCleanupFailureSemantics;
    procedure TestDarwinTLSTransportSelection;
    procedure TestDarwinKernelRelease;
    procedure TestDarwinListenerCapabilitySelection;
    procedure TestServerErrorsConformToWireContract;
    procedure TestRenewalErrorDoesNotDiscloseStorePath;
    procedure TestServerDiscoveryIsTruthful;
    procedure TestCheckpointResponsesRequireRevalidation;
    procedure TestReadersObserveCompleteStateDuringPublication;
    procedure TestTamperedSignatureHasStableDiagnostic;
    procedure TestRotationFailureDoesNotPublish;
    procedure TestRotationActivationRetryAndSeedSelection;
    procedure TestPublicationRefusesUnservableHead;
    procedure TestClientProofBudget;
    procedure TestReconfigurationExcludesWriters;
    procedure TestOversizedRecoveryDocument;
    procedure TestRenewalProofBytes;
    procedure TestArchiveRestore;
    procedure TestOriginHistoryIsVerifiedOncePerHead;
  end;

procedure TRegistryStoreContract.TestDarwinTLSTransportSelection;
begin
  Expect<TRegistryDarwinTLSTransport>(
    RegistryDarwinTLSTransportForKernelMajor(24)).ToBe(
      rdttSecureTransport);
  Expect<TRegistryDarwinTLSTransport>(
    RegistryDarwinTLSTransportForKernelMajor(25)).ToBe(
      rdttNetworkFramework);
  Expect<TRegistryDarwinTLSTransport>(
    RegistryDarwinTLSTransportForKernelMajor(26)).ToBe(
      rdttNetworkFramework);
end;

procedure TRegistryStoreContract.TestDarwinKernelRelease;
{$IFDEF DARWIN}
var
  RuntimeMajor: Cardinal;
{$ENDIF}
  procedure ExpectRejected(const ARelease: string);
  var
    Diagnostic: string;
  begin
    Diagnostic := '';
    try
      RegistryDarwinKernelReleaseMajorForTesting(ARelease);
    except
      on E: Exception do Diagnostic := E.Message;
    end;
    Expect<Boolean>(Diagnostic = 'tls_configuration: could not determine '
      + 'the Darwin kernel release').ToBe(True);
  end;
begin
  Expect<Cardinal>(RegistryDarwinKernelReleaseMajorForTesting(
    '24.6.0')).ToBe(24);
  Expect<Cardinal>(RegistryDarwinKernelReleaseMajorForTesting(
    '25.0.0')).ToBe(25);
  ExpectRejected('');
  ExpectRejected('0.0.0');
  ExpectRejected('24');
  ExpectRejected('24.6');
  ExpectRejected('24.6.0.1');
  ExpectRejected('24..0');
  ExpectRejected('24.a.0');
  ExpectRejected('-24.6.0');
  ExpectRejected('4294967296.0.0');
  ExpectRejected('24.4294967296.0');
  ExpectRejected('24.0.4294967296');
  {$IFDEF DARWIN}
  RuntimeMajor := RegistryDarwinKernelReleaseMajor;
  Expect<Boolean>(RuntimeMajor >= 24).ToBe(True);
  if RuntimeMajor >= 25 then
    Expect<TRegistryDarwinTLSTransport>(
      RegistryDarwinTLSTransportForKernelMajor(RuntimeMajor)).ToBe(
        rdttNetworkFramework)
  else
    Expect<TRegistryDarwinTLSTransport>(
      RegistryDarwinTLSTransportForKernelMajor(RuntimeMajor)).ToBe(
        rdttSecureTransport);
  {$ENDIF}
end;

procedure TRegistryStoreContract.TestDarwinListenerCapabilitySelection;
begin
  Expect<Boolean>(RegistryDarwinListenAddressSupportedForKernelMajor(
    'localhost', 24)).ToBe(True);
  Expect<Boolean>(RegistryDarwinListenAddressSupportedForKernelMajor(
    '127.0.0.1', 24)).ToBe(True);
  Expect<Boolean>(RegistryDarwinListenAddressSupportedForKernelMajor(
    '::1', 24)).ToBe(False);
  Expect<Boolean>(RegistryDarwinListenAddressSupportedForKernelMajor(
    'registry.example.com', 24)).ToBe(False);
  Expect<Boolean>(RegistryDarwinListenAddressSupportedForKernelMajor(
    '::1', 25)).ToBe(True);
end;

constructor TReaderThread.Create(AStore: TLWPTRegistryStore);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FStore := AStore;
end;

constructor TPublisherThread.Create(AStore: TLWPTRegistryStore);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FStore := AStore;
end;

constructor TRecoveryThread.Create(const ARoot: string);
begin
  inherited Create(True);
  FreeOnTerminate := False;
  FRoot := ARoot;
end;

procedure TRecoveryThread.Execute;
var
  Store: TLWPTRegistryStore;
begin
  Store := nil;
  try
    Store := TLWPTRegistryStore.Create(FRoot);
  except
    on E: Exception do FFailure := E.Message;
  end;
  Store.Free;
end;

procedure TRegistryStoreContract.CheckResourceProgress;
begin
  Inc(FResourceProgressCalls);
  if FResourceProgressCalls > 2 then
    raise ELWPTRegistryError.CreateStable('test_resource_cancelled',
      'resource verification cancellation was observed');
end;

procedure TRegistryStoreContract.CheckStateProgress;
begin
  Inc(FResourceProgressCalls);
  if FResourceProgressCalls > 4 then
    raise ELWPTRegistryError.CreateStable('connection_deadline',
      'test deadline expired during committed-state verification');
end;

procedure TRegistryStoreContract.CheckRenewalGuard;
var
  Coordinator: TLWPTProducerLeaseCoordinator;
  Guard: TObject;
  Snapshot: TLWPTProducerLeaseSnapshot;
begin
  if FObservedRenewalGuard then Exit;
  Coordinator := RegistryLeaseCoordinator(FScratch);
  try
    Guard := Coordinator.TryAcquireGuard('registry-publication');
    try
      if Assigned(Guard) then Fail('checkpoint renewal must hold the publication guard');
    finally
      Guard.Free;
    end;
    if Coordinator.Snapshot('registry-publication', Snapshot) then
      Fail('checkpoint renewal must not start a producer heartbeat');
    FObservedRenewalGuard := True;
  finally
    Coordinator.Free;
  end;
end;

procedure TPublisherThread.Execute;
var
  Publication: TLWPTRegistryPublication;
begin
  try
    Publication.Name := 'example-lib';
    Publication.Version := '1.0.0';
    Publication.PublishedAt := SECOND_TIME;
    SetLength(Publication.Archive, 1024 * 1024);
    FillChar(Publication.Archive[0], Length(Publication.Archive), $51);
    FStore.Publish(Publication);
  except
    on E: Exception do FFailure := E.Message;
  end;
end;

procedure TReaderThread.Execute;
var
  Index: Integer;
  State: TLWPTRegistryState;
begin
  try
    for Index := 1 to 25 do
    begin
      State := FStore.LoadCurrentState;
      FStore.LoadResource('snapshots/sha256/'
        + Copy(State.SnapshotHash, Length('sha256:') + 1, MaxInt)
        + '.toml');
      FStore.LoadResource(State.CheckpointPath);
      FStore.LoadResource(State.SignaturePath);
    end;
  except
    on E: Exception do FFailure := E.Message;
  end;
end;

function TRegistryStoreContract.DefaultConfig: TLWPTRegistryConfig;
begin
  Result := RegistryConfiguration('', REGISTRY_DEFAULT_BASE_URL,
    REGISTRY_DEFAULT_LISTEN_ADDRESS, REGISTRY_DEFAULT_PORT, '', '');
end;

function TRegistryStoreContract.IndexPath(const AName: string): string;
begin
  Result := FScratch + '/indexes/sha256/'
    + SHA256Hex(TEncoding.UTF8.GetBytes(AName)) + '.toml';
end;

function TRegistryStoreContract.InitializeStore: TLWPTRegistryStore;
begin
  Result := TLWPTRegistryStore.Initialize(FScratch, DefaultConfig,
    INITIAL_TIME);
end;

function TRegistryStoreContract.PublishExample(AStore: TLWPTRegistryStore;
  const AByte: Byte): TLWPTRegistryState;
var
  Publication: TLWPTRegistryPublication;
begin
  Publication.Name := 'example-lib';
  Publication.Version := '1.0.0';
  Publication.PublishedAt := SECOND_TIME;
  SetLength(Publication.Archive, 1024 * 1024);
  FillChar(Publication.Archive[0], Length(Publication.Archive), AByte);
  AStore.Publish(Publication);
  Result := AStore.LoadCurrentState;
end;

procedure TRegistryStoreContract.BeforeEach;
begin
  if FScratch <> '' then RecursiveDelete(FScratch);
  FScratch := CreateScratchRoot('registry-store');
  FObservedRenewalGuard := False;
end;

procedure TRegistryStoreContract.AfterAll;
begin
  if FScratch <> '' then RecursiveDelete(FScratch);
end;

procedure TRegistryStoreContract.TestDefaultIdentityIsDeterministic;
var
  FirstState: TLWPTRegistryState;
  Store: TLWPTRegistryStore;
begin
  Store := InitializeStore;
  try
    Expect<string>(Store.Config.Identity).ToBe(REGISTRY_DEFAULT_BASE_URL);
    FirstState := Store.LoadCurrentState;
    Expect<Int64>(FirstState.Sequence).ToBe(1);
  finally
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestDefaultIdentitySurvivesHTTPSReconfiguration;
var
  Config: TLWPTRegistryConfig;
  Store: TLWPTRegistryStore;
begin
  Store := InitializeStore;
  Store.Free;
  Config := RegistryConfiguration('', 'https://moved.example', 'localhost',
    8443, FScratch + '/identity.p12', 'REGISTRY_PASSWORD');
  Store := TLWPTRegistryStore.Initialize(FScratch, Config, SECOND_TIME);
  try
    Expect<string>(Store.Config.Identity).ToBe(REGISTRY_DEFAULT_BASE_URL);
    Expect<string>(Store.Config.BaseURL).ToBe('https://moved.example');
  finally
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestExplicitIdentitySurvivesReconfiguration;
var
  Config: TLWPTRegistryConfig;
  Store: TLWPTRegistryStore;
begin
  Config := RegistryConfiguration('https://identity.example',
    'https://origin.example', '0.0.0.0', 8443, 'identity.p12',
    'REGISTRY_PASSWORD');
  Store := TLWPTRegistryStore.Initialize(FScratch, Config, INITIAL_TIME);
  Store.Free;
  Config.Identity := '';
  Config.BaseURL := 'https://moved.example';
  Config.Port := 9443;
  Store := TLWPTRegistryStore.Initialize(FScratch, Config, SECOND_TIME);
  try
    Expect<string>(Store.Config.Identity).ToBe('https://identity.example');
    Expect<string>(Store.Config.BaseURL).ToBe('https://moved.example');
    Expect<Integer>(Store.Config.Port).ToBe(9443);
  finally
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestPlainHTTPRejectsRemoteBinding;
var
  Config: TLWPTRegistryConfig;
  Diagnostic: string;
  Store: TLWPTRegistryStore;
begin
  Config := RegistryConfiguration('', REGISTRY_DEFAULT_BASE_URL,
    '0.0.0.0', REGISTRY_DEFAULT_PORT, '', '');
  Diagnostic := '';
  Store := nil;
  try
    Store := TLWPTRegistryStore.Initialize(FScratch, Config, INITIAL_TIME);
  except
    on E: Exception do Diagnostic := E.Message;
  end;
  Store.Free;
  Expect<Boolean>(Pos('insecure_transport:', Diagnostic) = 1).ToBe(True);
end;

procedure TRegistryStoreContract.TestInvalidConfigurationLeavesFreshRootUncommitted;
var
  Config: TLWPTRegistryConfig;
  Diagnostic: string;
  Store: TLWPTRegistryStore;
begin
  Config := RegistryConfiguration('', 'https://localhost:9417',
    REGISTRY_DEFAULT_LISTEN_ADDRESS, REGISTRY_DEFAULT_PORT,
    ExpandFileName(FScratch + '/certificate.p12'), 'TLS_PASSWORD' + #1);
  Diagnostic := '';
  Store := nil;
  try
    Store := TLWPTRegistryStore.Initialize(FScratch, Config, INITIAL_TIME);
  except
    on E: Exception do Diagnostic := E.Message;
  end;
  Store.Free;
  Expect<Boolean>(Pos('invalid_configuration:', Diagnostic) = 1).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/registry.toml')).ToBe(False);
  Expect<Boolean>(FileExists(FScratch + '/keys/root.seed')).ToBe(False);
  Expect<Boolean>(DirectoryExists(FScratch + '/keys')).ToBe(False);
  Expect<Boolean>(DirectoryExists(FScratch + '/snapshots')).ToBe(False);
  Expect<Boolean>(DirectoryExists(FScratch + '/checkpoints')).ToBe(False);
  Expect<Boolean>(DirectoryExists(FScratch + '/state')).ToBe(False);
  Expect<Boolean>(FileExists(FScratch + '/.initializing')).ToBe(False);
  Store := TLWPTRegistryStore.Initialize(FScratch, DefaultConfig,
    INITIAL_TIME);
  Store.Free;
  Store := TLWPTRegistryStore.Create(FScratch);
  try
    Expect<string>(Store.Config.Identity).ToBe(REGISTRY_DEFAULT_BASE_URL);
    Expect<Int64>(Store.LoadCurrentState.Sequence).ToBe(1);
  finally
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestCommittedInitializationMarkerIsReconciled;
var
  Diagnostic: string;
  Store: TLWPTRegistryStore;
begin
  SetFailurePoint('initialization-activation');
  Diagnostic := '';
  Store := nil;
  try
    Store := TLWPTRegistryStore.Initialize(FScratch, DefaultConfig,
      INITIAL_TIME);
  except
    on E: Exception do Diagnostic := E.Message;
  end;
  Store.Free;
  SetFailurePoint('');
  Expect<Boolean>(Pos('injected_registry_failure:', Diagnostic) = 1)
    .ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/registry.toml')).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/.initializing')).ToBe(True);
  Store := TLWPTRegistryStore.Initialize(FScratch, DefaultConfig,
    SECOND_TIME);
  try
    Expect<Int64>(Store.LoadCurrentState.Sequence).ToBe(1);
    Expect<Boolean>(FileExists(FScratch + '/.initializing')).ToBe(False);
  finally
    Store.Free;
    SetFailurePoint('');
  end;
end;

procedure TRegistryStoreContract.TestInitialCheckpointVerifiesAfterRestart;
var
  FirstKey, SecondKey: string;
  Search: TSearchRec;
  Store: TLWPTRegistryStore;
begin
  Store := InitializeStore;
  Store.Free;
  Expect<Integer>(FindFirst(FScratch + '/keys/ed25519-*.toml', faAnyFile,
    Search)).ToBe(0);
  FirstKey := Search.Name;
  SysUtils.FindClose(Search);
  Store := TLWPTRegistryStore.Create(FScratch);
  Store.Free;
  Expect<Integer>(FindFirst(FScratch + '/keys/ed25519-*.toml', faAnyFile,
    Search)).ToBe(0);
  SecondKey := Search.Name;
  SysUtils.FindClose(Search);
  Expect<string>(SecondKey).ToBe(FirstKey);
end;

procedure TRegistryStoreContract.TestVersionIndexRetainsEveryPublishedVersion;
var
  IndexText: string;
  Publication: TLWPTRegistryPublication;
  Store: TLWPTRegistryStore;
begin
  Store := InitializeStore;
  try
    PublishExample(Store, $41);
    Publication.Name := 'example-lib';
    Publication.Version := '2.0.0';
    Publication.PublishedAt := '2026-08-23T12:00:00Z';
    SetLength(Publication.Archive, 128);
    FillChar(Publication.Archive[0], Length(Publication.Archive), $42);
    Store.Publish(Publication);
    IndexText := ReadBinaryFile(IndexPath('example-lib'));
    Expect<Boolean>(Pos('1.0.0=sha256:', IndexText) > 0).ToBe(True);
    Expect<Boolean>(Pos('2.0.0=sha256:', IndexText) > 0).ToBe(True);
    Expect<Int64>(Store.LoadCurrentState.Sequence).ToBe(3);
  finally
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestReservedPackageNameUsesPortableIndexKey;
var
  IndexText: string;
  Publication: TLWPTRegistryPublication;
  Store: TLWPTRegistryStore;
begin
  Store := InitializeStore;
  Publication.Name := 'con';
  Publication.Version := '1.0.0';
  Publication.PublishedAt := SECOND_TIME;
  SetLength(Publication.Archive, 32);
  FillChar(Publication.Archive[0], Length(Publication.Archive), $43);
  try
    Store.Publish(Publication);
    Expect<Boolean>(FileExists(IndexPath(Publication.Name))).ToBe(True);
    Expect<Boolean>(FileExists(FScratch + '/indexes/con.toml')).ToBe(False);
  finally
    Store.Free;
  end;
  Store := TLWPTRegistryStore.Create(FScratch);
  try
    IndexText := ReadBinaryFile(IndexPath(Publication.Name));
    Expect<Boolean>(Pos('name = "con"', IndexText) > 0).ToBe(True);
    Expect<Int64>(Store.LoadCurrentState.Sequence).ToBe(2);
  finally
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestIncompleteInitializationIsRecovered;
var
  Store: TLWPTRegistryStore;
begin
  EnsureScratchDirectories(FScratch + '/tmp');
  AtomicWriteBytes(FScratch + '/.initializing', FScratch + '/tmp',
    TEncoding.UTF8.GetBytes('registry initialization in progress' + #10));
  WriteTextFile(FScratch + '/tmp/uncommitted', 'partial');
  Store := InitializeStore;
  try
    Expect<Boolean>(FileExists(FScratch + '/tmp/uncommitted')).ToBe(False);
    Expect<Boolean>(FileExists(FScratch + '/.initializing')).ToBe(False);
    Expect<Int64>(Store.LoadCurrentState.Sequence).ToBe(1);
  finally
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestOversizedInitializationMarkerIsRejected;
var
  Diagnostic: string;
  Store: TLWPTRegistryStore;
begin
  WriteTextFile(FScratch + '/.initializing',
    'registry initialization in progress' + #10);
  ReplaceFileWithSize(FScratch + '/.initializing',
    Int64(MAX_REGISTRY_CONTROL_DOCUMENT_BYTES) + 1);
  Diagnostic := '';
  Store := nil;
  try
    Store := InitializeStore;
  except
    on E: Exception do Diagnostic := E.Message;
  end;
  Store.Free;
  Expect<Boolean>(Pos('state_corrupt:', Diagnostic) = 1).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/.initializing')).ToBe(True);
end;

procedure TRegistryStoreContract.
  TestPlainResourceSendChecksDeadlineAfterShortWrites;
var
  Data: array[0..7] of Byte;
  SendCalls: Integer;
  Stream: TMemoryStream;
begin
  FillChar(Data, SizeOf(Data), $5a);
  Stream := TMemoryStream.Create;
  try
    Stream.WriteBuffer(Data[0], SizeOf(Data));
    Stream.Position := 0;
    SendCalls := RegistrySendResourcePlainForTesting(Stream, 3, 0, 1, 1);
  finally
    Stream.Free;
  end;
  Expect<Integer>(SendCalls).ToBe(3);
end;

procedure TRegistryStoreContract.TestCallerOwnedRootIsPreserved;
var
  Diagnostic: string;
  Store: TLWPTRegistryStore;
begin
  WriteTextFile(FScratch + '/caller-data', 'keep me');
  Diagnostic := '';
  Store := nil;
  try
    Store := InitializeStore;
  except
    on E: Exception do Diagnostic := E.Message;
  end;
  Store.Free;
  Expect<Boolean>(Pos('origin_directory_not_empty:', Diagnostic) = 1)
    .ToBe(True);
  Expect<string>(Trim(ReadBinaryFile(FScratch + '/caller-data'))).ToBe('keep me');
end;

procedure TRegistryStoreContract.TestInitializationUsesAnOperatingSystemLease;
var
  Coordinator: TLWPTProducerLeaseCoordinator;
  Diagnostic: string;
  Lease: TLWPTProducerLease;
  Store: TLWPTRegistryStore;
begin
  Coordinator := TLWPTProducerLeaseCoordinator.Create(
    IncludeTrailingPathDelimiter(GetTempDir) + PROGRAM_NAME
    + '-registry-initialization-leases');
  Lease := Coordinator.TryAcquire(ExpandFileName(FScratch), 'test holder');
  try
    Expect<Boolean>(Assigned(Lease)).ToBe(True);
    Diagnostic := '';
    Store := nil;
    try
      Store := InitializeStore;
    except
      on E: Exception do Diagnostic := E.Message;
    end;
    Store.Free;
    Expect<Boolean>(Pos('initialization_locked:', Diagnostic) = 1).ToBe(True);
  finally
    Lease.Free;
    Coordinator.Free;
  end;
  Store := InitializeStore;
  Store.Free;
end;

procedure TRegistryStoreContract.TestCheckpointCrashDoesNotActivatePublication;
var
  Diagnostic: string;
  Store: TLWPTRegistryStore;
begin
  Store := InitializeStore;
  try
    SetFailurePoint('checkpoint');
    Diagnostic := '';
    try
      PublishExample(Store, $61);
    except
      on E: Exception do Diagnostic := E.Message;
    end;
    SetFailurePoint('');
    Expect<Boolean>(Pos('injected_registry_failure:', Diagnostic) = 1)
      .ToBe(True);
    Expect<Int64>(Store.LoadCurrentState.Sequence).ToBe(1);
  finally
    SetFailurePoint('');
    Store.Free;
  end;
  Store := TLWPTRegistryStore.Create(FScratch);
  try
    Expect<Boolean>(FileExists(FScratch + '/checkpoints/2.toml')).ToBe(False);
    Expect<Int64>(PublishExample(Store, $61).Sequence).ToBe(2);
  finally
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestActivationCrashRebuildsDerivedIndex;
var
  Diagnostic: string;
  Store: TLWPTRegistryStore;
begin
  Store := InitializeStore;
  try
    SetFailurePoint('activation');
    Diagnostic := '';
    try
      PublishExample(Store, $62);
    except
      on E: Exception do Diagnostic := E.Message;
    end;
    SetFailurePoint('');
    Expect<Boolean>(Pos('injected_registry_failure:', Diagnostic) = 1)
      .ToBe(True);
    Expect<Int64>(Store.LoadCurrentState.Sequence).ToBe(2);
    Expect<Boolean>(FileExists(IndexPath('example-lib')))
      .ToBe(False);
  finally
    SetFailurePoint('');
    Store.Free;
  end;
  Store := TLWPTRegistryStore.Create(FScratch);
  try
    Expect<Boolean>(FileExists(IndexPath('example-lib')))
      .ToBe(True);
    Expect<Int64>(PublishExample(Store, $62).Sequence).ToBe(2);
  finally
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestCheckpointRenewsWithoutNewSequence;
var
  Historical, Renewed: string;
  State: TLWPTRegistryState;
  Store: TLWPTRegistryStore;
begin
  Store := InitializeStore;
  try
    Historical := ReadBinaryFile(FScratch + '/checkpoints/1.toml');
    Store.EnsureFreshCheckpoint('2026-08-29T11:00:00Z', CheckRenewalGuard);
    Expect<Boolean>(FObservedRenewalGuard).ToBe(True);
    State := Store.LoadCurrentState;
    Expect<Int64>(State.Sequence).ToBe(1);
    Expect<Boolean>(Pos('checkpoints/renewals/sha256/',
      State.CheckpointPath) = 1).ToBe(True);
    Renewed := ReadBinaryFile(FScratch + '/' + State.CheckpointPath);
    Expect<Boolean>(Pos('expires_at = "2026-09-05T11:00:00Z"',
      Renewed) > 0).ToBe(True);
    Expect<string>(ReadBinaryFile(FScratch + '/checkpoints/1.toml'))
      .ToBe(Historical);
  finally
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestOriginSignsOnlyTheMaximumLifetime;
var
  Store: TLWPTRegistryStore;
  Checkpoint: TLWPTUntrustedRegistryCheckpoint;
  Lifetimes: array of Int64;

  procedure RecordLifetime;
  begin
    Checkpoint := InspectRegistryCheckpoint(Store.LoadResource(
      Store.LoadCurrentState.CheckpointPath));
    SetLength(Lifetimes, Length(Lifetimes) + 1);
    Lifetimes[High(Lifetimes)] := RegistryCheckpointLifetimeSeconds(
      Checkpoint.PublishedAt, Checkpoint.ExpiresAt);
  end;

var
  Lifetime: Int64;
begin
  Lifetimes := nil;
  Store := InitializeStore;
  try
    { Initialization, publication, renewal, and rotation all sign. }
    RecordLifetime;
    PublishExample(Store, $61);
    RecordLifetime;
    Store.EnsureFreshCheckpoint('2026-08-29T11:00:00Z');
    RecordLifetime;
    Store.RotateKey(Checkpoint.KeyId, '2026-08-29T12:00:00Z');
    RecordLifetime;
  finally
    Store.Free;
  end;
  Expect<Integer>(Length(Lifetimes)).ToBe(4);
  for Lifetime in Lifetimes do
    Expect<Int64>(Lifetime).ToBe(RegistryCheckpointMaximumLifetimeSeconds);
end;

procedure TRegistryStoreContract.TestRegistryPathsRejectLinks;
{$IFDEF UNIX}
var
  Diagnostic, RealRoot, SymlinkRoot: string;
  Store: TLWPTRegistryStore;
{$ENDIF}
begin
  EnsureScratchDirectories(FScratch + '/real');
  Expect<Boolean>(TryRemoveRegistryFile(FScratch, FScratch + '/real')).ToBe(False);
  Expect<Boolean>(DirectoryExists(FScratch + '/real')).ToBe(True);
  {$IFDEF UNIX}
  RealRoot := FScratch + '/real';
  SymlinkRoot := FScratch + '/linked';
  if FpSymlink(PChar(RealRoot), PChar(SymlinkRoot)) <> 0 then RaiseLastOSError;
  Diagnostic := '';
  Store := nil;
  try
    Store := TLWPTRegistryStore.Initialize(SymlinkRoot, DefaultConfig,
      INITIAL_TIME);
  except
    on E: Exception do Diagnostic := E.Message;
  end;
  Store.Free;
  Expect<Boolean>(Pos('registry_path_link:', Diagnostic) = 1).ToBe(True);
  Expect<Boolean>(RemoveDir(RealRoot)).ToBe(True);
  Diagnostic := '';
  try
    TryRemoveRegistryFile(FScratch, SymlinkRoot);
  except
    on E: ELWPTRegistryError do Diagnostic := RegistryErrorCode(E.Message);
  end;
  Expect<string>(Diagnostic).ToBe('registry_path_link');
  Expect<Boolean>(IsDirSymlinkOrJunction(SymlinkRoot)).ToBe(True);
  {$ENDIF}
end;

procedure TRegistryStoreContract.TestRegistryCreatePreservesExistingFile;
var
  Target, Diagnostic: string;
  {$IFDEF UNIX}
  Stage: TLWPTRegistryStage;
  {$ENDIF}
begin
  {$IFDEF UNIX}
  { A new file that got a second name before its commit is refused. }
  Stage := TLWPTRegistryStage.Open(FScratch, FScratch + '/tmp/linked');
  try
    MakeHardLink(FScratch + '/tmp/linked', FScratch + '/second');
    Diagnostic := '';
    try
      Stage.Commit(FScratch + '/committed', False);
    except
      on E: ELWPTRegistryError do Diagnostic := E.Message;
    end;
    Expect<string>(RegistryErrorCode(Diagnostic)).ToBe('state_write_failed');
    Expect<Boolean>(FileExists(FScratch + '/committed')).ToBe(False);
  finally
    Stage.Free;
  end;
  {$ENDIF}
  Target := FScratch + '/existing';
  RegistryWriteBytes(FScratch, Target, FScratch + '/tmp', BytesOf('first'), False);
  Diagnostic := '';
  try
    RegistryWriteBytes(FScratch, Target, FScratch + '/tmp', BytesOf('second'), False);
  except
    on E: ELWPTRegistryError do Diagnostic := E.Message;
  end;
  Expect<string>(RegistryErrorCode(Diagnostic)).ToBe('state_write_failed');
  {$IFDEF UNIX}
  Expect<Boolean>(Pos('errno ' + IntToStr(ESysEEXIST) + ')', Diagnostic) > 0).ToBe(True);
  {$ENDIF}
  Expect<Boolean>(Pos(FScratch, Diagnostic) = 0).ToBe(True);
  Expect<string>(ReadBinaryFile(Target)).ToBe('first');
end;

procedure TRegistryStoreContract.TestRegistryLeaseRetirement;
const
  Key = 'retirement';
var
  Coordinator: TLWPTProducerLeaseCoordinator;
  Guard: TObject;
  {$IFDEF MSWINDOWS}
  Directory, Digest: string;
  Reader: THandle;
  {$ENDIF}
begin
  Coordinator := RegistryLeaseCoordinator(FScratch);
  try
    Guard := Coordinator.TryAcquireGuard(Key);
    try
      Expect<Boolean>(Assigned(Guard)).ToBe(True);
      Expect<Boolean>(Coordinator.TryRetireKey(Key)).ToBe(False);
    finally
      Guard.Free;
    end;
    {$IFDEF MSWINDOWS}
    { The guard is available, but this reader does not share deletion.
      Retirement must report contention without losing the key. }
    Digest := SHA256Hex(BytesOf(Key));
    Directory := ExpandFileName(Coordinator.Root + '/sha256/' + Copy(Digest, 1, 2)
      + '/' + Copy(Digest, 3, MaxInt));
    Reader := Windows.CreateFileW(PWideChar(UnicodeString(Directory)), GENERIC_READ,
      FILE_SHARE_READ or FILE_SHARE_WRITE, nil, OPEN_EXISTING,
      FILE_FLAG_BACKUP_SEMANTICS, 0);
    if Reader = INVALID_HANDLE_VALUE then RaiseLastOSError;
    try
      Expect<Boolean>(Coordinator.TryRetireKey(Key)).ToBe(False);
      Expect<Boolean>(DirectoryExists(Directory)).ToBe(True);
    finally
      Windows.CloseHandle(Reader);
    end;
    {$ENDIF}
    Expect<Boolean>(Coordinator.TryRetireKey(Key)).ToBe(True);
    {$IFDEF MSWINDOWS}
    Expect<Boolean>(DirectoryExists(Directory)).ToBe(False);
    {$ENDIF}
  finally
    Coordinator.Free;
  end;
end;

procedure ReplaceActivationParent(const ADestination: string);
var
  Parent, Aside: string;
begin
  if ExtractFileName(ADestination) <> 'current.toml' then Exit;
  Parent := ExtractFileDir(ADestination);
  Aside := Parent + '-target';
  if not RenameFile(Parent, Parent + '-original') then
    raise Exception.Create('could not move activation fixture');
  {$IFDEF UNIX}
  if FpSymlink(PChar(Aside), PChar(Parent)) <> 0 then RaiseLastOSError;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  if not TryCreateWindowsJunction(Parent, Aside) then
    raise Exception.Create('could not create activation junction');
  {$ENDIF}
end;

procedure TRegistryStoreContract.MoveCommitDirectory;
begin
  FMoveAttempted := True;
  {$IFDEF UNIX}
  if not RenameFile(FScratch + '/held', FScratch + '/moved') then
    raise Exception.Create('could not move the checked directory');
  EnsureScratchDirectories(FScratch + '/held');
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Expect<Boolean>(RenameFile(FScratch + '/held', FScratch + '/moved')).ToBe(False);
  {$ENDIF}
end;

procedure TRegistryStoreContract.TestActivationRechecksDirectory;
var
  Store: TLWPTRegistryStore;
  Parent, Original, Target, Diagnostic, Before: string;
begin
  Store := InitializeStore;
  try
    Parent := IncludeTrailingPathDelimiter(FScratch) + 'state';
    Original := Parent + '-original';
    Target := Parent + '-target';
    Expect<Boolean>(CreateDir(Target)).ToBe(True);
    Before := SHA256File(Parent + '/current.toml');
    Diagnostic := '';
    RegistryBeforeCommitForTesting := ReplaceActivationParent;
    try
      try
        PublishExample(Store, $71);
      except
        on E: ELWPTRegistryError do Diagnostic := E.Message;
      end;
      Expect<Boolean>(IsDirSymlinkOrJunction(Parent)).ToBe(True);
      Expect<Boolean>(Pos('registry_path_link:', Diagnostic) = 1).ToBe(True);
      { RemoveDir succeeds only if no entry reached the target. }
      Expect<Boolean>(RemoveDir(Target)).ToBe(True);
      Expect<string>(SHA256File(Original + '/current.toml')).ToBe(Before);
    finally
      RegistryBeforeCommitForTesting := nil;
      if DirectoryExists(Original) then
      begin
        {$IFDEF UNIX}
        if IsDirSymlinkOrJunction(Parent) then SysUtils.DeleteFile(Parent);
        {$ENDIF}
        {$IFDEF MSWINDOWS}
        RemoveWindowsJunctionIfPresent(Parent);
        {$ENDIF}
        Expect<Boolean>(RenameFile(Original, Parent)).ToBe(True);
      end;
    end;
    Expect<string>(SHA256File(Parent + '/current.toml')).ToBe(Before);
    { Run after the last name check. Unix uses the original directory.
      Windows keeps the directory from moving until the commit finishes. }
    FMoveAttempted := False;
    RegistryWriteBytes(FScratch, FScratch + '/held/probe', FScratch + '/tmp',
      BytesOf('held'), True, False, MoveCommitDirectory);
    Expect<Boolean>(FMoveAttempted).ToBe(True);
    {$IFDEF UNIX}
    Expect<Boolean>(RemoveDir(FScratch + '/held')).ToBe(True);
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    Expect<Boolean>(RenameFile(FScratch + '/held', FScratch + '/moved')).ToBe(True);
    {$ENDIF}
    Expect<string>(ReadBinaryFile(FScratch + '/moved/probe')).ToBe('held');
  finally
    Store.Free;
  end;
end;

{$IFDEF FREEBSD}
{ The mode is still 0700. An access list grant alone must stop init. }
procedure TRegistryStoreContract.TestRegistryAccessListGrant;
var
  Change: TProcess;
  Diagnostic: string;
begin
  Change := TProcess.Create(nil);
  try
    Change.Executable := '/bin/setfacl';
    Change.Parameters.Add('-a');
    Change.Parameters.Add('0');
    Change.Parameters.Add('user:nobody:write_data::allow');
    Change.Parameters.Add(FScratch);
    Change.Execute;
    Expect<Integer>(FinishChild(Change, CHILD_COMPLETION_TIMEOUT_MILLISECONDS,
      'setfacl')).ToBe(0);
  finally
    Change.Free;
  end;
  Diagnostic := '';
  try
    InitializeStore.Free;
  except
    on E: ELWPTRegistryError do Diagnostic := E.Message;
  end;
  Expect<string>(RegistryErrorCode(Diagnostic)).ToBe('registry_directory_permissions');
end;
{$ENDIF}

procedure TRegistryStoreContract.TestRegistryDirectoryPermissions;
var
  Store: TLWPTRegistryStore;
  Nested, Suffix: string;

  {$IFDEF DARWIN}
  procedure ChangeGrant(const AAdd: Boolean);
  var
    Change: TProcess;
  begin
    Change := TProcess.Create(nil);
    try
      Change.Executable := '/bin/chmod';
      if AAdd then Change.Parameters.Add('+a')
      else Change.Parameters.Add('-a');
      Change.Parameters.Add('everyone allow add_file');
      Change.Parameters.Add(FScratch);
      Change.Execute;
      Expect<Integer>(FinishChild(Change, CHILD_COMPLETION_TIMEOUT_MILLISECONDS,
        'chmod')).ToBe(0);
    finally
      Change.Free;
    end;
  end;
  {$ENDIF}

  procedure ExpectRefusal(const AInitialize: Boolean);
  var
    Diagnostic: string;
    Opened: TLWPTRegistryStore;
  begin
    Diagnostic := '';
    Opened := nil;
    try
      if AInitialize then Opened := InitializeStore
      else Opened := TLWPTRegistryStore.Create(FScratch);
    except
      on E: ELWPTRegistryError do Diagnostic := E.Message;
    end;
    Opened.Free;
    Expect<Boolean>(Pos('registry_directory_permissions:', Diagnostic) = 1)
      .ToBe(True);
  end;

begin
  SetScratchDirectoryAccess(FScratch, True);
  try
    ExpectRefusal(True);
    Expect<Boolean>(FileExists(FScratch + '/keys/root.seed')).ToBe(False);
  finally
    SetScratchDirectoryAccess(FScratch, False);
  end;
  {$IFDEF DARWIN}
  { The mode is still 0700. An extended grant alone must stop init. }
  ChangeGrant(True);
  try
    ExpectRefusal(True);
  finally
    ChangeGrant(False);
  end;
  {$ENDIF}
  Store := InitializeStore;
  Store.Free;
  {$IFDEF MSWINDOWS}
  { Neither a deny entry nor an inherit-only entry grants access here.
    Use an empty leaf so the grant cannot affect child objects. }
  Nested := FScratch + '/audit/2000/01/01';
  EnsureScratchDirectories(Nested);
  SetScratchDirectoryACL(Nested,
    'D:P(D;;GW;;;AN)(A;;FA;;;OW)(A;;FA;;;SY)(A;OIIO;GW;;;WD)');
  try
    Store := TLWPTRegistryStore.Create(FScratch);
    Store.Free;
  finally
    SetScratchDirectoryAccess(Nested, False);
  end;
  {$ENDIF}
  { Fixed origin and mirror directories plus the variable-depth
    audit and producer lease layouts. }
  for Suffix in ['/snapshots/sha256', '/proofs/sha256', '/audit/2000/01/01',
    '/locks/sha256/ab/key/tmp'] do
  begin
    Nested := FScratch + Suffix;
    EnsureScratchDirectories(Nested);
    SetScratchDirectoryAccess(Nested, True);
    try
      ExpectRefusal(False);
      ExpectRefusal(True);
    finally
      SetScratchDirectoryAccess(Nested, False);
    end;
  end;
  Store := TLWPTRegistryStore.Create(FScratch);
  Store.Free;
end;

procedure TRegistryStoreContract.TestCanonicalURLValidation;
var
  Diagnostic, Host: string;
begin
  Expect<string>(CanonicalRegistryURL(
    'https://[2001:0db8:0:0:0:0:0:1]:443/a/../b', False))
    .ToBe('https://[2001:db8::1]/b');
  Expect<string>(CanonicalRegistryURL(
    'https://127.000.000.001:443/a', False))
    .ToBe('https://127.0.0.1/a');
  Expect<string>(CanonicalRegistryURL(
    'https://[::ffff:192.0.2.128]/a', False))
    .ToBe('https://[::ffff:c000:280]/a');
  Expect<string>(CanonicalRegistryURL(
    'https://example.com/a//b/%2f/c', False))
    .ToBe('https://example.com/a//b/%2F/c');
  Expect<string>(CanonicalRegistryURL(
    'https://example.com/a!$&''()*+,;=:@/b', False))
    .ToBe('https://example.com/a!$&''()*+,;=:@/b');
  Expect<string>(CanonicalRegistryURL('https://example.com/a/', False))
    .ToBe('https://example.com/a');
  Expect<string>(CanonicalRegistryURL('https://example.com/', False))
    .ToBe('https://example.com');
  Host := StringOfChar('a', 63) + '.' + StringOfChar('b', 63) + '.'
    + StringOfChar('c', 63) + '.' + StringOfChar('d', 61);
  Expect<string>(CanonicalRegistryURL('https://' + Host, False))
    .ToBe('https://' + Host);
  Diagnostic := '';
  try
    CanonicalRegistryURL('https://' + Host + 'd', False);
  except
    on E: Exception do Diagnostic := E.Message;
  end;
  Expect<Boolean>(Pos('invalid_url:', Diagnostic) = 1).ToBe(True);
  Diagnostic := '';
  try
    CanonicalRegistryURL('https://example.com/{package}', False);
  except
    on E: Exception do Diagnostic := E.Message;
  end;
  Expect<Boolean>(Pos('invalid_url:', Diagnostic) = 1).ToBe(True);
  Diagnostic := '';
  try
    CanonicalRegistryURL('https://example.com/' + #$C3 + #$A9, False);
  except
    on E: Exception do Diagnostic := E.Message;
  end;
  Expect<Boolean>(Pos('invalid_url:', Diagnostic) = 1).ToBe(True);
  Diagnostic := '';
  try
    CanonicalRegistryURL('https://example.com/"bad"', False);
  except
    on E: Exception do Diagnostic := E.Message;
  end;
  Expect<Boolean>(Pos('invalid_url:', Diagnostic) = 1).ToBe(True);
  Diagnostic := '';
  try
    CanonicalRegistryURL('https://example.com:+443/a', False);
  except
    on E: Exception do Diagnostic := E.Message;
  end;
  Expect<Boolean>(Pos('invalid_url:', Diagnostic) = 1).ToBe(True);
  Diagnostic := '';
  try
    CanonicalRegistryURL('https://:443/a', False);
  except
    on E: Exception do Diagnostic := E.Message;
  end;
  Expect<Boolean>(Pos('invalid_url:', Diagnostic) = 1).ToBe(True);
  Diagnostic := '';
  try
    CanonicalRegistryURL('https://example.com:/a', False);
  except
    on E: Exception do Diagnostic := E.Message;
  end;
  Expect<Boolean>(Pos('invalid_url:', Diagnostic) = 1).ToBe(True);
  Diagnostic := '';
  try
    CanonicalRegistryURL('https://[::1]:/a', False);
  except
    on E: Exception do Diagnostic := E.Message;
  end;
  Expect<Boolean>(Pos('invalid_url:', Diagnostic) = 1).ToBe(True);
  Diagnostic := '';
  try
    CanonicalRegistryURL('https://[1:2:3:4:5:6:7:8:]/a', False);
  except
    on E: Exception do Diagnostic := E.Message;
  end;
  Expect<Boolean>(Pos('invalid_url:', Diagnostic) = 1).ToBe(True);
end;

procedure TRegistryStoreContract.TestConfiguredEncodedBasePathRoutes;
var
  Config: TLWPTRegistryConfig;
  Response: TLWPTRegistryHTTPResponse;
  Store: TLWPTRegistryStore;
begin
  Config := DefaultConfig;
  Config.BaseURL := 'http://localhost:8080/registry%2Fstable//instance';
  Store := TLWPTRegistryStore.Initialize(FScratch, Config, INITIAL_TIME);
  try
    Response := RegistryHTTPResponse(Store, 'GET',
      '/registry%2Fstable//instance/v1/capabilities');
    Expect<Integer>(Response.Status).ToBe(200);
    Response := RegistryHTTPResponse(Store, 'GET',
      '/registry/stable//instance/v1/capabilities');
    Expect<Integer>(Response.Status).ToBe(404);
  finally
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestUnsupportedListenerFamilyFailsDuringInitialization;
var
  Config: TLWPTRegistryConfig;
  Diagnostic: string;
  Store: TLWPTRegistryStore;
begin
  {$IFDEF DARWIN}
  SetRegistryDarwinKernelReleaseMajorForTesting(24);
  {$ENDIF}
  try
  Config := RegistryConfiguration('', 'https://[::1]:9417', '::1', 9417,
    ExpandFileName(FScratch + '/certificate.p12'), 'TLS_PASSWORD');
  Diagnostic := '';
  Store := nil;
  try
    Store := TLWPTRegistryStore.Initialize(FScratch, Config, INITIAL_TIME);
  except
    on E: Exception do Diagnostic := E.Message;
  end;
  Store.Free;
  Expect<Boolean>(Pos('invalid_listen_address:', Diagnostic) = 1).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/registry.toml')).ToBe(False);
  Config := RegistryConfiguration('', 'https://10.0.0.1:9417',
    '010.000.000.001', 9417,
    ExpandFileName(FScratch + '/certificate.p12'), 'TLS_PASSWORD');
  Diagnostic := '';
  Store := nil;
  try
    Store := TLWPTRegistryStore.Initialize(FScratch, Config, INITIAL_TIME);
  except
    on E: Exception do Diagnostic := E.Message;
  end;
  Store.Free;
  Expect<Boolean>(Pos('invalid_listen_address:', Diagnostic) = 1).ToBe(True);
  Expect<Boolean>(FileExists(FScratch + '/registry.toml')).ToBe(False);
  finally
    {$IFDEF DARWIN}
    SetRegistryDarwinKernelReleaseMajorForTesting(0);
    {$ENDIF}
  end;
end;

procedure TRegistryStoreContract.TestSigningSeedIsPrivateFromCreation;
{$IFDEF UNIX}
var
  Info: Stat;
  Store: TLWPTRegistryStore;
{$ENDIF}
begin
  {$IFDEF UNIX}
  Store := InitializeStore;
  Store.Free;
  if FpStat(FScratch + '/keys/root.seed', Info) <> 0 then RaiseLastOSError;
  Expect<Integer>(Info.st_mode and &777).ToBe(&600);
  {$ELSE}
  Expect<Boolean>(True).ToBe(True);
  {$ENDIF}
end;

procedure TRegistryStoreContract.TestServerRejectsCorruptContentAddressedBytes;
var
  Diagnostic: string;
  HashDiagnostic: string;
  {$IFDEF UNIX}
  LinkTarget: string;
  {$ENDIF}
  ObjectName: string;
  Response: TLWPTRegistryHTTPResponse;
  ResourceStream: TStream;
  Search: TSearchRec;
  Store: TLWPTRegistryStore;
begin
  Store := InitializeStore;
  try
    PublishExample(Store, $71);
    Expect<Integer>(FindFirst(FScratch + '/objects/sha256/*', faAnyFile,
      Search)).ToBe(0);
    while (Search.Name = '.') or (Search.Name = '..')
      or ((Search.Attr and faDirectory) <> 0) do
      if FindNext(Search) <> 0 then
        raise Exception.Create('published object was not found');
    ObjectName := Search.Name;
    SysUtils.FindClose(Search);
    WriteTextFile(FScratch + '/objects/sha256/' + ObjectName, 'tampered');
    Response := RegistryHTTPResponse(Store, 'GET',
      '/v1/objects/sha256/' + ObjectName);
    Expect<Integer>(Response.Status).ToBe(200);
    Diagnostic := '';
    ResourceStream := nil;
    try
      ResourceStream := OpenRegistryHTTPResource(Response);
    except
      on E: Exception do Diagnostic := E.Message;
    end;
    ResourceStream.Free;
    Expect<Boolean>(Pos('resource_hash_mismatch:', Diagnostic) = 1)
      .ToBe(True);
    HashDiagnostic := Diagnostic;
    {$IFDEF UNIX}
    LinkTarget := Response.ResourcePath + '.target';
    WriteTextFile(LinkTarget, 'tampered');
    Expect<Boolean>(DeleteFile(Response.ResourcePath)).ToBe(True);
    Expect<Integer>(FpSymlink(PChar(LinkTarget),
      PChar(Response.ResourcePath))).ToBe(0);
    Diagnostic := '';
    ResourceStream := nil;
    try
      ResourceStream := OpenRegistryHTTPResource(Response);
    except
      on E: Exception do Diagnostic := E.Message;
    end;
    ResourceStream.Free;
    Expect<Boolean>(Pos('resource_changed:', Diagnostic) = 1).ToBe(True);
    {$ENDIF}
    Response := RegistryResourceFailureResponse(HashDiagnostic);
    Expect<Integer>(Response.Status).ToBe(500);
    Expect<Boolean>(Pos('code = "resource_hash_mismatch"',
      TEncoding.UTF8.GetString(Response.Body)) > 0).ToBe(True);
    Expect<Boolean>(Pos(FScratch,
      TEncoding.UTF8.GetString(Response.Body)) = 0).ToBe(True);
  finally
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestLargeResourceUsesStreamedDescriptor;
var
  ObjectName: string;
  Publication: TLWPTRegistryPublication;
  Response: TLWPTRegistryHTTPResponse;
  Diagnostic: string;
  ReplacementPath: string;
  ResourceStream: TStream;
  Search: TSearchRec;
  Store: TLWPTRegistryStore;
  Wire: TBytes;
begin
  Store := InitializeStore;
  try
    Publication.Name := 'large-lib';
    Publication.Version := '1.0.0';
    Publication.PublishedAt := SECOND_TIME;
    SetLength(Publication.Archive, 8 * 1024 * 1024);
    FillChar(Publication.Archive[0], Length(Publication.Archive), $5A);
    Store.Publish(Publication);
    Expect<Integer>(FindFirst(FScratch + '/objects/sha256/*', faAnyFile,
      Search)).ToBe(0);
    while (Search.Name = '.') or (Search.Name = '..')
      or ((Search.Attr and faDirectory) <> 0) do
      if FindNext(Search) <> 0 then
        raise Exception.Create('published object was not found');
    ObjectName := Search.Name;
    SysUtils.FindClose(Search);
    Response := RegistryHTTPResponse(Store, 'GET',
      '/v1/objects/sha256/' + ObjectName);
    Expect<Integer>(Response.Status).ToBe(200);
    Expect<Integer>(Length(Response.Body)).ToBe(0);
    Expect<Int64>(Response.ResourceLength).ToBe(8 * 1024 * 1024);
    Expect<Boolean>(Response.ResourcePath <> '').ToBe(True);
    Wire := RegistryHTTPWireResponse(Response, True);
    Expect<Boolean>(Length(Wire) < 1024).ToBe(True);
    Expect<Boolean>(Pos('Content-Length: 8388608',
      TEncoding.UTF8.GetString(Wire)) > 0).ToBe(True);
    FResourceProgressCalls := 0;
    Diagnostic := '';
    ResourceStream := nil;
    try
      ResourceStream := OpenRegistryHTTPResource(Response,
        CheckResourceProgress);
    except
      on E: Exception do Diagnostic := E.Message;
    end;
    ResourceStream.Free;
    Expect<Boolean>(Pos('test_resource_cancelled:', Diagnostic) = 1)
      .ToBe(True);
    ResourceStream := OpenRegistryHTTPResource(Response);
    try
      ReplacementPath := Response.ResourcePath + '.replacement';
      WriteTextFile(ReplacementPath, 'replacement');
      Expect<Boolean>(AtomicReplaceFile(ReplacementPath,
        Response.ResourcePath)).ToBe(True);
      Expect<string>('sha256:' + SHA256Stream(ResourceStream))
        .ToBe(Response.ResourceDigest);
    finally
      ResourceStream.Free;
    end;
  finally
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestOversizedResourceIsRejectedBeforeHashing;
const
  UNACCEPTED_OBJECT_NAME =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
var
  ObjectName, ObjectPath: string;
  Publication: TLWPTRegistryPublication;
  Response: TLWPTRegistryHTTPResponse;
  Store: TLWPTRegistryStore;
  Stream: TFileStream;
begin
  Store := InitializeStore;
  try
    Publication.Name := 'oversized-lib';
    Publication.Version := '1.0.0';
    Publication.PublishedAt := SECOND_TIME;
    Publication.Archive := TEncoding.UTF8.GetBytes('accepted archive');
    Store.Publish(Publication);
    ObjectName := SHA256Hex(Publication.Archive);
    { Objects outside accepted history are not addressable at all. }
    WriteTextFile(FScratch + '/objects/sha256/' + UNACCEPTED_OBJECT_NAME, 'staged');
    Expect<Integer>(RegistryHTTPResponse(Store, 'GET',
      '/v1/objects/sha256/' + UNACCEPTED_OBJECT_NAME).Status).ToBe(404);
    { An accepted object whose stored bytes exceed the service limit is
      refused from its size before any hashing. }
    ObjectPath := FScratch + '/objects/sha256/' + ObjectName;
    Expect<Boolean>(SysUtils.DeleteFile(ObjectPath)).ToBe(True);
    Stream := TFileStream.Create(ObjectPath, fmCreate);
    try
      {$IFDEF MSWINDOWS}
      MarkTestFileSparse(Stream);
      {$ENDIF}
      Stream.Size := Int64(MAX_REGISTRY_RESOURCE_BYTES) + 1;
    finally
      Stream.Free;
    end;
    Response := RegistryHTTPResponse(Store, 'GET',
      '/v1/objects/sha256/' + ObjectName);
    Expect<Integer>(Response.Status).ToBe(500);
    Expect<Boolean>(Pos('resource_too_large',
      TEncoding.UTF8.GetString(Response.Body)) > 0).ToBe(True);
  finally
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestResourceOpenRejectsUnsafeFilesystemKinds;
var
  Diagnostic, ObjectName, ParentPath, RealParentPath, ResourcePath: string;
  Elapsed, Started: QWord;
  Response, RoutedResponse: TLWPTRegistryHTTPResponse;
  ResourceStream: TStream;
  Search: TSearchRec;
  Store: TLWPTRegistryStore;
  {$IFDEF UNIX}
  StatePath: string;
  State: TLWPTRegistryState;
  {$ENDIF}
begin
  Store := InitializeStore;
  try
    PublishExample(Store, $73);
    Expect<Integer>(FindFirst(FScratch + '/objects/sha256/*', faAnyFile,
      Search)).ToBe(0);
    while (Search.Name = '.') or (Search.Name = '..')
      or ((Search.Attr and faDirectory) <> 0) do
      if FindNext(Search) <> 0 then
        raise Exception.Create('published object was not found');
    ObjectName := Search.Name;
    SysUtils.FindClose(Search);
    Response := RegistryHTTPResponse(Store, 'GET',
      '/v1/objects/sha256/' + ObjectName);
    Expect<Integer>(Response.Status).ToBe(200);
    ResourcePath := Response.ResourcePath;
    ParentPath := FScratch + '/objects';
    RealParentPath := FScratch + '/objects-real';
    Expect<Boolean>(RenameFile(ParentPath, RealParentPath)).ToBe(True);
    {$IFDEF UNIX}
    Expect<Integer>(FpSymlink(PChar(RealParentPath), PChar(ParentPath)))
      .ToBe(0);
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    if not TryCreateWindowsJunction(ParentPath, RealParentPath) then
    begin
      Expect<Boolean>(RenameFile(RealParentPath, ParentPath)).ToBe(True);
      raise Exception.Create('registry parent junction creation failed');
    end;
    {$ENDIF}
    try
      Started := GetTickCount64;
      RoutedResponse := RegistryHTTPResponse(Store, 'GET',
        '/v1/objects/sha256/' + ObjectName);
      Elapsed := GetTickCount64 - Started;
      Expect<Integer>(RoutedResponse.Status).ToBe(404);
      Expect<Boolean>(Elapsed < 1000).ToBe(True);
      Diagnostic := '';
      ResourceStream := nil;
      try
        ResourceStream := OpenRegistryHTTPResource(Response);
      except
        on E: Exception do Diagnostic := E.Message;
      end;
      ResourceStream.Free;
      Expect<Boolean>(Pos('resource_changed:', Diagnostic) = 1).ToBe(True);
    finally
      {$IFDEF UNIX}
      Expect<Boolean>(DeleteFile(ParentPath)).ToBe(True);
      {$ENDIF}
      {$IFDEF MSWINDOWS}
      RemoveWindowsJunctionIfPresent(ParentPath);
      {$ENDIF}
      Expect<Boolean>(RenameFile(RealParentPath, ParentPath)).ToBe(True);
    end;

    {$IFDEF UNIX}
    Expect<Boolean>(DeleteFile(ResourcePath)).ToBe(True);
    Expect<Integer>(FpMkFifo(PChar(ResourcePath), &600)).ToBe(0);
    Started := GetTickCount64;
    RoutedResponse := RegistryHTTPResponse(Store, 'GET',
      '/v1/objects/sha256/' + ObjectName);
    Elapsed := GetTickCount64 - Started;
    Expect<Integer>(RoutedResponse.Status).ToBe(404);
    Expect<Boolean>(Elapsed < 1000).ToBe(True);
    Diagnostic := '';
    ResourceStream := nil;
    try
      ResourceStream := OpenRegistryHTTPResource(Response);
    except
      on E: Exception do Diagnostic := E.Message;
    end;
    ResourceStream.Free;
    Expect<Boolean>(Pos('resource_changed:', Diagnostic) = 1).ToBe(True);
    Expect<Boolean>(DeleteFile(ResourcePath)).ToBe(True);

    StatePath := FScratch + '/state/current.toml';
    Expect<Boolean>(DeleteFile(StatePath)).ToBe(True);
    Expect<Integer>(FpMkFifo(PChar(StatePath), &600)).ToBe(0);
    Diagnostic := '';
    Started := GetTickCount64;
    try
      State := Store.LoadCurrentState;
      if State.Sequence = 0 then Diagnostic := '';
    except
      on E: Exception do Diagnostic := E.Message;
    end;
    Elapsed := GetTickCount64 - Started;
    Expect<Boolean>(Pos('state_missing:', Diagnostic) = 1).ToBe(True);
    Expect<Boolean>(Elapsed < 1000).ToBe(True);
    Expect<Boolean>(DeleteFile(StatePath)).ToBe(True);
    {$ENDIF}
  finally
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestServerErrorsConformToWireContract;
var
  Body, ExpectedBody, Wire: string;
  Character: Char;
  RequestID: string;
  RequestIDStart: SizeInt;
  Response: TLWPTRegistryHTTPResponse;
  Store: TLWPTRegistryStore;
begin
  Expect<Integer>(RegistryDeadlineTimeoutForTesting(100, 99)).ToBe(1);
  Expect<Integer>(RegistryDeadlineTimeoutForTesting(100, 100)).ToBe(1);
  Expect<Integer>(RegistryDeadlineTimeoutForTesting(100, 101)).ToBe(1);
  Expect<Integer>(RegistryDeadlineTimeoutForTesting(250, 100)).ToBe(150);
  Expect<Boolean>(RegistryTLSShutdownStateIsTerminalForTesting(
    Ord(tssDone))).ToBe(True);
  Expect<Boolean>(RegistryTLSShutdownStateIsTerminalForTesting(
    Ord(tssError))).ToBe(True);
  Expect<Boolean>(RegistryTLSShutdownStateIsTerminalForTesting(
    Ord(tssPeerClosed))).ToBe(True);
  Expect<Boolean>(RegistryTLSShutdownStateIsTerminalForTesting(
    Ord(tssWantRead))).ToBe(False);
  Expect<Boolean>(RegistryTLSShutdownStateIsTerminalForTesting(
    Ord(tssWantWrite))).ToBe(False);
  ExpectedBody := 'schema = "' + PROGRAM_NAME + '-registry-error-v1"' + #10
    + 'code = "bad\"code"' + #10
    + 'message = "path\\failed\t\u0001"' + #10
    + 'request_id = "request\\\"\u007f"' + #10
    + 'retryable = false' + #10;
  Response := RegistryErrorResponse(400, 'Bad Request', 'bad"code',
    'path\failed' + #9 + #1, 'request\"' + #127);
  Body := TEncoding.UTF8.GetString(Response.Body);
  Expect<string>(Body).ToBe(ExpectedBody);
  Expect<Boolean>((Pos(#1, Body) = 0) and (Pos(#127, Body) = 0)).ToBe(True);
  Wire := TEncoding.UTF8.GetString(RegistryHTTPWireResponse(Response, True));
  Expect<Boolean>(Pos('Content-Length: ' + IntToStr(Length(Response.Body))
    + #13#10, Wire) > 0).ToBe(True);
  Expect<Boolean>(Pos(#13#10#13#10 + ExpectedBody, Wire) > 0).ToBe(True);

  Store := InitializeStore;
  try
    Response := RegistryHTTPResponse(Store, 'POST', '/');
    Body := TEncoding.UTF8.GetString(Response.Body);
    Expect<Integer>(Response.Status).ToBe(405);
    RequestIDStart := Pos('request_id = "', Body);
    Expect<Boolean>(RequestIDStart > 0).ToBe(True);
    Expect<Boolean>(Pos('request_id = ""', Body) = 0).ToBe(True);
    RequestID := Copy(Body, RequestIDStart + Length('request_id = "'), 26);
    Expect<Integer>(Length(RequestID)).ToBe(26);
    for Character in RequestID do
      Expect<Boolean>(Character in ['0'..'9', 'a'..'f']).ToBe(True);
    Expect<Boolean>(Body[RequestIDStart + Length('request_id = "') + 26]
      = '"').ToBe(True);
    Expect<Boolean>(RequestIDStart
      < Pos('retryable = false', Body)).ToBe(True);
  finally
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestNetworkFrameworkTeardownOrdering;
begin
  Expect<Boolean>(NetworkFrameworkTeardownOrderingIsSafeForTesting).ToBe(True);
end;

procedure TRegistryStoreContract.TestNetworkFrameworkBlockABI;
begin
  Expect<Boolean>(NetworkFrameworkBlockABIIsCompleteForTesting).ToBe(True);
end;

procedure TRegistryStoreContract.TestNetworkFrameworkCleanupFailureSemantics;
begin
  Expect<Boolean>(NetworkFrameworkCleanupFailureSemanticsAreSafeForTesting)
    .ToBe(True);
  Expect<Boolean>(NetworkFrameworkRecoveryConcurrentUnlinkIsSafeForTesting)
    .ToBe(True);
end;

procedure TRegistryStoreContract.TestRenewalErrorDoesNotDiscloseStorePath;
var
  Body: string;
  Response: TLWPTRegistryHTTPResponse;
  State: TLWPTRegistryState;
  Store: TLWPTRegistryStore;
begin
  Store := InitializeStore;
  try
    State := Store.LoadCurrentState;
    SysUtils.DeleteFile(FScratch + '/' + State.CheckpointPath);
    Response := RegistryHTTPResponse(Store, 'GET', '/v1/capabilities');
    Body := TEncoding.UTF8.GetString(Response.Body);
    Expect<Integer>(Response.Status).ToBe(500);
    Expect<Boolean>(Pos('checkpoint_renewal_failed', Body) > 0).ToBe(True);
    Expect<Boolean>(Pos(FScratch, Body) = 0).ToBe(True);
    Expect<Boolean>(Pos('the active checkpoint could not be renewed', Body)
      > 0).ToBe(True);
  finally
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestServerDiscoveryIsTruthful;
var
  Body: string;
  Response: TLWPTRegistryHTTPResponse;
  Store: TLWPTRegistryStore;
begin
  Store := InitializeStore;
  try
    SetRegistryClockForTesting(INITIAL_TIME);
    try
      Response := RegistryHTTPResponse(Store, 'GET',
        '/v1/rotations?after=0&limit=1', CheckRenewalGuard);
    finally
      SetRegistryClockForTesting('');
    end;
    Expect<Integer>(Response.Status).ToBe(200);
    Expect<Boolean>(FObservedRenewalGuard).ToBe(True);
    Expect<string>(Store.LoadCurrentState.CheckpointPath).ToBe('checkpoints/1.toml');

    Response := RegistryHTTPResponse(Store, 'GET', '/v1/capabilities');
    Body := TEncoding.UTF8.GetString(Response.Body);
    { Package lists derive from accepted snapshots; publication stays off
      until the operator issues a token. }
    Expect<Boolean>(Pos('package-list-v1', Body) > 0).ToBe(True);
    Expect<Integer>(RegistryHTTPResponse(Store, 'GET', '/v1/packages').Status)
      .ToBe(200);
    Expect<Boolean>(Pos('publication-v1', Body) = 0).ToBe(True);
    Expect<Boolean>(Pos('rotation-chain-v1', Body) > 0).ToBe(True);
    Expect<Boolean>(Pos('auth_schemes = []', Body) > 0).ToBe(True);
    Response := RegistryHTTPResponse(Store, 'GET',
      '/.well-known/' + PROGRAM_NAME + '-registry');
    Body := TEncoding.UTF8.GetString(Response.Body);
    Expect<Boolean>(Pos('rotations =', Body) > 0).ToBe(True);
  finally
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestCheckpointResponsesRequireRevalidation;
var
  CheckpointResponse, KeyResponse, Response: TLWPTRegistryHTTPResponse;
  Diagnostic, KeyID: string;
  ResourceStream: TStream;
  Search: TSearchRec;
  Store: TLWPTRegistryStore;
begin
  Store := InitializeStore;
  try
    FResourceProgressCalls := 0;
    Diagnostic := '';
    try
      RegistryHTTPResponse(Store, 'GET', '/v1/capabilities',
        CheckStateProgress);
    except
      on E: Exception do Diagnostic := E.Message;
    end;
    Expect<Boolean>(Pos('connection_deadline:', Diagnostic) = 1)
      .ToBe(True);
    Expect<Boolean>(FResourceProgressCalls > 4).ToBe(True);

    CheckpointResponse := RegistryHTTPResponse(Store, 'GET',
      '/v1/checkpoints/latest.toml');
    Expect<string>(CheckpointResponse.CacheControl)
      .ToBe('no-cache, must-revalidate');
    Expect<Boolean>(CheckpointResponse.ResourceDigest <> '').ToBe(True);
    Response := RegistryHTTPResponse(Store, 'GET', '/v1/checkpoints/1.toml');
    Expect<string>(Response.CacheControl).ToBe('no-cache, must-revalidate');
    Expect<Boolean>(Response.ResourceDigest <> '').ToBe(True);

    Expect<Integer>(FindFirst(FScratch + '/keys/ed25519-*.toml', faAnyFile,
      Search)).ToBe(0);
    KeyID := 'ed25519:' + Copy(Search.Name, Length('ed25519-') + 1,
      Length(Search.Name) - Length('ed25519-') - Length('.toml'));
    SysUtils.FindClose(Search);
    KeyResponse := RegistryHTTPResponse(Store, 'GET', '/v1/keys/' + KeyID
      + '.toml');
    Expect<Integer>(KeyResponse.Status).ToBe(200);
    Expect<Boolean>(KeyResponse.ResourceDigest <> '').ToBe(True);
    ReplaceFileWithSameLength(KeyResponse.ResourcePath, $4B);
    Diagnostic := '';
    ResourceStream := nil;
    try
      ResourceStream := OpenRegistryHTTPResource(KeyResponse);
    except
      on E: Exception do Diagnostic := E.Message;
    end;
    ResourceStream.Free;
    Expect<Boolean>(Pos('resource_hash_mismatch:', Diagnostic) = 1)
      .ToBe(True);

    ReplaceFileWithSameLength(CheckpointResponse.ResourcePath, $43);
    Diagnostic := '';
    ResourceStream := nil;
    try
      ResourceStream := OpenRegistryHTTPResource(CheckpointResponse);
    except
      on E: Exception do Diagnostic := E.Message;
    end;
    ResourceStream.Free;
    Expect<Boolean>(Pos('resource_hash_mismatch:', Diagnostic) = 1)
      .ToBe(True);

    ReplaceFileWithSize(CheckpointResponse.ResourcePath,
      Int64(MAX_REGISTRY_CONTROL_DOCUMENT_BYTES) + 1);
    Diagnostic := '';
    try
      Store.LoadCurrentState;
    except
      on E: Exception do Diagnostic := E.Message;
    end;
    Expect<Boolean>(Pos('state_corrupt:', Diagnostic) = 1).ToBe(True);
  finally
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestPublicationIsImmutableAndIdempotent;
var
  Diagnostic: string;
  Publication: TLWPTRegistryPublication;
  State: TLWPTRegistryState;
  Store: TLWPTRegistryStore;
begin
  Store := InitializeStore;
  try
    State := PublishExample(Store, $41);
    Expect<Int64>(State.Sequence).ToBe(2);
    State := PublishExample(Store, $41);
    Expect<Int64>(State.Sequence).ToBe(2);
    Publication.Name := 'example-lib';
    Publication.Version := '1.0.0';
    Publication.PublishedAt := SECOND_TIME;
    SetLength(Publication.Archive, 1024 * 1024);
    FillChar(Publication.Archive[0], Length(Publication.Archive), $42);
    Diagnostic := '';
    try
      Store.Publish(Publication);
    except
      on E: Exception do Diagnostic := E.Message;
    end;
    Expect<Boolean>(Pos('identity_conflict:', Diagnostic) = 1).ToBe(True);
  finally
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestRecoveryClearsIncompleteStaging;
var
  Recovery: TRecoveryThread;
  ReadyPath, ReleasePath: string;
  State: TLWPTRegistryState;
  StartedAt: QWord;
  Store: TLWPTRegistryStore;
begin
  Store := InitializeStore;
  Store.Free;
  WriteTextFile(FScratch + '/tmp/incomplete/publication', 'partial');
  {$IF DEFINED(BSD) AND NOT DEFINED(DARWIN)}
  { A move that stopped halfway leaves a file with two names there. }
  Expect<Integer>(FpLink(PAnsiChar(FScratch + '/tmp/incomplete/publication'),
    PAnsiChar(FScratch + '/held'))).ToBe(0);
  {$ENDIF}
  Store := TLWPTRegistryStore.Create(FScratch);
  try
    Expect<Boolean>(FileExists(FScratch + '/tmp/incomplete/publication'))
      .ToBe(False);
    Expect<Int64>(Store.LoadCurrentState.Sequence).ToBe(1);
  finally
    Store.Free;
  end;
  Store := TLWPTRegistryStore.Create(FScratch);
  Recovery := nil;
  ReadyPath := FScratch + '-recovery-ready';
  ReleasePath := FScratch + '-recovery-release';
  try
    SetRegistryRecoveryBarrierForTesting(ReadyPath, ReleasePath);
    Recovery := TRecoveryThread.Create(FScratch);
    Recovery.Start;
    StartedAt := GetTickCount64;
    while not FileExists(ReadyPath) do
    begin
      if GetTickCount64 - StartedAt >= 5000 then
        raise Exception.Create('recovery did not reach pre-lease barrier');
      Sleep(10);
    end;
    State := PublishExample(Store, $51);
    Expect<Int64>(State.Sequence).ToBe(2);
    WriteTextFile(ReleasePath, 'release');
    Recovery.WaitFor;
    Expect<string>(Recovery.Failure).ToBe('');
    State := Store.LoadCurrentState;
    Expect<Int64>(State.Sequence).ToBe(2);
    Expect<Boolean>(FileExists(FScratch + '/' + State.CheckpointPath))
      .ToBe(True);
  finally
    if not FileExists(ReleasePath) then WriteTextFile(ReleasePath, 'release');
    Recovery.Free;
    SetRegistryRecoveryBarrierForTesting('', '');
    SysUtils.DeleteFile(ReadyPath);
    SysUtils.DeleteFile(ReleasePath);
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestReadersObserveCompleteStateDuringPublication;
var
  Index: Integer;
  Publisher: TPublisherThread;
  ReadyPath, ReleasePath, PointerPath, Previous, Held: string;
  Reader: TStream;
  Readers: array[0..3] of TReaderThread;
  StartedAt: QWord;
  Store: TLWPTRegistryStore;
begin
  Store := InitializeStore;
  Publisher := nil;
  ReadyPath := FScratch + '-publication-ready';
  ReleasePath := FScratch + '-publication-release';
  try
    SetRegistryPublicationBarrierForTesting(ReadyPath, ReleasePath);
    Publisher := TPublisherThread.Create(Store);
    Publisher.Start;
    StartedAt := GetTickCount64;
    while not FileExists(ReadyPath) do
    begin
      if GetTickCount64 - StartedAt >= 5000 then
        raise Exception.Create('publication did not reach activation barrier');
      Sleep(10);
    end;
    for Index := 0 to High(Readers) do
    begin
      Readers[Index] := TReaderThread.Create(Store);
      Readers[Index].Start;
    end;
    for Index := 0 to High(Readers) do
    begin
      Readers[Index].WaitFor;
      Expect<string>(Readers[Index].Failure).ToBe('');
      Readers[Index].Free;
    end;
    Expect<Int64>(Store.LoadCurrentState.Sequence).ToBe(1);
    { Keep a real reader across activation. New readers see the new
      checkpoint while the old handle still describes the previous one. }
    PointerPath := FScratch + '/state/current.toml';
    Previous := ReadBinaryFile(PointerPath);
    Reader := OpenRegistryFileWithoutFollowingLinks(PointerPath);
    try
      WriteTextFile(ReleasePath, 'release');
      Publisher.WaitFor;
      Expect<string>(Publisher.Failure).ToBe('');
      Expect<Int64>(Store.LoadCurrentState.Sequence).ToBe(2);
      Expect<Boolean>(ReadBinaryFile(PointerPath) <> Previous).ToBe(True);
      SetLength(Held, Length(Previous));
      Reader.ReadBuffer(Held[1], Length(Held));
      Expect<string>(Held).ToBe(Previous);
    finally
      Reader.Free;
    end;
  finally
    if not FileExists(ReleasePath) then WriteTextFile(ReleasePath, 'release');
    Publisher.Free;
    SetRegistryPublicationBarrierForTesting('', '');
    SysUtils.DeleteFile(ReadyPath);
    SysUtils.DeleteFile(ReleasePath);
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestTamperedSignatureHasStableDiagnostic;
var
  Diagnostic: string;
  Reopened: TLWPTRegistryStore;
  SignatureNibble: SizeInt;
  SignaturePath, SignatureText: string;
  State: TLWPTRegistryState;
  Store: TLWPTRegistryStore;
begin
  Store := InitializeStore;
  State := Store.LoadCurrentState;
  Store.Free;
  SignaturePath := FScratch + '/' + State.SignaturePath;
  SignatureText := ReadBinaryFile(SignaturePath);
  SignatureNibble := Pos('signature = "hex:', SignatureText)
    + Length('signature = "hex:');
  if SignatureText[SignatureNibble] = '0' then
    SignatureText[SignatureNibble] := '1'
  else SignatureText[SignatureNibble] := '0';
  WriteTextFile(SignaturePath, SignatureText);
  Diagnostic := '';
  Reopened := nil;
  try
    Reopened := TLWPTRegistryStore.Create(FScratch);
  except
    on E: Exception do Diagnostic := E.Message;
  end;
  Reopened.Free;
  Expect<Boolean>(Pos('signature_invalid:', Diagnostic) = 1).ToBe(True);
end;

procedure TRegistryStoreContract.TestRotationFailureDoesNotPublish;
const
  Points: array[0..1] of string = ('rotation-record', 'rotation-checkpoint');
var
  Store: TLWPTRegistryStore;
  State: TLWPTRegistryState;
  RootKey, PendingKey, PendingSnapshot, RootPath, PointerBefore, Diagnostic: string;
  Index: Integer;
begin
  for Index := 0 to High(Points) do
  begin
    RootPath := FScratch + '/' + IntToStr(Index);
    Store := TLWPTRegistryStore.Initialize(RootPath, DefaultConfig, RegistryTimestampNow);
    try
      State := Store.LoadCurrentState;
      RootKey := InspectRegistryCheckpoint(Store.LoadResource(State.CheckpointPath)).KeyId;
      PointerBefore := ReadBinaryFile(RootPath + '/state/current.toml');
      SetFailurePoint(Points[Index]);
      Diagnostic := '';
      try
        Store.RotateKey(RootKey, RegistryTimestampNow);
      except
        on E: Exception do Diagnostic := E.Message;
      end;
      SetFailurePoint('');
      Expect<Boolean>(Pos('injected_registry_failure:', Diagnostic) = 1).ToBe(True);
      PendingKey := InspectRegistryRotation(Store.LoadResource('rotations/2.toml')).ToKey;
      Expect<Integer>(RegistryHTTPResponse(Store, 'GET', '/v1/rotations/2.toml').Status).ToBe(404);
      Expect<Integer>(RegistryHTTPResponse(Store, 'GET', '/v1/rotations/2.old.sig.toml').Status).ToBe(404);
      Expect<Integer>(RegistryHTTPResponse(Store, 'GET', '/v1/checkpoints/2.toml').Status).ToBe(404);
      Expect<Integer>(RegistryHTTPResponse(Store, 'GET', '/v1/keys/' + PendingKey + '.toml').Status).ToBe(404);
      if Points[Index] = 'rotation-checkpoint' then
      begin
        PendingSnapshot := InspectRegistryCheckpoint(Store.LoadResource('checkpoints/2.toml')).Snapshot;
        Expect<Integer>(RegistryHTTPResponse(Store, 'GET', '/v1/snapshots/sha256/'
          + Copy(PendingSnapshot, 8, 64) + '.toml').Status).ToBe(404);
      end;
      Expect<Integer>(RegistryHTTPResponse(Store, 'GET', '/v1/snapshots/sha256/'
        + Copy(State.SnapshotHash, 8, 64) + '.toml').Status).ToBe(200);
      Expect<string>(ReadBinaryFile(RootPath + '/state/current.toml')).ToBe(PointerBefore);
    finally
      SetFailurePoint('');
      Store.Free;
    end;
    Store := TLWPTRegistryStore.Create(RootPath);
    try
      Expect<Boolean>(FileExists(RootPath + '/rotations/2.toml')).ToBe(False);
      Store.RotateKey(RootKey, RegistryTimestampNow);
      Expect<Int64>(Store.LoadCurrentState.Sequence).ToBe(2);
      Expect<Integer>(RegistryHTTPResponse(Store, 'GET', '/v1/rotations/2.new.sig.toml').Status).ToBe(200);
      Expect<Integer>(RegistryHTTPResponse(Store, 'GET', '/v1/keys/' + PendingKey + '.toml').Status).ToBe(404);
      Expect<Integer>(RegistryHTTPResponse(Store, 'GET', '/v1/checkpoints/1.toml').Status).ToBe(200);
      Expect<Integer>(RegistryHTTPResponse(Store, 'GET', '/v1/snapshots/sha256/'
        + Copy(State.SnapshotHash, 8, 64) + '.toml').Status).ToBe(200);
    finally
      Store.Free;
    end;
  end;
end;

procedure TRegistryStoreContract.TestRotationActivationRetryAndSeedSelection;
var
  Store: TLWPTRegistryStore;
  View: TLWPTRegistryReadView;
  State: TLWPTRegistryState;
  Publication: TLWPTRegistryPublication;
  RootKey, ActiveKey, SeedPath, Diagnostic: string;
  {$IFDEF UNIX}
  Info: BaseUnix.Stat;
  {$ENDIF}
begin
  Store := TLWPTRegistryStore.Initialize(FScratch, DefaultConfig, RegistryTimestampNow);
  try
    RootKey := InspectRegistryCheckpoint(Store.LoadResource(Store.LoadCurrentState.CheckpointPath)).KeyId;
    SetFailurePoint('rotation-activation');
    Diagnostic := '';
    try
      Store.RotateKey(RootKey, RegistryTimestampNow);
    except
      on E: Exception do Diagnostic := E.Message;
    end;
    Expect<Boolean>(Pos('injected_registry_failure:', Diagnostic) = 1).ToBe(True);
  finally
    SetFailurePoint('');
    Store.Free;
  end;
  Store := TLWPTRegistryStore.Create(FScratch);
  try
    State := Store.LoadCurrentState;
    Expect<Int64>(State.Sequence).ToBe(2);
    ActiveKey := InspectRegistryCheckpoint(Store.LoadResource(State.CheckpointPath)).KeyId;
    Diagnostic := '';
    try
      Store.RotateKey(RootKey, RegistryTimestampNow);
    except
      on E: Exception do Diagnostic := E.Message;
    end;
    Expect<Boolean>(Pos('rotation_precondition_failed:', Diagnostic) = 1).ToBe(True);
    Expect<Int64>(Store.LoadCurrentState.Sequence).ToBe(2);
    SeedPath := FScratch + '/' + ChangeFileExt(RegistryKeyStoragePath(ActiveKey), '.seed');
    {$IFDEF UNIX}
    if FpStat(SeedPath, Info) <> 0 then RaiseLastOSError;
    Expect<Integer>(Info.st_mode and &777).ToBe(&600);
    {$ENDIF}
    Expect<Boolean>(FileExists(FScratch + '/keys/root.seed')).ToBe(True);
    Publication.Name := 'after-rotation';
    Publication.Version := '1.0.0';
    Publication.PublishedAt := RegistryTimestampNow;
    Publication.Archive := BytesOf('after rotation');
    Expect<Boolean>(RenameFile(SeedPath, SeedPath + '.held')).ToBe(True);
    try
      Diagnostic := '';
      try
        Store.Publish(Publication);
      except
        on E: Exception do Diagnostic := E.Message;
      end;
      Expect<Boolean>(Pos('key_id_mismatch:', Diagnostic) = 1).ToBe(True);
      Expect<Int64>(Store.LoadCurrentState.Sequence).ToBe(2);
    finally
      if not RenameFile(SeedPath + '.held', SeedPath) then RaiseLastOSError;
    end;
    View := Store.CaptureReadView;
    try
      Store.Publish(Publication);
      State := Store.LoadCurrentState;
      Expect<Int64>(State.Sequence).ToBe(3);
      Expect<Int64>(View.State.Sequence).ToBe(2);
      Expect<Boolean>(View.ResourceIsPublished('snapshots/sha256/'
        + Copy(State.SnapshotHash, 8, 64) + '.toml')).ToBe(False);
      Expect<Boolean>(View.ResourceIsPublished('snapshots/sha256/'
        + Copy(View.State.SnapshotHash, 8, 64) + '.toml')).ToBe(True);
      Expect<Boolean>(View.ResourceIsPublished('snapshots/sha256/'
        + UpperCase(Copy(View.State.SnapshotHash, 8, 64)) + '.toml')).ToBe(False);
      Expect<Integer>(RegistryHTTPResponse(Store, 'GET', '/v1/snapshots/sha256/'
        + Copy(State.SnapshotHash, 8, 64) + '.toml').Status).ToBe(200);
    finally
      View.Free;
    end;
    Store.EnsureFreshCheckpoint('2099-01-01T00:00:00Z');
    State := Store.LoadCurrentState;
    Expect<Int64>(State.Sequence).ToBe(3);
    Expect<string>(InspectRegistryCheckpoint(Store.LoadResource(State.CheckpointPath)).KeyId).ToBe(ActiveKey);
  finally
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestClientProofBudget;
var
  Limits: TLWPTRegistryVerificationLimits;
  Store: TLWPTRegistryStore;
  State: TLWPTRegistryState;
  RootKey, Diagnostic: string;

  procedure Limit(const ACount: Integer);
  begin
    Limits.Documents := ACount;
    SetRegistryVerificationLimitsForTesting(Limits, True);
  end;

begin
  Store := nil;
  Limits := DefaultRegistryVerificationLimits;
  try
    Limit(5);
    Diagnostic := '';
    try
      InitializeStore.Free;
    except
      on E: ELWPTRegistryError do Diagnostic := E.Message;
    end;
    Expect<string>(RegistryErrorCode(Diagnostic)).ToBe('proof_limit_exceeded');
    Expect<Boolean>(FileExists(FScratch + '/state/current.toml')).ToBe(False);
    Expect<Boolean>(FileExists(FScratch + '/registry.toml')).ToBe(False);
    Limit(6);
    Store := InitializeStore;
    Expect<Int64>(Store.VerifyOriginRestore.Sequence).ToBe(1);
    { Discovery, capabilities, root key, checkpoint, signature and
      the initial snapshot. A first publication adds a snapshot and record. }
    Limit(7);
    Diagnostic := '';
    try
      PublishExample(Store, 48);
    except
      on E: ELWPTRegistryError do Diagnostic := E.Message;
    end;
    if Pos('proof_limit_exceeded:', Diagnostic) <> 1 then
      Fail('expected a complete proof limit failure, got ' + Diagnostic);
    Expect<Int64>(Store.LoadCurrentState.Sequence).ToBe(1);
    Expect<Int64>(Store.VerifyOriginRestore.Sequence).ToBe(1);
    Limit(8);
    State := PublishExample(Store, 48);
    Expect<Int64>(Store.VerifyOriginRestore.Sequence).ToBe(2);
    RootKey := InspectRegistryCheckpoint(Store.LoadResource(State.CheckpointPath)).KeyId;
    { A page, a signed rotation with two signatures, the new key and
      another snapshot add six documents. }
    Limit(13);
    Diagnostic := '';
    try
      Store.RotateKey(RootKey, SECOND_TIME);
    except
      on E: ELWPTRegistryError do Diagnostic := E.Message;
    end;
    if Pos('proof_limit_exceeded:', Diagnostic) <> 1 then
      Fail('expected a complete rotation proof limit failure, got ' + Diagnostic);
    Expect<Int64>(Store.LoadCurrentState.Sequence).ToBe(2);
    Expect<Int64>(Store.VerifyOriginRestore.Sequence).ToBe(2);
    Limit(14);
    Store.RotateKey(RootKey, SECOND_TIME);
    Expect<Int64>(Store.VerifyOriginRestore.Sequence).ToBe(3);
  finally
    SetRegistryVerificationLimitsForTesting(Limits, False);
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestReconfigurationExcludesWriters;
const
  RenewalTime = '2026-08-29T11:00:00Z';
var
  Store, Reopened: TLWPTRegistryStore;
  Coordinator: TLWPTProducerLeaseCoordinator;
  Guard: TObject;
  Config: TLWPTRegistryConfig;
  Before, Diagnostic, KeyID: string;
begin
  Store := InitializeStore;
  try
    Config := Store.Config;
    Config.BaseURL := Config.BaseURL + '/moved';
    Before := ReadBinaryFile(FScratch + '/registry.toml');
    Coordinator := RegistryLeaseCoordinator(FScratch);
    Guard := nil;
    try
      Guard := Coordinator.TryAcquireGuard('registry-publication');
      if not Assigned(Guard) then Fail('cannot hold publication guard');
      Diagnostic := '';
      try
        TLWPTRegistryStore.Initialize(FScratch, Config, SECOND_TIME).Free;
      except
        on E: ELWPTRegistryError do Diagnostic := E.Message;
      end;
      Expect<string>(RegistryErrorCode(Diagnostic)).ToBe('publication_locked');
      Expect<string>(ReadBinaryFile(FScratch + '/registry.toml')).ToBe(Before);
    finally
      Guard.Free;
      Coordinator.Free;
    end;
    Reopened := TLWPTRegistryStore.Initialize(FScratch, Config, SECOND_TIME);
    try
      Before := ReadBinaryFile(FScratch + '/state/current.toml');
      KeyID := InspectRegistryCheckpoint(Store.LoadResource('checkpoints/1.toml')).KeyId;
      Diagnostic := '';
      try
        Store.RotateKey(KeyID, SECOND_TIME);
      except
        on E: ELWPTRegistryError do Diagnostic := E.Message;
      end;
      Expect<string>(RegistryErrorCode(Diagnostic)).ToBe('configuration_changed');
      Diagnostic := '';
      try
        Store.EnsureFreshCheckpoint(RenewalTime);
      except
        on E: ELWPTRegistryError do Diagnostic := E.Message;
      end;
      Expect<string>(RegistryErrorCode(Diagnostic)).ToBe('configuration_changed');
      Expect<string>(ReadBinaryFile(FScratch + '/state/current.toml')).ToBe(Before);
      Reopened.RotateKey(KeyID, SECOND_TIME);
      Expect<Int64>(Reopened.VerifyOriginRestore.Sequence).ToBe(2);
    finally
      Reopened.Free;
    end;
  finally
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestOversizedRecoveryDocument;
var
  Store: TLWPTRegistryStore;
  Search: TSearchRec;
  Path, ExpectedIndex: string;
  Data: TBytes;
  Run: TLwptResult;
begin
  Store := InitializeStore;
  try
    PublishExample(Store, 48);
  finally
    Store.Free;
  end;
  { Oversized derived indexes are rebuilt. A signed record is immutable
    and the same damage must instead stop recovery. }
  Path := IndexPath('example-lib');
  ExpectedIndex := ReadBinaryFile(Path);
  SetLength(Data, DefaultRegistryVerificationLimits.DocumentBytes + 1);
  AtomicWriteBytes(Path, FScratch + '/tmp', Data);
  Run := RunLwpt(['registry', 'verify', '--full', '--data-dir', FScratch]);
  if Run.ExitCode <> 0 then Fail(Run.Stderr);
  Expect<string>(ReadBinaryFile(Path)).ToBe(ExpectedIndex);
  AtomicWriteBytes(Path, FScratch + '/tmp',
    TEncoding.UTF8.GetBytes(StringOfChar('?', Length(ExpectedIndex))));
  TLWPTRegistryStore.Create(FScratch).Free;
  Expect<string>(ReadBinaryFile(Path)).ToBe(ExpectedIndex);

  Expect<Integer>(SysUtils.FindFirst(FScratch + '/records/sha256/*.toml',
    faAnyFile, Search)).ToBe(0);
  Path := FScratch + '/records/sha256/' + Search.Name;
  SysUtils.FindClose(Search);
  AtomicWriteBytes(Path, FScratch + '/tmp', Data);
  Run := RunLwpt(['registry', 'verify', '--full', '--data-dir', FScratch]);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
  Expect<string>(Run.Stdout).ToBe('');
  if (Pos('proof_limit_exceeded:', Run.Stderr) = 0)
    or (Pos('Verifying registry', Run.Stderr) = 0) then Fail(Run.Stderr);
end;

procedure TRegistryStoreContract.TestRenewalProofBytes;
const
  RenewalTime = '2026-08-29T11:00:00Z';
var
  Limits: TLWPTRegistryVerificationLimits;
  Store: TLWPTRegistryStore;
  State: TLWPTRegistryState;
  KeyID, Before, Diagnostic: string;
  Config: TLWPTRegistryConfig;
  Total: Int64;
begin
  Store := InitializeStore;
  Limits := DefaultRegistryVerificationLimits;
  try
    State := Store.LoadCurrentState;
    KeyID := InspectRegistryCheckpoint(Store.LoadResource(State.CheckpointPath)).KeyId;
    Before := ReadBinaryFile(FScratch + '/state/current.toml');
    { Renewal replaces fixed-width timestamps and the signature. }
    Total := Length(RegistryDiscoveryBody(Store.Config))
      + Length(RegistryCapabilitiesBody(True))
      + Length(Store.LoadResource(RegistryKeyStoragePath(KeyID)))
      + Length(Store.LoadResource(State.CheckpointPath))
      + Length(Store.LoadResource(State.SignaturePath))
      + Length(Store.LoadResource('snapshots/sha256/'
        + RegistryDigestHex(State.SnapshotHash) + '.toml'));
    Limits.DocumentBytes := Total - 1;
    Limits.TotalBytes := Total - 1;
    SetRegistryVerificationLimitsForTesting(Limits, True);
    Diagnostic := '';
    try
      Store.EnsureFreshCheckpoint(RenewalTime);
    except
      on E: ELWPTRegistryError do Diagnostic := E.Message;
    end;
    Expect<string>(RegistryErrorCode(Diagnostic)).ToBe('proof_limit_exceeded');
    Expect<string>(ReadBinaryFile(FScratch + '/state/current.toml')).ToBe(Before);
    Limits.TotalBytes := Total;
    SetRegistryVerificationLimitsForTesting(Limits, True);
    Store.EnsureFreshCheckpoint(RenewalTime);
    Expect<Boolean>(ReadBinaryFile(FScratch + '/state/current.toml') <> Before).ToBe(True);
    Expect<Int64>(Store.VerifyOriginRestore.Sequence).ToBe(1);
    { An extra character in the advertised URL no longer fits this head. }
    Config := Store.Config;
    Config.BaseURL := Config.BaseURL + '/new';
    Before := ReadBinaryFile(FScratch + '/registry.toml');
    Diagnostic := '';
    try
      TLWPTRegistryStore.Initialize(FScratch, Config, RenewalTime).Free;
    except
      on E: ELWPTRegistryError do Diagnostic := E.Message;
    end;
    Expect<string>(RegistryErrorCode(Diagnostic)).ToBe('proof_limit_exceeded');
    Expect<string>(ReadBinaryFile(FScratch + '/registry.toml')).ToBe(Before);
  finally
    SetRegistryVerificationLimitsForTesting(Limits, False);
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestArchiveRestore;
var
  Store: TLWPTRegistryStore;
  Path, Hash, Diagnostic: string;
  Archive: TBytes;
  Run: TLwptResult;
  Packages: TLWPTRegistryPackageArray;

  procedure Check(const AReason: string);
  begin
    Run := RunLwpt(['registry', 'verify', '--data-dir', FScratch]);
    if Run.ExitCode <> 0 then Fail(Run.Stderr);
    Expect<Integer>(Pos('archives_verified', Run.Stdout)).ToBe(0);
    Expect<Integer>(Pos('Verifying registry', Run.Stderr)).ToBe(0);
    Run := RunLwpt(['registry', 'verify', '--full', '--data-dir', FScratch]);
    if (Run.ExitCode = 0) <> (AReason = '') then Fail(Run.Stdout + Run.Stderr);
    Expect<Boolean>(Pos('Verifying registry', Run.Stderr) > 0).ToBe(True);
    Expect<Boolean>(Pos('archives_verified = true', Run.Stdout) > 0).ToBe(AReason = '');
    if AReason <> '' then
    begin
      Expect<string>(Run.Stdout).ToBe('');
      if (Pos(AReason + ':', Run.Stderr) = 0) or (Pos(Hash, Run.Stderr) = 0) then
        Fail('expected ' + AReason + ' and the object digest in ' + Run.Stderr);
    end;
  end;

begin
  Store := InitializeStore;
  try
    PublishExample(Store, 48);
  finally
    Store.Free;
  end;
  SetLength(Archive, 1024 * 1024);
  FillChar(Archive[0], Length(Archive), 48);
  Hash := 'sha256:' + SHA256Hex(Archive);
  Path := FScratch + '/objects/sha256/' + RegistryDigestHex(Hash);
  Check('');
  SetLength(Packages, 2);
  Packages[0].ArchiveHash := Hash;
  Packages[0].ArchiveSize := Length(Archive);
  Packages[1] := Packages[0];
  VerifyStoredArchives(FScratch + '/objects/sha256', Packages, nil);
  Inc(Packages[1].ArchiveSize);
  Diagnostic := '';
  try
    VerifyStoredArchives(FScratch + '/objects/sha256', Packages, nil);
  except
    on E: ELWPTRegistryError do Diagnostic := E.Message;
  end;
  Expect<string>(RegistryErrorCode(Diagnostic)).ToBe('registry_archive_size_conflict');
  Inc(Packages[0].ArchiveSize);
  Dec(Packages[1].ArchiveSize);
  Diagnostic := '';
  try
    VerifyStoredArchives(FScratch + '/objects/sha256', Packages, nil);
  except
    on E: ELWPTRegistryError do Diagnostic := E.Message;
  end;
  Expect<string>(RegistryErrorCode(Diagnostic)).ToBe('registry_archive_size_conflict');
  Expect<Boolean>(SysUtils.DeleteFile(Path)).ToBe(True);
  Check('state_missing');
  Archive[0] := 49;
  AtomicWriteBytes(Path, FScratch + '/tmp', Archive);
  Check('object_hash_mismatch');
  Archive[0] := 48;
  AtomicWriteBytes(Path, FScratch + '/tmp', Archive);
  Check('');
  Run := RunLwpt(['registry', 'verify', '--full', '--silent', '--data-dir', FScratch]);
  if Run.ExitCode <> 0 then Fail(Run.Stderr);
  Expect<Integer>(Pos('Verifying registry', Run.Stderr + Run.Stdout)).ToBe(0);
  Expect<Integer>(Pos('archives_verified', Run.Stdout)).ToBe(0);
  Run := RunLwpt(['registry', 'init', '--full', '--data-dir', FScratch]);
  Expect<Boolean>(Run.ExitCode <> 0).ToBe(True);
end;

procedure TRegistryStoreContract.TestPublicationRefusesUnservableHead;
var
  Store: TLWPTRegistryStore;
  Limits: TLWPTRegistryVerificationLimits;
  Publication: TLWPTRegistryPublication;
  State: TLWPTRegistryState;
  Diagnostic, RootKey: string;
begin
  Limits := DefaultRegistryVerificationLimits;
  Limits.Snapshots := 2;
  SetRegistryVerificationLimitsForTesting(Limits, True);
  Store := nil;
  try
    Store := InitializeStore;
    Publication.Name := 'first';
    Publication.Version := '1.0.0';
    Publication.PublishedAt := SECOND_TIME;
    Publication.Archive := TEncoding.UTF8.GetBytes('first');
    Store.Publish(Publication);
    State := Store.LoadCurrentState;
    Expect<Int64>(State.Sequence).ToBe(2);
    { A third snapshot exceeds what the serving verifier accepts. }
    Publication.Name := 'second';
    Publication.Archive := TEncoding.UTF8.GetBytes('second');
    Diagnostic := '';
    try
      Store.Publish(Publication);
    except
      on E: ELWPTRegistryError do Diagnostic := E.Message;
    end;
    Expect<Boolean>(Pos('proof_limit_exceeded:', Diagnostic) = 1).ToBe(True);
    RootKey := InspectRegistryCheckpoint(Store.LoadResource(State.CheckpointPath)).KeyId;
    Diagnostic := '';
    try
      Store.RotateKey(RootKey, SECOND_TIME);
    except
      on E: ELWPTRegistryError do Diagnostic := E.Message;
    end;
    Expect<Boolean>(Pos('proof_limit_exceeded:', Diagnostic) = 1).ToBe(True);
    Expect<Int64>(Store.LoadCurrentState.Sequence).ToBe(2);
    Expect<Integer>(RegistryHTTPResponse(Store, 'GET', '/v1/snapshots/sha256/'
      + Copy(State.SnapshotHash, 8, 64) + '.toml').Status).ToBe(200);
    Expect<Integer>(RegistryHTTPResponse(Store, 'GET',
      '/v1/checkpoints/latest.toml').Status).ToBe(200);
  finally
    SetRegistryVerificationLimitsForTesting(Limits, False);
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.TestOriginHistoryIsVerifiedOncePerHead;
var
  Store: TLWPTRegistryStore;
  Publication: TLWPTRegistryPublication;
  State: TLWPTRegistryState;
  Before: Integer;
  Snapshot: string;
begin
  Store := InitializeStore;
  try
    Publication.Name := 'history';
    Publication.Version := '1.0.0';
    Publication.PublishedAt := SECOND_TIME;
    Publication.Archive := TEncoding.UTF8.GetBytes('history archive');
    Store.Publish(Publication);
    State := Store.LoadCurrentState;
    Snapshot := '/v1/snapshots/sha256/' + Copy(State.SnapshotHash, 8, 64) + '.toml';
    Before := RegistryHistoryBuildsForTesting;
    Expect<Integer>(RegistryHTTPResponse(Store, 'GET', '/v1/unknown').Status).ToBe(404);
    Expect<Integer>(RegistryHTTPResponse(Store, 'GET', '/v1/objects/sha256/zz').Status).ToBe(404);
    Expect<Integer>(RegistryHistoryBuildsForTesting - Before).ToBe(0);
    Expect<Integer>(RegistryHTTPResponse(Store, 'GET', Snapshot).Status).ToBe(200);
    Expect<Integer>(RegistryHTTPResponse(Store, 'GET', Snapshot).Status).ToBe(200);
    Expect<Integer>(RegistryHTTPResponse(Store, 'GET', '/v1/objects/sha256/'
      + SHA256Hex(Publication.Archive)).Status).ToBe(200);
    Expect<Integer>(RegistryHistoryBuildsForTesting - Before).ToBe(1);
  finally
    Store.Free;
  end;
end;

procedure TRegistryStoreContract.SetupTests;
{$IFDEF FREEBSD}
const
  NFS4_LISTS = 64; { _PC_ACL_NFS4 }
var
  Probe: string;
{$ENDIF}
begin
  Test('uncommitted rotations and keys stay hidden and recover for retry', TestRotationFailureDoesNotPublish);
  Test('rotation activation guards retries and reloads the active private seed', TestRotationActivationRetryAndSeedSelection);
  Test('count complete client proof documents before changing the current pointer',
    TestClientProofBudget);
  Test('a URL change excludes active and stale checkpoint writers', TestReconfigurationExcludesWriters);
  Test('restore rejects oversized records while reopening the store', TestOversizedRecoveryDocument);
  Test('renewal accounts for every byte of the client proof', TestRenewalProofBytes);
  Test('full restore verification reads archive bytes and ordinary status stays cheap',
    TestArchiveRestore);
  Test('publication and rotation refuse a head the serving verifier would reject', TestPublicationRefusesUnservableHead);
  Test('origin history membership is verified once per accepted head', TestOriginHistoryIsVerifiedOncePerHead);
  Test('default identity is deterministic', TestDefaultIdentityIsDeterministic);
  Test('default identity survives HTTPS reconfiguration',
    TestDefaultIdentitySurvivesHTTPSReconfiguration);
  Test('explicit identity survives reconfiguration',
    TestExplicitIdentitySurvivesReconfiguration);
  Test('plain HTTP rejects a remote binding',
    TestPlainHTTPRejectsRemoteBinding);
  Test('invalid configuration leaves a fresh root uncommitted',
    TestInvalidConfigurationLeavesFreshRootUncommitted);
  Test('committed initialization marker is reconciled',
    TestCommittedInitializationMarkerIsReconciled);
  Test('initial checkpoint verifies after restart',
    TestInitialCheckpointVerifiesAfterRestart);
  Test('publication is immutable and idempotent',
    TestPublicationIsImmutableAndIdempotent);
  Test('version index retains every published version',
    TestVersionIndexRetainsEveryPublishedVersion);
  Test('reserved package name uses a portable index key',
    TestReservedPackageNameUsesPortableIndexKey);
  Test('incomplete initialization is recovered',
    TestIncompleteInitializationIsRecovered);
  Test('oversized initialization marker is rejected before recovery',
    TestOversizedInitializationMarkerIsRejected);
  Test('plain resource short writes obey the monotonic deadline',
    TestPlainResourceSendChecksDeadlineAfterShortWrites);
  Test('caller-owned root is preserved', TestCallerOwnedRootIsPreserved);
  Test('initialization uses an operating-system lease',
    TestInitializationUsesAnOperatingSystemLease);
  Test('recovery clears incomplete staging',
    TestRecoveryClearsIncompleteStaging);
  Test('checkpoint crash does not activate publication',
    TestCheckpointCrashDoesNotActivatePublication);
  Test('activation crash rebuilds derived index',
    TestActivationCrashRebuildsDerivedIndex);
  Test('checkpoint renews without new sequence',
    TestCheckpointRenewsWithoutNewSequence);
  Test('origin signs every checkpoint for exactly the maximum lifetime',
    TestOriginSignsOnlyTheMaximumLifetime);
  Test('registry paths reject links', TestRegistryPathsRejectLinks);
  Test('exclusive registry creation leaves an existing file intact', TestRegistryCreatePreservesExistingFile);
  Test('registry lease retirement preserves busy keys', TestRegistryLeaseRetirement);
  Test('a changed parent cannot redirect activation', TestActivationRechecksDirectory);
  Test('registry directories restrict ownership and writes', TestRegistryDirectoryPermissions);
  {$IFDEF FREEBSD}
  Probe := CreateScratchRoot('registry-store');
  if PathLimit(PAnsiChar(Probe), NFS4_LISTS) = 1 then
    Test('an access list grant stops initialization', TestRegistryAccessListGrant)
  else
    Skip('an access list grant stops initialization', TestRegistryAccessListGrant,
      'the scratch file system has no NFSv4 access lists');
  RecursiveDelete(Probe);
  {$ENDIF}
  Test('canonical URL validation', TestCanonicalURLValidation);
  Test('configured encoded base path routes',
    TestConfiguredEncodedBasePathRoutes);
  Test('unsupported listener family fails during initialization',
    TestUnsupportedListenerFamilyFailsDuringInitialization);
  Test('signing seed is private from creation',
    TestSigningSeedIsPrivateFromCreation);
  Test('server rejects corrupt content-addressed bytes',
    TestServerRejectsCorruptContentAddressedBytes);
  Test('large resource uses a streamed descriptor',
    TestLargeResourceUsesStreamedDescriptor);
  Test('oversized resource is rejected before hashing',
    TestOversizedResourceIsRejectedBeforeHashing);
  Test('resource open rejects unsafe filesystem kinds',
    TestResourceOpenRejectsUnsafeFilesystemKinds);
  Test('Network.framework blocks expose the compiler ABI',
    TestNetworkFrameworkBlockABI);
  Test('Network.framework teardown waits for callback completion',
    TestNetworkFrameworkTeardownOrdering);
  Test('Network.framework cleanup preserves an active primary failure',
    TestNetworkFrameworkCleanupFailureSemantics);
  Test('Darwin TLS transport selection follows the kernel release',
    TestDarwinTLSTransportSelection);
  Test('Darwin kernel release query is strict and deterministic',
    TestDarwinKernelRelease);
  Test('Darwin listener capability follows the runtime TLS transport',
    TestDarwinListenerCapabilitySelection);
  Test('server errors conform to the wire contract',
    TestServerErrorsConformToWireContract);
  Test('renewal error does not disclose the store path',
    TestRenewalErrorDoesNotDiscloseStorePath);
  Test('server discovery is truthful', TestServerDiscoveryIsTruthful);
  Test('checkpoint responses require revalidation',
    TestCheckpointResponsesRequireRevalidation);
  Test('readers observe complete state during publication',
    TestReadersObserveCompleteStateDuringPublication);
  Test('tampered signature has a stable diagnostic',
    TestTamperedSignatureHasStableDiagnostic);
end;

begin
  TestRunnerProgram.AddSuite(TRegistryStoreContract.Create('registry store'));
  TestRunnerProgram.Run;
end.
